-- Verify the regular bookshelf and details against a published EPUB with no index.
return function(home,path,test,vid)
    local Settings=require('weread.lib.settings')
    local new=Settings.new
    Settings.new=function(...)
        local settings=new(...)
        settings.data_dir=home -- The synthetic download probe published under KO_HOME.
        return settings
    end
    local settings=Settings:new()
    settings:set('account',{user_vid=vid,name='Synthetic',login_method='qr'})
    settings:set('cookies',{})
    local shelf_settings=settings:get('shelf')
    local quick=test:match('^index%-quick%-')~=nil
    local seed=test=='index-home-seed'
    local reopen=test=='index-reader-home'
    local damaged=test:match('%-damaged$')~=nil
    local indexed=seed or reopen or damaged
    shelf_settings.tap_to_read=quick
    settings:set('shelf',shelf_settings)
    assert(settings:flush())
    G_reader_settings:saveSetting('extra_plugin_paths',{home..'/plugins'})
    local Common=require('weread.ui.common')
    Common.isNetworkConnected=function() return false end
    Common.isNetworkOnline=Common.isNetworkConnected
    local Loader=require('pluginloader')
    Loader.enabled_plugins,Loader.disabled_plugins,Loader.loaded_plugins={},{},{}
    for _,entry in ipairs(Loader:_discover()) do
        if entry.name=='weread' then Loader:_load{entry} end
    end
    assert(#Loader.enabled_plugins==1)
    local UI=require('ui/uimanager')
    local socket=require('socket')
    local function wait(predicate)
        local limit=socket.gettime()+15
        repeat
            UI:setInputTimeout(0);UI:handleInput()
            if predicate() then return end
            socket.sleep(.01)
        until socket.gettime()>limit
        error('shelf or detail did not complete its local verification')
    end
    local FM=require('apps/filemanager/filemanager')
    FM:showFiles(home)
    local host=assert(FM.instance.weread)
    host.fetchVisibleShelfCovers=function() end
    assert(host.library_db:cacheShelf({{bookId='42',title='Saved E-Ink text'},
        {bookId='43',title='No saved text'}},{}))
    local existing=quick and host.settings:get_book('42')
    if existing and existing.native_home_resume then
        assert(host.settings:patch_reading_state('42',{native_home_resume=false}))
    end
    local Filters=require('weread.lib.shelf_filters')
    assert(host.library_db:putProfileState(Filters.KEY,Filters.normalize({})))
    local entry=path:match('^(.*)/[^/]+$')..'/entry.txt'
    local FS=require('libs/libkoreader-lfs')
    assert((FS.attributes(entry,'mode')=='file')==indexed,'fixture started with unexpected index state')
    host:showBookshelf(false)
    local shelf=assert(host.shelf_view)
    local function row(id)
        for _,book in ipairs(shelf.books) do if tostring(book.bookId or book.book_id)==id then return book end end
    end
    local tr=require('weread.lib.plugin_util').tr
    assert(row('42') and row('43') and (FS.attributes(entry,'mode')=='file')==indexed,
        'opening the general shelf should use cheap download markers')
    local Reader=require('apps/reader/readerui')
    local function open_picker()
        wait(function() return host._native_direct_reading and host._native_direct_reading.menu end)
        local picker=host._native_direct_reading.menu
        assert(#picker.item_table==1)
        picker:onMenuSelect(picker.item_table[1])
        wait(function() return Reader.instance and Reader.instance.document.file==path end)
        local body=assert(Reader.instance.document:getDocumentFileContent('OEBPS/text/chapter.xhtml'))
        assert(body:find('Native source integrated marker 1',1,true))
        return Reader.instance
    end
    if test=='index-home' or test=='index-home-damaged' or reopen then
        local saved=assert(host.settings:get_book('42'))
        assert(require('weread.ui.native_home_resume').can_resume(host,saved,'42'))
        host:closeWeReadUI()
        host:showHome()
        shelf=assert(host.shelf_view)
        local unavailable=false
        local show_info=host.showInfo
        host.showInfo=function(self,...)
            unavailable=true
            return show_info(self,...)
        end
        shelf.on_select(assert(row('42')),'books')
        wait(function() return Reader.instance or unavailable end)
        assert(Reader.instance and Reader.instance.document.file==path,
            'Home did not reopen the exact E-Ink copy after recovering its index')
        assert(Reader.instance:getCurrentPage()==2,'Home did not restore the original EPUB page')
        if test=='index-home-damaged' then
            assert(#Reader.instance.annotation.annotations==1,'index recovery lost the original bookmark')
        end
        assert(FS.attributes(entry,'mode')=='file')
        return true
    end
    if test:match('^index%-reader') then
        assert(host.settings:remember_catalog_book('42',{book_id='42',title='Saved E-Ink text'}))
        assert(host.settings:flush())
        if test=='index-reader' or test=='index-reader-damaged' then
            -- A prior Home receipt must not make the new archive-bound case pass.
            assert(host.settings:patch_reading_state('42',{native_home_resume=false}))
        end
        if test=='index-reader-replaced' then
            local Worker=require('weread.lib.memory_worker')
            local start=Worker.start
            local Home=require('weread.ui.native_home_resume')
            local record=Home.record
            Home.record=function(...)
                Worker.start=function(self,task,done,...)
                    Worker.start=start
                    -- Exchange the inode after ReaderReady has captured the opened file.
                    assert(os.rename(path,path..'.opened'))
                    local source=assert(io.open(path..'.opened','rb'))
                    local replacement=assert(io.open(path,'wb'))
                    assert(replacement:write(source:read('*a')) and replacement:close() and source:close())
                    return start(self,task,done,...)
                end
                return record(...)
            end
        end
        host:closeWeReadUI()
        Reader:showReader(path) -- No plugin picker, resume proof, or background download.
        wait(function()
            local reader=Reader.instance
            return reader and reader.weread and not reader.postReaderReadyCallback and not reader.weread._native_home_resume
        end)
        local reader=assert(Reader.instance)
        local active=reader.weread
        local reconnect=active._native_direct_reconnect
        if test=='index-reader-replaced' or test=='index-reader-foreign' then
            assert(not (reconnect and reconnect.entry) and not FS.attributes(entry),'an unverified reader rebuilt a native index')
            reader:onClose()
            wait(function() return not Reader.instance end)
            if test=='index-reader-replaced' then assert(os.remove(path) and os.rename(path..'.opened',path)) end
            return true
        end
        assert(reconnect and reconnect.entry and reconnect.entry.book_id=='42' and FS.attributes(entry,'mode')=='file',
            'opening the downloaded EPUB directly did not rebuild its native index')
        assert(active:onShowWeReadQuickMenu())
        local menu
        wait(function()
            local top=UI:getTopmostVisibleWidget()
            if top and type(top.getButtonById)=='function' and top:getButtonById('close_book') then menu=top;return true end
        end)
        UI:close(menu)
        reader.rolling:onGotoPage(2)
        assert(reader:getCurrentPage()==2)
        if test=='index-reader-damaged' then
            reader.bookmark:onToggleBookmark()
            assert(#reader.annotation.annotations==1)
        end
        reader:onClose()
        wait(function() return not Reader.instance end)
        host.settings=Settings:new()
        local saved=assert(host.settings:get_book('42'))
        assert(require('weread.ui.native_home_resume').can_resume(host,saved,'42'),
            'direct open did not record a native shortcut')
        local recent=saved.native_home_resume
        assert(recent.entry.file_id==reconnect.entry.file_id and recent.xpointer)
        return true
    end
    if quick then
        local unavailable=false
        local notice
        local show_offline,show_info=host.showOffline,host.showInfo
        host.showOffline=function(self,...)
            unavailable=true
            return show_offline(self,...)
        end
        host.showInfo=function(self,message,...)
            notice=message
            return show_info(self,message,...)
        end
        assert(host.settings:get('shelf').tap_to_read==true)
        shelf.on_select(row('42'),'books')
        wait(function()
            return unavailable or notice or host._book_detail_view or host._native_direct_reading and host._native_direct_reading.menu
        end)
        if test=='index-quick-corrupt' then
            assert(unavailable and host.shelf_view==shelf and not Reader.instance and not FS.attributes(entry),
                'quick reading did not return to the ordinary offline message')
        else
            assert(not unavailable and not host._book_detail_view and not notice,
                'quick reading did not offer the recovered E-Ink chapter: '..tostring(notice))
            open_picker()
            assert(FS.attributes(entry,'mode')=='file')
        end
        return true
    end
    if test=='index-detail' or seed then
        shelf.on_select(row('42'),'books')
        wait(function() return host._book_detail_view and not host._book_detail_cache_status end)
        local detail=assert(host._book_detail_view)
        assert((detail.data.status_line or ''):find(tr('E-Ink chapters saved'),1,true),
            'book details did not recognize the recoverable E-Ink chapter')
        assert(FS.attributes(entry,'mode')=='file')
        local read
        for _,button in ipairs(detail._action_buttons) do
            if button.text==tr('Read saved E-Ink chapter') then read=button;break end
        end
        assert(read).callback()
        local reader=open_picker()
        if seed then
            wait(function() return reader.weread and not reader.postReaderReadyCallback and not reader.weread._native_home_resume end)
            reader.rolling:onGotoPage(2)
            assert(reader:getCurrentPage()==2,'could not seed a later native page')
            reader:onClose()
            wait(function() return not Reader.instance end)
            host.settings=Settings:new()
            assert(require('weread.ui.native_home_resume').can_resume(host,host.settings:get_book('42'),'42'),
                'the native reader did not save its recent position')
        end
        return true
    end
    local function filter(label)
        local previous=shelf
        shelf.on_filter()
        local popup=assert(shelf._shelf_popup)
        local selected
        for _,buttons in ipairs(popup.buttons) do
            if buttons[1].text==tr(label) then selected=buttons[1];break end
        end
        assert(selected).callback()
        wait(function() return host.shelf_view and host.shelf_view~=previous end)
        shelf=host.shelf_view
    end
    filter('Only show downloaded books')
    if test=='index-shelf-corrupt' then
        assert(not row('42') and not row('43') and not FS.attributes(entry),
            'an unverifiable recovery record was accepted as a download')
    else
        assert(row('42') and row('42')._cached and not row('43'),
            'the downloaded-books filter hid the recoverable E-Ink chapter')
        assert(FS.attributes(entry,'mode')=='file')
    end
    filter('Only show not-downloaded books')
    assert(row('43') and (row('42')~=nil)==(test=='index-shelf-corrupt'))
    return true
end
