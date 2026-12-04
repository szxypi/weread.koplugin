#!/usr/bin/env python3
"""Real KOReader catalog menu and worker against a synthetic native service."""
import argparse
import hashlib
from http.server import ThreadingHTTPServer
import json
import os
import shutil
from pathlib import Path
import subprocess
import tempfile
import threading
from run_persistent_ui_probe import extract_candidate
from test_native_chapter_source_runtime import Handler

REPO = Path(__file__).resolve().parent.parent

def run(runtime, candidate=None, index_recovery_only=False):
    server=ThreadingHTTPServer(('127.0.0.1',0),Handler)
    thread=threading.Thread(target=server.serve_forever,daemon=True);thread.start()
    try:
        for width,height,dpi,missing in ((600,800,167,False),(1264,1680,300,True)):
            with tempfile.TemporaryDirectory(prefix='weread-native-direct-ui-',dir='/dev/shm') as root:
                xdg=Path(root)/'xdg';xdg.mkdir(mode=0o700)
                env=dict(os.environ,KO_HOME=root,XDG_RUNTIME_DIR=str(xdg),LD_LIBRARY_PATH=str(runtime/'libs'),
                    SDL_VIDEODRIVER='dummy',EMULATE_READER='1',EMULATE_BW_SCREEN='1',EMULATE_BB_TYPE='BB8',
                    EMULATE_READER_W=str(width),EMULATE_READER_H=str(height),EMULATE_READER_DPI=str(dpi),WEREAD_SYNTHETIC='1')
                if candidate:
                    plugins = Path(root) / 'plugins'
                    extract_candidate(candidate, plugins)
                    env['WEREAD_TEST_NATIVE_DIRECT_PLUGIN'] = str(plugins / 'weread.koplugin')
                else:
                    plugins = Path(root) / 'plugins'
                    plugins.mkdir()
                    (plugins / 'weread.koplugin').symlink_to(REPO, target_is_directory=True)
                payload=dict(credentials=dict(vid='12345678',accessToken='synthetic-access',
                    refreshToken='synthetic-refresh',deviceId='eink334691225'+'0'*19),
                    mock_endpoint='http://127.0.0.1:'+str(server.server_port))
                server.mode,server.paths,server.leaked=('remote_invalid' if missing else 'remote'),[],False
                server.catalog_valid=server.download_valid=True
                child=subprocess.run([str(runtime/'luajit'),str(REPO/'spec/koreader/native_direct_ui_probe.lua'),str(REPO)],
                    input=json.dumps(payload),text=True,env=env,cwd=runtime,capture_output=True,timeout=150)
                if child.returncode: raise AssertionError(child.stdout+child.stderr)
                marker='WEREAD_DIRECT_UI='
                lines=[line for line in child.stdout.splitlines() if line.startswith(marker)]
                assert len(lines)==1
                result=json.loads(lines[0][len(marker):]);path=Path(result['path'])
                assert result['ok'] and path.is_file() and root in str(path)
                assert len(server.paths)==6 and not server.leaked and server.catalog_valid and server.download_valid
                entry=path.parent/'entry.txt'
                inode=path.stat().st_ino

                def cached(case, selected_path=path):
                    requests = len(server.paths)
                    process = subprocess.run(
                        [str(runtime/'luajit'), str(REPO/'spec/koreader/native_direct_cached_ui_probe.lua'),
                         str(REPO), case, str(selected_path), '1' if missing else '0'],
                        env=env, cwd=runtime, text=True, capture_output=True, timeout=120)
                    if process.returncode:
                        raise AssertionError(process.stdout[-5000:] + process.stderr[-5000:])
                    marker = 'WEREAD_DIRECT_CACHED_UI='
                    frames = [line for line in process.stdout.splitlines() if line.startswith(marker)]
                    assert len(frames) == 1
                    assert json.loads(frames[0][len(marker):]) == dict(ok=True, case=case, network_blocked=True)
                    assert len(server.paths) == requests

                verify_index_recovery(path, cached)
                verify_corrupt_index_recovery(path, cached)
                if index_recovery_only:
                    continue
                entry.unlink()
                retry=subprocess.run([str(runtime/'luajit'),str(REPO/'spec/koreader/native_direct_ui_probe.lua'),str(REPO)],
                    input=json.dumps(payload),text=True,env=env,cwd=runtime,capture_output=True,timeout=150)
                if retry.returncode:raise AssertionError(retry.stdout[-5000:]+retry.stderr[-5000:])
                frames=[line for line in retry.stdout.splitlines() if line.startswith('WEREAD_DIRECT_UI=')]
                assert len(frames)==1 and json.loads(frames[0].split('=',1)[1])['path']==str(path)
                assert path.stat().st_ino==inode and entry.is_file()
                for scenario in ('normal','cached','cancel','other','switch','bad-receipt','replaced','damage'):
                    other_account=None
                    if scenario=='other':
                        account_dir=path.parents[2]
                        other_account=account_dir.parent/hashlib.sha256(b'native-direct-account\0' + b'87654321').hexdigest()
                        shutil.copytree(account_dir,other_account)
                    target=path.parent/'receipt.txt' if scenario=='bad-receipt' else None
                    original=target.read_bytes() if target else None
                    if target:target.write_bytes(original+b'corrupt')
                    cached=subprocess.run([str(runtime/'luajit'),str(REPO/'spec/koreader/native_direct_cached_ui_probe.lua'),
                        str(REPO),scenario,str(path),'1' if missing else '0'],text=True,env=env,cwd=runtime,capture_output=True,timeout=120)
                    if cached.returncode:raise AssertionError(cached.stdout[-5000:]+cached.stderr[-5000:])
                    marker='WEREAD_DIRECT_CACHED_UI='
                    frames=[line for line in cached.stdout.splitlines() if line.startswith(marker)]
                    assert len(frames)==1 and json.loads(frames[0][len(marker):])==dict(ok=True,case=scenario,network_blocked=True)
                    if target:
                        assert target.read_bytes()==original+b'corrupt'
                        target.write_bytes(original)
                    if other_account:shutil.rmtree(other_account)
                damaged_size=path.stat().st_size
                retry=subprocess.run([str(runtime/'luajit'),str(REPO/'spec/koreader/native_direct_ui_probe.lua'),str(REPO)],
                    input=json.dumps(payload),text=True,env=env,cwd=runtime,capture_output=True,timeout=150)
                if retry.returncode:raise AssertionError(retry.stdout[-5000:]+retry.stderr[-5000:])
                frames=[line for line in retry.stdout.splitlines() if line.startswith('WEREAD_DIRECT_UI=')]
                assert len(frames)==1
                new_path=Path(json.loads(frames[0].split('=',1)[1])['path'])
                assert new_path!=path and new_path.is_file() and path.stat().st_size==damaged_size
                cached=subprocess.run([str(runtime/'luajit'),str(REPO/'spec/koreader/native_direct_cached_ui_probe.lua'),
                    str(REPO),'copies',str(new_path),'1' if missing else '0'],text=True,env=env,cwd=runtime,capture_output=True,timeout=120)
                if cached.returncode:raise AssertionError(cached.stdout[-5000:]+cached.stderr[-5000:])
                frames=[line for line in cached.stdout.splitlines() if line.startswith('WEREAD_DIRECT_CACHED_UI=')]
                assert len(frames)==1 and json.loads(frames[0].split('=',1)[1])==dict(ok=True,case='copies',network_blocked=True)
                # Restore the deliberately corrupted synthetic file for rendering.
                with path.open('r+b') as file:
                    file.truncate(path.stat().st_size-len(b'corrupt'))
                offline=subprocess.run([str(runtime/'luajit'),str(REPO/'spec/koreader/native_direct_offline_probe.lua'),
                    str(REPO),str(path),'1' if missing else '0'],text=True,env=env,cwd=runtime,capture_output=True,timeout=90)
                if offline.returncode:raise AssertionError(offline.stdout+offline.stderr)
                marker='WEREAD_DIRECT_OFFLINE='
                lines=[line for line in offline.stdout.splitlines() if line.startswith(marker)]
                assert len(lines)==1 and json.loads(lines[0][len(marker):])==dict(
                    ok=True,network_blocked=True,web_coordinates=False,manual_time_blocked=True,missing_images=int(missing))
        suite = 'missing and damaged native chapter indexes' if index_recovery_only else 'native chapter menus and offline reader'
        print(f'PASS: {suite} at both sizes')
    finally:
        server.shutdown();server.server_close();thread.join()

