-- Two clean processes using one private offline download library.
local function probe()
    require('setupkoenv')
    local home=assert(os.getenv('KO_HOME'))
    local source=assert(arg[1])
    local stage=assert(arg[2])
    assert(dofile(source..'/spec/koreader/offline_network_guard.lua')())
    local plugin=home..'/plugins/weread.koplugin'
    package.path=plugin..'/?.lua;'..package.path
    G_reader_settings=require('luasettings'):open(home..'/settings.reader.lua')
    G_defaults=require('luadefaults'):open()
    G_reader_settings:saveSetting('extra_plugin_paths',{home..'/plugins'})
    local Device=require('device')
    require('document/canvascontext'):init(Device)
    local Settings=require('weread.lib.settings')
    local settings=Settings:new()
    local function login(vid)
        assert(settings:update_auth({account={user_vid=vid,name='Fixture'},cookies={wr_vid = vid,wr_skey = 'fixture'}},
            {replace_cookies=true}))
    end
    if stage=='save' then login('12345678') end
    if stage=='direct' then login('900000') end
    if stage=='home-queue' then login('916000') end
    if stage=='saved-chapters' then login('907070') end
    if stage=='eink-chapters' then login('907080') end
    require('ui/network/manager').isConnected=function() return false end
    local Loader=require('pluginloader')
    Loader.enabled_plugins,Loader.disabled_plugins,Loader.loaded_plugins={},{},{}
    for _,item in ipairs(Loader:_discover()) do if item.name=='weread' then Loader:_load{item} end end
    assert(#Loader.enabled_plugins==1)
    local UI=require('ui/uimanager')
    local FileManager=require('apps/filemanager/filemanager')
    FileManager:showFiles(home)
    local host=assert(FileManager.instance.weread)
    settings=host.settings
    host.client.request=function() error('offline download task list issued an HTTP request') end
    local socket=require('socket')
    local Downloads=require('weread.ui.download_library')
    local Plans=require('weread.lib.native_direct_batch_plan')
    local Popup=require('weread.ui.shelf_popup')
    local util=require('weread.lib.plugin_util')
    local _,T=util.tr,util.T
    local function pump(done)
        local deadline=socket.gettime()+24
        while not done() do
            assert(socket.gettime()<deadline,'download task list did not settle')
            UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
        end
    end
    if stage=='saved-chapters' or stage=='saved-chapters-reopen' then
        return dofile(source..'/spec/koreader/saved_chapter_browse_case.lua')(host,UI,pump,stage)
    end
    if stage=='direct' or stage=='direct-reopen' then
        return dofile(source..'/spec/koreader/downloaded_book_tap_case.lua')(host,pump,stage,assert(arg[3]))
    end
    if stage=='eink-chapters' or stage=='eink-chapters-reopen' then
        return dofile(source..'/spec/koreader/eink_chapter_browse_case.lua')(host, UI, pump, stage)
    end
    local function active() return true end
    local function store()
        return Plans:new(host.library_db,assert(settings:get_auth_scope()),'standard')
    end
    local function add(id,title,saved)
        local catalog=assert(Plans.standard_catalog(id,1,{{chapterUid='1',chapterIdx=1,title='Chapter'}}))
        local tasks=store()
        assert(host.library_db:putBook{bookId=id,title=title})
        local record=assert(tasks:begin(catalog,nil,nil,active))
        if saved then assert(tasks:setSavedOnly(id,record,true,active)) end
    end
    if stage=='home-queue' or stage=='home-queue-reopen' then
        return dofile(source..'/spec/koreader/home_download_queue_case.lua')(host,UI,pump,stage,add,assert(arg[3]))
    end
    local function open_list(saved,count)
        Downloads.show(host)
        pump(function() return host.shelf_view and not host._download_library_job end)
        local view=host.shelf_view
        local label=T(_(saved and 'Saved partial downloads · %1' or 'Unfinished downloads · %1'),count)
        local action
        for _,button in ipairs(view._action_buttons) do if button.text==label then action=button;break end end
        UI:forceRePaint();assert(action,label):onTapSelectButton()
        pump(function() return view._shelf_popup and not host._download_library_job end)
        return view._shelf_popup,view
    end
    local function submit(menu,query)
        menu:onLeftButtonTap()
        local input=assert(menu._shelf_popup)
        input:setInputText(query)
        input.buttons[1][2].callback()
        pump(function() return not host._download_library_job end)
    end
    local function focus(menu,offset)
        local row=assert(menu.item_group[offset])
        menu.itemnumber=row.idx
        menu:updateItems(offset,true)
        return row.entry.text
    end
    local function focused(menu)
        local item=menu:getFocusItem()
        return item and item.entry and item.entry.text
    end
    local function selected(menu,offset)
        local row=assert(menu.item_group[offset]).entry
        menu:onMenuSelect(row)
        assert(menu._shelf_popup,'task did not open its actions')
        Popup.close(menu)
        return row.text
    end
    local checkpoint=home..'/expected-task-focus'
    if stage=='save' then
        for index=1,132 do
            local id=tostring(626000+index)
            add(id,(index%3==0 and 'Other ' or 'Archive ')..id,false)
        end
        for index=1,24 do
            local id=tostring(627000+index)
            add(id,'Saved '..id,true)
        end
        local menu=open_list(false,132)
        menu:onGotoPage(2)
        local unfiltered=focus(menu,3)
        submit(menu,'archive')
        assert(#menu.item_table==88 and menu.page==1)
        menu:onGotoPage(2)
        local queued=selected(menu,2)
        host:closeWeReadUI()
        local saved,view=open_list(true,24)
        submit(saved,'saved')
        saved:onGotoPage(2)
        local retained=selected(saved,2)
        Popup.close(view)
        local file=assert(io.open(checkpoint,'w'))
        assert(file:write(unfiltered,'\n',queued,'\n',retained,'\n'));assert(file:close())
        host:closeWeReadUI()
        print('PASS: saved independent task searches, pages and focus without HTTP')
        return
    end
    assert(stage=='reopen')
    local file=assert(io.open(checkpoint,'r'))
    local unfiltered,queued,retained=file:read('*l','*l','*l')
    assert(file:close())
    local tasks=store()
    for _,id in ipairs({'626001','626002','626004'}) do
        assert(tasks:remove(id,assert(tasks:read(id,active)),active))
    end
    add('625999','Archive 625999',false)
    local menu=open_list(false,130)
    assert(menu.title:find('archive',1,true) and #menu.item_table==86 and focused(menu)==queued,
        'reopened queue lost its search or the exact task after rows were removed and inserted')
    submit(menu,'')
    assert(#menu.item_table==130 and focused(menu)==unfiltered,'clearing the search lost the original task')
    local saved=open_list(true,24)
    assert(saved.title:find('saved',1,true) and saved.page==2 and focused(saved)==retained,
        'the partial list inherited the queue search or lost its focus')
    local previous=saved:getFocusItem().entry
    saved:onMenuSelect(previous)
    local actions=assert(saved._shelf_popup)
    for _index,row in ipairs(actions.buttons) do
        if row[1].text==_('Return to the download queue') then row[1].callback();break end
    end
    pump(function() return saved._shelf_popup and saved._shelf_popup~=actions end)
    saved._shelf_popup.ok_callback()
    local new_menu
    pump(function()
        new_menu=host.shelf_view and host.shelf_view._shelf_popup
        return new_menu and new_menu~=saved and new_menu.item_table and not host._download_library_job
    end)
    assert(#new_menu.item_table==23 and new_menu.title:find('saved',1,true)
        and focused(new_menu)~=retained,'returning from a task action lost the search or focused a removed task')
    new_menu:onMenuSelect(previous)
    assert(not new_menu._shelf_popup,'removed row still opened a task')
    host:closeWeReadUI()
    local previous_source=require('weread.lib.shelf_source').mode(settings)
    assert(settings:set_shelf_source('native'))
    local other_source=open_list(true,23)
    if require('weread.lib.shelf_source').mode(settings)==previous_source then
        -- Protected builds have one effective source even when the legacy preference changes.
        assert(other_source.title:find('saved',1,true) and other_source.page==2)
    else
        assert(other_source.title==_('Saved partial downloads') and other_source.page==1)
    end
    host:closeWeReadUI()
    assert(settings:set_shelf_source('auto'))
    local original_source=open_list(true,23)
    assert(original_source.title:find('saved',1,true) and original_source.page==2)
    host:closeWeReadUI()
    login('12345678')
    host:onWeReadAccountChanged()
    local fresh_login=open_list(true,23)
    assert(fresh_login.title==_('Saved partial downloads') and fresh_login.page==1)
    host:closeWeReadUI()
    login('87654321')
    host:onWeReadAccountChanged()
    add('627001','Other owner',true)
    local other_account=open_list(true,1)
    assert(other_account.title==_('Saved partial downloads') and other_account.page==1
        and other_account.item_table[1].text:find('Other owner',1,true))
    host:closeWeReadUI()
    print('PASS: offline restart restored exact tasks through inventory changes and kept list, source and account preferences separate')
end

local ok,err=xpcall(probe,debug.traceback)
if not ok then print(err);os.exit(1) end
