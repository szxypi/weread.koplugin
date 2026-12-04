-- Read a complete local shelf snapshot while the current screen stays usable.
local UI=require('ui/uimanager')
local Scope=require('weread.ui.page_scope')
local Transfer=require('weread.lib.shelf_snapshot_transfer')
local OfficialProfile=require('weread.lib.official_gateway_profile')
local _=require('weread.lib.plugin_util').tr
local M={}

function M.cancel(host)
    local job=host._saved_shelf_open
    if not job then return end
    host._saved_shelf_open=nil
    UI:unschedule(job.notice)
    job.worker:cancel()
    if job.busy and host.busy_message==job.busy then host:closeBusy() end
end

function M.start(host,account,open,options)
    M.cancel(host)
    if host.book_metadata_context then host:cancelBookMetadata() end
    if host.book_reading_context then host:cancelBookReading() end
    if host.shelf_refreshing then host:cancelShelfRefresh() end
    if host.discovery_loading or host.category_catalog_request then host:cancelDiscoveryRequest() end
    local owner=host.shelf_view
    local in_scope=Scope.capture(host,owner,nil,{allow_shelf_redraw=true})
    local page,visible_books=owner and owner.page,owner and owner.books
    local popup=owner and owner._shelf_popup
    local profile=host._profile_view
    local function current()
        local active=host.shelf_view
        return not host._weread_suspended and in_scope() and host._profile_view==profile
            and OfficialProfile.account(host)==account
            and not host.shelf_refreshing and not host.book_metadata_context and not host.book_reading_context
            and (not active or active.books==visible_books and active.page==page and active._shelf_popup==popup)
    end
    if not current() then return false end
    local ok,worker=pcall(function()
        return require('weread.lib.memory_worker'):new{
            scheduler=UI,fast_start=true,
        }
    end)
    if not ok or not worker then return open() end
    local job={worker=worker}
    host._saved_shelf_open=job
    job.notice=function()
        if host._saved_shelf_open~=job then return end
        if not current() then M.cancel(host);return end
        if host.busy_message then return end
        host:showBusy(options and options.message or _('Loading saved bookshelf…\nTap or press a key to cancel.'),function()
            if host._saved_shelf_open==job then M.cancel(host) end
        end)
        job.busy=host.busy_message
    end
    UI:scheduleIn(.35,job.notice)
    local compression=Transfer.compression()
    local receive,finish,native_decode=Transfer.reader(host.client,account,compression)
    local function complete(success)
        if host._saved_shelf_open~=job then return end
        M.cancel(host)
        if not current() then return end
        local result=finish(success)
        if result then open(result)
        else host:showInfo(options and options.failed_message or _('Could not load the saved bookshelf. Try again.')) end
    end
    local ran,started=pcall(worker.start_stream,worker,function(send)
        local books,archives,preferences=OfficialProfile.library(host):getShelfSnapshot(true)
        local snapshot={account=account,books=books,archives=archives,preferences=preferences}
        if options and options.prepare then options.prepare(snapshot) end
        Transfer.write(host.client,snapshot,send,compression,native_decode)
    end,receive,complete)
    if (not ran or not started) and host._saved_shelf_open==job then
        M.cancel(host)
        if current() then open() end
    end
    return true
end

return M
