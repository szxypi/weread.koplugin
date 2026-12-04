-- Installed-plugin search against loopback services and local chapter copies.
require('jit').off();require('ffi').log=function() end;require('setupkoenv')
assert(os.getenv('WEREAD_SYNTHETIC')=='1')
local home=assert(os.getenv('KO_HOME'));local plugin=home..'/plugins/weread.koplugin'
package.path=plugin..'/?.lua;'..package.path
G_reader_settings=require('luasettings'):open(home..'/settings.reader.lua');G_defaults=require('luadefaults'):open()
G_reader_settings:saveSetting('extra_plugin_paths',{home..'/plugins'})
local Device=require('device');require('document/canvascontext'):init(Device)
local json=require('json');local input=json.decode(assert(io.stdin:read('*a')))
local settings=require('weread.lib.settings'):new();settings.mock_endpoint=input.mock_endpoint
settings:set('account',{user_vid=input.credentials.vid,name='Synthetic',login_method='qr'})
settings:set('cookies',{wr_vid = input.credentials.vid,wr_skey='synthetic-web-access'})
local sync=settings:get('sync');sync.pull_on_open=false;sync.upload_on_close=false;sync.upload_interval_minutes=0;settings:set('sync',sync)
local cache=settings:get('cache');cache.show_annotations=false;cache.auto_prefetch_next_chapter=false;settings:set('cache',cache)
local report=settings:get('read_report');report.enabled=false;settings:set('read_report',report);settings:flush()
local scope=assert(settings:get_auth_scope())
local resume_case=input.case=='resume_local' or input.case=='resume_online'
local checkpoint_damaged=input.case=='checkpoint_damaged'
local checkpoint_overlap=input.case=='checkpoint_overlap' or checkpoint_damaged
local checkpoint_local=input.case=='checkpoint_local' or checkpoint_overlap
local checkpoint_fallback=input.case=='checkpoint_fallback'
local search_paused=checkpoint_local or checkpoint_fallback
local checkpoint_kind=checkpoint_fallback and 'standard' or 'selected'
local link=input.case~='offline' and input.case~='resume_local' and not checkpoint_local
if resume_case or search_paused then
    local network=require('ui/network/manager')
    network.isConnected=function() return link end
    network.isOnline=network.isConnected
end
local function block_network()
    assert(dofile(arg[1]..'/spec/koreader/offline_network_guard.lua')())
end
if checkpoint_local then block_network() end
local chapters,paths=40,{}
local scan_reads,locate_reads
local function check_search_archive(direct_cache,live,path)
    local Search=require('weread.lib.native_direct_search')
    local Coordinates=require('weread.lib.source_coordinates')
    local Archive=require('weread.lib.source_archive')
    local lfs=require('libs/libkoreader-lfs')
    local entry=assert(direct_cache.identify(settings,scope.vid,path,live))
    local reads=0
    local read=Archive.read
    Archive.read=function(candidate,...)
        if candidate==path then reads=reads+1 end
        return read(candidate,...)
    end
    local function scan() return Search.scan(settings,scope.vid,entry,'cobaltneedle',1,false,live) end
    local hit=assert(scan().hits[1]);scan_reads=reads
    local found=Search.find_hit(settings,scope.vid,entry,'cobaltneedle',hit,false,live)
    locate_reads=reads-scan_reads
    assert(found.path==path and found.hit.byte==hit.byte and found.hit.anchor.co==hit.anchor.co)
    Archive.read=read

    local file=assert(io.open(path,'rb'));local bytes=assert(file:read('*a'));assert(file:close())
    local damaged=string.char((bytes:byte(1)+1)%256)..bytes:sub(2)
    local function write(target,content)
        local output=assert(io.open(target,'wb'));assert(output:write(content));assert(output:close())
    end
    write(path,damaged);assert(scan().error=='unavailable','damaged chapter was scanned');write(path,bytes)

    local build=Coordinates.build
    local attributes=lfs.symlinkattributes
    local file_info=assert(attributes(path))
    Coordinates.build=function(...)
        write(path,damaged)
        -- Model a write with identical file attributes, so the digest alone must reject it.
        lfs.symlinkattributes=function(candidate,...)
            if candidate==path and select('#',...)==0 then return file_info end
            return attributes(candidate,...)
        end
        return build(...)
    end
    local changed=scan()
    lfs.symlinkattributes=attributes;Coordinates.build=build;write(path,bytes)
    assert(changed.error=='unavailable','search accepted an in-place change after reading the archive')

    Coordinates.build=function(...)
        write(path..'.replacement',bytes)
        assert(os.rename(path..'.replacement',path))
        return build(...)
    end
    local replaced=Search.find_hit(settings,scope.vid,entry,'cobaltneedle',hit,false,live)
    Coordinates.build=build
    assert(replaced.error=='unavailable','locate accepted a replacement during verification')

    local opened,_,recheck=direct_cache.open_search(settings,scope.vid,entry,live)
    assert(opened and recheck())
    local catalog=assert(path:match('^(.*)/[^/]+$'))..'/catalog.txt'
    assert(os.rename(catalog,catalog..'.test'))
    local still_valid=recheck()
    assert(os.rename(catalog..'.test',catalog))
    assert(not still_valid and recheck(),'search did not independently check the saved catalog again')
    assert(scan().hits[1].byte==hit.byte)
