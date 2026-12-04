local Content = require("weread.lib.content")
local FileIdentity = require("weread.lib.book_file_identity")
local Footnotes = require("weread.lib.footnotes")
local WorkerSettings = require("weread.lib.worker_settings")
local ReadingClient = require('weread.lib.book_reading_client')

local M = {}

local function empty_footnote_stats()
    return { candidates = 0, converted = 0, image_notes = 0,
        backlinks = 0, removed_note_blocks = 0, unresolved = 0, fallback = 0 }
end

local function has_saved_chapter(settings,book,chapter,scope,check,current)
    local book_id=tostring(book.book_id or book.bookId or '')
    local uid=tostring(chapter.chapterUid or chapter.chapterId or '')
    if book_id=='' or uid=='' then return false end
    local version=FileIdentity.version(book.bookVersion)
    local function compatible(candidate)
        return version==0 or candidate==0 or version==candidate
    end
    local paths={book.cached_full_book or false,book.cached_file or false}
    for index,path in ipairs(paths) do
        if type(path)=='string' and path~=check.source_file and (index==1 or path~=paths[1]) and current() then
            local saved=require('weread.lib.chapter_link_worker').read_combined({book_id=book_id},path,uid)
            if saved and compatible(saved.identity.book_version) then return true end
        end
    end
    if scope then
        local cache=require('weread.lib.native_direct_cache')
        for _,entry in ipairs(cache.list(settings,scope.vid,book_id,current,uid) or {}) do
            if entry.missing_images==0 and compatible(entry.book_version) and cache.open(settings,scope.vid,book_id,entry,current) then
                return true
            end
        end
    end
    return false
end

function M.run(settings, client, book, chapter, context, expected_scope, expected_fingerprint, expected_native_fingerprint, saved_check)
    local auth_result = WorkerSettings.capture(settings)
    local scope=expected_scope or settings.get_auth_scope and settings:get_auth_scope()
    local native_selected
    local function check_current()
        context.checkCancelled()
        if scope and (not settings.auth_scope_matches or not settings:auth_scope_matches(scope)) then
            error('chapter_prefetch/session_changed',0)
        end
        if native_selected and not require('weread.lib.native_read_access').matches(settings,native_selected) then
            error('chapter_prefetch/session_changed',0)
        end
        return true
    end
    local workspace
    local ok, result = xpcall(function()
        check_current()
        if expected_fingerprint and WorkerSettings.fingerprint(settings)~=expected_fingerprint then
            error('chapter_prefetch/session_changed',0)
        end
        if saved_check and has_saved_chapter(settings,book,chapter,scope,saved_check,check_current) then
            check_current()
            return {already_saved=true,book_id=tostring(book.book_id or book.bookId),
                chapter_uid=tostring(chapter.chapterUid or chapter.chapterId)}
        end
        if expected_native_fingerprint then
            native_selected=require('weread.lib.native_read_access').capture(settings)
            if not native_selected or native_selected.renewal_pending
                or native_selected.fingerprint~=expected_native_fingerprint then
                error('chapter_prefetch/session_changed',0)
            end
        end
        client = ReadingClient.wrap(client, book, chapter, {report_unavailable=true})
        context.emit { stage = "reader" }
        Content.ensure_reader_state(client, book)
        local source_identity = FileIdentity.capture(book)
        check_current()

        local cache = settings:get("cache", {})
        local state = {}
        if cache.download_book_images and Content.create_download_workspace then
            workspace = Content.create_download_workspace(settings, book)
            state.workspace = workspace
        end

        local xhtml, position_source
        for attempt = 1, 3 do
            context.emit { stage = "source", attempt = attempt }
            local fetched, value, source = pcall(Content.fetch_single_chapter_source,
                client, settings, book, chapter, state)
            FileIdentity.check(source_identity, book)
            if fetched then xhtml, position_source = value, source; break end
            if ReadingClient.is_unavailable(value) then error(value,0) end
            if type(value) == "string" and (value == "download_read/rate_limited"
                or value:match("^download_read/rate_limited[\r\n]")
                or value == "book_reading/web_expired"
                or value:match("^book_reading/web_expired[\r\n]")) then error(value, 0) end
            if attempt == 3 then error(value, 0) end
            context.sleep(0.8 * attempt)
        end
        check_current()

        local native
        if native_selected and cache.download_book_images and workspace then
            native=require('weread.lib.native_chapter_candidate').fetch(client,settings,book,chapter,
                xhtml,position_source,workspace,expected_native_fingerprint,check_current)
            check_current()
            if native then xhtml,state.css=native.xhtml,native.css end
        end

        local uid = tostring(chapter.chapterUid or chapter.chapterId or "1")
        local scan_ok, scan = pcall(Footnotes.scan_chapter, xhtml, chapter)
        context.emit { stage = cache.download_book_images and "images" or "process" }
        state.image_progress = function(current, total)
            check_current()
            context.emit { stage = "images", current = current, count = total }
        end
        local finalized, assets
        if native then finalized,assets=xhtml,native.assets
        else finalized,assets=Content.finalize_single_chapter_content(client,settings,book,chapter,xhtml,state) end
        check_current()

        local stats = empty_footnote_stats()
        if scan_ok then
            context.emit { stage = "footnotes" }
            local index = Footnotes.build_book_index({ [uid] = scan }, { chapter })
            local transformed, current = Footnotes.transform_chapter(
                finalized, scan, index)
            local valid = Footnotes.validate(transformed)
            if valid then
                finalized = transformed
                stats = current or stats
                if Footnotes.has_converted(current) then
                    state.css = (state.css or "") .. "\n"
                        .. Footnotes.FOOTNOTES_CSS
                end
            else
                stats.fallback = 1
            end
        else
            stats.fallback = 1
        end
        check_current()

        context.emit { stage = "epub" }
        local path = Content.save_chapter_epub(settings, book, chapter,
            finalized, assets, state.css, source_identity, position_source, nil, check_current)
        local descriptor = book.annotation_documents
            and book.annotation_documents[path] or nil
        return {
            path = path,
            book_id = source_identity.book_id,
            chapter_uid = uid,
            cache_dir = book.cache_dir,
            reader_url = book.reader_url,
            annotation_document = descriptor,
            footnote_stats = stats,
            auth = auth_result(),
        }
    end, debug.traceback)
    if workspace then Content.cleanup_download_workspace(workspace) end
    if not ok then error(result, 0) end
    return result
end

return M