def verify_index_recovery(path, cached):
    entry = path.parent / 'entry.txt'
    backup = path.parent / 'entry-recovery.txt'
    receipt = path.parent / 'receipt.txt'
    index, recovery, original_receipt, archive = (file.read_bytes() for file in (entry, backup, receipt, path))
    archive_inode = path.stat().st_ino
    cached('capture-index-recent')

    for case in ('missing-index', 'missing-index-library', 'index-shelf', 'index-detail', 'index-quick-read'):
        entry.unlink()
        cached(case)
        assert entry.read_bytes() == index
        assert path.stat().st_ino == archive_inode and path.read_bytes() == archive

    cached('index-home-seed')
    entry.unlink()
    cached('index-home')
    assert entry.read_bytes() == index

    entry.unlink()
    cached('index-reader-replaced')
    assert not entry.exists() and path.stat().st_ino == archive_inode
    cached('index-reader')
    assert entry.read_bytes() == index
    # The direct open above must have recorded its chapter for Home to use in a fresh process.
    cached('index-reader-home')
    entry.unlink()
    backup.unlink()
    cached('index-reader-legacy')
    assert entry.read_bytes() == index
    backup.write_bytes(recovery)

    entry.unlink()
    for file, original, damaged, case in (
        (backup, recovery, recovery + b'corrupt', 'missing-index-bad-recovery'),
        (receipt, original_receipt, original_receipt + b'corrupt', 'missing-index-bad-receipt'),
        (path, archive, archive[:-1] + bytes([archive[-1] ^ 1]), 'missing-index-bad-archive'),
    ):
        file.write_bytes(damaged)
        cached(case)
        if file == backup:
            cached('index-shelf-corrupt')
            cached('index-quick-corrupt')
        assert not entry.exists() and file.read_bytes() == damaged
        file.write_bytes(original)

    account_dir = path.parents[2]
    foreign = account_dir.parent / hashlib.sha256(b'native-direct-account\0' + b'87654321').hexdigest()
    shutil.copytree(account_dir, foreign)
    cached('other-missing-index')
    cached('index-reader-foreign', foreign / path.relative_to(account_dir))
    assert not (foreign / entry.relative_to(account_dir)).exists() and not entry.exists()
    shutil.rmtree(foreign)

    backup.unlink()
    cached('legacy-index-no-proof')
    cached('legacy-index-wrong-account')
    assert not entry.exists()
    cached('legacy-index-recent')
    assert entry.read_bytes() == index
    backup.write_bytes(recovery)


