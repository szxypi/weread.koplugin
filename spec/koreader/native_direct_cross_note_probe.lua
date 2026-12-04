-- Installed plugin, real ReaderUI switch and account-scoped synthetic notes.
require('jit').off();require('ffi').log=function() end;require('setupkoenv')
assert(os.getenv('WEREAD_SYNTHETIC')=='1')
local home=assert(os.getenv('KO_HOME'));local plugin=home..'/plugins/weread.koplugin'
package.path=plugin..'/?.lua;'..package.path
G_reader_settings=require('luasettings'):open(home..'/settings.reader.lua');G_defaults=require('luadefaults'):open()
G_reader_settings:saveSetting('extra_plugin_paths',{home..'/plugins'})
local Device=require('device');require('document/canvascontext'):init(Device)
local json=require('json');local input=json.decode(assert(io.stdin:read('*a')))
if input.recover_note_index or input.restart_return or input.save_return or (input.offline and input.expect_cancel) then
    assert(dofile(assert(arg[1])..'/spec/koreader/offline_network_guard.lua')())
end
local settings=require('weread.lib.settings'):new()
settings:set('account',{user_vid=input.credentials.vid,name='Synthetic',login_method='qr'})
settings:set('cookies',{wr_vid = input.credentials.vid,wr_skey = 'synthetic-web-access'});settings:flush()
local scope=assert(settings:get_auth_scope());local store=require('weread.lib.native_credentials'):new(settings)
local saved,revision=store:read();if not saved then assert(store:save(input.credentials,scope,revision or 0,1)) end
local loader=require('pluginloader');loader.enabled_plugins,loader.disabled_plugins,loader.loaded_plugins={},{},{}
for _,item in ipairs(loader:_discover()) do if item.name=='weread' then loader:_load{item} end end
assert(#loader.enabled_plugins==1)
local UI=require('ui/uimanager');local socket=require('socket');local Reader=require('apps/reader/readerui')
local cancelled,cancel_page=false,nil
if input.expect_cancel then
    local Navigation=require('weread.ui.my_mark_navigation');local start=Navigation.start
    Navigation.start=function(host,...)
        local result=start(host,...)
        if host.ui and host.ui.document and host.ui.document.file~=input.path and host._native_direct_note_incoming then
            cancel_page=host.ui.document:getCurrentPage()
            if input.cancel_mode=='gesture' then
                assert(host:onShowWeReadQuickMenu());cancelled=true
            else
                host:safeCallback('synthetic new action',function() cancelled=true end)()
            end
            assert(not host._native_direct_note_incoming,'new action did not cancel pending navigation')
        end
        return result
    end
end
local function wait(predicate)
    local deadline=socket.gettime()+80
    while not predicate() do assert(socket.gettime()<deadline,'cross note timeout');UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01) end
end
local Display=require('weread.ui.personal_marks');local attach=Display.attach
local configured={}
local function configure(host)
    if configured[host] then return end
    configured[host]=true
    host.settings.mock_endpoint=input.mock_endpoint
    host.isNetworkConnected=function() return not input.offline end
    host.isNetworkOnline=function() return not input.offline end
    local request=host.client.request
    host.client.request=function(self,options)
        assert(not input.offline,'offline cross note requested network')
        assert(options.sensitive and options.skip_cookie and options.persist_response_cookies==false)
        return request(self,options)
    end
    local show=host.showInfo
    host.showInfo=function(self,message) host.test_message=message;return show(self,message) end
end
Display.attach=function(host)
    configure(host)
    return attach(host)
end
if input.close_for_resume or input.reopen_resume or input.restart_return or input.save_return then
    assert(input.offline)
    local network=require('ui/network/manager')
    network.isConnected=function() return false end
    network.isOnline=network.isConnected
end
local Files=require('apps/filemanager/filemanager')
if input.reopen_resume then
    Files:showFiles(home)
    local home_host=assert(Files.instance.weread)
    configure(home_host)
    home_host:showHome()
    local recent
    wait(function()
        local view=home_host.shelf_view
        for _,book in ipairs(view and view.books or {}) do
            if book.bookId=='42' then recent=book;return true end
        end
        return home_host.test_message~=nil
    end)
    assert(recent,home_host.test_message)
    home_host.shelf_view.on_select(recent)
    wait(function() return Reader.instance or home_host.test_message end)
    local doc=assert(Reader.instance,home_host.test_message).document
    assert(doc.file==input.destination and doc:isXPointerInCurrentPage(input.anchor),
        'home did not reopen the page reached by the note')
    print('WEREAD_CROSS_NOTE='..json.encode{ok=true,reopened=true})
    return
