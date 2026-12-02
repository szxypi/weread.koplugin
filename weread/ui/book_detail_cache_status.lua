local UI=require('ui/uimanager')
local file_exists=require('weread.lib.plugin_util').file_exists
local M={}
local WORKER_THRESHOLD=64

function M.needs_worker(book,chapters)
    if chapters and #chapters>=WORKER_THRESHOLD then return true end
    local count=0
    for _ in pairs(type(book.cached_chapters)=='table' and book.cached_chapters or {}) do
        count=count+1
        if count>=WORKER_THRESHOLD then return true end
    end
    local claims=require('weread.lib.chapter_cache_claim')
    return claims.shared(book,book.cached_full_book) or claims.shared(book,book.cached_file)
end

function M.inspect(host,book,current)
    local probes={}
    local function exists(path)
        if type(path)~='string' or path=='' then return false end
        if probes[path]==nil then probes[path]=file_exists(path) end
        return probes[path]
    end
    local full=host:getFullBookCachePath(book,exists)
    local has_cache=exists(book.cached_full_book) or exists(book.cached_file)
    local result={full_path=exists(full) and full or nil,has_cache=has_cache,any_chapter=false,count=0}
    if result.full_path and has_cache then return result end
    local cached={}
    local checked=0
    for uid,path in pairs(type(book.cached_chapters)=='table' and book.cached_chapters or {}) do
        checked=checked+1
        if current and checked%128==0 and not current() then return end
        if exists(path) then
            result.any_chapter,result.has_cache=true,true
            if result.full_path then break end
            cached[uid]=path
        end
    end
    return result,cached
end

function M.update_count(summary,cached,chapters)
    if summary.full_path then return end
    summary.count,summary.catalog_total=0,chapters and #chapters
    if not next(cached) then return end
    local catalog_uids,seen_paths={},{}
    for _,chapter in ipairs(chapters or {}) do
        local uid=chapter.chapterUid or chapter.chapterId
        if uid~=nil then catalog_uids[tostring(uid)]=true end
    end
    local count=0
    for uid,path in pairs(cached) do
        if (not chapters or catalog_uids[tostring(uid)]) and not seen_paths[path] then
            count=count+1;seen_paths[path]=true
        end
    end
    summary.count=count
end

function M.cancel(host,view)
    local job=host._book_detail_cache_status
    if not job or view and job.view~=view then return end
    host._book_detail_cache_status=nil
    job.worker:cancel()
end

function M.start(host,view,owned,inspect,complete)
    M.cancel(host)
    local ok,worker=pcall(function()
        return require('weread.lib.memory_worker'):new{scheduler=UI,codec=host.client,fast_start=true}
    end)
    if not ok or not worker then return false end
    local job={worker=worker,view=view}
    host._book_detail_cache_status=job
    local function current()
        return host._book_detail_cache_status==job and not view._detail_closed and not host._weread_suspended and owned()
    end
    local called,started=pcall(worker.start,worker,function() return inspect(current) end,function(result)
        if host._book_detail_cache_status~=job then return end
        local live=current()
        host._book_detail_cache_status=nil
        if live then complete(result) end
    end)
    if not called or not started then M.cancel(host,view);return false end
    return true
end

return M
