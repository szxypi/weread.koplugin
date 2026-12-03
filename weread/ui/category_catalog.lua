-- Public category requests share the bookstore lifecycle, not its auth flow.
local Catalog=require('weread.lib.category_catalog')
local NetworkLink=require('weread.lib.network_link')
local Scope=require('weread.ui.page_scope')
local UIManager=require('ui/uimanager')
local _=require('weread.lib.plugin_util').tr
local M={}
local validated=setmetatable({},{__mode='k'})

local function clear_notice(host,job)
    if job.notice then UIManager:unschedule(job.notice);job.notice=nil end
    if job.busy and host.busy_message==job.busy then host:closeBusy() end
    job.busy=nil
end

function M.cancel(host)
    local job=host.category_catalog_request;host.category_catalog_request=nil
    if not job then return end
    if not host.discovery_request_context then host.discovery_loading=nil end
    if job.worker then job.worker:cancel() end
    clear_notice(host,job)
end
function M.network_disconnected(host)
    local job=host.category_catalog_request
    if job and job.on_disconnect then return job.on_disconnect() end
end
local function store(host)
    if host.category_catalog_store then return host.category_catalog_store end
    local ok,value=pcall(Catalog.new,Catalog,host.settings,host.client)
    if ok then host.category_catalog_store=value;return value end
end
local function remember(host,value)
    host.discovery_categories=value
    if value then validated[value]=true end
end

function M.open(host,refresh)
    if host.discovery_loading or host._weread_suspended then return false end
    local candidate=host.discovery_categories
    local previous=type(candidate)=='table' and validated[candidate] and candidate or nil
    if previous and not refresh then host:showDiscoveryCategoryPicker(previous);return true end
    local owner=host.shelf_view
    local popup=owner and owner._shelf_popup
    local scope=Scope.capture(host,owner,nil,{allow_shelf_redraw=true,allow_shelf_snapshot_change=true})
    local job={started=os.time()}
    host.category_catalog_request=job;host.discovery_loading=true
    local function current()
        local age=os.time()-job.started
        local view=host.shelf_view
        return host.category_catalog_request==job and not host._weread_suspended and age>=0 and age<=120
            and scope() and (not view or view._shelf_popup==popup)
    end
    local function finish()
        if host.category_catalog_request~=job then return false end
        local live=current()
        M.cancel(host)
        return live
    end
    local function show_busy()
        if not current() or host.busy_message then return end
        host:showBusy(_('Loading rankings and categories…\nTap or press a key to cancel.'),function()
            if host.category_catalog_request==job then M.cancel(host) end
        end)
        job.busy=host.busy_message
    end
    local function run(task,complete)
        local ready,worker=pcall(function()
            return host.category_catalog_worker or require('weread.lib.memory_worker'):new{
                scheduler=UIManager,codec=host.client,max_bytes=Catalog.MAX_PAYLOAD+65536,fast_start=true}
        end)
        if not ready or not worker then complete(nil);return false end
        host.category_catalog_worker=worker;job.worker=worker
        local launched,running=pcall(worker.start,worker,task,complete)
        if not launched or not running then complete(nil);return false end
        return true
    end
    local function offline()
        if not finish() then return false end
        if previous then
            host:showDiscoveryCategoryPicker(previous)
            if not NetworkLink.protected(host) then
                host:showTransientInfo(_('Offline. Showing saved rankings and categories.'),3)
            end
        elseif NetworkLink.protected(host) then host:showWeReadDeviceProtection()
        else host:showInfo(_('No saved categories. Connect to Wi-Fi to load them.')) end
        return false
    end
    local function fresh(result)
        if not NetworkLink.available(host) then return offline() end
        if not finish() then return end
        local ok,value=pcall(function()
            if type(result)~='table' or result.ok~=true then return nil end
            return Catalog.validate(result.catalog)
        end)
        if not ok or not value then
            if previous then
                host:showDiscoveryCategoryPicker(previous)
                host:showTransientInfo(_('Could not refresh rankings and categories. Saved categories are still available.'),3)
            else host:showInfo(_('Could not load rankings and categories. Please try again later.')) end
            return
        end
        local db=store(host)
        local saved,written
        if db then saved,written=pcall(db.write,db,value) end
        remember(host,value)
        host:showDiscoveryCategoryPicker(value)
        if not saved or written~=true then host:showTransientInfo(_('Could not save categories for offline use. The current list is still available.'),3) end
    end
    local function fetch()
        if not NetworkLink.available(host) then return offline() end
        job.on_disconnect=offline
        show_busy()
        local ok,started=pcall(host.runOnlineTask,host,_('Rankings and categories'),function()
            if not current() then finish();return end
            if not NetworkLink.available(host) then return offline() end
            run(function()
                return {ok=true,catalog=Catalog.project(host.client:get_store_categories())}
            end,fresh)
        end,nil,{link_only=true,silent_offline=true})
        if not ok then fresh(nil)
        elseif started==false and host.category_catalog_request==job then return offline() end
        return ok and started~=false
    end
    if not current() then finish();return false end
    if previous then return fetch() end

    local db=store(host)
    job.notice=function()
        if current() then show_busy() else finish() end
    end
    UIManager:scheduleIn(.35,job.notice)
    return run(function()
        local valid,value=pcall(Catalog.validate,candidate)
        if valid then return {catalog=value} end
        return {catalog=db and db:read()}
    end,function(result)
        if not current() then finish();return end
        UIManager:unschedule(job.notice);job.notice=nil
        local value=type(result)=='table' and result.catalog
        if type(value)=='table' and value.schema==1 and type(value.loaded_at)=='number'
            and type(value.ranks)=='table' and type(value.categories)=='table' then previous=value end
        remember(host,previous)
        if previous and not refresh then
            if finish() then host:showDiscoveryCategoryPicker(previous) end
        else fetch() end
    end)
end
return M
