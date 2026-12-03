-- Detailed statistics use cancellable memory workers and scoped SQLite cache.
local Source=require("weread.lib.statistics_source")
local Data=require("weread.lib.statistics_data")
local Stats=require("weread.lib.read_stats")
local Recovery=require("weread.lib.native_read_recovery")
local ServicePolicy=require("weread.lib.service_policy")
local NetworkLink=require("weread.lib.network_link")
local Popup=require("weread.ui.shelf_popup")
local LocalWork=require("weread.ui.cached_chapter_open")
local UIManager=require("ui/uimanager")
local _=require("weread.lib.plugin_util").tr
local M={}

function M.profile_db(host)
    local db=host.library_db
    return db and db.forOfficialProfile and db:forOfficialProfile() or db
end

function M.cancel(host)
    local context=host.statistics_request
    host.statistics_request=nil
    if not context then return end
    if host.statistics_worker then host.statistics_worker:cancel() end
    Recovery.cancel(host,context)
    if host._stats_busy_generation==context.generation then host._stats_busy_generation=nil end
    if context.busy and host.busy_message==context.busy then host:closeBusy() end
end
function M.network_disconnected(host)
    local context=host.statistics_request
    if context and context.on_disconnect then context.on_disconnect() end
end

function M.access_needed(host,reason)
    if not ServicePolicy.allows_legacy(host.settings) then
        host:showOfficialAuthorization()
    elseif reason=="login_required" and host.qr_login then
        host:showTransientInfo(_("Please scan the QR code to log in first."),2)
        UIManager:scheduleIn(0.2,function() host.qr_login:start() end)
    elseif reason=="login_required" then host:requireLogin(true,false)
    elseif host.native_authorization then host.native_authorization:showMenu()
    else host:showInfo(_("Reading statistics need E-Ink authorization or an official API key.")) end
end

function M.load(host,mode,base_time,old_view,saved_scope)
    mode=mode or "monthly";base_time=base_time or 0
    if not Data.mode(mode) or not Data.base(base_time) then return false end
    if old_view and old_view~=host._read_stats_view then return false end
    if saved_scope and not saved_scope() then return false end
    old_view=old_view or host._read_stats_view
    M.cancel(host)
    local db=M.profile_db(host)
    local account=db and db:accountKey()
    local epoch=host.discovery_epoch or 0
    local canonical=mode=="overall" and 0 or Stats.period_start(mode,base_time>0 and base_time or os.time())
    local cache_key="reading-statistics:"..mode..":"..string.format("%.0f",canonical)
    local function show(raw,source,cached,fetched_at)
        local clean=Data.project(raw,mode,base_time)
        local data=Stats.prepare(clean,mode,base_time)
        data.source_kind,data.cached,data.fetched_at=source,cached,fetched_at
        if old_view then host._read_stats_view=nil;UIManager:close(old_view) end
        local view
        local function navigate(next_mode,next_time)
            if host._read_stats_view~=view then return end
            if saved_scope then return M.load(host,next_mode,next_time,view,saved_scope) end
            return host:loadReadStats(next_mode,next_time,view)
        end
        view=require("weread.ui.read_stats_view").show(data,{
            on_prev=function() navigate(mode,data.prev_base_time) end,
            on_next=function() navigate(mode,data.next_base_time) end,
            on_switch=function(next_mode) navigate(next_mode) end,
            on_close=function()
                if host._read_stats_view==view then
                    host._read_stats_view=nil;M.cancel(host)
                    host._stats_generation=(host._stats_generation or 0)+1
                    if not saved_scope and host._profile_view and host.showProfile then host:showProfile() end
                end
            end,
        })
        host._read_stats_view=view
        return clean
    end
    local function cached()
        if not account or not db.getProfileState then return false end
        local ok,record=pcall(db.getProfileState,db,cache_key)
        if not ok or type(record)~="table" or type(record.raw)~="table" then return false end
        if saved_scope and (db:accountKey()~=account or not saved_scope()) then return false end
        return pcall(show,record.raw,record.source_kind,true,record.fetched_at)
    end
    if saved_scope then
        if cached() then return true end
        if saved_scope() then host:showInfo(_("That saved reading period is unavailable.")) end
        return false
    end
    if NetworkLink.protected(host) then
        if cached() then return true end
        host:showWeReadDeviceProtection();return false
    end
    if not NetworkLink.available(host) then
        if cached() then return true end
        host:showOffline(_("Reading statistics"));return false
    end
    local access,reason=Source.capture(host.settings)
    if not access then
        if cached() then return true end
        M.access_needed(host,reason);return false
    end
    host._stats_generation=(host._stats_generation or 0)+1
    local context={generation=host._stats_generation}
    host.statistics_request=context
    host._stats_busy_generation=context.generation
    host:showBusy(_("Loading reading statistics..."),function() M.cancel(host) end)
    context.busy=host.busy_message
    local auth_epoch=host.settings:get('auth_epoch',0)
    local document,session=host.ui and host.ui.document,host._reader_session_gen
    local function current_view()
        return host.statistics_request==context and epoch==(host.discovery_epoch or 0)
            and M.profile_db(host)==db and (not db or db:accountKey()==account)
            and host._read_stats_view==old_view and not host._weread_suspended
            and document==(host.ui and host.ui.document) and session==host._reader_session_gen
            and auth_epoch==host.settings:get('auth_epoch',0)
    end
    local function current()
        return current_view() and (context.renewing and Recovery.current(host.settings,access,Source.capture)
            or Source.matches(host.settings,access))
    end
    local function done()
        host.statistics_request=nil
        if host._stats_busy_generation==context.generation then host._stats_busy_generation=nil end
        if context.busy and host.busy_message==context.busy then host:closeBusy() end
    end
    local function failed()
        done()
        if not cached() then host:showInfo(_("Could not refresh reading statistics. Your cached data is kept.")) end
    end
    context.on_disconnect=function()
        if host.statistics_request~=context then return end
        local live=current_view()
        M.cancel(host)
        if not live then return end
        local visible=old_view and old_view.data
        if visible and visible.mode==mode and visible.base_time==canonical then return end
        if not cached() then host:showInfo(_("No network connection. Please connect Wi-Fi and try again.")) end
    end
    local launch
    local function network_current()
        if host.statistics_request~=context then return false end
        if not NetworkLink.available(host) then context.on_disconnect();return false end
        if current() then return true end
        M.cancel(host)
        return false
    end
    local function complete(result)
        if not network_current() then return end
        if type(result)=="table" and result.native_expired then
            local recovering=Recovery.start(host,context,access,{capture=Source.capture,is_current=current_view,
                stale=function() if host.statistics_request==context then M.cancel(host) end end,
                complete=function(success,renewed)
                    access=renewed
                    if success or renewed.api_key then launch(not success) else failed() end
                end})
            if recovering then return end
        end
        if type(result)~="table" or result.ok~=true or type(result.raw)~="table" then failed();return end
        local valid,clean=pcall(Data.project,result.raw,mode,base_time)
        if not valid then failed();return end
        done()
        local fetched_at=os.time()
        local saved=true
        if account and db.putProfileState then
            local ok,value=pcall(db.putProfileState,db,cache_key,{raw=clean,fetched_at=fetched_at,source_kind=result.source_kind})
            saved=ok and value
        end
        show(clean,result.source_kind,false,fetched_at)
        if not saved then host:showInfo(_("Statistics loaded but could not be saved for offline use. Check storage.")) end
    end
    local started=host:runOnlineTask(_("Reading statistics"),function()
        if not network_current() then return end
        if not host.statistics_worker then
            local ok,worker=pcall(function()
                return require("weread.lib.memory_worker"):new{scheduler=UIManager,codec=host.client,max_bytes=4*1024*1024}
            end)
            if not ok then failed();return end
            host.statistics_worker=worker
        end
        launch=function(skip_native)
            if not network_current() then return end
            local ok,running=pcall(host.statistics_worker.start,host.statistics_worker,function()
                local valid,raw=pcall(host.client.get_read_stats,host.client,mode,base_time,access,{
                    recover_auth=host.native_renewal~=nil and not context.recovery_attempted,skip_native=skip_native,
                })
                return valid and {ok=true,raw=raw,source_kind=raw._stats_source}
                    or {ok=false,native_expired=raw=="statistics/native_expired"}
            end,complete)
            if not ok or not running then failed() end
        end
        launch(false)
    end,nil,{link_only=true,silent_offline=true})
    if started==false then context.on_disconnect() end
    return started~=false
