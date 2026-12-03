package.path='./?.lua;'..package.path
local UI={tasks={},show=function(self,v) self.top=v end,close=function(_self,v) v.closed=true end,
    scheduleIn=function(self,delay,task) assert(delay>=0.1);self.tasks[task]=true end,
    unschedule=function(self,task) self.tasks[task]=nil end}
package.preload['ui/uimanager']=function() return UI end
package.preload['ui/widget/confirmbox']=function() return {new=function(_self,v) return v end} end
package.preload['weread.lib.plugin_util']=function() return {tr=function(s) return s end} end
local Target=require('weread.lib.my_mark_target')
local Bookmark=require('weread.lib.my_bookmark_target')
local Nav=require('weread.ui.my_mark_navigation')
local Open=require('weread.ui.cached_chapter_open')
local Context=require('weread.lib.source_context')
local Auth=require('weread.lib.worker_settings')
local checks=0
local function expect(value,label) checks=checks+1;assert(value,label) end
local function position() return {book_id='41',chapter_uid='2',chapter_offset=15,basis='filtered_xhtml_utf16',upload_verified=false} end
local function bound(path,read)
    path=path or '/cached.epub'
    if not read(path,{}) then return {request_id=1,error='my_mark_target/source_changed'} end
    return {file=path,position=position(),identity={book_id='41',file_id=string.rep('a',64)},request_id=1}
