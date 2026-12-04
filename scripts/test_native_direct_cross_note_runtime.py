#!/usr/bin/env python3
"""Exercise cross-chapter personal notes in an installed synthetic KOReader."""
import argparse
import hashlib
from http.server import ThreadingHTTPServer
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import tempfile
import threading

from run_persistent_ui_probe import extract_candidate
from annotation_source_quotes import SourceQuotes
from test_native_direct_personal_marks_runtime import PersonalHandler
from test_native_direct_position_runtime import BODY2, TXT2, REPO, txt_offset
import test_native_direct_position_runtime as fixture


def frame(child, marker):
    lines = [line for line in child.stdout.splitlines() if line.startswith(marker)]
    if child.returncode or len(lines) != 1:
        raise AssertionError((child.returncode, child.stdout[-3000:], child.stderr[-3000:]))
    return json.loads(lines[0][len(marker):])


def restart_return(probe, payload, server, env, runtime, mode):
    def launch(values, offline=True):
        server.calls = []
        child = subprocess.run(probe, input=json.dumps(dict(payload, offline=offline, kind='mark', **values)),
                               text=True, env=env, cwd=runtime, capture_output=True, timeout=180)
        result = frame(child, 'WEREAD_CROSS_NOTE=')
        if offline:
            assert not server.calls
        return result

    assert launch({}, offline=False) == dict(ok=True, offline=False, kind='mark')
    saved = launch(dict(save_return=mode))
    assert saved['ok']

    def reopen(case):
        assert launch(dict(restart_return=case, destination=saved['destination'],
                           return_origin=saved['return_origin'])) == dict(ok=True, restarted=case)

    reopen('unrelated')
    reopen('scope')
    destination = Path(saved['destination'])
    original = destination.rename(destination.with_suffix('.original'))
    try:
        shutil.copy2(original, destination)
        reopen('inode')
    finally:
        original.replace(destination)

    source = Path(payload['path'])
    original_stat = source.stat()
    with source.open('r+b') as archive:
        byte = archive.read(1)
        archive.seek(0)
        archive.write(bytes((byte[0] ^ 1,)))
    os.utime(source, ns=(original_stat.st_atime_ns, original_stat.st_mtime_ns))
    try:
        reopen('changed_source')
    finally:
        with source.open('r+b') as archive:
            archive.write(byte)
        os.utime(source, ns=(original_stat.st_atime_ns, original_stat.st_mtime_ns))

    reopen('return')
    reopen('used')

    assert launch(dict(save_return=mode))['ok']
    cancelled = launch(dict(expect_cancel=True, cancel_mode='callback'))
    assert cancelled == dict(ok=True, cancelled=True, offline=True, kind='mark')
    reopen('used')


