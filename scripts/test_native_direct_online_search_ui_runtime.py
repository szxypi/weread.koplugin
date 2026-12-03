#!/usr/bin/env python3
"""Exercise installed native-reader search with loopback and local fixtures."""
import argparse
from http.server import ThreadingHTTPServer
import json
import os
from pathlib import Path
import subprocess
import tempfile
import threading
from urllib.parse import parse_qs,urlsplit

from run_persistent_ui_probe import extract_candidate
import test_native_direct_position_runtime as fixture

REPO=Path(__file__).resolve().parent.parent
CASES=('same','cached','download','cancel','denied','mismatch','offline','fallback',
       'service_down','disconnect_input','offline_scan','checkpoint','checkpoint_interrupt','checkpoint_local',
       'checkpoint_fallback','checkpoint_overlap','checkpoint_damaged','target_native_down','target_web_down',
       'target_offline','target_offline_account','target_offline_no_catalog','target_offline_sibling','target_recheck_disconnect',
       'target_dispatch_replaced','target_dispatch_account','target_dispatch_disconnect',
       'resume_local','resume_online','return_online')
LOCAL_CHECKPOINT_CASES=('checkpoint_local','checkpoint_overlap','checkpoint_damaged')
OFFLINE_CROSS_CASES=('target_offline_account','target_offline_no_catalog')
DISPATCH_CASES=('target_dispatch_replaced','target_dispatch_account','target_dispatch_disconnect')


class Handler(fixture.Handler):
    def dispatch(self):
        target=urlsplit(parse_qs(urlsplit(self.path).query).get('url',[''])[0])
        native_info=('GET','i.weread.qq.com','/book/info')
        if self.server.locating and self.server.case=='target_recheck_disconnect' and \
                (self.command,target.hostname,target.path)==native_info and self.server.calls.count(native_info)==1:
            self.server.calls.append(native_info)
            self.server.hold_marker.touch()
            self.server.release_recheck.wait(30)
            return
        outage={
            'target_native_down': ('i.weread.qq.com', '/book/info'),
            'target_web_down': ('weread.qq.com', '/web/book/chapter/e_0'),
        }.get(self.server.case)
        if self.server.locating and outage == (target.hostname, target.path):
            self.server.calls.append((self.command,target.hostname,target.path))
            self.server.outage_count += 1
            self.send_error(503)
            return
        if target.hostname=='weread.qq.com' and target.path=='/web/book/search_v2':
            query=parse_qs(target.query);self.server.calls.append((self.command,target.hostname,target.path))
            self.server.valid &= self.command=='GET' and query.get('bookId')==['42'] and query.get('keyword')==[self.server.keyword]
            if self.server.case=='service_down':
                self.send_error(503)
                return
            uid=self.server.uid
            if self.server.plain_text:
                raw=fixture.TXT if uid=='37' else fixture.TXT2
                first=fixture.txt_offset(raw.removeprefix('\ufeff'),self.server.keyword)
            else:
                raw=fixture.BODY if uid=='37' else fixture.BODY2
                first=raw.index(self.server.keyword)
            last=first+len(self.server.keyword)
            data=json.dumps(dict(scrollDownHasMore=0,results=[dict(chapterUid=int(uid),posBegin=first,posEnd=last,
                text=self.server.keyword,matchWords=[dict(word=self.server.keyword,posBegin=first,posEnd=last)])])).encode()
            self.send_response(200);self.send_header('Content-Length',str(len(data)));self.end_headers();self.wfile.write(data);return
        if target.hostname=='weread.qq.com' and target.path=='/web/book/chapterInfos':
            request=json.loads(self.rfile.read(int(self.headers['Content-Length'])))
            self.server.calls.append((self.command,target.hostname,target.path));self.server.valid &= request==dict(bookIds=['42'])
            rows=[dict(chapterUid=37,chapterIdx=1,title='First chapter',wordCount=500),
                  dict(chapterUid=38,chapterIdx=2,title='Second chapter',wordCount=500)]
            data=json.dumps(dict(data=[dict(bookId='42',updated=rows)])).encode()
            self.send_response(200);self.send_header('Content-Length',str(len(data)));self.end_headers();self.wfile.write(data);return
        return super().dispatch()


def frame(child,marker):
    if child.returncode:raise AssertionError(child.stdout[-6000:]+child.stderr[-6000:])
    lines=[line for line in child.stdout.splitlines() if line.startswith(marker)];assert len(lines)==1
    return json.loads(lines[0][len(marker):])


