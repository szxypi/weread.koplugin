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

local function file_probe()
    local probes={}
    return function(path)
        if type(path)~='string' or path=='' then return false end
        if probes[path]==nil then probes[path]=file_exists(path) end
        return probes[path]
    end
end

local function saved_chapters(book,exists,current)
    local cached,checked={},0
    for uid,path in pairs(type(book.cached_chapters)=='table' and book.cached_chapters or {}) do
        checked=checked+1
        if current and checked%128==0 and not current() then return end
        if exists(path) then cached[uid]=path end
    end
    return cached
end

function M.inspect(host,book,current)
    local exists=file_probe()
    local full=host:getFullBookCachePath(book,exists)
    local has_cache=exists(book.cached_full_book) or exists(book.cached_file)
    local result={full_path=exists(full) and full or nil,has_cache=has_cache,any_chapter=false,count=0}
    if result.full_path and has_cache then return result end
    local cached=saved_chapters(book,exists,current)
    if not cached then return end
    result.any_chapter=next(cached)~=nil
    result.has_cache=result.has_cache or result.any_chapter
    return result,cached
end

function M.update_count(summary,cached,chapters,order)
    summary.count,summary.catalog_total=0,chapters and #chapters
    if not order and not (cached and next(cached)) then return end
    local catalog_uids,seen_paths,seen_uids={},{},{}
    for _,chapter in ipairs(chapters or {}) do
        local uid=chapter.chapterUid or chapter.chapterId
        if uid~=nil then catalog_uids[tostring(uid)]=true end
    end
    local count=0
    for _,item in ipairs(order or {}) do
        local uid=item:sub(9) -- The verified spine uses the `chapter_` prefix.
        if not chapters or catalog_uids[uid] then
            seen_uids[uid]=true;count=count+1
        end
    end
    for key,path in pairs(cached or {}) do
        local uid=tostring(key)
        if (not chapters or catalog_uids[uid]) and not seen_uids[uid] and not seen_paths[path] then
            count=count+1;seen_paths[path]=true;seen_uids[uid]=true
        end
    end
    summary.count=count
end

function M.verify_combined(summary,book,read_catalog,current)
    local Claims=require('weread.lib.chapter_cache_claim')
    local stamp=require('weread.ui.cached_chapter_open').stamp
    local path=summary.full_path
    local before=stamp(path)
    local proof=before and Claims.combined(book,path)
    if not proof then return end
    local version=require('weread.lib.book_file_identity').version(book.bookVersion)
    if version>0 and proof.book_version and proof.book_version>0 and version~=proof.book_version then return end
    local chapters=read_catalog()
    if current and not current() then return end
    if chapters and #chapters==0 then chapters=nil end
    local complete=Claims.complete(proof,chapters)
    local cached=not complete and saved_chapters(book,file_probe(),current)
    if not complete and not cached or current and not current() or stamp(path)~=before then return end
    summary.archive_stamp=before
    summary.full_verified=complete
    if complete then return end
    -- A chapter already inside the same EPUB is counted through its spine.
    for uid,chapter_path in pairs(cached) do if chapter_path==path then cached[uid]=nil end end
    M.update_count(summary,cached,chapters,proof.order)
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
