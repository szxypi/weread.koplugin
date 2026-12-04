-- Real packaged ReaderUI, HTTP, independent archive and native cloud navigation.
require('setupkoenv')
local home=assert(os.getenv('KO_HOME'))
local evidence=assert(os.getenv('WEREAD_EVIDENCE'))
G_defaults=require('luadefaults'):open()
G_reader_settings=require('luasettings'):open(home..'/settings.reader.lua')
G_reader_settings:saveSetting('extra_plugin_paths',{home..'/plugins'})
require('gettext').changeLang('zh_CN')
local Device=require('device')
require('document/canvascontext'):init(Device)
local Loader=require('pluginloader')
Loader.enabled_plugins,Loader.disabled_plugins,Loader.loaded_plugins={},{},{}
for _,entry in ipairs(Loader:_discover()) do if entry.name=='weread' then Loader:_load{entry} end end
assert(#Loader.enabled_plugins==1)
package.path=home..'/plugins/weread.koplugin/?.lua;'..package.path
local UIManager=require('ui/uimanager')
local Settings=require('weread.lib.settings')
local Client=require('weread.lib.client')
local Content=require('weread.lib.content')
local Source=require('weread.lib.position_source')
local Dom=require('weread.lib.source_dom')
local Identity=require('weread.lib.book_file_identity')
local settings=Settings:new()
local client=Client:new(settings)
local book=client:get_book_info('900001')
Content.ensure_reader_state(client,book)
local chapters=Content.fetch_catalog(client,book)
assert(Content.save_catalog_cache(client,settings,book,chapters))
local full=Content.fetch_chapters_epub(client,settings,book,chapters,{suffix='cloud-target'})
book.cached_file,book.cached_full_book=full,full
settings:set('books',{['900001']=book})
settings:set('api_key','')
settings:set('sync',{pull_on_open=false,upload_on_close=false})
settings:set('read_report',{enabled=false})
local cache=settings:get('cache');cache.auto_prefetch_next_chapter=false;cache.show_annotations=false
settings:set('cache',cache);settings:flush()
local socket=require('socket')
local ffi=require('ffi')
local pid=tonumber(ffi.C.getpid())
local reader,plugin,document
UIManager:setRunForeverMode();UIManager:setInputTimeout(0)
local function pump(predicate,timeout)
    local deadline=socket.gettime()+(timeout or 30)
    repeat
        UIManager:handleInput()
        if predicate() then return end
        assert(socket.gettime()<deadline,'cloud source runtime deadline')
        socket.sleep(0.01)
    until false
end
local function open(path)
    reader=require('apps/reader/readerui'):new{dimen=Device.screen:getSize(),
        document=require('document/documentregistry'):openDocument(path)}
    UIManager:show(reader)
    plugin,document=assert(reader.weread),reader.document
    plugin.isNetworkOnline=function() return true end
    plugin.isNetworkConnected=function() return true end
    pump(function() return plugin._current_weread_book_id=='900001' end)
end
local function request(path,data)
    local http,ltn12=require('socket.http'),require('ltn12')
    local chunks={};local body=data and client:json_encode(data)
    local _,code=http.request{url=settings.mock_endpoint..path,proxy=settings.mock_endpoint,method=data and 'POST' or 'GET',
        source=body and ltn12.source.string(body),sink=ltn12.sink.table(chunks),
        headers=body and {['content-type']='application/json',['content-length']=#body} or {}}
    assert(code==200);return client:json_decode(table.concat(chunks))
end
local function count(path)
    local total=0
    for _,row in ipairs(request('/__state').totals) do
        if row.path==path then total=total+row.count end
    end
    return total
end
local function control(data) request('/__control',data) end
local function close_info()
    local top=UIManager:getTopmostVisibleWidget()
    if top and top~=reader then UIManager:close(top) end
end
open(full)
local remote=request('/__state').progress['900001']
local source=assert(Source.read_document(document,'900001',6))
local reference=assert(Dom.open(document,'900001',6))
local target=assert(reference:locate(remote.chapterOffset))
reader.rolling:onGotoPage(1)
local original_read=document.getDocumentFileContent
document.getDocumentFileContent=function(self,name)
    assert(tonumber(ffi.C.getpid())==pid,'child touched inherited native archive')
    assert(not name:find('/raw-',1,true) and not name:match('^OEBPS/text/'),'parent read chapter bytes during cloud navigation')
    return original_read(self,name)
end
local writes=count('/web/book/read')
local read_recovery=os.getenv('WEREAD_TEST_CLOUD_READ_RENEWAL') or ''
local function preserve_mock_session()
    -- Mock Settings:new resets synthetic credentials on every ReaderUI open.
    -- Carry the current mock session across the switch as production does.
    local original_new=Settings.new
    Settings.new=function(class,...)
        local current=plugin.settings:get('cookies')
        local configured_key=plugin.settings:get('api_key','')
        local fresh=original_new(class,...)
        fresh:set('cookies',current);fresh:set('api_key',configured_key);fresh:flush()
        return fresh
    end
end
if read_recovery~='' then preserve_mock_session() end
if read_recovery~='' and read_recovery~='post-download' then
    local endpoint=read_recovery=='reader' and '/web/reader/'
        or read_recovery=='chapter' and '/web/book/chapter/e_0' or '/web/book/getProgress'
    local before_renew=count('/web/login/renewal')
    control{match=endpoint,times=read_recovery=='repeat' and -1 or 1,status=401,web_renewal_mode='rotate'}
    assert(plugin:showCloudSourcePosition())
    if read_recovery=='cancel' then
        pump(function() return plugin.cloud_source_request and plugin.cloud_source_request.renewal end)
        plugin:cancelCloudSourcePosition()
        assert(not plugin.cloud_source_request and not plugin._web_renewal_request and not plugin.busy_message,
            'cancelled cloud read retained renewal or loading UI')
        local read_cancel_deadline=socket.gettime()+1
        while socket.gettime()<read_cancel_deadline do UIManager:handleInput();socket.sleep(0.01) end
        assert(count('/web/login/renewal')-before_renew<=1 and document:getCurrentPage()==1,
            'cancelled cloud read retried renewal or moved the reader')
    else
        pump(function() return not plugin.cloud_source_request end)
        assert(count('/web/login/renewal')==before_renew+1,'cloud read renewed the wrong number of times')
    end
    if read_recovery=='repeat' then
        assert(document:getCurrentPage()==1 and not plugin.busy_message,'persistent expiration moved the reader')
    elseif read_recovery~='cancel' then
        assert(document:isXPointerInCurrentPage(target.xpointer),'renewed cloud read missed the original target')
        local selected=assert(plugin.source_position:current())
        assert(selected.retained_source_target and selected.chapter_offset==remote.chapterOffset and not selected.upload_verified,
            'renewed cloud read lost the source offset or granted upload permission')
    end
    close_info();reader.rolling:onGotoPage(1);control{match='',times=0,delay=0}
end
local entry
for _,item in ipairs(plugin:getMainMenuItems()) do
    if item.text==require('weread.lib.i18n').tr('Open cloud reading position precisely') then entry=item end
end
assert(entry and not entry.keep_menu_open,'precise cloud menu is missing or hides the reader')
control{match='/web/book/getProgress',times=0,delay=0.3}
plugin.progress_sync.verified=true
local unsent=assert(plugin.progress_sync:capture_local())
assert(plugin.progress_sync:_upload_snapshot(unsent,'synthetic-before-cloud-choice',false))
local menu
menu=require('ui/widget/menu'):new{title='WeRead cloud navigation',item_table={entry},
    close_callback=function() UIManager:close(menu) end}
UIManager:show(menu);menu:onMenuSelect(entry)
assert(UIManager:getTopmostVisibleWidget()~=menu and plugin.busy_message,'native menu did not yield to the loading dialog')
local child_seen,heartbeat=false,false
UIManager:scheduleIn(0.1,function() heartbeat=true end)
pump(function()
    local worker=plugin.cloud_source_worker and plugin.cloud_source_worker.job
    if worker then assert(worker.pid~=pid);child_seen=true end
    return not plugin.cloud_source_request
end)
assert(child_seen and heartbeat,'cloud target HTTP blocked UI or bypassed child')
assert(not plugin.busy_message and document:isXPointerInCurrentPage(target.xpointer),'precise cloud target is not visible')
local held=assert(plugin.source_position:current())
assert(held.retained_source_target and held.chapter_uid=='6' and held.chapter_offset==remote.chapterOffset
    and not held.upload_verified,'cloud target lost source units or granted upload verification')
assert(not plugin.progress_sync.verified and not plugin.settings:get('books')['900001'].pending_upload_position,
    'old queued local intent or report permission survived the cloud choice')
assert(document:getCurrentPage()>1,'whole-book cloud target did not cross chapters')
close_info();UIManager:forceRePaint();Device.screen:shot(evidence..'/cloud-source-target.png')
document.getDocumentFileContent=original_read
reader.rolling:onGotoPage(1)
local prior_page=assert(plugin.progress_sync:capture_local())
assert(plugin.settings:patch_reading_state('900001',{pending_upload_position=prior_page,
    pending_upload_reason='upload_readback_unconfirmed',pending_upload_account=plugin.progress_sync:_account_key()}))
local prior_dispatch=assert(plugin.source_dispatch:begin('900001',{book_id='900001',chapter_uid=held.chapter_uid,
    chapter_idx=6,chapter_offset=held.chapter_offset,percent=remote.progress},held,'position'))
local persist,blocked=plugin.settings.patch_reading_state,false
function plugin.settings:patch_reading_state(id,patch,...)
    if patch.verified_source=='cloud_source_selected' and patch.last_local_position then
        blocked=true;return false,'synthetic unavailable storage'
    end
    return persist(self,id,patch,...)
end
assert(plugin:showCloudSourcePosition(true))
pump(function() return not plugin.cloud_source_request end)
plugin.settings.patch_reading_state=persist
assert(blocked and document:isXPointerInCurrentPage(target.xpointer) and not plugin.progress_sync.verified,
    'failed cloud checkpoint moved away from the chosen page or granted sync authority')
local same_page=require('weread.lib.position_mapper').same_position
assert(plugin.source_dispatch:owns(prior_dispatch)
    and same_page(Settings:new():get_book('900001').pending_upload_position,prior_page),
    'failed cloud checkpoint erased the previous pending position or dispatch')
plugin:onNetworkConnected()
assert(count('/web/book/read')==writes and plugin.source_dispatch:owns(prior_dispatch)
    and same_page(Settings:new():get_book('900001').pending_upload_position,prior_page),
    'reconnect replayed or threw away the previous dispatch')
close_info()
assert(plugin:showCloudSourcePosition(true))
pump(function() return not plugin.cloud_source_request end)
assert(plugin.progress_sync.verified and not plugin.source_dispatch:pending('900001')
    and not plugin.settings:get_book('900001').pending_upload_position and count('/web/book/read')==writes,
    'retry did not save the cloud choice without a write')
close_info()

-- A second settings instance publishes a different position and dispatch after
-- the engine jump, immediately before the selected page's atomic patch.
reader.rolling:onGotoPage(1)
local competing_page=assert(plugin.progress_sync:capture_local())
assert(plugin.settings:patch_reading_state('900001',{pending_upload_position=competing_page,
    pending_upload_account=plugin.progress_sync:_account_key()}))
local old_receipt=assert(plugin.source_dispatch:begin('900001',{book_id='900001',chapter_uid=held.chapter_uid,
    chapter_idx=6,chapter_offset=held.chapter_offset,percent=remote.progress},held,'position'))
local injected=false
function plugin.settings:patch_reading_state(id,patch,durable,expected)
    if patch.verified_source=='cloud_source_selected' and patch.last_local_position and not injected then
        injected=true
        assert(type(expected)=='function','selected page did not ask BookStore to compare the baseline')
        local other=Settings:new()
        local replacement=assert(other:get_book(id).source_dispatch)
        assert(replacement.id==old_receipt.id)
        replacement.id=old_receipt.id==string.rep('f',32) and string.rep('e',32) or string.rep('f',32)
        competing_page.chapter_offset=competing_page.chapter_offset+5
        assert(other:patch_reading_state(id,{last_local_position=competing_page,
            pending_upload_position=competing_page,source_dispatch=replacement}))
    end
    return persist(self,id,patch,durable,expected)
end
assert(plugin:showCloudSourcePosition(true))
pump(function() return not plugin.cloud_source_request end)
plugin.settings.patch_reading_state=persist
local race_saved=assert(plugin.settings:get_book('900001'))
assert(injected and document:isXPointerInCurrentPage(target.xpointer) and not plugin.progress_sync.verified
    and race_saved.source_dispatch.id~=old_receipt.id and same_page(race_saved.pending_upload_position,competing_page)
    and same_page(race_saved.last_local_position,competing_page),'cloud choice replaced a newer committed position or dispatch')
plugin.progress_sync:checkpoint_for_lifecycle('settings_flush')
assert(same_page(Settings:new():get_book('900001').last_local_position,competing_page),
    'a lifecycle checkpoint saved the rejected cloud page')
close_info()
assert(plugin:showCloudSourcePosition(true))
pump(function() return not plugin.cloud_source_request end)
assert(plugin.progress_sync.verified and not plugin.source_dispatch:pending('900001')
    and not plugin.settings:get_book('900001').pending_upload_position and count('/web/book/read')==writes,
    'fresh selection could not use the latest baseline without a write')
close_info()
print('PASS: a delayed cloud choice preserves a newer local checkpoint and dispatch')
control{match='',times=0,delay=0}

-- Offline and rate failures preserve the current native viewport.
reader.rolling:onGotoPage(1)
plugin.isNetworkOnline=function() return false end
plugin.isNetworkConnected=plugin.isNetworkOnline
local before=count('/web/book/getProgress')
assert(not plugin:showCloudSourcePosition() and count('/web/book/getProgress')==before)
close_info();plugin.isNetworkOnline=function() return true end
plugin.isNetworkConnected=plugin.isNetworkOnline
control{match='/web/book/getProgress',times=1,status=429,delay=0}
assert(plugin:showCloudSourcePosition());pump(function() return not plugin.cloud_source_request end)
assert(count('/web/book/getProgress')==before+1 and document:getCurrentPage()==1 and not plugin.busy_message,'429 retried or moved viewport')
close_info();control{match='/web/book/getProgress',times=0,delay=0.6}
assert(plugin:showCloudSourcePosition())
pump(function() return plugin.cloud_source_worker.job~=nil end)
plugin.busy_message:onTapClose()
assert(not plugin.cloud_source_worker.job and not plugin.cloud_source_request,'dismissed cloud child survived')
local deadline=socket.gettime()+0.7
while socket.gettime()<deadline do UIManager:handleInput();socket.sleep(0.01) end
assert(document:getCurrentPage()==1 and not plugin.busy_message,'cancelled cloud read applied late target')

-- Cancellation from the existing native navigator must notify the cloud UI.
control{match='',times=0,delay=0}
assert(plugin:showCloudSourcePosition())
pump(function() return plugin.cloud_source_request and plugin.cloud_source_request.navigation~=nil end)
plugin.source_navigation:cancel()
assert(not plugin.cloud_source_request and not plugin.busy_message,'native navigator cancellation retained cloud spinner')
assert(document:getCurrentPage()==1,'cancelled native target still moved')

-- Reader lifecycle must terminate the real child before it can navigate.
assert(plugin:showCloudSourcePosition());pump(function() return plugin.cloud_source_worker.job~=nil end)
plugin:onSuspend()
assert(not plugin.cloud_source_worker.job and not plugin.cloud_source_request and not plugin.busy_message,'suspend retained cloud work')
control{match='',times=0,delay=0};plugin:onResume()
local account=plugin.settings:get('account')
control{match='/web/book/getProgress',times=0,delay=0.6}
assert(plugin:showCloudSourcePosition());pump(function() return plugin.cloud_source_worker.job~=nil end)
plugin.settings:set('account',{user_vid='90009999'});plugin.settings:flush();plugin:onWeReadAccountChanged()
assert(not plugin.cloud_source_worker.job and not plugin.cloud_source_request,'account switch retained cloud work')
plugin.settings:set('account',account);plugin.settings:flush();plugin:onWeReadAccountChanged()
control{match='',times=0,delay=0}
assert(count('/web/book/read')==writes,'cloud navigation wrote progress or reading time')

control{match='/web/book/getProgress',times=0,delay=0.6}
assert(plugin:showCloudSourcePosition());pump(function() return plugin.cloud_source_worker.job~=nil end)
local previous_plugin=plugin
reader:onClose()
assert(not previous_plugin.cloud_source_request and not previous_plugin.cloud_source_worker.job,'closing the reader retained cloud child')
control{match='',times=0,delay=0};open(full)
assert(document:getCurrentPage()==1 and not plugin.cloud_source_request,'reopened reader inherited an old cloud target')

-- A chapter file can hand off to a validated full-book cache.
-- Enable ordinary startup pulling here: a precise handoff must supersede it.
local config=plugin.settings:get('sync');config.pull_on_open=true
plugin.settings:set('sync',config);plugin.settings:flush()
local first=assert(Source.read_document(document,'900001',1))
local rendered=assert(document:getDocumentFileContent(first.render_path))
local single_book={book_id='900001',bookId='900001',bookVersion=7,title='Cloud single fixture',chapters=chapters}
local single=Content.save_chapter_epub(plugin.settings,single_book,chapters[1],rendered,{},nil,
    Identity.capture(single_book),assert(Source.capture(single_book,chapters[1],first.raw,'web_xhtml')))
local function adopt_target(previous)
    pump(function()
        local next_reader=require('apps/reader/readerui').instance
        if next_reader and next_reader~=previous then
            reader=next_reader;plugin=assert(reader.weread);document=reader.document
            plugin.isNetworkOnline=function() return true end
            plugin.isNetworkConnected=function() return true end
        end
        local held_target=reader~=previous and plugin.source_position:current()
        return held_target and held_target.retained_source_target and held_target.chapter_uid=='6'
            and not plugin.cloud_source_request and not plugin.cloud_source_incoming
    end)
    assert(not plugin.progress_sync.verified and not plugin.busy_message,'cross-file target granted report permission or leaked busy state')
    local startup_deadline=socket.gettime()+0.7
    local reads_after_target=count('/web/book/getProgress')
    while socket.gettime()<startup_deadline do UIManager:handleInput();socket.sleep(0.01) end
    assert(count('/web/book/getProgress')==reads_after_target and not plugin.progress_sync.verified,
        'ordinary startup pull overwrote precise handoff or granted report permission')
    local native_target=assert(assert(Dom.open(document,'900001',6)):locate(remote.chapterOffset))
    assert(document:isXPointerInCurrentPage(native_target.xpointer),'cross-file source target is not visible in the native viewport')
end
reader:onClose();open(single)
local previous_reader=reader
local origin_before_swap=document:getXPointer()
local close=plugin.closeWeReadUI
local swapped=false
function plugin:closeWeReadUI()
    self.closeWeReadUI=close
    close(self)
    local saved=full..'.verified'
    assert(os.rename(full,saved))
    local original=assert(io.open(saved,'rb'))
    local replacement=assert(io.open(full,'wb'))
    assert(replacement:write(assert(original:read('*a'))));assert(replacement:close());assert(original:close())
    swapped=true
end
assert(plugin:showCloudSourcePosition())
pump(function() return swapped end)
assert(require('apps/reader/readerui').instance==previous_reader and document.file==single
    and document:getXPointer()==origin_before_swap and not plugin.cloud_source_request
    and count('/web/book/read')==writes,'ordinary cloud choice dispatched a replacement archive during menu closure')
assert(os.rename(full..'.verified',full))
close_info()
assert(plugin:showCloudSourcePosition());adopt_target(previous_reader)
assert(document.file==full,'matching full-book cache was not selected')
close_info()

-- Clear only synthetic cache references to exercise confirmation and download.
local function clear_candidates()
    local saved=plugin.settings:get('books')
    saved['900001'].cached_file=nil;saved['900001'].cached_full_book=nil;saved['900001'].cached_chapters=nil
    plugin.settings:set('books',saved);plugin.settings:flush()
end
clear_candidates();reader:onClose();open(single)
if os.getenv('WEREAD_TEST_CLOUD_DISCONNECT')=='1' then
    local linked=true
    local network=require('ui/network/manager')
    network.isConnected=function() return linked end
    network.isOnline=network.isConnected
    plugin.isNetworkLinkAvailable=network.isConnected
    local original_reader,origin=reader,document:getXPointer()
    local last_info
    plugin.showInfo=function(_,message) last_info=message end
    local function active(route)
        for url in pairs(request('/__state').active_requests) do if url:find(route,1,true) then return true end end
        return false
    end
    local position_route,catalog_route='/web/book/getProgress','/web/book/chapterInfos'
    local pending={book_id='900001',chapter_uid='1',chapter_offset=1234,percent=12}
    assert(plugin.settings:patch_reading_state('900001',{pending_upload_account=plugin.library_db:accountKey(),
        pending_upload_position=pending,pending_upload_reason='synthetic_cloud_disconnect'}))
    local position_reads=count(position_route)
    control{match=position_route,times=0,delay=5}
    assert(plugin:showCloudSourcePosition(true));pump(function() return active(position_route) end)
    local position_pid=assert(plugin.cloud_source_worker.job).pid
    linked=false;plugin:onNetworkDisconnected()
    assert(not plugin.cloud_source_request and not plugin.busy_message and active(position_route)
        and document:getXPointer()==origin and not plugin.progress_sync.verified,
        'disconnect waited for an unverified cloud position or moved the reader')
    assert(last_info==require('weread.lib.i18n').tr('Connection interrupted while checking the cloud position. Your current location is kept.'))
    local saved_pending=assert(plugin.settings:get_book('900001').pending_upload_position)
    assert(saved_pending.chapter_uid==pending.chapter_uid and saved_pending.chapter_offset==pending.chapter_offset)
    pump(function()
        return require('ffi/util').isSubProcessDone(position_pid) and not active(position_route)
            and count(position_route)>=position_reads+1
    end)
    assert(count(position_route)==position_reads+1)

    linked=true
    local read_catalog=Content.load_catalog_cache
    Content.load_catalog_cache=function() return nil end
    control{match=catalog_route,times=0,delay=10}
    local catalog_reads=count(catalog_route)
    position_reads=count(position_route)
    local shard_reads=count('/web/book/chapter/e_0')
    assert(plugin:showCloudSourcePosition(true));pump(function() return active(catalog_route) end)
    local catalog_pid=assert(plugin.cloud_source_worker.job).pid
    local saved=plugin.settings:get('books')
    saved['900001'].cached_full_book=full
    plugin.settings:set('books',saved);plugin.settings:flush()
    linked=false;plugin:onNetworkDisconnected()
    assert(plugin.cloud_source_request and not plugin.cloud_source_request.confirm and active(catalog_route),
        'disconnect lost a checked cloud position or opened a download confirmation')
    pump(function() return require('ffi/util').isSubProcessDone(catalog_pid) end)
    adopt_target(original_reader)
    assert(document.file==full and plugin.source_position:current().chapter_offset==remote.chapterOffset
        and not plugin.progress_sync.verified and active(catalog_route),
        'local recovery waited for the abandoned catalog or missed the exact position')
    pump(function() return not active(catalog_route) and count(catalog_route)>=catalog_reads+1 end)
    Content.load_catalog_cache=read_catalog
    assert(count(position_route)==position_reads+2 and count(catalog_route)==catalog_reads+1
        and count('/web/book/chapter/e_0')==shard_reads+1 and count('/web/book/read')==writes)
    reader:onClose()
    print('PASS: cloud disconnect stopped unchecked progress and opened a newly available saved copy')
    return
end
local checkpoint_kind=os.getenv('WEREAD_TEST_CLOUD_CHECKPOINT')
if checkpoint_kind and checkpoint_kind~='' then
    local id,uid='900001','6'
    local saved=assert(plugin.settings:get_book(id))
    local local_chapters=assert(require('weread.ui.book_reading').catalog(chapters))
    local Plan=require('weread.lib.native_direct_batch_plan')
    local function scoped() return plugin.settings:auth_scope_matches(plugin.settings:get_auth_scope()) end
    local store=Plan:new(plugin.library_db,assert(plugin.settings:get_auth_scope()),checkpoint_kind)
    local selected=checkpoint_kind=='selected'
    local version=Identity.version(saved.bookVersion)
    local catalog=assert(Plan.standard_catalog(id,version,selected and {local_chapters[6]} or local_chapters))
    local plan=assert(store:begin(catalog,nil,nil,scoped))
    local selection=selected and require('weread.lib.crypto').sha256_hex(store.account..':'..catalog.reading_digest)
    local index=selected and 1 or 6
    local function save_checkpoint(raw)
        local dir=Content.book_resolved_dir(plugin.settings,id,saved)
        local lease=assert(require('weread.lib.book_operation').prepare(dir))
        local workspace=assert(Content.open_full_download_workspace(plugin.settings,saved,selection))
        workspace.checkpoint_scope=assert(store:checkpointScope(plan))
        assert(Content.save_full_download_css(workspace,''))
        local chapter=local_chapters[6]
        local proof=assert(Source.capture(saved,chapter,raw,source.format))
        local receipt=assert(Content.store_position_source(workspace,saved,chapter,proof))
        assert(Content.save_full_download_chapter(workspace,chapter,index,raw,version,receipt))
        lease:release()
        return assert(Content.full_download_checkpoint_path(workspace,chapter,index))
    end
    local network=require('ui/network/manager')
    local linked=true
    network.isOnline=function() return linked end
    network.isConnected=network.isOnline
    plugin.isNetworkLinkAvailable=function() return linked end
    local original_reader,origin=reader,document:getXPointer()
    local last_info
    plugin.showInfo=function(_,message) last_info=message end
    local compare=assert(require('weread.lib.read_access').load_cached_book(plugin.settings,id))
    assert(not compare.cached_full_book and not next(compare.cached_chapters or {}))
    local function snapshot()
        return count('/web/book/getProgress'),count('/web/book/chapter/e_0'),count('/web/book/chapter/e_1'),count('/web/book/chapter/e_3')
    end
    local function check_requests(progress,e0,e1,e3)
        local now_p,now_0,now_1,now_3=snapshot()
        assert(now_p-progress==2 and now_0-e0==1 and now_1-e1==1 and now_3-e3==1,
            'saved target repeated cloud reads or started a chapter download')
    end
    local function begin()
        linked=true
        local decode=plugin.client.json_decode
        plugin.client.json_decode=function(self,raw)
            local result=decode(self,raw)
            if type(result)=='table' and result.remote and result.checkpoints then
                assert(result.remote.chapter_uid==uid and result.remote.raw_sha256==source.raw_sha256)
                self.json_decode=decode
                linked=false
                plugin:onNetworkDisconnected()
            end
            return result
        end
        assert(plugin:showCloudSourcePosition(true))
    end
    local pending={book_id=id,chapter_uid='1',chapter_offset=1234,percent=12}
    assert(plugin.settings:patch_reading_state(id,{pending_upload_account=plugin.library_db:accountKey(),
        pending_upload_position=pending,pending_upload_reason='synthetic_checkpoint'}))
    local altered,replacements=source.raw:gsub('</body>', '<p>Changed raw source.</p></body>',1)
    assert(replacements==1)
    save_checkpoint(altered)
    local progress,e0,e1,e3=snapshot()
    begin()
    pump(function() return not plugin.cloud_source_request end)
    assert(not linked and last_info==require('weread.lib.i18n').tr(
        'The chapter for the cloud position is unavailable offline. Your current location is kept.'))
    local after=assert(plugin.settings:get_book(id))
    assert(reader==original_reader and document.file==single and document:getXPointer()==origin
        and not (after.cached_chapters and after.cached_chapters[uid])
        and after.pending_upload_position.chapter_offset==pending.chapter_offset)
    check_requests(progress,e0,e1,e3)

    local receipt_path=save_checkpoint(source.raw)
    local file=assert(io.open(receipt_path,'rb'))
    local receipt_bytes=file:read('*a');assert(file:close())
    progress,e0,e1,e3=snapshot()
    begin();adopt_target(original_reader)
    check_requests(progress,e0,e1,e3)
    local captured=assert(plugin.source_position:current())
    assert(not linked and not plugin.progress_sync.verified and captured.raw_sha256==source.raw_sha256
        and captured.chapter_offset==remote.chapterOffset and captured.upload_verified==false
        and plugin.settings:get_book(id).cached_chapters[uid]==document.file)
    store=Plan:new(plugin.library_db,assert(plugin.settings:get_auth_scope()),checkpoint_kind)
    assert(store:read(id,scoped).revision==plan.revision)
    file=assert(io.open(receipt_path,'rb'));assert(file:read('*a')==receipt_bytes and file:close())
    assert(count('/web/book/read')==writes)
    reader:onClose()
    local out=assert(io.open(evidence..'/cloud-source.json','w'))
    assert(out:write(client:json_encode{result='PASS',checkpoint=checkpoint_kind,mismatch_preserved=true,
        disconnected_handoff=true,checkpoint_preserved=true,repeat_downloads=0,reading_writes=0}))
    assert(out:close())
    return
end
assert(plugin:showCloudSourcePosition())
pump(function() return plugin.cloud_source_request and plugin.cloud_source_request.confirm end)
local confirmation=plugin.cloud_source_request.confirm
UIManager:forceRePaint();Device.screen:shot(evidence..'/cloud-source-download-confirm.png')
confirmation:onClose()
assert(not plugin.cloud_source_request and document.file==single and not plugin.downloader._active_job,'declining target download changed book')

-- Cancel the real downloader child; its completion must not schedule a switch.
control{match='/web/book/chapter/e_0',times=0,delay=0.4}
assert(plugin:showCloudSourcePosition())
pump(function() return plugin.cloud_source_request and plugin.cloud_source_request.confirm end)
plugin.cloud_source_request.confirm.ok_callback()
pump(function() return plugin.downloader._active_job and plugin.downloader._active_job.progress_dialog
    and plugin.downloader._active_job.progress_dialog.dismiss_callback end)
local owned=plugin.downloader._active_job
plugin:cancelCloudSourcePosition()
assert(owned.cancelled and not plugin.cloud_source_request and not plugin.downloader._active_job,'cancel left owned downloader/child active')
local cancel_deadline=socket.gettime()+0.6
while socket.gettime()<cancel_deadline do UIManager:handleInput();socket.sleep(0.01) end
assert(document.file==single and not plugin.cloud_source_incoming,'cancelled download reopened a book')
control{match='',times=0,delay=0}

local cancelled_renewal=os.getenv('WEREAD_TEST_CLOUD_RENEWAL_CANCEL')=='1'
if cancelled_renewal then
    local before_cancel=count('/web/login/renewal')
    assert(plugin:showCloudSourcePosition())
    pump(function() return plugin.cloud_source_request and plugin.cloud_source_request.confirm end)
    control{match='/web/book/chapter/e_0',times=1,status=401,web_renewal_mode='rotate'}
    plugin.cloud_source_request.confirm.ok_callback()
    pump(function() return plugin._full_download_recovery and plugin._full_download_recovery.schedule end)
    control{match='/web/login/renewal',times=0,delay=1}
    pump(function() return plugin._full_download_recovery and plugin._full_download_recovery.request end)
    plugin:cancelCloudSourcePosition()
    assert(not plugin.cloud_source_request and not plugin._full_download_recovery and not plugin.downloader._active_job,
        'cancelling cloud navigation retained its renewal or download')
    -- The mock server may finish recording an already received request after
    -- the worker is cancelled; wait past its artificial response delay.
    local renewal_deadline=socket.gettime()+1.6
    while socket.gettime()<renewal_deadline do UIManager:handleInput();socket.sleep(0.01) end
    assert(document.file==single and not plugin.cloud_source_incoming,'cancelled renewal opened the target chapter')
    assert(count('/web/login/renewal')-before_cancel<=1,'cancelled renewal was repeated')
    control{match='',times=0,delay=0}
end

assert(plugin:showCloudSourcePosition())
pump(function() return plugin.cloud_source_request and plugin.cloud_source_request.confirm end)
previous_reader=reader
local reads_before_download=count('/web/book/getProgress')
local renewal=count('/web/login/renewal')
local recovery=os.getenv('WEREAD_TEST_CLOUD_DOWNLOAD_RENEWAL')=='1'
if recovery then
    preserve_mock_session()
    control{match='/web/book/chapter/e_0',times=1,status=401,web_renewal_mode='rotate'}
elseif read_recovery=='post-download' then
    control{match='/web/book/getProgress',times=1,status=401,web_renewal_mode='rotate'}
end
plugin.cloud_source_request.confirm.ok_callback()
adopt_target(previous_reader)
assert(count('/web/login/renewal')==renewal+((recovery or read_recovery=='post-download') and 1 or 0),
    'cloud target download renewal count changed')
assert(document.file~=single and not plugin.downloader._active_job,'downloaded chapter was not opened after cleanup')
assert(count('/web/book/getProgress')==reads_before_download+(read_recovery=='post-download' and 3 or 2),
    'download was not reverified with one fresh stable cloud snapshot')
local downloaded=document.file
local verified=assert(plugin.source_position:current())
assert(verified.chapter_offset==remote.chapterOffset,'downloaded chapter lost exact cloud source offset')
close_info();UIManager:forceRePaint();Device.screen:shot(evidence..'/cloud-source-downloaded-target.png')

-- The chapter cache is preferred over legacy/full paths on the next request.
reader:onClose();open(single)
previous_reader=reader
assert(plugin:showCloudSourcePosition());adopt_target(previous_reader)
assert(document.file==downloaded,'matching chapter cache was not reused')
close_info()
-- Legacy settings may store a safe chapter UID as a numeric key.
local numeric_saved=plugin.settings:get('books')
numeric_saved['900001'].cached_chapters={false,false,false,false,false,downloaded}
numeric_saved['900001'].cached_full_book=nil;numeric_saved['900001'].cached_file=nil
plugin.settings:set('books',numeric_saved);plugin.settings:flush()
assert(plugin.settings:get('books')['900001'].cached_chapters[6]==downloaded
    and not plugin.settings:get('books')['900001'].cached_chapters['6'],'numeric fixture was normalized')
reader:onClose();open(single)
previous_reader=reader
assert(plugin:showCloudSourcePosition());adopt_target(previous_reader)
assert(document.file==downloaded,'numeric chapter cache was not reused')
close_info()
-- Different original bytes cannot use cloud offsets, even in the same chapter.
clear_candidates();reader:onClose()
local changed_book={book_id='900001',bookId='900001',bookVersion=7,title='Cloud changed fixture',chapters=chapters}
local changed_body='<html><body>'..string.rep('<p>Different local revision with enough words for a saved page.</p>',160)..'</body></html>'
local changed=Content.save_chapter_epub(settings,changed_book,chapters[6],changed_body,{},nil,
    Identity.capture(changed_book),assert(Source.capture(changed_book,chapters[6],source.raw..'\n','web_xhtml')))
local old_record={cached_chapters={['6']=changed}}
Content.register_annotation_document(old_record,changed,{chapters[6]})
assert(plugin.settings:record_download('900001',plugin.settings:get_book('900001'),old_record))
open(changed)
local function file_bytes(path)
    local file=assert(io.open(path,'rb'));local value=assert(file:read('*a'));file:close();return value
end
local original_bytes=file_bytes(changed)
local original_settings=reader.doc_settings
reader.rolling:onGotoPage(2)
local origin=document:getXPointer()
local last=assert(document:getNextVisibleChar(origin))
local note_text='Previous copy local note'
reader.annotation:addItem{page=origin,pos0=origin,pos1=last,drawer='underscore',text='Local source',
    note=note_text,datetime='2026-11-11 12:00:00'}
reader.annotation:onSaveSettings()
original_settings:saveSetting('synthetic_cloud_original','kept');assert(original_settings:flush())
assert(plugin:showCloudSourcePosition())
pump(function() return plugin.cloud_source_request and plugin.cloud_source_request.confirm end)
assert(document.file==changed and document:isXPointerInCurrentPage(origin) and not plugin.source_navigation.job,'different source guessed a position')
local function wait_for_staged()
    local staged
    pump(function()
        staged=plugin.cloud_source_request and plugin.cloud_source_request.staged
        return staged~=nil
    end)
    assert(staged.path:match('%.epub%.pending$') and staged.target~=changed and file_bytes(staged.path))
    assert(file_bytes(changed)==original_bytes and plugin.settings:get_book('900001').cached_chapters['6']==changed,
        'pending download replaced the previous EPUB or its cache mapping')
    return staged.path
end
control{match='/web/book/getProgress',times=1,status=429}
plugin.cloud_source_request.confirm.ok_callback()
local discarded=wait_for_staged()
pump(function() return not plugin.cloud_source_request end)
assert(not io.open(discarded,'rb') and document.file==changed and document:isXPointerInCurrentPage(origin)
    and plugin.settings:get_book('900001').cached_chapters['6']==changed,'failed verification replaced the active chapter')
close_info();control{match='',times=0,delay=0}
assert(plugin:showCloudSourcePosition())
pump(function() return plugin.cloud_source_request and plugin.cloud_source_request.confirm end)
previous_reader=reader
plugin.cloud_source_request.confirm.ok_callback()
local published=wait_for_staged()
adopt_target(previous_reader)
assert(not io.open(published,'rb') and document.file~=changed
    and plugin.settings:get_book('900001').cached_chapters['6']==document.file
    and file_bytes(changed)==original_bytes,'verified cloud download did not preserve the old chapter')
assert(require('util').partialMD5(changed)~=require('util').partialMD5(document.file)
    and require('docsettings'):open(changed):readSetting('synthetic_cloud_original')=='kept',
    'the new download reused the old reading record')
local preferred=document.file
reader:onClose()
local original_on_disk=require('docsettings'):open(changed)
local scope=plugin.library_db:accountKey()
local map=assert(original_on_disk:readSetting('weread_account_locations'))
assert(map.entries[scope] and map.entries[scope].xpointer==origin,'old account page was not saved before replacing the cache mapping')
local protected={book_id='900001',chapter_uid='6',chapter_offset=1234}
assert(plugin.settings:patch_reading_state('900001',{pending_upload_position=protected,pending_upload_account=scope}))
local History=require('readhistory')
History:reload(true)
local history_entry=assert(History.hist[assert(History:getIndexByFile(changed))])
local Reader=require('apps/reader/readerui')
local reads_before_history=count('/web/book/getProgress')
Reader:showReader(history_entry.file)
pump(function() return Reader.instance and Reader.instance.document.file==changed and Reader.instance.weread end)
reader=Reader.instance;plugin=reader.weread;document=reader.document
assert(plugin:isRetainedChapter() and document:isXPointerInCurrentPage(origin),
    'reading history did not restore the old account page')
assert(reader.annotation.annotations[1] and reader.annotation.annotations[1].note==note_text,
    'reading history lost the original local note')
local previous=plugin.settings:get_book('900001');previous.chapters=chapters
local old_index,old_chapter=plugin:getChapterInfoFromFile(previous,changed)
assert(old_index==6 and old_chapter.chapterUid==chapters[6].chapterUid,
    'retained EPUB lost its verified chapter context')
reader.rolling:onGotoPage(3)
plugin:onNetworkDisconnected();plugin:onNetworkConnected()
pump(function() return plugin.progress_sync.state=='unverified' end)
assert(not plugin.progress_sync:sync_now(),'manual sync accepted a previous chapter copy')
close_info();reader:onClose()
local after_history=plugin.settings:get_book('900001')
assert(after_history.cached_chapters['6']==preferred and after_history.pending_upload_position.chapter_offset==1234
    and count('/web/book/getProgress')==reads_before_history,'old chapter overwrote active progress or started cloud sync')
local previous_settings_new=Settings.new
Settings.new=function(class,...)
    local fresh=previous_settings_new(class,...)
    fresh:set('account',{user_vid='90009999',name='Other fixture'});fresh:flush()
    return fresh
end
Reader:showReader(history_entry.file)
pump(function() return Reader.instance and Reader.instance.document.file==changed and Reader.instance.weread end)
reader=Reader.instance;plugin=reader.weread;document=reader.document
Settings.new=previous_settings_new
assert(plugin.library_db:accountKey()~=scope and plugin:isRetainedChapter()
    and document:getCurrentPage()==1 and not document:isXPointerInCurrentPage(origin),
    'the other account inherited the previous copy’s last page')
reader:onClose()
assert(count('/web/book/getProgress')==reads_before_history,'the other account synchronized a retained chapter')
assert(count('/web/book/read')==writes,'cross-file continuation wrote progress or reading time')
local report={result='PASS',synthetic_only=true,source_target_visible=true,cross_chapter_full_book=true,
    failed_cloud_save_kept_previous_dispatch=true,
    background_http=true,independent_archive=true,retained_original_offset=true,upload_verified=false,
    offline_no_request=true,rate_no_retry=true,dismiss_cancelled=true,suspend_cancelled=true,account_cancelled=true,
    navigator_cancelled=true,reader_reopen_cancelled=true,old_queued_upload_cancelled=true,report_gate_not_granted=true,
    cached_full_handoff=true,cached_chapter_handoff=true,startup_pull_superseded=true,download_declined=true,
    owned_download_cancelled=true,download_reverified=true,downloaded_source_target_visible=true,changed_source_no_guess=true,
    existing_epub_preserved=true,failed_recheck_kept_original_mapping=true,
    retained_chapter_history=true,retained_progress_isolated=true,retained_account_location_isolated=true,
    expired_download_recovered=recovery,renewal_cancelled=cancelled_renewal,read_renewal=read_recovery,reading_writes=0}
local file=assert(io.open(evidence..'/cloud-source.json','w'));file:write(client:json_encode(report));file:close()
print('PASS: cloud GET/Reader/3 read shards/GET -> same-source EPUB -> native cross-chapter target/retention; offline/429/cancel/suspend/account/cached full/cached chapter/confirmed download/cancel; no reading writes')
