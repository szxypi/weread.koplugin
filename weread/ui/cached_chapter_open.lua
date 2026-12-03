-- Keep EPUB verification off the reader's event loop.
local UI=require('ui/uimanager')
local _=require('weread.lib.plugin_util').tr
local M={}

function M.stamp_info(info)
    if info and info.mode=='file' then
        -- Keep inode and file size exact across the worker's JSON boundary.
        return ('%.0f:%.0f:%.0f:%.0f:%.0f'):format(info.dev,info.ino,info.size,info.modification,info.change)
    end
end

function M.stamp(path)
    if type(path)~='string' or path=='' then return nil end
    return M.stamp_info(require('libs/libkoreader-lfs').attributes(path))
end

-- KOReader touches the EPUB access time after opening it. That changes ctime
-- while preserving the device, inode, size and content modification time.
function M.same_opened_file(current,stamp)
    local identity=type(stamp)=='string' and stamp:match('^(.+):')
    return identity and current and current:match('^(.+):')==identity
end

function M.matches_opened_file(path,stamp)
    return M.same_opened_file(M.stamp(path),stamp)
end

function M.active_file_stamp(host,path,expected)
    local opened=host._weread_opened_epub
    if not opened or not host.ui or opened.document~=host.ui.document or opened.path~=path then return end
    local current=M.stamp(path)
    if M.same_opened_file(current,opened.stamp) and (not expected or M.same_opened_file(current,expected)) then return current end
end

function M.exact_active_file(host,path)
    local opened=host._weread_opened_epub
    if not opened or not opened.stamp or not host.ui or opened.document~=host.ui.document or opened.path~=path then
        return false
    end
    -- ReaderReady records the stamp after KOReader's history touch. A later
    -- checkpoint must still belong to the opened file, including its ctime.
    local info=require('libs/libkoreader-lfs').symlinkattributes(path)
    return M.stamp_info(info)==opened.stamp
end

-- Closing the plugin menus can flush settings or run a native callback.
-- Check the verified file again immediately before handing it to KOReader.
function M.dispatch_guard(host,path,expected)
    local settings,db=host.settings,host.library_db
    local owner=db and db:accountKey()
    local epoch=settings:get('auth_epoch',0)
    local scope=settings.get_auth_scope and settings:get_auth_scope()
    return function()
        if host._weread_suspended or host.settings~=settings or host.library_db~=db
            or (db and db:accountKey())~=owner or settings:get('auth_epoch',0)~=epoch
            or scope and not settings:auth_scope_matches(scope) then return false end
        if M.stamp(path)==expected then return true end
        host:showInfo(_('Reading position or cache changed. Please try again.'))
        return false
    end
end

function M.cancel(host,owner)
    local job=host._cached_chapter_open
    if not job or owner and job.owner~=owner then return end
    host._cached_chapter_open=nil
    UI:unschedule(job.notice)
    job.worker:cancel()
    if job.busy and host.busy_message==job.busy then host:closeBusy() end
    if job.pending_shelf_redraw then require('weread.ui.shelf_popup').resumeMetadata(host,job) end
    if job.cleanup then job.cleanup() end
    if job.on_cancel then job.on_cancel() end
end

function M.view_changed(host)
    local job=host._cached_chapter_open
    if job and not job.current() then M.cancel(host) end
end

function M.start(host,owner,current,task,done,options)
    M.cancel(host)
    local cleanup=options and options.cleanup
    local function deliver(result)
        if current() then return done(result) end
        if options and options.on_stale then return options.on_stale() end
    end
    local function finish(result)
        if not cleanup then return deliver(result) end
        local ok,value=pcall(deliver,result)
        cleanup()
        if not ok then error(value,0) end
        return value
    end
    if not current() then
        if cleanup then cleanup() end
        return false
    end
    local ok,worker=pcall(function()
        return require('weread.lib.memory_worker'):new{
            scheduler=UI,codec=host.client,max_bytes=options and options.max_bytes or 8*1024*1024,
            timeout=options and options.timeout,fast_start=true,
        }
    end)
    if not ok or not worker then return finish(nil) end
    local job={worker=worker,owner=owner,current=current,cleanup=cleanup,on_cancel=options and options.on_cancel,
        shelf_owner=options and options.shelf_owner}
    host._cached_chapter_open=job
    job.notice=function()
        if host._cached_chapter_open~=job then return end
        if not current() then M.cancel(host);return end
        if host.busy_message then return end
        host:showBusy(options and options.message or _('Checking downloaded chapter…\nTap or press a key to cancel.'),function()
            if host._cached_chapter_open==job then M.cancel(host) end
        end)
        job.busy=host.busy_message
    end
    UI:scheduleIn(.35,job.notice)
    local function complete(result)
        if host._cached_chapter_open~=job then return end
        job.cleanup,job.on_cancel=nil,nil
        M.cancel(host)
        return finish(result)
    end
    local called,started=pcall(worker.start,worker,task,complete)
    if not called or not started then return complete(nil) end
    return true
end

return M