def verify_corrupt_index_recovery(path, cached):
    slot = path.parent
    entry = slot / 'entry.txt'
    receipt = slot / 'receipt.txt'
    recovery = slot / 'entry-recovery.txt'
    index, archive, original_receipt = (file.read_bytes() for file in (entry, path, receipt))
    archive_inode = path.stat().st_ino
    backups = [slot / f'entry-corrupt-{number}.txt' for number in range(1, 5)]

    def verify_restored():
        assert entry.read_bytes() == index and receipt.read_bytes() == original_receipt
        assert path.stat().st_ino == archive_inode and path.read_bytes() == archive

    damaged = index[:-18]
    entry.write_bytes(damaged)
    backups[0].write_bytes(b'occupied backup')
    partial = slot / 'entry-repair-1.txt.part'
    staged = slot / 'entry-repair-2.txt.part'
    partial.write_bytes(b'interrupted write')
    staged.write_bytes(index)
    cached('corrupt-index-retry')
    verify_restored()
    assert backups[0].read_bytes() == b'occupied backup' and backups[1].read_bytes() == damaged
    assert partial.read_bytes() == b'interrupted write' and not staged.exists()
    partial.unlink()

    entry.write_bytes(b'')
    cached('index-reader-damaged')
    verify_restored()
    assert backups[2].read_bytes() == b''

    entry.write_bytes(damaged)
    cached('index-home-damaged')
    verify_restored()
    assert not backups[3].exists(), 'identical damage used an additional backup slot'

    entry.write_bytes(b'incomplete index\n')
    cached('index-shelf-damaged')
    verify_restored()
    assert backups[3].read_bytes() == b'incomplete index\n'
    full = [item.read_bytes() for item in backups]
    entry.write_bytes(b'fifth distinct damaged index')
    cached('bad-entry')
    assert [item.read_bytes() for item in backups] == full
    assert entry.read_bytes() == b'fifth distinct damaged index'

    for item in backups:
        item.unlink()
    payload = index[:index.rfind(b'entry_digest=')].replace(b'book=42\n', b'book=43\n')
    conflicting = payload + b'entry_digest=' + hashlib.sha256(payload).hexdigest().encode() + b'\n'
    for rejected in (conflicting, b'native-direct-entry-v9\nowner=future', b'x' * 16385):
        entry.write_bytes(rejected)
        cached('bad-entry')
        assert entry.read_bytes() == rejected and not any(item.exists() for item in backups)

    entry.unlink()
    link_target = slot / 'unrelated.txt'
    link_target.write_bytes(damaged)
    entry.symlink_to(link_target)
    cached('bad-entry')
    assert entry.is_symlink() and link_target.read_bytes() == damaged
    entry.unlink()
    os.link(link_target, entry)
    cached('bad-entry')
    assert entry.stat().st_ino == link_target.stat().st_ino and link_target.read_bytes() == damaged
    entry.unlink()
    link_target.unlink()

    saved_recovery = recovery.read_bytes()
    entry.write_bytes(damaged)
    recovery.write_bytes(saved_recovery + b'corrupt')
    cached('bad-entry')
    assert entry.read_bytes() == damaged and not any(item.exists() for item in backups)
    recovery.write_bytes(saved_recovery)

    cached('corrupt-index-concurrent')
    assert entry.read_bytes() == b'changed during staging\n' and backups[0].read_bytes() == damaged
    for item in backups:
        if item.exists():
            item.unlink()
    entry.write_bytes(index)
    verify_restored()


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--koreader', type=Path, required=True)
    parser.add_argument('--candidate', type=Path)
    parser.add_argument('--index-recovery-only', action='store_true')
    args = parser.parse_args()
    run(args.koreader.resolve(), args.candidate, args.index_recovery_only)
