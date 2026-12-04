package.path='./?.lua;'..package.path
local UI={}
function UI:show(value) self.top=value end
function UI:close(value) if value.onCloseWidget then value:onCloseWidget() end end
package.preload['ui/uimanager']=function() return UI end
local inode,full_change=1,1
package.preload['libs/libkoreader-lfs']=function() return {attributes=function(path)
    return {mode='file',dev=1,ino=inode,size=4096,modification=1,change=path=='/full.epub' and full_change or 1}
end} end
package.preload['ui/widget/confirmbox']=function() return {new=function(_self,value) return value end} end
package.preload['weread.lib.plugin_util']=function() return {tr=function(value) return value end} end
local scope_valid=true
package.preload['weread.ui.page_scope']=function() return {capture=function() return function() return scope_valid end end} end
local read_in_worker
package.preload['weread.lib.content']=function() return {
    load_catalog_cache=function() error('file choice depended on the catalog') end,
} end
local identity=string.rep('a',64);local raw_hash=string.rep('b',64)
local cached_valid=true
local valid_path
package.preload['weread.lib.cached_book_search']=function() return {snapshot=function(path)
    if not cached_valid or valid_path and valid_path~=path then return nil end
    return {identity={file_id=identity},record={raw_sha256=raw_hash,format='web_xhtml'}}
end} end
local Source=require('weread.lib.position_source')
local original_metadata=Source.document_metadata
local document_valid=true
Source.document_metadata=function()
    if not document_valid then return nil end
    return {identity={file_id=identity},record={raw_sha256=raw_hash,format='web_xhtml'}}
end
local worker
package.preload['weread.lib.memory_worker']=function() return {new=function()
    local instance={}
    function instance:start(task,callback) self.task,self.callback=task,callback;worker=self;return true end
    function instance:cancel() self.cancelled=true end
    function instance:complete() self.callback(self.task()) end
    return instance
end} end
local Hint=require('weread.lib.unindexed_resume')
local M=require('weread.ui.unindexed_resume')
local owner=string.rep('c',20);local account=owner;local epoch=4;local auth={vid='41',epoch=4}
local point={book_id='41',chapter_uid='2',file_id=identity,raw_sha256=raw_hash,
    basis='filtered_xhtml_utf16',upload_verified=false}
local hint=assert(Hint.make(point,'41',owner,epoch))
local book={book_id='41',cached_chapters={['2']='/chapter.epub'},unindexed_resume=hint}
local host={settings={},library_db={},ui={},_reader_session_gen=0,client={}}
function host.settings:get(key,default) if key=='auth_epoch' then return epoch end;return default end
function host.settings:get_book() return book end
function host.settings:get_auth_scope() return auth end
function host.settings:auth_scope_matches(value) return value==auth end
function host.library_db:accountKey() return account end
function host.library_db:getChapters() error('file choice read the SQLite catalog') end
function host:showBusy(_message,cancel) self.busy_message={cancel=cancel} end
function host:closeBusy() self.busy_message=nil end
function host:showInfo(message) self.info=message end
local while_closing
function host:openFile(path,callback,_book,_resume,options)
    local guard=options and options.dispatch_guard
    if guard and not guard(false) then return false end
    self.discovery_epoch=(self.discovery_epoch or 0)+1
    if while_closing then while_closing() end
    if guard and not guard(true) then return false end
    self.opened=path;self.receive=callback
end
function host:openCachedReading(_book,_view,_origin,options) self.fallback=options;return true end
local checks=0
local function expect(value,label) checks=checks+1;assert(value,label) end
expect(M.start(host,book,hint,{'/chapter.epub'}),'verification did not start')
expect(host.busy_message and not host.opened,'opening was not deferred')
worker:complete()
expect(host.opened=='/chapter.epub' and host.receive and not host.busy_message,'verified chapter did not open')
local frame={local_only=true};local next_host={ui={document={file='/chapter.epub'}},settings=host.settings,
    library_db=host.library_db,progress_sync={navigation_generation=1,chapter_navigation_generation=0},detectWeReadBook=function() return '41' end,
    showInfo=host.showInfo}
