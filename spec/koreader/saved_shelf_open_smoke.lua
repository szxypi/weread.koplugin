-- Saved shelf entry, including a slow read and a switch away from its origin.
return function(host)
    local UI=require('ui/uimanager')
    local tr=require('weread.lib.plugin_util').tr
    local socket,ffi=require('socket'),require('ffi')
    local parent=tonumber(ffi.C.getpid())
    local SnapshotJSON=require('weread.lib.shelf_snapshot_json')
    local legacy_reads=0
    local decode=SnapshotJSON.decoder({json_decode=function(_,data)
        legacy_reads=legacy_reads+1
        return host.client:json_decode(data)
    end})
    local function same(left,right)
        assert(type(left)==type(right),'local JSON changed a value type')
        if type(left)~='table' then
            if type(left)=='number' and left~=left then assert(right~=right);return end
            assert(left==right and (left~=0 or 1/left==1/right),'local JSON changed a scalar')
            return
        end
        assert(getmetatable(left)==getmetatable(right),'local JSON changed an array or object type')
        for key,value in pairs(left) do same(value,right[key]) end
        for key in pairs(right) do assert(left[key]~=nil,'local JSON gained an extra field') end
    end
    local scalar_record=[=[{"bookId":"9007199254740993","title":"书目 📖","n":17,"a":[null,{},[],false],"t":"a\u0000\ud83d\udcd6"}]=]
    local baseline_reads=legacy_reads
    same(host.client:json_decode(scalar_record),decode(scalar_record,true))
    local available,native_json=pcall(require,'rapidjson')
    if available and type(native_json.decode)=='function' then
        assert(legacy_reads==baseline_reads,'plain shelf JSON missed the installed native decoder')
    end
    for _,record in ipairs({
        [=[{"rating":8.800000000000001,"fraction":6e-16,"n":-0}]=],
        [=[{"sign":-0}]=],
        [=[{"value":9007199254740993,"key":"\\uD83D\\uDE00"}]=],
        [=[{"bookId":"CB_Synthetic","key":"\\ud83d\\udcd6","details":{"items":[]}}]=],
        [=[{"legacy":NaN}]=],
    }) do
        local accepted,expected=pcall(host.client.json_decode,host.client,record)
        local matched,actual=pcall(decode,record,accepted and SnapshotJSON.eligible(expected))
        assert(accepted==matched,'local JSON changed legacy acceptance')
        if accepted then same(expected,actual) end
    end
    local function pump(predicate)
        local deadline=socket.gettime()+15
        while not predicate() do
            assert(socket.gettime()<deadline,'saved shelf or home worker deadline')
            UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
        end
    end
    host:closeWeReadUI()
    local settings,db=host.settings,host.library_db
    local prior_account,prior_home=settings:get('account'),settings:get('home')
    local prior_key,prior_cookies=settings:get('api_key'),settings:get('cookies')
    local prefs=settings:get('shelf')
    local prior_source=prefs.source
    local function account(vid)
        settings:set('account',vid and {user_vid=vid} or prior_account);settings:flush()
        host:onWeReadAccountChanged()
    end
    account('900098')
    settings:set('cookies',{wr_vid='900098',wr_skey='synthetic-shelf-web'})
    settings:set('api_key','synthetic-shelf-key')
    prefs.source='gateway';settings:set('shelf',prefs);settings:flush()
    settings:set('home',{recent_limit=24,view_mode='cover'})
    local books,members={},{}
    local intro=('Offline cache metadata for this synthetic volume.\n'):rep(125)..'离线书籍资料'
    for index=1,1500 do
        local id=tostring(710000+index)
        books[index]={bookId=id,title=('合成离线书架 %04d'):format(index),readUpdateTime=2000000000-index,intro=intro..id}
        if index<=40 then members[index]=id end
    end
    books[1499].newRating=8.75
    books[1499].extras=host.client:json_decode('[[],null,{"text":"图书📖"}]')
    books[1498].extras=books[1499].extras
    books[1500]={bookId='MP_WXS_OFFLINE',title='合成公众号',readUpdateTime=2000000002}
    assert((#books-1)*#intro>8*1024*1024)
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
    local function open_from(view,label)
        for _,button in ipairs(view._navigation_buttons) do
            if button.text==tr(label) then
                button.callback()
                pump(function() return host._saved_shelf_open~=nil end)
                return
            end
        end
        error('navigation button missing: '..label)
    end
    local view=home()
    open_from(view,'Bookshelf')
    local first=assert(host._saved_shelf_open)
    assert(first.worker.job.pid~=parent and host.shelf_view==view and not host.busy_message)
    local heartbeat=false;UI:nextTick(function() heartbeat=true end)
    pump(function() return heartbeat and host.busy_message~=nil end)
    assert(host._saved_shelf_open==first and host.shelf_view==view,'snapshot load blocked the home event loop')
    host.busy_message:onTapClose()
    assert(not host._saved_shelf_open and not first.worker.job and host.shelf_view==view)
    assert(view.page_count>1)
    open_from(view,'Bookshelf')
    view.on_page_changed(2)
    pump(function() return host.shelf_view~=view and host.shelf_view.page==2 end)
    local second=host.shelf_view
    pump(function() return not host._saved_shelf_open end)
    assert(host.shelf_view==second and second.home_layout,'late snapshot replaced a new home page')
    open_from(second,'Bookshelf')
    local waking=assert(host._saved_shelf_open)
    host:onSuspend()
    assert(not host._saved_shelf_open and not waking.worker.job,'suspend left a snapshot read active')
    host:onResume()
    slow=false
    local Transfer=require('weread.lib.shelf_snapshot_transfer')
    local Blocks=require('weread.lib.shelf_snapshot_blocks')
    local native=Transfer.compression()
    local expected_tag=native and 'z' or 'r'
    if native then
        assert(not native.decode('bad Zstd frame',Blocks.SIZE),'native decoder accepted a damaged frame')
        assert(not native.decode('bad Zstd frame',Blocks.SIZE+1),'native decoder accepted an oversized buffer')
    end
    local write=Transfer.write
    Transfer.write=function(codec,snapshot,send,compression,native_decode)
        local first_block=true
        return write(codec,snapshot,function(bytes)
            local sent=send(bytes)
            if first_block and sent and #bytes>2 then first_block=false;socket.sleep(.65) end
            return sent
        end,compression,native_decode)
    end
    open_from(second,'Bookshelf')
    local transfer=assert(host._saved_shelf_open)
    local worker=transfer.worker
    local transfer_pid=assert(worker.job).pid
    local read_pipe,bytes_read,first_tag=worker.runner.read,0,nil
    worker.runner.read=function(fd)
        local bytes=read_pipe(fd)
        if bytes and #bytes>0 then
            first_tag=first_tag or bytes:sub(1,1)
            bytes_read=bytes_read+#bytes
        end
        return bytes
    end
    pump(function() return bytes_read>2 and host.busy_message~=nil end)
    assert(first_tag==expected_tag and host.shelf_view==second and host._saved_shelf_open==transfer,
        'the first large snapshot block used the wrong encoding or did not yield')
    host.busy_message:onTapClose()
    pump(function() return worker.runner.done(transfer_pid) end)
    assert(not host._saved_shelf_open and host.shelf_view==second and not host.busy_message,
        'cancelling a partial shelf left the old page or kept a partial list')
    Transfer.write=write
    open_from(second,'Bookshelf')
    pump(function() return not host._saved_shelf_open end)
    local shelf=assert(host.shelf_view)
    assert(shelf~=second and #shelf.books==40 and shelf.keyword=='合成离线书架'
        and shelf.group_keys[1]=='archive:30' and shelf:getFocusedBookId()=='710016',
        'opening the saved shelf lost group, filter, or focused book')
    assert(#host.shelf_regular==1499 and host.shelf_regular[1499].intro==intro..'711499'
        and #host.shelf_mp==1,'large shelf transfer lost books or metadata')
    assert(host.shelf_regular[1499].newRating==8.75,'shelf transfer changed the legacy numeric record')
    same(host.shelf_regular[1498].extras,books[1498].extras)
    same(host.shelf_regular[1499].extras,books[1499].extras)

    do
        local request,authenticate=host.client.request,host.client.shelf_authentication
        local connected,link,offline=host.isNetworkConnected,host.isNetworkLinkAvailable,host.showOffline
        local info,transient=host.showInfo,host.showTransientInfo
        local cache_shelf=db.cacheShelf
        local original_page,original_books,original_groups=shelf.page,shelf.books,host.shelf_groups
        local status,message=429
        local attempts=assert(os.getenv('KO_HOME'))..'/shelf-refresh-attempts'
        function host.client:request(options)
            local log=assert(io.open(attempts,'a'))
            assert(log:write(options.diagnostic_api or 'unexpected','\n'));assert(log:close())
            return nil,status,{}
        end
        host.showInfo=function(_,value) message=value end
        host.showTransientInfo=host.showInfo
        db.cacheShelf=function() error('failed refresh replaced the saved bookshelf') end
        host.isNetworkConnected=function() return true end
        host.isNetworkLinkAvailable=host.isNetworkConnected
        for _,failure in ipairs({429,503}) do
            status=failure;message=nil
            shelf.on_refresh()
            assert(host.shelf_refreshing and host.shelf_view==shelf,'refresh displaced its source page')
            pump(function() return not host.shelf_refreshing end)
            assert(host.shelf_view==shelf and shelf.page==original_page and shelf.books==original_books
                and host.shelf_groups==original_groups and shelf:getFocusedBookId()=='710016' and not host.busy_message,
                'failed refresh changed the group, search, page, or focused book')
            assert(message and (failure~=429 or message==tr('WeRead is limiting requests. Please try again later.')))
        end
        host.isNetworkConnected=function() return false end
        host.isNetworkLinkAvailable=host.isNetworkConnected
        host.client.shelf_authentication=function() error('offline refresh tried to authenticate') end
        host.showOffline=function(_,label) message=label end
        message=nil;shelf.on_refresh()
        local refreshed=assert(host.shelf_view)
        assert(not host.shelf_refreshing and not host.busy_message and not message
            and refreshed~=shelf and refreshed.page==original_page and refreshed.keyword=='合成离线书架'
            and refreshed.group_keys[1]=='archive:30' and refreshed:getFocusedBookId()=='710016'
            and #refreshed.books==#original_books and host.shelf_groups==original_groups,
            'offline refresh did not rebuild the same local shelf view')
        shelf=refreshed
        local log=assert(io.open(attempts,'r'));assert(log:read('*a')=='/shelf/sync\n/shelf/sync\nweb_shelf\n');assert(log:close())
        host.isNetworkConnected,host.isNetworkLinkAvailable,host.showOffline=connected,link,offline
        host.client.request,host.client.shelf_authentication=request,authenticate
        host.showInfo,host.showTransientInfo=info,transient
        db.cacheShelf=cache_shelf
    end

    local show_info,message=host.showInfo,nil
    host.showInfo=function(_,value) message=value end
    Transfer.write=function(codec,snapshot,send)
        return send('r\nh'..codec:json_encode({account=snapshot.account,counts={b=1}})..'\nend\n')
    end
    open_from(shelf,'Home')
    pump(function() return not host._saved_shelf_open end)
    assert(host.shelf_view==shelf and message==tr('Could not load the saved home page. Try again.'),
        'incomplete home transfer replaced the shelf or retried SQLite on the interface')
    Transfer.write=write
    host.showInfo=show_info

    local local_book='719999'
    assert(settings:remember_catalog_book(local_book,{bookId=local_book,title='合成书架外阅读'}))
    assert(settings:patch_reading_state(local_book,{home_recent_at=2000000001,home_recent_account=db:accountKey()}))
    assert(db:putProfileState('home_browse_v1',{anchor=16,book_id='710015',focus='710016'}))
    host._home_browse_position,host._home_saved_browse=nil,nil
    local read_recent=settings.home_recent_books
    function settings:home_recent_books(...)
        assert(tonumber(ffi.C.getpid())~=parent,'home read book records in the interface')
        if slow then socket.sleep(.8) end
        return read_recent(self,...)
    end
    slow=true
    open_from(shelf,'Home')
    local pending=assert(host._saved_shelf_open)
    heartbeat=false;UI:nextTick(function() heartbeat=true end)
    pump(function() return heartbeat and host.busy_message~=nil end)
    assert(host._saved_shelf_open==pending and host.shelf_view==shelf)
    host.busy_message:onTapClose()
    assert(not pending.worker.job and host.shelf_view==shelf)
    open_from(shelf,'Home')
    host:onSuspend()
    assert(not host._saved_shelf_open and host.shelf_view==shelf)
    host:onResume()
    slow=false
    open_from(shelf,'Home')
    pump(function() return not host._saved_shelf_open end)
    local restored=assert(host.shelf_view)
    assert(restored~=shelf and restored._discovery_tab=='home' and #restored.books==24
        and restored.books[1].bookId==local_book and restored.books[2].bookId=='710001'
        and restored:getFocusedBookId()=='710016' and #host.shelf_mp==1,
        'background home lost the local book, regular shelf ordering, or saved focus')

    db.getShelfSnapshot=read
    account('900097')
    local refresh=host.refreshBookshelf
    message=nil
    host.refreshBookshelf=function() error('offline cache miss started a refresh') end
    host.showInfo=function(_,value) message=value end
    assert(host:openBookshelf())
    pump(function() return not host._saved_shelf_open end)
    local empty_shelf=assert(host.shelf_view)
    assert(#empty_shelf.books==0 and empty_shelf._focus_item_rows[1][1].text==tr('Open local EPUB')
        and not message,'empty offline shelf did not offer local reading')
    assert(host:launch())
    pump(function() return not host._saved_shelf_open end)
    assert(host.shelf_view._discovery_tab=='home' and #host.shelf_view.books==0
        and host.shelf_view._focus_item_rows[1][1].text==tr('Open local EPUB')
        and not host.shelf_view:getFocusedBookId(),'a different account inherited offline home data')
    settings.home_recent_books=read_recent
    message=nil
    settings:set('account',{});settings:flush();host:onWeReadAccountChanged()
    local display=settings:get('shelf')
    local mode,paginated=display.view_mode,display.paginated
    display.view_mode,display.paginated='list',false
    settings:set('shelf',display)
    assert(host:openBookshelf() and not host._saved_shelf_open and not message
        and #host.shelf_view.books==0 and host.shelf_view._focus_item_rows[1][1].text==tr('Open local EPUB'),
        'signed-out offline launcher did not render the device EPUB entry')
    local empty=host.shelf_view
    assert(not empty.paged and not empty.cover_mode)
    UI:forceRePaint()
    local bounds=empty._focus_item_rows[1][1].dimen
    local pos=require('ui/geometry'):new{x=bounds.x+math.floor(bounds.w/2),y=bounds.y+math.floor(bounds.h/2),w=0,h=0}
    local previous=package.loaded['weread.ui.device_epub']
    local opened
    package.loaded['weread.ui.device_epub']={open=function(target) opened=target end}
    UI:sendEvent(require('ui/event'):new('Gesture',{ges='tap',pos=pos}))
    pump(function() return opened==host end)
    package.loaded['weread.ui.device_epub']=previous
    display.view_mode,display.paginated=mode,paginated
    settings:set('shelf',display)
    host:launch()
    assert(host.shelf_view._discovery_tab=='home' and #host.shelf_view.books==0 and not host._saved_shelf_open)
    host.showInfo,host.refreshBookshelf=show_info,refresh
    settings:set('home',prior_home)
    settings:set('api_key',prior_key);settings:set('cookies',prior_cookies)
    prefs.source=prior_source;settings:set('shelf',prefs)
    account()
end