end
local function find_menu_item(items,key,value)
    for _,item in ipairs(items or {}) do
        if item[key]==value then return item end
        local child=find_menu_item(item.sub_item_table,key,value);if child then return child end
    end
end
local tr=require('weread.lib.plugin_util').tr
local return_label=tr('Return to page before note')

local function assert_return(reader,origin)
    assert(reader.rolling.xpointer==origin.xpointer and reader.bookmark:isPageBookmarked(),
        'note return lost its native anchor or bookmark')
    assert(reader.view.view_mode==origin.mode,'note return changed the reading mode')
    if origin.mode=='scroll' then
        assert(reader.document:getCurrentPos()==origin.position,'note return lost the exact scroll offset')
    else
        assert(reader.document:getCurrentPage()==origin.page,'note return reached a different page')
    end
    local host=reader.weread
    assert(require('weread.lib.local_export').in_local_resume(host))
    assert(not find_menu_item(host:getMainMenuItems(),'text',return_label),'the used return action leaked to the source')
    local pending=assert(require('weread.lib.native_direct_pending').read(host.library_db,host.settings,scope,
        origin.entry,function() return host.settings:auth_scope_matches(scope) end))
    assert(pending.xpointer==origin.xpointer,'note return changed the earlier pending reminder')
end

if input.restart_return then
    local case=input.restart_return
    local path=case=='unrelated' and input.path or input.destination
    Reader:showReader(path)
    wait(function() return Reader.instance and Reader.instance.weread end)
    local second=Reader.instance
    assert(second.document.file==path)
    local host=second.weread
    local back=find_menu_item(host:getMainMenuItems(),'text',return_label)
    local anchor=second.rolling.xpointer
    assert(#second.link.location_stack==0,'reopening the note destination introduced a native back link')
    if case=='unrelated' or case=='inode' or case=='used' then
        assert(not back,'unrelated, replaced or consumed copy acquired the return action')
    elseif case=='scope' then
        assert(back,'matching account did not see the return action')
        host.settings:set('auth_epoch',scope.epoch+1)
        assert(host.settings:flush())
        back.callback()
        assert(Reader.instance==second and second.rolling.xpointer==anchor
            and not find_menu_item(host:getMainMenuItems(),'text',return_label),'new authorization inherited the return')
        host.settings:set('auth_epoch',scope.epoch)
        assert(host.settings:flush())
    elseif case=='changed_source' then
        assert(back,'cheap identity should not substitute for the full archive check')
        back.callback()
        wait(function() return host.test_message or Reader.instance~=second end)
        assert(Reader.instance==second and second.rolling.xpointer==anchor
            and host.test_message==tr('The original reading position is unavailable or has changed.'))
    else
        assert(back,'return action missing after reopening the exact destination').callback()
        wait(function() return Reader.instance~=second or host.test_message end)
        local returned=assert(Reader.instance,host.test_message)
        assert(returned.document.file==input.path,'the restored action did not open the origin')
        assert_return(returned,input.return_origin)
        assert(#returned.link.location_stack==0,'note return introduced a native back link')
    end
    print('WEREAD_CROSS_NOTE='..json.encode{ok=true,restarted=case})
    return
end

local first,host,before
local return_origin
local close_upload
if input.from_notebook then
    Files:showFiles(home)
    host=assert(Files.instance.weread)
    configure(host)
    assert(not Reader.instance and not host.ui.document)
else
    Reader:showReader(input.path)
    wait(function() return Reader.instance and Reader.instance.document and Reader.instance.weread end)
    first=Reader.instance;host=first.weread
    if input.saved_close then
        local config=host.settings:get('sync',{})
        config.upload_on_close=true
        host.settings:set('sync',config)
        local doc=first.document
        local Context=require('weread.lib.source_context')
        local entry=assert(require('weread.lib.native_direct_cache').identify(host.settings,scope.vid,input.path,function() return true end))
        first.rolling:onGotoPage(2);UI:forceRePaint()
        local location=assert(Context.location(doc,'page'))
        local point={book_id=entry.book_id,chapter_uid=entry.chapter_uid,chapter_idx=entry.chapter_idx,
            chapter_offset=10,raw_percent=20,summary='Synthetic verified position'}
        local metadata={book_id=entry.book_id,before=point,desired=point,
            counts={readingTime=10,recordReadingTime=0,ttsTime=0},version=entry.book_version,
            shelf_sha256=string.rep('a',64),source_sha256=entry.source_sha256,file_id=entry.file_id,
            basis=input.plain_text and 'raw_txt_utf16' or 'filtered_xhtml_utf16'}
        local ctx={reader=first,document=doc,file=input.path,scope=scope,location=location,
            session=host._reader_session_gen or 0,account=host.library_db:accountKey(),
            native=assert(require('weread.lib.native_read_access').capture(host.settings)),
            web=assert(require('weread.lib.source_currentness').capture(host.settings))}
        local Interval=require('weread.lib.native_direct_interval')
        assert(Interval.arm_session(host,entry,ctx,metadata,'before'))
        close_upload={entry=entry,context=Context,timer=assert(host._native_direct_interval),
            attempts=0,pending=require('weread.lib.native_direct_pending')}
    end
    first.rolling:onGotoPage(3);UI:forceRePaint()
    before=first.document:getCurrentPage()
    if input.cross_file_return or input.save_return then
        if (input.cross_file_return or input.save_return)=='scroll' then
            local Event=require('ui/event')
            first.document.configurable.view_mode=1
            first:handleEvent(Event:new('SetViewMode','scroll'))
            assert(first.view.view_mode=='scroll')
            first.rolling:_gotoPos(first.document:getCurrentPos()+71)
            first.rolling.xpointer=first.document:getXPointer()
        end
        return_origin={position=first.document:getCurrentPos(),page=first.document:getCurrentPage(),
            xpointer=first.rolling.xpointer,mode=first.view.view_mode}
        if not first.bookmark:isPageBookmarked() then first.bookmark:toggleBookmark() end
        local Cache=require('weread.lib.native_direct_cache')
        local Pending=require('weread.lib.native_direct_pending')
        local function valid() return host.settings:auth_scope_matches(scope) end
        local entry=assert(Cache.identify(host.settings,scope.vid,input.path,valid))
        local original=Pending.read(host.library_db,host.settings,scope,entry,valid)
        assert(Pending.save(host.library_db,host.settings,scope,entry,return_origin.xpointer,valid,original))
        return_origin.entry=entry
    end
end
if input.close_for_resume then
    local cache=require('weread.lib.native_direct_cache')
    local old=assert(cache.identify(host.settings,scope.vid,input.path,function() return true end))
    assert(old.chapter_uid=='37')
    local books=host.settings:get('books',{})
    books['42']=books['42'] or {book_id='42',title='Synthetic'}
    host.settings:set('books',books);assert(host.settings:flush())
    local at=os.time()-60
    assert(host.settings:patch_reading_state('42',{home_recent_at=at,home_recent_account=host.library_db:accountKey(),
        native_home_resume={at=at,entry=old}}))
    local resume=require('weread.ui.native_home_resume')
    local record=resume.record
    resume.record=function(entering)
        local identify=cache.identify
        cache.identify=function(...)
            socket.sleep(90)
            return identify(...)
        end
        local started=record(entering)
        cache.identify=identify
        return started
    end
end
local function prepare_note_recovery()
    local Cache=require('weread.lib.native_direct_cache')
    local lfs=require('libs/libkoreader-lfs')
    local sha256=require('weread.lib.crypto').sha256_hex
    local function directory(path) return assert(path:match('^(.+)/[^/]+$')) end
    local function write(path,bytes)
        local output=assert(io.open(path,'wb'));assert(output:write(bytes));assert(output:close())
    end
    local function read(path)
        local file=assert(io.open(path,'rb'));local bytes=assert(file:read('*a'));assert(file:close());return bytes
    end
    local function live() return host.settings:auth_scope_matches(scope) end
    local target=assert(Cache.identify(host.settings,scope.vid,input.repair_path,live))
    local target_dir=directory(input.repair_path)
    local book_dir=directory(target_dir)
    local catalog=assert(target.source_catalog_sha256)
    local other_catalog=sha256('synthetic alternate note catalog')
    local draft=input.recover_note_index=='draft'
    local foreign,ordered={},{}
    for index=1,33 do
        local body='<html><body><p>Other note source '..index..'</p></body></html>'
        local version=target.book_version+(index<=11 and 1 or 0)
        local reading_catalog=index>11 and index<=22 and other_catalog or catalog
        local chapter_idx=target.chapter_idx+(draft and index>22 and index<=32 and 1 or 0)
        local source_sha=draft and index>22 and target.source_sha256 or sha256(body)
        local copy=assert(Cache.publish(host.settings,scope.vid,{book_id=target.book_id,title='Fixture',author='Fixture'},
            {chapterUid=target.chapter_uid,chapterIdx=chapter_idx,title='Fixture',catalog_order=target.catalog_order,
                catalog_count=target.catalog_count,catalog_prev=target.catalog_prev,catalog_next=target.catalog_next},
            {book_id=target.book_id,chapter_uid=target.chapter_uid,book_version=version,source_sha256=source_sha,
                catalog_sha256=reading_catalog,reading_catalog_sha256=reading_catalog,missing_images=0,xhtml=body,assets={},
                css='',source_channel='eink',coordinate_source_authoritative=false},live))
        local dir=directory(copy.path)
        assert(dir~=target_dir and os.remove(dir..'/entry.txt'))
        if index==33 then
            write(dir..'/entry-recovery.txt','truncated')
        elseif index>22 and not draft then
            local ref=dir..'/catalog.txt'
            local payload=assert(read(ref):match('^(.-)catalog_digest='))
            payload=payload:gsub('\ncatalog='..catalog..'\n','\ncatalog='..other_catalog..'\n')
            write(ref,payload..'catalog_digest='..sha256(payload)..'\n')
        end
        local name=assert(dir:match('/([^/]+)$'))
        assert(not foreign[name]);foreign[name]=true;ordered[#ordered+1]=name
    end
    local damaged='truncated note target index'
    if draft then assert(os.remove(target_dir..'/entry.txt')) else write(target_dir..'/entry.txt',damaged) end
    local original_dir=lfs.dir
    lfs.dir=function(path)
        if path~=book_dir then return original_dir(path) end
        local names={}
        for _,name in ipairs(ordered) do names[#names+1]=name end
        for name in original_dir(path) do if not foreign[name] then names[#names+1]=name end end
        local index=0
        return function() index=index+1;return names[index] end
    end
    return target,function()
        lfs.dir=original_dir
        local parked=home..'/note-foreign-'..input.recover_note_index
        assert(lfs.mkdir(parked))
        for _,name in ipairs(ordered) do
            local dir=book_dir..'/'..name
            assert(not lfs.attributes(dir..'/entry.txt'),'unrelated or unverified note index was repaired')
            assert(os.rename(dir,parked..'/'..name))
        end
        assert(lfs.attributes(target_dir..'/entry.txt','mode')=='file')
        if not draft then assert(read(target_dir..'/entry-corrupt-1.txt')==damaged) end
    end
end
local finish_recovery
if input.recover_note_index then
    local target;target,finish_recovery=prepare_note_recovery()
    if input.recover_note_index=='draft' then
        local row=input.local_draft
        row.source={book_id=target.book_id,chapter_uid=target.chapter_uid,chapter_idx=target.chapter_idx,
            raw_sha256=target.source_sha256}
        local owner={id=target.book_id,account=host.library_db:accountKey(),scope=scope,value={}}
        assert(require('weread.ui.my_mark_navigation').start(host,owner,row,function() return true end,
            target.source_sha256,true,true))
        wait(function()
            local reader=Reader.instance
            if host.test_message or reader and reader.weread and reader.weread.test_message then return true end
            if reader and reader.document and reader.document.file==input.repair_path then
                local matches=reader.document:findAllText(row.markText,false,0,3,false,0)
                return matches and #matches==1 and reader.document:isXPointerInCurrentPage(matches[1].start)
            end
        end)
        assert(Reader.instance~=first and not Reader.instance.weread.test_message,
            'unrelated recoverable copies used up the draft note index repair budget')
        finish_recovery()
        print('WEREAD_CROSS_NOTE='..json.encode{ok=true,recovered='draft'})
        return
    end
end
local choices={mark={'My cloud highlights','cross-mark','open_highlight'},
    thought={'My cloud thoughts','cross-thought','open_thought_quote'},
    bookmark={'My cloud bookmarks','cross-bookmark','open_bookmark'}}
local selected=assert(choices[input.kind]);local function find(items,field,value)
    for _,item in ipairs(items) do if item[field]==value then return item end end
end
if input.from_notebook then
    assert(find(host:getMainMenuItems(),'text',tr('My notebooks'))).callback()
    local menu=assert(host._notebook_menu)
    local browse
    wait(function()
        browse=find(menu.item_table,'text',tr('Browse saved notes by book'))
        return browse~=nil
    end)
    menu:onMenuSelect(browse)
    wait(function() return menu._shelf_popup~=nil or host.test_message~=nil end)
    local books=assert(menu._shelf_popup,host.test_message)
    books:onMenuSelect(assert(find(books.item_table,'notebook_id','42')))
    local variants=assert(books._shelf_popup)
    local index=({mark=1,thought=2,bookmark=3})[input.kind]
    variants.buttons[index][1].callback()
else
    assert(find(host:getMainMenuItems(),'text',tr(selected[1]))).callback()
end
wait(function() return host._my_marks_owner~=nil or host.test_message~=nil end)
assert(not host.test_message,'opening cloud list failed')
local owner=host._my_marks_owner;local row
for _,item in ipairs(owner.menu.item_table) do if item.my_note_id==selected[2] then row=item end end
assert(row,'cross chapter note missing');row.callback();UI:forceRePaint()
local popup=assert(owner.menu._shelf_popup)
if close_upload then
    -- The note and its source are cached. Simulate Wi-Fi returning before the
    -- selection is opened so closing the old reader is eligible for sync.
    host.isNetworkConnected=function() return true end
    host.isNetworkLinkAvailable=function() return true end
    local state=close_upload
    assert(state.timer.dirty and state.timer:access_current())
    local function valid() return host.settings:auth_scope_matches(scope) end
    state.anchor=assert(state.context.location(first.document,'page')).xpointer
    local prior=state.pending.read(host.library_db,host.settings,scope,state.entry,valid)
    assert(state.pending.save(host.library_db,host.settings,scope,state.entry,state.anchor,valid,prior))
    local Close=require('weread.lib.native_direct_close')
    assert(Close.freeze(host),'control: ordinary close would not capture the verified position')
    Close.cancel(host)
    local start=Close.start
    Close.start=function(closing,token)
        if closing~=host then return start(closing,token) end
        state.attempts=state.attempts+1
        Close.cancel(host)
    end
end
if input.offline and not input.from_notebook and (not input.expect_failure or input.replace_target) then
    local old_link,old_online=host.isNetworkConnected,host.isNetworkOnline
    host.isNetworkConnected=function(self)
        return owner.navigation~=nil or old_link(self)
    end
    host.isNetworkOnline=function(self)
        assert(not owner.navigation,'navigation probed reachability before using the saved note')
        return old_online(self)
    end
end
local replaced=false
if input.replace_target=='dispatch' then
    local open=host.openFile
    host.openFile=function(self,path,...)
        self.openFile=open
        local cleanup=self.closeWeReadUI
        self.closeWeReadUI=function(closing)
            cleanup(closing)
            closing.closeWeReadUI=cleanup
            local original=assert(io.open(path,'rb'))
            local bytes=assert(original:read('*a'));assert(original:close())
            assert(os.rename(path,path..'.verified'))
            local replacement=assert(io.open(path,'wb'))
            assert(replacement:write(bytes));assert(replacement:close())
            replaced=path
        end
        return open(self,path,...)
    end
elseif input.replace_target then
    local Worker=require('weread.lib.memory_worker')
    local start=Worker.start
    Worker.start=function(worker,task,callback,...)
        if not owner.navigation or owner.navigation.worker~=worker then return start(worker,task,callback,...) end
        return start(worker,task,function(value)
            local target=type(value)=='table' and (value.native or value)
            if target and target.path and target.entry and target.entry.chapter_uid=='38' then
                assert(target.file and target.file.open_snapshot)
                local path=target.path
                local original=assert(io.open(path,'rb'))
                local bytes=assert(original:read('*a'));assert(original:close())
                local replacement=assert(io.open(path..'.replacement','wb'))
                assert(replacement:write(bytes));assert(replacement:close())
                assert(os.rename(path..'.replacement',path))
                replaced=true;Worker.start=start
            end
            callback(value)
        end,...)
    end
end
assert(popup.button_table:getButtonById(selected[3])):onTapSelectButton()
wait(function() return Reader.instance~=first or host.test_message~=nil end)
if input.expect_failure then
    assert(host.test_message and Reader.instance==first and (not first or first.document:getCurrentPage()==before),
        'damaged target changed the original reader')
    if input.replace_target=='dispatch' then
        assert(replaced and not owner.navigation
            and host.test_message==tr('Reading position or cache changed. Please try again.'),
            'final native dispatch did not reject the changed copy')
        assert(os.rename(replaced..'.verified',replaced))
    elseif input.replace_target then
        assert(replaced and host._my_marks_owner==owner and not owner.navigation,
            'replacing the verified target changed the saved note list')
    end
    if first then assert(not find(host:getMainMenuItems(),'text',tr('Return to page before note'))) end
    print('WEREAD_CROSS_NOTE='..json.encode{ok=true,kind=input.kind,offline=input.offline==true,failed_safely=true})
    return
end
if finish_recovery then
    assert(not host.test_message,'unrelated recoverable copies used up the reader note index repair budget')
end
assert(not host.test_message,'cross chapter preparation failed: '..tostring(host.test_message))
if input.expect_cancel then
    wait(function() return cancelled end)
    local second=Reader.instance;local deadline=socket.gettime()+2
    while socket.gettime()<deadline do UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01) end
    assert(second==Reader.instance and second.document:getCurrentPage()==cancel_page and not second.weread._native_direct_note_incoming,
        'cancelled note changed the new reader')
    assert(not find(second.weread:getMainMenuItems(),'text',tr('Return to page before note')),
        'a cancelled jump received the return action')
    print('WEREAD_CROSS_NOTE='..json.encode{ok=true,kind=input.kind,offline=input.offline==true,cancelled=true})
    return
end
wait(function()
    local reader=Reader.instance
    if not reader or not reader.document or not reader.weread or reader.weread._native_direct_note_incoming then return false end
    local matches=reader.document:findAllText('Target paragraph 0100',false,0,3,false,0)
    return matches and #matches==1 and reader.document:isXPointerInCurrentPage(matches[1].start)
        or reader.weread.test_message~=nil
end)
local second=Reader.instance;assert(not second.weread.test_message,'cross chapter position failed')
assert(second~=first and second.document.file~=input.path and second.document:getCurrentPage()>2)
if input.save_return then
    local active=second.weread
    local destination=second.document.file
    assert(find(active:getMainMenuItems(),'text',return_label),'note return was not available before closing')
    wait(function()
        local proof=active.library_db:getProfileState('mark_navigation_return_v1')
        return proof and proof.arrival and proof.arrival.path==destination
    end)
    second:onClose(false)
    assert(not Reader.instance)
    print('WEREAD_CROSS_NOTE='..json.encode{ok=true,destination=destination,return_origin=return_origin})
    return
end
if input.cross_file_return then
    local active=second.weread
    local label=return_label
    local back=assert(find(active:getMainMenuItems(),'text',label),'cross-file note has no return action')
    local attack=input.cross_file_return
    local page=second.document:getCurrentPage()
    local swapped
    if attack=='missing' then
        assert(os.rename(input.path,input.path..'.return-test'))
    elseif attack=='origin_swap' or attack=='target_swap' or attack=='scope' then
        local close=active.closeWeReadUI
        active.closeWeReadUI=function(closing)
            close(closing)
            closing.closeWeReadUI=close
            if attack=='scope' then
                local epoch=closing.settings:get('auth_epoch',0)
                closing.settings:set('auth_epoch',epoch+1)
                assert(closing.settings:flush())
                return
            end
            swapped=attack=='origin_swap' and input.path or second.document.file
            local original=assert(io.open(swapped,'rb'))
            local bytes=assert(original:read('*a'));assert(original:close())
            assert(os.rename(swapped,swapped..'.return-test'))
            local replacement=assert(io.open(swapped,'wb'))
            assert(replacement:write(bytes));assert(replacement:close())
        end
    end
    back.callback()
    if attack=='missing' or swapped or attack=='scope' then
        assert(Reader.instance==second and second.document:getCurrentPage()==page,
            'an obsolete note return changed the open document')
        if attack=='scope' then
            assert(not find(active:getMainMenuItems(),'text',label),
                'a newer account scope inherited the old note return')
            active.settings:set('auth_epoch',scope.epoch);assert(active.settings:flush())
        else
            assert(active.test_message==tr('The original reading position is unavailable or has changed.'))
            local path=swapped or input.path
            assert(not swapped or os.remove(path))
            assert(os.rename(path..'.return-test',path))
        end
    else
        wait(function() return Reader.instance and Reader.instance.document and Reader.instance.document.file==input.path end)
        local returned=Reader.instance
        assert(returned~=first and returned~=second)
        assert_return(returned,return_origin)
    end
    print('WEREAD_CROSS_NOTE='..json.encode{ok=true,returned=attack})
    return
end
if input.same_file_history then
    assert(input.offline and #second.link.location_stack==0,'cross-file jump added a false native departure point')
    local active=second.weread
    local target=assert(second.document:findAllText('Target paragraph 0100',false,0,3,false,0)[1]).start
    second.rolling:onGotoPage(1);UI:forceRePaint()
    local page,origin=second.document:getCurrentPage(),second.link:getCurrentLocation()
    local function open_again()
        assert(find(active:getMainMenuItems(),'text',tr(selected[1]))).callback()
        wait(function() return active._my_marks_owner or active.test_message end)
        local current=assert(active._my_marks_owner,active.test_message)
        assert(find(current.menu.item_table,'my_note_id',selected[2])).callback();UI:forceRePaint()
        local detail=assert(current.menu._shelf_popup)
        assert(detail.button_table:getButtonById(selected[3])):onTapSelectButton()
        wait(function() return not current.navigation end)
        assert(not active.test_message and Reader.instance==second and second.document:isXPointerInCurrentPage(target))
    end
    open_again()
    assert(#second.link.location_stack==1 and second.link.location_stack[1].xpointer==origin.xpointer,
        'same-file E-Ink note did not remember its reading page')
    local destination=second.document:getCurrentPage()
    assert(second.link:onGoBackLink() and second.document:getCurrentPage()==page)
    assert(second.link:onGoForwardLink() and second.document:getCurrentPage()==destination)
    local count,forward=#second.link.location_stack,second.link.forward_location_stack
    open_again()
    assert(#second.link.location_stack==count and second.link.forward_location_stack==forward,
        'a note already on screen reset native history')
end
if finish_recovery then
    assert(second.document.file==input.repair_path,'note opened another chapter copy')
    finish_recovery()
    print('WEREAD_CROSS_NOTE='..json.encode{ok=true,recovered='reader'})
    return
end
if close_upload then
    local state=close_upload
    local reminder=assert(state.pending.read(host.library_db,host.settings,scope,state.entry,function()
        return host.settings:auth_scope_matches(scope)
    end),'saved note navigation discarded the previous offline reminder')
    assert(reminder.xpointer==state.anchor,'saved note navigation changed the previous offline reminder')
    assert(state.attempts==0,'saved note navigation scheduled a verified close upload')
end
if input.close_for_resume then
    local active=second.weread
    local path=second.document.file
    local anchor=assert(require('weread.lib.source_context').location(second.document,'page')).xpointer
    assert(active._native_home_resume_worker and active.settings:get_book('42').native_home_resume.entry.chapter_uid=='37',
        'passive recent-book recording finished before the immediate close')
    second:onClose(false)
    assert(not Reader.instance and not active._native_home_resume_worker.job)
    local fresh=require('weread.lib.settings'):new()
    local recent=assert(fresh:get_book('42').native_home_resume)
    assert(recent.entry.chapter_uid=='38','immediate close kept the prior chapter in Continue reading')
    local pending=assert(require('weread.lib.native_direct_pending').read(active.library_db,fresh,scope,recent.entry,
        function() return fresh:auth_scope_matches(scope) end),'immediate close lost the offline reading reminder')
    assert(pending.xpointer==anchor,'offline reminder did not record the page reached by the note')
    print('WEREAD_CROSS_NOTE='..json.encode{ok=true,destination=path,anchor=anchor})
    return
end
print('WEREAD_CROSS_NOTE='..json.encode{ok=true,kind=input.kind,offline=input.offline==true})
