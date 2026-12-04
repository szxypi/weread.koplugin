-- Real KOReader runtime, widgets, font rasterizer, SQLite and plugin init.
-- Use a fresh isolated KO_HOME. No real account or WeRead network requests.
require("setupkoenv")
local home = assert(os.getenv("KO_HOME"))
local evidence = assert(os.getenv("WEREAD_EVIDENCE"))
local source = assert(os.getenv("WEREAD_SOURCE"))
G_defaults = require("luadefaults"):open()
G_reader_settings = require("luasettings"):open(home .. "/settings.reader.lua")
G_reader_settings:saveSetting("language", "zh_CN")
G_reader_settings:saveSetting("color_rendering", false)
require("gettext").changeLang("zh_CN")
package.path = source .. "/?.lua;" .. source .. "/?/init.lua;" .. package.path
local Device = require("device")
require("document/canvascontext"):init(Device)
local UIManager = require("ui/uimanager")
local Screen = Device.screen
local Event, Key = require("ui/event"), require("device/key")
local function page_key(name)
    UIManager:sendEvent(Event:new("KeyPress", Key:new(name, {})))
end
assert(require("weread.lib.mock_environment").save{ enabled = true, host = "127.0.0.1", port = assert(tonumber(os.getenv("WEREAD_MOCK_PORT"))) })
local Plugin = dofile(source .. "/main.lua")
local registered = false
local plugin = Plugin:new{ ui = { menu = {
    registerToMainMenu = function() registered = true end,
} } }
assert(registered, "plugin init did not register its menu")
local require_login = plugin.requireLogin
-- Exercise the real HTTP transport against the local synthetic server.
local Data = require("weread.lib.discovery_data")
local first = Data.page("recommend", plugin.client:gateway("/book/recommend", { count = 20, maxIdx = 0 }), 0)
assert(#first.books == 20 and first.has_more)
local second = Data.page("recommend", plugin.client:gateway("/book/recommend", {
    count = 20, maxIdx = first.next_cursor,
}), first.next_cursor)
assert(#second.books == 6 and not second.has_more)
local search = Data.page("search", plugin.client:gateway("/store/search", { keyword = "合成读物", count = 20 }), 0)
assert(#search.books == 20)
local response = plugin.client:get_shelf()
local bounded, limit_error = pcall(plugin.client.get_binary, plugin.client,
    "https://weread.qq.com/mock/cover.png", {
        skip_cookie = true, persist_response_cookies = false, sensitive = true, max_bytes = 16,
    })
assert(not bounded and limit_error == "binary response exceeds size limit",
    "real HTTP cover overflow was not rejected by the receiving sink")
local cover = plugin.client:get_binary("https://weread.qq.com/mock/cover.png", {
    skip_cookie = true, max_bytes = plugin:getShelfCoverCache().MAX_IMAGE_BYTES,
})
assert(plugin:getShelfCoverCache():store(response.books[1], cover))
local popup_fixtures=assert(debug.getinfo(1,'S').source:match('^@(.*/)'))
dofile(popup_fixtures..'shelf_popup_background_case.lua')(plugin,response,cover,evidence)
local function paint(name)
    UIManager:forceRePaint()
    Screen:shot(evidence .. "/" .. name .. ".png")
    assert(plugin.shelf_view and plugin.shelf_view[1][1]:getSize().h == Screen:getHeight())
    if plugin.shelf_view.cover_mode then
        for _i,cell in ipairs(plugin.shelf_view._item_rows) do
            local title=assert(cell._title_widget)
            assert(title.lines_per_page==2,'cover title did not reserve two native text lines')
            assert(title.dimen.y>=cell.dimen.y and title.dimen.y+title:getSize().h<=cell.dimen.y+cell.dimen.h,
                'cover title escaped its card slot')
            assert(title.dimen.x>=cell.dimen.x and title.dimen.x+title:getSize().w<=cell.dimen.x+cell.dimen.w,
                'cover title escaped its column')
            if #title.vertical_string_list>2 then assert(title.line_with_ellipsis==2,'long title lost its second-line ellipsis') end
            if cell._store_details then for index,line in ipairs(cell._store_details) do
                local frame=cell._store_detail_frames[index]
                assert(frame.dimen.x>=cell.dimen.x and frame.dimen.x+frame.dimen.w<=cell.dimen.x+cell.dimen.w
                    and frame.dimen.y>=title.dimen.y+title:getSize().h
                    and frame.dimen.y+frame.dimen.h<=cell.dimen.y+cell.dimen.h
                    and line:getSize().w<=frame.dimen.w and line:getSize().h<=frame.dimen.h,
                    ('store metadata geometry cell=%s,%s,%s,%s title=%s,%s frame=%s,%s,%s,%s line=%s,%s'):format(
                        cell.dimen.x,cell.dimen.y,cell.dimen.w,cell.dimen.h,title.dimen.y,title:getSize().h,
                        frame.dimen.x,frame.dimen.y,frame.dimen.w,frame.dimen.h,line:getSize().w,line:getSize().h))
            end end
        end
        local cell=plugin.shelf_view._item_rows[1]
        if cell then
            local callback,tapped=cell.callback,false
            cell.callback=function() tapped=true end
            local rect=cell._title_widget.dimen
            cell:handleEvent(require('ui/event'):new('Gesture',{ges='tap',pos=require('ui/geometry'):new{
                x=rect.x+math.floor(rect.w/2),y=rect.y+math.floor(rect.h/2)}}))
            cell.callback=callback
            assert(tapped,'tapping a native title no longer selects its cover')
        end
    end
end
local function flush_tasks()
    -- Native LibraryView buttons defer their callbacks, which then schedule HTTP.
    for _i = 1, 3 do
        UIManager:shiftScheduledTasksBy(-1e9)
        UIManager:setInputTimeout(0)
        UIManager:handleInput()
    end
    local socket=require("socket")
    local deadline=socket.gettime()+15
    while plugin.discovery_loading or plugin.statistics_request or plugin._saved_shelf_open do
        assert(socket.gettime()<deadline,"discovery worker deadline")
        UIManager:shiftScheduledTasksBy(-1e9)
        UIManager:setInputTimeout(0)
        UIManager:handleInput()
        socket.sleep(0.01)
    end
end
local function held_book(action)
    UIManager:forceRePaint()
    local owner=assert(plugin.shelf_view)
    local cell=assert(owner._item_rows[1])
    local rect=cell.dimen
    local event=require('ui/event')
    local pos=require('ui/geometry'):new{x=rect.x+math.floor(rect.w/2),y=rect.y+math.floor(rect.h/2)}
    assert(cell:handleEvent(event:new('Gesture',{ges='hold',pos=pos})), 'book hold was not handled')
    local dialog=assert(owner._shelf_popup, 'book hold did not open a native menu')
    assert(cell:handleEvent(event:new('Gesture',{ges='hold_release',pos=pos})), 'book hold release was not handled')
    local button
    for _,row in ipairs(dialog.buttons) do for _,item in ipairs(row) do
        if item.text==require('weread.lib.plugin_util').tr(action) then button=item end
    end end
    assert(button, 'book menu missing '..action)
    button.callback();flush_tasks()
    return owner
end
local function check_book_menu_key()
    if not Device:hasDPad() then return end
    local view = assert(plugin.shelf_view)
    view:moveFocusTo(1, 1)
    page_key('Menu')
    assert(plugin.shelf_view == view and not view._shelf_popup, 'Menu acted on a non-book control')
    for _ = 1, #view.layout do
        if view:getFocusedBookId() then break end
        page_key('Down')
    end
    local book = assert(view:getFocusItem().book, 'direction keys could not reach a book')
    UIManager:forceRePaint()
    page_key('Menu')
    local dialog = assert(view._shelf_popup, 'Menu did not open actions for the focused book')
    assert(dialog.title == book.title, 'Menu acted on the wrong book')
    page_key('Back')
    assert(plugin.shelf_view == view and not view._shelf_popup and view:getFocusItem().book == book,
        'Back did not return to the selected book')

    local cell = view:getFocusItem()
    local select, opened = cell.callback, false
    cell.callback = function() opened = true end
    page_key('Press')
    cell.callback = select
    assert(opened and not view._shelf_popup, 'center key did not select the same book after closing its menu')
end
local function press(view, label)
    for _, button in ipairs(view._action_buttons) do
        if button.text == require("weread.lib.plugin_util").tr(label) then
            button.callback()
            return
        end
    end
    error("missing button: " .. label)
end
local function batch_edge(last)
    local view=assert(plugin.shelf_view)
    local edge=last and view.page_count or 1
    if view.page~=edge then view.on_page_changed(edge);flush_tasks() end
    assert(plugin.shelf_view.page==edge)
    return plugin.shelf_view
end
local function swipe_page(direction)
    UIManager:forceRePaint()
    local rect=assert(plugin.shelf_view.scroll.dimen)
    UIManager:sendEvent(Event:new('Gesture',{ges='swipe',direction=direction,
        pos=require('ui/geometry'):new{x=rect.x+math.floor(rect.w/2),y=rect.y+math.floor(rect.h/2)}}))
    flush_tasks()
end
-- Keep the real scheduled controller/HTTP path and invoke native button callbacks.
plugin.isNetworkOnline = function() return true end
plugin.isNetworkConnected = function() return false end
-- The first native store entry must show public books without logging in.
local initial_account=plugin.settings:get('account',{})
plugin.settings:set('account',{});plugin.settings:flush()
assert(not plugin.library_db:accountKey())
plugin.isNetworkConnected=function() return true end
plugin.requireLogin=function() error('initial public chart requested login') end
plugin:showHome()
local home_store
for _,button in ipairs(plugin.shelf_view._action_buttons) do
    if button.text==require('weread.lib.plugin_util').tr('Bookstore') then home_store=button end
end
assert(home_store and home_store:onHoldSelectButton(), 'home bookstore hold unavailable')
assert(home_store:onHoldReleaseSelectButton(), 'home bookstore hold release was not consumed')
flush_tasks()
local search_menu=assert(plugin._home_controls_menu, 'home search menu did not open')
local shelf_search
for _,item in ipairs(search_menu.item_table) do
    if item.text==require('weread.lib.plugin_util').tr('Search shelf') then shelf_search=item end
end
assert(shelf_search, 'home search menu omitted shelf search')
search_menu:onMenuSelect(shelf_search)
local input=assert(plugin.shelf_view._shelf_popup, 'home shelf search input did not open')
input:setInputText('synthetic query')
input.buttons[1][2].callback()
assert(plugin.shelf_search_keyword=='synthetic query' and plugin.shelf_view_mode=='books',
    'home shelf search did not filter the shelf')
plugin:showHome()
local store_button
for _,button in ipairs(plugin.shelf_view._navigation_buttons) do
    if button.text==require('weread.lib.plugin_util').tr('Bookstore') then store_button=button end
end
assert(store_button)
plugin.isNetworkOnline=function() error('public chart performed a synchronous Internet check') end
store_button.callback();flush_tasks()
assert(plugin.discovery_state and plugin.discovery_state.kind=='category'
    and plugin.discovery_state.category_id=='rising' and plugin.discovery_state.rank
    and plugin.discovery_state.category_title==require('weread.lib.plugin_util').tr('Rising · Published')
    and #plugin.discovery_state.books==20 and not plugin.discovery_state.account,
    'initial native store did not display the guest public chart')
paint('store-initial-public-chart')
local store_cell=assert(plugin.shelf_view._item_rows[1])
assert(store_cell._store_details and store_cell._store_details[1].text:find('8.6',1,true)
    and store_cell._store_details[1].text:find('测试作者',1,true)
    and not store_cell._store_details[1]:isTruncated()
    and store_cell._store_details[2].text=='合成推荐理由',
    'store cover omitted public rating, author or recommendation reason')
local original_read=plugin.startBookReading
local opened
plugin.startBookReading=function(_self,book) opened=book end
local store_owner=held_book('Read now')
assert(opened==store_owner.books[1] and not store_owner._shelf_popup, 'store hold did not read the selected book')
plugin.startBookReading=original_read
local last_chart_page=batch_edge(true)
local next_footer=assert(last_chart_page._page_buttons[3])
assert(next_footer.enabled,'bookstore footer did not enable next at a batch edge')
next_footer.callback();flush_tasks()
assert(plugin.discovery_state.cursor==20 and #plugin.discovery_state.books==6 and plugin.shelf_view.page==1,
    'footer did not turn to the first page of the next batch')
local next_batch_view=plugin.shelf_view
next_footer.callback();flush_tasks()
assert(plugin.shelf_view==next_batch_view,'old footer changed the current batch')
press(plugin.shelf_view,'Browse books');flush_tasks()
assert(plugin._discovery_menu):onCloseAllMenus()
plugin:closeWeReadUI();plugin.discovery_state=nil
plugin.isNetworkConnected=function() return false end
plugin:openBookstore();flush_tasks()
assert(plugin.discovery_state and plugin.discovery_state.cached and plugin.discovery_state.category_id=='rising'
    and plugin.discovery_state.cursor==20,'offline store did not restore the initial chart')
UIManager:forceRePaint()
store_cell=assert(plugin.shelf_view._item_rows[1])
assert(store_cell._store_details[1].text:find('8.6',1,true)
    and store_cell._store_details[2].text=='合成推荐理由','offline store lost its cover details')
check_book_menu_key()
plugin:closeWeReadUI();plugin.discovery_state=nil
local category_cache=require('weread.lib.public_discovery_cache'):new(plugin.settings,plugin.client)
local guest_position=assert(category_cache:read())
local rank_query={kind='category',category_id='rising',category_title='合成飙升榜',rank=true}
local guest_first,guest_next=assert(category_cache:read(rank_query,0)),assert(category_cache:read(rank_query,20))
plugin.settings:set('account',initial_account);plugin.settings:flush()
local personal_cache=require('weread.lib.discovery_cache'):new(plugin.library_db,plugin.client)
assert(not personal_cache:read(rank_query,0),'fixture already has a signed-in rank snapshot')
local normal_request=plugin.client.request
plugin.client.request=function() error('signed-in offline rank sent HTTP',0) end
plugin:showBookstore();flush_tasks()
assert(not plugin.discovery_state or not plugin.discovery_state._shared_public_category,
    'opening the bookstore restored a guest category without choosing it')
press(plugin.shelf_view,'Browse books');flush_tasks()
local ranks=assert(plugin._discovery_menu)
ranks:onMenuSelect(ranks.item_table[1]);ranks:onMenuSelect(ranks.item_table[1]);flush_tasks()
local function verify_public_batch(expected)
    local current=assert(plugin.discovery_state)
    assert(current._shared_public_category and current.account==plugin.library_db:accountKey()
        and current.cached and current.category_id==rank_query.category_id and current.rank
        and current.cursor==expected.cursor and #current.books==#expected.books,
        'signed-in user could not browse the selected guest rank offline')
    for index,book in ipairs(current.books) do assert(book.bookId==expected.books[index].bookId) end
end
verify_public_batch(guest_first)
batch_edge(true);swipe_page('west')
verify_public_batch(guest_next)
assert(plugin.shelf_view.page==1,'offline forward swipe did not enter the first page')
paint('store-signed-in-public-chart')
swipe_page('east')
verify_public_batch(guest_first)
assert(plugin.shelf_view.page==plugin.shelf_view.page_count,'offline back swipe did not enter the last page')
plugin:closeWeReadUI();plugin.discovery_state=nil
plugin.client.request=normal_request
local after_guest=assert(category_cache:read())
local prior,after=guest_position._browse_position or {},after_guest._browse_position or {}
assert(after_guest.cursor==guest_position.cursor and prior.anchor==after.anchor and prior.focus==after.focus
    and not personal_cache:read(rank_query,0),'signed-in offline browse wrote another user position or an owned snapshot')
print('PASS: guest public rank reselected after login, offline next/back, independent saved positions')
plugin.isNetworkOnline=function() return true end
plugin.isNetworkConnected=function() return true end
plugin.requireLogin=require_login
plugin:showBookMenu(response.books[1])
UIManager:forceRePaint()
Screen:shot(evidence .. "/detail-similar-action.png")
local detail = plugin._book_detail_view
dofile(popup_fixtures..'read_later_actions_case.lua')(plugin,nil,detail,'detail',response.books[1])
press(detail, "Similar books")
flush_tasks()
assert(plugin.discovery_state.kind == "similar" and #plugin.discovery_state.books == 20
    and plugin.discovery_state.book_id == response.books[1].bookId and plugin._book_detail_view == nil)
dofile(popup_fixtures..'read_later_actions_case.lua')(plugin,held_book,nil,'bookstore')
local session = plugin.discovery_state.session_id
paint("store-similar")
press(plugin.shelf_view, "Next batch")
flush_tasks()
assert(#plugin.discovery_state.books == 5 and not plugin.discovery_state.has_more
    and plugin.discovery_state.cursor == 20 and plugin.discovery_state.session_id == session)
paint("store-similar-last")
press(plugin.shelf_view, "Previous batch")
flush_tasks()
assert(#plugin.discovery_state.books == 20 and plugin.discovery_state.cursor == 0
    and #plugin.discovery_state.history == 0 and plugin.discovery_state.session_id == session)
-- A pending request must not reopen a manually closed detail page.
plugin:showBookMenu(response.books[2])
press(plugin._book_detail_view, "Similar books")
plugin._book_detail_view:onClose()
flush_tasks()
assert(plugin.discovery_state.book_id == response.books[1].bookId and not plugin.discovery_loading)
-- Related results opened from a search should return to its previous page.
plugin:loadDiscoveryBatch('search','合成读物',0)
flush_tasks()
local previous_results=assert(plugin.discovery_state)
assert(previous_results.kind=='search' and plugin.shelf_view.page_count>1)
plugin.shelf_view.on_page_changed(2);flush_tasks()
local results_view=assert(plugin.shelf_view)
local related_seed=assert(results_view:getVisibleBooks()[1])
for y,row in ipairs(results_view.layout) do
    if row[1].book==related_seed then
        results_view:moveFocusTo(1,y,require('ui/widget/focusmanager').FORCED_FOCUS)
        break
    end
end
for _,offline in ipairs({false,true}) do
    plugin.isNetworkConnected=function() return not offline end
    plugin:showBookMenu(related_seed)
    press(plugin._book_detail_view,'Similar books');flush_tasks()
    assert(plugin.discovery_state.kind=='similar' and not plugin._book_detail_view)
    if not offline then press(plugin.shelf_view,'Next batch');flush_tasks() end
    if offline and Device:hasKeys() then page_key(assert(Device.input.group.Back[1]))
    else plugin.shelf_view._header_buttons[1].callback() end
    flush_tasks()
    assert(plugin.discovery_state==previous_results and plugin.shelf_view and plugin.shelf_view.page==2
        and plugin.shelf_view:getFocusedBookId()==related_seed.bookId,
        'back from related books did not restore the search, page and focus')
end
do
    local key=plugin.settings:get('api_key')
    local authorization=plugin.native_authorization
    local show_menu=authorization.showMenu
    authorization.showMenu=function() error('saved similar books requested authorization') end
    plugin.isNetworkConnected=function() return true end
    plugin.settings:set('api_key','');plugin.settings:flush()
    local selected,reason=require('weread.lib.discovery_source').capture(plugin.settings)
    assert(not selected and reason=='native_required','the fixture still has bookstore access')
    plugin:showBookMenu(related_seed)
    press(plugin._book_detail_view,'Similar books');flush_tasks()
    assert(plugin.discovery_state.kind=='similar' and plugin.discovery_state.cached
        and not plugin.discovery_state.session_id and not plugin._book_detail_view,
        'saved similar books did not open while connected without authorization')
    press(plugin.shelf_view,'Next batch');flush_tasks()
    assert(plugin.discovery_state.cached and plugin.discovery_state.cursor==20)
    plugin.shelf_view._header_buttons[1].callback();flush_tasks()
    assert(plugin.discovery_state==previous_results and plugin.shelf_view.page==2)
    authorization.showMenu=show_menu
    plugin.settings:set('api_key',key);plugin.settings:flush()
end
plugin:closeWeReadUI()
local restored_results=assert(require('weread.ui.discovery_cache').read(plugin))
assert(restored_results.kind=='search' and restored_results.cursor==previous_results.cursor
    and restored_results._browse_position.focus==related_seed.bookId,
    'closing after returning left the related list as the last saved position')
plugin.isNetworkConnected=function() return true end
plugin:showBookstore()
do
    local store = plugin.discovery_state
    local connected = plugin.isNetworkConnected
    local db = plugin.library_db
    local saved_books, saved_groups = db:getShelfSnapshot()
    local saved_group_key, saved_multi_groups = plugin.shelf_group_key, plugin.shelf_multi_groups
    local function open_related(book, online)
        plugin.isNetworkConnected = function() return online end
        plugin:showBookMenu(book)
        press(plugin._book_detail_view, 'Similar books');flush_tasks()
        assert(plugin.discovery_state.kind == 'similar' and not plugin._book_detail_view)
    end
    local function cancel_pending_return(open_search)
        local view,state=plugin.shelf_view,plugin.discovery_state
        local page,focus=view.page,view:getFocusedBookId()
        local inspect=db.getShelfSnapshot
        local socket,ffi=require('socket'),require('ffi')
        local parent=tonumber(ffi.C.getpid())
        function db:getShelfSnapshot(...)
            assert(tonumber(ffi.C.getpid())~=parent,'return read the shelf on the UI thread')
            socket.sleep(.8)
            return inspect(self,...)
        end
        assert(view:onClose())
        local job=assert(plugin._saved_shelf_open,'return did not start an offline shelf reader')
        assert(job.worker.job.pid~=parent and plugin.shelf_view==view and plugin.discovery_state==state)
        local heartbeat=false
        UIManager:nextTick(function() heartbeat=true end)
        local deadline=socket.gettime()+6
        while not heartbeat or not job.busy do
            assert(socket.gettime()<deadline,'the return blocked events or skipped its cancel prompt')
            UIManager:setInputTimeout(0);UIManager:handleInput();socket.sleep(.01)
        end
        if open_search then
            plugin:showDiscoverySearch()
            assert(view._shelf_popup,'a new search could not interrupt the return')
            require('weread.ui.shelf_popup').close(view)
        else
            job.busy:onTapClose()
        end
        assert(not plugin._saved_shelf_open and not job.worker.job and plugin.shelf_view==view
            and plugin.discovery_state==state and view.page==page and view:getFocusedBookId()==focus,
            'cancelled return lost the related view, history, or focus')
        db.getShelfSnapshot=inspect
    end

    plugin:showHome();flush_tasks()
    if plugin.shelf_view.page_count > 1 then plugin.shelf_view.on_page_changed(2);flush_tasks() end
    local home_view = plugin.shelf_view
    local home_page = home_view.page
    local home_seed = assert(home_view:getVisibleBooks()[1])
    for y, row in ipairs(home_view.layout) do
        if row[1].book == home_seed then
            home_view:moveFocusTo(1,y,require('ui/widget/focusmanager').FORCED_FOCUS);break
        end
    end
    for _, online in ipairs({true,false}) do
        open_related(home_seed, online)
        if not online then cancel_pending_return() end
        plugin.shelf_view._header_buttons[1].callback();flush_tasks()
        home_view = assert(plugin.shelf_view, 'return from related books closed the home page')
        assert(home_view._discovery_tab == 'home' and home_view.page == home_page
            and home_view:getFocusedBookId() == home_seed.bookId and plugin.discovery_state == store,
            'return from related books lost the home page, focus, or independent bookstore results')
    end

    local prefs = plugin.settings:get('shelf')
    local old_mode, old_paged, old_sort = prefs.view_mode, prefs.paginated, prefs.sort_order
    prefs.view_mode, prefs.paginated, prefs.sort_order = 'list', false, 'default'
    plugin.settings:set('shelf', prefs)
    local group = {archiveId='71',name='合成返回组',bookIds={}}
    for _, book in ipairs(saved_books) do group.bookIds[#group.bookIds + 1] = book.bookId end
    assert(db:cacheShelf(saved_books,{group}))
    plugin:applyShelfSnapshot(saved_books,{group})
    plugin.shelf_group_key, plugin.shelf_multi_groups = 'archive:71', {}
    plugin:showShelfView('books','合成读物')
    local shelf = plugin.shelf_view
    UIManager:forceRePaint()
    shelf.scroll:_scrollBy(0, shelf._item_rows[1]:getSize().h + 5);UIManager:forceRePaint()
    local shelf_seed = assert(shelf:getVisibleBooks()[1])
    local offset = shelf:getScrollOffset().y
    assert(offset > 0 and shelf_seed.bookId ~= shelf.books[1].bookId)
    open_related(shelf_seed, true)
    local new_book = {bookId='998800',title='合成读物 插入'}
    local updated = {new_book}
    for _, book in ipairs(saved_books) do updated[#updated + 1] = book end
    table.insert(group.bookIds,1,new_book.bookId)
    assert(db:cacheShelf(updated,{group}))
    plugin.shelf_group_key = nil
    plugin.isNetworkConnected = function() return false end
    cancel_pending_return(true)
    plugin.shelf_view._header_buttons[1].callback();flush_tasks()
    shelf = assert(plugin.shelf_view)
    assert(shelf.group_key == 'archive:71' and shelf.keyword == '合成读物' and not shelf.paged
        and shelf.books[1].bookId == new_book.bookId and shelf:getVisibleBooks()[1].bookId == shelf_seed.bookId
        and shelf:getScrollOffset().y > offset and plugin.discovery_state == store,
        'return from related books lost the group, query, or visible anchor after a shelf update')
    plugin:closeWeReadUI()
    prefs.view_mode, prefs.paginated, prefs.sort_order = old_mode, old_paged, old_sort
    plugin.settings:set('shelf',prefs)
    plugin.shelf_group_key, plugin.shelf_multi_groups = saved_group_key, saved_multi_groups
    assert(db:cacheShelf(saved_books,saved_groups));plugin:applyShelfSnapshot(saved_books,saved_groups)
    plugin.isNetworkConnected = connected
    plugin:showBookstore()
end
do
    local Downloads = require('weread.ui.download_library')
    local tr = require('weread.lib.plugin_util').tr
    local settings, store = plugin.settings, plugin.discovery_state
    local original, records = settings:get('books'), settings:get('books')
    local account = plugin.library_db:accountKey()
    for index=1,18 do
        local book=assert(response.books[index+1])
        local id=book.bookId
        local dir=settings.cache_dir..'/download-navigation-'..id
        assert(require('util').makePath(dir))
        local path=dir..'/synthetic-download.txt'
        local file=assert(io.open(path,'wb'))
        assert(file:write('Synthetic download for the navigation test.'));assert(file:close())
        records[id]={book_id=id,title=book.title,author=book.author,
            cached_full_book=path,_library_account_key=account}
    end
    settings:set('books',records);settings:flush()
    Downloads.show(plugin)
    local socket=require('socket')
    local deadline=socket.gettime()+15
    while plugin._download_library_job do
        assert(socket.gettime()<deadline,'download library worker deadline')
        flush_tasks();socket.sleep(.01)
    end
    local view=assert(plugin.shelf_view)
    assert(view._discovery_tab=='downloads' and view.page_count>=2)
    view.on_settings()
    local filter=assert(view._shelf_popup)
    for _,buttons in ipairs(filter.buttons) do
        if buttons[1].text==tr('Standard downloads') then buttons[1].callback();break end
    end
    flush_tasks()
    view=plugin.shelf_view
    view.on_search()
    local search_downloads=assert(view._shelf_popup)
    search_downloads:setInputText('合成读物')
    search_downloads.buttons[1][2].callback();flush_tasks()
    view=plugin.shelf_view
    assert(#view.books==18 and view.title:find(tr('Standard downloads'),1,true)
        and view.title:find('合成读物',1,true))
    view.on_page_changed(2);flush_tasks()
    view=plugin.shelf_view
    assert(view.page==2)
    local seed=assert(view:getVisibleBooks()[1])
    for y, row in ipairs(view.layout) do
        if row[1].book==seed then
            view:moveFocusTo(1,y,require('ui/widget/focusmanager').FORCED_FOCUS);break
        end
    end
    local title=view.title
    local connected=plugin.isNetworkConnected
    for _,online in ipairs({true,false}) do
        plugin.isNetworkConnected=function() return online end
        view.on_select(seed)
        assert(plugin._book_detail_view,'downloaded book did not open its details')
        press(plugin._book_detail_view,'Similar books');flush_tasks()
        assert(plugin.discovery_state.kind=='similar' and plugin.discovery_state.book_id==seed.bookId
            and not plugin._book_detail_view, 'related results did not open for the downloaded book')
        if online then press(plugin.shelf_view,'Next batch');flush_tasks() end
        plugin.shelf_view._header_buttons[1].callback();flush_tasks()
        view=assert(plugin.shelf_view,'return from related books closed the downloaded list')
        assert(view._discovery_tab=='downloads' and not plugin._download_library_job and view.title==title and #view.books==18
            and view.page==2 and view:getFocusedBookId()==seed.bookId and plugin.discovery_state==store,
            'return from related books lost the download filter, search, page, focus, or bookstore results')
    end
    dofile(popup_fixtures..'download_search_smoke.lua')(plugin,records[seed.bookId].cached_full_book,evidence)
    dofile(popup_fixtures..'download_plan_sizes_smoke.lua')(plugin,evidence)
    plugin:closeWeReadUI()
    Downloads.clearBrowsePosition()
    plugin.isNetworkConnected=connected
    settings:set('books',original);settings:flush()
    plugin:showBookstore()
    print('PASS: downloaded book details -> similar books -> original filter, search, page and focus (online and offline)')
end
-- Public category browsing must also work without a configured login.
plugin.requireLogin = function() error("public bookstore requested login") end
press(plugin.shelf_view, "Browse books")
flush_tasks()
local picker = assert(plugin._discovery_menu)
UIManager:forceRePaint()
Screen:shot(evidence .. "/store-categories.png")
picker:onMenuSelect(picker.item_table[1]) -- rankings
picker:onMenuSelect(picker.item_table[1]) -- rising
flush_tasks()
assert(plugin.discovery_state.kind == "category" and plugin.discovery_state.rank
    and plugin.discovery_state.category_id == "rising" and #plugin.discovery_state.books == 20)
paint("store-rankings")
press(plugin.shelf_view, "Next batch")
flush_tasks()
assert(plugin.discovery_state.cursor == 20 and #plugin.discovery_state.books == 6
    and not plugin.discovery_state.has_more and plugin.discovery_state.history[1] == 0)
press(plugin.shelf_view, "Previous batch")
flush_tasks()
assert(plugin.discovery_state.cursor == 0 and #plugin.discovery_state.history == 0)
local function mock_request(path,data)
    local body=data and plugin.client:json_encode(data)
    local endpoint=plugin.settings.mock_endpoint
    local ltn12=require('ltn12')
    local response_body={}
    local _,code=require('socket.http').request{url=endpoint..path,proxy=endpoint,method=body and 'POST' or 'GET',
        source=body and ltn12.source.string(body),sink=ltn12.sink.table(response_body),
        headers=body and {['content-type']='application/json',['content-length']=#body} or {}}
    assert(code==200)
    return plugin.client:json_decode(table.concat(response_body))
end
local function delay_request(path,delay,status)
    mock_request('/__control',{match=path,times=status and 1 or 0,status=status or 503,delay=delay})
end
local function fail_rank_request() delay_request('/web/bookListInCategory/rising',0.3,503) end
do
    local Cache=require('weread.ui.discovery_cache')
    local visible=assert(plugin.discovery_state)
    local replacement=assert(Cache.read(plugin,visible,0))
    local replacement_next=assert(Cache.read(plugin,visible,visible.next_cursor))
    replacement.cached=nil
    replacement.source_revision,replacement_next.source_revision=visible.source_revision,visible.source_revision
    plugin.shelf_view.on_page_changed(2);flush_tasks()
    local view=assert(plugin.shelf_view)
    local focus=view:getFocusedBookId()
    fail_rank_request()
    plugin:loadDiscoveryBatch('category',nil,visible.next_cursor,false,false,visible)
    assert(plugin.discovery_loading,'online rank continuation was not dispatched')
    assert(Cache.save(plugin,replacement) and Cache.save(plugin,replacement_next,replacement,true))
    flush_tasks()
    assert(not plugin.discovery_loading and plugin.discovery_state==visible and plugin.shelf_view==view
        and view.page==2 and view:getFocusedBookId()==focus,'failed continuation used a replacement cache')
end
press(plugin.shelf_view, "Browse books")
flush_tasks()
picker = assert(plugin._discovery_menu)
picker:onMenuSelect(picker.item_table[2]) -- categories
picker:onMenuSelect(picker.item_table[1]) -- literature
UIManager:forceRePaint()
Screen:shot(evidence .. "/store-subcategories.png")
picker:onMenuSelect(picker.item_table[2]) -- fiction, after All in literature
flush_tasks()
assert(plugin.discovery_state.category_id == "100001" and not plugin.discovery_state.rank
    and #plugin.discovery_state.books == 15 and #plugin.discovery_state.history == 0)
paint("store-subcategory-books")
do
    fail_rank_request()
    local online=plugin.isNetworkOnline
    plugin.isNetworkOnline=function() error('bookstore request performed a synchronous Internet check') end
    plugin:loadDiscoveryBatch('category',nil,0,false,false,{category_id='rising',category_title='Rising',rank=true})
    assert(plugin.discovery_state.category_id=='100001' and plugin.discovery_loading,
        'request replaced the current list before the background response')
    flush_tasks()
    plugin.isNetworkOnline=online
    assert(plugin.discovery_state.cached and plugin.discovery_state.category_id=='rising' and plugin.discovery_state.cursor==0
        and #plugin.discovery_state.books==20 and not plugin.discovery_state.session_id,
        'failed category request did not open its own saved batch')
    paint('store-rankings-cached-after-failure')
end
do
    local socket=require('socket')
    local function wait_for(condition,message)
        local deadline=socket.gettime()+3
        while not condition() do
            UIManager:shiftScheduledTasksBy(-1e9);UIManager:setInputTimeout(0);UIManager:handleInput()
            assert(socket.gettime()<deadline,message)
            socket.sleep(.01)
        end
    end
    local connected=plugin.isNetworkConnected
    local function interrupt(worker,path,fallback_path)
        local function active()
            for url in pairs(mock_request('/__state').active_requests) do
                if url:find(path,1,true) or (fallback_path and url:find(fallback_path,1,true)) then return true end
            end
            return false
        end
        wait_for(function() return worker() and active() end,'stalled request did not reach synthetic HTTP')
        plugin.isNetworkConnected=function() return false end
        plugin:onNetworkDisconnected()
        assert(not worker() and not plugin.busy_message,'disconnect left HTTP or its busy dialog active')
        flush_tasks()
        wait_for(function() return not active() end,'stalled test response did not complete')
        plugin.isNetworkConnected=connected
        delay_request('',0)
    end
    local state=plugin.discovery_state
    plugin:loadDiscoveryBatch('category',nil,0,false,true,state);flush_tasks()
    press(plugin.shelf_view,'Next batch');flush_tasks()
    press(plugin.shelf_view,'Previous batch');flush_tasks()
    state=plugin.discovery_state
    local view=assert(plugin.shelf_view)
    view.on_page_changed(2);flush_tasks()
    view=assert(plugin.shelf_view)
    local focus=view:getFocusedBookId()
    local worker=function() return plugin.discovery_worker and plugin.discovery_worker.job end
    local rank_path='/web/bookListInCategory/rising'
    delay_request(rank_path,.8)
    view.on_refresh();interrupt(worker,rank_path)
    assert(plugin.shelf_view==view and plugin.discovery_state==state and view.page==2
        and view:getFocusedBookId()==focus,'disconnect lost book list page or focus')
    delay_request(rank_path,.8)
    press(view,'Next batch');interrupt(worker,rank_path)
    assert(plugin.discovery_state.cached and plugin.discovery_state.cursor==20
        and plugin.discovery_state._cache_view.generation==state._cache_generation
        and not plugin.discovery_loading,'disconnect did not restore the saved next batch')

    plugin.requireLogin=require_login
    local shelf_worker=function() return plugin.shelf_refresh_worker and plugin.shelf_refresh_worker.job end
    for _,open in ipairs({
        function() plugin:showBookshelf(false) end,
        function() plugin:showHome() end,
    }) do
        open();flush_tasks()
        view=assert(plugin.shelf_view)
        local tab,mode,position=view._discovery_tab,view.mode,view:getBrowsePosition()
        local focused=view:getFocusedBookId()
        delay_request('/shelf/sync',.8)
        view.on_refresh();interrupt(shelf_worker,'/shelf/sync','/api/agent/gateway')
        -- A completed progress update can rebuild the same page while refresh is in flight.
        view=assert(plugin.shelf_view)
        local restored=view:getBrowsePosition()
        assert(not view._shelf_closed and view._discovery_tab==tab and view.mode==mode
            and restored.page==position.page and restored.book_id==position.book_id
            and restored.inset==position.inset and view:getFocusedBookId()==focused
            and not plugin.shelf_refreshing,'disconnect lost the shelf or home page under refresh')
    end
    print('PASS: disconnect cancels bookstore, bookshelf and home HTTP; saved batch and page/focus verified')
end
dofile(debug.getinfo(1,"S").source:match("^@(.*/)").."category_catalog_smoke.lua")(plugin,evidence)
-- Search through native widgets and the public read-only endpoint.
plugin:showBookstore()
plugin:showDiscoverySearch()
local search_dialog=assert(plugin.shelf_view._shelf_popup)
search_dialog.input='合成读物'
search_dialog.getInputText=function() return '合成读物' end
search_dialog.buttons[2][2].callback()
flush_tasks()
assert(plugin.discovery_state.kind=='search' and plugin.discovery_state.source_kind=='public'
    and #plugin.discovery_state.books==20 and plugin.discovery_state.has_more)
paint('store-public-search')
if Device:hasKeys() then
    assert(plugin.shelf_view.page_count>1)
    page_key('RPgFwd')
    assert(plugin.shelf_view.page==2 and plugin.discovery_state.cursor==0,
        'page-forward key changed the search batch instead of its visible page')
    page_key('LPgBack')
    assert(plugin.shelf_view.page==1 and plugin.discovery_state.cursor==0,
        'page-back key did not return to the first search page')
end
if Device:hasKeys() then
    batch_edge(true)
    page_key('RPgFwd')
else press(plugin.shelf_view,'Next batch') end
flush_tasks()
assert(plugin.discovery_state.cursor==20 and #plugin.discovery_state.books==5
    and not plugin.discovery_state.has_more and plugin.discovery_state.history[1]==0,
    'public next page: cursor='..tostring(plugin.discovery_state.cursor)..' count='..#plugin.discovery_state.books
        ..' more='..tostring(plugin.discovery_state.has_more)..' history='..tostring(plugin.discovery_state.history[1]))
assert(plugin.shelf_view.page==1)
if Device:hasKeys() then page_key('LPgBack') else press(plugin.shelf_view,'Previous batch') end
flush_tasks()
assert(plugin.discovery_state.cursor==0 and #plugin.discovery_state.books==20
    and #plugin.discovery_state.history==0)
if Device:hasKeys() then
    assert(plugin.shelf_view.page==plugin.shelf_view.page_count,
        'page-back key did not enter the last page of the previous batch')
end
plugin:closeWeReadUI()
plugin.discovery_state = nil
dofile(debug.getinfo(1,'S').source:match('^@(.*/)')..'public_guest_smoke.lua')(plugin,flush_tasks,function(name)
    UIManager:forceRePaint()
    Screen:shot(evidence..'/'..name..'.png')
end)
-- Real subprocess, actual account-scoped SQLite and local-over-cloud display.
plugin.requireLogin = require_login
local fetch_covers = plugin.fetchVisibleShelfCovers
plugin.fetchVisibleShelfCovers = function() end
plugin.library_db:cacheShelf(response.books, response.archive)
local shelf_settings = plugin.settings:get("shelf")
shelf_settings.sort_order = "default"
plugin.settings:set("shelf", shelf_settings)
local seed_id = response.books[1].bookId
local saved = plugin.settings:get("books", {})
saved[seed_id] = { book_id = seed_id, title = response.books[1].title,
    recent_read_account = plugin.library_db:accountKey(), recent_read_at = os.time(), progress = 83, chapter_uid = 99,
    pending_upload_position = { book_id = seed_id, percent = 83, chapter_uid = 99 },
}
plugin.settings:set("books", saved)
plugin.settings:flush()
local function wait_progress()
    for _i = 1, 200 do
        flush_tasks()
        if plugin.shelf_progress_worker and not plugin.shelf_progress_worker:busy() then return end
        require("ffi/util").usleep(50000)
    end
    error("shelf progress worker timed out")
end
local online_probe = plugin.isNetworkOnline
plugin.isNetworkConnected = function() return true end
plugin.isNetworkOnline = function() error('shelf display attempted a synchronous online probe') end
-- This is a new progress scenario with an independent shelf snapshot. The
-- earlier related-books scenario deliberately saved a search and scroll offset.
plugin:showBookshelf(false)
assert(plugin.shelf_view.page==1 and plugin.shelf_view.books[1].bookId==seed_id,
    'progress fixture did not start at the seeded first book')
-- An uncached cover must also begin in the real background worker without
-- asking the UI thread to resolve an external host.
local fresh_cover = { bookId = 'fresh-cover', cover = 'https://weread.qq.com/mock/illustration.png' }
local cover_redraws = 0
assert(not plugin:getShelfCoverCache():pathFor(fresh_cover))
fetch_covers(plugin, plugin.shelf_view, { fresh_cover }, { on_redraw = function() cover_redraws = cover_redraws + 1 end })
assert(plugin.shelf_cover_job, 'uncached cover did not start in a subprocess')
for _i = 1, 200 do
    flush_tasks()
    if not plugin.shelf_cover_job then break end
    require('ffi/util').usleep(50000)
end
assert(not plugin.shelf_cover_job and plugin:getShelfCoverCache():pathFor(fresh_cover) and cover_redraws == 1,
    'background cover did not complete and redraw')
plugin.isNetworkOnline = online_probe
wait_progress()
local snapshot = plugin.library_db:getShelfProgress({ seed_id })[seed_id]
assert(snapshot and snapshot.percent == 37, "real HTTP progress did not persist")
assert(plugin.shelf_view.books[1]._shelf_progress == 83 and plugin.shelf_view.books[1]._shelf_progress_local,
    "cloud display overwrote pending local progress")
local preserved = plugin.settings:get("books", {})[seed_id]
assert(preserved.progress == 83 and preserved.chapter_uid == 99 and preserved.pending_upload_position.percent == 83,
    "display refresh changed the reader's sync position")
paint("shelf-progress")
dofile(popup_fixtures..'read_later_actions_case.lua')(plugin,held_book,nil,'bookshelf')
local shelf_owner=held_book('Shelf status')
local status=assert(plugin._shelf_state_menu, 'book hold did not open shelf status')
assert(shelf_owner._shelf_popup==status, 'shelf did not own the status menu')
local redraws=0
require('weread.ui.shelf_popup').redraw(shelf_owner,function() redraws=redraws+1 end)
assert(redraws==0, 'background redraw displaced the status menu')
assert(require('weread.ui.shelf_state').show(plugin,seed_id))
status=assert(plugin._shelf_state_menu)
assert(shelf_owner._shelf_popup==status, 'replacement status menu lost its shelf owner')
flush_tasks();assert(redraws==0, 'replacement status menu failed to defer redraw')
UIManager:close(status);flush_tasks()
assert(redraws==1 and not shelf_owner._shelf_popup, 'closing status did not release deferred redraw')
plugin.shelf_view.on_page_changed(2)
wait_progress()
local next_id = plugin.shelf_view.books[plugin.shelf_view.page_size + 1].bookId
assert(plugin.library_db:getShelfProgress({ next_id })[next_id].percent == 0, "next shelf page did not fetch progress")
plugin.shelf_view.on_page_changed(1)
plugin.isNetworkOnline = function() return false end
plugin.isNetworkConnected = function() return false end
plugin.shelf_view.on_display_change("view_mode", "list")
assert(plugin.shelf_view:itemStatus(plugin.shelf_view.books[1]):find("83%%"), "offline list lost pending progress")
paint("shelf-progress-list")
check_book_menu_key()
local list_owner=held_book('Cancel')
assert(not list_owner._shelf_popup, 'list hold cancel left its menu open')
plugin.isNetworkOnline = function() return true end
plugin.isNetworkConnected = function() return true end
plugin.shelf_view.on_display_change("paginated", false)
wait_progress()
paint("shelf-progress-scroll-start")
assert(plugin.shelf_view.scroll:onScrollPageDown(), "native long-list scroll did not move")
wait_progress()
local scrolled = plugin.shelf_view:getScrollOffset().y
local visible_books = plugin.shelf_view:getVisibleBooks()
assert(scrolled > 0 and visible_books[1].bookId ~= seed_id, "long-list view returned invisible first row")
local visible_ids = {}
for _, book in ipairs(visible_books) do visible_ids[#visible_ids + 1] = book.bookId end
local scrolled_snapshots = plugin.library_db:getShelfProgress(visible_ids)
for _, id in ipairs(visible_ids) do assert(scrolled_snapshots[id], "scroll did not fetch visible progress") end
assert(plugin.shelf_view:getScrollOffset().y == scrolled, "progress redraw reset scroll offset")
paint("shelf-progress-scroll")
plugin:closeWeReadUI()
local original_account = plugin.settings:get("account")
plugin.settings:set("account", { user_vid = "90009999" })
assert(next(plugin.library_db:getShelfProgress({ seed_id })) == nil, "snapshot leaked across accounts")
plugin.settings:set("account", original_account)
-- My page uses real gateway stats, background workers, native goal input and SQLite.
local fixtures=debug.getinfo(1,"S").source:match("^@(.*/)")
dofile(fixtures.."shelf_cover_cancel_smoke.lua")(plugin,flush_tasks,evidence)
dofile(fixtures.."shelf_progress_smoke.lua")(plugin,flush_tasks,evidence,paint,wait_progress)
dofile(fixtures.."shelf_progress_recovery_smoke.lua")(plugin,flush_tasks,evidence)
local function paint_profile(name)
    UIManager:forceRePaint()
    Screen:shot(evidence .. "/" .. name .. ".png")
    assert(plugin._profile_view[1]:getSize().h == Screen:getHeight(), "profile height exceeds screen")
    assert(plugin._profile_view[1]:getSize().w <= Screen:getWidth(), "profile width exceeds screen")
end
plugin.isNetworkConnected = function() return false end
plugin.isNetworkOnline = function() error('profile display attempted a synchronous online probe') end
plugin:showProfile()
assert(not plugin._profile_view.data.has_data and not plugin.profile_request, "empty offline profile invented data")
paint_profile("profile-empty")
local old_profile=plugin._profile_view
old_profile._navigation_buttons[1].callback()
old_profile._profile_buttons[1].callback()
plugin:showBookstore()
local newer_store=assert(plugin.shelf_view)
flush_tasks()
local current_store=assert(plugin.shelf_view)
assert(current_store._discovery_tab=='store' and not plugin._profile_view and not plugin._profile_goal_dialog
    and (current_store==newer_store or newer_store._shelf_closed and plugin.discovery_state.cached),
    'deferred profile actions interfered with the current bookstore')
plugin:showProfile()
plugin._profile_view._navigation_buttons[1].callback()
flush_tasks()
assert(plugin.shelf_view and plugin.shelf_view._discovery_tab=='home' and not plugin._profile_view,
    'current profile could not navigate to home')
plugin:closeWeReadUI()
plugin.isNetworkConnected = function() return true end
plugin:showProfile()
for _i = 1, 200 do
    flush_tasks()
    if not plugin.profile_request then break end
    require("ffi/util").usleep(50000)
end
assert(plugin._profile_view.data.has_data and not plugin.profile_request, "profile stats worker failed")
assert(#plugin._profile_view._navigation_buttons == 4 and #plugin._profile_view._calendar_cells >= 28,
    "profile navigation/calendar missing")
paint_profile("profile")
plugin._profile_view._profile_buttons[1].callback()
flush_tasks()
local goal_dialog = assert(plugin._profile_goal_dialog)
goal_dialog:setInputText("45")
goal_dialog.buttons[1][2].callback()
assert(plugin.library_db:getProfileState("goal").minutes == 45
    and plugin._profile_view.data.goal_minutes == 45 and plugin._profile_goal_dialog == nil,
    "native goal input did not persist")
paint_profile("profile-goal")
plugin.isNetworkOnline = function() return true end
plugin._profile_view._profile_buttons[2].callback()
flush_tasks()
assert(plugin._read_stats_view and plugin._read_stats_view.data.mode == "monthly", "detailed statistics did not open")
plugin._read_stats_view._tab_buttons[1].callback()
flush_tasks()
assert(plugin._read_stats_view.data.mode == "weekly", "statistics tab did not switch")
plugin._read_stats_view:onClose()
assert(plugin._read_stats_view == nil and plugin._profile_view, "statistics close lost the My page")
plugin._profile_view._profile_buttons[1].callback()
flush_tasks()
assert(plugin._profile_goal_dialog, "goal dialog did not reopen")
plugin:onWeReadAccountChanged()
assert(plugin._profile_goal_dialog == nil and plugin._profile_view == nil, "account cleanup retained profile input/window")
plugin.settings:set("account", { user_vid = "90009999" })
assert(plugin.library_db:getProfileState("statistics") == nil and plugin.library_db:getProfileState("goal") == nil,
    "profile cache/goal crossed accounts")
plugin.settings:set("account", original_account)
plugin.settings:flush()
plugin.isNetworkConnected = function() return false end
plugin.isNetworkOnline = function() error('cached profile attempted a synchronous online probe') end
plugin:showProfile()
assert(plugin._profile_view.data.has_data and plugin._profile_view.data.cached and plugin._profile_view.data.goal_minutes == 45 and not plugin.profile_request,
    "offline profile failed to reopen cached data")
paint_profile("profile-offline")
plugin._profile_view:onClose()
assert(plugin._profile_view == nil, "closing profile retained native window")
plugin.isNetworkOnline = function() return true end
plugin.isNetworkConnected = function() return true end
plugin:loadReadStats("monthly")
assert(plugin.busy_message and plugin._stats_busy_generation, "statistics request did not show its loading indicator")
plugin:closeWeReadUI()
flush_tasks()
assert(plugin.busy_message == nil and plugin._read_stats_view == nil, "cancelled statistics retained a spinner or reopened")
plugin.fetchVisibleShelfCovers = fetch_covers
plugin.library_db:cacheShelf({}, {})
shelf_settings = plugin.settings:get("shelf")
shelf_settings.view_mode = "cover"
shelf_settings.paginated = true
plugin.settings:set("shelf", shelf_settings)
-- Screens now render offline; any unexpected request fails the test.
plugin.isNetworkOnline = function() return false end
plugin.isNetworkConnected = function() return false end
plugin.client.gateway = function() error("unexpected network request") end
plugin.client.get_binary = function() error("unexpected image request") end
plugin.client.get_text = function() error("unexpected public request") end
-- Keep the recently-read fixture out of the deliberately empty-home case.
local saved_books=plugin.settings:get('books',{})
plugin.settings:set('books',{})
plugin:showHome()
assert(#plugin.shelf_view.books == 0, "empty-home fixture contains cached books")
paint("home-empty")
plugin.settings:set('books',saved_books)
local books = response.books
plugin.library_db:cacheShelf(books, response.archive)
plugin:showHome()
assert(plugin.shelf_view.books[1]._shelf_progress == 83, "home lost account-bound pending progress")
paint("home-recent")
check_book_menu_key()
dofile(popup_fixtures..'read_later_actions_case.lua')(plugin,held_book,nil,'home')
local home_owner=held_book('Cancel')
assert(not home_owner._shelf_popup, 'home cover hold cancel left its menu open')
home_owner=held_book('Shelf status')
local home_status=assert(plugin._shelf_state_menu)
local changed_books={}
for i,book in ipairs(books) do
    local copy={};for key,value in pairs(book) do copy[key]=value end
    if tostring(copy.bookId or copy.book_id)==seed_id then copy.finishReading=1 end
    changed_books[i]=copy
end
assert(plugin.library_db:cacheShelf(changed_books,response.archive))
plugin:applyShelfSnapshot(changed_books,response.archive);flush_tasks()
assert(plugin.shelf_view==home_owner and home_owner._shelf_popup==home_status,
    'home snapshot refresh displaced an open status menu')
UIManager:close(home_status);flush_tasks()
assert(plugin.shelf_view~=home_owner and plugin.shelf_view.books[1].finishReading==1,
    'home did not refresh the updated status after dismissing the menu')
assert(plugin.library_db:cacheShelf(books,response.archive));plugin:showHome()
home_owner=plugin.shelf_view
plugin:showBookMenu(home_owner.books[1])
local home_detail=assert(plugin._book_detail_view)
assert(plugin:showShelfState(seed_id));home_status=assert(plugin._shelf_state_menu)
assert(plugin.library_db:cacheShelf(changed_books,response.archive))
plugin:applyShelfSnapshot(changed_books,response.archive)
UIManager:close(home_status);home_detail:onClose();flush_tasks()
assert(plugin.shelf_view~=home_owner and plugin.shelf_view.books[1].finishReading==1,
    'returning from details did not rebuild home from the updated shelf')
assert(plugin.library_db:cacheShelf(books,response.archive));plugin:showHome()
assert(plugin.shelf_view.settings_button and plugin._home_status_task, "home controls/status timer missing")
plugin:onSuspend()
assert(plugin._home_status_task == nil, "suspend retained the status timer")
plugin:onResume()
assert(plugin._home_status_task, "resume did not restore home status")
local function item(menu, key)
    local label = require("weread.lib.plugin_util").tr(key)
    for _, entry in ipairs(menu.item_table) do
        if type(entry.text) == "string" and entry.text:find(label, 1, true) then return entry end
    end
    error("missing home setting: " .. key)
end
plugin.shelf_view.settings_button.callback()
flush_tasks()
local quick = assert(plugin._home_controls_menu)
UIManager:forceRePaint()
Screen:shot(evidence .. "/home-quick-settings.png")
local behind = plugin.shelf_view
behind.on_page_changed(behind.page)
assert(plugin.shelf_view == behind and behind._shelf_redraw, "redraw covered home settings")
quick:onCloseAllMenus()
flush_tasks()
assert(plugin._home_controls_menu == nil and behind._shelf_redraw == nil and plugin.shelf_view ~= behind,
    "settings close did not apply deferred redraw")
plugin.shelf_view.settings_button.callback()
flush_tasks()
quick = plugin._home_controls_menu
quick:onMenuSelect(item(quick, "Home layout"))
local editor = assert(plugin._home_controls_menu)
editor:onMenuSelect(item(editor, "Home book display"))
editor:onMenuSelect(item(editor, "List view"))
assert(plugin.settings:get("home").view_mode == "list" and not plugin.shelf_view.cover_mode, "home list setting did not apply")
plugin._home_controls_menu:onCloseAllMenus()
paint("home-list-layout")
home_owner=held_book('Cancel')
assert(not home_owner._shelf_popup, 'home list hold cancel left its menu open')
for _i = 1, 3 do
    plugin:showHomeLayoutSettings()
    editor = plugin._home_controls_menu
    editor:onMenuSelect(item(editor, "Home section order"))
    editor:onMenuSelect(item(editor, "Recently read"))
    editor:onMenuSelect(item(editor, "Move up"))
end
assert(plugin.settings:get("home").sections[1] == "recent", "recent module did not move to the top")
plugin._home_controls_menu:onCloseAllMenus()
paint("home-reordered-layout")
assert(plugin.shelf_view._home_status_frame.dimen.y >= plugin.shelf_view.scroll.dimen.y + plugin.shelf_view.scroll.dimen.h,
    "module order did not change rendered placement")
plugin:showHomeLayoutSettings()
editor = plugin._home_controls_menu
editor:onMenuSelect(item(editor, "Clock and device status"))
editor = plugin._home_controls_menu
editor:onMenuSelect(item(editor, "Reading overview"))
editor = plugin._home_controls_menu
editor:onMenuSelect(item(editor, "Home shortcuts"))
assert(not plugin.shelf_view._home_status_label and not plugin._home_status_task, "hidden home widgets retained status polling")
editor = plugin._home_controls_menu
editor:onMenuSelect(item(editor, "Recent reading count"))
editor:onMenuSelect(item(editor, "6"))
assert(#plugin.shelf_view.books == 6, "configured recent reading count ignored")
plugin._home_controls_menu:onCloseAllMenus()
paint("home-minimal-layout")
plugin:showHomeLayoutSettings()
editor = plugin._home_controls_menu
editor:onMenuSelect(item(editor, "Restore default home layout"))
plugin._home_controls_menu:onCloseAllMenus()
assert(plugin.shelf_view.cover_mode and plugin._home_status_task and #plugin.shelf_view.books == 12,
    "restoring home defaults failed")
plugin:showHomeLayoutSettings()
editor = plugin._home_controls_menu
editor:onMenuSelect(item(editor, "Recent reading count"))
editor:onMenuSelect(item(editor, "24"))
plugin._home_controls_menu:onCloseAllMenus()
if Device:hasKeys() then
    assert(plugin.shelf_view.page_count > 1, "24-book home fixture must paginate")
    page_key("RPgFwd")
    assert(plugin.shelf_view.page == 2, "native next-page key did not advance home")
    page_key("LPgBack")
    assert(plugin.shelf_view.page == 1, "native previous-page key did not return home")
end
plugin:showHomeLayoutSettings()
editor = plugin._home_controls_menu
editor:onMenuSelect(item(editor, "Restore default home layout"))
plugin._home_controls_menu:onCloseAllMenus()
if Device:hasFrontlight() then
    plugin:showHomeQuickSettings()
    quick = plugin._home_controls_menu
    quick:onMenuSelect(item(quick, "Frontlight"))
    local light_dialog = UIManager._window_stack[#UIManager._window_stack].widget
    assert(light_dialog.name == "FrontLightWidget", "frontlight entry did not use KOReader's control")
    UIManager:forceRePaint()
    Screen:shot(evidence .. "/home-native-frontlight.png")
    light_dialog:onClose()
end
plugin.shelf_view.on_page_changed(2)
paint("home-page-two")
plugin:closeWeReadUI()
plugin:showBookshelf()
paint("shelf-covers")
plugin.shelf_view.on_display_change("view_mode", "list")
paint("shelf-list")
plugin:closeWeReadUI()
plugin:showBookstore()
paint("store-empty")
books[1].reason=string.rep('推荐理由',30)
plugin.discovery_state = {
    account = plugin.library_db:accountKey(), books = books, loaded_at = os.time(),
    kind = "recommend", cursor = 0, next_cursor = 26, has_more = true, history = { 0 },
}
plugin:showBookstore()
paint("store-recommend")
plugin.discovery_state.kind, plugin.discovery_state.keyword = "search", "中文长标题搜索测试"
plugin:showBookstore()
paint("store-search")
plugin.discovery_state.cached=true
plugin.discovery_state.kind='similar'
plugin.discovery_state.book_title=string.rep('这是较长的合成书名',12)
plugin:showBookstore()
paint('store-offline-long-title')
plugin.shelf_view:onClose()
assert(plugin.shelf_view == nil, "closing store retained a stale view")
plugin:onWeReadAccountChanged()
assert(plugin.discovery_state == nil, "account change retained discovery data")
print("PASS: HTTP discovery/shelf/progress/statistics; native menus, My calendar/goal/details/offline cache, subprocesses, account SQLite isolation and cleanup")
UIManager:quit()
