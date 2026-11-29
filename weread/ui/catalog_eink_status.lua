local UI=require('ui/uimanager')
local Protocol=require('weread.lib.native_position_protocol')
local M={}

function M.cancel(host,view)
    local job=host._catalog_eink_status
    if not job or view and job.view~=view then return end
    host._catalog_eink_status=nil
    job.worker:cancel()
end

function M.start(host,view,book_id,apply)
    if not view or host._weread_suspended or host._chapter_list_view~=view or view._catalog_closed or not host.client
        or Protocol.id(book_id)~=book_id then return false end
    local settings=host.settings
    local auth=settings.get_auth_scope and settings:get_auth_scope()
    if not auth or not settings:auth_scope_matches(auth) then return false end
    local Cache=require('weread.lib.native_direct_cache')
    if not Cache.book_directory(settings,auth.vid,book_id) then return false end
    local ok,worker=pcall(function()
        return require('weread.lib.memory_worker'):new{scheduler=UI,codec=host.client,fast_start=true}
    end)
    if not ok or not worker then return false end
    M.cancel(host)
    local job={worker=worker,view=view,epoch=host.discovery_epoch,session=host._reader_session_gen}
    host._catalog_eink_status=job
    local function current()
        return host._catalog_eink_status==job and host._chapter_list_view==view and not view._catalog_closed
            and not host._weread_suspended and host.discovery_epoch==job.epoch and host._reader_session_gen==job.session
            and settings:auth_scope_matches(auth)
    end
    local called,started=pcall(worker.start,worker,function()
        local ids=Cache.saved_chapter_ids(settings,auth.vid,book_id,current)
        return ids and {ids=ids}
    end,function(value)
        if host._catalog_eink_status~=job then return end
        local live=current()
        host._catalog_eink_status=nil
        local ids=type(value)=='table' and value.ids
        if not live or type(ids)~='table' or #ids>Cache.MAX_ENTRIES then return end
        local count,by_uid=0,{}
        for index,uid in pairs(ids) do
            if not Protocol.integer(index,1,#ids) or type(uid)~='string' or Protocol.id(uid)~=uid
                or by_uid[uid] then return end
            count=count+1;by_uid[uid]=true
        end
        if count==#ids then apply(by_uid) end
    end)
    if not called or not started then M.cancel(host,view);return false end
    return true
end

return M
