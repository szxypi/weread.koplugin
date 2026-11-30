-- Native statistics/My page through real HTTP, memory workers, UI and SQLite.
return function(plugin,count,flush_tasks,home,pump_until)
    local UIManager=require("ui/uimanager")
    local Screen=require("device").screen
    local Stats=require("weread.lib.read_stats")
    local http,ltn12,socket=require("socket.http"),require("ltn12"),require("socket")
    local settings,client=plugin.settings,plugin.client
    local old_key=settings:get("api_key")
    settings:set("api_key","");settings:flush()
    local function mock(path,value)
        local body=value and client:json_encode(value)
        local chunks={}
        local _,code=http.request{url=settings.mock_endpoint..path,proxy=settings.mock_endpoint,method=body and "POST" or "GET",
            source=body and ltn12.source.string(body),sink=ltn12.sink.table(chunks),
            headers=body and {["content-type"]="application/json",["content-length"]=#body} or nil}
        assert(code==200)
        return client:json_decode(table.concat(chunks))
    end
    local function control(value) mock('/__control',value) end
    local function active()
        for url in pairs(mock('/__state').active_requests) do if url:find('/readdata/detail',1,true) then return true end end
        return false
    end
    local function wait() flush_tasks();pump_until(function() return not plugin.profile_request and not plugin.statistics_request end) end
    local function paint(name,view)
        UIManager:forceRePaint();Screen:shot(home.."/../evidence/"..name..".png")
        assert(view[1]:getSize().h==Screen:getHeight() and view[1]:getSize().w<=Screen:getWidth(),"statistics viewport exceeds screen")
    end
    local writes=count("/web/book/read")
    local gateway=count("/api/agent/gateway","/readdata/detail")
    local posts=count("/login","native_renewal")
    plugin:closeWeReadUI();plugin:showProfile();wait()
    local profile=assert(plugin._profile_view)
    assert(profile.data.has_data and #profile._calendar_cells>=28 and plugin.library_db:getProfileState("statistics").source_kind=="native",
        "keyless native profile did not persist/render calendar")
    paint("native-statistics-profile",profile)
    profile._profile_buttons[1].callback();flush_tasks()
    local goal=assert(plugin._profile_goal_dialog)
    goal:setInputText("45");goal.buttons[1][2].callback();flush_tasks()
    assert(plugin._profile_view.data.goal_minutes==45,"keyless local reading goal failed")
    plugin._profile_view._profile_buttons[2].callback();wait()
    for _,mode in ipairs({"monthly","weekly","annually","overall"}) do
        if mode~="monthly" then plugin:loadReadStats(mode,nil,plugin._read_stats_view);wait() end
        assert(plugin._read_stats_view.data.mode==mode and plugin._read_stats_view.data.source_kind=="native","statistics mode lost native access")
        paint("native-statistics-"..mode,plugin._read_stats_view)
    end
    local previous=Stats.shift_period("monthly",Stats.period_start("monthly",os.time()),-1)
    plugin:loadReadStats("monthly",previous,plugin._read_stats_view);wait()
    assert(plugin._read_stats_view.data.base_time==previous and plugin._read_stats_view.data.allow_next,"historical native month not normalized")
    local reads=count("/readdata/detail")
    plugin:closeWeReadUI()
    local connected=plugin.isNetworkConnected
    plugin.isNetworkConnected=function() return false end
    plugin:loadReadStats("monthly",previous)
    assert(plugin._read_stats_view and plugin._read_stats_view.data.cached and plugin._read_stats_view.data.base_time==previous
        and count("/readdata/detail")==reads,"offline exact-period cache fetched or lost statistics")
    paint("native-statistics-offline",plugin._read_stats_view)
    plugin:closeWeReadUI()
    local other=require("weread.lib.library_db"):new{data_dir=settings.data_dir,get=function(_self,key,default)
        if key=="account" then return {user_vid="90009999"} end
        return default
    end}
    assert(other:databasePath()~=plugin.library_db:databasePath() and not other:getProfileState("statistics")
        and not other:getProfileState("reading-statistics:monthly:"..previous),"statistics SQLite cache crossed accounts")
    plugin.isNetworkConnected=connected
    plugin:showProfile();wait()
    control{match="/readdata/detail",times=1,status=401,delay=0}
    plugin:refreshProfile(false);wait()
    assert(plugin.library_db:getProfileState("statistics").source_kind=="native" and count("/login","native_renewal")==posts+1,
        "native profile 401 did not renew and replace whole snapshot")
    control{match="/readdata/detail",times=1,status=401,delay=0}
    plugin:loadReadStats("weekly");wait()
    assert(plugin._read_stats_view.data.source_kind=="native" and count("/login","native_renewal")==posts+2,
        "detailed statistics 401 did not recover once")
    local month_key="reading-statistics:monthly:"..Stats.period_start("monthly",os.time())
    plugin:loadReadStats("monthly",nil,plugin._read_stats_view);wait()
    local stable=plugin.library_db:getProfileState(month_key)
    stable.fetched_at=1000;assert(plugin.library_db:putProfileState(month_key,stable))
    control{match="/readdata/detail",times=1,status=429,delay=0}
    plugin:loadReadStats("monthly",nil,plugin._read_stats_view);wait()
    assert(plugin._read_stats_view.data.cached and plugin.library_db:getProfileState(month_key).fetched_at==1000
        and count("/login","native_renewal")==posts+2,"rate limiting overwrote cache or renewed")

    -- Both statistics paths are real children; suspend cleans their owners.
    plugin:closeWeReadUI()
    local snapshot=plugin.library_db:getProfileState("statistics")
    snapshot.fetched_at=1000;assert(plugin.library_db:putProfileState("statistics",snapshot))
    do
        local dns_probe=plugin.isNetworkOnline
        plugin.isNetworkOnline=function() error('statistics used a synchronous Internet check') end
        control{match="/readdata/detail",times=0,delay=1.0}
        local visible=plugin:showProfile()
        pump_until(function() return plugin.profile_request and active() end)
        plugin.isNetworkConnected=function() return false end
        plugin:onNetworkDisconnected()
        assert(plugin._profile_view==visible and not plugin.profile_request and not plugin.profile_worker.job
            and visible.data.fetched_at==1000,'disconnect changed the cached My page')
        pump_until(function() return not active() end)
        plugin:closeWeReadUI()
        plugin:loadReadStats('monthly')
        visible=assert(plugin._read_stats_view)
        plugin.isNetworkConnected=connected
        plugin:loadReadStats('weekly',nil,visible)
        pump_until(function() return plugin.statistics_request and active() end)
        plugin.isNetworkConnected=function() return false end
        plugin:onNetworkDisconnected()
        assert(not plugin.statistics_request and not plugin.statistics_worker.job and not plugin.busy_message
            and plugin._read_stats_view~=visible and plugin._read_stats_view.data.cached
            and plugin._read_stats_view.data.mode=='weekly','disconnect did not open the requested saved period')
        pump_until(function() return not active() end)
        plugin.isNetworkConnected,plugin.isNetworkOnline=connected,dns_probe
        assert(plugin.library_db:getProfileState("statistics").fetched_at==1000
            and plugin.library_db:getProfileState(month_key).fetched_at==1000)
        plugin:closeWeReadUI()
        print('PASS: disconnect dropped My/calendar HTTP and reopened exactly the requested cached statistics period')
    end
    control{match="/readdata/detail",times=0,delay=0.6}
    local online=plugin.isNetworkOnline
    plugin.isNetworkOnline=function() error('cached profile attempted synchronous Internet check') end
    local cached_profile=plugin:showProfile()
    assert(cached_profile.data.has_data and cached_profile.data.cached and cached_profile.data.fetched_at==1000,
        'cached statistics did not display before the background refresh')
    plugin.isNetworkOnline=online
    plugin:loadReadStats("monthly")
    pump_until(function() return plugin.profile_worker.job and plugin.statistics_worker.job end)
    local heartbeat=false;UIManager:scheduleIn(0.1,function() heartbeat=true end)
    pump_until(function() return heartbeat end)
    assert(plugin.profile_request and plugin.statistics_request,"statistics HTTP blocked the UI heartbeat")
    plugin:onSuspend()
    assert(not plugin.profile_request and not plugin.statistics_request and not plugin.profile_worker.job
        and not plugin.statistics_worker.job and not plugin.busy_message,"suspend retained statistics children/busy state")
    control{match="",times=0,delay=0};plugin:onResume()
    local deadline=socket.gettime()+0.7
    while socket.gettime()<deadline do flush_tasks();socket.sleep(0.01) end
    assert(plugin.library_db:getProfileState(month_key).fetched_at==1000
        and plugin.library_db:getProfileState("statistics").fetched_at==1000,"cancelled statistics updated SQLite cache")
    assert(count("/api/agent/gateway","/readdata/detail")==gateway,"healthy keyless native statistics used gateway")
    assert(count("/web/book/read")==writes,"statistics uploaded reading state")
    plugin:closeWeReadUI();settings:set("api_key",old_key);settings:flush()
    print("PASS: keyless native My/calendar/goal -> 4 statistics tabs/history -> scoped SQLite/offline exact period -> 401 once/429 cache -> responsive children and actual suspend/no late writes")
end
