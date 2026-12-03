-- Resume only preparation that was cancelled before a durable dispatch claim.
-- Markers are transient and scoped to the original account and queue token.
local UI=require('ui/uimanager')
local NetworkLink=require('weread.lib.network_link')
local M={}
local names={finish='weread.ui.finish_offline',membership='weread.ui.membership_offline'}
-- Keep one late probe for longer writer locks without polling indefinitely.
local queue_read_delays={.25,1,4}

function M.dialog_open(host)
    return host._finish_change_ui or host._shelf_flag_change_ui or host._shelf_membership_ui
        or host._reading_state_change_ui or host._finish_offline_dialog or host._membership_offline_dialog
        or host._offline_shelf_check
end

function M.cancel_queue_check(host)
    local job=host._offline_queue_check
    if not job then return end
    host._offline_queue_check=nil
    UI:unschedule(job.resume)
end

-- Recover the lifecycle check itself. Dispatch still goes through the current
-- queue and its existing durable claims and network backoff.
function M.check_queues(host)
    local library=host.library_db
    if host._offline_queue_check or host._weread_suspended or not library or not library.queuedOfflineShelfChanges
        or not NetworkLink.available(host) then return end
    local scope=host.settings:get_auth_scope()
    if not scope then return end
    local job={retries=0}
    host._offline_queue_check=job
    local function check()
        local finish,membership,reason=library:queuedOfflineShelfChanges()
        if reason=='busy' and queue_read_delays[job.retries+1] then
            job.retries=job.retries+1
            UI:scheduleIn(queue_read_delays[job.retries],job.resume)
        elseif (finish or membership) and M.dialog_open(host) then
            job.waiting_dialog=true
        else
            M.cancel_queue_check(host)
            if finish then require(names.finish).pump(host) end
            if membership then require(names.membership).pump(host) end
        end
    end
    job.resume=function()
        if host._offline_queue_check~=job then return end
        if host._weread_suspended or host.library_db~=library or not NetworkLink.available(host)
            or not host.settings:auth_scope_matches(scope) then return M.cancel_queue_check(host) end
        check()
    end
    check()
end

local function markers(host)
    host._offline_paused=host._offline_paused or {}
    return host._offline_paused
end
function M.clear(host,kind)
    if host._offline_paused then host._offline_paused[kind]=nil end
end
function M.capture(host,kind,account,job)
    local entry=job and job.entry
    if not names[kind] or not account or not job or job.claim or type(entry)~='table' or entry.phase~='queued'
        or type(entry.id)~='string' or type(entry.book_id)~='string' then return end
    markers(host)[kind]={account=account,id=entry.id,book_id=entry.book_id}
    M.wake(host)
end
function M.wake(host)
    if NetworkLink.protected(host) then M.cancel_queue_check(host);return end
    for kind,name in pairs(names) do
        local loaded=package.loaded[name]
        if loaded and loaded.resume_retry then loaded.resume_retry(host) end
        local key,module_name=kind,name
        local marker=host._offline_paused and host._offline_paused[kind]
        if marker and not marker.scheduled then
            marker.scheduled=true
            UI:nextTick(function()
                marker.scheduled=nil
                if not host._offline_paused or host._offline_paused[key]~=marker then return end
                if not host.library_db or not host.library_db.open or host.library_db:accountKey()~=marker.account then
                    M.clear(host,key);return
                end
                local module=package.loaded[module_name]
                if not module then M.clear(host,key);return end
                local entry,reason=module.get(host,marker.book_id)
                if reason or not entry or entry.id~=marker.id or entry.phase~='queued' then M.clear(host,key);return end
                if not module.can_resume_paused(host,marker.account) then return end
                M.clear(host,key)
                module.pump(host)
            end)
        end
    end
    local job=host._offline_queue_check
    if job and job.waiting_dialog and not M.dialog_open(host) then
        job.waiting_dialog=nil
        UI:nextTick(job.resume)
    end
end
return M
