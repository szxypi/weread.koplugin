-- Actual native menus, child HTTP, durable journal and SQLite; synthetic only.
return function(reader,plugin,pump,shot,clean_popups)
    assert(plugin.settings.mock_endpoint and plugin.settings.mock_endpoint:match('^http://127%.0%.0%.1:%d+$'))
    local Json,HTTP,LTN=require('json'),require('socket.http'),require('ltn12')
    local UI,Crypto=require('ui/uimanager'),require('weread.lib.crypto')
    local tr=require('weread.lib.plugin_util').tr
    local Credentials=require('weread.lib.native_credentials')
    local Service=require('weread.lib.shelf_membership_service')
    local id=assert(plugin:detectWeReadBook())
    local scope=assert(plugin.settings:get_auth_scope())
    local store=Credentials:new(plugin.settings);local _,revision=store:read()
    assert(store:save({vid=scope.vid,accessToken='mock-native-access',refreshToken='mock-native-refresh',
        deviceId='eink334691225'..string.rep('1',19)},scope,revision,26))
    local function request(path,data)
        local chunks,raw={},data and Json.encode(data)
        local _,code=HTTP.request{url=plugin.settings.mock_endpoint..path,proxy=plugin.settings.mock_endpoint,
            method=raw and 'POST' or 'GET',source=raw and LTN.source.string(raw),
            headers=raw and {['Content-Type']='application/json',['Content-Length']=tostring(#raw)} or {},sink=LTN.sink.table(chunks)}
        assert(code==200);return Json.decode(table.concat(chunks))
    end
    local function count(path)
        local n=0;for _i,row in ipairs(request('/__state').totals) do if row.path==path then n=n+row.count end end;return n
    end
    local function writes() return count('/shelf/add')+count('/shelf/delete') end
    local function raw(path) local file=assert(io.open(path,'rb'));local value=file:read('*a');file:close();return value end
    local path=reader.document.file
    local state_path=assert(plugin.settings:get_book(id).cache_dir)..'/.weread-accounts/'..
        plugin.settings:account_state_scope()..'/reading_state.json'
    local file_hash=Crypto.sha256_hex(raw(path))
    local origin=reader.document:getXPointer()
    local data_before,auth_before=count('/web/book/read'),count('/login')+count('/web/login/renewal')
    local parent=tonumber(require('ffi').C.getpid())
    local original_request=plugin.client.request
    function plugin.client:request(options)
        if options.url=='https://i.weread.qq.com/shelf/add' or options.url=='https://i.weread.qq.com/shelf/delete' then
            assert(tonumber(require('ffi').C.getpid())~=parent,'membership HTTP blocked the native UI')
            local pending=assert(plugin.shelf_membership:pending())
            local body=Json.decode(options.body)
            assert(#body.bookIds==1 and body.bookIds[1]==pending.book_id and options.method=='POST','wrong confirmed single-book body')
            assert(options.skip_cookie and options.persist_response_cookies==false and not options.headers.Cookie,'membership changed Web cookies')
        end
        return original_request(self,options)
    end
    local function row(label)
        for _i,item in ipairs(assert(plugin._shelf_state_menu).item_table) do if item.text==tr(label) then return item end end
        error('missing native membership action: '..label)
    end
    local function status(target)
        clean_popups(reader);assert(plugin:showShelfState(target or id))
        return plugin._shelf_state_menu
    end
    local function preview(target,resolving)
        status(target);row(resolving and 'Check pending bookshelf change' or 'Change cloud membership').callback()
        pump(function() return plugin._shelf_membership_ui and plugin._shelf_membership_ui.dialog end)
        return plugin._shelf_membership_ui.dialog
    end
    local function confirm(view)
        view.ok_callback();pump(function() return not plugin._shelf_membership_ui end)
    end
    local function present(target,value) assert(plugin.library_db:getShelfStatus(target or id).present==value,'saved membership differs from native readback') end
    -- Queue both directions without a network; only a later reconnect may
    -- dispatch. The real SQLite queue and production worker must agree.
    local connected=plugin.isNetworkConnected
    local paused_preflights=0
    local function check_large_queue()
        local Changes=require('weread.ui.offline_changes')
        local Finish=require('weread.ui.finish_offline')
        local Member=require('weread.ui.membership_offline')
        local ShelfState=require('weread.ui.shelf_state')
        local Library=require('weread.lib.library_db')
        local directory=plugin.settings.data_dir..'/offline-title-fixture'
        assert(require('libs/libkoreader-lfs').mkdir(directory))
        local book_db=Library:new({data_dir=directory,get=function(_,key,default)
            return key=='account' and {user_vid='990341'} or default
        end})
        local books,entries={},{}
        for index=1,600 do
            local book_id=tostring(950000+index)
            books[index]={bookId=book_id,title='Synthetic cached book '..index}
            entries[index]={book_id=book_id,id=string.format('%032x',index),before=false,desired=true,
                phase=index==600 and 'dispatching' or 'queued',created_at=index}
        end
        assert(book_db:cacheShelf(books))
        local finish_list,member_list,finish_get=Finish.list,Member.list,Finish.get
        local lookup,shelf=plugin.settings.book_title_lookup,plugin.shelf_regular
        local get_titles,show_status=plugin.library_db.getShelfTitles,ShelfState.show
        local selected,called
        Finish.list=function() return entries end
        Member.list=function() return {} end
        Finish.get=function(_,book_id) if book_id=='950600' then return entries[600] end end
        plugin.shelf_regular=nil
        plugin.settings.book_title_lookup=function() return function() end end
        plugin.library_db.getShelfTitles=function(_,ids)
            assert(tonumber(require('ffi').C.getpid())~=parent and not called and #ids==600)
            called=true
            return book_db:getShelfTitles(ids)
        end
        ShelfState.show=function(_,book_id) selected=book_id end
        assert(Changes.show(plugin))
        local menu=assert(plugin._offline_changes_menu)
        pump(function() return not menu._offline_worker end)
        assert(#menu.item_table==600)
        local item=menu.item_table[600]
        assert(not rawget(item,'text') and not rawget(item,'mandatory') and not rawget(item,'callback'))
        menu:onGotoPage(menu:getPageNumber(600));UI:forceRePaint()
        assert(item.text=='Synthetic cached book 600' and item.mandatory:find(tr('Needs review'),1,true))
        menu:onMenuSelect(item)
        pump(function() return not menu._offline_worker end)
        assert(selected=='950600' and not rawget(item,'callback') and not plugin._offline_changes_menu)
        Finish.list,Member.list,Finish.get=finish_list,member_list,finish_get
        plugin.settings.book_title_lookup,plugin.shelf_regular=lookup,shelf
        plugin.library_db.getShelfTitles,ShelfState.show=get_titles,show_status
    end
    local function offline_change(expected_before)
        clean_popups(reader);plugin.isNetworkConnected=function() return false end
        assert(plugin:showShelfState(id));row('Change cloud membership').callback()
        local dialog=assert(plugin._membership_offline_dialog)
        local old=writes();dialog.ok_callback()
        local queued=assert(require('weread.ui.membership_offline').get(plugin,id))
        assert(queued.before==expected_before and queued.desired~=expected_before and queued.phase=='queued')
        assert(writes()==old,'offline change sent before reconnect')
        local extra_member,extra_finish,member_queue,finish_queue
        local long_title=string.rep('合成长书名',15)
        if expected_before then
            member_queue=require('weread.lib.membership_queue_store'):new(plugin.library_db)
            finish_queue=require('weread.lib.finish_queue_store'):new(plugin.library_db)
            extra_member=assert(member_queue:put('987654321',false,true,nil,long_title))
            extra_finish=assert(finish_queue:put('987654322',false,true))
        end
        clean_popups(reader)
        if expected_before then check_large_queue() end
        local Changes=require('weread.ui.offline_changes')
        local Finish=require('weread.ui.finish_offline')
        local list,lookup=Finish.list,plugin.settings.book_title_lookup
        if expected_before then
            Finish.list=function(host)
                assert(tonumber(require('ffi').C.getpid())~=parent,'offline queue read blocked the reader')
                require('socket').sleep(.35)
                return list(host)
            end
            plugin.settings.book_title_lookup=function()
                assert(tonumber(require('ffi').C.getpid())~=parent,'local titles were read on the reader')
                return function(book_id)
                    assert(book_id=='987654322','a saved title triggered another lookup')
                    return '合成离线核对书'
                end
            end
            assert(Changes.show(plugin))
            local loading=assert(plugin._offline_changes_menu)
            local worker=assert(loading._offline_worker)
            assert(loading.item_table[1].text==tr('Loading offline changes…') and worker.job.pid~=parent)
            plugin:onSuspend()
            assert(not plugin._offline_changes_menu and not worker.job,'suspend left the offline list read running')
            plugin:onResume()
            assert(writes()==old,'opening the queue or waking offline sent a request')
        end
        assert(Changes.show(plugin))
        local changes=assert(plugin._offline_changes_menu)
        if expected_before then
            local heartbeat=false
            require('ui/uimanager'):nextTick(function() heartbeat=true end)
            pump(function() return heartbeat end)
            assert(changes._offline_worker,'the offline list read blocked other reader events')
        end
        pump(function() return not changes._offline_worker end)
        Finish.list,plugin.settings.book_title_lookup=list,lookup
        if expected_before then
            local saw_long,saw_finish=false,false
            for _,item in ipairs(changes.item_table) do
                saw_long=saw_long or item.text==long_title and item.mandatory:find(tr('Add to shelf'),1,true)~=nil
                saw_finish=saw_finish or item.text=='合成离线核对书' and item.mandatory:find(tr('Mark finished'),1,true)~=nil
            end
            assert(#changes.item_table==3 and saw_long and saw_finish,'mixed offline change list lost items or labels')
            shot('offline-changes')
            assert(member_queue:remove(extra_member) and finish_queue:remove(extra_finish))
        end
        local selected
        for _,item in ipairs(changes.item_table) do
            if item.text==queued.title and queued.title~='' and item.mandatory:find(tr('Pending sync'),1,true) then selected=item end
        end
        assert(selected and selected.mandatory:find(tr(expected_before and 'Remove from shelf' or 'Add to shelf'),1,true),
            'offline change was not visible by title and requested action')
        local saved_status=plugin.library_db.getShelfStatus
        local membership=require('weread.ui.membership_offline')
        local member_get=membership.get
        local read_status=0
        plugin.library_db.getShelfStatus=function(self,book_id)
            if book_id==id then
                assert(tonumber(require('ffi').C.getpid())~=parent,'selecting an offline change read status on the interface')
                read_status=read_status+1
                if expected_before then require('socket').sleep(.70) end
            end
            return saved_status(self,book_id)
        end
        membership.get=function(host,book_id)
            if book_id==id then
                assert(tonumber(require('ffi').C.getpid())~=parent and read_status==1,'selected membership was reread on the interface')
                read_status=read_status+1
            end
            return member_get(host,book_id)
        end
        selected.callback()
        assert(changes._offline_worker and not plugin._shelf_state_menu and not plugin.busy_message)
        if expected_before then
            local heartbeat=false;UI:nextTick(function() heartbeat=true end)
            pump(function() return heartbeat end)
            assert(changes._offline_worker and not plugin._shelf_state_menu)
            pump(function() return plugin.busy_message~=nil end)
            plugin.busy_message:onTapClose()
            assert(not changes._offline_worker and not plugin._shelf_state_menu and plugin._offline_changes_menu==changes)
            selected.callback()
        end
        pump(function() return not changes._offline_worker end)
        assert(plugin._shelf_state_menu and not plugin._offline_changes_menu and not plugin.busy_message)
        plugin.library_db.getShelfStatus=saved_status
        membership.get=member_get
        assert(row('In cloud bookshelf').mandatory:find(tr('Pending sync'),1,true),'selected offline status was not shown')
        assert(row('Saved cloud bookshelf state').mandatory==tr(expected_before and 'Yes' or 'No'),
            'prepared menu lost its saved cloud state')
        row('Change cloud membership').callback();assert(plugin._membership_offline_dialog).ok_callback()
        assert(not require('weread.ui.membership_offline').get(plugin,id) and writes()==old,
            'canceling saved change sent a request or left the intent')
        row('Change cloud membership').callback();assert(plugin._membership_offline_dialog).ok_callback()
        assert(require('weread.ui.membership_offline').get(plugin,id) and writes()==old,'offline change could not be saved again')
        clean_popups(reader)
        do
            plugin:onSuspend();plugin:onSuspend()
            plugin.isNetworkConnected=function() return true end;plugin:onNetworkConnected()
            local until_=require('socket').gettime()+.3
            pump(function() return require('socket').gettime()>=until_ end)
            local sleeping_entry=assert(require('weread.ui.membership_offline').get(plugin,id))
            assert(sleeping_entry.phase=='queued' and writes()==old and not plugin._membership_offline_sync,
                'sleeping reconnect started the offline membership change')
            if expected_before then plugin.isNetworkConnected=function() return false end end
            plugin:onResume()
        end
        plugin.isNetworkConnected=function() return true end
        local metadata,owner
        if expected_before then
            plugin:showBookshelf();owner=assert(plugin.shelf_view)
            request('/__control',{match='/book/info',delay=12,times=0})
            assert(plugin:refreshBookRecord({book_id=id,title='合成测试书籍'},nil,{automatic=true}))
            metadata=assert(plugin.book_metadata_context)
        end
        require('weread.ui.membership_offline').pump(plugin)
        local sync=assert(plugin._membership_offline_sync)
        assert(sync.job and not sync.job.claim,'membership preparation was not active')
        require('weread.ui.shelf_membership_write').open(plugin,id)
        local paused=assert(plugin._membership_offline_dialog)
        assert(not sync.job and plugin._offline_paused and plugin._offline_paused.membership,
            'cancelled membership preparation was not retained')
        local until_=require('socket').gettime()+.3
        pump(function() return require('socket').gettime()>=until_ end)
        assert(writes()==old,'membership write sent while its dialog was open')
        paused.cancel_callback()
        pump(function() return not require('weread.ui.membership_offline').get(plugin,id) end)
        present(id,not expected_before)
        assert(writes()==old+1 and not plugin.shelf_membership:pending(),'offline change did not sync exactly once')
        paused_preflights=paused_preflights+1
        if metadata then
            pump(function() return metadata.pending_shelf_redraw~=nil or plugin.shelf_view~=owner end)
            assert(metadata.shelf_snapshot_owner==owner and metadata.pending_shelf_redraw and plugin.shelf_view==owner,
                'offline shelf update interrupted pending metadata')
            pump(function() return not plugin.book_metadata_context end)
            local detail=assert(plugin._book_detail_view,'shelf update cancelled metadata')
            assert(plugin.shelf_view==owner,'shelf changed while metadata was loading')
            UI:close(detail);pump(function() return plugin.shelf_view~=owner end)
            request('/__control',{match='',delay=0,times=0})
            plugin:closeWeReadUI()
        end
    end
    offline_change(true);offline_change(false);plugin.isNetworkConnected=connected
    assert(paused_preflights==2,'both interrupted membership directions were not verified')

    local Membership=require('weread.ui.membership_offline')
    local function failed_preview(code,action)
        status(id)
        request('/__control',{match='/shelf/sync',times=1,status=code})
        row(action or 'Change cloud membership').callback()
        assert(plugin._shelf_membership_ui)
        pump(function() return not plugin._shelf_membership_ui end)
    end
    local prior_writes=writes()
    assert(plugin:isNetworkConnected())
    for _,code in ipairs({403,429}) do
        failed_preview(code)
        assert(not plugin._membership_offline_dialog and not Membership.get(plugin,id) and writes()==prior_writes,
            'access or rate-limit failure offered an offline change')
    end
    failed_preview(503)
    local canceled=assert(plugin._membership_offline_dialog)
    canceled.cancel_callback();canceled.ok_callback()
    assert(not Membership.get(plugin,id) and writes()==prior_writes,'cancelled outage confirmation saved a change')
    for _,previous in ipairs({true,false}) do
        present(id,previous)
        local prior_reads=count('/shelf/sync')
        failed_preview(503)
        local dialog=assert(plugin._membership_offline_dialog)
        assert(dialog.ok_text==tr('Save offline change') and not Membership.get(plugin,id)
            and not plugin.shelf_membership:pending() and count('/shelf/sync')==prior_reads+1)
        dialog.ok_callback()
        local entry=assert(Membership.get(plugin,id))
        local retry=assert(plugin._membership_offline_retry)
        assert(entry.before==previous and entry.desired~=previous and entry.phase=='queued' and retry.id==entry.id
            and retry.attempts==1 and count('/shelf/sync')==prior_reads+1 and writes()==prior_writes,
            'service outage did not save the requested state locally before retrying')
        local timer=assert(retry.timer)
        UI:unschedule(timer);UI:nextTick(timer)
        pump(function() return not Membership.get(plugin,id) end)
        prior_writes=prior_writes+1
        assert(writes()==prior_writes and not plugin._membership_offline_retry and not plugin.shelf_membership:pending())
        present(id,not previous)
    end

    -- The shelf's direct hold shortcut must refresh the underlying shelf only
    -- after its owned status menu closes, while retaining normal write guards.
    local before=writes();clean_popups(reader);plugin:showBookshelf();UI:forceRePaint()
    local owner=assert(plugin.shelf_view);local index
    for i,book in ipairs(owner.books) do if tostring(book.bookId or book.book_id)==id then index=i;break end end
    local cell=assert(index and owner._item_rows[index]);local gesture_event=require('ui/event')
    local pos=require('ui/geometry'):new{x=cell.dimen.x+math.floor(cell.dimen.w/2),y=cell.dimen.y+math.floor(cell.dimen.h/2)}
    assert(cell:handleEvent(gesture_event:new('Gesture',{ges='hold',pos=pos})))
    local dialog=assert(owner._shelf_popup)
    assert(cell:handleEvent(gesture_event:new('Gesture',{ges='hold_release',pos=pos})))
    local shortcut
    for _,buttons in ipairs(dialog.buttons) do for _,button in ipairs(buttons) do
        if button.text==tr('Change cloud membership') then shortcut=button end
    end end
    assert(shortcut);shortcut.callback()
    pump(function() return plugin._shelf_membership_ui and plugin._shelf_membership_ui.dialog end)
    local view=plugin._shelf_membership_ui.dialog
    assert(view.ok_text==tr('Remove from cloud bookshelf') and writes()==before)
    confirm(view);present(id,false);assert(writes()==before+1 and plugin.shelf_view==owner)
    local notice=UI:getTopmostVisibleWidget();if notice~=plugin._shelf_state_menu then UI:close(notice) end
    UI:close(assert(plugin._shelf_state_menu));pump(function() return plugin.shelf_view and plugin.shelf_view~=owner end)
    for _,book in ipairs(plugin.shelf_view.books) do assert(tostring(book.bookId or book.book_id)~=id,'removed book remains on shelf') end
    owner=plugin.shelf_view
    plugin:showBookMenu{book_id=id,title='合成测试书籍',chapters={}}
    local detail=assert(plugin._book_detail_view);local add
    for _,button in ipairs(detail._action_buttons) do if button.text==tr('Change cloud membership') then add=button end end
    assert(add);add.callback()
    local active=assert(plugin._shelf_membership_ui);add.callback()
    assert(plugin._shelf_membership_ui==active,'repeated detail action cancelled the in-flight check')
    pump(function() return plugin._shelf_membership_ui and plugin._shelf_membership_ui.dialog end)
    view=plugin._shelf_membership_ui.dialog
    assert(view.ok_text==tr('Add to cloud bookshelf'));confirm(view);present(id,true)
    notice=UI:getTopmostVisibleWidget();if notice~=plugin._shelf_state_menu then UI:close(notice) end
    UI:close(assert(plugin._shelf_state_menu));detail:onClose()
    add.callback()
    assert(not plugin._shelf_membership_ui and not plugin._shelf_state_menu and writes()==before+2,
        'closed detail retained an active shelf shortcut')
    pump(function() return plugin.shelf_view and plugin.shelf_view~=owner end)
    local added=false;for _,book in ipairs(plugin.shelf_view.books) do if tostring(book.bookId or book.book_id)==id then added=true end end
    assert(added,'returning from details did not refresh the added book')
    assert(writes()==before+2,'shortcut round trip did not write once per confirmed change')

    before=writes();view=preview()
    assert(view.ok_text==tr('Remove from cloud bookshelf') and writes()==before,'preview inferred stale membership or posted')
    shot('shelf-membership-remove-confirmation');confirm(view)
    assert(writes()==before+1 and not plugin.shelf_membership:pending());present(id,false)
    clean_popups(reader);shot('shelf-membership-removed')
    view=preview();assert(view.ok_text==tr('Add to cloud bookshelf'));shot('shelf-membership-add-confirmation');confirm(view)
    present(id,true);assert(writes()==before+2)

    before=writes();view=preview();view.cancel_callback()
    assert(not plugin._shelf_membership_ui and writes()==before and not plugin.shelf_membership:pending(),'declined preview sent or reserved a write')
    view=preview();UI:close(assert(plugin._shelf_state_menu));view.ok_callback()
    assert(not plugin._shelf_membership_ui and not plugin.shelf_membership.preview and writes()==before,'closing the status window retained its confirmation')
    for _i,event in ipairs({'close','suspend','account'}) do
        view=preview()
        if event=='close' then plugin:closeWeReadUI()
        elseif event=='suspend' then plugin:onSuspend();plugin:onResume()
        else plugin:onWeReadAccountChanged() end
        view.ok_callback()
        assert(not plugin._shelf_membership_ui and not plugin.shelf_membership.job and writes()==before,'late confirmation survived '..event)
        if event~='close' then
            plugin.progress_sync:on_reader_ready();pump(function() return plugin.source_position:current() and plugin.progress_sync.current_book_id==id end)
            clean_popups(reader);assert(plugin:onWeReadSyncProgress());pump(function() return not plugin.progress_sync.pulling end)
            assert(plugin.progress_sync.verified)
        end
    end
    -- Suspend and explicit sync intentionally checkpoint the current position.
    -- Compare subsequent membership-only operations against that fresh state.
    local state_bytes=raw(state_path)

    request('/__control',{shelf_membership_mode='noack'})
    view=preview();confirm(view)
    assert(writes()==before+1 and plugin.shelf_membership:pending(),'unknown receipt lost its durable intent')
    local queue=require('weread.ui.membership_offline').queue(plugin)
    assert(queue:transition(assert(queue:put(id,true,false)),'dispatching'))
    clean_popups(reader);shot('shelf-membership-unconfirmed')
    plugin.shelf_membership:cancel();plugin.shelf_membership=Service:new{settings=plugin.settings,client=plugin.client,scheduler=UI}
    local accepted,why=plugin.shelf_membership:prepare(id,function() return true end,function() error('pending write replayed') end)
    assert(not accepted and why=='pending' and writes()==before+1,'new service replayed uncertain membership')
    request('/__control',{shelf_membership_mode='plain'})
    failed_preview(503,'Check pending bookshelf change')
    assert(not plugin._membership_offline_dialog and queue:get(id).phase=='dispatching' and writes()==before+1,
        'outage during a pending check offered to save or resend the possible write')
    clean_popups(reader)
    assert(require('weread.ui.offline_changes').show(plugin))
    local changes=assert(plugin._offline_changes_menu)
    pump(function() return not changes._offline_worker end)
    local pending_item
    for _,item in ipairs(changes.item_table) do
        local record=item.offline_record
        if record and record.kind=='membership' and record.value.book_id==id then
            assert(not pending_item and record.journal,'a sent queue entry duplicated its journal')
            pending_item=item
        end
    end
    assert(pending_item and pending_item.mandatory:find(tr('Needs review'),1,true))
    changes:onMenuSelect(pending_item)
    pump(function() return plugin._shelf_state_menu end)
    row('Check pending bookshelf change').callback()
    pump(function() return plugin._shelf_membership_ui and plugin._shelf_membership_ui.dialog end)
    view=plugin._shelf_membership_ui.dialog
    assert(view.ok_text==tr('Accept current shelf state'));shot('shelf-membership-pending-check');confirm(view)
    assert(not plugin.shelf_membership:pending() and writes()==before+1);present(id,false)
    local remaining,reason=queue:get(id)
    assert(not remaining and not reason,'verified removal left the offline request blocking the queue')
    assert(queue:transition(assert(queue:put(id,true,false)),'dispatching'))
    status(id);row('Check pending bookshelf change').callback()
    pump(function() return plugin._offline_shelf_check and plugin._offline_shelf_check.dialog end)
    assert(queue:get(id).phase=='dispatching' and writes()==before+1)
    plugin._offline_shelf_check.dialog.ok_callback()
    assert(not plugin._offline_shelf_check and not queue:get(id) and not plugin.shelf_membership:pending()
        and writes()==before+1,'read-only check of a removal changed the cloud or left a stale local claim')
    present(id,false)
    view=preview();confirm(view);present(id,true)

    before=writes();view=preview();confirm(view);present(id,false)
    view=preview();request('/__control',{empty_shelf=true});confirm(view)
    assert(writes()==before+1 and not plugin.shelf_membership:pending(),'changed full preflight sent an add')
    request('/__control',{empty_shelf=false});view=preview();confirm(view);present(id,true)

    before=writes();request('/__control',{match='/shelf/delete',times=1,status=429})
    view=preview();confirm(view)
    assert(plugin.shelf_membership:pending() and writes()==before+1,'HTTP rejection renewed/replayed or lost intent')
    view=preview(nil,true);confirm(view);present(id,true)
    assert(writes()==before+1 and not plugin.shelf_membership:pending(),'readonly rejected-write resolution resent data')

    before=writes();request('/__control',{match='/shelf/delete',times=0,delay=.4})
    view=preview();view.ok_callback()
    pump(function() return (request('/__state').active_requests['https://i.weread.qq.com/shelf/delete'] or 0)>0 end)
    local pid=assert(plugin.shelf_membership.worker.job).pid
    assert(plugin.busy_message);plugin.busy_message:onAnyKeyPressed()
    pump(function() return require('ffi/util').isSubProcessDone(pid) and (request('/__state').active_requests['https://i.weread.qq.com/shelf/delete'] or 0)==0 end)
    request('/__control',{match='',times=0,delay=0})
    assert(plugin.shelf_membership:pending() and not plugin.shelf_membership.job,'cancelled possible dispatch was forgotten')
    view=preview(nil,true);confirm(view);present(id,false)
    assert(writes()==before+1,'cancelled write was automatically replayed')
    view=preview();confirm(view);present(id,true)

    local db=assert(plugin.library_db:open())
    db:execsql([[CREATE TRIGGER reject_membership_cache BEFORE INSERT ON shelf_state
        WHEN NEW.name='membership_snapshot' BEGIN SELECT RAISE(ABORT,'synthetic save failure'); END]])
    db:close()
    before=writes();view=preview();confirm(view)
    assert(writes()==before+1 and not plugin.shelf_membership:pending(),'confirmed cloud change was repeated after local save failure')
    present(id,true)
    db=assert(plugin.library_db:open());db:execsql('DROP TRIGGER reject_membership_cache');db:close()
    status();row('Refresh shelf status').callback()
    pump(function() return plugin._shelf_state_menu and not plugin.shelf_refreshing end);present(id,false)
    view=preview();confirm(view);present(id,true)

    local absent='900099';assert(plugin.library_db:putBook({bookId=absent,title='合成待加入书籍'}))
    before=writes();view=preview(absent);assert(view.text:find('合成待加入书籍',1,true));confirm(view);present(absent,true)
    view=preview(absent);confirm(view);present(absent,false);assert(writes()==before+2)
    assert(Crypto.sha256_hex(raw(path))==file_hash and raw(state_path)==state_bytes and reader.document:getXPointer()==origin,
        'membership changes replaced cached content, checkpoint or native position')
    assert(count('/web/book/read')==data_before and count('/login')+count('/web/login/renewal')==auth_before,
        'membership operations reported progress or renewed authentication')
    local recovery=dofile(debug.getinfo(1,'S').source:match('^@(.*/)')..'shelf_membership_recovery_smoke.lua')(
        reader,plugin,pump,clean_popups,{request=request,count=count,writes=writes,preview=preview,confirm=confirm,present=present,id=id})
    assert(Crypto.sha256_hex(raw(path))==file_hash and raw(state_path)==state_bytes and reader.document:getXPointer()==origin
        and count('/web/book/read')==data_before,'membership recovery replaced reading state or reported progress')
    plugin.client.request=original_request;clean_popups(reader)
    local output=assert(io.open(assert(os.getenv('WEREAD_EVIDENCE'))..'/shelf-membership-write-result.json','wb'))
    output:write(Json.encode{result='PASS',synthetic_only=true,native_confirmations=true,worker_http=true,durable_intent_before_http=true,
        paused_preflights_resumed=paused_preflights,connected_outage_changes_deferred_and_synced_once=true,
        connected_outage_unconfirmed_rate_limited_and_forbidden_guarded=true,
        single_book_remove_add_readback=true,absent_book_add_remove=true,preview_cancel_no_post=true,lifecycle_late_confirmation_cancelled=true,
        status_window_close_cancels_confirmation=true,
        unknown_receipt_retained=true,fresh_service_no_replay=true,explicit_readonly_pending_resolution=true,
        changed_full_preflight_no_post=true,http429_no_retry_or_renewal=true,possible_dispatch_cancel_reaped=true,
        confirmed_cloud_local_cache_failure_no_repost=true,cache_checkpoint_and_native_location_preserved=true,
        progress_and_authentication_posts_during_original_cases=0,recovery=recovery,real_account_requests_attempted=0});output:close()
end
