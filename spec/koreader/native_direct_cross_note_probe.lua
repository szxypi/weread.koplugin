-- Installed plugin, real ReaderUI switch and account-scoped synthetic notes.
require('jit').off();require('ffi').log=function() end;require('setupkoenv')
assert(os.getenv('WEREAD_SYNTHETIC')=='1')
local home=assert(os.getenv('KO_HOME'));local plugin=home..'/plugins/weread.koplugin'
package.path=plugin..'/?.lua;'..package.path
G_reader_settings=require('luasettings'):open(home..'/settings.reader.lua');G_defaults=require('luadefaults'):open()
G_reader_settings:saveSetting('extra_plugin_paths',{home..'/plugins'})
local Device=require('device');require('document/canvascontext'):init(Device)
local json=require('json');local input=json.decode(assert(io.stdin:read('*a')))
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
if input.close_for_resume or input.reopen_resume then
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
local first,host,before
if input.from_notebook then
    Files:showFiles(home)
    host=assert(Files.instance.weread)
    configure(host)
    assert(not Reader.instance and not host.ui.document)
else
    Reader:showReader(input.path)
    wait(function() return Reader.instance and Reader.instance.document and Reader.instance.weread end)
    first=Reader.instance;host=first.weread
    first.rolling:onGotoPage(3);UI:forceRePaint()
    before=first.document:getCurrentPage()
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
local choices={mark={'My cloud highlights','cross-mark','open_highlight'},
    thought={'My cloud thoughts','cross-thought','open_thought_quote'},
    bookmark={'My cloud bookmarks','cross-bookmark','open_bookmark'}}
local selected=assert(choices[input.kind]);local tr=require('weread.lib.plugin_util').tr
local function find(items,field,value)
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
if input.replace_target then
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
    if input.replace_target then
        assert(replaced and host._my_marks_owner==owner and not owner.navigation,
            'replacing the verified target changed the saved note list')
    end
    print('WEREAD_CROSS_NOTE='..json.encode{ok=true,kind=input.kind,offline=input.offline==true,failed_safely=true})
    return
end
assert(not host.test_message,'cross chapter preparation failed: '..tostring(host.test_message))
if input.expect_cancel then
    wait(function() return cancelled end)
    local second=Reader.instance;local deadline=socket.gettime()+2
    while socket.gettime()<deadline do UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01) end
    assert(second==Reader.instance and second.document:getCurrentPage()==cancel_page and not second.weread._native_direct_note_incoming,
        'cancelled note changed the new reader')
    print('WEREAD_CROSS_NOTE='..json.encode{ok=true,kind=input.kind,offline=input.offline==true,cancelled=true})
    return
end
wait(function()
    local reader=Reader.instance
    if not reader or not reader.document or not reader.weread then return false end
    local matches=reader.document:findAllText('Target paragraph 0100',false,0,3,false,0)
    return matches and #matches==1 and reader.document:isXPointerInCurrentPage(matches[1].start)
        or reader.weread.test_message~=nil
end)
local second=Reader.instance;assert(not second.weread.test_message,'cross chapter position failed')
assert(second~=first and second.document.file~=input.path and second.document:getCurrentPage()>2)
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
