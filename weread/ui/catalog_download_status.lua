local UI=require('ui/uimanager')
local Protocol=require('weread.lib.native_position_protocol')
local M={}

function M.cancel(host,view)
    local job=host._catalog_download_status
    if not job or view and job.view~=view then return end
    host._catalog_download_status=nil
    job.worker:cancel()
end

function M.start(host,view,book_id,count,scan_standard,apply,selection_current)
    local function view_current()
        if selection_current then return selection_current() end
        return host._chapter_list_view==view and not view._catalog_closed
    end
    if not view or host._weread_suspended or not view_current() or not host.client
        or not Protocol.integer(count,1,require('weread.lib.chapter_catalog').MAX_CHAPTERS) then return false end
    local settings=host.settings
    local auth=settings.get_auth_scope and settings:get_auth_scope()
    local function authorized()
        if auth then return settings:auth_scope_matches(auth) end
        return not settings.get_auth_scope or settings:get_auth_scope()==nil and settings:get_auth_scope(true)==nil
    end
    if not authorized() then return false end
    local Cache
    if not selection_current and auth and Protocol.id(book_id)==book_id then
        Cache=require('weread.lib.native_direct_cache')
        if not Cache.book_directory(settings,auth.vid,book_id) then Cache=nil end
    end
    if not Cache and not scan_standard then return false end
    local ok,worker=pcall(function()
        return require('weread.lib.memory_worker'):new{scheduler=UI,codec=host.client,fast_start=true,max_bytes=128*1024}
    end)
    if not ok or not worker then return false end
    M.cancel(host)
    local job={worker=worker,view=view,epoch=host.discovery_epoch,session=host._reader_session_gen}
    host._catalog_download_status=job
    local function current()
        return host._catalog_download_status==job and view_current()
            and not host._weread_suspended and host.discovery_epoch==job.epoch and host._reader_session_gen==job.session
            and authorized()
    end
    local called,started=pcall(worker.start,worker,function()
        local flags,verification
        if scan_standard then flags,verification=scan_standard(current) end
        local ids=Cache and Cache.saved_chapter_ids(settings,auth.vid,book_id,current)
        return current() and {standard=flags or nil,ids=ids or {},verification=verification} or nil
    end,function(value)
        if host._catalog_download_status~=job then return end
        local live=current()
        host._catalog_download_status=nil
        if not live or type(value)~='table' then return end
        local ids,flags=value.ids,value.standard
        if type(ids)~='table' or #ids>(Cache and Cache.MAX_ENTRIES or 0) then return end
        if scan_standard and (type(flags)~='string' or #flags~=count or flags:find('[^01]')) then return end
        if not scan_standard and flags~=nil then return end
        local entries,by_uid=0,{}
        for index,uid in pairs(ids) do
            if not Protocol.integer(index,1,#ids) or type(uid)~='string' or Protocol.id(uid)~=uid
                or by_uid[uid] then return end
            entries=entries+1;by_uid[uid]=true
        end
        if entries~=#ids then return end
        if value.verification then
            local checked=require('weread.lib.combined_chapter_health').accept(value.verification,
                require('weread.ui.cached_chapter_open').stamp)
            if checked then host._combined_chapter_health=checked end
        end
        apply(flags,by_uid)
    end)
    if not called or not started then M.cancel(host,view);return false end
    return true
end

return M
