-- Read-only recovery for a possibly sent queue entry whose journal is gone.
local UI=require('ui/uimanager')
local Access=require('weread.lib.native_read_access')
local Flags=require('weread.lib.shelf_flags')
local NetworkLink=require('weread.lib.network_link')
local Shelf=require('weread.lib.shelf_membership_write')
local Paused=require('weread.ui.offline_paused')
local _=require('weread.lib.plugin_util').tr
local M={}

local function stores(host,kind)
    if kind=='membership' then
        return require('weread.ui.membership_offline').queue(host),function() return host.shelf_membership:pending() end
    end
    if kind=='finished' then
        local change=require('weread.ui.finish_change')
        return require('weread.ui.finish_offline').queue(host),function() return change.pending(host) end
    end
    local change=require('weread.ui.shelf_flag_change')
    return require('weread.ui.shelf_flag_offline').queue(host,kind),function() return change.pending(host) end
end

local function observed(snapshot,id,kind)
    -- Shelf.preview returns a canonical full snapshot with unique book IDs.
    for _,book in ipairs(snapshot.books) do
        if book.bookId==id then
            if kind=='membership' then return true end
            return Flags.flag(book,Flags.FIELDS[kind]).value
        end
    end
    if kind=='membership' then return false end
end

function M.cancel(host)
    local job=host._offline_shelf_check
    if not job then return end
    host._offline_shelf_check=nil
    if job.worker then job.worker:cancel() end
    if job.busy and host.busy_message==job.busy then host:closeBusy() end
    if job.dialog then UI:close(job.dialog) end
    Paused.wake(host)
end

function M.open(host,id,kind,expected,owner_current)
    if not owner_current() then return false end
    if NetworkLink.protected(host) then host:showWeReadDeviceProtection();return false end
    if not NetworkLink.available(host) then host:showOffline(_('Shelf status'));return false end
    if Paused.dialog_open(host) or host.shelf_refreshing
        or host._finish_offline_sync and host._finish_offline_sync.job
        or host._membership_offline_sync and host._membership_offline_sync.job then
        host:showInfo(_('The bookshelf is already refreshing. Please wait.'));return false
    end
    local queue,pending=stores(host,kind)
    local claim,reason=queue:get(id)
    local function changed()
        if owner_current() then host:showInfo(_('The saved offline change has changed. Reopen Shelf status and try again.')) end
    end
    if reason or not claim or claim.id~=expected.id or claim.phase~='dispatching' or claim.desired~=expected.desired then
        changed();return false
    end
    local function journal_idle()
        local record,err=pending()
        return not (record or err)
    end
    if not journal_idle() then changed();return false end
    local access=Access.capture(host.settings)
    if not access or access.renewal_pending then
        host:showInfo(_('Authorize or renew E-Ink login in settings, then try again.'));return false
    end
    local job={started=os.time()}
    host._offline_shelf_check=job
    local function current()
        local age=os.time()-job.started
        return host._offline_shelf_check==job and owner_current() and NetworkLink.available(host)
            and not host.shelf_refreshing and age>=0 and age<=120 and Access.matches(host.settings,access)
    end
    local function finish(message)
        M.cancel(host)
        if message and owner_current() then host:showInfo(_(message)) end
    end
    host:showBusy(_('Checking cloud bookshelf…\nTap or press a key to cancel.'),function()
        if host._offline_shelf_check==job then M.cancel(host) end
    end)
    job.busy=host.busy_message
    local called,started=pcall(function()
        job.worker=require('weread.lib.memory_worker'):new{scheduler=UI,codec=host.client,max_bytes=8*1024*1024,fast_start=true}
        return job.worker:start(function()
            local result=Shelf.preview(host.client,host.settings,access)
            if result.snapshot then
                local value=observed(result.snapshot,id,kind)
                if value==claim.desired then return result end
                return {status=type(value)=='boolean' and 'different' or 'unknown'}
            end
            return result
        end,function(result)
            if host._offline_shelf_check~=job then return end
            if not current() then finish();return end
            if job.busy and host.busy_message==job.busy then host:closeBusy() end
            job.busy,job.worker=nil,nil
            local snapshot=type(result)=='table' and result.snapshot
            if type(snapshot)~='table' then
                local status=type(result)=='table' and result.status
                finish(status=='different' and 'The cloud state differs from the saved request. The offline change is kept.'
                    or status=='unknown' and 'The cloud did not provide this status. The offline change is kept.'
                    or 'Could not check this cloud result. The offline change is kept.')
                return
            end
            local dialog
            dialog=require('ui/widget/confirmbox'):new{
                text=_('The cloud state matches the saved request. Remove its local record?'),
                ok_text=_('Remove saved change'),cancel_text=_('Back'),keep_dialog_open=true,
                ok_callback=function()
                    if host._offline_shelf_check~=job or job.dialog~=dialog then return end
                    if not current() then finish('Could not check this cloud result. The offline change is kept.');return end
                    if not journal_idle() then finish();changed();return end
                    local fresh,err=queue:get(id)
                    if err or not fresh or fresh.id~=claim.id or fresh.phase~=claim.phase
                        or fresh.before~=claim.before or fresh.desired~=claim.desired or fresh.created_at~=claim.created_at then
                        finish();changed();return
                    end
                    local ok,saved=pcall(host.library_db.cacheShelf,host.library_db,snapshot.books,snapshot.archive)
                    if not ok or not saved then
                        finish('The cloud bookshelf was checked, but its local snapshot could not be saved. Refresh shelf status.');return
                    end
                    host:applyShelfSnapshot(snapshot.books,snapshot.archive)
                    local removed=queue:remove(claim)
                    finish()
                    require('weread.ui.shelf_state').show(host,id)
                    host:showInfo(_(removed and 'The saved offline change was removed.'
                        or 'The cloud state was checked, but the saved offline change could not be removed.'))
                end,
                cancel_callback=function() if host._offline_shelf_check==job then M.cancel(host) end end,
            }
            local on_close=dialog.onCloseWidget
            dialog.onCloseWidget=function(widget,...)
                if job.dialog==widget then
                    job.dialog=nil
                    if host._offline_shelf_check==job then M.cancel(host) end
                end
                if on_close then return on_close(widget,...) end
            end
            job.dialog=dialog;UI:show(dialog)
        end)
    end)
    if not called or not started then finish('Could not check this cloud result. The offline change is kept.');return false end
    return true
end
return M
