-- Read a complete local shelf snapshot while the current screen stays usable.
local UI=require('ui/uimanager')
local Scope=require('weread.ui.page_scope')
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

function M.start(host,account,open)
    M.cancel(host)
    local owner=host.shelf_view
    local in_scope=Scope.capture(host,owner,nil,{allow_shelf_redraw=true})
    local page,visible_books=owner and owner.page,owner and owner.books
    local popup=owner and owner._shelf_popup
    local profile=host._profile_view
    local function current()
        local active=host.shelf_view
        return not host._weread_suspended and in_scope() and host._profile_view==profile
            and not host.shelf_refreshing and not host.book_metadata_context and not host.book_reading_context
            and (not active or active.books==visible_books and active.page==page and active._shelf_popup==popup)
    end
    if not current() then return false end
    local ok,worker=pcall(function()
        return require('weread.lib.memory_worker'):new{
            scheduler=UI,codec=host.client,max_bytes=8*1024*1024,fast_start=true,
        }
    end)
    if not ok or not worker then return open() end
    local job={worker=worker}
    host._saved_shelf_open=job
    job.notice=function()
        if host._saved_shelf_open~=job then return end
        if not current() then M.cancel(host);return end
        if host.busy_message then return end
        host:showBusy(_('Loading saved bookshelf…\nTap or press a key to cancel.'),function()
            if host._saved_shelf_open==job then M.cancel(host) end
        end)
        job.busy=host.busy_message
    end
    UI:scheduleIn(.35,job.notice)
    local function complete(result)
        if host._saved_shelf_open~=job then return end
        M.cancel(host)
        if not current() then return end
        if type(result)=='table' and result.account==account then open(result)
        else open() end
    end
    local ran,started=pcall(worker.start,worker,function()
        local books,archives,preferences=host.library_db:getShelfSnapshot(true)
        return {account=account,books=books,archives=archives,preferences=preferences}
    end,complete)
    if not ran or not started then complete() end
    return true
end

return M