end

local mode_labels={weekly="Week",monthly="Month",annually="Year",overall="Total"}

function M.show_saved(host,owner,current)
    local db=M.profile_db(host)
    local account=db:accountKey()
    if not account then host:showInfo(_("No saved reading statistics."));return false end
    local function scope()
        return not host._weread_suspended and M.profile_db(host)==db and db:accountKey()==account and current()
    end
    local function waiting()
        local top,job=UIManager:getTopmostVisibleWidget(),host._cached_chapter_open
        return scope() and Popup.current(owner,nil) and not host._read_stats_view
            and (top==owner or job and job.owner==owner and top==job.busy)
    end
    if host._cached_chapter_open or host.busy_message or not waiting() then return false end
    return LocalWork.start(host,owner,waiting,function() return db:readingStatisticsKeys(account,Stats.MODES) end,
        function(result)
            if not result or type(result.keys)~='table' then host:showInfo(_("Could not load saved reading statistics."));return end
            local periods={}
            for _,key in ipairs(result.keys) do
                local mode,stamp=key:match('^reading%-statistics:([a-z]+):(%d+)$')
                local base=tonumber(stamp)
                if mode_labels[mode] and Data.base(base) and string.format('%.0f',base)==stamp
                    and (mode=="overall" and base==0 or mode~="overall" and base>0
                        and Stats.period_start(mode,base)==base) then
                    periods[#periods+1]={mode=mode,base=base}
                end
            end
            table.sort(periods,function(a,b)
                if a.base~=b.base then return a.base>b.base end
                return a.mode<b.mode
            end)
            local menu,rows=nil,{}
            for _index,period in ipairs(periods) do
                local label=_(mode_labels[period.mode])
                rows[#rows+1]={text=period.mode=="overall" and label or Stats.period_label(period.mode,period.base),
                    mandatory=period.mode~="overall" and label or nil,period=period}
            end
            menu=host:showList(_("Saved reading statistics"),rows,_("No saved reading statistics."),{
                subtitle=result.limited and _("Showing the newest saved periods.") or nil,
                on_choice=function(row)
                    if not scope() or not Popup.current(owner,menu) or UIManager:getTopmostVisibleWidget()~=menu
                        or not row.idx or menu.item_table[row.idx]~=row or menu:getPageNumber(row.idx)~=menu.page then return end
                    M.load(host,row.period.mode,row.period.base,nil,scope)
                end,
            })
            if menu then Popup.show(owner,menu,function() end) end
        end,{max_bytes=65536,message=_("Finding saved reading statistics…")})
end

return M