end
local function fixture(reader,thoughts)
    local f={valid=true,account='account',scope={},online=true,works={},starts=0,cancels=0,notices={},location={page=1},frame={},nav_generation=0}
    local owner={id='41',account=f.account,scope=f.scope,value={},thoughts=thoughts}
    local host={settings={},library_db={},ui={},_reader_session_gen=0,progress_sync={},source_navigation={}}
    host.ui.weread=host
    if reader then host.ui.document={file='/cached.epub'};host._reader_session_gen=1 end
    host.settings.get_book=function() return {book_id='41',cached_file='/cached.epub'} end
    host.settings.auth_scope_matches=function(_self,scope) return f.valid and scope==f.scope end
    host.library_db.accountKey=function() return f.account end
    host.library_db.putChapters=function() f.catalog_saved=true;return true end
    host.isNetworkOnline=function() return f.online end
    host.requireLogin=function() return f.login~=false end
    host.showInfo=function(_self,v) f.notices[#f.notices+1]=v end
    host.showBusy=function(_self,_text,cancel) host.busy_message={cancel=cancel} end
    host.closeBusy=function() host.busy_message=nil end
    host.detectWeReadBook=function() return '41' end
    host.closeWeReadUI=function() f.closed=true;Nav.cancel(host,owner) end
    host.openFile=function(_self,path,callback,_book,_current,options)
        local guard=options and options.dispatch_guard
        if guard and not guard(false) then return false end
        host:closeWeReadUI()
        if guard and not guard(true) then return false end
        f.opened=path;f.receive=callback;f.local_departure=host._local_export_departing_document
    end
    host.progress_sync.navigation_generation=0
    host.progress_sync.begin_file_resume=function(_self,options)
        f.begin=(f.begin or 0)+1;f.resume_options=options;return f.frame
    end
    host.progress_sync.finish_file_resume=function(_self,frame,applied) assert(frame==f.frame);f.finished=applied;return true end
    host.progress_sync.begin_file_resume_departure=function() f.departed=true end
    host.openSourcePosition=function(_self,target,callback) f.jumped=target;f.applied=callback;host.source_navigation.job={};return true end
    host.downloader={}
    host.downloader.start=function(_self,book,chapters,_suffix,options)
        f.downloads=(f.downloads or 0)+1;f.options=options;f.download_chapter=chapters[1];f.download_book=book
        host.downloader._active_job={};return true
    end
    host.downloader.cancelRequest=function(_self,callback)
        f.download_cancelled=callback==f.options.on_complete and host.downloader._active_job
    end
    host._my_marks_owner=owner
    Context.location=function() return f.location end
    Auth.fingerprint=function() return f.fingerprint or 'same' end
    Auth.capture=function() return function() return nil end end
    Auth.merge=function() return f.merge~=false end
    package.loaded['weread.lib.content']={ensure_reader_state=function() f.reader_read=true end,
        fetch_catalog=function() return {{chapterUid='2',title='Target',chapterIdx=2,wordCount=200}} end,
        save_catalog_cache=function() return f.save~=false end}
    f.file_stamp='1:2:3:4:5'
    Open.stamp=function() return f.file_stamp end
    if reader then
        host._weread_opened_epub={document=host.ui.document,path=host.ui.document.file,stamp=f.file_stamp}
    end
    package.loaded['weread.lib.source_archive']={read=function()
        if f.replace_on_read then f.file_stamp='1:8:3:4:5' end
        return {}
    end}
    Target.resolve=function(_,_,_,_,read) return f.missing and {error='my_mark_target/source_unavailable',request_id=1} or bound(nil,read) end
    Target.bind_file=function(path,_,_,_,read) return f.bad_download and {request_id=1,error='my_mark_target/quote_changed'} or bound(path,read) end
    package.loaded['weread.lib.memory_worker']={new=function() return {start=function(_self,task,done)
        f.starts=f.starts+1;f.works[#f.works+1]={task=task,done=done};return f.start~=false
    end,cancel=function() f.cancels=f.cancels+1 end} end}
    package.loaded['weread.lib.native_direct_note_target']={resolve_saved=function(_,settings,library,id,mark,guard)
        assert(settings==host.settings and library==host.library_db and id==owner.id and guard())
        f.native_lookups=(f.native_lookups or 0)+1
        f.native_mark=mark
        return f.native_target,f.native_error
    end}
    local function current() return f.current~=false and f.valid and f.account==owner.account end
    f.row=thoughts and {reviewId='synthetic-review',type=1,chapterUid=2,abstract='Unique selected text',content='Separate prose',range='15-35'}
        or {type=1,chapterUid=2,markText='Unique selected text',range='15-35'}
    local function start() return Nav.start(host,owner,f.row,current) end
    local function complete(index) local item=f.works[index or #f.works];item.done(item.task()) end
    return host,owner,f,start,complete
end
local host,owner,f,start,complete=fixture(true)
Bookmark.resolve=function(...) return Target.resolve(...) end
Bookmark.bind_file=function(...) return Target.bind_file(...) end
f.row={type=0,chapterUid=2,range='15',bookmarkId='synthetic-point'}
expect(start(),'bookmark without preview did not start');complete()
expect(f.jumped and f.jumped.chapter_offset==15 and f.jumped.upload_verified==false,'bookmark used wrong position path')
expect(f.resume_options.allow_missing_catalog and f.resume_options.allow_partial_combined,
    'saved bookmark could not use an independently verified local chapter')
f.applied(position())
expect(not owner.navigation and not host._read_resume_active,'bookmark retained finished navigation')
host,owner,f,start,complete=fixture(true)
f.row={type=0,chapterUid=2,range='15',bookmarkId='synthetic-point'}
local report={job={book_id=owner.id}}
function report:cancel_active_report(id)
    assert(id==self.job.book_id and not f.jumped)
    self.job=nil
end
host.read_report=report
expect(start() and report.job,'a pending reading time report blocked the local bookmark lookup')
complete()
expect(f.jumped and not report.job,'the old report was still running at the verified bookmark handoff')
host,owner,f,start,complete=fixture(true)
f.replace_on_read=true;f.online=false
report.job={book_id=owner.id};host.read_report=report
expect(start(),'a pending report blocked the offline lookup for a replaced file')
complete()
expect(not f.jumped and not f.opened and report.job,'a failed lookup stopped the reading time report')
host,owner,f,start,complete=fixture(true)
f.file_stamp='1:8:3:4:5'
expect(start(),'local lookup for an overwritten active file did not start');complete()
expect(not f.closed and not f.jumped and not f.opened and not owner.navigation and not host._read_resume_active
    and f.notices[1]=='Reading position or cache changed. Please try again.',
    'a fresh archive lookup treated the replacement as the file already open')
host,owner,f,start,complete=fixture(true)
f.frame={local_only=true,preserve_only=true,remember_partial_page=true}
expect(start(),'saved position in a registered partial EPUB did not start');complete()
expect(f.resume_options.remember_partial_page,'registered partial EPUB lost its offline reopening option')
f.applied(position())
expect(f.finished and not owner.navigation and not host._read_resume_active
    and f.notices[1]=='This page can reopen from the bookshelf. Whole-book progress sync is paused and the previous pending position is kept.',
    'the verified partial page did not show its reopening action')
host,owner,f,start,complete=fixture(true)
host.settings.get_book=function() return {book_id='41',cached_file='/other.epub'} end
expect(start(),'unregistered current document lost local lookup');complete()
expect(f.jumped and not owner.navigation and not f.resume_options.remember_partial_page,
    'an unregistered file produced an offline resume choice')
host,owner,f,start,complete=fixture(true);f.row={type=0,chapterUid=2,range='15',bookmarkId='synthetic-point'}
expect(start(),'bookmark stale guard did not start');f.row.bookmarkId='changed';complete()
expect(not f.jumped and not f.opened and not owner.navigation and not host._read_resume_active,'changed bookmark id navigated')
host,owner,f,start,complete=fixture(true)
owner.local_search,owner.search_results=true,true
f.frame.local_only=true
package.loaded['weread.lib.cached_search_target']={can_locate=function() return true end,resolve=function(...) return Target.resolve(...) end}
expect(start(),'catalog-free search result did not start');complete()
expect(f.resume_options and f.resume_options.allow_missing_catalog==true,'catalog-free handoff did not request a local-only frame')
f.applied(nil)
expect(not host._read_resume_active and f.notices[1]=='Could not locate this result. The previous bookshelf position and pending sync are preserved; update the chapter list and reopen the book before syncing.',
    'catalog-free navigation failure did not explain the paused sync')
package.loaded['weread.lib.cached_search_target']=nil
host,owner,f,start,complete=fixture(true)
owner.search_results=true
package.loaded['weread.lib.book_search_target']={can_locate=function() return true end,resolve=function(...) return Target.resolve(...) end}
expect(start(),'online search result did not start');complete()
expect(f.jumped and host._read_resume_active and not f.resume_options,'online search received the local navigation options')
host,owner,f,start,complete=fixture(true)
owner.search_results=true;f.online=false
expect(start(),'displayed search result could not start an offline lookup')
f.online=true;complete()
expect(f.jumped and host._read_resume_active and f.resume_options and f.resume_options.allow_missing_catalog
    and f.resume_options.allow_partial_combined,
    'reconnecting during an offline lookup lost its local handoff options')
package.loaded['weread.lib.book_search_target']=nil
host,owner,f,start,complete=fixture(true)
expect(start(),'reader lookup did not start');complete()
expect(f.closed and f.jumped and not f.opened and f.begin==1,'same-file jump reopened a file or lost sync gate')
expect(not owner.navigation,'same-file dispatch retained old lookup')
expect(host._read_resume_active and f.finished==nil,'navigation was accepted before native callback')
f.applied(position());expect(f.finished==true and not host._read_resume_active,'verified navigation did not save local result')
for _,verified in ipairs({true,false}) do
    local active,_,scenario,begin,finish_lookup=fixture(true)
    local origin={xpointer='original chapter page'}
    local saved={}
    active.ui.link={getCurrentLocation=function() return origin end,
        addCurrentLocationToStack=function(_self,location) saved[#saved+1]=location end}
    scenario.location={page=1,view_mode='page'}
    expect(begin(),'same-file position history lookup did not start');finish_lookup()
    expect(#saved==0,'location history changed before the renderer verified the jump')
    scenario.location={page=5,view_mode='page'}
    scenario.applied(verified and position() or nil)
    expect(#saved==(verified and 1 or 0) and (not verified or saved[1]==origin),
        'location history did not follow the verified same-file result')
end
for _,reader in ipairs({true,false}) do
    local _,active,scenario,begin=fixture(reader)
    expect(begin(),'cached lookup did not start')
    local work=scenario.works[1];local result=work.task()
    scenario.file_stamp='1:8:3:4:5'
    work.done(result)
    expect(not active.navigation and not scenario.closed and not scenario.departed and not scenario.opened and not scenario.begin,
        'cache replacement displaced the previous page')
    expect(scenario.notices[1]=='Reading position or cache changed. Please try again.','cache replacement was not explained')
end
host,owner,f,start,complete=fixture(true);f.online=false;f.replace_on_read=true
expect(start(),'cached lookup did not start');complete()
expect(not owner.navigation and not f.closed and not f.jumped and not host.busy_message,
    'a replacement during archive verification was accepted')
host,owner,f,start,complete=fixture(false);start();complete()
expect(f.opened=='/cached.epub' and f.departed and not f.jumped,'file-manager lookup did not defer navigation until open')
expect(not owner.navigation,'file handoff retained old lookup')
local next_host={ui={document={file='/cached.epub'}},settings=host.settings,library_db=host.library_db,
    progress_sync=host.progress_sync,source_navigation={},detectWeReadBook=host.detectWeReadBook,
    openSourcePosition=host.openSourcePosition,showInfo=host.showInfo}
f.file_stamp='1:2:3:4:6' -- Opening in KOReader can change ctime.
next_host._weread_opened_epub={document=next_host.ui.document,path='/cached.epub',stamp=f.file_stamp}
expect(f.receive{weread=next_host,document=next_host.ui.document}==true and f.jumped,'new reader did not accept guarded target')
expect(f.receive{weread=next_host,document=next_host.ui.document}==false,'handoff replayed')
host,owner,f,start,complete=fixture(true);host.ui.document.file='/previous.epub';start();complete()
expect(f.opened=='/cached.epub' and f.departed and f.local_departure==host.ui.document
    and not owner.navigation and not host._local_export_departing_document,
    'saved cross-file original did not protect the closing reader')
for _,change in ipairs({'file','scope'}) do
    host,owner,f,start,complete=fixture(true);host.ui.document.file='/previous.epub'
    local close=host.closeWeReadUI
    host.closeWeReadUI=function(self)
        close(self)
        if change=='file' then f.file_stamp='1:8:3:4:5' else f.valid=false end
    end
    expect(start(),'cross-file dispatch guard did not start');complete()
    expect(f.closed and not f.opened and not f.departed and not owner.navigation and host.ui.document.file=='/previous.epub',
        'a change during close was passed to the reader')
end
for _i,mode in ipairs({'account','scope','owner','snapshot','location','cancel','replacement'}) do
    host,owner,f,start,complete=fixture(true);start();local old=f.works[1]
    if mode=='account' then f.account='other' elseif mode=='scope' then f.valid=false
    elseif mode=='owner' then f.current=false elseif mode=='snapshot' then owner.value={}
    elseif mode=='location' then f.location={page=2} elseif mode=='cancel' then host.busy_message.cancel()
    else start() end
    old.done(old.task())
    expect(complete~=nil,'replacement callback missing')
    expect(not f.opened and not f.jumped,mode..' accepted an obsolete source result')
    if mode=='replacement' then expect(owner.navigation~=nil,'stale callback cancelled new lookup') end
end
for _i,mode in ipairs({'account','scope','session','book','file','generation','replaced_file'}) do
    host,owner,f,start,complete=fixture(false);start();complete()
    expect(not owner.navigation,'guarded transfer retained its former owner')
    local peer={ui={document={file='/cached.epub'}},settings=host.settings,library_db=host.library_db,
        progress_sync=host.progress_sync,source_navigation={},detectWeReadBook=host.detectWeReadBook,
        openSourcePosition=host.openSourcePosition,showInfo=host.showInfo}
    if mode=='account' then f.account='other' elseif mode=='scope' then f.valid=false
    elseif mode=='session' then host._reader_session_gen=1 elseif mode=='book' then peer.detectWeReadBook=function() return '99' end
    elseif mode=='file' then peer.ui.document.file='/wrong.epub' elseif mode=='generation' then peer.progress_sync.navigation_generation=1
    else f.file_stamp='1:8:3:4:5' end
    expect(f.receive{weread=peer,document=peer.ui.document}==false and not f.jumped,mode..' escaped handoff ownership')
end
host,owner,f,start,complete=fixture(false);f.missing=true;f.online=false;start();complete()
expect(#f.notices==1 and not f.opened and not owner.navigation,'offline failure moved or started a download')
expect(host.busy_message==nil,'offline failure kept busy message')
for _,stage in ipairs({'prompt','catalog','download'}) do
    host,owner,f,start,complete=fixture(true);host.ui.document.file='/previous.epub';f.missing=true;start();complete()
    local confirm=UI.top
    if stage~='prompt' then confirm.ok_callback() end
    local old_work=f.works[2]
    if stage=='download' then complete() end
    local notice_count=#f.notices
    f.missing,f.online=false,false;Nav.network_disconnected(host)
    if stage=='download' then
        expect(f.options.reading_cached_fallback and not f.download_cancelled and f.starts==2,
            'navigation took over downloader network handling')
        f.options.on_complete(false,'reading_unavailable')
    end
    expect(confirm.closed and owner.navigation,'disconnect did not switch '..stage..' to a local check')
    local active=owner.navigation
    if stage=='catalog' then old_work.done({book_id='41',chapters={{chapterUid=2,title='Old response'}}}) end
    if stage=='download' then f.options.on_complete(true,'/late.epub') end
    expect(owner.navigation==active and not active.task and not f.opened and #f.notices==notice_count,
        'superseded '..stage..' callback changed the local operation')
    expect(stage~='catalog' or not f.catalog_saved and not f.downloads,'a late catalog initiated a download')
    complete()
    expect(f.opened=='/cached.epub' and f.local_departure==host.ui.document and not owner.navigation and not host.busy_message,
        'disconnect during '..stage..' did not open the verified cache')
end
host,owner,f,start,complete=fixture(true);f.missing=true;start();complete();UI.top.ok_callback();complete()
f.online=false;Nav.network_disconnected(host)
expect(not f.download_cancelled and owner.navigation,'disconnect interrupted local EPUB publication')
f.options.on_complete(true,'/published.epub');owner.navigation.task();complete()
expect(f.opened=='/published.epub' and f.local_departure==host.ui.document and not owner.navigation,
    'a locally published chapter did not bind after disconnect')
host,owner,f,start,complete=fixture(false);f.missing=true;start();complete();UI.top.ok_callback()
local unrelated={};host.downloader._active_job=unrelated
host.downloader.start=function(_,_,_,_,options) f.options=options;return true end
local cancelled_request
host.downloader.cancelRequest=function(_,callback) cancelled_request=callback end
complete();Nav.cancel(host,owner)
expect(cancelled_request==f.options.on_complete and host.downloader._active_job==unrelated,
    'closing a queued lookup did not use its own downloader callback')
host,owner,f,start,complete=fixture(true);f.missing=true;start();complete()
local other_busy={};host.busy_message=other_busy;f.online=false
Nav.network_disconnected(host);complete()
expect(host.busy_message==other_busy and not owner.navigation and not f.opened,
    'a failed offline lookup dismissed another operation')
host,owner,f,start,complete=fixture(true);start()
f.online=false;Nav.network_disconnected(host)
expect(f.starts==1 and f.cancels==0,'disconnect restarted a local archive read')
complete()
expect(f.jumped and not owner.navigation,'disconnect lost the local archive result')
for _,stage in ipairs({'catalog','download'}) do
    local _,active,state,begin,finish=fixture(false)
    state.missing=true;begin();finish();UI.top.ok_callback()
    if stage=='catalog' then
        package.loaded['weread.lib.content'].fetch_catalog=function() error('book_reading/unavailable',0) end
    else
        finish()
    end
    state.missing=false
    if stage=='catalog' then finish() else state.options.on_complete(false,'reading_unavailable') end
    expect(active.navigation and not state.opened,'unreachable service did not fall back before moving')
    finish()
    expect(state.opened=='/cached.epub' and not active.navigation and state.online,
        'unreachable '..stage..' did not open the verified cache with Wi-Fi still connected')
end
host,owner,f,start,complete=fixture(false);f.missing=true;start();complete()
local old_confirm=UI.top;expect(old_confirm.ok_callback and not f.downloads,'missing cache downloaded without choice')
start();local replacement=owner.navigation;old_confirm.cancel_callback()
expect(owner.navigation==replacement,'obsolete confirmation cancelled replacement')
complete();UI.top.ok_callback();complete()
expect(host.busy_message==nil,'downloader retained catalog busy message')
expect(f.reader_read and f.catalog_saved and f.downloads==1 and f.download_chapter.chapterUid=='2','confirmed download selected wrong chapter')
expect(f.options.include_annotations==false and f.options.offer_read==false and f.options.single_chapter,'download could open before source validation')
f.options.on_complete(true,'/downloaded.epub')
local pending=owner.navigation.task;expect(UI.tasks[pending],'download opened before downloader released its job')
UI.tasks[pending]=nil;pending();complete()
expect(f.opened=='/downloaded.epub' and not owner.navigation and not f.local_departure,'verified downloaded chapter did not hand off')
host,owner,f,start,complete=fixture(false);f.missing=true;start();complete();UI.top.ok_callback();complete()
local job=host.downloader._active_job;Nav.cancel(host,owner)
f.options.on_complete(true,'/downloaded.epub')
expect(f.download_cancelled==job and not f.opened,'cancelled download navigated after completion')
for _i,mode in ipairs({'save','login','merge','changed_auth','download_changed'}) do
    host,owner,f,start,complete=fixture(false);f.missing=true;start();complete()
    if mode=='login' then f.login=false end
    UI.top.ok_callback()
    if mode=='save' then f.save=false elseif mode=='changed_auth' then f.fingerprint='changed'
    elseif mode=='merge' then f.merge=false;f.works[#f.works].task=function() return {book_id='41',auth={},chapters={{chapterUid='2',title='Target'}}} end end
    if mode~='login' then complete() end
    if mode=='download_changed' then
        f.bad_download=true;f.options.on_complete(true,'/downloaded.epub');local task=owner.navigation.task;task();complete()
    end
    expect(not f.opened,mode..' opened an unverified download')
    expect(host.busy_message==nil,mode..' kept busy message after failure')
    expect(not owner.navigation,mode..' retained failed lookup')
    if mode~='download_changed' then expect(not f.downloads,mode..' started a download after failed validation') end
end
-- The thought adapter shares the complete native handoff and download path.
host,owner,f,start,complete=fixture(true,true);expect(start(),'quoted thought lookup did not start');complete()
expect(f.jumped and not f.opened and not owner.navigation and not host.busy_message,'thought quote did not use same-file native jump')
f.applied(position());expect(f.finished==true,'thought quote did not preserve local resume state')
host,owner,f,start,complete=fixture(false,true);start();complete()
expect(f.opened=='/cached.epub' and not owner.navigation and not host.busy_message,'thought quote did not hand off cached file')
host,owner,f,start,complete=fixture(false,true);f.missing=true;start();complete()
expect(UI.top.text=='No matching downloaded chapter. Download it and locate this thought quote?','thought confirmation used highlight wording')
UI.top.ok_callback();complete();f.options.on_complete(true,'/downloaded.epub');owner.navigation.task();complete()
expect(f.opened=='/downloaded.epub' and f.options.include_annotations==false and not host.busy_message,'thought download did not rebind exact quote')
for _i,thoughts in ipairs({false,true}) do
    host,owner,f,start,complete=fixture(true,thoughts);start()
    f.row[thoughts and 'abstract' or 'markText']='Changed displayed reference';complete()
    expect(not owner.navigation and not f.jumped and not f.opened and not host.busy_message,'mutated quote kept old navigation task')
end
local missing_host,missing_owner,missing_f,missing_start=fixture(true,true)
missing_f.row.abstract=nil;missing_f.row.markText='Fallback highlight';missing_f.row.content='Fallback thought'
expect(not missing_start() and missing_f.starts==0 and not missing_owner.navigation and not missing_host.busy_message,'missing thought quote fell back to other text')

-- A repair may keep the quote text but change which occurrence it points to.
-- Recheck the original file before falling back to it.
for _,original in ipairs({'same','missing','changed'}) do
    host,owner,f,start,complete=fixture(false)
    host.library_db.getProfileState=function() end
    f.online=false
    local candidate={kind='standard',revision=string.rep('1',32),index=2}
    package.loaded['weread.ui.checkpoint_reading']={
        illustration_repair_candidate=function(_,_,uid,path)
            assert(uid=='2' and path=='/cached.epub');return candidate
        end,
        open=function(_,_,_,plans,current,options)
            assert(plans[1]==candidate and current())
            expect(not options.bind('/repair.epub.pending'),'a repair with a different quote position was accepted')
            return options.on_unavailable()
        end,
    }
    Target.bind_file=function(path,_,_,_,read)
        if path=='/cached.epub' and original=='missing' then return {request_id=1,error='source_changed'} end
        local result=bound(path,read)
        if path=='/repair.epub.pending' or original=='changed' then result.position.chapter_offset=16 end
        return result
    end
    expect(start(),'illustration repair lookup did not start');complete()
    expect(not f.opened and f.starts==2 and owner.navigation,'fallback opened the original before rechecking')
    complete()
    expect(f.opened==(original=='same' and '/cached.epub' or nil) and not owner.navigation and not f.downloads,
        'illustration repair fallback used an unverified file or network download')
end
package.loaded['weread.ui.checkpoint_reading']=nil

-- A notebook uses the verified native cache before offering to download.
host,owner,f,start,complete=fixture(false,true)
owner.scope.vid='42'
f.missing=true
f.native_target={path='/native-target.epub',file={path='/native-target.epub',open_snapshot={archive=f.file_stamp}},
    entry={book_id='41',chapter_uid='2'}}
package.loaded['weread.lib.native_direct_cache']={
    valid_entry=function(entry,id,vid) return entry==f.native_target.entry and id=='41' and vid=='42' end,
    open_current=function(_,vid,entry,file) return vid=='42' and entry==f.native_target.entry and file==f.native_target.file end,
}
expect(start() and not f.native_lookups,'native lookup ran on the UI thread')
complete()
expect(f.opened==f.native_target.path and f.native_lookups==1 and f.native_mark.bookmarkId=='\1'..f.row.reviewId
    and f.native_mark.markText==f.row.abstract and not owner.navigation and not host.busy_message,
    'verified native thought did not open')
host,owner,f,start,complete=fixture(false)
owner.scope.vid='42'
f.missing=true;f.native_error='ambiguous'
expect(start(),'ambiguous note lookup did not start');complete()
expect(not f.opened and not owner.navigation and not host.busy_message
    and #f.notices==1 and f.notices[1]:find('saved E-Ink edition',1,true),
    'ambiguous editions offered a different download or opened a reader')

-- Going from a native chapter to a verification-ready ordinary checkpoint
-- must use the same book edition before starting the network fallback.
local native_entry={book_id='41',chapter_uid='1',book_version=7,file_id='native-origin'}
package.loaded['weread.lib.native_direct_path']={contains=function() return true end}
package.loaded['weread.lib.native_direct_cache']={
    identify=function() return native_entry,{open_snapshot={archive=Open.stamp()}} end,
    valid_entry=function(value) return value==native_entry end,
    open_current=function() return true end,
}
package.loaded['weread.lib.book_file_identity']={read_document=function() return native_entry end}
package.loaded['weread.lib.personal_mark_task']={}
package.loaded['weread.lib.mark_edit_contract']={}
local candidate={kind='standard',revision=string.rep('1',32),index=2}
for _,version in ipairs({7,6}) do
    host,owner,f,start,complete=fixture(true)
    host.library_db.getProfileState=function() return nil end
    owner.scope.vid='42'
    owner.menu={}
    local transport={}
    package.loaded['weread.lib.native_direct_note_target']={resolve=function(_,_,_,entry,_,_,_,online)
        assert(entry==native_entry)
        transport[#transport+1]=online
        return nil,online and 'unavailable' or 'not_saved'
    end}
    package.loaded['weread.ui.checkpoint_reading']={
        find=function(_,id,uid,scope,guard)
            assert(id==owner.id and uid=='2' and scope==owner.scope and guard())
            return {candidate}
        end,
        open=function(_,book,uid,plans,current,options)
            assert(book.book_id==owner.id and uid=='2' and plans[1]==candidate and current())
            assert(options.preserve_catalog,'note navigation tried to restore the shared catalog')
            local result=options.bind('/checkpoint.epub.pending')
            if result then return options.on_ready('/checkpoint.epub',result) end
            return options.on_unavailable()
        end,
    }
    Target.bind_file=function(path,_,_,_,read)
        local result=bound(path,read);result.identity.book_version=version
        return result
    end
    expect(start(),'native cross-chapter lookup did not start')
    complete();complete()
    expect(transport[1]==false,'native note tried a network request before the local checkpoint')
    if version==7 then
        expect(#transport==1 and f.opened=='/checkpoint.epub','an exact checkpoint did not open across readers')
    else
        expect(not f.opened,'a different checkpoint edition was accepted')
        complete()
        expect(type(transport[2])=='function' and transport[2]() and not f.opened and not owner.navigation,
            'native fallback did not keep its original behavior')
    end
end
host,owner,f,start,complete=fixture(true)
owner.scope.vid='42'
local attempted_online
package.loaded['weread.lib.native_direct_note_target']={resolve=function(_,_,_,_,_,_,_,online)
    attempted_online=online;return nil,'not_saved'
end}
expect(start(),'native target verification did not start');complete()
local online_work=f.works[2];local active=owner.navigation
f.online=false;Nav.network_disconnected(host)
expect(owner.navigation==active and #f.works==3 and f.cancels==1,'disconnect left the native target worker running')
online_work.done({error='auth_expired'})
f.online=true;complete()
expect(attempted_online==false and not owner.navigation and not f.jumped and #f.notices==1,
    'native fallback retried online or accepted an old target after disconnect')
host,owner,f,start,complete=fixture(false)
owner.scope.vid='42'
host.library_db.getProfileState=function() return nil end
f.row={type=0,chapterUid=2,range='15',bookmarkId='synthetic-point'}
f.missing,f.online=true,false
local probed=false
package.loaded['weread.ui.checkpoint_reading']={find=function() probed=true end}
expect(start(),'bookmark lookup did not start')
complete()
expect(not probed and not f.opened and not owner.navigation,
    'a bare bookmark offset was applied to a newly generated EPUB')
for _,change in ipairs({'none','replaced','changed_text','closed'}) do
    host,owner,f,start,complete=fixture(false)
    f.online=false
    local files={'/older.epub','/another.epub'}
    local registered={}
    for _,file in ipairs(files) do registered[file]={clean=true,chapters={{chapterUid='2'}}} end
    host.settings.get_book=function() return {book_id=owner.id,annotation_documents=registered} end
    host.showList=function(_,title,rows,_,options)
        expect(title=='Choose a saved chapter copy' and #rows==2,'wrong retained choice list')
        for index,item in ipairs(rows) do item.idx=index end
        return {item_table=rows,page=1,getPageNumber=function() return 1 end,choose=options.on_choice}
    end
    Target.resolve=function(_,_,_,_,read)
        local copies={}
        for _,file in ipairs(files) do
            assert(read(file,{}))
            copies[#copies+1]={file=file,position=position()}
        end
        return {request_id=1,error='my_mark_target/ambiguous_retained_source',retained_choices=copies}
    end
    Target.bind_file=function(file,_,_,_,read)
        local result=bound(file,read)
        result.identity.chapter_count=1
        if change=='changed_text' then result.position.chapter_offset=99 end
        return result
    end
    expect(start(),'retained chapter choice did not start')
    complete()
    local picker=assert(owner.navigation.choice)
    if change=='closed' then picker:onCloseWidget()
    elseif change=='replaced' then f.file_stamp='2:3:4:5:6' end
    picker.choose(picker.item_table[2])
    if #f.works==2 then complete() end
    if change=='none' then
        expect(f.opened==files[2],'the explicitly selected copy was not opened')
    else
        expect(not f.opened and not owner.navigation,'a stale retained choice opened a reader')
    end
    expect(not f.downloads,'a local copy selection requested a chapter download')
end
print('my_mark_navigation_spec: '..checks..' ownership, local navigation, handoff and download checks passed')
