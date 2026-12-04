-- Installed plugin and chapter in isolated, separate offline processes.
require('jit').off();require('ffi').log=function() end;require('setupkoenv')
assert(os.getenv('WEREAD_SYNTHETIC')=='1' or os.getenv('WEREAD_DIRECT_OWNER_TMPFS')=='1')
local home=assert(os.getenv('KO_HOME'));local plugin=home..'/plugins/weread.koplugin'
if os.getenv('WEREAD_DIRECT_OWNER_TMPFS')=='1' then assert(home:match('^/dev/shm/')) end
package.path=plugin..'/?.lua;'..package.path
assert(dofile(assert(arg[1])..'/spec/koreader/offline_network_guard.lua')())
G_reader_settings=require('luasettings'):open(home..'/settings.reader.lua');G_defaults=require('luadefaults'):open()
G_reader_settings:saveSetting('extra_plugin_paths',{home..'/plugins'})
local Device=require('device');require('document/canvascontext'):init(Device)
local json=require('json');local input=json.decode(assert(io.stdin:read('*a')))
local id=input.book_id or '42';local vid=input.vid or '12345678'
assert(type(id)=='string' and type(vid)=='string')
local settings=require('weread.lib.settings'):new()
local checkpoint_recovery=input.mode=='checkpoint_no_sidecar'
local sidecar_case=input.mode:match('^sidecar_')
local dispatch_swap=input.mode:match('^dispatch_.*_swap$')
local dispatch_touch=input.mode=='dispatch_touch'
local dispatch_auth=input.mode=='dispatch_auth_epoch'
local dispatch_epoch=input.mode=='dispatch_view_epoch'
if sidecar_case or checkpoint_recovery or dispatch_swap or dispatch_touch then
    local prefs=require('docsettings'):open(input.path)
    if sidecar_case then assert(prefs:readSetting('annotations'),'sidecar fixture lost its original bookmark') end
    prefs:delSetting('last_xpointer');prefs:delSetting('last_percent');prefs:delSetting('last_page')
    if input.mode=='sidecar_newer' then
        local first=assert(io.open(home..'/sidecar-first','rb'))
        prefs:saveSetting('last_xpointer',assert(first:read('*a')));assert(first:close())
    elseif input.mode=='sidecar_invalid' then
        prefs:saveSetting('last_xpointer','/body[1]/p[99999]/text().0')
    end
    assert(prefs:flush())
end
if input.duplicate or input.mode=='reopen_duplicate' then require('ui/network/manager').isConnected=function() return false end end
if input.mode=='duplicate_interrupted' then require('weread.ui.native_home_resume').record=function() return false end end
local suspend_record=input.mode=='record_suspended'
local record_alternative=input.mode=='record_alternative'
local close_home=input.mode=='close_home'
local adjacent_close=input.mode=='adjacent_close'
local reconnect_retry=input.mode=='record_reconnect_retry'
local retry_record=input.mode=='record_retry' or reconnect_retry
local outage_record=input.mode=='record_outage'
local record=input.mode=='record' or record_alternative or suspend_record or close_home or adjacent_close or retry_record or outage_record
local downloads_inventory=input.mode=='downloads_inventory'
if record or downloads_inventory or input.mode=='shelf_cache_presence' then
    settings:set('account',{user_vid=vid,name='Synthetic',login_method='qr'})
    settings:set('cookies',{wr_vid=vid, wr_skey='synthetic'})
    local sync=settings:get('sync');sync.pull_on_open=false;sync.upload_on_close=false;sync.upload_interval_minutes=0;settings:set('sync',sync)
    local report=settings:get('read_report');report.enabled=false;settings:set('read_report',report)
    if record then settings:set('books',{[id]={book_id=id,title='Synthetic book',author='Fixture'}}) end
    settings:flush()
    if suspend_record or close_home or adjacent_close then assert(settings:patch_reading_state(id,{native_home_resume=false})) end
elseif input.mode=='switch' then
    assert(vid=='12345678' and id=='42')
    settings:update_auth({account={user_vid='87654321',name='Other'},cookies={wr_vid='87654321',wr_skey='synthetic-other'}},
        {replace_cookies=true});settings:flush()
