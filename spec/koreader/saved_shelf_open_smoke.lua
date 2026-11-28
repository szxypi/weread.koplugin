-- Saved shelf entry, including a slow read and a switch away from its origin.
return function(host)
    local UI=require('ui/uimanager')
    local tr=require('weread.lib.plugin_util').tr
    local socket,ffi=require('socket'),require('ffi')
    local parent=tonumber(ffi.C.getpid())
    local function pump(predicate)
        local deadline=socket.gettime()+15
        while not predicate() do
            assert(socket.gettime()<deadline,'saved shelf worker deadline')
            UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
        end
    end
    host:closeWeReadUI()
    local settings,db=host.settings,host.library_db
    local prior_account,prior_home=settings:get('account'),settings:get('home')
    local function account(vid)
        settings:set('account',vid and {user_vid=vid} or prior_account);settings:flush()
        host:onWeReadAccountChanged()
    end
    account('900098')
    settings:set('home',{recent_limit=24,view_mode='cover'})
    local books,members={},{}
    for index=1,1500 do
        local id=tostring(710000+index)
        books[index]={bookId=id,title=('合成离线书架 %04d'):format(index),readUpdateTime=2000000000-index}
        if index<=40 then members[index]=id end
    end
    assert(db:cacheShelf(books,{{archiveId=30,name='合成缓存分组',bookIds=members}}))
    assert(db:putProfileState('shelf_multi_groups_v1',{keys={'archive:30'}}))
    assert(db:putProfileState('shelf_browse_v1',{version=1,mode='books',page=2,keyword='合成离线书架',
        group_keys={'archive:30'},book_id='710016',focus_book_id='710016'}))
    local read=db.getShelfSnapshot
    local slow=true
    local function check_read(self,...)
        assert(tonumber(ffi.C.getpid())~=parent,'cached shelf SQL ran in the interface')
        if slow then socket.sleep(.8) end
        return read(self,...)
    end
    local function home()
        db.getShelfSnapshot=read
        host:closeWeReadUI();host:showHome()
        db.getShelfSnapshot=check_read
        return assert(host.shelf_view)
    end
    local function open_from(view)
        for _,button in ipairs(view._navigation_buttons) do
            if button.text==tr('Bookshelf') then
                button.callback()
                pump(function() return host._saved_shelf_open~=nil end)
                return
            end
        end
        error('bookshelf launcher missing from native home')
    end
    local view=home()
    open_from(view)
    local first=assert(host._saved_shelf_open)
    assert(first.worker.job.pid~=parent and host.shelf_view==view and not host.busy_message)
    local heartbeat=false;UI:nextTick(function() heartbeat=true end)
    pump(function() return heartbeat and host.busy_message~=nil end)
    assert(host._saved_shelf_open==first and host.shelf_view==view,'snapshot load blocked the home event loop')
    host.busy_message:onTapClose()
    assert(not host._saved_shelf_open and not first.worker.job and host.shelf_view==view)
    assert(view.page_count>1)
    open_from(view)
    view.on_page_changed(2)
    pump(function() return host.shelf_view~=view and host.shelf_view.page==2 end)
    local second=host.shelf_view
    pump(function() return not host._saved_shelf_open end)
    assert(host.shelf_view==second and second.home_layout,'late snapshot replaced a new home page')
    open_from(second)
    local waking=assert(host._saved_shelf_open)
    host:onSuspend()
    assert(not host._saved_shelf_open and not waking.worker.job,'suspend left a snapshot read active')
    host:onResume()
    slow=false
    open_from(second)
    pump(function() return not host._saved_shelf_open end)
    local shelf=assert(host.shelf_view)
    assert(shelf~=second and #shelf.books==40 and shelf.keyword=='合成离线书架'
        and shelf.group_keys[1]=='archive:30' and shelf:getFocusedBookId()=='710016',
        'opening the saved shelf lost group, filter, or focused book')

    db.getShelfSnapshot=read
    account('900097')
    local message,show_info,refresh= nil,host.showInfo,host.refreshBookshelf
    host.refreshBookshelf=function() error('offline cache miss started a refresh') end
    host.showInfo=function(_,value) message=value end
    assert(host:openBookshelf())
    pump(function() return not host._saved_shelf_open end)
    assert(not host.shelf_view and message==tr('No saved bookshelf. Connect to Wi-Fi and refresh the bookshelf.'))
    message=nil
    settings:set('account',{});settings:flush();host:onWeReadAccountChanged()
    assert(not host:openBookshelf() and not host._saved_shelf_open
        and message==tr('No saved bookshelf. Connect to Wi-Fi and refresh the bookshelf.'),
        'signed-out offline launcher did not keep the current screen')
    host.showInfo,host.refreshBookshelf=show_info,refresh
    settings:set('home',prior_home)
    account()
end