next_host.progress_sync.begin_file_resume=function(_self,options)
    assert(options.reuse_local_page);return frame
end
next_host.progress_sync.finish_file_resume=function(_self,value,applied) return value==frame and not applied end
expect(host.receive{weread=next_host,document=next_host.ui.document}==true,'new reader did not retain the local-only sync gate')
expect(host.receive{weread=next_host,document=next_host.ui.document}==false,'reader handoff was reusable')
host.opened=nil
expect(M.start(host,book,hint,{'/chapter.epub'}),'replacement check did not start')
local checked=worker.task();inode=2;worker.callback(checked);inode=1
expect(not host.opened and not host._unindexed_resume_job and host.info=='Reading position or cache changed. Please try again.',
    'a replaced EPUB was opened after verification')
for _,change in ipairs({'archive','hint','account','reader'}) do
    expect(M.start(host,book,hint,{'/chapter.epub'}),change..' dispatch check did not start')
    local ui=host.ui
    while_closing=function()
        if change=='archive' then inode=2
        elseif change=='hint' then book.unindexed_resume=nil
        elseif change=='account' then account=string.rep('d',20)
        else host.ui={} end
    end
    worker:complete()
    inode,account,host.ui,book.unindexed_resume=1,owner,ui,hint
    while_closing=nil
    expect(not host.opened and not host._unindexed_resume_job,change..' changed during close but reached the reader')
end
expect(M.start(host,book,hint,{'/chapter.epub'}),'replacement handoff check did not start')
worker:complete()
inode=2
expect(host.receive{weread=next_host,document=next_host.ui.document}==false,'a replaced EPUB inherited the old position frame')
inode=1;host.opened=nil
expect(M.start(host,book,hint,{'/chapter.epub'}),'sleep check did not start')
local sleeping=worker
host._weread_suspended=true;M.view_changed(host);host._weread_suspended=nil
sleeping:complete()
expect(not host.opened and sleeping.cancelled and not host.busy_message,'sleep let a stale result open the reader')
local page=1
host.ui.document={file='/current.epub',getCurrentPage=function() return page end,
    getCurrentPos=function() return 0 end,getPageXPointer=function(_,value) return 'page-'..value end,
    getNormalizedXPointer=function(_,value) return value end}
expect(M.start(host,book,hint,{'/chapter.epub'}),'viewport check did not start')
local previous_page=worker
page=2;M.view_changed(host);previous_page:complete();host.ui.document=nil
expect(not host.opened and previous_page.cancelled and not host.busy_message,'page change kept stale chapter verification')
expect(M.start(host,book,hint,{'/chapter.epub'}),'changed-session verification did not start')
local changing=worker;epoch=5;changing:complete();epoch=4
expect(not host.opened and not host._unindexed_resume_job,'changed login epoch retained stale work')
expect(M.start(host,book,hint,{'/chapter.epub'}),'changed-hint verification did not start')
changing=worker;book.unindexed_resume.raw_sha256=string.rep('f',64);changing:complete()
book.unindexed_resume.raw_sha256=raw_hash
expect(not host.opened and not host._unindexed_resume_job,'a changed stored chapter accepted a stale result')
expect(M.start(host,book,hint,{'/chapter.epub'}),'post-open recheck did not start');worker:complete()
document_valid=false
expect(host.receive{weread=next_host,document=next_host.ui.document}==false and next_host.info~=nil,
    'the newly opened document skipped source metadata rechecking')
document_valid=true;host.opened=nil
expect(M.start(host,book,hint,{'/chapter.epub'}),'changed-account verification did not start')
local old=worker;account=string.rep('d',20);old:complete();account=owner
expect(not host.opened and not host._unindexed_resume_job,'account change retained stale work')
expect(M.start(host,book,hint,{'/chapter.epub'}),'cancelled verification did not start')
old=worker;host.busy_message.cancel();old:complete()
expect(old.cancelled and not host.opened and not host._unindexed_resume_job,'cancelled work opened a file')
expect(M.start(host,book,hint,{'/chapter.epub'}),'changed-catalog verification did not start')
local catalog_changed=worker.task()
book.chapters={{chapterUid='2',wordCount=1000}}
worker.callback(catalog_changed)
expect(host.opened=='/chapter.epub' and host.receive{weread=next_host,document=next_host.ui.document},
    'a count refresh interrupted a verified file choice')
