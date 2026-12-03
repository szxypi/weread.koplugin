-- Enter through the installed plugin in a fresh FileManager. No account seed.
local function run()
    require('setupkoenv')
    assert(dofile(assert(arg[0]:match('^(.*)/'))..'/offline_network_guard.lua')())
    local stage,path=arg[1],arg[2]
    local home=assert(os.getenv('KO_HOME'))
    local directory=assert(path:match('^(.+)/[^/]+$'))
    package.path=home..'/plugins/weread.koplugin/?.lua;'..package.path
    G_defaults=require('luadefaults'):open()
    G_reader_settings=require('luasettings'):open(home..'/settings.reader.lua')
    G_reader_settings:saveSetting('extra_plugin_paths',{home..'/plugins'})
    G_reader_settings:saveSetting('home_dir',directory)
    local Device=require('device')
    require('document/canvascontext'):init(Device)
    local UI=require('ui/uimanager')
    UI:setRunForeverMode()
    local FM=require('apps/filemanager/filemanager')
    local Reader=require('apps/reader/readerui')
    local PluginLoader=require('pluginloader')
    PluginLoader.enabled_plugins,PluginLoader.disabled_plugins,PluginLoader.loaded_plugins={},{},{}
    for _,entry in ipairs(PluginLoader:_discover()) do
        if entry.name=='weread' then PluginLoader:_load{entry} end
    end
    assert(#PluginLoader.enabled_plugins==1)
    local socket=require('socket')
    local function pump(ready,reason)
        local deadline=socket.gettime()+75
        while not ready() do
            assert(socket.gettime()<deadline,reason)
            UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
        end
    end
    local request_marker=home..'/unexpected-request'
    require('weread.lib.client').request=function()
        assert(io.open(request_marker,'a')):close()
        error('standalone EPUB requested WeRead')
    end
    local function unbound(host)
        assert(host and not host.library_db:accountKey() and host.settings:account_state_scope()=='anonymous')
        assert(not next(assert(host.settings:get_book_indexes())) and not host.settings:find_book_by_file(path))
        assert(not host._current_weread_book_id and not host.progress_sync.current_book_id)
    end
    FM:showFiles(directory)
    local host=assert(FM.instance.weread)
    unbound(host)
    local tr=require('weread.lib.plugin_util').tr
    local label=tr('Open local EPUB')
    local function invoke_menu(plugin,name)
        local actions={}
        plugin:addToMainMenu(actions)
        for _,item in ipairs(actions.weread.sub_item_table_func()) do
            if item.text==tr(name) then
                assert(not item.enabled_func or item.enabled_func())
                return item.callback()
            end
        end
        error(name..' missing from WeRead tools menu')
    end
    local function open_picker(activate)
        activate()
        local function chooser()
            local top=UI:getTopmostVisibleWidget()
            return top and top.path and top.select_file and top.onMenuHold and top
        end
        pump(chooser,'file chooser did not open')
        local picker=chooser()
        local selected
        for _,item in ipairs(picker.item_table) do
            assert(item.path~=directory..'/unrelated.txt','non-EPUB was listed')
            if item.path==path then selected=item end
        end
        assert(selected,'EPUB missing from file chooser')
        return picker,selected
    end
    invoke_menu(host,'WeRead home')
    local home_view=assert(host.shelf_view)
    local open_button=assert(home_view._focus_item_rows[1][1])
    assert(open_button.text==label,'empty home has no local EPUB button')
    local home_picker=open_picker(open_button.callback)
    home_picker:onClose()
    assert(host.shelf_view==home_view and UI:getTopmostVisibleWidget()==home_view and not Reader.instance,
        'cancelling the file picker lost the empty home')
    local picker,entry
    if stage=='open' then
        assert(home_view:onClose())
        picker,entry=open_picker(function() invoke_menu(host,'Open local EPUB') end)
        picker:onMenuHold(entry)
        local confirmation=assert(picker.button_dialog)
        confirmation.buttons[1][1].callback()
        assert(UI:getTopmostVisibleWidget()==picker and not Reader.instance,'cancelling opened the EPUB')
        picker:onMenuSelect(entry)
    else
        assert(stage=='reopen')
        local shelf_button
        for _,button in ipairs(home_view._navigation_buttons) do
            if button.text==tr('Bookshelf') then shelf_button=button;break end
        end
        assert(shelf_button).callback()
        pump(function() return host.shelf_view and host.shelf_view~=home_view end,'empty shelf did not open')
        local shelf=host.shelf_view
        local open_shelf=assert(shelf._focus_item_rows[1][1])
        assert(open_shelf.text==label)
        picker,entry=open_picker(open_shelf.callback)
        picker:onMenuHold(entry)
        local confirmation=assert(picker.button_dialog)
        assert(UI:getTopmostVisibleWidget()==confirmation and not Reader.instance)
        confirmation.buttons[1][2].callback()
    end
    pump(function()
        local reader=Reader.instance
        return reader and reader.weread and reader.document and reader.document.file==path
            and not reader.postReaderReadyCallback
    end,'plugin did not open the selected EPUB in ReaderUI')
    local reader=Reader.instance
    assert(reader.weread._device_epub_document==reader.document,'plugin lost the standalone document')
    unbound(reader.weread)
    assert(reader.document:getPageCount()>3,'fixture must have at least four native pages')
    local marker=home..'/device-epub-position'
    if stage=='open' then
        dofile(assert(arg[0]:match('^(.*)/'))..'/device_epub_chapters_case.lua')(reader,UI,pump)
        for _=1,3 do
            local previous=reader:getCurrentPage()
            reader.rolling:onGotoViewRel(1)
            pump(function() return reader:getCurrentPage()>previous end,'native page turn failed')
        end
        local pointer=assert(reader.rolling.xpointer)
        local receipt=assert(io.open(marker,'w'))
        assert(receipt:write(tostring(reader:getCurrentPage()),'\n',pointer))
        assert(receipt:close())
    else
        local receipt=assert(io.open(marker,'r'))
        local page=assert(tonumber(receipt:read('*l')))
        local pointer=assert(receipt:read('*a'))
        receipt:close()
        assert(reader:getCurrentPage()==page and reader.rolling.xpointer==pointer,'reopen lost the native position')
    end
    local page=reader:getCurrentPage()
    local pointer=assert(reader.rolling.xpointer)
    local same,file=open_picker(function() invoke_menu(reader.weread,'Open local EPUB') end)
    same:onMenuSelect(file)
    pump(function() return not reader.weread._device_epub_picker end,'same-document picker still active')
    assert(Reader.instance==reader and reader:getCurrentPage()==page and reader.rolling.xpointer==pointer,
        'selecting the current book reopened it or changed its position')
    dofile(assert(arg[0]:match('^(.*)/'))..'/device_epub_home_return_case.lua')(reader,FM,UI,pump,tr)
    pump(function() return not Reader.instance end,'reader did not close')
    unbound(host)
    assert(not require('libs/libkoreader-lfs').attributes(request_marker),'the reader attempted a WeRead request')
    print(('PASS: device EPUB %s, native page %d, no account binding or WeRead requests'):format(stage,page))
end

local ok,err=xpcall(run,debug.traceback)
if not ok then print(err) end
os.exit(ok and 0 or 1)