end
if input.case=='offline_scan' then
    assert(dofile(assert(arg[1])..'/spec/koreader/offline_network_guard.lua')())
    local Cache=require('weread.lib.native_direct_cache')
    local Crypto=require('weread.lib.crypto')
    local book={book_id='4242',title='Synthetic offline search',author='Fixture'}
    local digest=Crypto.sha256_hex('synthetic chapter list')
    local live=function() return settings:auth_scope_matches(scope) end
    for index=1,chapters do
        local uid=tostring(index)
        local xhtml='<html><body>'..string.rep('<p>Synthetic filler paragraph for the native reader.</p>',50)
            ..'<p>cobaltneedle of chapter '..uid..'</p></body></html>'
        local row={chapterUid=uid,chapterIdx=index,title='Synthetic chapter '..uid,catalog_order=index,catalog_count=chapters,
            catalog_prev=index>1 and tostring(index-1) or nil,catalog_next=index<chapters and tostring(index+1) or nil}
        local prepared={book_id=book.book_id,chapter_uid=uid,book_version=1,catalog_sha256=digest,
            reading_catalog_sha256=digest,source_sha256=Crypto.sha256_hex(xhtml),source_channel='eink',
            coordinate_source_authoritative=false,missing_images=0,xhtml=xhtml,css='',assets={}}
        paths[index]=assert(Cache.publish(settings,scope.vid,book,row,prepared,live)).path
    end
    check_search_archive(Cache,live,paths[chapters])
    input.path=paths[1]
else
    assert(require('weread.lib.native_credentials'):new(settings):save(input.credentials,scope,0,1))
end
local checkpoint=input.case=='checkpoint' or input.case=='checkpoint_interrupt' or search_paused
local checkpoint_plan,checkpoint_path,checkpoint_bytes
local overlap_plan,overlap_path,overlap_bytes
local damaged_path,damaged_bytes
if checkpoint then
    local Content=require('weread.lib.content')
    local Source=require('weread.lib.position_source')
    local Plan=require('weread.lib.native_direct_batch_plan')
    local db=require('weread.lib.library_db'):new(settings)
    local id='42'
    local current=function() return settings:auth_scope_matches(scope) end
    local entry=assert(require('weread.lib.native_direct_cache').identify(settings,scope.vid,input.path,current))
    local target={book_id=id,bookVersion=entry.book_version,title='Synthetic saved search',cached_chapters={}}
    local catalog={{chapterUid='37',chapterIdx=1,title='First chapter',wordCount=500},
        {chapterUid='38',chapterIdx=2,title='Second chapter',wordCount=500}}
    local row=catalog[2]
    local lease=assert(require('weread.lib.book_operation').prepare(Content.book_resolved_dir(settings,id,target)))
    local body=input.checkpoint_format=='web_txt' and Content.txt_to_xhtml(input.checkpoint_raw) or input.checkpoint_raw
    local function stage_checkpoint(kind,with_source)
        local plan_chapters=kind=='standard' and catalog or {row}
        local plan_catalog=assert(Plan.standard_catalog(id,entry.book_version,plan_chapters))
        local store=Plan:new(db,scope,kind)
        local slot=search_paused and store:catalogSlot(plan_catalog) or nil
        local plan=assert(store:begin(plan_catalog,nil,nil,current,slot))
        local marker=kind=='selected' and require('weread.lib.crypto').sha256_hex(store.account..':'..plan_catalog.reading_digest)
        local workspace=assert(Content.open_full_download_workspace(settings,target,marker,nil,nil,slot))
        workspace.checkpoint_scope=assert(store:checkpointScope(plan))
        if search_paused then assert(Content.save_download_catalog(workspace,catalog,true)) end
        assert(Content.save_full_download_css(workspace,''))
        local receipt
        if with_source then
            local source=assert(Source.capture(target,row,input.checkpoint_raw,input.checkpoint_format))
            receipt=assert(Content.store_position_source(workspace,target,row,source))
        end
        local index=kind=='standard' and 2 or 1
        assert(Content.save_full_download_chapter(workspace,row,index,body,entry.book_version,receipt))
        if checkpoint_damaged and kind=='standard' then
            damaged_path=assert(Content.full_download_chapter_path(workspace,row,index))
            local original=assert(io.open(damaged_path,'rb'))
            local bytes=assert(original:read('*a'));assert(original:close())
            damaged_bytes=string.char((bytes:byte(1)+1)%256)..bytes:sub(2)
            local damaged=assert(io.open(damaged_path,'wb'));assert(damaged:write(damaged_bytes));assert(damaged:close())
        end
        local path=assert(Content.full_download_checkpoint_path(workspace,row,index))
        local file=assert(io.open(path,'rb'));local bytes=file:read('*a');assert(file:close())
        return plan,path,bytes
    end
    checkpoint_plan,checkpoint_path,checkpoint_bytes=stage_checkpoint(checkpoint_kind,true)
    if checkpoint_overlap then overlap_plan,overlap_path,overlap_bytes=stage_checkpoint('standard',checkpoint_damaged) end
    lease:release()
    settings:set('books',{[id]=target});settings:flush()
    if not search_paused then assert(db:putChapters(id,catalog)) end
