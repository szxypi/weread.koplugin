-- Review and relink existing download records without adopting their new directory.
local ConfirmBox = require("ui/widget/confirmbox")
local UIManager = require("ui/uimanager")
local PluginUtil = require("weread.lib.plugin_util")
local _, T = PluginUtil.tr, PluginUtil.T

local M = {}

function M.cancel(host)
    local job = host._cache_relink
    if not job then return end
    host._cache_relink = nil
    if job.worker then job.worker:cancel() end
    if job.step then UIManager:unschedule(job.step) end
    if job.confirm then UIManager:close(job.confirm) end
    if job.busy and host.busy_message == job.busy then host:closeBusy() end
end

function M.start(host, root, base_message)
    M.cancel(host)
    local settings, menu = host.settings, host.cache_menu
    local account = settings:account_state_scope()
    local review = { root = root, settings = settings }
    local Relink = require("weread.lib.cache_relink")
    local job = {}
    host._cache_relink = job

    local function current()
        return host._cache_relink == job and not host._weread_suspended
            and host.settings == settings and host.cache_menu == menu and settings.cache_dir == root
            and settings:account_state_scope() == account
    end

    local function finish(message, updated)
        if host._cache_relink ~= job then return end
        M.cancel(host)
        if updated and updated > 0 then host:refreshShelfCacheIndicators() end
        if updated and not base_message then host:refreshCacheManagement(message)
        else host:showInfo(message) end
    end

    local function summary(updated, skipped)
        return T(_("Restored download links for %1 book(s). %2 could not be linked."), tostring(updated), tostring(skipped))
    end

    local function apply(plan)
        local index, updated, skipped = 1, 0, 0
        local function step()
            if not current() then
                if host._cache_relink == job then M.cancel(host) end
                return
            end
            local ok, links, rejected = pcall(Relink.apply, review, { plan[index] })
            updated = updated + (ok and links or 0)
            skipped = skipped + (ok and rejected or 1)
            index = index + 1
            if index <= #plan then UIManager:scheduleIn(0.02, step)
            else finish(summary(updated, skipped), updated) end
        end
        host:showBusy(_("Restoring saved download links..."), function()
            if updated > 0 then finish(summary(updated, skipped), updated)
            elseif host._cache_relink == job then M.cancel(host) end
        end)
        job.busy, job.step = host.busy_message, step
        UIManager:scheduleIn(0.02, step)
    end

    local function preview(plan)
        if host._cache_relink ~= job then return end
        job.worker = nil
        if not current() then M.cancel(host); return end
        if type(plan) ~= "table" or plan.error then
            finish(_("Could not check the saved download links."))
            return
        end
        if #plan == 0 then
            finish(base_message or _("No missing saved EPUBs could be matched in this directory."))
            return
        end
        if host.busy_message == job.busy then host:closeBusy() end
        job.busy = nil
        job.confirm = ConfirmBox:new{
            text = T(_("Found relocated EPUBs for %1 previously registered book(s). Restore their file links?"), tostring(#plan)),
            ok_text = _("Restore links"),
            ok_callback = function()
                job.confirm = nil
                if current() then apply(plan)
                elseif host._cache_relink == job then M.cancel(host) end
            end,
            cancel_callback = function()
                job.confirm = nil
                if current() and base_message then finish(base_message)
                elseif host._cache_relink == job then M.cancel(host) end
            end,
        }
        UIManager:show(job.confirm)
    end

    local made, worker = pcall(function()
        return require("weread.lib.memory_worker"):new{
            scheduler = UIManager, codec = host.client, max_bytes = 2 * 1024 * 1024, fast_start = true,
        }
    end)
    if not made or not worker then preview(nil); return false end
    job.worker = worker
    host:showBusy(_("Checking saved download links..."), function()
        if host._cache_relink == job then M.cancel(host) end
    end)
    job.busy = host.busy_message
    local called, started = pcall(worker.start, worker, function() return Relink.plan(review) end, preview)
    if not called or not started then worker:cancel(); preview(nil); return false end
    return true
end

return M
