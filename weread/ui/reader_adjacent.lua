-- Offline cross-file navigation shares the cancellable chapter worker.
local ReadAccess=require('weread.lib.read_access')
local Catalog=require('weread.lib.cached_catalog_snapshot')
local Scope=require('weread.lib.reader_progress_context')
local Chapters=require('weread.lib.reader_progress_chapter')
local Claims=require('weread.lib.chapter_cache_claim')
local Open=require('weread.ui.cached_chapter_open')
local _=require('weread.lib.plugin_util').tr
local M={}

function M.start(host,book_id,expected,direction,still_current,on_unavailable)
    if not host.client or not host.getChapterFileEvidence or not host.isNetworkLinkAvailable
        or host:isNetworkLinkAvailable() then return false end
    local viewport=Scope.capture(host)
    local stamp=viewport and Open.stamp(viewport.file)
    if not stamp then return false end
    local sync=host.progress_sync
    local generation,nav=sync and sync.generation,sync and sync.navigation_generation
    local epoch=host.settings:get('auth_epoch',0)
    local function current()
        return not host._weread_suspended and (not still_current or still_current())
            and Scope.current(host,viewport) and Open.stamp(viewport.file)==stamp
            and host.settings:get('auth_epoch',0)==epoch and host.progress_sync==sync
            and (not sync or sync.generation==generation and sync.navigation_generation==nav)
    end
    if not current() then return true end
    local request={book_id=tostring(book_id),file=viewport.file,direction=direction}
    if expected and expected.from_viewport then request.viewport_path=Chapters.combined_viewport_path(viewport) end
    Open.start(host,viewport.ui,current,function()
        return Chapters.prepare_offline(host,request,expected,Open.stamp)
    end,function(result)
        if type(result)~='table' or not result.status then return on_unavailable('changed') end
        if result.status=='no_catalog' or result.status=='unverified_combined' then
            return on_unavailable(result.status)
        end
        local book=ReadAccess.load_cached_book(host.settings,request.book_id)
        if not Chapters.same_book_identity(book,result.identity) then return on_unavailable('changed') end
        local function catalog_current()
            return Catalog.current(host,book,result.catalog,Open.stamp)
        end
        if not catalog_current() then return on_unavailable('changed') end
        if result.proof and (not Claims.document_matches(result.proof,viewport.document,request.book_id)
            or result.status=='target' and not Chapters.combined_main_flow(viewport.document))
            or result.retained and not Claims.document_single(viewport.document,request.book_id,result.retained) then
            return on_unavailable('changed')
        end
        if result.status~='target' then return on_unavailable(result.status) end
        return host:openReaderChapter(book,{chapterUid=result.chapter_uid},function()
            return current() and catalog_current()
        end)
    end,{max_bytes=65536,message=_('Checking chapter order…\nTap or press a key to cancel.')})
    return true
end

return M
