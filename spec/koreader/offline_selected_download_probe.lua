local function probe()
    require('setupkoenv')
    local home,source,stage=assert(os.getenv('KO_HOME')),assert(arg[1]),assert(arg[2])
    local online=stage~='save' and stage~='reopen'
    if not online then assert(dofile(source..'/spec/koreader/offline_network_guard.lua')()) end
    package.path=home..'/plugins/weread.koplugin/?.lua;'..package.path
    G_reader_settings=require('luasettings'):open(home..'/settings.reader.lua')
    G_defaults=require('luadefaults'):open()
    G_reader_settings:saveSetting('extra_plugin_paths',{home..'/plugins'})
    require('document/canvascontext'):init(require('device'))
    assert(require('weread.lib.mock_environment').save{enabled=true,host='127.0.0.1',
        port=tonumber(os.getenv('WEREAD_MOCK_PORT'))})
    local json=require('json')
    local fixture=json.decode(io.read('*a'))
    local Settings=require('weread.lib.settings')
    local settings=Settings:new()
    local vid='900000'
    if stage=='save' then
        assert(settings:update_auth({account={user_vid=vid,name='Offline queue fixture'},
            cookies={wr_vid = vid,wr_skey = 'fixture'}},{replace_cookies=true}))
        local cache=settings:get('cache')
        cache.auto_prefetch_next_chapter=false
        cache.download_book_images=false
        cache.download_underlines_and_thoughts=false
        settings:set('cache',cache)
        settings:flush()
    end
    local Common=require('weread.ui.common')
    Common.isNetworkConnected=function() return online end
    Common.isNetworkOnline=Common.isNetworkConnected
    local Loader=require('pluginloader')
    Loader.enabled_plugins,Loader.disabled_plugins,Loader.loaded_plugins={},{},{}
    for _,item in ipairs(Loader:_discover()) do if item.name=='weread' then Loader:_load{item} end end
    assert(#Loader.enabled_plugins==1)
    local UI=require('ui/uimanager')
    local fm=require('apps/filemanager/filemanager')
    fm:showFiles(home)
    local host=assert(fm.instance.weread)
    settings=host.settings
    if not online then host.client.request=function() error('queued download issued an offline HTTP request') end end
    local function pump(done)
        local socket=require('socket')
        local deadline=socket.gettime()+35
        while not done() do
            assert(socket.gettime()<deadline,'offline selection workflow did not settle')
            UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
        end
    end
    local Popup=require('weread.ui.shelf_popup')
    local Util=require('weread.lib.plugin_util')
    local tr,T=Util.tr,Util.T
    local Plans=require('weread.lib.native_direct_batch_plan')
    local scope=assert(settings:get_auth_scope())
    local store=Plans:new(host.library_db,scope,'selected')
    local book=fixture.book
    local id=book.bookId
    local version=book.bookVersion
    local chapters=require('weread.ui.book_reading').catalog(fixture.chapters)
    local function active() return settings:auth_scope_matches(scope) end
    local prior=assert(Plans.standard_catalog(id,version,{chapters[1]}))
    local selected=assert(Plans.standard_catalog(id,version,{chapters[2],chapters[4]}))
    local prior_slot,slot=store:catalogSlot(prior),store:catalogSlot(selected)
    local function read() return store:read(id,active,slot) end
    local function assert_saved()
        local record=assert(read(),'queued selection was not persisted')
        assert(record.selection=='2,4' and record.version==7 and record.digest==selected.reading_digest
            and record.catalog_digest==Plans.selectionCatalogDigest(chapters))
        assert(store:read(id,active,prior_slot).selection=='1','another download was lost')
        return record
    end
    local notices={}
    host.showInfo=function(_,text) notices[#notices+1]=text end
    host.showTransientInfo=host.showInfo
    local function action(widget,label)
        for _,button in ipairs(widget._action_buttons or widget._toolbar_buttons) do
            if button.text==tr(label) then
                UI:forceRePaint()
                button:onTapSelectButton()
                return
            end
        end
        error('missing action '..label)
    end
    if stage=='save' then
        assert(host.library_db:putBook(book) and host.library_db:putChapters(id,chapters))
        assert(settings:remember_catalog_book(id,book))
        local other=assert(store:begin(prior,nil,nil,active,prior_slot))
        local function select_task()
            host:showChapterList(book)
            pump(function() return host._chapter_list_view~=nil end)
            action(host._chapter_list_view,'Select download…')
            local picker=assert(host._chapter_download_selection)
            local wanted={}
            for _,item in ipairs(picker.item_table) do wanted[item.chapter_index or 0]=item end
            -- The queue follows the catalog order and ignores tap order.
            picker:onMenuSelect(assert(wanted[4]))
            picker:onMenuSelect(assert(wanted[2]))
            local button=assert(picker.item_table[1])
            assert(button.text==T(tr('Save selected chapters for later (%1)'),2),
                'the normal picker offered no offline save action')
            picker:onMenuSelect(button)
            local dialog=assert(picker._shelf_popup)
            assert(dialog.ok_text==tr('Save download task'))
            return picker,dialog
        end
        local picker,dialog=select_task()
        dialog.cancel_callback()
        assert(not read() and not picker._shelf_popup)
        picker:onMenuSelect(picker.item_table[1])
        assert(picker._shelf_popup).ok_callback()
        assert(host._cached_chapter_open and not read(),'the queue saved before its worker verified the chapters')
        UI:close(picker)
        assert(not host._cached_chapter_open and not read(),'closing the picker allowed a late queue write')
        host:closeWeReadUI()
        local edited,checking=select_task()
        checking.ok_callback()
        assert(host._cached_chapter_open)
        edited:onMenuSelect(edited.item_table[3])
        assert(not host._cached_chapter_open and not read(),'an intervening selection allowed a late queue write')
        host:closeWeReadUI()
        local _,confirmed=select_task()
        confirmed.ok_callback()
        pump(function() return not host._cached_chapter_open end)
        local record=assert_saved()
        assert(not host._chapter_download_selection and not host.downloader._active_job)
        host:closeWeReadUI()
        local _,duplicate=select_task()
        duplicate.ok_callback()
        pump(function() return not host._cached_chapter_open end)
        assert(assert_saved().revision==record.revision and store:read(id,active,prior_slot).revision==other.revision,
            'saving the same or different task replaced a plan')
        print('PASS: normal chapter picker saved the exact ordered selection without starting a download')
        return
    end
    local record=assert_saved()
    require('weread.ui.download_library').show(host)
    pump(function() return host.shelf_view and not host._download_library_job end)
    local view=host.shelf_view
    action(view,T(tr('Unfinished downloads · %1'),2))
    pump(function() return view._shelf_popup and not host._download_library_job end)
    local queue=view._shelf_popup
    local item
    for _,row in ipairs(queue.item_table) do
        if row.text:find(chapters[2].title,1,true) and row.text:find(chapters[4].title,1,true) then item=row end
    end
    queue:onMenuSelect(assert(item))
    local actions=assert(queue._shelf_popup)
    local function continue()
        for _,row in ipairs(actions.buttons) do
            if row[1].text==tr('Continue download') then row[1].callback();return end
        end
        error('missing resume action')
    end
    continue()
    if stage=='reopen' then
        pump(function() return #notices>0 end)
        assert(Popup.current(queue,actions) and assert_saved().revision==record.revision
            and not host.downloader._active_job)
        print('PASS: standalone offline restart displayed the task without starting it')
        return
    end
    if stage=='changed' or stage=='version' then
        pump(function() return #notices>0 end)
        assert(notices[#notices]==tr('The saved selection or its catalog changed. Choose the chapters again.')
            and assert_saved().revision==record.revision and not host.downloader._active_job)
        print('PASS: resume refused a changed '..(stage=='version' and 'edition' or 'catalog')..' while retaining the selection')
        return
    end
    local dialog
    pump(function() dialog=UI:getTopmostVisibleWidget();return dialog and dialog.ok_text==tr('Download') end)
    assert(not host.downloader._active_job and assert_saved().revision==record.revision)
    dialog.ok_callback()
    UI:close(dialog)
    pump(function()
        local downloaded=settings:get_book(id)
        return downloaded and downloaded.cached_chapters and downloaded.cached_chapters['2'] and downloaded.cached_chapters['4']
            and not host.downloader._active_job
    end)
    local downloaded=settings:get_book(id).cached_chapters
    assert(not downloaded['1'] and not downloaded['3'])
    local completed=read()
    assert(not completed or completed.completed)
    assert(store:read(id,active,prior_slot).selection=='1','resume overwrote another task')
    print('PASS: online confirmation downloaded only the saved chapters and left the other task')
end

local ok,reason=xpcall(probe,debug.traceback)
if not ok then print(reason) end
os.exit(ok and 0 or 1)