def main():
    parser=argparse.ArgumentParser();parser.add_argument('--koreader',type=Path,required=True)
    parser.add_argument('--case',choices=CASES,action='append');parser.add_argument('--txt',action='store_true')
    parser.add_argument('--candidate',type=Path,help='use an existing release archive')
    args=parser.parse_args();runtime=args.koreader.resolve()
    server=ThreadingHTTPServer(('127.0.0.1',0),Handler);server.plain_text=args.txt
    thread=threading.Thread(target=server.serve_forever,daemon=True);thread.start()
    try:
        with tempfile.TemporaryDirectory(prefix='weread-online-native-ui-package-',dir='/dev/shm') as package:
            candidate=args.candidate or Path(package)/'candidate.zip'
            if not args.candidate:
                subprocess.run(['bash',str(REPO/'scripts/package_release.sh'),str(candidate)],cwd=REPO,check=True,capture_output=True)
            for width,height,dpi in ((600,800,167),(1264,1680,300)):
                for case in args.case or CASES:
                    with tempfile.TemporaryDirectory(prefix='weread-online-native-ui-',dir='/dev/shm') as root:
                        xdg=Path(root)/'xdg';xdg.mkdir(mode=0o700);(Path(root)/'settings').mkdir();(Path(root)/'plugins').mkdir()
                        extract_candidate(candidate,Path(root)/'plugins')
                        env=dict(os.environ,KO_HOME=root,XDG_RUNTIME_DIR=str(xdg),LD_LIBRARY_PATH=str(runtime/'libs'),
                            SDL_VIDEODRIVER='dummy',EMULATE_READER='1',EMULATE_BW_SCREEN='1',EMULATE_BB_TYPE='BB8',
                            EMULATE_READER_W=str(width),EMULATE_READER_H=str(height),EMULATE_READER_DPI=str(dpi),WEREAD_SYNTHETIC='1')
                        credentials=dict(vid='12345678',accessToken='synthetic-access',refreshToken='synthetic-refresh',
                            deviceId='eink334691225'+'0'*19)
                        payload=dict(credentials=credentials,mock_endpoint='http://127.0.0.1:'+str(server.server_port),case=case,
                            mode='cross_cached' if case in ('cached','target_native_down','resume_local','resume_online','return_online',
                                                           *OFFLINE_CROSS_CASES,*DISPATCH_CASES)
                            else 'cross_denied' if case=='denied' else 'cross_download',
                            alternate_source=case=='target_offline_sibling',scroll=width==1264)
                        server.case=case
                        server.locating=False;server.outage_count=0
                        server.mode='cross_denied' if case=='denied' else 'match';server.calls=[];server.valid=True;server.leaked=False
                        if case!='offline_scan':
                            prepare=subprocess.run([str(runtime/'luajit'),str(REPO/'spec/koreader/native_direct_position_prepare.lua'),str(REPO)],
                                input=json.dumps(payload),text=True,env=env,cwd=runtime,capture_output=True,timeout=120)
                            ready=frame(prepare,'WEREAD_POSITION_PREPARED=');payload.update(path=ready['path'],second=ready.get('second'))
                        uid='37' if case in ('same','mismatch','offline','disconnect_input','service_down','fallback',
                                            'target_web_down','target_offline','target_offline_sibling','target_recheck_disconnect') else '38'
                        keyword='Unique paragraph 0100' if uid=='37' else 'Target paragraph 0100'
                        if case in (*LOCAL_CHECKPOINT_CASES,'checkpoint_fallback'):keyword='paragraph 0100'
                        payload.update(uid=uid,keyword=keyword);server.uid,server.keyword=uid,keyword
                        if case.startswith('checkpoint'):
                            payload.update(checkpoint_raw=fixture.TXT2 if args.txt else fixture.BODY2,
                                           checkpoint_format='web_txt' if args.txt else 'web_xhtml')
                        server.mode='cross_denied' if case=='denied' else 'mismatch' if case=='mismatch' else 'match'
                        server.calls=[];server.locating=True
                        if case=='target_offline_sibling':
                            sidecar='native-plain-source.txt' if args.txt else 'native-source.txt'
                            assert Path(payload['second']).with_name(sidecar).is_file()
                            Path(payload['path']).with_name(sidecar).unlink()
                        server.hold_marker=Path(root)/'target-recheck-held'
                        server.release_recheck=threading.Event()
                        try:
                            child=subprocess.run([str(runtime/'luajit'),str(REPO/'spec/koreader/native_direct_online_search_ui_probe.lua'),str(REPO)],
                                input=json.dumps(payload,ensure_ascii=False),encoding='utf-8',env=env,cwd=runtime,capture_output=True,timeout=240)
                        finally:
                            server.release_recheck.set()
                        result=frame(child,'WEREAD_NATIVE_ONLINE_UI=');assert result['ok'] and result['case']==case
                        if case=='return_online':
                            assert result['departure']['target']==ready['second']
                            calls=list(server.calls)
                            search=('GET','weread.qq.com','/web/book/search_v2')
                            assert calls.count(search)==1,calls
                            reopened=subprocess.run([str(runtime/'luajit'),str(REPO/'spec/koreader/online_search_return_reopen.lua'),str(REPO)],
                                input=json.dumps(result['departure']),text=True,env=env,cwd=runtime,capture_output=True,timeout=120)
                            assert frame(reopened,'WEREAD_ONLINE_SEARCH_RETURN=')==dict(reopened=True,replacement_refused=True,requests=0)
                            assert server.calls==calls,server.calls
                            print(f'PASS: online native search returned to the original page after an offline restart at {width}x{height}',flush=True)
                        elif case in ('resume_local','resume_online'):
                            assert result['closed_for_resume']
                            calls=list(server.calls)
                            if case=='resume_online':
                                search=('GET','weread.qq.com','/web/book/search_v2')
                                assert calls and calls[-1]==search and calls.count(search)==1,calls
                            else:
                                assert not calls
                            reopened=subprocess.run([str(runtime/'luajit'),str(REPO/'spec/koreader/native_home_resume_probe.lua'),str(REPO)],
                                input=json.dumps(dict(path=ready['second'],mode='reopen_reconnect_retry')),
                                text=True,env=env,cwd=runtime,capture_output=True,timeout=180)
                            assert frame(reopened,'WEREAD_NATIVE_HOME=')==dict(ok=True,mode='reopen_reconnect_retry',network_blocked=True)
                            assert server.calls==calls,server.calls
                            print(f'PASS: {case} preserved the chapter and page after closing at {width}x{height}',flush=True)
                        elif case=='offline_scan':
                            assert result['chapters']==40 and result['cancel_resume'] and result['last_hit_visible'] and not server.calls
                            print(json.dumps(dict(width=width,height=height,**result),sort_keys=True),flush=True)
                            assert 1<result['workers']<41 and result['redraws']==1 and result['busy_redraws']==0
                            assert result['scan_archive_reads']==result['locate_archive_reads']==1
                        elif case in ('offline','fallback','disconnect_input','service_down'):
                            assert result['offline_fallback']
                            if case in ('offline','disconnect_input'):assert not server.calls
                            if case=='service_down':
                                assert [path for _,_,path in server.calls].count('/web/book/search_v2')==1
                        elif case in LOCAL_CHECKPOINT_CASES:
                            assert result['visible'] and result['cross'] and result['checkpoint_kept'] and not server.calls
                        elif case=='cancel':assert result['cancelled']
                        elif case=='denied':assert result['denied']
                        elif case=='mismatch':assert result['blocked']
                        elif case.startswith('checkpoint'):
                            assert result['visible'] and result['cross'] and result['checkpoint_kept']
                            search=('GET','weread.qq.com','/web/book/search_v2')
                            assert server.calls and server.calls[-1]==search and server.calls.count(search)==1,server.calls
                        elif case in (*OFFLINE_CROSS_CASES,'target_offline_sibling'):
                            assert result['visible'] and result['cross']==(case in OFFLINE_CROSS_CASES)
                            search=('GET','weread.qq.com','/web/book/search_v2')
                            assert server.calls and server.calls[-1]==search and server.calls.count(search)==1,server.calls
                            if case=='target_offline_no_catalog':
                                assert not any(Path(payload[name]).with_name('catalog.txt').exists() for name in ('path','second'))
                                print(f'PASS: offline cross-chapter search after losing both chapter records at {width}x{height}',flush=True)
                        elif case=='target_recheck_disconnect':
                            assert result['visible'] and not result['cross'] and server.hold_marker.is_file()
                            assert server.calls.count(('GET','i.weread.qq.com','/book/info'))==2
                            assert server.calls[-1]==('GET','i.weread.qq.com','/book/info'),server.calls
                        elif case in DISPATCH_CASES:
                            search=('GET','weread.qq.com','/web/book/search_v2')
                            assert server.calls.count(search)==1,server.calls
                            if case!='target_dispatch_disconnect':
                                assert result['blocked'] and server.calls[-1]==search,server.calls
                                assert result['retried']==(case=='target_dispatch_replaced')
                            else:
                                assert result['visible'] and result['cross'] and result['resolved_offline']
                            print(f'PASS: {case} at {width}x{height}',flush=True)
                        elif case.startswith('target_'):
                            assert result['visible'] and result['cross']==(case=='target_native_down')
                            last={'target_native_down':'/book/info','target_web_down':'/web/book/chapter/e_0',
                                  'target_offline':'/web/book/search_v2'}[case]
                            assert server.outage_count==int(case!='target_offline') and server.calls[-1][2]==last,server.calls
                            if case=='target_offline':
                                assert server.calls.count(('GET','weread.qq.com','/web/book/search_v2'))==1,server.calls
                        else:assert result['visible'] and result['cross']==(case!='same')
                        assert server.valid and not server.leaked
                        assert not any(path in ('/web/book/read','/book/read','/book/addBookmark','/review/add') for _,_,path in server.calls)
                        if case in ('cancel','denied'):
                            assert not any(path=='/book/chapterdownload' for _,_,path in server.calls)
        print('PASS: installed native-reader search at both screen sizes')
    finally:server.shutdown();server.server_close();thread.join()


if __name__=='__main__':main()