def run(runtime, only_cancel=False, plain_text=False, archive=None, only_resume=False, only_missing_catalog=False,
        only_saved_close=False, only_dispatch=False, only_index_recovery=False, only_location_history=False,
        only_cross_file_return=False, only_restart_return=False):
    server = ThreadingHTTPServer(('127.0.0.1', 0), PersonalHandler)
    server.plain_text = plain_text
    thread = threading.Thread(target=server.serve_forever, daemon=True); thread.start()
    try:
        with tempfile.TemporaryDirectory(prefix='weread-cross-note-package-', dir='/dev/shm') as package:
            candidate = Path(package) / 'candidate.zip'
            if archive is None:
                subprocess.run(['bash', str(REPO/'scripts/package_release.sh'), str(candidate)], cwd=REPO, check=True, capture_output=True)
            else:
                candidate = archive
            for width, height, dpi in ((600, 800, 167), (1264, 1680, 300)):
                with tempfile.TemporaryDirectory(prefix='weread-cross-note-', dir='/dev/shm') as directory:
                    root = Path(directory); (root/'xdg').mkdir(mode=0o700); (root/'settings').mkdir(); (root/'plugins').mkdir()
                    extract_candidate(candidate, root/'plugins')
                    env = dict(os.environ, KO_HOME=str(root), XDG_RUNTIME_DIR=str(root/'xdg'), LD_LIBRARY_PATH=str(runtime/'libs'),
                        SDL_VIDEODRIVER='dummy', EMULATE_READER='1', EMULATE_BW_SCREEN='1', EMULATE_BB_TYPE='BB8',
                        EMULATE_READER_W=str(width), EMULATE_READER_H=str(height), EMULATE_READER_DPI=str(dpi), WEREAD_SYNTHETIC='1')
                    credentials = dict(vid='12345678', accessToken='synthetic-access', refreshToken='synthetic-refresh',
                        deviceId='eink334691225'+'0'*19)
                    payload = dict(credentials=credentials, mock_endpoint='http://127.0.0.1:'+str(server.server_port), mode='cross_download')
                    server.mode='match'; server.calls=[]; server.valid=True; server.leaked=False
                    child = subprocess.run([str(runtime/'luajit'),str(REPO/'spec/koreader/native_direct_position_prepare.lua'),str(REPO)],
                        input=json.dumps(payload),text=True,env=env,cwd=runtime,capture_output=True,timeout=150)
                    payload['path'] = frame(child,'WEREAD_POSITION_PREPARED=')['path']
                    quote='Target paragraph 0100'
                    first=txt_offset(TXT2.removeprefix('\ufeff'),quote) if plain_text else BODY2.index(quote)
                    last=first+len(quote)
                    if not plain_text:assert SourceQuotes(BODY2,body_only=True).quote(f'{first}-{last}')==quote
                    server.marks=[dict(bookmarkId='cross-mark',chapterUid=38,type=1,range=f'{first}-{last}',markText=quote,
                                       style=1,colorStyle=0,createTime=1700000000),
                                  dict(bookmarkId='cross-bookmark',chapterUid=38,type=0,range=str(first),markText=quote,createTime=1700000000)]
                    server.review=dict(bookId='42',userVid=12345678,reviewId='cross-thought',chapterUid=38,type=1,
                        range=f'{first}-{last}',abstract=quote,content='Synthetic private thought',isPrivate=1,createTime=1700000000)
                    server.mode='selection_direct_overlay'
                    probe = [str(runtime/'luajit'),str(REPO/'spec/koreader/native_direct_cross_note_probe.lua'),str(REPO)]
                    focused = only_cancel or only_resume or only_dispatch or only_index_recovery
                    if only_restart_return:
                        mode = 'page' if width == 600 else 'scroll'
                        restart_return(probe, payload, server, env, runtime, mode)
                        print(f'PASS: restart note return and refused stale copies in {mode} mode at {width}x{height}',
                              flush=True)
                        continue
                    if only_cross_file_return:
                        for kind in ('mark', 'thought', 'bookmark'):
                            payload.update(offline=False, kind=kind)
                            server.calls = []
                            child = subprocess.run(probe, input=json.dumps(payload), text=True, env=env, cwd=runtime,
                                                   capture_output=True, timeout=180)
                            assert frame(child, 'WEREAD_CROSS_NOTE=') == dict(ok=True, offline=False, kind=kind), server.calls
                        for kind, case in (('mark', 'page'), ('thought', 'scroll'), ('bookmark', 'page'),
                                           ('mark', 'missing'), ('mark', 'origin_swap'), ('mark', 'target_swap'), ('mark', 'scope')):
                            payload.update(offline=True, kind=kind, cross_file_return=case)
                            server.calls = []
                            child = subprocess.run(probe, input=json.dumps(payload), text=True, env=env, cwd=runtime,
                                                   capture_output=True, timeout=180)
                            assert frame(child, 'WEREAD_CROSS_NOTE=') == dict(ok=True, returned=case)
                            assert not server.calls
                        print(f'PASS: cross-file note return and refused delivery at {width}x{height}', flush=True)
                        continue
                    for offline in ((False,) if focused else (False, True)):
                        if offline and only_missing_catalog:
                            refs = list((root/'weread').rglob('catalog.txt'))
                            assert len(refs) == 2 and Path(payload['path']).with_name('catalog.txt') in refs
                            for ref in refs:
                                ref.unlink()
                        for kind in (('mark',) if focused else ('mark','thought','bookmark')):
                            payload.update(offline=offline,kind=kind,saved_close=offline and only_saved_close,
                                           plain_text=plain_text,same_file_history=offline and only_location_history);server.calls=[]
                            child=subprocess.run(probe,
                                input=json.dumps(payload),text=True,env=env,cwd=runtime,capture_output=True,timeout=180)
                            try: result=frame(child,'WEREAD_CROSS_NOTE=')
                            except AssertionError as error: raise AssertionError((error,server.calls)) from error
                            assert result==dict(ok=True,offline=offline,kind=kind)
                            assert server.valid and not server.leaked
                            if not offline and kind=='mark':
                                assert any(path=='/book/chapterdownload' for _,_,path in server.calls)
                            if offline: assert not server.calls
                    if only_saved_close or only_location_history:
                        continue
                    if only_missing_catalog:
                        assert not list((root/'weread').rglob('catalog.txt'))
                        continue
                    if only_index_recovery:
                        name='wr-chapter-'+hashlib.sha256(b'42\0'+b'38').hexdigest()+'.epub'
                        target,=list((root/'weread').rglob(name))
                        for path_kind in ('reader', 'draft'):
                            recovery=dict(payload,offline=True,recover_note_index=path_kind,
                                          repair_path=str(target),local_draft=server.marks[0])
                            server.calls=[]
                            child=subprocess.run(probe,input=json.dumps(recovery),text=True,env=env,cwd=runtime,
                                                 capture_output=True,timeout=180)
                            assert frame(child,'WEREAD_CROSS_NOTE=')==dict(ok=True,recovered=path_kind)
                            assert not server.calls
                        print(f'PASS: offline original index recovery for reader marks and drafts at {width}x{height}',flush=True)
                        continue
                    if only_dispatch:
                        for from_notebook in (False, True):
                            late=dict(payload,offline=True,kind='mark',from_notebook=from_notebook,
                                      expect_failure=True,replace_target='dispatch')
                            server.calls=[]
                            child=subprocess.run(probe,input=json.dumps(late),text=True,env=env,cwd=runtime,
                                                 capture_output=True,timeout=180)
                            assert frame(child,'WEREAD_CROSS_NOTE=')==dict(ok=True,offline=True,kind='mark',failed_safely=True)
                            assert not server.calls
                        continue
                    if only_resume:
                        server.calls=[]
                        close=dict(payload,offline=True,kind='mark',from_notebook=True,close_for_resume=True)
                        child=subprocess.run(probe,input=json.dumps(close),text=True,env=env,cwd=runtime,capture_output=True,timeout=180)
                        result=frame(child,'WEREAD_CROSS_NOTE=')
                        assert result['ok'] and not server.calls
                        reopen=dict(payload,offline=True,reopen_resume=True,destination=result['destination'],anchor=result['anchor'])
                        child=subprocess.run(probe,input=json.dumps(reopen),text=True,env=env,cwd=runtime,capture_output=True,timeout=180)
                        assert frame(child,'WEREAD_CROSS_NOTE=')==dict(ok=True,reopened=True)
                        assert not server.calls
                        continue
                    if not only_cancel:
                        for kind in ('mark', 'thought', 'bookmark'):
                            payload.update(offline=True, kind=kind, from_notebook=True); server.calls=[]
                            child=subprocess.run([str(runtime/'luajit'),str(REPO/'spec/koreader/native_direct_cross_note_probe.lua')],
                                input=json.dumps(payload),text=True,env=env,cwd=runtime,capture_output=True,timeout=180)
                            assert frame(child,'WEREAD_CROSS_NOTE=')==dict(ok=True,offline=True,kind=kind)
                            assert not server.calls
                        payload.update(kind='mark', expect_failure=True, replace_target=True); server.calls=[]
                        child=subprocess.run([str(runtime/'luajit'),str(REPO/'spec/koreader/native_direct_cross_note_probe.lua')],
                            input=json.dumps(payload),text=True,env=env,cwd=runtime,capture_output=True,timeout=180)
                        assert frame(child,'WEREAD_CROSS_NOTE=')==dict(ok=True,offline=True,kind='mark',failed_safely=True)
                        assert not server.calls
                        payload.pop('from_notebook')
                        payload.update(offline=True,kind='mark',expect_failure=True,replace_target=True);server.calls=[]
                        child=subprocess.run([str(runtime/'luajit'),str(REPO/'spec/koreader/native_direct_cross_note_probe.lua')],
                            input=json.dumps(payload),text=True,env=env,cwd=runtime,capture_output=True,timeout=180)
                        assert frame(child,'WEREAD_CROSS_NOTE=')==dict(ok=True,offline=True,kind='mark',failed_safely=True)
                        assert not server.calls
                        payload.pop('expect_failure');payload.pop('replace_target')
                    for mode in ('callback','gesture'):
                        payload.update(offline=False,kind='mark',expect_cancel=True,cancel_mode=mode);server.calls=[]
                        child=subprocess.run([str(runtime/'luajit'),str(REPO/'spec/koreader/native_direct_cross_note_probe.lua')],
                            input=json.dumps(payload),text=True,env=env,cwd=runtime,capture_output=True,timeout=180)
                        assert frame(child,'WEREAD_CROSS_NOTE=')==dict(ok=True,offline=False,kind='mark',cancelled=True)
                    payload.pop('expect_cancel');payload.pop('cancel_mode')
                    if only_cancel: continue
                    databases=list((root/'weread').glob('library-*.db'));assert len(databases)==1
                    if plain_text:
                        sources=list((root/'weread').rglob('native-plain-source.txt'));assert len(sources)>=2
                        for source in sources:source.write_bytes(b'corrupted')
                    else:
                        with sqlite3.connect(databases[0]) as db:
                            assert db.execute('SELECT count(*) FROM native_direct_mark_source').fetchone()[0]>=1
                            db.execute("UPDATE native_direct_mark_source SET body='corrupted'")
                    payload.update(offline=True,kind='mark',expect_failure=True);server.calls=[]
                    child=subprocess.run([str(runtime/'luajit'),str(REPO/'spec/koreader/native_direct_cross_note_probe.lua')],
                        input=json.dumps(payload),text=True,env=env,cwd=runtime,capture_output=True,timeout=180)
                    assert frame(child,'WEREAD_CROSS_NOTE=')==dict(ok=True,offline=True,kind='mark',failed_safely=True)
                    assert not server.calls
                    payload['from_notebook']=True
                    child=subprocess.run([str(runtime/'luajit'),str(REPO/'spec/koreader/native_direct_cross_note_probe.lua')],
                        input=json.dumps(payload),text=True,env=env,cwd=runtime,capture_output=True,timeout=180)
                    assert frame(child,'WEREAD_CROSS_NOTE=')==dict(ok=True,offline=True,kind='mark',failed_safely=True)
                    assert not server.calls
                    payload.pop('from_notebook')
                    # Retain two different copies under the same catalog, then
                    # exercise the actual offline refusal and online recovery.
                    if plain_text:fixture.TXT2=TXT2+'\r\nEarlier cached edition.'
                    else:fixture.BODY2=BODY2.replace('</body>','<p>Earlier cached edition.</p></body>')
                    server.mode='match';server.calls=[]
                    child=subprocess.run([str(runtime/'luajit'),str(REPO/'spec/koreader/native_direct_conflict_prepare.lua'),str(REPO)],
                        input=json.dumps(payload),text=True,env=env,cwd=runtime,capture_output=True,timeout=150)
                    conflict=Path(frame(child,'WEREAD_CONFLICT_PREPARED=')['path']);assert conflict.is_file()
                    fixture.BODY2=BODY2;fixture.TXT2=TXT2;server.mode='selection_direct_overlay'
                    payload.update(offline=True,kind='mark',expect_failure=True);server.calls=[]
                    child=subprocess.run([str(runtime/'luajit'),str(REPO/'spec/koreader/native_direct_cross_note_probe.lua')],
                        input=json.dumps(payload),text=True,env=env,cwd=runtime,capture_output=True,timeout=180)
                    assert frame(child,'WEREAD_CROSS_NOTE=')==dict(ok=True,offline=True,kind='mark',failed_safely=True)
                    assert not server.calls and conflict.is_file()
                    payload.update(offline=False,expect_failure=False);server.calls=[]
                    child=subprocess.run([str(runtime/'luajit'),str(REPO/'spec/koreader/native_direct_cross_note_probe.lua')],
                        input=json.dumps(payload),text=True,env=env,cwd=runtime,capture_output=True,timeout=180)
                    assert frame(child,'WEREAD_CROSS_NOTE=')==dict(ok=True,offline=False,kind='mark')
                    assert any(path=='/book/chapterdownload' for _,_,path in server.calls) and conflict.is_file()
        if only_cross_file_return or only_restart_return:
            return
        if only_location_history:
            print('PASS: offline same-chapter marks, thoughts and bookmarks use native back and forward at two sizes')
        elif only_saved_close:
            print('PASS: saved cross-chapter notes preserve the previous reminder without scheduling a close upload at two sizes')
        elif only_missing_catalog:
            print('PASS: offline cross-chapter marks, thoughts and bookmarks without catalog sidecars at two sizes')
        elif only_resume:
            print('PASS: offline notebook position survives immediate close and home resume at two sizes')
        elif only_dispatch:
            print('PASS: offline note dispatch refused a changed EPUB from the reader and notebook at two sizes')
        elif only_index_recovery:
            print('PASS: installed cross-chapter note index recovery at two sizes')
        else:
            print('PASS: cross-chapter cancellation at two sizes' if only_cancel else
                  'PASS: cross-chapter and offline notebook marks, thoughts and bookmarks at two sizes')
    finally:
        server.shutdown();server.server_close();thread.join()


if __name__=='__main__':
    parser=argparse.ArgumentParser();parser.add_argument('--koreader',type=Path,required=True)
    modes=parser.add_mutually_exclusive_group()
    modes.add_argument('--only-cancel',action='store_true');modes.add_argument('--only-resume',action='store_true')
    modes.add_argument('--only-missing-catalog',action='store_true')
    modes.add_argument('--only-saved-close',action='store_true')
    modes.add_argument('--only-dispatch',action='store_true')
    modes.add_argument('--only-index-recovery',action='store_true')
    modes.add_argument('--only-location-history',action='store_true')
    modes.add_argument('--only-cross-file-return',action='store_true')
    modes.add_argument('--only-restart-return',action='store_true')
    parser.add_argument('--txt',action='store_true')
    parser.add_argument('--candidate',type=Path,help='use an existing release archive')
    args=parser.parse_args()
    run(args.koreader.resolve(),args.only_cancel,args.txt,args.candidate,args.only_resume,args.only_missing_catalog,
        args.only_saved_close,args.only_dispatch,args.only_index_recovery,args.only_location_history,args.only_cross_file_return,
        args.only_restart_return)