expect(M.start(host,book,hint,{'/chapter.epub'}),'late hint check did not start');worker:complete()
book.unindexed_resume=nil
expect(not host.receive{weread=next_host,document=next_host.ui.document},'opening installed a superseded local selection')
book.unindexed_resume=hint;book.chapters=nil;host.opened=nil
expect(M.start(host,book,hint,{'/chapter.epub'}),'changed-source verification did not start')
cached_valid=false;worker:complete();cached_valid=true
expect(UI.top and UI.top.ok_callback and not host.opened,'changed source did not ask before using the old position')
UI.top.ok_callback()
expect(host.fallback and host.fallback.skip_unindexed_resume and host.fallback.prefer_exact,
    'confirmed fallback did not preserve the old reading rules')
host.fallback=nil;scope_valid=true
expect(M.start(host,book,hint,{'/chapter.epub'}),'stale fallback verification did not start')
cached_valid=false;worker:complete();cached_valid=true
local old_dialog=UI.top;scope_valid=false;old_dialog.ok_callback();scope_valid=true
expect(not host.fallback,'stale confirmation opened a file');M.cancel(host)
scope_valid=true;host.opened=nil;valid_path='/full.epub'
book.cached_file='/full.epub'
book.cached_chapters['1']='/full.epub'
book.cached_chapters['3']='/full.epub'
function host:getFullBookCachePath()
    assert(read_in_worker==true,'full EPUB inspected on the interface')
    return '/full.epub'
end
expect(M.start(host,book,hint,{'/chapter.epub','/full.epub'}),'multiple-cache verification did not start')
read_in_worker=true;local matched=worker.task();read_in_worker=false
worker.callback(matched)
expect(host.opened=='/full.epub','matching full-book identity was hidden by a different chapter cache')
next_host.ui.document.file='/full.epub';full_change=2
expect(host.receive{weread=next_host,document=next_host.ui.document},
    'KOReader touching the opened full EPUB discarded its verified resume')
expect(M.start(host,book,hint,{'/chapter.epub','/full.epub'}),'replacement full-book verification did not start')
read_in_worker=true;matched=worker.task();read_in_worker=false;worker.callback(matched)
inode=2
expect(not host.receive{weread=next_host,document=next_host.ui.document},
    'the newly opened full EPUB was allowed to change identity')
next_host.ui.document.file='/chapter.epub';inode,full_change=1,1
host.opened=nil
for _,change in ipairs({'full-book','legacy-mapping'}) do
    expect(M.start(host,book,hint,{'/chapter.epub','/full.epub'}),'cache receipt check did not start')
    read_in_worker=true;matched=worker.task();read_in_worker=false
    if change=='full-book' then book.cached_full_book='/new.epub'
    else book.cached_chapters['3']=nil end
    worker.callback(matched)
    expect(not host.opened and not host._unindexed_resume_job,change..' let the stale receipt open a book')
    book.cached_full_book,book.cached_chapters['3']=nil,'/full.epub'
end
local all_copies={'/chapter.epub','/older.epub','/full.epub'}
book.cached_chapters[2]='/older.epub';valid_path='/older.epub'
expect(M.start(host,book,hint,all_copies),'verification did not accept all three cache choices')
read_in_worker=true;matched=worker.task();read_in_worker=false
worker.callback(matched)
expect(host.opened=='/older.epub','a different preferred chapter hid the exact legacy copy')
host.opened=nil
expect(M.start(host,book,hint,all_copies),'changed alternate verification did not start')
read_in_worker=true;matched=worker.task();read_in_worker=false
book.cached_chapters[2]='/new-older.epub';worker.callback(matched)
expect(not host.opened and not host._unindexed_resume_job,'an unlisted legacy copy opened after its mapping changed')
M.cancel(host);valid_path=nil;read_in_worker=nil
-- A cloud view is scoped to imported books, and remains usable with a catalog.
local imported='CB_SyntheticResume'
local imported_point={book_id=imported,chapter_uid='2',file_id=identity,raw_sha256=raw_hash,
    basis='filtered_xhtml_utf16',upload_verified=false}
