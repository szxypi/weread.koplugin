-- Round trips through the packaged plugin, using only synthetic local files.
return function(host, wait, focus, batch, query)
    local Downloads = require('weread.ui.download_library')
    local Browse = require('weread.lib.download_browse')
    local Cache = require('weread.ui.discovery_cache')
    local tr = require('weread.lib.i18n').tr
    local settings, db = host.settings, host.library_db
    local account = assert(db:accountKey())
    local home = settings:get('home')
    home.recent_limit, home.view_mode = 24, 'cover'
    settings:set('home',home)
    local shelf = settings:get('shelf')
    shelf.paginated, shelf.view_mode = true, 'list'
    settings:set('shelf',shelf)
    local rows, ids, files = {}, {}, {}
    local path = assert(os.getenv('KO_HOME'))..'/fixture.txt'
    local file = assert(io.open(path,'w'))
    assert(file:write('Offline fixture'));assert(file:close())
    for i=1,40 do
        local id = tostring(930000+i)
        rows[i] = {bookId=id, title='Offline '..i, readUpdateTime=1700000000-i}
        files[id] = {book_id=id, title=rows[i].title, cached_full_book=path, _library_account_key=account}
        ids[i] = id
    end
    settings.download_books=function() return files end
    assert(settings:flush())
    assert(db:cacheShelf(rows,{{archiveId=7,name='Offline group',bookIds=ids}}))
    local function active(tab)
        wait(function() return host.shelf_view and host.shelf_view._discovery_tab==tab
            and not host._download_library_job and not host._saved_shelf_open end)
        return host.shelf_view
    end
    local function turn()
        local view = host.shelf_view
        assert(view.page==1 and view.page_count>1,
            ('cannot turn %s page %s/%s with %d books'):format(tostring(view.title),view.page,view.page_count,#view.books))
        view:turnShelfPage(1)
        wait(function() return view~=host.shelf_view end)
        assert(host.shelf_view.page==2)
        focus(2)
        return assert(host.shelf_view:getFocusedBookId())
    end
    local function search(view, text)
        view.on_search()
        local input = assert(view._shelf_popup)
        input:setInputText(text); input.buttons[1][2].callback()
        wait(function() return host.shelf_view~=view end)
    end
    host:showBookshelf(false)
    host.shelf_view.on_select_group('archive:7')
    wait(function() return host.shelf_view.group_key=='archive:7' end)
    search(host.shelf_view,'Offline')
    local shelf_focus = turn()
    local shelf_view=host.shelf_view
    shelf_view:showOptions()
    require('weread.ui.shelf_popup').redraw(shelf_view,shelf_view._rotation_redraw)
    for _,buttons in ipairs(assert(shelf_view._shelf_popup).buttons) do
        if buttons[1].text==tr('Downloaded books') then buttons[1].callback();break end
    end
    local view = active('downloads')
    search(view,'off')
    view = host.shelf_view
    view.on_settings()
    for _, buttons in ipairs(assert(view._shelf_popup).buttons) do
        if buttons[1].text==tr('Standard downloads') then buttons[1].callback();break end
    end
    wait(function() return host.shelf_view~=view end)
    local download_focus = turn()
    host.shelf_view:onClose()
    view = active(nil)
    assert(view.group_key=='archive:7' and view.keyword=='Offline' and view.page==2
        and view:getFocusedBookId()==shelf_focus,'shelf return lost the group, query or selected book')
    local saved = assert(db:getProfileState(Browse.KEY))
    assert(saved.query=='off' and saved.copy_type=='standard' and saved.matches.standard.focus_book_id==download_focus,
        'leaving downloads lost its independent search, filter or focus')

    host._home_browse_position={account=account,anchor=1}
    host:openCachedHome()
    active('home')
    local home_focus = turn()
    local source=host.shelf_view
    Downloads.show(host)
    Downloads.cancel(host)
    assert(source==host.shelf_view and not host._download_library_job,'cancelled scan lost its source')
    source.on_settings()
    local menu=assert(source._shelf_popup)
    -- Cover completion can queue a same-page redraw while the menu is open.
    source._rotation_redraw()
    for _,item in ipairs(menu.item_table) do
        if item.text==tr('Downloaded books') then item.callback();break end
    end
    view = active('downloads')
    assert(view.page==2 and view:getFocusedBookId()==download_focus)
    assert(Cache.save(host,batch(query,0)) and Cache.open(host,query,0,view))
    assert(active('store'):onClose())
    assert(active('downloads'):onClose())
    view = active('home')
    assert(view.page==2 and view:getFocusedBookId()==home_focus,'nested bookstore return lost home focus')

    assert(Cache.open(host,query,0,view))
    local store_focus = turn()
    local state = host.discovery_state
    Downloads.show(host)
    assert(active('downloads'):onClose())
    view = active('store')
    assert(host.discovery_state==state and view.page==2 and view:getFocusedBookId()==store_focus)
    assert(view:onClose() and active('home'):getFocusedBookId()==home_focus,'downloads erased bookstore history')
    Downloads.show(host)
    view = active('downloads')
    view._navigation_buttons[3].callback()
    local store = active('store')
    assert(not view.on_back() and host.shelf_view==store,'leaving a tab reopened the previous home')
    Downloads.show(host)
    view = active('downloads')
    host:onSuspend();host:onResume()
    assert(not view.on_back(),'a suspended return action reopened its source')
    host:closeWeReadUI()
    Downloads.show(host)
    view = active('downloads')
    assert(not view.on_back and view:onClose() and not host.shelf_view,'standalone downloads did not close')
end
