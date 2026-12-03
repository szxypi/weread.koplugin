-- Cross-file navigation shares the cancellable chapter worker.
local ReadAccess=require('weread.lib.read_access')
local Catalog=require('weread.lib.cached_catalog_snapshot')
local Scope=require('weread.lib.reader_progress_context')
local Chapters=require('weread.lib.reader_progress_chapter')
local Claims=require('weread.lib.chapter_cache_claim')
local Link=require('weread.lib.network_link')
local _=require('weread.lib.plugin_util').tr
local M={}

function M.network_disconnected(host)
    host._reader_chapter_disconnect_generation=(host._reader_chapter_disconnect_generation or 0)+1
end

-- A new reader action can use the connection again. An action already checking
-- local files cannot regain permission to download after a reconnect.
function M.offline_guard(host)
    local generation=host._reader_chapter_disconnect_generation
    local offline=not Link.available(host)
    return function()
        offline=offline or generation~=host._reader_chapter_disconnect_generation or not Link.available(host)
        return offline
    end
end

function M.start(host,book_id,expected,direction,still_current,on_unavailable)
    if not host.client or not host.getChapterFileEvidence then return false end
    local Open=require('weread.ui.cached_chapter_open')
    local viewport=Scope.capture(host)
    local stamp=viewport and Open.stamp(viewport.file)
    if not stamp then return false end
    local offline_guard=M.offline_guard(host)
    local sync=host.progress_sync
    local generation,nav=sync and sync.generation,sync and sync.chapter_navigation_generation
    local epoch=host.settings:get('auth_epoch',0)
    local function current()
        return not host._weread_suspended and (not still_current or still_current())
            and Scope.current(host,viewport) and Open.stamp(viewport.file)==stamp
            and host.settings:get('auth_epoch',0)==epoch and host.progress_sync==sync
            and (not sync or sync.generation==generation and sync.chapter_navigation_generation==nav)
    end
    if not current() then return true end
    local request={book_id=tostring(book_id),file=viewport.file,direction=direction,
        document_version=Chapters.document_version(viewport.document,book_id),
        viewport_path=Chapters.combined_viewport_path(viewport),
        trailing_path=expected and expected.from_trailing_view and Chapters.combined_trailing_path(viewport)}
    Open.start(host,viewport.ui,current,function()
        return Chapters.prepare_adjacent(host,request,expected,Open.stamp)
    end,function(result)
        if type(result)~='table' or not result.status then return on_unavailable('changed') end
        local book=ReadAccess.load_cached_book(host.settings,request.book_id)
        if not Chapters.same_book_identity(book,result.identity) then return on_unavailable('changed') end
        local earlier=Chapters.earlier_version(book,request.document_version,request.file)
        if result.earlier_version~=earlier then return on_unavailable('changed') end
        if earlier and (not result.file_uid or not Claims.document_single(viewport.document,request.book_id,result.file_uid)) then
            return on_unavailable('changed')
        end
        local function combined_current()
            return Claims.document_matches(result.proof,viewport.document,request.book_id)
                and Chapters.combined_main_flow(viewport.document)
        end
        local function order_unavailable()
            local uid=result.file_uid
            if uid then
                local matches=result.proof and combined_current()
                    or not result.proof and Claims.document_single(viewport.document,request.book_id,uid)
                if not matches then uid=nil end
            end
            return on_unavailable('order_unavailable',current,uid)
        end
        if result.status=='order_unavailable' then return order_unavailable() end
        local function catalog_current()
            return Catalog.current(host,book,result.catalog,Open.stamp)
        end
        if not catalog_current() then return on_unavailable('changed') end
        local from_download=result.catalog.kind=='download'
        local from_retained=result.catalog.kind=='retained_order'
        if (from_download or from_retained) and not Catalog.matches_document(
            viewport.document,request.book_id,result.catalog.version) then
            return order_unavailable()
        end
        if result.proof and not combined_current()
            or result.retained and not Claims.document_single(viewport.document,request.book_id,result.retained) then
            return on_unavailable('changed')
        end
        local function verified_origin()
            local uid=result.origin_uid
            if uid and (result.proof or result.retained==uid or Claims.document_single(viewport.document,request.book_id,uid)) then
                return uid
            end
        end
        if result.status~='target' then
            if not result.proof and not verified_origin() then return order_unavailable() end
            return on_unavailable(result.status)
        end
        local chapter=result.chapter
        if type(chapter)~='table' or type(chapter.chapterUid)~='string' then return on_unavailable('changed') end
        local function saved_direction()
            local origin=verified_origin()
            if not origin then return end
            local identity=require('weread.lib.book_file_identity').read_document(viewport.document,request.book_id)
            if identity.book_id==request.book_id and identity.file_id~='' and identity.book_version>0 then
                return {origin=origin,direction=direction,version=identity.book_version,catalog=result.catalog}
            end
        end
        if earlier then
            if not (from_download or from_retained) or not result.catalog.previous_version or result.catalog.version~=earlier then
                return on_unavailable('changed')
            end
            local function open_retained()
                local function verified_order() return current() and catalog_current() end
                local function load_book()
                    local latest=ReadAccess.load_cached_book(host.settings,request.book_id)
                    if Chapters.same_book_identity(latest,result.identity) then return latest end
                end
                if not catalog_current() then return on_unavailable('changed') end
                return require('weread.ui.retained_chapters').open(host,request.book_id,{
                    uid=chapter.chapterUid,version=earlier,
                },verified_order,{owner=viewport.ui,load_book=load_book,on_unavailable=function()
                    return host:showEndOfBookDialog(request.book_id,nil,{subtitle=_('Chapter unavailable offline'),
                        current_chapter=result.file_uid,unavailable_chapter=chapter.chapterUid,is_current=current,
                        adjacent=saved_direction()})
                end})
            end
            if from_retained then return open_retained() end
            return require('weread.ui.checkpoint_reading').open_earlier(host,book,chapter.chapterUid,earlier,current,{
                owner=viewport.ui,check_catalog=catalog_current,expected_idx=chapter.chapterIdx,
                on_unavailable=open_retained,
            })
        end
        return host:openReaderChapter(book,chapter,{cached_only=from_download or expected and expected.from_download,
            cached_only_current=offline_guard,
            preserve_catalog=from_download,catalog_current=catalog_current,
            get_current_chapter=verified_origin,get_saved_direction=saved_direction,is_current=current})
    end,{max_bytes=65536,message=_('Checking chapter order…\nTap or press a key to cancel.')})
    return true
end

return M
