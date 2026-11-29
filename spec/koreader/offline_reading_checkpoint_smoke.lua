-- Exercise the ordinary reader's minute timer with the actual UI clock.
return function(reader,host,stage,evidence)
    local UI,socket,json=require('ui/uimanager'),require('socket'),require('json')
    local Location=require('weread.lib.native_account_location')
    local Mapper=require('weread.lib.position_mapper')
    local session=assert(host._native_account_location)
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
    end
    assert(not host:isNetworkConnected() and session.allowed and session.auth)
    if stage=='verify' then
        local file=assert(io.open(marker,'rb'))
        local expected=json.decode(file:read('*a'));file:close()
        assert(map_point()==expected.xpointer and reader.document:isXPointerInCurrentPage(expected.xpointer),
            'reopen did not restore the saved native page')
        wait(function() return host.progress_sync.local_position~=nil end,socket.gettime()+10)
        check_position(expected.position)
        assert(not host.progress_sync.verified and not host.progress_sync.uploading,'offline checkpoint enabled cloud sync')
        print('PASS: ordinary cached reader restored the timed page and local intent after SIGKILL')
        return
    end

    assert(stage=='save')
    wait(function() return host.progress_sync.local_position~=nil end,socket.gettime()+10)
    Location.cancel_checkpoint(host)
    if os.getenv('WEREAD_CHECKPOINT_SERVICE_UNAVAILABLE')=='1' then
        -- The isolated supervisor sends the Web progress read an HTTP 503.
        host.settings:set('api_key','')
        host.isNetworkConnected=function() return true end
        host.isNetworkOnline=host.isNetworkConnected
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
    local original_checkpoint,attempts=sync.checkpoint_local,0
    sync.checkpoint_local=function(self,reason,...)
        if reason=='timed_reading' then
            attempts=attempts+1
            if attempts==1 then return end
        end
        return original_checkpoint(self,reason,...)
    end
    local started=socket.gettime()
    reader.rolling:onGotoPage(new_page)
    local task=assert(session.checkpoint_task,'page turn did not schedule an offline checkpoint')
    reader.rolling:onGotoPage(old_page);reader.rolling:onGotoPage(new_page)
    assert(session.checkpoint_task==task and map_point()==prior,'rapid turns wrote or deferred the pending checkpoint')
    local point=assert(host.progress_sync:capture_local(true))
    wait(function() return attempts>0 end,started+80)
    local first_saved=assert(map_point())
    assert(attempts==1 and session.checkpoint_task==task and first_saved~=prior
        and reader.document:isXPointerInCurrentPage(first_saved),'temporary failure did not keep the native page and queue a retry')
    wait(function() return session.checkpoint_task==nil end,started+92)
    local anchor=assert(map_point())
    assert(attempts==2 and socket.gettime()-started>=74 and anchor==first_saved and reader.document:isXPointerInCurrentPage(anchor),
        'the automatic retry did not save the latest page')
    check_position(point)
    local file=assert(io.open(marker..'.tmp','wb'))
    assert(file:write(json.encode{xpointer=anchor,position=point}));assert(file:close())
    assert(os.rename(marker..'.tmp',marker))
    -- Keep the document open until the test supervisor kills this session.
    wait(function() return false end,socket.gettime()+30)
end
