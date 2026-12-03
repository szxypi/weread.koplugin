#!/usr/bin/env python3
"""Verify native quick-menu chapter navigation in actual KOReader widgets."""
import argparse
from http.server import ThreadingHTTPServer
import json
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import time
from urllib.parse import parse_qs, urlsplit
import test_native_full_book_runtime as fixture
from run_persistent_ui_probe import extract_candidate
from process_loss_runtime import enable_subreaper, kill_reader_session
from test_native_chapter_archive_runtime import plain_tar

def paragraph(uid,index):
    return f'Chapter {uid} native marker, paragraph {index}. Synthetic reader text for pagination.'

class Handler(fixture.Handler):
    def book_format(self):
        return 'txt' if self.server.plain_text else 'epub'

    def chapter_rows(self):
        rows = super().chapter_rows()
        if self.server.catalog_without_weights:
            for row in rows:
                row.pop('wordCount')
        return rows

    def chapter_archive(self,uid):
        if not self.server.plain_text:
            return super().chapter_archive(uid)
        manifest=json.dumps(dict(bookId='42',chapters=[dict(chapterUid=int(uid))])).encode()
        text='\ufeff'+'\r\n\t'.join(paragraph(uid,index) for index in range(1,101))
        return plain_tar([('info.txt',manifest),('chapter-body',text.encode())])

    def dispatch(self):
        target = urlsplit(parse_qs(urlsplit(self.path).query).get('url', [''])[0])
        stage = self.server.hold_stage
        if target.hostname == 'i.weread.qq.com' and (
                stage == 'catalog' and self.command == 'POST' and target.path == '/book/chapterInfos'
                or stage == 'chapter' and self.command == 'GET' and target.path == '/book/chapterdownload'):
            self.server.hold_stage = None
            self.server.hold_marker.touch()
            self.server.hold_release.wait(30)
            try:
                super().dispatch()
            except (BrokenPipeError, ConnectionResetError):
                pass
            finally:
                self.server.hold_done.set()
            return
        if (self.server.hierarchical and self.command == 'POST'
                and target.hostname == 'i.weread.qq.com' and target.path == '/book/chapterInfos'):
            incoming = json.loads(self.rfile.read(int(self.headers.get('Content-Length', 0))))
            self.server.valid &= incoming == dict(bookIds=['42'], synckeys=[0], updateTimes=[0], maxfreeIdx=[0])
            if self.server.interrupt_catalog.is_file():
                self.server.catalog_interruptions += 1
                self.send_error(429)
                return
            chapters = [dict(chapterUid=37+index, title=title, level=level, wordCount=250, price=0)
                        for index, (title, level) in enumerate((('Chapter group', 0), ('Chapter inside group', 2),
                                                               ('Chapter outside group', 0)))]
            if (self.server.resume_marker.parent / 'changed-catalog').is_file():
                chapters = chapters[1:]
            data = json.dumps({'data': [dict(bookId='42', updated=chapters)]}).encode()
            self.send_response(200)
            self.send_header('Content-Length', str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            return
        marker = self.server.interrupt_download
        if marker is not None and marker.is_file() and self.command == 'GET':
            if target.hostname == 'i.weread.qq.com' and target.path == '/book/chapterdownload':
                chapter = self.server.interrupt_chapter
                assert parse_qs(target.query).get('chapters') == [chapter if self.server.plain_text else f'0,{chapter}']
                self.server.chapters.append(chapter)
                self.server.interruptions += 1
                failure = marker.read_text()
                if failure in ('503', '521'):
                    self.send_error(int(failure))
                else:
                    self.close_connection = True
                return
        super().dispatch()

fixture.body=lambda uid: '<html><body>' + ''.join(
    f'<p>{paragraph(uid,index)}</p>'
    for index in range(1,101)) + '</body></html>'

REPO=Path(__file__).resolve().parent.parent
DRAFT_COPY_MODES=('bookmark_copy_epub','bookmark_copy_txt','highlight_copy_epub','highlight_copy_txt')
CATALOG_CHOICE_MODES=('catalog_choice_epub','catalog_choice_txt','catalog_choice_offline')
CATALOG_SELECTION_MODES=('catalog_selection_epub','catalog_selection_txt')
CHECKPOINT_FILE_MODES=('checkpoint_file_before','checkpoint_file_flush')

def frame(child,marker):
    if child.returncode:raise AssertionError(child.stdout[-6000:]+child.stderr[-6000:])
    lines=[line for line in child.stdout.splitlines() if line.startswith(marker)]
    assert len(lines)==1
    return json.loads(lines[0][len(marker):])

def verify_offline_process_loss(runtime, env, payload, profile, return_to_opening=False, backup_mode=None):
    enable_subreaper()
    command=[str(runtime/'luajit'),str(REPO/'spec/koreader/native_direct_pending_reader_probe.lua'),str(REPO)]
    marker=profile/'offline-checkpoint-ready'
    trace=profile/'offline-checkpoint.log'
    with trace.open('w') as log:
        child=subprocess.Popen(command,cwd=runtime,env=env,text=True,stdin=subprocess.PIPE,
                               stdout=log,stderr=subprocess.STDOUT,start_new_session=True)
        try:
            child.stdin.write(json.dumps(dict(payload,stage='crash_checkpoint',return_to_opening=return_to_opening,
                                              backup_mode=backup_mode)))
            child.stdin.close()
            deadline=time.monotonic()+105
            while not marker.is_file():
                if child.poll() is not None or time.monotonic()>=deadline:
                    raise AssertionError(trace.read_text()[-6000:])
                time.sleep(.05)
            positions=json.loads(marker.read_text())
            assert positions.keys()=={'anchor','reminder'}
            assert all(isinstance(value,str) and 1<=len(value)<=4096 for value in positions.values())
        finally:
            if child.poll() is None:
                kill_reader_session(child)
        assert child.returncode==-9,'reader exited without the isolated crash'
    if backup_mode:
        home_command=[str(runtime/'luajit'),str(REPO/'spec/koreader/native_home_resume_probe.lua'),str(REPO)]
        mode='checkpoint_no_sidecar'
        reopened=subprocess.run(home_command,input=json.dumps(dict(path=payload['first'],mode=mode,**positions)),
                                text=True,env=env,cwd=runtime,capture_output=True,timeout=120)
        assert frame(reopened,'WEREAD_NATIVE_HOME=')==dict(ok=True,mode=mode,network_blocked=True)
        label=f'{backup_mode} checkpoint and missing KOReader position'
    else:
        reopened=subprocess.run(command,input=json.dumps(dict(payload,stage='crash_reopen',**positions)),
                                text=True,env=env,cwd=runtime,capture_output=True,timeout=120)
        assert frame(reopened,'WEREAD_DIRECT_PENDING_READER=')==dict(ok=True,stage='crash_reopen',network_blocked=True)
        label='return to the opening page with an older reminder' if return_to_opening else 'timed offline checkpoint'
    print(f'PASS: {label}, SIGKILL, and exact restoration at '
          f'{env["EMULATE_READER_W"]}x{env["EMULATE_READER_H"]}',flush=True)

def run(runtime, selected=None):
    server=ThreadingHTTPServer(('127.0.0.1',0),Handler)
    thread=threading.Thread(target=server.serve_forever,daemon=True);thread.start()
    try:
        with tempfile.TemporaryDirectory(prefix='weread-native-nav-package-',dir='/dev/shm') as package_dir:
            candidate=Path(package_dir)/'candidate.zip'
            subprocess.run(['bash',str(REPO/'scripts/package_release.sh'),str(candidate)],cwd=REPO,check=True,capture_output=True)
            run_cases(runtime,server,candidate,selected)
        print('PASS: selected native navigation and resume cases at both sizes')
    finally:
        server.shutdown();server.server_close();thread.join()

def run_cases(runtime,server,candidate,selected):
        modes = selected or ('disconnect_catalog','disconnect_chapter','gap_online','legacy','two','gap','online',
                             'full','copies','saved_picker','adjacent_resume','adjacent_recovery','reconnect_busy','catalog_recovery_epub','catalog_recovery_txt',
                             'search_recovery_epub','search_recovery_txt','search_return',*CATALOG_CHOICE_MODES,*CATALOG_SELECTION_MODES)
        for width,height,dpi in ((600,800,167),(1264,1680,300)):
            for mode in modes:
                with tempfile.TemporaryDirectory(prefix='weread-native-nav-',dir='/dev/shm') as root:
                    xdg=Path(root)/'xdg';xdg.mkdir(mode=0o700)
                    env=dict(os.environ,KO_HOME=root,XDG_RUNTIME_DIR=str(xdg),LD_LIBRARY_PATH=str(runtime/'libs'),
                        SDL_VIDEODRIVER='dummy',EMULATE_READER='1',EMULATE_BW_SCREEN='1',EMULATE_BB_TYPE='BB8',
                        EMULATE_READER_W=str(width),EMULATE_READER_H=str(height),EMULATE_READER_DPI=str(dpi),WEREAD_SYNTHETIC='1')
                    credentials=dict(vid='12345678',accessToken='synthetic-access',refreshToken='synthetic-refresh',
                                     deviceId='eink334691225'+'0'*19)
                    endpoint='http://127.0.0.1:'+str(server.server_port)
                    disconnected=mode in ('disconnect_catalog','disconnect_chapter')
                    recover_selection=mode in CATALOG_SELECTION_MODES
                    catalog_choice=mode in CATALOG_CHOICE_MODES or recover_selection
                    idle_offline=mode=='catalog_choice_offline'
                    server.hold_stage=None
                    server.resume=server.expired=False;server.resume_marker=Path(root)/'resume';server.chapters=[]
                    server.valid=True;server.leaked=False;server.image_requests=server.tar_requests=0
                    server.interrupt_download=Path(root)/'interrupt-download' if catalog_choice or mode in ('online','gap_online') else None
                    server.interrupt_chapter='38' if catalog_choice or mode=='gap_online' else '37'
                    server.interruptions=0
                    server.interrupt_catalog=Path(root)/'interrupt-catalog'
                    server.catalog_interruptions=0
                    server.hierarchical=disconnected or catalog_choice or mode in ('online','legacy','gap_online')
                    recover_catalog=mode in ('catalog_recovery_epub','catalog_recovery_txt')
                    recover_search=mode in ('search_recovery_epub','search_recovery_txt')
                    search_return=mode=='search_return'
                    recover_draft=mode in DRAFT_COPY_MODES
                    server.plain_text=(mode in ('bookmark_drafts_txt','highlight_drafts_txt','catalog_recovery_txt','search_recovery_txt')
                                       or (recover_draft or catalog_choice) and mode.endswith('_txt'))
                    server.catalog_without_weights=mode=='catalog_recovery_txt'
                    drafts=mode in ('bookmark_drafts','bookmark_drafts_txt','highlight_drafts_epub','highlight_drafts_txt') or recover_draft
                    saved_picker=mode=='saved_picker'
                    recover_adjacent=mode=='adjacent_recovery'
                    installed=(mode in ('full','adjacent_resume','reconnect_busy','saved_picker') or recover_adjacent
                               or mode.startswith('checkpoint') or drafts or recover_catalog or recover_search or search_return)
                    payload=dict(credentials=credentials,mock_endpoint=endpoint,mode='full' if installed else mode,plugin_profile=installed)
                    if recover_search:
                        payload['search_recovery']=True
                    if recover_draft:
                        payload['draft_copies']=True
                    if saved_picker:
                        payload['saved_picker']=True
                    if installed or disconnected or catalog_choice or mode in ('online','legacy','gap_online','gap','copies'):
                        (Path(root)/'settings').mkdir();(Path(root)/'plugins').mkdir()
                        extract_candidate(candidate,Path(root)/'plugins')
                    child=subprocess.run([str(runtime/'luajit'),str(REPO/'spec/koreader/native_direct_nav_prepare.lua'),str(REPO)],
                        input=json.dumps(dict(payload,mode='gap_online') if disconnected or catalog_choice else payload),
                        text=True,env=env,cwd=runtime,capture_output=True,timeout=150)
                    saved=frame(child,'WEREAD_DIRECT_NAV_PREPARED=')
                    assert '37' in saved and (('38' in saved)==(installed or mode in ('two','copies')))
                    assert ('39' in saved)==(disconnected or catalog_choice or mode in ('gap','gap_online'))
                    if drafts:
                        command=[str(runtime/'luajit'),str(REPO/'spec/koreader/native_direct_mark_draft_probe.lua'),str(REPO)]
                        options=dict(first=saved['37'],second=saved['38'],highlight=mode.startswith('highlight_'))
                        child=subprocess.run(command,input=json.dumps(dict(options,stage='save')),text=True,
                                             env=env,cwd=runtime,capture_output=True,timeout=100)
                        result=frame(child,'WEREAD_BOOKMARK_DRAFT=')
                        assert result.get('ok') and result.get('anchor')
                        if recover_draft:
                            original=Path(saved['37'])
                            original.write_bytes(original.read_bytes()+b'corrupt')
                            options.update(alternate=saved['draft_alternate'],unusable=saved['draft_unusable'])
                        child=subprocess.run(command,input=json.dumps(dict(options,stage='notebook',anchor=result['anchor'])),
                                             text=True,env=env,cwd=runtime,capture_output=True,timeout=125)
                        notebook=frame(child,'WEREAD_BOOKMARK_DRAFT=')
                        if recover_draft:
                            assert notebook==dict(ok=True,network_blocked=True,notebook=True,alternate=True)
                            assert server.chapters==['37','37','38'] and server.valid and not server.leaked
                            print(f'PASS: {mode} located from the verified notebook copy at {width}x{height}',flush=True)
                            continue
                        assert notebook==dict(ok=True,network_blocked=True,notebook=True)
                        child=subprocess.run(command,input=json.dumps(dict(options,stage='reopen',anchor=result['anchor'])),
                                             text=True,env=env,cwd=runtime,capture_output=True,timeout=100)
                        assert frame(child,'WEREAD_BOOKMARK_DRAFT=')==dict(ok=True,network_blocked=True,cross_chapter=True)
                        assert server.chapters==['37','38'] and server.valid and not server.leaked
                        print(f'PASS: {mode} at {width}x{height}',flush=True)
                        continue
                    if mode=='adjacent_resume':
                        for stage,path in (('adjacent_close',saved['37']),('reopen',saved['38'])):
                            child=subprocess.run([str(runtime/'luajit'),str(REPO/'spec/koreader/native_home_resume_probe.lua'),str(REPO)],
                                input=json.dumps(dict(mode=stage,path=path,alternative=saved['38'])),text=True,env=env,cwd=runtime,
                                capture_output=True,timeout=150)
                            assert frame(child,'WEREAD_NATIVE_HOME=')==dict(ok=True,mode=stage,network_blocked=True)
                        assert server.chapters==['37','38'] and server.valid and not server.leaked
                        continue
                    payload.update(first=saved['37'],second=saved.get('38'),missing_copy=saved.get('missing_copy'),last=saved.get('39'))
                    if not disconnected and not catalog_choice and mode not in ('online','legacy','gap_online'):payload.pop('credentials')
                    if mode=='reconnect_busy':
                        child=subprocess.run([str(runtime/'luajit'),str(REPO/'spec/koreader/native_direct_pending_reader_probe.lua'),str(REPO)],
                            input=json.dumps(dict(payload,stage=mode)),text=True,env=env,cwd=runtime,capture_output=True,timeout=180)
                        assert frame(child,'WEREAD_DIRECT_PENDING_READER=')==dict(ok=True,stage=mode,network_blocked=True)
                        assert server.chapters==['37','38'] and server.valid and not server.leaked
                        print(f'PASS: busy reconnect kept the local reminder and cancelled a stale page at {width}x{height}',flush=True)
                        continue
                    if mode in CHECKPOINT_FILE_MODES:
                        child=subprocess.run([str(runtime/'luajit'),str(REPO/'spec/koreader/native_direct_pending_reader_probe.lua'),str(REPO)],
                            input=json.dumps(dict(payload,stage=mode)),text=True,env=env,cwd=runtime,capture_output=True,timeout=120)
                        positions=frame(child,'WEREAD_CHECKPOINT_FILE=')
                        assert frame(child,'WEREAD_DIRECT_PENDING_READER=')==dict(ok=True,stage=mode,network_blocked=True)
                        assert positions.keys()=={'anchor','reminder'} and positions['anchor']==positions['reminder']
                        reopened=subprocess.run([str(runtime/'luajit'),str(REPO/'spec/koreader/native_home_resume_probe.lua'),str(REPO)],
                            input=json.dumps(dict(path=payload['first'],mode='checkpoint_no_sidecar',**positions)),
                            text=True,env=env,cwd=runtime,capture_output=True,timeout=120)
                        assert frame(reopened,'WEREAD_NATIVE_HOME=')==dict(ok=True,mode='checkpoint_no_sidecar',network_blocked=True)
                        assert server.chapters==['37','38'] and server.valid and not server.leaked
                        print(f'PASS: {mode} kept the verified reminder and Home backup through reopen at {width}x{height}',flush=True)
                        continue
                    if mode.startswith('checkpoint'):
                        backup_modes={'checkpoint_backup':'timed','checkpoint_suspend':'suspend',
                                      'checkpoint_wake':'wake','checkpoint_reconnect':'reconnect'}
                        verify_offline_process_loss(runtime,env,payload,Path(root),return_to_opening=mode=='checkpoint_return',
                                                    backup_mode=backup_modes.get(mode))
                        assert server.chapters==['37','38'] and server.valid and not server.leaked
                        continue
                    if search_return:
                        command=[str(runtime/'luajit'),str(REPO/'spec/koreader/native_direct_full_reader_probe.lua'),str(REPO)]
                        child=subprocess.run(command,input=json.dumps(dict(payload,search_return=True,scroll=width==1264)),
                                             text=True,env=env,cwd=runtime,capture_output=True,timeout=120)
                        result=frame(child,'WEREAD_DIRECT_SEARCH_RETURN=')
                        assert result['replacement_refused'] and result['scope_refused'] and result['requests']==0
                        child=subprocess.run(command,input=json.dumps(dict(payload,first=payload['second'],
                            search_return_reopen=result['origin'])),text=True,env=env,cwd=runtime,capture_output=True,timeout=100)
                        assert frame(child,'WEREAD_DIRECT_SEARCH_RETURN=')==dict(reopened=True,requests=0)
                        assert server.chapters==['37','38'] and server.valid and not server.leaked
                        print(f'PASS: exact offline search return after reader restart at {width}x{height}',flush=True)
                        continue
                    probe=('native_direct_full_reader_probe.lua' if mode=='full' or recover_catalog or recover_search or saved_picker or recover_adjacent
                           else 'native_direct_nav_probe.lua')
                    if recover_adjacent:
                        payload['adjacent_recovery']=True
                    if recover_catalog:
                        payload.update(catalog_recovery=True,weighted_catalog=not server.catalog_without_weights)
                    if recover_search:
                        payload.update(first=saved['current_copy'],duplicate=saved['duplicate'],other_catalog=saved['other_catalog'])
                    if saved_picker:
                        payload.update(first=saved['current_copy'],duplicate=saved['37'])
                    if disconnected:
                        server.hold_stage=mode.removeprefix('disconnect_')
                        server.hold_marker=Path(root)/'held-navigation'
                        server.hold_release,server.hold_done=threading.Event(),threading.Event()
                    child=subprocess.run([str(runtime/'luajit'),str(REPO/'spec/koreader'/probe),str(REPO)],
                        input=json.dumps(payload),text=True,env=env,cwd=runtime,capture_output=True,timeout=180)
                    if disconnected:
                        server.hold_release.set()
                        if not child.returncode: assert server.hold_done.wait(10)
                    if saved_picker:
                        assert frame(child,'WEREAD_DIRECT_SAVED_PICKER=')==dict(
                            ok=True,network_blocked=True,replacement_refused=True,late_replacement_refused=True,
                            late_scope_refused=True,requests=0)
                        assert server.chapters==['37','37','38'] and server.valid and not server.leaked
                        print(f'PASS: saved E-Ink picker rejects same-path replacements and preserves the current viewport at {width}x{height}',flush=True)
                        continue
                    if recover_adjacent:
                        assert frame(child,'WEREAD_DIRECT_ADJACENT_RECOVERY=')==dict(
                            ok=True,network_blocked=True,roundtrip=True,replacement_refused=True)
                        assert server.chapters==['37','38'] and server.valid and not server.leaked
                        print(f'PASS: offline adjacent chapter recovery and guarded dispatch at {width}x{height}',flush=True)
                        continue
                    if recover_search:
                        assert frame(child,'WEREAD_DIRECT_SEARCH_RECOVERY=')==dict(ok=True,network_blocked=True,
                            catalog_scoped=True,duplicate_opened=True,paged_resume=True,previous_hit_recovered=True,list_preserved=True,
                            open_file_preserved=True)
                        print(f'PASS: offline {mode.rsplit("_",1)[1].upper()} search, batch resume, and old result recovery at {width}x{height}',flush=True)
                    elif recover_catalog:
                        assert frame(child,'WEREAD_DIRECT_CATALOG_RECOVERY=')==dict(ok=True,network_blocked=True,
                            roundtrip=True,list_fallback=True,progress_recovered=True,conflicting_reference_recovered=True,
                            weighted_estimate=payload['weighted_catalog'])
                        print(f'PASS: offline {mode.rsplit("_",1)[1].upper()} chapter order and progress recovery at {width}x{height}',flush=True)
                    elif mode=='full':
                        assert frame(child,'WEREAD_DIRECT_FULL_READER=')==dict(ok=True,network_blocked=True,plugin_loaded=True,
                            roundtrip=True,native_page_restored=True,end_of_book=True,web_coordinates=False,offline_search=True,
                            search_cancel=True,same_chapter=True)
                        for stage in ('save','conflict_cancel_close','keep_older_on_close','reopen_replace','save','manual_conflict','save','manual_offline','discard_cancel','different','restore','manual_restore',
                                      'manual_discard','save','discard','cleared'):
                            child=subprocess.run([str(runtime/'luajit'),str(REPO/'spec/koreader/native_direct_pending_reader_probe.lua'),str(REPO)],
                                input=json.dumps(dict(payload,stage=stage)),text=True,env=env,cwd=runtime,capture_output=True,timeout=180)
                            assert frame(child,'WEREAD_DIRECT_PENDING_READER=')==dict(ok=True,stage=stage,network_blocked=True)
                        verify_offline_process_loss(runtime,env,payload,Path(root))
                    else:
                        result=frame(child,'WEREAD_DIRECT_NAV_RESULT=')
                        assert result['ok'] and result['mode']==mode
                        if mode=='online':assert result['path']==saved['missing_copy'] and Path(result['path']).is_file()
                        if mode=='legacy':assert result['path']!=saved['37'] and Path(result['path']).is_file()
                        if mode=='gap_online':assert result['path']==saved['39']
                        if disconnected:
                            assert result['path']==saved['39'] and result['network_blocked']
                            print(f'PASS: {mode} cancelled the live request and opened a saved chapter at {width}x{height}',flush=True)
                        if recover_selection:
                            assert result['path']==saved['39'] and result['selection_recovered']
                            assert server.chapters==['37','39'] and server.valid and not server.leaked, 'the catalog choice redownloaded a verified local chapter'
                            print(f'PASS: {mode} scoped catalog selection recovery at {width}x{height}',flush=True)
                            continue
                        if catalog_choice:
                            assert result['path']==saved['39'] and result['network_blocked'] and result['filter_survived_outage']
                            assert Path(saved['39']).with_name('catalog.txt').exists()==idle_offline
                            print(f'PASS: {mode} kept the filter and focus through an outage, then opened offline at {width}x{height}',flush=True)
                        if mode=='copies':
                            assert result['path']==saved['missing_copy']
                            payload['choose']='complete'
                            damaged=Path(saved['missing_copy'])
                            original=damaged.read_bytes()
                            child=subprocess.run([str(runtime/'luajit'),str(REPO/'spec/koreader'/probe),str(REPO)],
                                input=json.dumps(payload),text=True,env=env,cwd=runtime,capture_output=True,timeout=180)
                            assert frame(child,'WEREAD_DIRECT_NAV_RESULT=')['path']==saved['38']
                            assert damaged.read_bytes()==original+b'corrupt'
                    expected={'copies':['37','38','38'],'search_recovery_epub':['37','37','38','38'],
                              'search_recovery_txt':['37','37','38','38'],
                              'online':['37','37','38','39','37'],
                              'gap':['37','39'],'gap_online':['37','39','38','38'],'disconnect_catalog':['37','39'],
                              'disconnect_chapter':['37','39','38']}.get(mode,['37','38'])
                    if catalog_choice:
                        expected=['37','39'] if idle_offline else ['37','39','38']
                    assert server.chapters==expected and server.valid and not server.leaked
                    assert server.interruptions==(int(not idle_offline) if catalog_choice else {'gap_online':2,'online':1}.get(mode,0))
                    assert server.catalog_interruptions==int(mode in ('online','legacy','gap_online'))

if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__);parser.add_argument('--koreader',type=Path,required=True)
    group=parser.add_mutually_exclusive_group()
    group.add_argument('--full-only',action='store_true')
    group.add_argument('--saved-picker-only',action='store_true')
    group.add_argument('--offline-gap-only',action='store_true')
    group.add_argument('--checkpoint-only',action='store_true')
    group.add_argument('--checkpoint-backup-only',action='store_true')
    group.add_argument('--checkpoint-file-only',action='store_true')
    group.add_argument('--adjacent-resume-only',action='store_true')
    group.add_argument('--adjacent-recovery-only',action='store_true')
    group.add_argument('--bookmark-drafts-only',action='store_true')
    group.add_argument('--highlight-drafts-only',action='store_true')
    group.add_argument('--draft-copy-only',action='store_true')
    group.add_argument('--disconnect-only',action='store_true')
    group.add_argument('--catalog-recovery-only',action='store_true')
    group.add_argument('--catalog-choice-only',action='store_true')
    group.add_argument('--catalog-selection-only',action='store_true')
    group.add_argument('--search-recovery-only',action='store_true')
    group.add_argument('--search-return-only',action='store_true')
    group.add_argument('--reconnect-busy-only',action='store_true')
    args=parser.parse_args()
    run(args.koreader.resolve(),('full',) if args.full_only else ('saved_picker',) if args.saved_picker_only
        else ('gap',) if args.offline_gap_only
        else ('adjacent_resume',) if args.adjacent_resume_only
        else ('adjacent_recovery',) if args.adjacent_recovery_only
        else ('checkpoint','checkpoint_return') if args.checkpoint_only
        else ('checkpoint_backup','checkpoint_suspend','checkpoint_wake','checkpoint_reconnect') if args.checkpoint_backup_only
        else CHECKPOINT_FILE_MODES if args.checkpoint_file_only
        else ('bookmark_drafts','bookmark_drafts_txt') if args.bookmark_drafts_only
        else ('highlight_drafts_epub','highlight_drafts_txt') if args.highlight_drafts_only
        else DRAFT_COPY_MODES if args.draft_copy_only
        else ('disconnect_catalog','disconnect_chapter') if args.disconnect_only
        else ('catalog_recovery_epub','catalog_recovery_txt') if args.catalog_recovery_only
        else CATALOG_CHOICE_MODES if args.catalog_choice_only
        else CATALOG_SELECTION_MODES if args.catalog_selection_only
        else ('search_return',) if args.search_return_only
        else ('reconnect_busy',) if args.reconnect_busy_only
        else ('search_recovery_epub','search_recovery_txt') if args.search_recovery_only else None)
