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
    G_reader_settings:saveSetting('language','zh_CN')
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
    local function open_picker(activate, expected)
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
            if item.path==(expected or path) then selected=item end
        end
        assert(selected,'EPUB missing from file chooser')
        return picker,selected
    end
    if stage:match('^lib%-details%-') then
        dofile(assert(arg[0]:match('^(.*)/'))..'/device_library_details_case.lua')(stage,path,host,Reader,UI,pump,invoke_menu,tr)
        assert(not require('libs/libkoreader-lfs').attributes(request_marker),'local EPUB metadata requested the network')
        print('PASS: device EPUB '..stage..', read-only embedded book information and return to library')
        return
    end
    if stage:match('^lib%-open%-') then
        dofile(assert(arg[0]:match('^(.*)/'))..'/device_library_open_case.lua')(stage,path,host,Reader,FM,UI,pump,invoke_menu,tr)
        assert(not require('libs/libkoreader-lfs').attributes(request_marker),'the local EPUB library requested WeRead')
        print('PASS: device EPUB '..stage..', unread shortcuts and independent local EPUB position')
        return
    end
    if stage:match('^favorite%-browser%-') then
        dofile(assert(arg[0]:match('^(.*)/'))..'/favorite_thought_browser_case.lua')(stage,host,UI,pump,invoke_menu)
        assert(not require('libs/libkoreader-lfs').attributes(request_marker),'favorite thoughts attempted a network request')
        print('PASS: device EPUB '..stage..', offline favorite thought browser')
        return
    end
    if stage:match('^library%-') then
        dofile(assert(arg[0]:match('^(.*)/'))..'/device_library_journey.lua')(stage,assert(arg[3]),path,host,Reader,UI,pump,invoke_menu,tr)
        assert(not require('libs/libkoreader-lfs').attributes(request_marker),'device library requested WeRead')
        print('PASS: device EPUB '..stage..', local library entry, file identity and offline reader')
        return
    end
    if stage:match('^book%-cover%-') then
        dofile(assert(arg[0]:match('^(.*)/'))..'/device_library_cover_case.lua')(stage,path,host,Reader,UI,pump,invoke_menu,tr)
        assert(not require('libs/libkoreader-lfs').attributes(request_marker),'cover preview requested WeRead')
        print('PASS: device EPUB '..stage..', offline native cover and original detail')
        return
    end
    if stage:match('^fav%-entry%-') then
        dofile(assert(arg[0]:match('^(.*)/'))..'/favorite_thought_entry_case.lua')(stage,path,host,Reader,FM,UI,pump,invoke_menu,tr)
        assert(not require('libs/libkoreader-lfs').attributes(request_marker),'favorite thoughts requested WeRead')
        print('PASS: device EPUB '..stage..', offline favorite entry points and account isolation')
        return
    end
    if stage:match('^favorite%-source%-') then
        dofile(assert(arg[0]:match('^(.*)/'))..'/favorite_thought_source_case.lua')(stage,host,Reader,UI,pump,invoke_menu)
        assert(not require('libs/libkoreader-lfs').attributes(request_marker),'favorite quote requested WeRead')
        print('PASS: device EPUB '..stage..', saved public quote verified in offline ReaderUI')
        return
    end
    if stage:match('^later%-account') then
        dofile(assert(arg[0]:match('^(.*)/'))..'/read_later_account_case.lua')(
            stage, path, host, Reader, UI, pump, invoke_menu)
        assert(not require('libs/libkoreader-lfs').attributes(request_marker), 'reading list attempted a network request')
        print('PASS: device EPUB '..stage..', offline account reading list and exact native location')
        return
    end
    if stage=='managed-switch' or stage=='managed-home' then
        dofile(assert(arg[0]:match('^(.*)/'))..'/device_epub_account_case.lua')(
            stage,path,host,Reader,FM,UI,pump,invoke_menu,open_picker)
        assert(not require('libs/libkoreader-lfs').attributes(request_marker))
        print('PASS: device EPUB '..stage..', separate account and device reading positions')
        return
    end
    unbound(host)
    if stage:match('^later%-device') then
        dofile(assert(arg[0]:match('^(.*)/'))..'/read_later_device_case.lua')(
            stage,path,host,Reader,UI,pump,invoke_menu,open_picker,unbound)
        assert(not require('libs/libkoreader-lfs').attributes(request_marker),'device reading list attempted a network request')
        print('PASS: device EPUB '..stage..', offline standalone reading list and document identity')
        return
    end
    if stage:match('^marks%-') then
        local picker, item = open_picker(function() invoke_menu(host, 'Open local EPUB') end)
        picker:onMenuSelect(item)
        pump(function()
            local reader = Reader.instance
            return reader and reader.weread and reader.document and reader.document.file == path
                and not reader.postReaderReadyCallback
        end, 'local EPUB reader did not open')
        unbound(Reader.instance.weread)
        dofile(assert(arg[0]:match('^(.*)/'))..'/device_epub_local_marks_case.lua')(stage, Reader.instance, UI, pump, tr)
        assert(not require('libs/libkoreader-lfs').attributes(request_marker), 'local marks requested WeRead')
        print('PASS: device EPUB '..stage..', native page bookmarks and attached note verified offline')
        return
    end
    if stage:match('^history%-') then
        dofile(assert(arg[0]:match('^(.*)/'))..'/device_epub_history_case.lua')(
            stage, path, host, Reader, UI, pump, invoke_menu, open_picker, unbound)
        assert(not require('libs/libkoreader-lfs').attributes(request_marker))
        print('PASS: device EPUB '..stage..', local book history and independent native positions')
        return
    end
    local marker=home..'/device-epub-position'
    local function save_position(reader)
        local receipt=assert(io.open(marker,'w'))
        assert(receipt:write(tostring(reader:getCurrentPage()),'\n',assert(reader.rolling.xpointer)))
        assert(receipt:close())
    end
    local function check_position(reader)
        local receipt=assert(io.open(marker,'r'))
        local page=assert(tonumber(receipt:read('*l')))
        local pointer=assert(receipt:read('*a'))
        receipt:close()
        assert(reader:getCurrentPage()==page and reader.rolling.xpointer==pointer,'reopen lost the native position')
    end
    if stage=='native-read' then
        FM.instance:openFile(path)
        pump(function()
            local reader=Reader.instance
            return reader and reader.weread and reader.document and not reader.postReaderReadyCallback
        end,'ordinary KOReader open failed')
        local reader=Reader.instance
        assert(reader.document.file==path and not reader.weread._device_epub_document)
        unbound(reader.weread)
        check_position(reader)
        local previous=reader:getCurrentPage()
        reader.rolling:onGotoViewRel(1)
        pump(function() return reader:getCurrentPage()>previous end,'ordinary KOReader page turn failed')
        save_position(reader)
        reader:onClose(false)
        assert(not require('libs/libkoreader-lfs').attributes(request_marker))
        print('PASS: device EPUB native-read, ordinary KOReader shares progress for an unindexed book')
        return
    end
    invoke_menu(host,'WeRead home')
    local home_view=assert(host.shelf_view)
    local open_button=assert(home_view._focus_item_rows[1][1])
    assert(open_button.text==label,'empty home has no local EPUB button')
    if stage=='forget' then
        assert(home_view._device_resume_button)
        local row=assert(require('weread.lib.device_epub_recent').recent(host))
        local expected=require('ffi/util').template(tr('Remove local reading shortcut · %1'),row.title)
        home_view.on_settings()
        local menu=assert(host._home_controls_menu)
        local action
        for _,item in ipairs(menu.item_table) do if item.text==expected then action=item end end
        menu:onMenuSelect(assert(action))
        pump(function() return host.shelf_view and host.shelf_view~=home_view end,'could not return home after removing shortcut')
        assert(not host.shelf_view._device_resume_button and UI:getTopmostVisibleWidget()==host.shelf_view and not Reader.instance)
        assert(not require('libs/libkoreader-lfs').attributes(request_marker))
        print('PASS: device EPUB forget, shortcut removed from home')
        return
    end
    if stage=='moved' then
        assert(not home_view._device_resume_button,'home still offered a moved EPUB at its old path')
        local chooser=open_picker(open_button.callback,assert(arg[3]))
        chooser:onClose()
        assert(UI:getTopmostVisibleWidget()==home_view and not Reader.instance)
        unbound(host)
        assert(not require('libs/libkoreader-lfs').attributes(request_marker))
        print('PASS: device EPUB moved, stale shortcut hidden and file selectable at new location')
        return
    end
    local title_marker=home..'/opened-epub-title'
    local picker,entry
    if stage=='open' then
        assert(not home_view._device_resume_button,'new profile offered to resume an unread local EPUB')
        local home_picker=open_picker(open_button.callback)
        home_picker:onClose()
        assert(host.shelf_view==home_view and UI:getTopmostVisibleWidget()==home_view and not Reader.instance,
            'cancelling the file picker lost the empty home')
        assert(home_view:onClose())
        picker,entry=open_picker(function() invoke_menu(host,'Open local EPUB') end)
        picker:onMenuHold(entry)
        local confirmation=assert(picker.button_dialog)
        confirmation.buttons[1][1].callback()
        assert(UI:getTopmostVisibleWidget()==picker and not Reader.instance,'cancelling opened the EPUB')
        picker:onMenuSelect(entry)
    elseif stage=='home-resume' then
        local resume=assert(home_view._device_resume_button,'restarted home has no standalone EPUB shortcut')
        local title_file=assert(io.open(title_marker,'r'))
        local title=assert(title_file:read('*a'))
        title_file:close()
        assert(#title>0 and resume.text==require('ffi/util').template(tr('Continue local EPUB · %1'),title),
            'home shortcut did not name the previously opened EPUB')
        assert(home_view:getFocusItem()==resume,'restarted empty home did not focus its local EPUB shortcut')
        UI:forceRePaint()
        local d=assert(resume.dimen)
        assert(d.w>0 and d.h>0 and d.x>=0 and d.y>=0 and d.x+d.w<=Device.screen:getWidth()
            and d.y+d.h<=Device.screen:getHeight(),'home shortcut is outside the visible screen')
        local center=require('ui/geometry'):new{x=d.x+math.floor(d.w/2),y=d.y+math.floor(d.h/2)}
        UI:sendEvent(require('ui/event'):new('Gesture',{ges='tap',pos=center}))
    else
        assert(stage=='reopen')
        assert(not home_view._device_resume_button, 'removed shortcut came back after restart')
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
        if stage=='home-resume' then
            local top=UI:getTopmostVisibleWidget()
            assert(not host._device_epub_picker and not (top and top.select_file and top.onMenuHold),
                'home shortcut reopened the chooser')
        end
        local reader=Reader.instance
        return reader and reader.weread and reader.document and reader.document.file==path
            and not reader.postReaderReadyCallback
    end,'plugin did not open the selected EPUB in ReaderUI')
    local reader=Reader.instance
    assert(reader.weread._device_epub_document==reader.document,'plugin lost the standalone document')
    unbound(reader.weread)
    assert(reader.document:getPageCount()>3,'fixture must have at least four native pages')
    if stage=='open' then
        local props=assert(reader.doc_props)
        local title=props.display_title or props.title or path:match('([^/]+)%.[^%.]+$')
        local title_file=assert(io.open(title_marker,'w'))
        assert(title_file:write(title))
        assert(title_file:close())
        dofile(assert(arg[0]:match('^(.*)/'))..'/device_epub_chapters_case.lua')(reader,UI,pump)
        dofile(assert(arg[0]:match('^(.*)/'))..'/read_later_home_case.lua')(reader, UI, pump, invoke_menu)
        for _=1,3 do
            local previous=reader:getCurrentPage()
            reader.rolling:onGotoViewRel(1)
            pump(function() return reader:getCurrentPage()>previous end,'native page turn failed')
        end
        save_position(reader)
    else
        check_position(reader)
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