local cloud_hint=assert(Hint.make(imported_point,imported,owner,epoch))
book={book_id=imported,cached_chapters={['2']='/chapter.epub'},cb_cloud_view_resume=cloud_hint}
host.opened=nil;book.chapters={{chapterUid='2',wordCount=1000}}
expect(M.start(host,book,cloud_hint,{'/chapter.epub'},{cloud_view=true}),'cloud view verification did not start')
worker:complete()
expect(host.opened=='/chapter.epub','catalog blocked the verified cloud view')
host.opened=nil
expect(M.start(host,book,cloud_hint,{'/chapter.epub'},{cloud_view=true}),'changed cloud hint verification did not start')
old=worker;book.cb_cloud_view_resume.raw_sha256=string.rep('f',64);old:complete()
book.cb_cloud_view_resume.raw_sha256=raw_hash
expect(not host.opened and not host._unindexed_resume_job,'changed cloud hint retained stale work')
expect(M.start(host,book,cloud_hint,{'/chapter.epub'},{cloud_view=true}),'changed cloud account verification did not start')
old=worker;account=string.rep('d',20);old:complete();account=owner
expect(not host.opened and not host._unindexed_resume_job,'foreign account opened cloud view')
expect(M.start(host,book,cloud_hint,{'/chapter.epub'},{cloud_view=true}),'changed cloud file verification did not start')
cached_valid=false;worker:complete();cached_valid=true
expect(UI.top and UI.top.ok_callback and not host.opened,'changed cloud file skipped fallback confirmation')
M.cancel(host)
book={book_id='41',cached_chapters={[2]='/chapter.epub'},unindexed_resume=hint}
host.opened=nil
expect(M.start(host,book,hint,{'/chapter.epub'}),'legacy numeric cache verification did not start')
worker:complete()
expect(host.opened=='/chapter.epub','legacy numeric cache key lost its exact chapter')
M.cancel(host)
-- Removing the exact string key while a worker is running must invalidate
-- the old result; a rounded numeric key for another chapter cannot replace it.
point.chapter_uid='9007199254740993'
local large_hint=assert(Hint.make(point,'41',owner,epoch))
book={book_id='41',cached_chapters={['9007199254740993']='/chapter.epub'},unindexed_resume=large_hint}
host.opened=nil
expect(M.start(host,book,large_hint,{'/chapter.epub'}),'large chapter verification did not start')
book.cached_chapters={ [9007199254740992]='/chapter.epub' }
worker:complete()
expect(not host.opened and not host._unindexed_resume_job,'rounded numeric key kept a stale chapter verification alive')

local Task=require('weread.lib.chapter_link_worker')
local original_read=Task.read
local digest=string.rep('e',64)
local link_hint=assert(Hint.make({book_id='41',chapter_uid='2',file_id=identity,render_sha256=digest,
    upload_verified=false},'41',owner,epoch))
book={book_id='41',cached_chapters={['2']='/chapter.epub'},unindexed_resume=link_hint}
local returned_digest=digest
Task.read=function(path,id,uid,file_id)
    assert(path=='/chapter.epub' and id=='41' and uid=='2' and file_id==identity and read_in_worker)
    return {sha256=returned_digest}
end
expect(M.start(host,book,link_hint,{'/chapter.epub'}),'rendered chapter verification did not start')
read_in_worker=true;matched=worker.task();read_in_worker=false
worker.callback(matched)
expect(host.opened=='/chapter.epub' and matched.valid,'a verified older EPUB was not selected')
host.opened=nil;returned_digest=string.rep('f',64)
expect(M.start(host,book,link_hint,{'/chapter.epub'}),'changed rendered chapter verification did not start')
read_in_worker=true;matched=worker.task();read_in_worker=false
worker.callback(matched)
expect(not host.opened and not matched.valid and host._unindexed_resume_job.confirm,
    'changed rendered chapter opened through the last offline link')
M.cancel(host)
Task.read=original_read
Source.document_metadata=original_metadata
print(('unindexed_resume_ui_spec: %d checks'):format(checks))
