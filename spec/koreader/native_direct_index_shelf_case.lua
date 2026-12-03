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
    settings:set('cookies',{wr_vid=vid,wr_skey='synthetic-web-access'})
    local shelf_settings=settings:get('shelf')
    shelf_settings.tap_to_read=false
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
    local Filters=require('weread.lib.shelf_filters')
    assert(host.library_db:putProfileState(Filters.KEY,Filters.normalize({})))
    local entry=path:match('^(.*)/[^/]+$')..'/entry.txt'
    local FS=require('libs/libkoreader-lfs')
    assert(not FS.attributes(entry),'fixture started with a published index')
    host:showBookshelf(false)
    local shelf=assert(host.shelf_view)
    local function row(id)
        for _,book in ipairs(shelf.books) do if tostring(book.bookId or book.book_id)==id then return book end end
    end
    local tr=require('weread.lib.plugin_util').tr
    assert(row('42') and row('43') and not FS.attributes(entry),'opening the general shelf should use cheap download markers')
    if test=='index-detail' then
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
        wait(function() return host._native_direct_reading and host._native_direct_reading.menu end)
        local picker=host._native_direct_reading.menu
        assert(#picker.item_table==1)
        picker:onMenuSelect(picker.item_table[1])
        local Reader=require('apps/reader/readerui')
        wait(function() return Reader.instance and Reader.instance.document.file==path end)
        local body=assert(Reader.instance.document:getDocumentFileContent('OEBPS/text/chapter.xhtml'))
        assert(body:find('Native source integrated marker 1',1,true))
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
