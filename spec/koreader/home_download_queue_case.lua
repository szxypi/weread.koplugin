-- A direct home queue stays local to its owner and retains the library's task preferences.
return function(host, UI, pump, stage, add, path)
    local first = stage=='home-queue'
    local tr = require('weread.lib.plugin_util').tr
    local marker = os.getenv('KO_HOME')..'/home-queue-focus'
    if first then
        local prefs = host.settings:get('home')
        prefs.shortcuts = {'unfinished_downloads','settings'}
        prefs.recent_limit = 24
        host.settings:set('home',prefs)
        assert(host.settings:flush())
        local books = {}
        for i=1,24 do books[i]={bookId=tostring(910000+i),title='Shelf '..i,readUpdateTime=1700000090-i} end
        assert(host.library_db:cacheShelf(books,{}))
    end
    host:openCachedHome()
    pump(function() return host.shelf_view and host.shelf_view._discovery_tab=='home' end)
    if first then
        local source = host.shelf_view
        source:turnShelfPage(1)
        pump(function() return host.shelf_view~=source end)
        assert(host.shelf_view.page==2)
    end
    -- A button on Home must not walk the EPUB inventory or load every downloaded book.
    local full_inventory = host.settings.download_books
    host.settings.download_books = function() error('home queue read the full downloads inventory') end
    local function shortcut()
        local view = host.shelf_view
        for _,button in ipairs(view._action_buttons) do
            if button.text==tr('Unfinished downloads') then
                UI:forceRePaint();button:onTapSelectButton()
                return
            end
        end
        error('home shortcut not rendered')
    end
    local function menu()
        pump(function()
            local view = host.shelf_view
            return view and view._discovery_tab=='home' and view._shelf_popup and view._shelf_popup.item_table
                and not host._home_controls_menu and not host._download_library_job
        end)
        return host.shelf_view._shelf_popup
    end
    local function focused(m)
        local widget = m:getFocusItem()
        return widget and widget.entry and widget.entry.text
    end
    if first then
        shortcut()
        pump(function() return UI:getTopmostVisibleWidget().text==tr('No unfinished downloads for this account.') end)
        UI:close(UI:getTopmostVisibleWidget())
        assert(host.shelf_view.page==2 and not host.shelf_view._shelf_popup)
        for i=1,35 do add(tostring(915100+i),'Task '..i,i==35) end
        shortcut()
        pump(function() return host._download_library_job end)
        require('weread.ui.download_library').cancel(host)
        assert(host.shelf_view.page==2 and not host.shelf_view._shelf_popup,'cancelling queue load lost the home page')
        shortcut()
        local list=menu()
        assert(list.title==tr('Unfinished downloads') and #list.item_table==34)
        list:onLeftButtonTap()
        local input=assert(list._shelf_popup)
        input:setInputText('task');input.buttons[1][2].callback()
        list:onGotoPage(2)
        local row=assert(list.item_group[2])
        list.itemnumber=row.idx;list:updateItems(2,true)
        local f=assert(io.open(marker,'w'));assert(f:write(assert(focused(list))));assert(f:close())
        host:onSuspend()
        print('PASS: home shortcut showed an empty queue and opened 34 unfinished tasks without scanning book files; sleep checkpointed the selected task')
        return
    end
    local home=host.shelf_view
    assert(home.page==2)
    home.on_settings()
    local options=assert(home._shelf_popup)
    -- Cover repaint queued while the settings popup is open must not lose this request.
    home._rotation_redraw()
    local action
    for _,item in ipairs(options.item_table) do if item.text==tr('Unfinished downloads') then action=item end end
    options:onMenuSelect(assert(action,'missing home settings entry'))
    local list=menu()
    local f=assert(io.open(marker));local wanted=f:read('*a');f:close()
    assert(list.title:find('task',1,true) and list.page==2 and focused(list)==wanted)
    list:onClose()
    pump(function() return UI:getTopmostVisibleWidget()==host.shelf_view end)
    assert(host.shelf_view._discovery_tab=='home' and host.shelf_view.page==2)
    host:closeWeReadUI()
    local function gesture(plugin,move_one)
        UI:sendEvent(require('ui/event'):new('ShowWeReadUnfinishedDownloads'))
        pump(function() return plugin.shelf_view and plugin.shelf_view._standalone_download_queue
            and plugin.shelf_view._shelf_popup and not plugin._download_library_job end)
        local via_gesture=plugin.shelf_view._shelf_popup
        assert(via_gesture.page==2 and focused(via_gesture)==wanted and #via_gesture.item_table==34)
        if move_one then
            via_gesture:onMenuSelect(via_gesture:getFocusItem().entry)
            local actions=assert(via_gesture._shelf_popup)
            local move
            for _,row in ipairs(actions.buttons) do if row[1].text==tr('Move out of the download queue') then move=row[1] end end
            assert(move).callback()
            pump(function() return via_gesture._shelf_popup and via_gesture._shelf_popup~=actions end)
            via_gesture._shelf_popup.ok_callback()
            pump(function()
                local view=plugin.shelf_view
                return view and view._standalone_download_queue and view._shelf_popup and view._shelf_popup~=via_gesture
                    and not plugin._download_library_job
            end)
            via_gesture=plugin.shelf_view._shelf_popup
            assert(via_gesture.title:find('task',1,true) and #via_gesture.item_table==33)
        end
        via_gesture:onClose()
        pump(function() return not plugin.shelf_view and UI:getTopmostVisibleWidget()==plugin.ui end)
    end
    gesture(host)
    host.settings.download_books=full_inventory
    host.ui:openFile(path)
    local Reader=require('apps/reader/readerui')
    pump(function() return Reader.instance and Reader.instance.document and Reader.instance.weread
        and not Reader.instance.postReaderReadyCallback end)
    local reader=Reader.instance
    local page=reader:getCurrentPage()
    reader.rolling:onGotoViewRel(1)
    pump(function() return reader:getCurrentPage()>page end)
    page=reader:getCurrentPage()
    local pointer=assert(reader.rolling.xpointer)
    reader.weread.settings.download_books=function() error('reader gesture scanned the full inventory') end
    gesture(reader.weread,true)
    assert(Reader.instance==reader and reader.document.file==path and reader:getCurrentPage()==page
        and reader.rolling.xpointer==pointer,'Back from the task gesture lost the reader position')
    local other=reader.weread
    assert(other.settings:update_auth({account={user_vid='916999',name='Other fixture'},
        cookies={wr_vid='916999',wr_skey='fixture'}},{replace_cookies=true}))
    other:onWeReadAccountChanged()
    UI:sendEvent(require('ui/event'):new('ShowWeReadUnfinishedDownloads'))
    pump(function() return UI:getTopmostVisibleWidget().text==tr('No unfinished downloads for this account.') end)
    UI:close(UI:getTopmostVisibleWidget())
    assert(UI:getTopmostVisibleWidget()==reader and not other.shelf_view,'another account saw the previous queue')
    reader:onClose(false)
    print('PASS: home settings and KOReader gestures restored the saved task after restart; Back restored the original home, folder and exact reading page')
end
