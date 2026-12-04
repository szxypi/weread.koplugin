#!/usr/bin/env python3
"""Packaged KOReader personal upload against a fail-closed synthetic server."""
import argparse,hashlib,os,shutil,subprocess,tempfile,threading
from pathlib import Path
from mock_weread import MockServer,prepare
from synthetic_format_trial import build as build_format
from synthetic_upload_epub import build_reading
from synthetic_upload_rich_pdf import build as build_pdf

REPO=Path(__file__).resolve().parent.parent
def main():
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('--koreader',type=Path,required=True);p.add_argument('--run-dir',type=Path,required=True)
    p.add_argument('--width',type=int,default=600);p.add_argument('--height',type=int,default=800);p.add_argument('--dpi',type=int,default=167)
    p.add_argument('--original-epub',type=Path,help='read a private isolated copy as a local original, without uploading it');a=p.parse_args()
    if min(a.width,a.height,a.dpi)<=0:p.error('positive screen dimensions and DPI required')
    root,runtime=a.run_dir.resolve(),a.koreader.resolve();server=MockServer(0)
    try:
        prepare(root,runtime,server.server_port,a.width,a.height,a.dpi);(root/'xdg').mkdir(mode=0o700)
        (root/'profile/SyntheticUpload.pdf').write_bytes(build_pdf())
        original=root/'profile/LocalOriginal.epub'
        if a.original_epub:
            shutil.copyfile(a.original_epub,original)
        else:
            original.write_bytes(build_reading())
        text=''.join(
            f'Passage {page:02d} verifies a local original in the native reader. '
            'This self-authored fixture exercises local pagination and offline reopening.\n\n'
            for page in range(1,49)
        )
        formats={'txt':text.encode('utf-8'),'mobi':build_format('mobi'),'azw3':build_format('azw3')}
        for extension,body in formats.items():
            (root/f'profile/LocalOriginal.{extension}').write_bytes(body)
        with original.open('rb') as stream:
            original_hash=hashlib.file_digest(stream,'sha256').digest()
        thread=threading.Thread(target=server.serve_forever,daemon=True);thread.start()
        env=os.environ|dict(KO_HOME=str(root/'profile'),WEREAD_EVIDENCE=str(root/'evidence'),XDG_RUNTIME_DIR=str(root/'xdg'),
            LD_LIBRARY_PATH=str(runtime/'libs'),SDL_VIDEODRIVER='dummy',
            WEREAD_MOCK_PORT=str(server.server_port),EMULATE_READER='1',EMULATE_READER_W=str(a.width),EMULATE_READER_H=str(a.height),
            EMULATE_READER_DPI=str(a.dpi),EMULATE_BW_SCREEN='1',EMULATE_BB_TYPE='BB8')
        log=root/'evidence/runtime.log'
        try:
            def probe(script,timeout,**extra_env):
                with log.open('a') as out:
                    result=subprocess.run(['./luajit',str(REPO/'spec/koreader'/script)],cwd=runtime,
                        env=env|extra_env,stdout=out,stderr=subprocess.STDOUT,timeout=timeout)
                if result.returncode:
                    print(log.read_text())
                    raise SystemExit(result.returncode)

            def requests():
                return {key:total for key,total in server.request_totals.items() if key[0]!='/__state'}

            smoke='personal_upload_smoke.lua'
            probe(smoke,120)
            upload_routes=('/cos/getcredential','/synthetic/object','/cos/notify')
            assert all(server.request_totals[(route,'')]==4 for route in upload_routes)
            verification='personal_upload_review_smoke.lua'
            probe(verification,90)
            pending=requests()
            assert all(pending[(route,'')]==5 for route in upload_routes)
            probe(verification,60,WEREAD_PERSONAL_UPLOAD_REVIEW_REOPEN='1')
            confirmed=requests()
            assert confirmed==pending|{('/shelf/sync',''):pending[('/shelf/sync','')]+1}, 'verification dispatched a request beyond the single shelf GET'

            probe(smoke,60,WEREAD_REOPEN_PERSONAL_ORIGINAL='1')
            portable_parent=original.parent
            if not a.original_epub:
                for parent in (Path('/dev/shm'),Path('/tmp')):
                    if parent.is_dir() and parent.stat().st_dev!=portable_parent.stat().st_dev:
                        portable_parent=parent;break
            with tempfile.TemporaryDirectory(prefix='weread-portable-original-',dir=portable_parent) as portable:
                probe('downloaded_originals_probe.lua',120,WEREAD_PORTABLE_ORIGINAL_DIR=portable,
                    WEREAD_MOVED_ORIGINAL_SYNTHETIC_SHOT='0' if a.original_epub else '1')
            baseline=requests()
            for extension,body in formats.items():
                probe(smoke,60,WEREAD_LINKED_ORIGINAL_FORMAT=extension)
                probe(smoke,60,WEREAD_LINKED_ORIGINAL_FORMAT=extension,WEREAD_REOPEN_PERSONAL_ORIGINAL='1')
                stored=(root/f'profile/LocalOriginal.{extension}').read_bytes()
                assert hashlib.sha256(stored).digest()==hashlib.sha256(body).digest(),extension
            probe('linked_originals_search_smoke.lua',60)
            home_format='epub' if a.original_epub else 'txt'
            home_original=root/f'profile/HomeOriginal.{home_format}'
            if a.original_epub:
                shutil.copyfile(original,home_original)
            probe('linked_original_home_smoke.lua',60,WEREAD_LINKED_HOME_FORMAT=home_format)
            probe('linked_original_home_smoke.lua',60,WEREAD_LINKED_HOME_FORMAT=home_format,WEREAD_REOPEN_LINKED_HOME='1')
            probe('missing_resume_original_smoke.lua',60)
            assert requests()==baseline,'linked local originals made network requests'
            with original.open('rb') as stream:
                assert hashlib.file_digest(stream,'sha256').digest()==original_hash
            if a.original_epub:
                with home_original.open('rb') as stream:
                    assert hashlib.file_digest(stream,'sha256').digest()==original_hash
                with a.original_epub.open('rb') as stream:
                    assert hashlib.file_digest(stream,'sha256').digest()==original_hash
            assert server.request_totals[('/web/book/read','')]==0
            assert server.request_totals[('/login','native_renewal')]==0
            print(f'PASS: native personal upload, pending recovery and offline EPUB/TXT/MOBI/AZW3 reopen; {a.width}x{a.height}')
        finally:server.shutdown();thread.join()
    finally:server.server_close()
if __name__=='__main__':main()