end
local loader=require('pluginloader');loader.enabled_plugins,loader.disabled_plugins,loader.loaded_plugins={},{},{}
for _,item in ipairs(loader:_discover()) do if item.name=='weread' then loader:_load{item} end end
assert(#loader.enabled_plugins==1)
local UI=require('ui/uimanager');local socket=require('socket');local Reader=require('apps/reader/readerui')
local function wait(predicate)
    local deadline=socket.gettime()+100
    local line=debug.getinfo(2,'l').currentline
    while not predicate() do
        assert(socket.gettime()<deadline,'native online search timeout at line '..line)
        UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
    end
end
if resume_case then
    local cache_store=require('weread.lib.native_direct_cache')
    local original=assert(cache_store.identify(settings,scope.vid,input.path,function() return true end))
    local account=require('weread.lib.library_db'):new(settings):accountKey()
    local at=os.time()-60
    settings:set('books',{['42']={book_id='42',title='Synthetic book',home_recent_at=at,home_recent_account=account,
        native_home_resume={at=at,entry=original}}})
    assert(settings:flush())
    local home_resume=require('weread.ui.native_home_resume')
    local record=home_resume.record
    home_resume.record=function(active)
        if active.ui.document.file~=input.second then return record(active) end
        local identify=cache_store.identify
        cache_store.identify=function(...)
            socket.sleep(100)
            return identify(...)
        end
        local started=record(active)
        cache_store.identify=identify
        return started
    end
end
local function close_for_resume(target)
    local active=target.weread
    assert(target.document.file==input.second and active._native_home_resume_worker.job,
        'the target must close before passive resume verification finishes')
    local anchor=assert(require('weread.lib.source_context').location(target.document,'page')).xpointer
    target:onClose(false)
    assert(not Reader.instance and not active._native_home_resume_worker.job)
    local fresh=require('weread.lib.settings'):new()
    local recent=assert(fresh:get_book('42').native_home_resume)
    assert(recent.entry.chapter_uid==input.uid,'search left Continue reading on the preceding chapter')
    local pending=assert(require('weread.lib.native_direct_pending').read(active.library_db,fresh,scope,recent.entry,
        function() return fresh:auth_scope_matches(scope) end),'search lost the offline reading reminder')
    assert(pending.xpointer==anchor,'offline reminder did not capture the search result page')
    local file=assert(io.open(home..'/anchor','wb'));assert(file:write(anchor));assert(file:close())
end
Reader:showReader(input.path);wait(function() return Reader.instance and Reader.instance.weread end)
local reader=Reader.instance;local host=reader.weread
local return_fixture=dofile(arg[1]..'/spec/koreader/online_search_return_fixture.lua')
local departure
if input.case=='return_online' then
    departure=return_fixture.departure(reader,input.scroll)
    local Pending=require('weread.lib.native_direct_pending')
    local function live() return host.settings:auth_scope_matches(scope) end
    local entry=assert(require('weread.lib.native_direct_cache').identify(host.settings,scope.vid,input.path,live))
    local existing=Pending.read(host.library_db,host.settings,scope,entry,live)
    assert(Pending.save(host.library_db,host.settings,scope,entry,departure.xpointer,live,existing))
    departure.pending_native=entry
end
local function search_cached(keyword)
    assert(host:onShowWeReadQuickMenu())
    wait(function()
        local top=UI:getTopmostVisibleWidget()
        return top and type(top.getButtonById)=='function' and top:getButtonById('search_cached')
    end)
    UI:getTopmostVisibleWidget():getButtonById('search_cached'):onTapSelectButton()
    wait(function()
        local owner=host._native_direct_search or host._cached_book_search_owner
        return owner and owner.input
    end)
    local owner=host._native_direct_search or host._cached_book_search_owner
    owner.input:setInputText(keyword);owner.input.buttons[1][2].callback()
    return owner
end
if search_paused then
    local book=assert(host.settings:get_book('42'))
    local checkpoints=require('weread.ui.checkpoint_reading')
    assert(checkpoints.has_workspace(host,book),'fixture workspace missing')
    local records=checkpoints.available(host,'42',book,function() return true end,nil,{probe_receipts=true})
    assert(records[input.uid],'fixture has no readable checkpoint')
    if checkpoint_overlap then
        assert(records[input.uid].kind=='standard','the full-book checkpoint did not take priority in the fixture')
    end
end
local function open_paused_search_result(owner)
    wait(function() return owner.finished and not owner.job end)
    local standard,native
    for _,hit in ipairs(owner.value) do
        if hit.checkpoint and hit.chapter_uid==input.uid then standard=hit end
        if hit.entry and hit.entry.chapter_uid=='37' then native=hit end
    end
    assert(#owner.value==2 and native and standard,string.format(
        'search omitted the saved chapter from the paused ordinary download (results: %d, shared: %s)',
        #owner.value,tostring(host._cached_book_search_owner==owner)))
    assert(standard.checkpoint.kind==checkpoint_kind and standard.checkpoint.revision==checkpoint_plan.revision)
    local tr=require('weread.lib.plugin_util').tr
    local choice
    for _,row in ipairs(owner.menu.item_table) do
        if row.text:find(' · '..tr('Standard download')..' · ',1,true) then choice=row;break end
    end
    owner.menu:onMenuSelect(assert(choice))
    wait(function() return Reader.instance and Reader.instance~=reader end)
    local target=Reader.instance
    local active=target.weread
    wait(function()
        return active.source_navigation and active.source_navigation.state=='ready' and active.progress_sync.source_anchor
    end)
    local matches=assert(target.document:findAllText(input.keyword,false,0,5,false,0))
    assert(#matches==1 and target.document:isXPointerInCurrentPage(matches[1].start))
    assert(active.settings:get_book('42').cached_chapters[input.uid]==target.document.file)
    local store=require('weread.lib.native_direct_batch_plan'):new(active.library_db,scope,checkpoint_kind)
    assert(store:read('42',function() return true end,checkpoint_plan.slot).revision==checkpoint_plan.revision)
    local file=assert(io.open(checkpoint_path,'rb'));assert(file:read('*a')==checkpoint_bytes and file:close())
    if checkpoint_overlap then
        local primary=require('weread.lib.native_direct_batch_plan'):new(active.library_db,scope,'standard')
        assert(primary:read('42',function() return true end,overlap_plan.slot).revision==overlap_plan.revision)
        local receipt=assert(io.open(overlap_path,'rb'));assert(receipt:read('*a')==overlap_bytes and receipt:close())
    end
    if damaged_path then
        local damaged=assert(io.open(damaged_path,'rb'));assert(damaged:read('*a')==damaged_bytes and damaged:close())
    end
    print('WEREAD_NATIVE_ONLINE_UI='..json.encode{ok=true,case=input.case,visible=true,cross=true,checkpoint_kept=true})
end
if checkpoint_local then
    open_paused_search_result(search_cached(input.keyword))
    return
end
if input.case=='resume_local' then
    local owner=search_cached(input.keyword)
    wait(function() return owner.finished and not owner.job end)
    local selected=assert(owner.value[1]);assert(#owner.value==1 and selected.entry.chapter_uid==input.uid)
    local found
    for _,row in ipairs(owner.menu.item_table) do
        if row.text==selected.title..' · '..selected.hit.context then owner.menu:onMenuSelect(row);found=true;break end
    end
    assert(found)
    wait(function() return Reader.instance and Reader.instance~=reader end)
    local target=Reader.instance
    wait(function() return not target.weread._native_direct_search_incoming and not target.weread._native_direct_search_open end)
    local matches=assert(target.document:findAllText(input.keyword,false,0,5,false,0))
    assert(#matches==1 and target.document:isXPointerInCurrentPage(matches[1].start))
    close_for_resume(target)
    print('WEREAD_NATIVE_ONLINE_UI='..json.encode{ok=true,case=input.case,closed_for_resume=true})
    return
end
if input.case=='offline_scan' then
    local before=socket.gettime()
    local owner=search_cached('cobaltneedle')
    local workers,redraws,busy_redraws=1,0,0
    local start,switch=owner.worker.start,owner.menu.switchItemTable
    owner.worker.start=function(worker,...)
        workers=workers+1;return start(worker,...)
    end
    owner.menu.switchItemTable=function(menu,...)
        redraws=redraws+1
        if owner.job then busy_redraws=busy_redraws+1 end
        return switch(menu,...)
    end
    wait(function() return owner.finished and not owner.job end)
    local search_ms=math.floor((socket.gettime()-before)*1000+.5)
    assert(owner.checked==chapters and #owner.value==chapters and owner.unavailable==0)
    local original=owner.value
    owner.menu:onClose()
    owner=search_cached('cobaltneedle')
    wait(function() return owner.checked>0 and owner.worker.job end)
    local checked=owner.checked
    assert(checked<chapters and #owner.value==checked)
    assert(host.busy_message):onTapClose()
    assert(not owner.job and not owner.finished and owner.checked==checked)
    local resume=owner.menu.item_table[1]
    assert(resume.text==require('weread.lib.plugin_util').tr('Continue searching downloaded chapters'))
    owner.menu:onMenuSelect(resume)
    wait(function() return owner.finished and not owner.job end)
    assert(owner.checked==chapters and #owner.value==chapters)
    for index,value in ipairs(owner.value) do
        assert(value.entry.chapter_uid==tostring(index) and value.hit.byte==original[index].hit.byte)
    end
    local selected=owner.value[chapters]
    for _,row in ipairs(owner.menu.item_table) do
        if row.text==selected.title..' · '..selected.hit.context then owner.menu:onMenuSelect(row);break end
    end
    wait(function() return Reader.instance and Reader.instance~=reader and Reader.instance.document.file==paths[chapters] end)
    local target=Reader.instance
    wait(function() return not target.weread._native_direct_search_incoming and not target.weread._native_direct_search_open end)
    local found=false
    for _,match in ipairs(assert(target.document:findAllText('cobaltneedle',false,0,64,false,0))) do
        if match.start and target.document:isXPointerInCurrentPage(match.start) then found=true;break end
    end
    assert(found)
    print('WEREAD_NATIVE_ONLINE_UI='..json.encode{ok=true,case=input.case,chapters=chapters,workers=workers,
        redraws=redraws,busy_redraws=busy_redraws,search_ms=search_ms,cancel_resume=true,last_hit_visible=true,
        scan_archive_reads=scan_reads,locate_archive_reads=locate_reads});return
end
local requests=0
local function configure(active)
    active.settings.mock_endpoint=input.mock_endpoint
    active.isNetworkConnected=function() return link end;active.isNetworkLinkAvailable=active.isNetworkConnected
    active.isNetworkOnline=function()
        local info=debug.getinfo(2,'S')
        assert(not info or not info.source:match('/weread/ui/book_search%.lua$'),'book search probed Internet reachability')
        return link
    end
    active.showInfo=function(self,message) self.checked_message=message end
    local request=active.client.request
    active.client.request=function(self,options) requests=requests+1;return request(self,options) end
end
configure(host)
local original_open=host.openFile
host.openFile=function(self,path,callback,...)
    return original_open(self,path,function(next_reader) configure(assert(next_reader.weread));return callback(next_reader) end,...)
end
assert(host:onShowWeReadQuickMenu())
wait(function() local top=UI:getTopmostVisibleWidget();return top and type(top.getButtonById)=='function' and top:getButtonById('search_book') end)
local button=assert(UI:getTopmostVisibleWidget():getButtonById('search_book'));assert(button.enabled~=false);button:onTapSelectButton()
if input.case=='offline' then
    wait(function() return host._native_direct_search and host._native_direct_search.input end)
    local local_owner=host._native_direct_search;local_owner.input.buttons[1][1].callback()
    assert(not host._native_direct_search and Reader.instance==reader)
    print('WEREAD_NATIVE_ONLINE_UI='..json.encode{ok=true,case=input.case,offline_fallback=true});return
end
wait(function() return host._book_search_owner and host._book_search_owner.input end)
local owner=host._book_search_owner;owner.input:setInputText(input.keyword)
local anchor=reader.document:getXPointer()
if input.case=='disconnect_input' then link=false end
owner.input.buttons[1][2].callback()
if input.case=='service_down' or input.case=='disconnect_input' then
    wait(function() return host.checked_message or host._native_direct_search and host._native_direct_search.input end)
    assert(not host.checked_message and host._book_search_owner==owner)
    local local_owner=assert(host._native_direct_search)
    assert(local_owner.input:getInputText()==input.keyword,'automatic fallback lost the query')
    local_owner.input.buttons[1][2].callback()
    wait(function() return local_owner.finished and not local_owner.job or host.checked_message end)
    assert(not host.checked_message and #local_owner.value==1 and local_owner.value[1].entry.chapter_uid=='37',
        'automatic fallback could not search the downloaded content')
    local_owner.menu:onClose()
    assert(not host._native_direct_search and host._book_search_owner==owner
        and UI:getTopmostVisibleWidget()==owner.menu and Reader.instance==reader and reader.document:getXPointer()==anchor,
        'automatic fallback moved the original reading page')
    print('WEREAD_NATIVE_ONLINE_UI='..json.encode{ok=true,case=input.case,offline_fallback=true});return
end
wait(function() return host.checked_message or owner.state and owner.state.finished and not owner.job end)
assert(not host.checked_message and #owner.value==1,'online result unavailable: '..tostring(host.checked_message)..' / '..#owner.value)
if checkpoint_fallback then
    link=false
    block_network()
    local action
    for _,item in ipairs(owner.menu.item_table) do
        if item.text==require('weread.lib.plugin_util').tr('Search downloaded chapters') then action=item;break end
    end
    local menu=owner.menu
    local items=menu.item_table
    local function start_downloaded_search()
        menu:onMenuSelect(assert(action))
        local cached=assert(host._cached_book_search_owner or host._native_direct_search)
        assert(cached.input:getInputText()==input.keyword,'fallback lost its online query')
        return cached
    end
    local cached=start_downloaded_search()
    cached.input.buttons[1][1].callback()
    assert(host._book_search_owner==owner and UI:getTopmostVisibleWidget()==menu and menu.item_table==items
        and Reader.instance==reader and reader.document:getXPointer()==anchor,'cancel changed online results or the reading page')
    cached=start_downloaded_search();cached.input.buttons[1][2].callback()
    open_paused_search_result(cached)
    return
end
if input.case=='fallback' then
    local action
    for _,candidate in ipairs(owner.menu.item_table) do
        if candidate.text==require('weread.lib.plugin_util').tr('Search downloaded chapters') then action=candidate end
    end
    assert(action);local before=requests
    local state,menu=owner.state,owner.menu
    local items=menu.item_table
    menu:onMenuSelect(action)
    wait(function() return host._native_direct_search and host._native_direct_search.input end)
    local local_owner=host._native_direct_search
    assert(local_owner.input:getInputText()==input.keyword and requests==before,'fallback lost query or used network')
    local_owner.input.buttons[1][1].callback()
    assert(not host._native_direct_search and host._book_search_owner==owner and owner.state==state
        and owner.menu==menu and menu.item_table==items and UI:getTopmostVisibleWidget()==menu and Reader.instance==reader)
    local function search_downloaded()
        menu:onMenuSelect(action)
        local cached=assert(host._native_direct_search)
        cached.input.buttons[1][2].callback()
        wait(function() return cached.finished and not cached.job end)
        assert(#cached.value==1 and requests==before)
        return cached
    end
    local results=search_downloaded()
    results.menu:onClose()
    assert(host._book_search_owner==owner and owner.state==state and menu.item_table==items
        and UI:getTopmostVisibleWidget()==menu and reader.document:getXPointer()==anchor)
    results=search_downloaded()
    local hit=results.value[1]
    for _,choice in ipairs(results.menu.item_table) do
        if choice.text==hit.title..' · '..hit.hit.context then results.menu:onMenuSelect(choice);break end
    end
    wait(function() return not host._native_direct_search_open and not host._native_direct_search end)
    local matches=assert(reader.document:findAllText(input.keyword,false,0,5,false,0))
    assert(not host._book_search_owner and Reader.instance==reader and requests==before
        and UI:getTopmostVisibleWidget()==reader and not host.checked_message
        and matches[1] and reader.document:isXPointerInCurrentPage(matches[1].start),
        'opening a downloaded result kept old search screens, lost the target or used network')
    print('WEREAD_NATIVE_ONLINE_UI='..json.encode{ok=true,case=input.case,offline_fallback=true});return
end
local target=owner.value[1];assert(target.chapter_uid==input.uid)
local expected_checkpoint_position
if checkpoint then
    local Target=require('weread.lib.book_search_target')
    expected_checkpoint_position=assert(Target.project(input.checkpoint_raw,'42',target,input.checkpoint_format))
    local Recovery=require('weread.ui.download_recovery')
    local request={kind='selected',book={bookId='42'},record=checkpoint_plan}
    local saved=assert(Recovery.cachedTargets(host,request,function() return true end),'selected fixture catalog differs')
    local workspace=assert(Recovery.checkpointWorkspace(host,request,saved),'selected fixture workspace missing')
    local Content=require('weread.lib.content')
    local html,_,_,source=Content.load_completed_download_chapter(
        workspace,saved.chapters[1],1,Content.load_full_download_css(workspace))
    assert(html and source,'selected fixture source or receipt is incomplete')
end
local item
for _,candidate in ipairs(owner.menu.item_table) do
    if candidate.select_enabled~=false and candidate.text:find(input.keyword,1,true) then item=candidate end
end
assert(item)
local function disconnect()
    link=false
    host:onNetworkDisconnected()
end
local function expire_login()
    local store=require('weread.lib.native_credentials'):new(host.settings)
    local _,revision=store:read()
    assert(store:clear(scope,revision))
    host.settings:set('cookies',{});assert(host.settings:flush())
    assert(host.settings:auth_scope_matches(scope))
    assert(not require('weread.lib.native_read_access').capture(host.settings)
        and not require('weread.lib.source_currentness').capture(host.settings))
end
if input.case=='target_offline_no_catalog' then
    assert(owner.native_entry.catalog_sha256 and owner.native_entry.source_catalog_sha256==owner.native_entry.catalog_sha256)
    assert(os.remove(input.path:gsub('[^/]+$','catalog.txt')))
    assert(os.remove(input.second:gsub('[^/]+$','catalog.txt')))
end
local saved_without_auth=input.case=='target_offline_account' or input.case=='target_offline_no_catalog'
    or input.case=='target_offline_sibling'
if saved_without_auth then expire_login();block_network();disconnect() end
if input.case=='checkpoint' or input.case=='target_offline' or input.case=='resume_online' then disconnect() end
if input.case=='checkpoint_interrupt' then
    local resolver=require('weread.lib.native_direct_online_search_target')
    local resolve=resolver.resolve
    resolver.resolve=function(...) socket.sleep(.8);return resolve(...) end
end
local dispatched_change,dispatch_closed=false,0
local dispatch_case=input.case:match('^target_dispatch_')
if dispatch_case then
    if input.case~='target_dispatch_disconnect' then block_network();disconnect() end
    local close=host.closeWeReadUI
    host.closeWeReadUI=function(self,...)
        close(self,...)
        dispatch_closed=dispatch_closed+1
        if dispatched_change then return end
        dispatched_change=true
        if input.case=='target_dispatch_replaced' then
            local archive=assert(io.open(input.second,'rb'))
            local bytes=assert(archive:read('*a'));assert(archive:close())
            assert(os.rename(input.second,input.second..'.verified'))
            local replacement=assert(io.open(input.second,'wb'))
            assert(replacement:write(bytes));assert(replacement:close())
        elseif input.case=='target_dispatch_account' then
            host.settings:set('account',{user_vid=scope.vid,login_time=os.time(),login_method='qr'})
            assert(host.settings:flush() and not host.settings:auth_scope_matches(scope))
        else
            expire_login();block_network();disconnect()
        end
    end
end
local menu=owner.menu
local displayed_items,page=menu.item_table,menu.page
owner.menu:onMenuSelect(item)
if dispatch_case and input.case~='target_dispatch_disconnect' then
    wait(function() return dispatched_change and (not owner.navigation or Reader.instance~=reader) end)
    assert(Reader.instance==reader and reader.document:getXPointer()==anchor and host._book_search_owner==owner
        and owner.menu==menu and menu.item_table==displayed_items and menu.page==page and UI:getTopmostVisibleWidget()==menu,
        'a changed cross-chapter target switched the reader or discarded the online results')
    assert(not return_fixture.action(host),'a refused search created a return action')
    if input.case=='target_dispatch_account' then
        assert(not host.checked_message,'changed account received a stale message')
        print('WEREAD_NATIVE_ONLINE_UI='..json.encode{ok=true,case=input.case,blocked=true,retried=false});return
    end
    assert(host.checked_message,'archive replacement should show a retry message')
    host.checked_message=nil
    assert(os.rename(input.second..'.verified',input.second))
    menu:onMenuSelect(item)
end
if input.case=='target_recheck_disconnect' then
    wait(function() return require('libs/libkoreader-lfs').attributes(home..'/target-recheck-held') end)
    local context=assert(host._native_online_search_open)
    local job=assert(context.worker.job)
    assert(context.retry_saved and not context.saved_only)
    expire_login();block_network();disconnect()
    assert(context.saved_only and context.worker.job~=job and host._native_online_search_open==context)
end
if input.case=='checkpoint_interrupt' then
    local job=assert(owner.navigation)
    assert(job.worker.job and job.on_disconnect)
    disconnect()
    assert(owner.navigation and owner.navigation~=job and not job.worker.job)
end
if input.case=='cancel' or input.case=='download' or input.case=='denied' then
    wait(function() return host.checked_message or owner.navigation and owner.navigation.confirm end)
    assert(not host.checked_message and owner.navigation and owner.navigation.confirm,'missing download confirmation')
    local confirm=owner.navigation.confirm
    if input.case=='cancel' then
        confirm.cancel_callback();assert(not owner.navigation and Reader.instance==reader)
        assert(not return_fixture.action(host),'a cancelled search created a return action')
        print('WEREAD_NATIVE_ONLINE_UI='..json.encode{ok=true,case=input.case,cancelled=true});return
    end
    confirm.ok_callback()
    if input.case=='denied' then
        wait(function() return host.checked_message~=nil end)
        assert(Reader.instance==reader and not owner.navigation)
        print('WEREAD_NATIVE_ONLINE_UI='..json.encode{ok=true,case=input.case,denied=true});return
    end
end
if input.case=='mismatch' then
    wait(function() return host.checked_message~=nil end)
    assert(Reader.instance==reader and not owner.navigation)
    print('WEREAD_NATIVE_ONLINE_UI='..json.encode{ok=true,case=input.case,blocked=true});return
end
local destination
if input.case=='same' or input.case=='target_web_down' or input.case=='target_offline'
    or input.case=='target_offline_sibling' or input.case=='target_recheck_disconnect' then destination=reader
else
    wait(function() return host.checked_message or Reader.instance and Reader.instance~=reader end)
    assert(not host.checked_message,host.checked_message)
    destination=Reader.instance
end
local active=assert(destination.weread)
if checkpoint then
    wait(function()
        local selected=active.progress_sync and active.progress_sync:current_source_target()
        return active.source_navigation and active.source_navigation.state=='ready'
            and selected and selected.chapter_uid==input.uid and selected.chapter_offset==expected_checkpoint_position.chapter_offset
    end)
    local saved=assert(active.settings:get_book('42'))
    assert(saved.cached_chapters[input.uid]==destination.document.file and not active.progress_sync.verified)
    local Plan=require('weread.lib.native_direct_batch_plan')
    local store=Plan:new(active.library_db,assert(active.settings:get_auth_scope()),'selected')
    assert(store:read('42',function() return true end).revision==checkpoint_plan.revision)
    local file=assert(io.open(checkpoint_path,'rb'));assert(file:read('*a')==checkpoint_bytes and file:close())
end
wait(function() return host.checked_message or active.checked_message
    or not active._native_online_search_incoming and not active._native_online_search_open and not owner.navigation end)
assert(not host.checked_message and not active.checked_message,'verified navigation failed')
local matches=assert(destination.document:findAllText(input.keyword,false,0,5,false,0));assert(#matches==1 and matches[1].start)
assert(destination.document:isXPointerInCurrentPage(matches[1].start),'search result opened the wrong page')
if dispatch_case then
    assert(destination~=reader and destination.document.file==input.second and not host._book_search_owner
        and not owner.menu and not owner.navigation and UI:getTopmostVisibleWidget()==destination,
        'the verified retry left a stale search screen or opened the wrong reader')
    assert(dispatch_closed==2,'the original dispatch was not retried with fresh evidence')
    print('WEREAD_NATIVE_ONLINE_UI='..json.encode{ok=true,case=input.case,visible=true,cross=true,
        blocked=true,retried=true,resolved_offline=input.case=='target_dispatch_disconnect'})
    return
end
if input.case=='resume_online' then
    close_for_resume(destination)
    print('WEREAD_NATIVE_ONLINE_UI='..json.encode{ok=true,case=input.case,closed_for_resume=true})
    return
end
if input.case=='same' then assert(not return_fixture.action(host),'in-file search created a cross-file return') end
if departure then
    return_fixture.arrived(destination,departure,wait)
    print('WEREAD_NATIVE_ONLINE_UI='..json.encode{ok=true,case=input.case,departure=departure})
    return
end
print('WEREAD_NATIVE_ONLINE_UI='..json.encode{ok=true,case=input.case,visible=true,cross=destination~=reader,
    checkpoint_kept=checkpoint or nil})
