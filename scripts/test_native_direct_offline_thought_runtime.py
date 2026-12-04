#!/usr/bin/env python3
"""Installed native ReaderUI: offline selection draft and online source recheck."""
import argparse,json,os,signal,sqlite3,subprocess,tempfile,threading
from http.server import ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs,urlsplit
from run_persistent_ui_probe import extract_candidate
from test_native_direct_position_runtime import BODY,TXT,CLOUD_OFFSET,Handler,REPO,frame


class DisconnectHandler(Handler):
    def dispatch(self):
        target=urlsplit(parse_qs(urlsplit(self.path).query).get('url',[''])[0])
        if self.server.mode in ('selection_direct_disconnect_prepare','selection_direct_thought_disconnect_restore') \
                and target.path=='/book/chapterdownload':
            self.server.calls.append((self.command,target.hostname,target.path))
            if self.server.mode=='selection_direct_disconnect_prepare':
                source,raw=self.server.restored_source
                source.write_bytes(raw);source.chmod(0o600)
            self.server.disconnect_signal.touch()
            self.server.release.wait(30)
            return
        super().dispatch()


def run(runtime,plain_text=False,unindexed=False,alternate_source=False,autosave_only=False):
    server=ThreadingHTTPServer(('127.0.0.1',0),DisconnectHandler)
    server.plain_text=plain_text
    server.unindexed_native_catalog=unindexed
    thread=threading.Thread(target=server.serve_forever,daemon=True);thread.start()
    try:
        with tempfile.TemporaryDirectory(prefix='direct-offline-thought-package-',dir='/dev/shm') as package:
            candidate=Path(package)/'candidate.zip'
            subprocess.run(['bash',str(REPO/'scripts/package_release.sh'),str(candidate)],cwd=REPO,check=True,capture_output=True)
            for width,height,dpi in ((600,800,167),(1264,1680,300)):
                with tempfile.TemporaryDirectory(prefix='direct-offline-thought-ui-',dir='/dev/shm') as directory:
                    root=Path(directory);(root/'xdg').mkdir(mode=0o700);(root/'settings').mkdir();(root/'plugins').mkdir()
                    extract_candidate(candidate,root/'plugins')
                    env=dict(os.environ,KO_HOME=str(root),XDG_RUNTIME_DIR=str(root/'xdg'),LD_LIBRARY_PATH=str(runtime/'libs'),
                        SDL_VIDEODRIVER='dummy',EMULATE_READER='1',EMULATE_BW_SCREEN='1',EMULATE_BB_TYPE='BB8',
                        EMULATE_READER_W=str(width),EMULATE_READER_H=str(height),EMULATE_READER_DPI=str(dpi),WEREAD_SYNTHETIC='1')
                    creds=dict(vid='12345678',accessToken='synthetic-access',refreshToken='synthetic-refresh',deviceId='eink334691225'+'0'*19)
                    payload=dict(credentials=creds,mock_endpoint='http://127.0.0.1:'+str(server.server_port),
                                 mode='match',plain_text=plain_text,unindexed=unindexed,alternate_source=alternate_source)
                    server.mode='match';server.calls=[];server.leaked=False;server.valid=True;server.mark=None;server.review=None
                    server.cloud_offset=CLOUD_OFFSET;server.cloud_summary='Synthetic cloud point'
                    child=subprocess.run([str(runtime/'luajit'),str(REPO/'spec/koreader/native_direct_position_prepare.lua'),str(REPO)],
                        input=json.dumps(payload),text=True,env=env,cwd=runtime,capture_output=True,timeout=120)
                    prepared=frame(child,'WEREAD_POSITION_PREPARED=')
                    payload['path']=prepared['path']
                    source_name='native-plain-source.txt' if plain_text else 'native-source.txt'
                    native_source=Path(payload['path']).with_name(source_name)
                    native_raw=native_source.read_bytes();assert native_raw.decode()==(TXT if plain_text else BODY)
                    assert native_source.stat().st_mode & 0o077==0
                    def reader(mode,offline,link_up=False,credential_state=None,expect_source_missing=False):
                        payload.update(mode=mode,offline=offline,link_up=link_up,
                                       credential_state=credential_state,expect_source_missing=expect_source_missing)
                        server.mode=mode;server.calls=[]
                        child=subprocess.run([str(runtime/'luajit'),str(REPO/'spec/koreader/native_direct_position_reader_probe.lua')],
                            input=json.dumps(payload),text=True,env=env,cwd=runtime,capture_output=True,timeout=180)
                        marker='WEREAD_POSITION_READER='
                        if mode=='selection_direct_thought_autosave_crash':
                            assert child.returncode==-signal.SIGKILL,child.stdout[-4000:]+child.stderr[-4000:]
                            result=json.loads(child.stdout.rsplit(marker,1)[1])
                        else:
                            result=frame(child,marker)
                        assert result['ok'] and result['mode']==mode
                        if offline or credential_state:assert not server.calls,'local draft requested network'
                        assert server.valid and not server.leaked
                        return list(server.calls)
                    if autosave_only:
                        reader('selection_direct_thought_autosave_crash',True,credential_state='missing_native')
                        reader('selection_direct_recover_after_restart',True,credential_state='missing_native')
                        print(json.dumps(dict(result='PASS',width=width,height=height,autosave_restart=True,
                                              offline_requests=0,synthetic_only=True)),flush=True)
                        continue
                    if alternate_source:
                        alternate=Path(prepared['second'])
                        alternate_archive=alternate.read_bytes()
                        alternate_raw=alternate.with_name(source_name)
                        assert alternate.parent!=native_source.parent and alternate_raw.read_bytes()==native_raw
                        original_archive=Path(payload['path']).read_bytes()
                        native_source.write_bytes(b'tampered')
                        reader('selection_direct_thought_offline_draft',True,credential_state='missing_native')
                        reader('selection_direct_inline_draft',True,credential_state='missing_native')
                        payload['alternate_path']=str(alternate)
                        reader('selection_direct_inline_draft_archive_lost',True,credential_state='missing_native')
                        assert alternate.read_bytes()==alternate_archive and Path(payload['path']).read_bytes()==original_archive
                        alternate.write_bytes(b'XXXX'+alternate_archive[4:])
                        reader('selection_direct_offline_missing',True)
                        reader('selection_direct_inline_draft_missing',True)
                        alternate.write_bytes(alternate_archive)
                        alternate_raw.write_bytes(b'tampered')
                        reader('selection_direct_offline_missing',True)
                        assert native_source.read_bytes()==b'tampered' and Path(payload['path']).read_bytes()==original_archive
                        print(json.dumps(dict(result='PASS',width=width,height=height,alternate_source=True,
                                              offline_requests=0,synthetic_only=True)),flush=True)
                        continue
                    reader('selection_direct_thought_forced_close',True,credential_state='missing_native')
                    reader('selection_direct_thought_checkpoint_exit',True,credential_state='missing_native')
                    reader('selection_direct_recover_after_restart',True,credential_state='missing_native')
                    reader('selection_direct_thought_suspend',True,credential_state='missing_native')
                    if unindexed:
                        reader('selection_direct_thought_offline_draft',True,credential_state='missing_native')
                        reader('selection_direct_inline_draft',True,link_up=True)
                        reader('selection_direct_notebook_draft',True,credential_state='missing_native')
                        db_path,=(root/'weread').glob('library-*.db')
                        def drafts():
                            with sqlite3.connect(db_path) as db:
                                return db.execute('SELECT reference_id,base_hash,content FROM thought_drafts').fetchall()
                        original=drafts();assert len(original)==1
                        native_source.write_bytes(b'tampered')
                        reader('selection_direct_inline_draft_missing',True,link_up=True)
                        reader('selection_direct_notebook_draft_missing',True)
                        assert drafts()==original
                        native_source.write_bytes(native_raw)
                        calls=reader('selection_direct_thought_web_index_changed',False)
                        assert sum(path=='/web/book/chapterInfos' for _,_,path in calls)==4
                        assert not any(path=='/review/add' for _,_,path in calls) and drafts()==original
                        calls=reader('selection_direct_thought_offline_submit',False)
                        assert sum(path=='/review/add' for _,_,path in calls)==1 and server.review is not None and not drafts()
                        assert server.review['content']=='Synthetic private thought revised'
                        server.review=None
                        reader('selection_direct_thought_offline_draft',True)
                        calls=reader('selection_direct_notebook_draft_submit',False)
                        assert sum(path=='/review/add' for _,_,path in calls)==1 and server.review is not None and not drafts()
                        print(json.dumps(dict(result='PASS',width=width,height=height,unindexed=True,
                                              offline_requests=0,synthetic_only=True)),flush=True)
                        continue
                    native_source.unlink()
                    reader('selection_direct_offline_missing',True)
                    server.disconnect_signal=root/'selection-request-started'
                    server.restored_source=native_source,native_raw
                    server.release=threading.Event()
                    payload['disconnect_signal']=str(server.disconnect_signal)
                    try:
                        calls=reader('selection_direct_disconnect_prepare',False)
                        mark_read=('GET','i.weread.qq.com','/review/list')
                        assert calls.count(mark_read)<=1,calls
                        assert [call for call in calls if call!=mark_read]==[
                            ('GET','i.weread.qq.com','/book/info'),('POST','i.weread.qq.com','/book/chapterInfos'),
                            ('GET','i.weread.qq.com','/book/chapterdownload')],calls
                    finally:
                        server.release.set()
                    native_source.unlink()
                    calls=reader('selection_direct_auth_expired',False,expect_source_missing=True)
                    assert any(path=='/book/chapterdownload' for _,_,path in calls)
                    native_source.write_bytes(native_raw)
                    reader('selection_direct_weak_highlight',True,link_up=True)
                    reader('selection_direct_weak_bookmark',True,link_up=True)
                    reader('selection_direct_thought_offline_locked',True)
                    reader('selection_direct_thought_offline_slow_check',True)
                    reader('selection_direct_thought_offline_draft',True,link_up=True)
                    reader('selection_direct_thought_offline_draft',True,credential_state='missing_native')
                    reader('selection_direct_thought_offline_draft',True,link_up=True,credential_state='missing_web')
                    reader('selection_direct_thought_offline_draft',True,link_up=True,credential_state='pending_renewal')
                    reader('selection_direct_notebook_draft',True,credential_state='missing_native')
                    server.disconnect_signal=root/'restore-request-started'
                    server.release=threading.Event()
                    payload.update(disconnect_signal=str(server.disconnect_signal),native_source=str(native_source))
                    try:
                        calls=reader('selection_direct_thought_disconnect_restore',False)
                        assert calls==[('GET','i.weread.qq.com','/book/info'),('POST','i.weread.qq.com','/book/chapterInfos'),
                                       ('GET','i.weread.qq.com','/book/chapterdownload')],calls
                    finally:
                        server.release.set()
                    assert not native_source.exists()
                    calls=reader('selection_direct',False)
                    assert any(path=='/book/chapterdownload' for _,_,path in calls)
                    native_source.write_bytes(native_raw)
                    reader('selection_direct_thought_offline_draft',True)
                    reader('selection_direct_thought_offline_draft',True)
                    dbs=list((root/'weread').glob('library-*.db'));assert len(dbs)==1
                    with sqlite3.connect(dbs[0]) as db:
                        raw=db.execute('SELECT body FROM native_direct_mark_source').fetchone()[0]
                        assert raw==native_raw.decode() and db.execute('SELECT count(*) FROM thought_drafts').fetchone()[0]==1
                        db.execute("UPDATE native_direct_mark_source SET body='tampered'")
                    reader('selection_direct_thought_offline_draft',True)
                    native_source.write_bytes(b'tampered')
                    reader('selection_direct_offline_missing',True)
                    reader('selection_direct_notebook_draft_missing',True)
                    with sqlite3.connect(dbs[0]) as db:
                        assert db.execute('SELECT count(*) FROM thought_drafts').fetchone()[0]==1
                        db.execute('UPDATE native_direct_mark_source SET body=?',(raw,))
                    native_source.write_bytes(native_raw)
                    calls=reader('selection_direct_thought_changed',False)
                    assert not any(path=='/review/add' for _,_,path in calls)
                    with sqlite3.connect(dbs[0]) as db:assert db.execute('SELECT count(*) FROM thought_drafts').fetchone()[0]==1
                    calls=reader('selection_direct_thought_offline_submit',False)
                    assert sum(path=='/review/add' for _,_,path in calls)==1 and server.review is not None
                    with sqlite3.connect(dbs[0]) as db:assert db.execute('SELECT count(*) FROM thought_drafts').fetchone()[0]==0
                    server.review=None
                    reader('selection_direct_thought_offline_draft',True)
                    calls=reader('selection_direct_notebook_draft_submit',False)
                    assert sum(path=='/review/add' for _,_,path in calls)==1 and server.review is not None
                print(json.dumps(dict(result='PASS',width=width,height=height,offline_requests=0,synthetic_only=True)),flush=True)
    finally:
        server.shutdown();server.server_close();thread.join()


if __name__=='__main__':
    parser=argparse.ArgumentParser();parser.add_argument('--koreader',type=Path,required=True)
    parser.add_argument('--txt',action='store_true')
    parser.add_argument('--unindexed',action='store_true')
    parser.add_argument('--alternate-source',action='store_true')
    parser.add_argument('--autosave-only',action='store_true');args=parser.parse_args()
    run(args.koreader.resolve(),args.txt,args.unindexed,args.alternate_source,args.autosave_only)
