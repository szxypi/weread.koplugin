-- Packaged plugin, actual KOReader file manager and synthetic offline bookshelf.
require('ffi').log=function() end
require('setupkoenv')
local json=require('json')
local report={result='UNVERIFIED',phase='init',checks=0}
local function expect(value)
    report.checks=report.checks+1
    if not value then error('home_rotation:'..debug.getinfo(2,'l').currentline,0) end
end
local ok,reason=pcall(function()
    local home=assert(os.getenv('KO_HOME'))
    local source=home..'/plugins/weread.koplugin';package.path=source..'/?.lua;'..package.path
    G_defaults=require('luadefaults'):open();G_reader_settings=require('luasettings'):open(home..'/settings.reader.lua')
    G_reader_settings:saveSetting('language','zh_CN');require('gettext').changeLang('zh_CN')
    G_reader_settings:saveSetting('extra_plugin_paths',{home..'/plugins'})
    local Device=require('device');require('document/canvascontext'):init(Device)
    local Settings=require('weread.lib.settings');local make=Settings.new
    function Settings:new()
        local value=make(self);value.store:saveSetting('auth_schema_version',1);value.store:saveSetting('auth_epoch',1)
        value.store:saveSetting('account',{user_vid='900000',name='合成用户'});value:flush();return value
    end
    local Client=require('weread.lib.client');function Client:request() error('unexpected network',0) end
    local Loader=require('pluginloader');Loader.enabled_plugins,Loader.disabled_plugins,Loader.loaded_plugins={},{},{}
    for _,entry in ipairs(Loader:_discover()) do if entry.name=='weread' then Loader:_load{entry} end end
    expect(#Loader.enabled_plugins==1)
    local FM=require('apps/filemanager/filemanager');FM:showFiles(home);local plugin=assert(FM.instance.weread)
    plugin.isNetworkOnline=function() return false end
    plugin.fetchVisibleShelfCovers=function() end;plugin.refreshVisibleShelfProgress=function() end
    local preferences=plugin:homePreferences();preferences.recent_limit=24;plugin.settings:set('home',preferences);plugin.settings:flush()
    local books={};for index=1,24 do books[index]={bookId=tostring(1000+index),title='合成书籍'..index,
        author='测试作者',readUpdateTime=1800000000-index} end
    expect(plugin.library_db:cacheShelf(books,{}))
    local UI=require('ui/uimanager');local Screen=Device.screen;local tr=require('weread.lib.plugin_util').tr
    local socket=require('socket');local Event=require('ui/event');local Focus=require('ui/widget/focusmanager')
    local function wait_for_search()
        local deadline=socket.gettime()+5
        while plugin.discovery_loading do
            assert(socket.gettime()<deadline,'offline search did not finish')
            UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
        end
    end
    local function item(menu,label)
        for _,entry in ipairs(menu.item_table) do if entry.text==tr(label) then return entry end end
        error('home_rotation/missing_'..label)
    end
    local function focus_book(view,book)
        for row_index,row in ipairs(view.layout) do
            for column_index,widget in ipairs(row) do
                if widget.book==book then
                    expect(view:moveFocusTo(column_index,row_index,Focus.FORCED_FOCUS))
                    expect(view:getFocusedBookId()==tostring(book.bookId or book.book_id))
                    return
                end
            end
        end
        error('home_rotation/missing_book_focus')
    end
    local function rotate(label,mode)
        local previous=assert(plugin.shelf_view);local anchor=(previous.page-1)*previous.page_size+1
        local focused=previous:getFocusedBookId()
        plugin:showHomeQuickSettings();local menu=assert(plugin._home_controls_menu)
        menu:onMenuSelect(item(menu,'Screen orientation'))
        if label=='Landscape left' then
            expect(item(menu,'Portrait').mandatory_func()=='✓' and item(menu,'Landscape left').mandatory_func()=='')
            UI:forceRePaint();Screen:shot(assert(os.getenv('WEREAD_ROTATION_SHOTS'))..'/orientation-menu.png')
        end
        menu:onMenuSelect(item(menu,label))
        expect(Screen:getRotationMode()==mode and plugin.shelf_view~=previous and previous._shelf_closed)
        local view=assert(plugin.shelf_view);expect(view.screen_w==Screen:getWidth() and view.screen_h==Screen:getHeight())
        if focused then expect(view:getFocusedBookId()==focused)
        else expect((view.page-1)*view.page_size+1<=anchor and view.page*view.page_size>=anchor) end
        expect(not plugin._home_controls_menu and view._discovery_tab=='home')
        UI:forceRePaint()
    end
    plugin:showHome();local view=assert(plugin.shelf_view)
    expect(#view.books==24 and view.page_count>1 and Screen:getRotationMode()==Screen.DEVICE_ROTATED_UPRIGHT)
    view.on_page_changed(2);view=assert(plugin.shelf_view);expect(view.page==2)
    focus_book(view,assert(view:getVisibleBooks()[2]))
    local width,height=Screen:getWidth(),Screen:getHeight()
    report.phase='left';rotate('Landscape left',Screen.DEVICE_ROTATED_COUNTER_CLOCKWISE)
    expect(Screen:getWidth()==height and Screen:getHeight()==width)
    Screen:shot(assert(os.getenv('WEREAD_ROTATION_SHOTS'))..'/home-landscape.png')
    report.phase='right';rotate('Landscape right',Screen.DEVICE_ROTATED_CLOCKWISE)
    report.phase='upside_down';rotate('Portrait upside down',Screen.DEVICE_ROTATED_UPSIDE_DOWN)
    report.phase='upright';rotate('Portrait',Screen.DEVICE_ROTATED_UPRIGHT)
    expect(Screen:getWidth()==width and Screen:getHeight()==height)
    local old=plugin.shelf_view;plugin:showHomeQuickSettings();local menu=assert(plugin._home_controls_menu)
    menu:onMenuSelect(item(menu,'Screen orientation'));menu:onMenuSelect(item(menu,'Portrait'))
    expect(plugin.shelf_view==old and Screen:getRotationMode()==Screen.DEVICE_ROTATED_UPRIGHT)
    local function external(mode)
        local before=assert(plugin.shelf_view);local anchor=(before.page-1)*before.page_size+1
        local focused=before:getBrowsePosition().focus_book_id
        expect(UI:getTopmostVisibleWidget()==before)
        UI:broadcastEvent(Event:new('SetRotationMode',mode))
        local deadline=socket.gettime()+5
        while plugin.shelf_view==before do
            assert(socket.gettime()<deadline,'external rotation did not reflow')
            UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
        end
        local after=assert(plugin.shelf_view)
        expect(before._shelf_closed and after.screen_w==Screen:getWidth() and after.screen_h==Screen:getHeight())
        if focused then expect(after:getFocusedBookId()==focused)
        else expect((after.page-1)*after.page_size+1<=anchor and after.page*after.page_size>=anchor) end
        UI:forceRePaint();return after
    end
    report.phase='external_home';external(Screen.DEVICE_ROTATED_CLOCKWISE)
    plugin:showBookshelf();view=assert(plugin.shelf_view);expect(#view.books==24 and view.page_count>1)
    view.on_page_changed(2);view=assert(plugin.shelf_view);expect(view.page==2)
    focus_book(view,assert(view:getVisibleBooks()[2]))
    report.phase='external_shelf';view=external(Screen.DEVICE_ROTATED_UPSIDE_DOWN);expect(#view.books==24)
    local shelf=plugin.settings:get('shelf');shelf.view_mode='list';shelf.paginated=false
    plugin.settings:set('shelf',shelf);plugin.settings:flush();plugin:showBookshelf()
    view=assert(plugin.shelf_view);expect(not view.paged)
    view.scroll:setScrolledOffset{x=0,y=50};expect(view:getScrollOffset().y==50)
    focus_book(view,assert(view:getVisibleBooks()[2]))
    report.phase='external_scrolling_shelf';view=external(Screen.DEVICE_ROTATED_COUNTER_CLOCKWISE)
    expect(not view.paged and view:getScrollOffset().y==50)
    plugin.discovery_state={account=plugin.library_db:accountKey(),books=books,kind='search',keyword='合成',
        loaded_at=os.time(),history={},has_more=false}
    plugin:showBookstore();view=assert(plugin.shelf_view);expect(view._discovery_tab=='store' and #view.books==24)
    focus_book(view,assert(view:getVisibleBooks()[2]))
    report.phase='external_store';view=external(Screen.DEVICE_ROTATED_UPRIGHT)
    expect(view._discovery_tab=='store' and plugin.discovery_state.keyword=='合成')
    Screen:shot(assert(os.getenv('WEREAD_ROTATION_SHOTS'))..'/store-portrait.png')
    report.phase='detail';plugin:showHome();view=assert(plugin.shelf_view)
    view.on_page_changed(2);view=assert(plugin.shelf_view)
    local chosen=assert(view:getVisibleBooks()[2]);local id=tostring(chosen.bookId or chosen.book_id)
    focus_book(view,chosen)
    local detail=assert(plugin:showBookMenu({book_id=id,title=chosen.title,author=chosen.author,
        intro=string.rep('合成简介用于核对旋转后内容仍可浏览。',140),chapters={}}))
    UI:forceRePaint()
    local action=assert(detail._footer_actions[2]);local focus_row=#detail.layout
    expect(detail:moveFocusTo(2,focus_row,Focus.FORCED_FOCUS))
    detail._nav_scroll:setScrolledOffset{x=0,y=100}
    local dialog=require('ui/widget/buttondialog'):new{title='合成提示',buttons={{{text='关闭'}}}}
    UI:show(dialog)
    UI:broadcastEvent(Event:new('SetRotationMode',Screen.DEVICE_ROTATED_CLOCKWISE))
    local detail_deadline=socket.gettime()+5
    while detail.screen_w~=Screen:getWidth() or detail.screen_h~=Screen:getHeight() do
        assert(socket.gettime()<detail_deadline,'detail did not reflow')
        UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
    end
    expect(plugin._book_detail_view==detail and UI:getTopmostVisibleWidget()==dialog)
    expect(detail._footer_actions[2]~=action and detail._footer_actions[2].callback==action.callback)
    expect(detail.selected.x==2 and detail.selected.y==focus_row and detail:getFocusItem().frame.invert)
    expect(detail._nav_scroll:getScrolledOffset().y==100)
    UI:close(dialog);UI:forceRePaint()
    local laid_out=detail._nav_scroll
    UI:broadcastEvent(Event:new('SetRotationMode',Screen.DEVICE_ROTATED_COUNTER_CLOCKWISE))
    for _index=1,5 do UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01) end
    expect(detail._nav_scroll==laid_out and detail._nav_scroll:getScrolledOffset().y==100)
    detail:onClose()
    local returned=assert(plugin.shelf_view)
    expect(not plugin._book_detail_view and returned~=view and returned:getFocusedBookId()==id
        and returned.screen_w==Screen:getWidth() and returned.screen_h==Screen:getHeight())
    report.phase='close_detail_rotation';view=external(Screen.DEVICE_ROTATED_UPRIGHT)
    view.on_page_changed(view.page_count);view=assert(plugin.shelf_view)
    local anchor=(view.page-1)*view.page_size+1
    for row_index,row in ipairs(view.layout) do
        for column_index,widget in ipairs(row) do
            if widget==view._navigation_buttons[1] then view:moveFocusTo(column_index,row_index,Focus.FORCED_FOCUS) end
        end
    end
    expect(not view:getFocusedBookId())
    detail=assert(plugin:showBookMenu({book_id=id,title=chosen.title,author=chosen.author,chapters={}}))
    local original_width=detail.screen_w
    UI:broadcastEvent(Event:new('SetRotationMode',Screen.DEVICE_ROTATED_CLOCKWISE))
    expect(detail._rotation_task)
    detail:onClose()
    for _index=1,5 do UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01) end
    returned=assert(plugin.shelf_view)
    expect(detail.screen_w==original_width and not detail._rotation_task and not plugin._book_detail_view)
    expect((returned.page-1)*returned.page_size+1<=anchor and returned.page*returned.page_size>=anchor)
    external(Screen.DEVICE_ROTATED_UPRIGHT)
    plugin:showHome();view=assert(plugin.shelf_view)
    focus_book(view,assert(view:getVisibleBooks()[2]))
    local popup_focus=assert(view:getFocusedBookId())
    plugin:showHomeQuickSettings()
    menu=assert(plugin._home_controls_menu);expect(UI:getTopmostVisibleWidget()==menu)
    report.phase='popup';UI:broadcastEvent(Event:new('SetRotationMode',Screen.DEVICE_ROTATED_CLOCKWISE))
    for _index=1,5 do UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01) end
    expect(plugin.shelf_view==view and not view._shelf_closed)
    menu:onCloseAllMenus()
    local deadline=socket.gettime()+5
    while plugin.shelf_view==view do
        assert(socket.gettime()<deadline,'rotation after popup close did not reflow')
        UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
    end
    expect(plugin.shelf_view.screen_w==Screen:getWidth() and not plugin._home_controls_menu
        and plugin.shelf_view:getFocusedBookId()==popup_focus)
    report.phase='search_keyboard'
    view=assert(plugin.shelf_view)
    local keyboard_setting=G_reader_settings:readSetting('virtual_keyboard_enabled')
    G_reader_settings:saveSetting('virtual_keyboard_enabled',true)
    plugin:showDiscoverySearch('合成旋转测试')
    local search=assert(view._shelf_popup)
    expect(search:isKeyboardVisible() and UI:getTopmostVisibleWidget()==search._input_widget.keyboard)
    UI:broadcastEvent(Event:new('SetRotationMode',Screen.DEVICE_ROTATED_UPRIGHT))
    for _index=1,5 do UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01) end
    expect(Screen:getRotationMode()==Screen.DEVICE_ROTATED_UPRIGHT and plugin.shelf_view==view)
    expect(search:getInputText()=='合成旋转测试' and view._shelf_popup==search)
    require('weread.ui.shelf_popup').close(view)
    G_reader_settings:saveSetting('virtual_keyboard_enabled',keyboard_setting)
    deadline=socket.gettime()+5
    while plugin.shelf_view==view do
        assert(socket.gettime()<deadline,'rotation after search keyboard closed did not reflow')
        UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
    end
    expect(not view._shelf_popup and plugin.shelf_view.screen_w==Screen:getWidth()
        and plugin.shelf_view.screen_h==Screen:getHeight() and plugin.shelf_view:getFocusedBookId()==popup_focus)
    report.phase='search_offline_notice'
    view=assert(plugin.shelf_view)
    plugin.isNetworkConnected=function() return false end
    G_reader_settings:saveSetting('virtual_keyboard_enabled',true)
    plugin:showDiscoverySearch('没有缓存的合成检索词')
    search=assert(view._shelf_popup)
    expect(search:isKeyboardVisible())
    UI:broadcastEvent(Event:new('SetRotationMode',Screen.DEVICE_ROTATED_CLOCKWISE))
    for _index=1,5 do UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01) end
    search.buttons[1][2].callback()
    wait_for_search()
    local notice=assert(UI:getTopmostVisibleWidget())
    expect(notice.text==tr('No saved books for this batch. Connect to Wi-Fi and refresh the list.'))
    for _index=1,5 do UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01) end
    expect(plugin.shelf_view._discovery_tab==view._discovery_tab
        and plugin.shelf_view:getFocusedBookId()==popup_focus and UI:getTopmostVisibleWidget()==notice)
    UI:close(notice)
    G_reader_settings:saveSetting('virtual_keyboard_enabled',keyboard_setting)
    deadline=socket.gettime()+5
    while plugin.shelf_view==view do
        assert(socket.gettime()<deadline,'rotation was lost after closing the offline search notice')
        UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
    end
    expect(plugin.shelf_view.screen_w==Screen:getWidth() and plugin.shelf_view.screen_h==Screen:getHeight()
        and plugin.shelf_view:getFocusedBookId()==popup_focus)
    report.phase='search_cached_after_rotation'
    local cached_query='已保存的合成检索词'
    local cache=require('weread.ui.discovery_cache')
    expect(cache.save(plugin,{account=plugin.library_db:accountKey(),kind='search',keyword=cached_query,
        source_kind='public',cursor=0,next_cursor=0,has_more=false,loaded_at=os.time(),
        books={{bookId='990994',title='合成缓存搜索结果',author='',cover='',category=''}}}))
    plugin:closeWeReadUI();plugin.discovery_state=nil;plugin:openBookstore()
    view=assert(plugin.shelf_view)
    expect(plugin.discovery_loading and not plugin.discovery_state and #view.books==0)
    plugin:showDiscoverySearch(cached_query)
    expect(not plugin.discovery_loading)
    search=assert(view._shelf_popup)
    UI:broadcastEvent(Event:new('SetRotationMode',Screen.DEVICE_ROTATED_UPRIGHT))
    for _index=1,5 do UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01) end
    local read_cache=cache.read
    cache.read=function(host,query,...)
        if query and query.keyword==cached_query then socket.sleep(.6) end
        return read_cache(host,query,...)
    end
    search.buttons[2][2].callback()
    deadline=socket.gettime()+5
    while plugin.shelf_view==view and plugin.discovery_loading do
        assert(socket.gettime()<deadline,'bookstore shell did not reflow after the keyboard closed')
        UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
    end
    expect(plugin.discovery_loading and plugin.shelf_view~=view and not plugin.discovery_state)
    wait_for_search()
    cache.read=read_cache
    local results=assert(plugin.shelf_view)
    expect(results~=view and view._shelf_closed and results._discovery_tab=='store')
    for _index=1,5 do UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01) end
    expect(plugin.shelf_view==results and results.books[1].bookId=='990994' and plugin.discovery_state.keyword==cached_query
        and plugin.discovery_state.cached and results.screen_w==Screen:getWidth()
        and results.screen_h==Screen:getHeight())
    report.phase='rapid';view=assert(plugin.shelf_view)
    UI:broadcastEvent(Event:new('SetRotationMode',Screen.DEVICE_ROTATED_UPSIDE_DOWN))
    UI:broadcastEvent(Event:new('SetRotationMode',Screen.DEVICE_ROTATED_COUNTER_CLOCKWISE))
    deadline=socket.gettime()+5
    while plugin.shelf_view==view do
        assert(socket.gettime()<deadline,'rapid rotations did not reflow')
        UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
    end
    expect(Screen:getRotationMode()==Screen.DEVICE_ROTATED_COUNTER_CLOCKWISE
        and plugin.shelf_view.screen_w==Screen:getWidth() and plugin.shelf_view.screen_h==Screen:getHeight())
    report.phase='close';UI:broadcastEvent(Event:new('SetRotationMode',Screen.DEVICE_ROTATED_UPRIGHT))
    plugin:closeWeReadUI()
    for _index=1,5 do UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01) end
    expect(plugin.shelf_view==nil)
    report.phase='shelf_page_jump'
    local large_shelf={}
    for index=1,1500 do
        large_shelf[index]={bookId=tostring(2000+index),title='合成书目'..index,readUpdateTime=1800000000-index}
    end
    shelf.view_mode='cover';shelf.paginated=true
    plugin.settings:set('shelf',shelf);plugin.settings:flush()
    expect(plugin.library_db:cacheShelf(large_shelf,{}))
    plugin:showBookshelf();view=assert(plugin.shelf_view)
    expect(view.page_count>100 and view.page==1)
    local function tick()
        UI:shiftScheduledTasksBy(-1e9);UI:setInputTimeout(0);UI:handleInput()
    end
    local function jump_dialog(current)
        local pager=assert(current._page_buttons)
        for row_index,row in ipairs(current.layout) do
            if row==pager then current:moveFocusTo(2,row_index,Focus.FORCED_FOCUS);break end
        end
        expect(current:getFocusItem()==pager[2])
        UI:forceRePaint();current:sendTapEventToFocusedWidget();tick()
        return assert(current._shelf_popup)
    end
    local pages,turns=view.page_count,0
    local on_page_changed=view.on_page_changed
    view.on_page_changed=function(page) turns=turns+1;on_page_changed(page) end
    jump_dialog(view).buttons[1][2].callback();tick()
    view=assert(plugin.shelf_view)
    local visible=view:getVisibleBooks()
    expect(turns==1 and view.page==pages and visible[#visible].bookId=='3500')
    jump_dialog(view).buttons[1][1].callback();tick()
    view=assert(plugin.shelf_view)
    expect(view.page==1 and view:getVisibleBooks()[1].bookId=='2001')
    jump_dialog(view).buttons[2][1].callback();tick()
    expect(plugin.shelf_view==view and not view._shelf_popup)
    plugin:closeWeReadUI()
    report.result='PASS';report.phase='complete'
end)
if not ok then report.reason=tostring(reason):gsub('[\r\n]',' '):sub(1,160) end
print('\nWEREAD_HOME_ROTATION_RESULT='..json.encode(report))
os.exit(ok and 0 or 1)
