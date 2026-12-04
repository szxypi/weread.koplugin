-- Exercise the reader's bounded checkpoint timer with the actual UI clock.
return function(reader,host,stage,evidence,set_connected)
    local UI,socket,json=require('ui/uimanager'),require('socket'),require('json')
    local Location=require('weread.lib.native_account_location')
    local Mapper=require('weread.lib.position_mapper')
    local SourceView=require('weread.lib.source_view')
    local late_source=os.getenv('WEREAD_CHECKPOINT_LATE_SOURCE')=='1'
    local cancel_unsent=os.getenv('WEREAD_CHECKPOINT_CANCEL_UNSENT')=='1'
    local session=assert(host._native_account_location)
    local txt=os.getenv('WEREAD_TEST_CONTENT_FORMAT')=='txt'
    local format=(session.id:sub(1,3)=='CB_' and 'imported ' or 'ordinary ')..(txt and 'TXT' or 'EPUB')
    local key='weread_account_locations'
    local marker=evidence..'/offline-reading-crash-ready.json'
    local function wait(predicate,deadline)
        while not predicate() do
            assert(socket.gettime()<deadline,'offline reading checkpoint timed out')
            UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
        end
    end
    local function map_point()
        local map=session.config:readSetting(key)
        local entry=map and map.entries[session.owner]
        return entry and entry.xpointer
    end
    local function check_position(expected)
        local saved=assert(host.settings:get_book(session.id))
        assert(saved.pending_upload_account==session.owner
            and Mapper.same_position(saved.pending_upload_position,expected)
            and Mapper.same_position(saved.last_local_position,expected),'offline plugin position was not retained')
        if late_source or txt and cancel_unsent then
            local source=assert(saved.pending_upload_position.source_position,'pending position lost the original source')
            if txt then assert(source.basis=='raw_txt_utf16','TXT checkpoint used an estimated source basis') end
            assert(SourceView.matches_point(saved.pending_upload_position.source_view,session.owner,source)
                and source.file_id==expected.source_position.file_id
                and source.chapter_uid==expected.source_position.chapter_uid
                and source.chapter_offset==expected.source_position.chapter_offset,
                'saved pending source does not match the native page')
        end
    end
    local function check_cancelled(expected)
        local saved=assert(host.settings:get_book(session.id))
        assert(not saved.pending_upload_position and not saved.unsent_local_position and saved.cancelled_local_position,
            'the cancelled position was recreated or its durable protection was lost')
        assert(Mapper.same_position(saved.last_local_position,expected),'cancelling the intent changed the saved local page')
    end
    local function cancel_in_inventory(expected)
        local tr=require('weread.lib.i18n').tr
        assert(require('weread.ui.offline_changes').show(host))
        local menu=assert(host._offline_changes_menu)
        wait(function() return not menu._offline_worker end,socket.gettime()+10)
        menu:onLeftButtonHold()
        wait(function() return menu._shelf_popup and not menu._offline_worker end,socket.gettime()+15)
        local positions=menu._shelf_popup
        local selected
        for _,item in ipairs(positions.item_table) do
            local row=item.position
            local expected_uid=txt and expected.source_position.chapter_uid or tostring(expected.chapter_uid)
            if row and row.book_id==session.id and row.chapter_uid==expected_uid
                and row.checkpoint_cancel_id then
                selected=item
                break
            end
        end
        assert(selected,'the actual offline checkpoint did not offer cancellation')
        positions:onGotoPage(positions:getPageNumber(selected.position_index))
        positions:onMenuSelect(selected)
        local confirmation=assert(positions._shelf_popup)
        if selected.position.resume_stamp then
            assert(confirmation.ok_text==tr('Continue on this device'),'cancellation hid the existing local resume action')
            local cancel
            for _,buttons in ipairs(confirmation.other_buttons or {}) do
                for _,button in ipairs(buttons) do
                    if button.text==tr('Cancel unsent change') then cancel=button.callback end
                end
            end
            assert(cancel,'the pending-position actions did not offer cancellation')()
            confirmation=assert(positions._shelf_popup)
        end
        assert(confirmation.ok_text==tr('Cancel unsent change'))
        confirmation.ok_callback()
        wait(function() return not menu._offline_worker end,socket.gettime()+15)
        host:closeWeReadUI()
        check_cancelled(expected)
    end
    assert(not host:isNetworkConnected() and session.allowed and session.auth)
    if stage=='verify' then
        local file=assert(io.open(marker,'rb'))
        local expected=json.decode(file:read('*a'));file:close()
        assert(map_point()==expected.xpointer and reader.document:isXPointerInCurrentPage(expected.xpointer),
            'reopen did not restore the saved native page')
        wait(function() return host.progress_sync.local_position~=nil end,socket.gettime()+10)
        if cancel_unsent then
            local sync=host.progress_sync
            check_cancelled(expected.position)
            if txt then
                local source=sync.get_source_position
                sync.get_source_position=function() return nil end
                sync.dirty=true
                sync:checkpoint_for_lifecycle('save_settings')
                check_cancelled(expected.position)
                sync.get_source_position=source
                wait(function()
                    local current=sync:capture_local(true)
                    return current and require('weread.ui.read_resume').same_position(
                        current.source_position,expected.position.source_position)
                end,socket.gettime()+10)
            end
            sync:checkpoint_for_lifecycle('save_settings')
            check_cancelled(expected.position)
            local page=reader:getCurrentPage()
            -- The cover has no verified source coordinate.
            reader.rolling:onGotoPage(page>2 and page-1 or page+1)
            local moved
            wait(function()
                moved=sync:capture_local(true)
                return moved and moved.source_position and not require('weread.ui.read_resume').same_position(
                    moved.source_position,expected.position.source_position)
            end,socket.gettime()+10)
            assert(sync:checkpoint_local('timed_reading'))
            check_position(moved)
            assert(host.settings:get_book(session.id).unsent_local_position,
                'moving to a new page did not create a new cancellable intent')
            print('PASS: '..format..' cancellation survived SIGKILL and same-page saves; new movement still queues a position')
            return
        end
        check_position(expected.position)
        if late_source then
            local Pending=require('weread.lib.pending_reading_positions')
            local inventory=assert(Pending.read(host,session.owner))
            local selected
            for _,row in ipairs(inventory.rows) do
                if row.book_id==session.id and row.kind=='pending' then
                    selected=row
                    break
                end
            end
            local target=Pending.resume_position(host,session.owner,assert(selected,'the timed position was not in the offline list'))
            local book=assert(host.settings:get_book(session.id))
            local version=require('weread.lib.book_file_identity').version(book.bookVersion)
            if version==0 or expected.position.source_position.book_version==version then
                assert(require('weread.ui.read_resume').same_position(target,expected.position.source_position),
                    'the timed checkpoint was not available for locally resuming a pending position')
            else
                assert(not target,'pending position opened a different or unverified edition')
            end
        end
        assert(not host.progress_sync.verified and not host.progress_sync.uploading,'offline checkpoint enabled cloud sync')
        print('PASS: '..format..' reader restored the timed page and local intent after SIGKILL')
        return
    end

    assert(stage=='save')
    wait(function() return host.progress_sync.local_position~=nil end,socket.gettime()+10)
    Location.cancel_checkpoint(host)
    if cancel_unsent then
        local saved=assert(host.settings:get_book(session.id))
        assert(not saved.source_dispatch and not saved.cancelled_local_position
            and saved.pending_upload_reason~='upload_readback_unconfirmed','fixture started with a prior dispatch')
        if saved.pending_upload_position and not saved.unsent_local_position then
            -- Cached-resume setup seeded a pending position to test precedence.
            -- Start this separate test with only its real offline movement.
            assert(host.settings:patch_reading_state(session.id,{
                pending_upload_position=false,pending_upload_reason=false,pending_upload_account=false,
            },true))
        end
    end
    if os.getenv('WEREAD_CHECKPOINT_SERVICE_UNAVAILABLE')=='1' then
        -- The isolated supervisor sends the Web progress read an HTTP 503.
        host.settings:set('api_key','')
        set_connected(true)
        assert(host.progress_sync:sync_now())
        wait(function() return not host.progress_sync.pulling end,socket.gettime()+10)
        assert(host:isNetworkConnected() and host.progress_sync.state=='error' and not host.progress_sync.verified,
            'synthetic progress outage did not leave a connected, unverified reader')
    end
    local prior,old_page=map_point(),reader:getCurrentPage()
    local count=reader.document:getPageCount()
    assert(count>1)
    local new_page=old_page==count and 1 or count
    local sync=host.progress_sync
    local original_checkpoint,original_source=sync.checkpoint_local,sync.get_source_position
    local attempts=0
    sync.checkpoint_local=function(self,reason,...)
        if reason=='timed_reading' then
            attempts=attempts+1
            if attempts==1 then
                if not late_source then return end
                -- Force the real local capture to be temporarily unavailable
                -- after a page turn, as if its worker had not delivered yet.
                sync.get_source_position=function() return nil end
                sync.source_state='preparing'
            end
        end
        return original_checkpoint(self,reason,...)
    end
    local started=socket.gettime()
    reader.rolling:onGotoPage(new_page)
    local task=assert(session.checkpoint_task,'page turn did not schedule an offline checkpoint')
    reader.rolling:onGotoPage(old_page);reader.rolling:onGotoPage(new_page)
    assert(session.checkpoint_task==task and map_point()==prior,'rapid turns wrote or deferred the pending checkpoint')
    local point=assert(host.progress_sync:capture_local(true))
    if txt and cancel_unsent then
        wait(function()
            point=host.progress_sync:capture_local(true)
            return point and point.source_position and point.source_position.basis=='raw_txt_utf16'
                and SourceView.matches_point(point.source_view,session.owner,point.source_position)
        end,started+10)
    end
    wait(function() return attempts>0 end,started+80)
    local first_saved=assert(map_point())
    assert(attempts==1 and session.checkpoint_task==task and first_saved~=prior
        and reader.document:isXPointerInCurrentPage(first_saved),'temporary failure or late source did not queue a retry')
    if late_source then
        local provisional=assert(host.settings:get_book(session.id).pending_upload_position)
        assert(not provisional.source_position,'the initial checkpoint did not exercise an unfinished source')
        sync.get_source_position=original_source
        point=assert(sync:capture_local(true))
        assert(point.source_position,'the real source worker did not finish while the first callback waited')
        sync.source_state='ready'
    end
    wait(function() return session.checkpoint_task==nil end,started+92)
    local anchor=assert(map_point())
    assert(attempts==2 and socket.gettime()-started>=24 and socket.gettime()-started<59
        and anchor==first_saved and reader.document:isXPointerInCurrentPage(anchor),
        'the automatic retry did not save the latest page')
    check_position(point)
    if cancel_unsent then
        cancel_in_inventory(point)
        assert(reader.document:isXPointerInCurrentPage(anchor),'cancellation moved the live reader')
        sync:checkpoint_for_lifecycle('save_settings')
        check_cancelled(point)
    end
    local file=assert(io.open(marker..'.tmp','wb'))
    assert(file:write(json.encode{xpointer=anchor,position=point}));assert(file:close())
    assert(os.rename(marker..'.tmp',marker))
    -- Keep the document open until the test supervisor kills this session.
    wait(function() return false end,socket.gettime()+30)
end