end
local Loader=require('pluginloader');Loader.enabled_plugins,Loader.disabled_plugins,Loader.loaded_plugins={},{},{}
for _,item in ipairs(Loader:_discover()) do if item.name=='weread' then Loader:_load{item} end end
assert(#Loader.enabled_plugins==1)
local UI=require('ui/uimanager');local socket=require('socket')
local Reader=require('apps/reader/readerui');local FM=require('apps/filemanager/filemanager')
local function pump(fn)
    local deadline=socket.gettime()+90
    while not fn() do
        assert(socket.gettime()<deadline,'native home timeout')
        UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
    end
end
if input.mode:match('^retained_') then
    dofile(arg[1]..'/spec/koreader/native_home_retained_case.lua')(input.mode,id,home,pump)
    print('WEREAD_NATIVE_HOME='..json.encode{ok=true,mode=input.mode,network_blocked=true})
    return
elseif record then
    local delay_record=suspend_record
    if suspend_record then
        local cache=require('weread.lib.native_direct_cache')
        local identify=cache.identify
        cache.identify=function(...)
            if delay_record then socket.sleep(20) end -- The suspend event cancels this first worker.
            return identify(...)
        end
    end
    if close_home or adjacent_close then
        G_reader_settings:saveSetting('lastdir',home)
        require('weread.ui.native_home_resume').record=function() return false end
    end
    if adjacent_close or retry_record or outage_record then require('ui/network/manager').isConnected=function() return false end end
    Reader:showReader(input.path)
    pump(function() return Reader.instance and Reader.instance.weread end)
    local reader=Reader.instance
    if adjacent_close then
        local starting=reader.weread
        local scope=starting.settings:get_auth_scope()
        local entry=assert(require('weread.lib.native_direct_cache').identify(starting.settings,scope.vid,input.path,
            function() return Reader.instance==reader and reader.document.file==input.path end))
        assert(require('weread.ui.native_home_resume').remember(starting,entry,scope))
        assert(starting:onShowWeReadQuickMenu())
        local next_button
        pump(function()
            local top=UI:getTopmostVisibleWidget()
            next_button=top and type(top.getButtonById)=='function' and top:getButtonById('next_chapter')
            return next_button
        end)
        UI:forceRePaint();next_button:onTapSelectButton()
        pump(function() return Reader.instance and Reader.instance.document.file==input.alternative end)
        local next_reader=Reader.instance
        local active=assert(next_reader.weread)
        assert(not active._native_home_resume and active.settings:get_book(id).native_home_resume.entry.chapter_uid=='37')
        local ready=assert(active._native_home_verified_open)
        assert(ready.entry.chapter_uid=='38' and ready.path==input.alternative)
        assert(next_reader.document:getPageCount()>=2)
        local next_page=next_reader:getCurrentPage()==2 and 1 or 2
        next_reader.rolling:onGotoPage(next_page);UI:forceRePaint()
        local anchor=assert(require('weread.lib.source_context').location(next_reader.document,'page')).xpointer
        assert(next_reader:getCurrentPage()==next_page and active._native_direct_reconnect.dirty)
        next_reader:onHome()
        assert(not Reader.instance and FM.instance and FM.instance.weread)
        local recent=assert(FM.instance.weread.settings:get_book(id).native_home_resume)
        assert(recent.entry.chapter_uid=='38' and recent.entry.file_id==ready.entry.file_id,
            'normal close retained the previous chapter')
        local reminder=assert(require('weread.lib.native_direct_pending').read(active.library_db,active.settings,
            scope,ready.entry,function() return true end))
        assert(reminder.xpointer==anchor,'normal close lost the new chapter page reminder')
        local file=assert(io.open(home..'/anchor','wb'));assert(file:write(anchor));file:close()
        print('WEREAD_NATIVE_HOME='..json.encode{ok=true,mode=input.mode,network_blocked=true})
        return
    end
    if suspend_record then
        local active=reader.weread
        local interrupted=assert(active._native_home_resume,'chapter verification was not pending at reader start')
        assert(not active.settings:get_book(id).native_home_resume)
        active:onSuspend()
        assert(not active._native_home_resume and not active._native_home_resume_worker.job)
        delay_record=false
        active:onResume()
        assert(active._native_home_resume and active._native_home_resume~=interrupted,
            'waking on the same chapter did not restart its home verification')
    end
    if not close_home then
        pump(function() local b=reader.weread.settings:get_book(id);return b and b.native_home_resume end)
    end
    if outage_record then
        local active=reader.weread
        local ctx=assert(active._native_direct_reconnect)
        pump(function() return ctx.entry and ctx.reminder_loaded end)
        local pending=require('weread.lib.native_direct_pending')
        local function current() return Reader.instance==reader and active._native_direct_reconnect==ctx end
        assert(not pending.read(active.library_db,active.settings,ctx.scope,ctx.entry,current))
        assert(reader.document:getPageCount()>1)
        active.isNetworkConnected=function() return true end
        active.isNetworkOnline=active.isNetworkConnected
        require('weread.ui.native_direct_reconnect').connected(active)
        assert(not ctx.offline)
        local Access=require('weread.lib.native_read_access')
        local capture=Access.capture
        local store={read=function()
            return {vid=vid,accessToken='synthetic-access',refreshToken='synthetic-refresh'},1
        end}
        Access.capture=function(config,existing) return capture(config,existing or store) end
        active.client.request=function(_,request)
            assert(request.method=='GET' and request.sensitive and request.skip_cookie
                and request.diagnostic_api=='native_direct_progress'
                and request.url=='https://i.weread.qq.com/book/getProgress?bookId='..id)
            local seen=assert(io.open(home..'/outage-requests','ab'));assert(seen:write('503\n'));assert(seen:close())
            return nil,503
        end
        local page=reader:getCurrentPage()==2 and 1 or 2
        reader.rolling:onGotoPage(page);UI:forceRePaint()
        assert(reader:getCurrentPage()==page and not ctx.autosave_task)
        assert(require('weread.ui.native_direct_position').start(active,ctx.entry,{cloud=true}))
        pump(function() return not active._native_direct_position end)
        assert(ctx.service_unavailable and ctx.autosave_task and not ctx.dialog
            and active:isNetworkConnected() and reader:getCurrentPage()==page,
            'connected progress failure did not leave the page available for saving')
        pump(function() return ctx.autosave_task==nil end)
        local saved=assert(pending.read(active.library_db,active.settings,ctx.scope,ctx.entry,current))
        assert(reader.doc_settings:readSetting('last_xpointer')==saved.xpointer
            and reader.document:isXPointerInCurrentPage(saved.xpointer) and not ctx.dirty and not ctx.dialog)
        local file=assert(io.open(home..'/anchor','wb'));assert(file:write(saved.xpointer));assert(file:close())
        print('WEREAD_NATIVE_HOME='..json.encode{ok=true,mode=input.mode,network_blocked=true})
        os.exit(0)
    end
    if retry_record then
        local active=reader.weread
        local ctx=assert(active._native_direct_reconnect)
        pump(function() return ctx.entry and ctx.reminder_loaded end)
        local pending=require('weread.lib.native_direct_pending')
        local function current() return Reader.instance==reader and active._native_direct_reconnect==ctx end
        local function saved() return pending.read(active.library_db,active.settings,ctx.scope,ctx.entry,current) end
        assert(not saved() and reader.document:getPageCount()>1)
        local next_page=reader:getCurrentPage()==2 and 1 or 2
        reader.rolling:onGotoPage(next_page);UI:forceRePaint()
        local task=assert(ctx.autosave_task)
        local blocker=assert(active.library_db:open())
        blocker:exec('BEGIN IMMEDIATE')
        if reconnect_retry then
            local started=socket.gettime()
            local reconnect=require('weread.ui.native_direct_reconnect')
            local sync=active.settings:get('sync');sync.pull_on_open=true;active.settings:set('sync',sync)
            active.isNetworkConnected=function() return true end
            active.isNetworkOnline=active.isNetworkConnected
            local requests=home..'/reconnect-checkpoint-request'
            active.client.request=function()
                assert(io.open(requests,'w')):close()
                error('local reconnect checkpoint attempted a network request')
            end
            reconnect.connected(active)
            local retry=assert(ctx.autosave_task)
            assert(retry~=task and ctx.pending_dirty and not ctx.record)
            local Context=require('weread.lib.source_context')
            local previous=assert(Context.location(reader.document,'page')).xpointer
            assert(require('docsettings'):open(input.path):readSetting('last_xpointer')==previous,
                'busy reminder storage prevented the reconnect from saving the reader page')
            reader.rolling:onGotoPage(next_page==2 and 1 or 2);UI:forceRePaint()
            local anchor=assert(Context.location(reader.document,'page')).xpointer
            assert(anchor~=previous and ctx.pending_dirty and ctx.autosave_task==retry and not ctx.task and not ctx.dialog,
                'page turn during the SQLite lock lost the pending save or enabled a choice for the old page')
            reconnect.connected(active);assert(ctx.autosave_task==retry)
            blocker:exec('ROLLBACK');blocker:close()
            pump(function() return ctx.dialog and ctx.dialog:getButtonById('reconnect_cloud') end)
            pump(function() return not ctx.autosave_task end)
            assert(socket.gettime()-started>=14 and not ctx.pending_dirty and ctx.dialog
                and assert(saved()).xpointer==anchor and reader.document:isXPointerInCurrentPage(anchor))
            assert(require('docsettings'):open(input.path):readSetting('last_xpointer')==anchor,
                'the retry did not flush the latest page')
            assert(not require('libs/libkoreader-lfs').attributes(requests),'reconnect wrote to the service while waiting')
            local file=assert(io.open(home..'/anchor','wb'));assert(file:write(anchor));assert(file:close())
            sync.pull_on_open=false;active.settings:set('sync',sync);assert(active.settings:flush())
            print('WEREAD_NATIVE_HOME='..json.encode{ok=true,mode=input.mode,network_blocked=true})
            os.exit(0)
        end
        UI:unschedule(task);task()
        assert(ctx.autosave_task==task and not ctx.record,'a busy SQLite database lost its retry')
        blocker:exec('ROLLBACK');blocker:close()
        UI:unschedule(task);task()
        local point=assert(saved())
        assert(ctx.autosave_task==nil and reader:getCurrentPage()==next_page
            and reader.document:isXPointerInCurrentPage(point.xpointer))

        local wake_page=next_page==2 and 1 or 2
        reader.rolling:onGotoPage(wake_page);UI:forceRePaint()
        assert(ctx.autosave_task and ctx.dirty)
        blocker=assert(active.library_db:open())
        blocker:exec('BEGIN IMMEDIATE')
        local Event=require('ui/event')
        UI:flushSettings()
        UI:broadcastEvent(Event:new('Suspend'))
        assert(active._weread_suspended and ctx.autosave_task==nil and ctx.dirty,
            'sleep did not retain the failed save for the current page')
        blocker:exec('ROLLBACK');blocker:close()
        assert(assert(saved()).xpointer==point.xpointer,'failed sleep save replaced the previous reminder')
        UI:broadcastEvent(Event:new('Resume'))
        assert(ctx.autosave_task,'offline wake lost the pending save')
        assert(not active._weread_suspended and not active:isNetworkConnected())
        pump(function() return not ctx.autosave_task end)
        local resumed=assert(saved())
        assert(not ctx.autosave_task and not ctx.dirty and resumed.xpointer~=point.xpointer
            and reader:getCurrentPage()==wake_page and reader.document:isXPointerInCurrentPage(resumed.xpointer),
            'offline wake did not save the page locally without a new page turn')
        reader:onClose(false)
        assert(pending.remove(active.library_db,active.settings,ctx.scope,ctx.entry,resumed,function() return true end))
        print('WEREAD_NATIVE_HOME='..json.encode{ok=true,mode=input.mode,network_blocked=true})
        return
    end
    assert(not reader.weread:detectWeReadBook())
    if reader.document:getPageCount()<2 then
        assert(reader.font:onSetFontSize(48));UI:forceRePaint()
    end
    assert(reader.document:getPageCount()>=2,'sample does not cover page navigation')
    local first=assert(reader.document:getXPointer())
    local next_page=reader:getCurrentPage()==2 and 1 or 2
    reader.rolling:onGotoPage(next_page);UI:forceRePaint()
    local anchor=assert(reader.document:getXPointer())
    assert(reader:getCurrentPage()==next_page and anchor~=first,'page navigation did not move')
    local anchor_path=record_alternative and '/alternative-anchor' or '/anchor'
    local file=assert(io.open(home..anchor_path,'wb'));assert(file:write(anchor));file:close()
    if input.sidecar then
        local first_file=assert(io.open(home..'/sidecar-first','wb'));assert(first_file:write(first));assert(first_file:close())
        reader.bookmark:onToggleBookmark()
        assert(#reader.annotation.annotations==1)
    end
    if close_home then
        local active=reader.weread
        assert(not active.settings:get_book(id).native_home_resume,'the open-time check hid the close-time fallback')
        assert(active:onShowWeReadQuickMenu())
        local action
        pump(function()
            local top=UI:getTopmostVisibleWidget()
            action=top and type(top.getButtonById)=='function' and top:getButtonById('close_book')
            return action
        end)
        local tr=require('weread.lib.plugin_util').tr
        assert(action.text==tr('Close book and return home'))
        UI:forceRePaint();action:onTapSelectButton()
        pump(function()
            local host=FM.instance and FM.instance.weread
            return not Reader.instance and host and host.shelf_view and host.shelf_view._discovery_tab=='home'
        end)
        local host=assert(FM.instance.weread);local view=assert(host.shelf_view)
        assert(FM.instance.file_chooser.path==home and host.settings:get_auth_scope().vid==vid)
        local selected
        for _,book in ipairs(view.books) do if book.bookId==id then selected=book end end
        view.on_select(assert(selected,'the closed chapter was missing from the home page'))
        pump(function() return Reader.instance and Reader.instance.document.file==input.path end)
        assert(Reader.instance.document:isXPointerInCurrentPage(anchor),'the quit action did not save the page')
        Reader.instance:onClose(false)
    else
        while UI:getTopmostVisibleWidget() and UI:getTopmostVisibleWidget()~=reader do UI:close(UI:getTopmostVisibleWidget()) end
        reader.weread:onFlushSettings();reader:onClose(false)
    end
    assert(not Reader.instance)
    if input.duplicate then
        local fresh=require('weread.lib.settings'):new()
        local saved=assert(fresh:get_book(id).native_home_resume)
        assert(saved.xpointer and saved.render_sha256 and #saved.render_sha256==64 and saved.entry.copy==0,
            'normal close did not preserve the page for a replacement copy')
        local pending=require('weread.lib.native_direct_pending')
        local library=require('weread.lib.library_db'):new(fresh)
        local scope=assert(fresh:get_auth_scope())
        local function live() return fresh:auth_scope_matches(scope) end
        local previous=pending.read(library,fresh,scope,saved.entry,live)
        assert(pending.save(library,fresh,scope,saved.entry,first,live,previous))
    end
elseif input.mode=='record_standard' then
    local checkpoint=assert(settings:get_book(id).native_home_resume)
    Reader:showReader(input.path)
    pump(function() return Reader.instance and Reader.instance.document end)
    local reader=Reader.instance
    assert(reader.document:getPageCount()>=2)
    reader.rolling:onGotoPage(2);UI:forceRePaint()
    local proof={anchor=assert(reader.document:getXPointer()),native=checkpoint}
    assert(reader:getCurrentPage()==2)
    reader:onClose(false)
    local file=assert(io.open(home..'/standard-record','wb'))
    assert(file:write(json.encode(proof)));assert(file:close())
else
    FM:showFiles(home);local host=assert(FM.instance.weread)
    if input.mode=='shelf_cache_presence' then
        require('ui/network/manager').isConnected=function() return false end
        local cache=require('weread.lib.native_direct_cache')
        local sha256=require('weread.lib.crypto').sha256_hex
        local lfs=require('libs/libkoreader-lfs')
        local function current() return true end
        local raw='<html><body><p>Saved chapter for offline shelf filters.</p></body></html>'
        local digest=sha256(raw)
        local function seed(book_id,uid,account_vid)
            local source=assert(cache.publish(host.settings,account_vid or vid,
                {book_id=book_id,title='Fixture '..book_id,author='Fixture'},
                {chapterUid=uid,title='Chapter '..uid},{
                    book_id=book_id,chapter_uid=uid,book_version=1,missing_images=0,catalog_sha256=digest,
                    reading_catalog_sha256=digest,source_sha256=digest,source_raw=raw,xhtml=raw,css='',assets={},
                    source_channel='eink',coordinate_source_authoritative=false,
                },current))
            local dir=assert(source.path:match('^(.+)/[^/]+$'))
            local account,book=assert(dir:match('^(.+)/([^/]+)/[^/]+$'))
            return dir,account..'/.native-presence-'..book,source.path
        end
        local function write(path,bytes)
            local file=assert(io.open(path,'wb'));assert(file:write(bytes));assert(file:close())
        end
        local corrupt,corrupt_marker,chapter_path=seed('42','37')
        local missing,missing_marker=seed('43','37')
        local unverified,unverified_marker=seed('44','37')
        local wasted,wasted_marker=seed('45','37')
        local usable=seed('45','38')
        seed('46','37','87654321')
        for _,marker in ipairs({corrupt_marker,missing_marker,unverified_marker,wasted_marker}) do
            assert(os.remove(marker))
        end
        write(corrupt..'/entry.txt','Malformed fixture index')
        assert(os.remove(missing..'/entry.txt'))
        assert(os.remove(unverified..'/entry.txt'))
        write(unverified..'/entry-recovery.txt','Unverifiable fixture recovery')
        write(wasted..'/entry.txt','Corrupt sibling has a usable indexed copy')
        local book_directory=assert(usable:match('^(.+)/[^/]+$'))
        local names={assert(wasted:match('/([^/]+)$')),assert(usable:match('/([^/]+)$'))}
        local original_dir=lfs.dir
        lfs.dir=function(path)
            if path~=book_directory then return original_dir(path) end
            local index=0
            return function() index=index+1;return names[index] end
        end
        local files=require('weread.lib.notes_export_file')
        local create=files.create
        files.create=function(directory,label,extension)
            if label=='native-presence' then return nil end
            return create(directory,label,extension)
        end
        local shelf={}
        for index=42,46 do shelf[#shelf+1]={bookId=tostring(index),title='Fixture '..index} end
        host:applyShelfSnapshot(shelf,{})
        local detail=assert(host:showBookMenu(shelf[1]))
        local saved=require('weread.lib.plugin_util').tr('E-Ink chapters saved')
        assert(host._book_detail_cache_status and not detail.data.status_line:find(saved,1,true))
        pump(function() return not host._book_detail_cache_status end)
        assert(detail.data.status_line:find(saved,1,true),'details lost the verified chapter when its badge could not be written')
        UI:close(detail)
        local function filtered(filter)
            host.shelf_filters={download=filter}
            host:showShelfView('books',nil,nil,{skip_cover_fetch_once=true,skip_progress_fetch_once=true})
            assert(host._cached_chapter_open,'shelf download inventory did not use a worker')
            pump(function() return not host._cached_chapter_open end)
            local books={}
            for _,book in ipairs(assert(host.shelf_view).books) do books[#books+1]=book.bookId end
            return table.concat(books,',')
        end
        assert(filtered('downloaded')=='42,43,45','downloaded filter lost verified chapters or included an unverified copy')
        assert(filtered('not_downloaded')=='44,46','not-downloaded filter included a verified chapter or another account leaked')
        assert(not lfs.attributes(corrupt_marker) and not lfs.attributes(missing_marker)
            and not lfs.attributes(wasted_marker),'fixture unexpectedly wrote a badge')
        assert(lfs.attributes(corrupt..'/entry-corrupt-1.txt') and lfs.attributes(missing..'/entry.txt'),
            'verified malformed or missing indexes were not rebuilt')
        assert(not lfs.attributes(unverified..'/entry.txt') and not lfs.attributes(wasted..'/entry-corrupt-1.txt'),
            'shelf verification repaired an unchecked or unnecessary index')
        local proof=assert(cache.presence_recovery(host.settings,vid,current)('42'))
        assert(cache.matches_presence(host.settings,vid,'42',proof,current))
        assert(not cache.matches_presence(host.settings,'87654321','42',proof,current))
        local file=assert(io.open(chapter_path,'rb'))
        local bytes=assert(file:read('*a'));assert(file:close())
        assert(os.rename(chapter_path,chapter_path..'.original'));write(chapter_path,bytes)
        assert(not cache.matches_presence(host.settings,vid,'42',proof,current),
            'an identical replacement changed the inspected chapter without invalidating the worker result')
        local preferences=host.settings:get('shelf')
        preferences.view_mode,preferences.paginated='list',true
        host.settings:set('shelf',preferences)
        host.shelf_filters={}
        for index=47,136 do shelf[#shelf+1]={bookId=tostring(index),title='Fixture '..index} end
        host:applyShelfSnapshot(shelf,{})
        cache.presence_recovery=function() error('ordinary shelf paging started a recovery scan') end
        host:showShelfView('books',nil,nil,{skip_cover_fetch_once=true,skip_progress_fetch_once=true,page=1})
        for _,page in ipairs({2,3,2,1}) do
            local view=assert(host.shelf_view)
            view:turnShelfPage(page>view.page and 1 or -1)
            assert(host.shelf_view.page==page and not host._cached_chapter_open)
        end
        print('WEREAD_NATIVE_HOME='..json.encode{ok=true,mode=input.mode,network_blocked=true})
        return
    end
    if input.mode:match('^paused_home_') or input.mode=='paused_downloads_mixed' then
        dofile(arg[1]..'/spec/koreader/native_home_paused_case.lua')(input,id,host,pump)
        print('WEREAD_NATIVE_HOME='..json.encode{ok=true,mode=input.mode,network_blocked=true})
        return
    end
    if input.mode=='fallback_eink_web_unavailable' then
        assert(host.settings:patch_reading_state(id,{native_home_resume=false}))
        host.settings:set('prefer_eink_chapters',false);assert(host.settings:flush())
        assert(require('weread.lib.shelf_source').web_access(host.settings))
        host.isNetworkConnected=function() return true end
        host.isNetworkLinkAvailable=host.isNetworkConnected
        local request_log=home..'/standard-read-outage'
        local reader_url=require('weread.lib.protocol').reader_url(id)
        host.client.request=function(_,request)
            assert(request.method=='GET' and request.url==reader_url
                and request.diagnostic_api=='reader_context' and request.sensitive)
            local log=assert(io.open(request_log,'a'));assert(log:write('503\n'));assert(log:close())
            return nil,503
        end
        local detail=assert(host:showBookMenu(assert(host.settings:get_book(id))))
        local read=assert(detail._footer_actions[3])
        assert(read.text==require('weread.lib.plugin_util').tr('▤ Read'))
        UI:forceRePaint();read:onTapFooterAction()
        assert((host.book_reading_context or host._cached_chapter_open) and not Reader.instance,
            'Read did not start ordinary reading preparation')
        pump(function()
            local saved=host._native_direct_reading
            return saved and saved.menu or not saved and not host.book_reading_context and not host._cached_chapter_open
        end)
        local top=UI:getTopmostVisibleWidget()
        local saved=assert(host._native_direct_reading,top and top.text or 'no alternate chapter list')
        assert(saved.offline and #saved.menu.item_table==2 and not host.book_reading_context
            and host._book_detail_view==detail and not Reader.instance,
            'the failed standard request did not preserve the detail and show locally saved chapters')
        saved.menu:onMenuSelect(saved.menu.item_table[1])
        pump(function() return Reader.instance and Reader.instance.document.file==input.path end)
        local log=assert(io.open(request_log,'r'));assert(log:read('*a')=='503\n');assert(log:close())
        Reader.instance:onClose(false)
        print('WEREAD_NATIVE_HOME='..json.encode{ok=true,mode=input.mode,network_blocked=true})
        return
    end
    if input.mode=='fallback_eink_reader' or input.mode=='fallback_eink_checkpoint_adjacent' then
        dofile(arg[1]..'/spec/koreader/standard_reader_eink_fallback_case.lua')(input,id,host,home,pump)
        print('WEREAD_NATIVE_HOME='..json.encode{ok=true,mode=input.mode,network_blocked=true})
        return
    end
    if input.mode=='fallback_eink_catalog_unavailable' or input.mode=='fallback_eink_catalog_limited' then
        local tr=require('weread.lib.plugin_util').tr
        assert(require('weread.lib.shelf_source').web_access(host.settings))
        host.isNetworkConnected=function() return true end
        host.isNetworkLinkAvailable=host.isNetworkConnected
        local status=input.mode=='fallback_eink_catalog_limited' and 429 or 503
        local request_log=home..'/catalog-outage-'..status
        local reader_url=require('weread.lib.protocol').reader_url(id)
        host.client.request=function(_,request)
            assert(request.method=='GET' and request.url==reader_url
                and request.diagnostic_api=='reader_context' and request.sensitive)
            local log=assert(io.open(request_log,'a'));assert(log:write(status..'\n'));assert(log:close())
            return nil,status
        end
        local books=host.settings:get('books',{})
        local book=assert(books[id])
        book.chapters=nil
        book.cached_file,book.cached_full_book=nil,nil
        book.cached_chapters={['37']=home..'/missing-standard-37.epub'}
        host.settings:set('books',books);assert(host.settings:flush())
        assert(host.library_db:putChapters(id,{}))
        assert(not require('weread.lib.content').load_catalog_cache(host.client,host.settings,book))
        local detail=assert(host:showBookMenu(book))
        local function open_catalog()
            for _,button in ipairs(detail._footer_actions) do
                if button.text==tr('☷ Chapter list') then button:onTapFooterAction();return end
            end
            error('book detail omitted the chapter catalog')
        end
        UI:forceRePaint();open_catalog()
        local notice
        host.showInfo=function(_,message) notice=message end
        pump(function() return notice or host._native_direct_reading and host._native_direct_reading.menu end)
        local saved=assert(host._native_direct_reading,notice or 'no alternate chapter list')
        assert(saved.offline and #saved.menu.item_table==2 and not host._catalog_request and not host._saved_chapter_load
            and host._book_detail_view==detail and not Reader.instance and not notice)
        saved.menu:onMenuSelect(saved.menu.item_table[1])
        pump(function() return Reader.instance and Reader.instance.document.file==input.path end)
        local anchor_file=assert(io.open(home..'/anchor','rb'));local anchor=anchor_file:read('*a');anchor_file:close()
        assert(Reader.instance.document:isXPointerInCurrentPage(anchor))
        local log=assert(io.open(request_log,'r'));assert(log:read('*a')==status..'\n');assert(log:close())
        print('WEREAD_NATIVE_HOME='..json.encode{ok=true,mode=input.mode,network_blocked=true})
        os.exit(0)
    end
    if downloads_inventory then
        require('ui/network/manager').isConnected=function() return false end
        host.client.request=function() error('download inventory attempted a network request') end
        assert(not host.settings:get_book(id) and not host.library_db:getBook(id)
            and #(host.library_db:getShelf() or {})==0,'fixture already indexed the native download')
        local Downloads=require('weread.ui.download_library')
        local function show()
            Downloads.show(host)
            pump(function() return host.shelf_view and host.shelf_view._discovery_tab=='downloads' end)
            local view=host.shelf_view
            local book=assert(view.books[1])
            assert(#view.books==1 and book.bookId==id and book.title=='Synthetic' and book.author=='Fixture'
                and book._download_eink and not book._download_standard,
                'unindexed native book is missing or lacks its EPUB metadata')
            assert(not view._action_buttons,'cached book unexpectedly appeared as an unfinished plan')
            return view
        end
        show()
        local cache=require('weread.lib.native_direct_cache')
        local book_dir=assert(cache.book_directory(host.settings,vid,id))
        local parent,name=book_dir:match('^(.*)/([^/]+)$')
        local marker=parent..'/.native-presence-'..name
        assert(os.rename(marker,marker..'.fixture'))
        local view=show()
        assert(not io.open(marker,'rb'),'inventory rewrote the presence marker')
        assert(os.rename(marker..'.fixture',marker))
        local function current() return true end
        assert(#cache.list_books(host.settings,vid,{[id]=true},current)==0,'existing book would appear twice')
        assert(#cache.list_books(host.settings,'87654321',{},current)==0,'other account saw the native download')
        view.on_search()
        local dialog=assert(view._shelf_popup)
        dialog:setInputText('Fixture');dialog.buttons[1][2].callback()
        view=host.shelf_view
        assert(#view.books==1 and view.books[1].bookId==id,'author search omitted the off-shelf download')
        view.on_select(view.books[1])
        local detail=assert(host._book_detail_view)
        local read
        for _,button in ipairs(detail._footer_actions) do
            if button.text==require('weread.lib.plugin_util').tr('▤ Read') then read=button;break end
        end
        assert(read,'native-only detail omitted the read action').callback()
        pump(function() return host._native_direct_reading and host._native_direct_reading.menu end)
        local ctx=host._native_direct_reading
        assert(ctx.offline and #ctx.menu.item_table==2)
        require('weread.ui.native_home_resume').record=function() return false end
        ctx.menu:onMenuSelect(ctx.menu.item_table[1])
        pump(function() return Reader.instance and Reader.instance.document.file==input.path end)
        print('WEREAD_NATIVE_HOME='..json.encode{ok=true,mode=input.mode,network_blocked=true})
        os.exit(0)
    end
    if input.mode=='shelf_close' or input.mode=='shelf_close_prior' then
        require('ui/network/manager').isConnected=function() return false end
        require('weread.ui.native_home_resume').record=function() return false end
        assert(host.settings:patch_reading_state(id,{native_home_resume=false}))
        local shelf=host.settings:get('shelf');local tap_to_read=shelf.tap_to_read
        shelf.tap_to_read=true;host.settings:set('shelf',shelf)
        host:applyShelfSnapshot({{bookId=id,title='Synthetic book'}},{})
        host:showShelfView('books',nil,nil,{skip_cover_fetch_once=true,skip_progress_fetch_once=true})
        local shelf_view=assert(host.shelf_view)
        assert(shelf_view.books[1].bookId==id)
        shelf_view.on_select(shelf_view.books[1],'books')
        shelf.tap_to_read=tap_to_read;host.settings:set('shelf',shelf)
        pump(function() return host._native_direct_reading and host._native_direct_reading.menu end)
        local ctx=host._native_direct_reading
        assert(ctx.offline and #ctx.menu.item_table==2)
        ctx.menu:onMenuSelect(ctx.menu.item_table[1])
        pump(function() return Reader.instance and Reader.instance.document.file==input.path end)
        local reader=Reader.instance
        local active=reader.weread;local scope=active.settings:get_auth_scope()
        local opened=assert(active._native_home_verified_open)
        local store=require('weread.lib.native_direct_pending')
        local function read_reminder()
            return store.read(active.library_db,active.settings,scope,opened.entry,function() return true end)
        end
        local previous=read_reminder()
        if input.mode=='shelf_close' and previous then
            assert(store.remove(active.library_db,active.settings,scope,opened.entry,previous,function() return true end))
            previous=nil
        end
        assert((previous~=nil)==(input.mode=='shelf_close_prior'))
        assert(not active.settings:get_book(id).native_home_resume,'background verification was not suppressed')
        local current_page=reader:getCurrentPage()
        assert(reader.document:getPageCount()>=2)
        reader.rolling:onGotoPage(current_page==2 and 1 or 2);UI:forceRePaint()
        assert(reader:getCurrentPage()~=current_page and active._native_direct_reconnect.dirty)
        local anchor=assert(require('weread.lib.source_context').location(reader.document,'page')).xpointer
        reader:onHome()
        assert(not Reader.instance and FM.instance and FM.instance.weread)
        local recent=assert(FM.instance.weread.settings:get_book(id).native_home_resume,'normal close lost the selected chapter')
        assert(recent.entry.chapter_uid=='37')
        local reminder=assert(read_reminder(),'normal close lost the offline position reminder')
        if previous then assert(reminder.xpointer==previous.xpointer and reminder.xpointer~=anchor,'closing replaced an unread reminder')
        else assert(reminder.xpointer==anchor,'reminder did not contain the last page') end
        local file=assert(io.open(home..'/anchor','wb'));assert(file:write(anchor));file:close()
        print('WEREAD_NATIVE_HOME='..json.encode{ok=true,mode=input.mode,network_blocked=true})
        return
    end
    if input.mode=='detail_read_saved' or input.mode=='detail_catalog_saved' then
        assert(os.getenv('WEREAD_SYNTHETIC')=='1')
        require('ui/network/manager').isConnected=function() return false end
        assert(host.settings:patch_reading_state(id,{native_home_resume=false}))
        local detail=assert(host:showBookMenu(assert(host.settings:get_book(id))))
        local label=require('weread.lib.plugin_util').tr(input.mode=='detail_catalog_saved' and '☷ Chapter list' or '▤ Read')
        local action
        for _,button in ipairs(detail._footer_actions) do
            if button.text==label then action=button;break end
        end
        UI:forceRePaint();assert(action):onTapFooterAction()
        pump(function() return host._native_direct_reading and host._native_direct_reading.menu end)
        local ctx=assert(host._native_direct_reading)
        assert(ctx.offline and #ctx.menu.item_table==1 and not Reader.instance)
        ctx.menu:onMenuSelect(ctx.menu.item_table[1])
        pump(function() return Reader.instance and Reader.instance.document.file==input.path end)
        local reader=Reader.instance
        local file=assert(io.open(home..'/anchor','rb'));local anchor=assert(file:read('*a'));file:close()
        assert(reader.document:isXPointerInCurrentPage(anchor),'saved chapter lost its local reading page')
        print('WEREAD_NATIVE_HOME='..json.encode{ok=true,mode=input.mode,network_blocked=true})
        return
    end
    local standard_record
    local fallback_to_eink=input.mode:match('^fallback_eink_')
    local fallback_catalog=input.mode:match('^fallback_eink_catalog')
    local catalog_badges=input.mode:match('^fallback_eink_catalog_badges')
    local ordinary_badges=input.mode=='fallback_eink_catalog_badges_standard'
    if input.standard then
        local file=assert(io.open(home..'/standard-record','rb'))
        standard_record=json.decode(assert(file:read('*a')));file:close()
        local books=host.settings:get('books',{})
        local book=assert(books[id])
        if catalog_badges then
            book.cached_file,book.cached_full_book,book.cached_chapters=nil,nil,{}
            if ordinary_badges then
                local Content=require('weread.lib.content')
                local identity=require('weread.lib.book_file_identity').capture(book)
                local function save(uid)
                    local chapter={chapterUid=uid,title='Chapter '..uid}
                    book.cached_chapters[uid]=assert(Content.save_chapter_epub(host.settings,book,chapter,
                        '<p>Saved chapter '..uid..'</p>',{},'',identity))
                end
                save('37')
                book.cached_chapters['39']=home..'/missing-chapter.epub'
                for index=30,329 do save(tostring(index+1000)) end
            end
        elseif fallback_catalog then
            book.cached_full_book=nil
            book.cached_chapters={['37']=input.standard}
        else book.cached_full_book=input.standard end
        book._library_account_key=host.library_db:accountKey()
        host.settings:set('books',books);host.settings:flush()
        local pointer=standard_record.native
        if fallback_to_eink then pointer=false end
        assert(host.settings:patch_reading_state(id,{native_home_resume=pointer,
            home_recent_at=standard_record.native.at,home_recent_account=book._library_account_key}))
    end
    local original_resume_file_id
    if input.mode=='invalid_resume' then
        local pointer=assert(host.settings:get_book(id).native_home_resume)
        original_resume_file_id=assert(pointer.entry.file_id)
        pointer.entry.file_id=nil
        assert(host.settings:patch_reading_state(id,{native_home_resume=pointer}))
    end
    host:showHome();local view=assert(host.shelf_view);local selected
    for _,book in ipairs(view.books) do if book.bookId==id then selected=book end end
    if input.mode=='switch' then
        assert(not selected,'other account saw native home history')
        require('weread.ui.download_library').show(host)
        pump(function() return host.shelf_view and host.shelf_view._discovery_tab=='downloads' end)
        assert(#host.shelf_view.books==0,'other account saw a saved EPUB on the downloads page')
        assert(not host.shelf_view._action_buttons,'other account saw unfinished downloads')
        print('WEREAD_NATIVE_HOME='..json.encode{ok=true,mode=input.mode,network_blocked=true})
        os.exit(0)
    end
    if input.mode=='downloads_pending' then
        local scope=assert(host.settings:get_auth_scope())
        local store=require('weread.lib.native_direct_batch_plan'):new(host.library_db,scope)
        local function current() return true end
        local empty_id='999991'
        assert(host.library_db:putBook{book_id=empty_id,title='Pending without chapters'})
        local catalog={book_id=id,version=1,reading_digest=string.rep('a',64),chapters={{},{},{}}}
        assert(store:begin(catalog,{first=1,last=2},nil,current))
        catalog.book_id=empty_id
        assert(store:begin(catalog,{first=2,last=3},nil,current))
        require('ui/network/manager').isConnected=function() return false end
        require('weread.ui.download_library').show(host)
        pump(function() return host.shelf_view and host.shelf_view._discovery_tab=='downloads' end)
        view=host.shelf_view
        for _,book in ipairs(view.books) do assert(book.bookId~=empty_id,'unfinished book claimed a downloaded file') end
        local util=require('weread.lib.plugin_util')
        local action=assert(view._action_buttons and view._action_buttons[1])
        assert(action.text==util.T(util.tr('Unfinished downloads · %1'),2))
        action:onTapSelectButton()
        pump(function() return view._shelf_popup end)
        local menu=view._shelf_popup
        assert(#menu.item_table==2 and menu.item_table[2].text:find('Pending without chapters',1,true),
            'unfinished list omitted the book without a local file')
        assert(menu.item_table[1].text:find(util.T(util.tr('Chapters %1–%2'),1,2),1,true))
        menu:onMenuSelect(menu.item_table[2])
        local dialog=assert(menu._shelf_popup)
        assert(dialog.buttons[1][1].text==util.tr('Continue download'))
        dialog.buttons[4][1].callback()
        pump(function() return not menu._shelf_popup end)
        assert(view._shelf_popup==menu,'cancelling an action lost the unfinished list')
        menu:onMenuSelect(menu.item_table[1])
        dialog=assert(menu._shelf_popup)
        assert(dialog.buttons[2][1].text==util.tr('Saved E-Ink chapters'))
        dialog.buttons[2][1].callback()
        pump(function() return host._native_direct_reading and host._native_direct_reading.menu end)
        local saved=host._native_direct_reading
        assert(saved.offline and saved.book.book_id==id and #saved.menu.item_table>0 and not view._shelf_popup)
        saved.menu:onMenuSelect(saved.menu.item_table[1])
        pump(function() return Reader.instance and Reader.instance.document and Reader.instance.document.file==input.path end)
        print('WEREAD_NATIVE_HOME='..json.encode{ok=true,mode=input.mode,network_blocked=true})
        os.exit(0)
    end
    if input.mode=='downloads_discard' then
        local scope=assert(host.settings:get_auth_scope())
        local store=require('weread.lib.native_direct_batch_plan'):new(host.library_db,scope)
        local tr=require('weread.lib.plugin_util').tr
        local empty_id='999991'
        local function current() return true end
        local function open_plans()
            require('weread.ui.download_library').show(host)
            pump(function() return host.shelf_view and host.shelf_view._discovery_tab=='downloads' end)
            local downloads=host.shelf_view
            assert(downloads._action_buttons[1]):onTapSelectButton()
            pump(function() return downloads._shelf_popup end)
            return downloads,downloads._shelf_popup
        end
        local function remove_prompt(menu,index)
            menu:onMenuSelect(menu.item_table[index])
            local action=assert(menu._shelf_popup)
            assert(action.buttons[3][1].text==tr('Remove resume record'))
            action.buttons[3][1].callback()
            pump(function() return menu._shelf_popup and menu._shelf_popup~=action end)
            local dialog=menu._shelf_popup
            assert(dialog.text==tr('Remove this resume record? Downloaded chapters will still be available.'))
            return dialog
        end
        local downloads,menu=open_plans()
        local original=assert(store:read(empty_id,current))
        remove_prompt(menu,2):onClose()
        assert(not menu._shelf_popup and #menu.item_table==2 and store:read(empty_id,current).revision==original.revision)
        local confirmation=remove_prompt(menu,2)
        local newer=assert(store:begin({book_id=empty_id,version=1,reading_digest=original.digest,chapters={{},{},{}}},
            {first=1,last=1},original,current))
        local failure
        host.showInfo=function(_,message) failure=message end
        confirmation.ok_callback()
        pump(function() return failure end)
        assert(failure==tr('Could not remove this resume record. Refresh the list and try again.')
            and host.shelf_view==downloads and downloads._shelf_popup==menu
            and store:read(empty_id,current).revision==newer.revision,'a stale confirmation removed the replacement')
        downloads,menu=open_plans()
        remove_prompt(menu,2).ok_callback()
        pump(function() return host.shelf_view~=downloads and host.shelf_view and host.shelf_view._shelf_popup end)
        downloads=host.shelf_view;menu=downloads._shelf_popup
        assert(#menu.item_table==1 and not store:read(empty_id,current),'removing a record lost the remaining task')
        remove_prompt(menu,1).ok_callback()
        pump(function() return host.shelf_view~=downloads and host.shelf_view and not host.shelf_view._action_buttons end)
        assert(not store:read(id,current) and #host.shelf_view.books==1 and host.shelf_view.books[1].bookId==id)
        local cache=require('weread.lib.native_direct_cache')
        assert(cache.identify(host.settings,scope.vid,input.path,current)
            and cache.identify(host.settings,scope.vid,input.alternative,current),'removing a plan affected a saved chapter')
        print('WEREAD_NATIVE_HOME='..json.encode{ok=true,mode=input.mode,network_blocked=true})
        os.exit(0)
    end
    if input.mode=='downloads_missing_all' then
        require('weread.ui.download_library').show(host)
        pump(function() return host.shelf_view and host.shelf_view._discovery_tab=='downloads' end)
        assert(#host.shelf_view.books==0,'the stale marker showed a book without saved EPUBs')
        print('WEREAD_NATIVE_HOME='..json.encode{ok=true,mode=input.mode,network_blocked=true})
        os.exit(0)
    end
    if input.store_search then
        local saved=assert(host.settings:get_book(id))
        assert(selected and type(saved.title)=='string' and saved.title~='' and selected.title==saved.title,
            'native search book not listed on home')
    else assert(selected and selected.title=='Synthetic book','native chapter not listed on home') end
    if fallback_catalog then
        require('ui/network/manager').isConnected=function() return false end
        local tr=require('weread.lib.plugin_util').tr
        local book=assert(host.settings:get_book(id))
        book.chapters={{chapterUid=37,title='Same title'},{chapterUid='38',title='Same title'},
            {chapterUid='39',title='Unavailable'}}
        local cache,scan,claims,usable
        local release_scan=home..'/allow-catalog-badge-scan'
        local function await_scan_release(parent)
            assert(tonumber(require('ffi').C.getpid())~=parent,'catalog badge files scanned on the UI')
            local lfs=require('libs/libkoreader-lfs')
            local deadline=socket.gettime()+30
            while not lfs.attributes(release_scan) do
                assert(socket.gettime()<deadline,'catalog badge scan was never released')
                socket.sleep(.01)
            end
        end
        if catalog_badges then
            for index=4,2200 do book.chapters[index]={chapterUid=index+1000,title='Chapter '..index} end
            book.chapters[2200],book.chapters[2]=book.chapters[2],book.chapters[2200]
            cache=require('weread.lib.native_direct_cache');scan=cache.saved_chapter_ids
            local ffi=require('ffi');local parent=tonumber(ffi.C.getpid())
            cache.saved_chapter_ids=function(...)
                await_scan_release(parent)
                return scan(...)
            end
        end
        local detail_cache,scan_detail,read_detail_catalog,release_detail
        if ordinary_badges then
            assert(host.library_db:putChapters(id,book.chapters))
            book.chapters=nil
            detail_cache=require('weread.ui.book_detail_cache_status');scan_detail=detail_cache.inspect
            release_detail=home..'/allow-detail-cache-scan'
            local parent=tonumber(require('ffi').C.getpid())
            local lfs=require('libs/libkoreader-lfs')
            read_detail_catalog=host.library_db.getChapters
            host.library_db.getChapters=function(...)
                assert(tonumber(require('ffi').C.getpid())~=parent,'book detail read the chapter database on the UI')
                return read_detail_catalog(...)
            end
            detail_cache.inspect=function(...)
                assert(tonumber(require('ffi').C.getpid())~=parent,'the book detail scanned chapter files on the UI')
                local deadline=socket.gettime()+30
                while not lfs.attributes(release_detail) do
                    assert(socket.gettime()<deadline,'detail cache scan was never released')
                    socket.sleep(.01)
                end
                return scan_detail(...)
            end
        end
        local detail=assert(host:showBookMenu(book))
        if ordinary_badges then
            local checking=tr('Checking cached chapters…')
            local job=assert(host._book_detail_cache_status)
            assert(detail.data.status_line:find(checking,1,true))
            local heartbeat=false;UI:scheduleIn(.1,function() heartbeat=true end)
            pump(function() return heartbeat end)
            assert(host._book_detail_cache_status==job and detail.data.status_line:find(checking,1,true))
            local focus_manager=require('ui/widget/focusmanager')
            for row,buttons in ipairs(detail.layout) do
                local item=buttons[1]._detail_action
                if item and item.text==tr('Read saved E-Ink chapter') then
                    detail:moveFocusTo(1,row,focus_manager.FORCED_FOCUS)
                end
            end
            local focused=assert(detail:getFocusItem()._detail_action)
            assert(focused.text==tr('Read saved E-Ink chapter'))
            host:onSuspend();assert(not host._book_detail_cache_status and not job.worker.job)
            host:onResume();assert(host._book_detail_cache_status and host._book_detail_cache_status~=job)
            assert(io.open(release_detail,'wb')):close()
            pump(function() return not host._book_detail_cache_status end)
            assert(os.remove(release_detail));detail_cache.inspect=scan_detail
            host.library_db.getChapters=read_detail_catalog
            local expected=require('ffi/util').template(tr('Cached %1/%2 chapters'),'301','2200')
            assert(host._book_detail_view==detail and detail.data.status_line:find(expected,1,true) and not book.chapters,
                'book detail reported the wrong number of saved files')
            assert(detail:getFocusItem()._detail_action==focused,'adding download actions changed the focused action')
            local actions={}
            for _,item in ipairs(detail.data.actions) do actions[item.text]=true end
            assert(actions[tr('Downloaded chapters')] and actions[tr('Clear book cache')] and actions[tr('Read cached copy')])
        end
        local release_catalog_read
        if ordinary_badges then
            local parent=tonumber(require('ffi').C.getpid())
            claims=require('weread.lib.chapter_cache_claim');usable=claims.usable
            claims.usable=function(...)
                await_scan_release(parent)
                return usable(...)
            end
            release_catalog_read=home..'/allow-local-catalog-read'
            local lfs=require('libs/libkoreader-lfs')
            host.library_db.getChapters=function(...)
                assert(tonumber(require('ffi').C.getpid())~=parent,'chapter picker read the catalog on the UI')
                local deadline=socket.gettime()+30
                while not lfs.attributes(release_catalog_read) do
                    assert(socket.gettime()<deadline,'local catalog read was never released')
                    socket.sleep(.01)
                end
                return read_detail_catalog(...)
            end
        end
        local action
        for _,button in ipairs(detail._footer_actions) do if button.text==tr('☷ Chapter list') then action=button end end
        UI:forceRePaint();assert(action):onTapFooterAction()
        if release_catalog_read then
            local request=assert(host._catalog_request)
            local responsive=false
            UI:scheduleIn(.1,function() responsive=true end)
            pump(function() return responsive end)
            assert(host._book_detail_view==detail and host._catalog_request==request and not host._chapter_list_view)
            host:onSuspend()
            assert(not host._catalog_request and not request.worker.job and not host._chapter_list_view)
            host:onResume()
            assert(not host._catalog_request and not host._chapter_list_view)
            action:onTapFooterAction()
            assert(io.open(release_catalog_read,'wb')):close()
            pump(function() return host._chapter_list_view~=nil end)
            assert(os.remove(release_catalog_read))
            host.library_db.getChapters=read_detail_catalog
            assert(not host._catalog_request and #book.chapters==2200)
        end
        local catalog=assert(host._chapter_list_view)
        if catalog_badges then
            assert(#catalog.chapters==2200)
            local before=assert(host._catalog_download_status)
            local heartbeat=false;UI:scheduleIn(.1,function() heartbeat=true end)
            pump(function() return heartbeat end)
            local label=tr('E-Ink saved')
            local first_label=ordinary_badges and tr('Cached') or label
            assert(host._catalog_download_status==before and catalog.chapters[1].status~=first_label)
            local deferred
            if ordinary_badges then
                local update=catalog.updateChapterStatuses
                catalog.updateChapterStatuses=function(self,...)
                    local result=update(self,...)
                    deferred=self._chapter_status_update~=nil and self._chapter_rows[1].status~=first_label
                    return result
                end
            end
            if input.mode=='fallback_eink_catalog_badges' then
                host:onSuspend()
                assert(not host._catalog_download_status and not before.worker.job)
                host:onResume()
                assert(host._catalog_download_status and host._catalog_download_status~=before)
            end
            local scroll=catalog._nav_scroll
            local offset=scroll:getScrolledOffset().y
            local focus=catalog:getFocusItem()
            local set_dirty=UI.setDirty
            local region,count
            UI.setDirty=function(self,widget,kind,rect,...)
                if widget==catalog and kind=='ui' and rect then region,count=rect,(count or 0)+1 end
                return set_dirty(self,widget,kind,rect,...)
            end
            assert(io.open(release_scan,'wb')):close()
            pump(function() return not host._catalog_download_status end)
            if ordinary_badges then assert(deferred,'the dense badge update did not yield') end
            pump(function() return not catalog._chapter_status_update end)
            UI.setDirty=set_dirty;cache.saved_chapter_ids=scan
            if claims then claims.usable=usable end
            assert(os.remove(release_scan))
            assert(host._chapter_list_view==catalog and catalog.chapters[1].status==first_label
                and catalog.chapters[3].status~=label and catalog.chapters[3].status~=tr('Cached')
                and catalog:getFocusItem()==focus and scroll:getScrolledOffset().y==offset)
            assert(count==1 and region.h==catalog._chapter_rows[1].dimen.h,'badge refresh redrew more than the visible row')
            local other_saved=input.mode~='fallback_eink_catalog_badges_invalid'
            assert((catalog.chapters[2200].status==label)==other_saved and not catalog._chapter_rows[2200].frame)
            if ordinary_badges then
                for index=30,329 do
                    assert(catalog.chapters[index].status==first_label and not catalog._chapter_rows[index].frame)
                end
            end
            catalog.on_search()
            local search=assert(catalog._shelf_popup)
            search:setInputText('Same title');search.buttons[1][2].callback()
            pump(function() return host._chapter_list_view~=catalog end)
            local filtered=assert(host._chapter_list_view)
            assert(#filtered.chapters==2 and filtered.chapters[1].status==first_label
                and (filtered.chapters[2].status==label)==other_saved and not host._catalog_download_status)
            print('WEREAD_NATIVE_HOME='..json.encode{ok=true,mode=input.mode,network_blocked=true})
            os.exit(0)
        end
        assert(#catalog.chapters==3)
        local online=input.mode=='fallback_eink_catalog_online'
        local notice,requested
        host.showInfo=function(_,text) notice=text end
        local request_log=home..'/catalog-unexpected-request'
        if online then
            host.isNetworkLinkAvailable=function() return true end
            host.isNetworkConnected=host.isNetworkLinkAvailable
            host.client.request=function()
                assert(io.open(request_log,'w')):close()
                error('saved chapter selection attempted a network request')
            end
            local download=host.downloadChapterAndRead
            host.downloadChapterAndRead=function(self,target,chapter,...)
                requested=chapter
                return download(self,target,chapter,...)
            end
        end
        local function cancel_download(chapter)
            pump(function() return requested or notice end)
            local confirmation=UI:getTopmostVisibleWidget()
            assert(requested==chapter and not notice and confirmation.ok_text==tr('Download'),
                'the catalog did not offer the ordinary chapter download')
            UI:close(confirmation)
            requested=nil
        end
        catalog.on_select(catalog.chapters[3].source)
        if online then cancel_download(catalog.chapters[3].source)
        else
            pump(function() return notice end)
            assert(notice==tr('This chapter is not saved on this device. Connect to download it.'))
        end
        assert(not host._native_direct_reading and host._chapter_list_view==catalog and not Reader.instance)
        local function choose_saved()
            catalog.on_select(catalog.chapters[1].source)
            pump(function() return requested or host._native_direct_reading and host._native_direct_reading.menu end)
            assert(not requested,'the catalog offered a download before checking the matching E-Ink copy')
            local ctx=assert(host._native_direct_reading)
            assert(ctx.offline and ctx.catalog_owner==catalog and #ctx.menu.item_table==1 and not Reader.instance)
            assert(ctx.menu.title==tr('Choose a saved chapter copy'))
            return ctx.menu
        end
        UI:close(choose_saved())
        assert(host._chapter_list_view==catalog and not host._native_direct_reading and not Reader.instance)
        if online then
            local saved=choose_saved()
            saved:onLeftButtonTap()
            local actions=assert(saved._shelf_popup)
            assert(actions.buttons[2][1].text==tr('Download chapter and read'))
            actions.buttons[2][1].callback()
            cancel_download(catalog.chapters[1].source)
            assert(host._chapter_list_view==catalog and not host._native_direct_reading and not Reader.instance)
        end
        local menu=choose_saved()
        if input.mode=='fallback_eink_catalog_closed' then
            UI:close(catalog)
            menu:onMenuSelect(menu.item_table[1])
            assert(not host._native_direct_reading and not Reader.instance,'the closed ordinary catalog opened a saved chapter')
        else
            menu:onMenuSelect(menu.item_table[1]);pump(function() return Reader.instance end)
            local document=Reader.instance.document
            local file=assert(io.open(home..'/anchor','rb'));local anchor=assert(file:read('*a'));file:close()
            assert(document.file==input.path and document:isXPointerInCurrentPage(anchor),'the wrong chapter or page opened')
        end
        assert(not require('libs/libkoreader-lfs').attributes(request_log),'saved chapter selection used the network')
        print('WEREAD_NATIVE_HOME='..json.encode{ok=true,mode=input.mode,network_blocked=true})
        os.exit(0)
    end
    if fallback_to_eink then
        require('ui/network/manager').isConnected=function() return false end
        local file=assert(io.open(input.standard,'rb'));local original=assert(file:read('*a'));file:close()
        local missing=input.mode=='fallback_eink_missing_home'
        local cancel=input.mode=='fallback_eink_downloads_cancel'
        if missing then assert(os.rename(input.standard,input.standard..'.moved')) end
        if input.mode:match('^fallback_eink_downloads') then
            require('weread.ui.download_library').show(host)
            pump(function() return host.shelf_view and host.shelf_view._discovery_tab=='downloads' end)
            view=assert(host.shelf_view)
            local row=assert(view.books[1]);assert(#view.books==1 and row._download_standard and row._download_eink)
            view.on_hold(row)
            local action=assert(view._shelf_popup).buttons[1][1]
            assert(action.text==require('weread.lib.plugin_util').tr('Continue reading'));action.callback()
        else
            assert(selected._cached,'the recent book had no download badge')
            view.on_select(selected)
        end
        pump(function() return host._native_direct_reading and host._native_direct_reading.menu end)
        local ctx=assert(host._native_direct_reading)
        local menu=assert(ctx.menu);assert(ctx.offline and not Reader.instance and #menu.item_table==2)
        assert(menu.subtitle==require('weread.lib.plugin_util').tr('The standard download is unavailable. Choose a saved E-Ink chapter.'))
        if cancel then
            UI:close(menu)
            assert(not Reader.instance and not host._native_direct_reading and host.shelf_view==view)
            local saved=assert(host.settings:get_book(id))
            assert(saved.cached_full_book==input.standard and not saved.native_home_resume)
        else
            menu:onMenuSelect(menu.item_table[1]);pump(function() return Reader.instance end)
            local document=Reader.instance.document
            local saved=assert(io.open(home..'/anchor','rb'));local anchor=assert(saved:read('*a'));saved:close()
            assert(document.file==input.path and document:isXPointerInCurrentPage(anchor),'E-Ink copy lost its own reading position')
        end
        if missing then
            assert(not io.open(input.standard,'rb'),'missing EPUB was replaced')
            assert(os.rename(input.standard..'.moved',input.standard))
        end
        file=assert(io.open(input.standard,'rb'));assert(file:read('*a')==original);file:close()
        print('WEREAD_NATIVE_HOME='..json.encode{ok=true,mode=input.mode,network_blocked=true})
        os.exit(0)
    end
    if input.mode:match('^select_') then
        assert(standard_record)
        require('ui/network/manager').isConnected=function() return false end
        local tr=require('weread.lib.plugin_util').tr
        local native=input.mode=='select_native_downloads' or input.mode=='select_filtered_eink'
        local target=native and input.path or input.standard
        local anchor=standard_record.anchor
        local restore
        if input.mode=='select_standard_detail' then
            local details=assert(host:showBookMenu(assert(host.settings:get_book(id))))
            assert(details._footer_actions[3].text==tr('▤ Continue reading'))
            local choose
            for _,button in ipairs(details._action_buttons) do
                if button.text==tr('Read standard download') then choose=button end
            end
            UI:forceRePaint();assert(choose,'ordinary copy is missing from the detail actions'):onTapSelectButton()
        elseif input.mode:match('^select_filtered_') then
            restore=dofile(arg[1]..'/spec/koreader/download_filter_tap_case.lua')(host,id,native,pump)
        else
            require('weread.ui.download_library').show(host)
            pump(function() return host.shelf_view and host.shelf_view._discovery_tab=='downloads' end)
            view=host.shelf_view
            assert(#view.books==1 and view.books[1].bookId==id)
            view.on_hold(view.books[1])
            local buttons=assert(view._shelf_popup).buttons
            assert(buttons[1][1].text==tr('Continue reading'))
            assert(buttons[2][1].text==tr('Read standard download')
                and buttons[3][1].text==tr('Read saved E-Ink chapter'),'mixed downloads do not offer both formats')
            if input.mode=='select_removed_downloads' then
                local unavailable
                host.showInfo=function(_,message) unavailable=message end
                assert(os.rename(input.standard,input.standard..'.moved'))
                buttons[2][1].callback()
                pump(function() return unavailable end)
                assert(os.rename(input.standard..'.moved',input.standard))
                assert(unavailable==tr('No cached file.') and not Reader.instance and not host._native_direct_reading,
                    'expired standard action opened a book or silently switched formats')
                print('WEREAD_NATIVE_HOME='..json.encode{ok=true,mode=input.mode,network_blocked=true})
                os.exit(0)
            elseif input.mode=='select_native_downloads' then
                buttons[3][1].callback()
            else buttons[2][1].callback() end
        end
        if native then
            pump(function() return host._native_direct_reading and host._native_direct_reading.menu end)
            local menu=host._native_direct_reading.menu
            assert(not Reader.instance and #menu.item_table==2,'explicit E-Ink selection bypassed the saved chapters')
            menu:onMenuSelect(menu.item_table[1])
            local file=assert(io.open(home..'/anchor','rb'));anchor=assert(file:read('*a'));file:close()
        end
        pump(function()
            if input.mode=='select_filtered_standard' then
                assert(not host._book_detail_view,'a tap on the standard download reopened its details')
            end
            return Reader.instance and Reader.instance.document.file==target
        end)
        assert(Reader.instance.document:isXPointerInCurrentPage(anchor),'the selected copy did not restore its own page')
        if restore then restore() end
        print('WEREAD_NATIVE_HOME='..json.encode{ok=true,mode=input.mode,network_blocked=true})
        os.exit(0)
    end
    local message
    local damage=standard_record or input.mode=='damage' or input.mode=='detail_damage'
        or input.mode=='shelf_damage' or input.mode=='no_alternative' or input.mode=='invalid_resume'
    local shelf=input.mode=='shelf_detail' or input.mode=='shelf_damage' or input.mode=='standard_shelf'
    local repair=input.mode=='downloads_repair' or input.mode=='downloads_repair_unwritable'
    local downloads=input.mode=='downloads' or input.mode=='downloads_choose' or input.mode=='standard_downloads' or repair
    local quick=input.mode=='quick_home' or input.mode=='quick_shelf' or input.mode=='quick_store' or input.mode=='quick_choose'
    local choose=input.mode=='downloads_choose' or input.mode=='quick_choose' or repair
    local before_resume,before_pending,invalidated,touched,dispatched
    local function read_reminder(entry)
        local scope=assert(host.settings:get_auth_scope())
        return require('weread.lib.native_direct_pending').read(host.library_db,host.settings,scope,entry,
            function() return host.settings:auth_scope_matches(scope) end)
    end
    if dispatch_swap or dispatch_auth or dispatch_epoch then
        before_resume=assert(host.settings:get_book(id).native_home_resume)
        before_pending=assert(read_reminder(before_resume.entry))
        local close=host.closeWeReadUI
        local epoch=host.settings:get('auth_epoch',0)
        local open_document=host.ui.openFile
        host.ui.openFile=function(manager,path,...)
            if path==input.path then dispatched=true end
            return open_document(manager,path,...)
        end
        host.showInfo=function(_,text) message=text end
        local open=host.openFile
        host.openFile=function(widget,path,...)
            assert(path==input.path and not invalidated,'resume chose an unexpected archive')
            return open(widget,path,...)
        end
        host.closeWeReadUI=function(widget,...)
            close(widget,...)
            if invalidated then return end
            assert(not widget.shelf_view and not widget._book_detail_view,'the old overlays survived closure')
            invalidated=true
            if dispatch_auth then
                widget.settings:set('auth_epoch',epoch+1);widget.settings:flush()
                return
            elseif dispatch_epoch then
                widget.discovery_epoch=widget.discovery_epoch+1
                return
            end
            local path=input.path
            local lfs=require('libs/libkoreader-lfs')
            local stat=assert(lfs.attributes(path))
            local original=assert(io.open(path,'rb'))
            local bytes=assert(original:read('*a'));assert(original:close())
            local replacement=assert(io.open(path..'.dispatch-copy','wb'))
            assert(replacement:write(bytes));assert(replacement:close())
            assert(lfs.touch(path..'.dispatch-copy',stat.access,stat.modification))
            local other=assert(lfs.attributes(path..'.dispatch-copy'))
            assert(stat.ino~=other.ino and stat.size==other.size and stat.modification==other.modification)
            assert(os.rename(path,path..'.verified'))
            assert(os.rename(path..'.dispatch-copy',path))
        end
    elseif dispatch_touch then
        local open=host.ui.openFile
        host.ui.openFile=function(manager,path,...)
            assert(path==input.path,'resume chose an unexpected archive')
            local lfs=require('libs/libkoreader-lfs')
            local stat=assert(lfs.attributes(path))
            -- Exercise KOReader's permitted access-time change independently
            -- of the clock's timestamp resolution during book opening.
            socket.sleep(1.1)
            assert(lfs.touch(path,stat.access+1,stat.modification))
            local observed=assert(lfs.attributes(path))
            assert(observed.ino==stat.ino and observed.modification==stat.modification and observed.change~=stat.change)
            touched=true
            return open(manager,path,...)
        end
    end
    if damage then host.showInfo=function(_,text) message=text end end
    if shelf then
        -- Book details use the device link state, without a live DNS probe.
        local network=require('ui/network/manager')
        network.isConnected=function() return false end
        host:applyShelfSnapshot({{bookId=id,title='Synthetic book',author='Fixture'}},{})
        host:showShelfView('books',nil,nil,{skip_cover_fetch_once=true,skip_progress_fetch_once=true})
        local shelf_view=assert(host.shelf_view);local shelf_book
        for _,book in ipairs(shelf_view.books) do if book.bookId==id then shelf_book=book end end
        assert(shelf_book,'native chapter not listed on shelf')
        shelf_view.on_select(shelf_book,'books')
        assert(host._book_detail_view,'shelf selection did not open offline details')
    elseif input.mode=='detail' or input.mode=='detail_damage' or input.mode=='detail_closed' or input.mode=='dispatch_detail_swap' then
        host:showBookMenu(assert(host.settings:get_book(id)))
    end
    if downloads or quick then
        if choose then assert(host.settings:patch_reading_state(id,{native_home_resume=false})) end
        if input.mode=='downloads_repair_unwritable' then
            local files=require('weread.lib.notes_export_file');local create=files.create
            files.create=function(directory,label,extension)
                if label=='native-presence' then return nil end
                return create(directory,label,extension)
            end
        end
        if downloads then
            require('weread.ui.download_library').show(host)
            pump(function() return host.shelf_view and host.shelf_view._discovery_tab=='downloads' end)
        elseif input.mode=='quick_shelf' then
            host:applyShelfSnapshot({{bookId=id,title='Synthetic book'}},{})
            host:showShelfView('books',nil,nil,{skip_cover_fetch_once=true,skip_progress_fetch_once=true})
        elseif input.mode=='quick_store' then
            host:showDiscoveryPage('store',{{bookId=id,title='Synthetic book'}},{title='Synthetic search'})
        end
        view=assert(host.shelf_view);local cached
        for _,book in ipairs(view.books) do if book.bookId==id then cached=book end end
        assert(cached,'native chapter missing from the browse page')
        require('ui/network/manager').isConnected=function() return false end
        local rejected=false
        host.showOffline=function() rejected=true end
        if input.mode=='downloads_repair_unwritable' then
            view.on_select(cached,'books')
            local detail=assert(host._book_detail_view,'repaired book could not open its local details')
            UI:forceRePaint()
            local action
            for _,button in ipairs(detail._footer_actions) do
                if button.text==require('weread.lib.plugin_util').tr('▤ Read') then action=button;break end
            end
            assert(action,'the recovered book had no primary action'):onTapFooterAction()
        else
            view.on_hold(cached)
            local button=assert(view._shelf_popup).buttons[1][1]
            local tr=require('weread.lib.plugin_util').tr
            assert(button.text==tr(downloads and 'Read downloaded copy' or 'Read now')
                or downloads and button.text==tr('Continue reading'))
            button.callback()
        end
        pump(function() return rejected or Reader.instance or host._native_home_resume or host._native_direct_reading end)
        assert(not rejected,'browse shortcut reported offline despite the saved E-Ink chapter')
        if choose then
            pump(function() return host._native_direct_reading and host._native_direct_reading.menu end)
            local menu=host._native_direct_reading.menu
            assert(#menu.item_table>=1,'no saved E-Ink chapter offered')
            menu:onMenuSelect(menu.item_table[1])
        end
    elseif shelf or input.mode=='detail' or input.mode=='detail_damage' or input.mode=='detail_closed' or input.mode=='dispatch_detail_swap' then
        local detail=assert(host._book_detail_view);local action
        for _,button in ipairs(detail._footer_actions) do
            if button.text==require('weread.lib.plugin_util').tr('▤ Continue reading') then action=button end
        end
        assert(action and action.enabled~=false,'missing primary detail resume action')
        UI:forceRePaint()
        if input.mode=='detail_closed' then
            UI:close(detail)
            assert(not host._book_detail_view,'detail did not close')
            action.callback()
            assert(not Reader.instance and not host._native_home_resume,'closed detail started a resume')
            print('WEREAD_NATIVE_HOME='..json.encode{ok=true,mode=input.mode,network_blocked=true})
            os.exit(0)
        end
        action:onTapFooterAction()
    else view.on_select(selected,'books') end
    if dispatch_swap or dispatch_auth or dispatch_epoch then
        pump(function() return invalidated end)
        assert(not dispatched and not Reader.instance,
            'offline resume dispatched a cached chapter whose proof changed during menu closure')
        if dispatch_swap then
            assert(message and host.shelf_view and host.shelf_view~=view and host.shelf_view._discovery_tab=='home',
                'late refusal did not return to the saved Home view')
            assert(os.rename(input.path..'.verified',input.path))
        else
            assert(not host.shelf_view,'stale Home view was restored after a scope change')
            if dispatch_auth then
                host.settings:set('auth_epoch',host.settings:get('auth_epoch')-1);host.settings:flush()
            end
        end
        local saved=assert(require('weread.lib.settings'):new():get_book(id).native_home_resume)
        assert(saved.entry.copy==before_resume.entry.copy and saved.at==before_resume.at
            and saved.xpointer==before_resume.xpointer and saved.render_sha256==before_resume.render_sha256,
            'the refused archive changed the original Home shortcut')
        local pending=assert(read_reminder(before_resume.entry))
        assert(pending.copy==before_pending.copy and pending.xpointer==before_pending.xpointer,
            'the refused archive changed the original offline reminder')
        print('WEREAD_NATIVE_HOME='..json.encode{ok=true,mode=input.mode,network_blocked=true})
        return
    end
    if damage then
        local function picker()
            local job=host._native_direct_reading
            return job and job.menu
        end
        local function alternative_confirmation()
            local job=host._native_direct_reading
            return job and job.confirm
        end
        pump(function() return message or Reader.instance or picker() or standard_record and alternative_confirmation() end)
        assert(not Reader.instance,'fallback opened a chapter without a selection')
        local tr=require('weread.lib.plugin_util').tr
        if not shelf and input.mode~='detail_damage' then
            assert(not host._book_detail_view and host.shelf_view==view,'resume recovery opened another detail or left its list')
        end
        if input.mode=='standard_menu' then
            local menu=assert(picker(),'no E-Ink chapters alongside the standard fallback')
            assert(#menu.item_table==1 and not alternative_confirmation())
            local function standard_action()
                menu:onLeftButtonTap()
                local buttons=assert(menu._shelf_popup).buttons
                for _,row in ipairs(buttons) do
                    if row[1].text==tr('Read standard download') then return row[1].callback end
                end
                error('no standard download action in the fallback')
            end
            local select_standard=standard_action()
            assert(os.rename(input.standard,input.standard..'.moved'))
            select_standard();pump(function() return message end)
            assert(message==tr('No cached file.') and picker()==menu and host.shelf_view==view and not Reader.instance)
            assert(os.rename(input.standard..'.moved',input.standard))
            local Archive=require('weread.lib.source_archive')
            local Popup=require('weread.ui.shelf_popup')
            local ffi,lfs=require('ffi'),require('libs/libkoreader-lfs')
            local readable,pid=Archive.epub_container_readable,tonumber(ffi.C.getpid())
            local reached=home..'/standard-fallback-verification-reached'
            local release=home..'/standard-fallback-verification-release'
            Archive.epub_container_readable=function(path)
                if path==input.standard then
                    assert(tonumber(ffi.C.getpid())~=pid,'standard copy verification blocked the interface')
                    assert(assert(io.open(reached,'wb')):close())
                    local deadline=socket.gettime()+12
                    while not lfs.attributes(release) do assert(socket.gettime()<deadline);socket.sleep(.01) end
                end
                return readable(path)
            end
            local redraws=0
            Popup.redrawForMetadata(host,view,function() redraws=redraws+10 end)
            standard_action()()
            pump(function() return host._cached_chapter_open and host._cached_chapter_open.busy
                and lfs.attributes(reached) end)
            local job=host._cached_chapter_open
            assert(job.owner==view and host.shelf_view==view and not Reader.instance and not picker())
            assert(redraws==0 and job.pending_shelf_redraw and not Popup.canRedrawNow(host,view),
                'the native fallback released a pending bookshelf refresh before verifying the standard copy')
            Popup.redrawForMetadata(host,view,function() redraws=redraws+1 end)
            job.busy:onTapClose()
            assert(not host._cached_chapter_open and not host.busy_message and UI:getTopmostVisibleWidget()==view
                and not Reader.instance,'cancelling standard-copy verification lost the opening page')
            pump(function() return redraws~=0 end)
            assert(redraws==1,'cancelling did not apply the latest bookshelf refresh exactly once')
            local saved=assert(host.settings:get_book(id)).native_home_resume
            assert(saved.entry.file_id==standard_record.native.entry.file_id,'cancelling changed the E-Ink resume record')
            assert(os.remove(reached))
            view.on_select(selected,'books')
            pump(function() return picker() end)
            menu=assert(picker())
            assert(#menu.item_table==1)
            standard_action()()
            pump(function() return lfs.attributes(reached)~=nil end)
            Popup.redrawForMetadata(host,view,function() redraws=redraws+10 end)
            assert(redraws==1,'metadata refresh ran while checking the replacement copy')
            assert(assert(io.open(release,'wb')):close())
            pump(function() return Reader.instance and Reader.instance.document.file==input.standard end)
            UI:setInputTimeout(0);UI:handleInput()
            Archive.epub_container_readable=readable
            assert(redraws==1,'opening the reader redrew the closed bookshelf')
            assert(Reader.instance.document:isXPointerInCurrentPage(standard_record.anchor),
                'mixed resume fallback lost the ordinary saved page')
        elseif input.mode=='invalid_resume' then
            local menu=assert(picker(),'incomplete resume identity did not offer local copies')
            assert(#menu.item_table==2,'incomplete identity removed a usable copy from the list')
            UI:close(menu);menu:onMenuSelect(menu.item_table[1])
            local pointer=assert(host.settings:get_book(id).native_home_resume)
            assert(host.shelf_view==view and not Reader.instance and not host._native_direct_reading and not pointer.entry.file_id)
            pointer.entry.file_id=original_resume_file_id
            assert(host.settings:patch_reading_state(id,{native_home_resume=pointer}))
        elseif standard_record then
            local dialog=assert(alternative_confirmation(),'other downloaded EPUB was not offered')
            assert(dialog.ok_text==tr('Read cached copy') and not picker())
            if input.mode=='standard_cancel' then
                UI:close(dialog);dialog.ok_callback()
                local after=assert(host.settings:get_book(id).native_home_resume)
                assert(after.entry.file_id==standard_record.native.entry.file_id and not Reader.instance
                    and not host._native_direct_reading,'cancelling changed the previous resume or allowed the old button')
            else
                dialog.ok_callback()
                assert(host._cached_chapter_open and host._cached_chapter_open.owner==(host._book_detail_view or view)
                    and not Reader.instance,'confirming the standard copy skipped background verification')
                pump(function() return Reader.instance and Reader.instance.document.file==input.standard end)
                assert(Reader.instance.document:isXPointerInCurrentPage(standard_record.anchor),
                    'standard download lost its own saved reading position')
            end
        elseif input.mode=='no_alternative' then
            assert(message==tr('No usable saved E-Ink chapters for this book and account. Existing files are kept.')
                and not picker(),'missing alternatives were not reported')
        else
            local menu=assert(picker(),'saved alternatives were not offered')
            assert(#menu.item_table==1 and menu.item_table[1].select_enabled,'the failed copy was still offered')
            local original=assert(host.settings:get_book(id).native_home_resume)
            assert(original.entry.chapter_uid=='37','showing alternatives changed the recent chapter')
            if input.mode=='detail_damage' then
                menu:onMenuSelect(menu.item_table[1])
                pump(function() return Reader.instance and Reader.instance.document.file==input.alternative end)
                local alternative_file=assert(io.open(home..'/alternative-anchor','rb'))
                local alternative_anchor=assert(alternative_file:read('*a'));alternative_file:close()
                assert(Reader.instance.document:isXPointerInCurrentPage(alternative_anchor),'alternative did not restore its local page')
                assert(not Reader.instance.weread:detectWeReadBook())
            else
                UI:close(menu);menu:onMenuSelect(menu.item_table[1])
                assert(not Reader.instance and not host._native_direct_reading,'closed chooser started a chapter open')
            end
        end
        print('WEREAD_NATIVE_HOME='..json.encode{ok=true,mode=input.mode,network_blocked=true})
        os.exit(0)
    end
    pump(function() return Reader.instance and Reader.instance.document and Reader.instance.document.file==input.path end)
    local reader=Reader.instance
    local expected_page=input.mode=='sidecar_newer' and '/sidecar-first' or '/anchor'
    local anchor=input.anchor
    if not checkpoint_recovery then
        local file=assert(io.open(home..expected_page,'rb'));anchor=assert(file:read('*a'));file:close()
    end
    assert(reader.document:isXPointerInCurrentPage(anchor),'native page was not restored')
    assert(not reader.weread:detectWeReadBook(),'native resume gained Web position authority')
    if dispatch_touch then
        assert(touched and #reader.annotation.annotations==1 and reader.weread._native_home_verified_open,
            'the original archive lost its verified session after an access-time change')
    end
    if checkpoint_recovery then
        local active=reader.weread
        local ctx=assert(active._native_direct_reconnect)
        pump(function() return ctx.reminder_loaded end)
        local stored=assert(require('weread.lib.native_direct_pending').read(active.library_db,active.settings,ctx.scope,ctx.entry,
            function() return reader==Reader.instance and active.settings:auth_scope_matches(ctx.scope) end))
        assert(stored.xpointer==input.reminder
            and reader.document:isXPointerInCurrentPage(stored.xpointer)==(input.anchor==input.reminder),
            'home backup restored the older reminder as the reading page or changed that reminder')
    end
    if sidecar_case then
        assert(#reader.annotation.annotations==1,'recovering the page lost the bookmark')
        if input.mode=='sidecar_missing' then
            reader:onClose(false)
            local restored=require('docsettings'):open(input.path):readSetting('last_xpointer')
            assert(type(restored)=='string' and restored~='','the restored page was not saved to KOReader')
        end
    end
    if input.mode=='duplicate_interrupted' then
        local active=reader.weread
        local proof=assert(active._native_home_verified_open)
        local transfer=assert(proof.transfer,'pending verification was lost during the handoff')
        reader:onClose(false)
        local fresh=require('weread.lib.settings'):new()
        local saved=assert(fresh:get_book(id).native_home_resume)
        assert(saved.entry.copy==0 and saved.xpointer and saved.render_sha256,'a quick close lost the retryable source')
        local original=assert(require('weread.lib.native_direct_pending').read(require('weread.lib.library_db'):new(fresh),
            fresh,proof.scope,saved.entry,function() return fresh:auth_scope_matches(proof.scope) end))
        assert(original.xpointer==transfer.expected.xpointer,'closing before rebind changed the original reminder')
    end
    if input.mode=='reopen_duplicate' then
        local active=reader.weread
        local ctx=assert(active._native_direct_reconnect)
        pump(function() return not active._native_home_resume end)
        local pending=require('weread.lib.native_direct_pending')
        local function live() return reader==Reader.instance and active.settings:auth_scope_matches(ctx.scope) end
        local restored=assert(pending.read(active.library_db,active.settings,ctx.scope,ctx.entry,live))
        assert(restored.copy>0 and not ctx.dirty and not reader.document:isXPointerInCurrentPage(restored.xpointer),
            'restoring a local page replaced or dirtied the older offline reminder')
        local next_page=math.min(reader.document:getPageCount(),reader:getCurrentPage()+1)
        assert(next_page>reader:getCurrentPage())
        reader.rolling:onGotoPage(next_page);UI:forceRePaint()
        local updated=assert(reader.document:getXPointer())
        local anchor_file=assert(io.open(home..'/anchor','wb'));assert(anchor_file:write(updated));assert(anchor_file:close())
        reader:onClose(false)
        local fresh=require('weread.lib.settings'):new()
        local saved=assert(fresh:get_book(id).native_home_resume)
        assert(saved.entry.copy>0 and saved.xpointer and saved.render_sha256,'replacement page was not saved on close')
        local latest=assert(pending.read(require('weread.lib.library_db'):new(fresh),fresh,ctx.scope,saved.entry,
            function() return fresh:auth_scope_matches(ctx.scope) end))
        assert(latest.xpointer==updated and latest.xpointer~=restored.xpointer,
            'reading in the replacement failed to advance the offline reminder to the exact page')
    end
    if input.mode=='reopen_outage' or input.mode=='reopen_reconnect_retry' then
        local active=reader.weread
        local ctx=assert(active._native_direct_reconnect)
        pump(function() return ctx.reminder_loaded end)
        assert(ctx.record and ctx.record.xpointer==anchor and not ctx.autosave_task and not ctx.dialog,
            'fresh offline process did not restore the exact reminder')
    end
    if input.progress_estimate then
        local expected=input.progress_estimate;local active=reader.weread
        assert(input.mode=='reopen' and type(expected)=='table')
        assert(active:onShowWeReadQuickMenu())
        pump(function()
            local top=UI:getTopmostVisibleWidget()
            return top and type(top.getButtonById)=='function' and top:getButtonById('reader_progress')~=nil
        end)
        assert(UI:getTopmostVisibleWidget():getButtonById('reader_progress')):onTapSelectButton()
        pump(function() return active._weread_reader_progress~=nil end)
        local state=assert(active._weread_reader_progress)
        local wanted=(expected.before+expected.words*state.snapshot.percent/100)/expected.total*100
        assert(type(state.whole_estimate)=='number' and math.abs(state.whole_estimate-wanted)<1e-7,
            'native progress estimate differed from independent catalog weights')
        local util=require('weread.lib.plugin_util')
        assert(state.dialog.title:find(util.T(util.tr('Chapter %1 / %2'),tostring(expected.order),tostring(expected.count)),1,true),
            'native progress panel displayed the wrong chapter')
        assert(reader.document:isXPointerInCurrentPage(anchor),'progress panel changed the reading page')
        UI:close(state.dialog)
    end
end
local result={ok=true,mode=input.mode,network_blocked=true}
if input.progress_estimate then result.progress_estimate=true end
print('WEREAD_NATIVE_HOME='..json.encode(result))
os.exit(0)
