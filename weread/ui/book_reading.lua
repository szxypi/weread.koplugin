-- Prepare an uncached book without blocking the native UI event loop.
local Access = require("weread.lib.read_access")
local Catalog = require("weread.lib.chapter_catalog")
local CachePath = require("weread.lib.chapter_cache_path")
local Content = require("weread.lib.content")
local Link = require("weread.lib.network_link")
local Source = require("weread.lib.shelf_source")
local WorkerSettings = require("weread.lib.worker_settings")
local UIManager = require("ui/uimanager")
local _ = require("weread.lib.plugin_util").tr
local M = {}
local rate_limit_message='WeRead is limiting requests. Download stopped. Please try again later.'
local handoff_changed_message='Reading position or cache changed. Please try again.'

local function integer(value, maximum)
    local n = tonumber(value)
    return n and n >= 0 and n <= maximum and n % 1 == 0 and n or nil
end

-- Only catalog fields needed by downloading/rendering leave the child.
function M.catalog(value)
    if type(value) ~= "table" or #value == 0 or #value > Catalog.MAX_CHAPTERS then return end
    local chapters, seen = {}, {}
    for index, row in ipairs(value) do
        if type(row) ~= "table" then return end
        local uid = Access.book_id(row.chapterUid or row.chapterId)
        if not uid or seen[uid] or type(row.title) ~= "string" or #row.title > 2048
            or row.title:find("[%z%c]") then return end
        seen[uid] = true
        chapters[index] = { chapterUid = uid, title = row.title,
            chapterIdx = integer(row.chapterIdx or row.chapterIndex, 1000000),
            wordCount = integer(row.wordCount, 100000000) or 0,
            level = integer(row.level, 100) or 1 }
    end
    return chapters
end

local function local_hint(value, book_id, owner, account)
    if type(value)~='table' then return {} end
    for _i,key in ipairs({'book_id','bookId'}) do
        if value[key]~=nil and book_id~=nil and tostring(value[key])~=tostring(book_id) then return {} end
    end
    if owner~=nil and account~=nil and tostring(owner)~=tostring(account) then return {} end
    return value
end

-- Shared by cached and uncached Read. File-backed book storage already has an
-- account scope; explicit nested owner/book conflicts must still be ignored.
function M.local_positions(local_book, account)
    local_book=type(local_book)=='table' and local_book or {}
    local id=local_book.book_id or local_book.bookId
    local pending=local_hint(local_book.pending_upload_position,id,
        local_book.pending_upload_account or local_book.recent_read_account,account)
    local recent=local_hint(local_book.last_local_position,id,
        local_book.last_local_account or local_book.recent_read_account,account)
    return {pending,recent}
end

-- In a full EPUB, the catalog position estimates a chapter from page fraction
-- and chapter word counts. A saved source point identifies the actual text.
function M.local_chapter_hint(position, book_id, account)
    local source = position.source_position
    if position.is_full_book == true and type(source) == 'table'
        and source.book_id == Access.display_book_id(book_id)
        and type(source.chapter_uid) == 'string' and Access.book_id(source.chapter_uid) == source.chapter_uid
        and tostring(position.chapter_uid) ~= source.chapter_uid
        and require('weread.lib.source_view').matches_point(position.source_view, account, source) then
        return source.chapter_uid
    end
    return position.chapter_uid, position.chapter_idx
end

function M.same_chapter_hints(left,right,account)
    if left.chapter_uid~=right.chapter_uid or left.chapter_idx~=right.chapter_idx then return false end
    local positions=M.local_positions(left,account)
    for index,other in ipairs(M.local_positions(right,account)) do
        local uid,chapter_idx=M.local_chapter_hint(positions[index],left.book_id or left.bookId,account)
        local other_uid,other_idx=M.local_chapter_hint(other,right.book_id or right.bookId,account)
        if uid~=other_uid or chapter_idx~=other_idx then return false end
    end
    return true
end

local function catalog_index(chapters,uid,chapter_idx)
    if uid~=nil then
        local wanted=tostring(uid)
        for index,chapter in ipairs(chapters) do
            if wanted==tostring(chapter.chapterUid or chapter.chapterId) then return index end
        end
    end
    local wanted=integer(chapter_idx,1000000)
    if wanted==nil then return nil end
    local match
    for index,chapter in ipairs(chapters) do
        if wanted==integer(chapter.chapterIdx or chapter.chapterIndex,1000000) then
            -- Older catalogs may contain duplicate or zero indices.
            if match then return nil end
            match=index
        end
    end
    return match
end

function M.resume_index(chapters, local_book, remote, account)
    local_book=type(local_book)=='table' and local_book or {}
    local positions=M.local_positions(local_book,account)
    for i,hint in ipairs({positions[1],positions[2],local_book,type(remote)=='table' and remote or {}}) do
        local uid,chapter_idx=hint.chapter_uid,hint.chapter_idx
        if i<=2 then uid,chapter_idx=M.local_chapter_hint(hint,local_book.book_id or local_book.bookId,account) end
        local index=catalog_index(chapters,uid,chapter_idx)
        if index then return index end
    end
end

-- A locally recorded UID remains meaningful even if an old cached catalogue
-- does not contain it. Load the catalogue on demand to resolve an index.
function M.resume_uid(chapters, local_book, account, load_catalog)
    local_book=type(local_book)=='table' and local_book or {}
    local positions=M.local_positions(local_book,account)
    for i,hint in ipairs({positions[1],positions[2],local_book}) do
        local chapter_uid,chapter_idx=hint.chapter_uid,hint.chapter_idx
        if i<=2 then chapter_uid,chapter_idx=M.local_chapter_hint(hint,local_book.book_id or local_book.bookId,account) end
        local uid=Access.book_id(chapter_uid)
        if uid then return uid end
        if chapter_idx~=nil then
            if load_catalog and (type(chapters)~='table' or #chapters==0) then
                chapters=load_catalog()
                load_catalog=nil
            end
            if type(chapters)=='table' then
                local index=catalog_index(chapters,chapter_uid,chapter_idx)
                local chapter=index and chapters[index]
                if chapter then return Access.book_id(chapter.chapterUid or chapter.chapterId),integer(chapter_idx,1000000) end
            end
        end
    end
end

function M.choose(chapters, local_book, remote, account)
    return chapters[M.resume_index(chapters,local_book,remote,account) or 1]
end

-- Pass only book metadata and progress from the verified page to the downloader.
local function prepared_reader(url, state)
    local chapter, progress = state.current_chapter or {}, state.progress or {}
    local uid = chapter.chapterUid or progress.chapterUid
    return {
        url = url,
        title = state.title,
        author = state.author,
        current_chapter = {
            chapterUid = (type(uid) == "string" or type(uid) == "number") and uid or nil,
            chapterIdx = tonumber(chapter.chapterIdx or progress.chapterIdx),
            chapterOffset = tonumber(chapter.chapterOffset or progress.chapterOffset),
        },
        progress = {
            progress = tonumber(progress.progress),
            summary = type(progress.summary) == "string" and progress.summary or nil,
        },
    }
end

local function close_busy(host, context)
    if context.busy and host.busy_message == context.busy then host:closeBusy() end
    context.busy = nil
end

function M.cancel(host)
    local context = host.book_reading_context
    if not context then return end
    host.book_reading_context = nil
    if host.book_reading_worker then host.book_reading_worker:cancel() end
    if context.web_request then require('weread.ui.web_renewal').cancel(host,context.web_request) end
    if context.recovery_schedule and UIManager.unschedule then UIManager:unschedule(context.recovery_schedule) end
    if context.open_schedule then UIManager:unschedule(context.open_schedule) end
    if context.complete then host.downloader:cancelRequest(context.complete, "reading_cancelled") end
    close_busy(host, context)
    if context.pending_shelf_redraw then require('weread.ui.shelf_popup').resumeMetadata(host,context) end
end

function M.network_disconnected(host)
    local context=host.book_reading_context
    if context and context.on_network_disconnected then context.on_network_disconnected() end
end

function M.start(host, book, view, origin, cached_fallback)
    if view and host._book_detail_view ~= view then return false end
    if origin and not origin.current() then return false end
    -- CB_ catalog/content queries were verified independently before opening
    -- this read path. Chapter IDs and synchronization retain their own gates.
    local id = Access.display_book_id(book.book_id or book.bookId)
    if not id or book.book_id~=nil and book.bookId~=nil and Access.display_book_id(book.bookId)~=id then return false end
    if not Link.available(host) then
        local function unavailable() host:showOffline(_("Read")) end
        if cached_fallback and cached_fallback(unavailable) then return true end
        unavailable();return false
    end
    local continuation
    if (view or origin) and host.library_db and not host.library_db:accountKey()
        and host.settings.get_auth_scope and not host.settings:get_auth_scope() then
        local epoch,auth_epoch=host.discovery_epoch or 0,host.settings:get('auth_epoch',0)
        local session,document=host._reader_session_gen,host.ui and host.ui.document
        local selected={book_id=id}
        -- Retain public display metadata only, never local or account state.
        if origin then
            for _,key in ipairs({'title','author'}) do
                local value=book[key]
                if type(value)=='string' and #value<=2048 and not value:find('[%z%c]') then selected[key]=value end
            end
        end
        continuation={
            current=function()
                return (not view or host._book_detail_view==view)
                    and (not origin or origin.current()) and (host.discovery_epoch or 0)==epoch
                    and host._reader_session_gen==session and (host.ui and host.ui.document)==document
                    and not host.library_db:accountKey() and not host.settings:get_auth_scope()
                    and host.settings:get('auth_epoch',0)==auth_epoch
            end,
            resume=function() return host:startBookReading(selected) end,
        }
    end
    if not host:requireLogin(true, false, continuation) then return false end
    local access = Source.web_access(host.settings)
    if not access then return false end
    M.cancel(host)
    local settings,library,ui=host.settings,host.library_db,host.ui
    local document=ui and ui.document
    local context = { epoch = host.discovery_epoch or 0, view = view, shelf_owner = origin and origin.owner,
        scope = settings:get_auth_scope(), account = library and library:accountKey(),
        fingerprint = WorkerSettings.fingerprint(settings), api_key=settings:get('api_key',''),
        document=document, file=document and document.file, session=host._reader_session_gen }
    host.book_reading_context = context
    local function identity_current()
        local now_document=host.ui and host.ui.document
        return not host._weread_suspended and host.settings==settings and host.library_db==library and host.ui==ui
            and (not library or library:accountKey() == context.account)
            and settings:auth_scope_matches(context.scope) and settings:get('api_key','')==context.api_key
            and now_document==context.document and (not now_document or now_document.file==context.file)
            and host._reader_session_gen==context.session
    end
    local function origin_current()
        return (host.discovery_epoch or 0)==context.epoch
            and (not view or host._book_detail_view==view) and (not origin or origin.current())
    end
    local function current()
        return host.book_reading_context==context and origin_current() and identity_current()
    end
    local function download_current()
        return current() and WorkerSettings.fingerprint(settings)==context.fingerprint
    end
    local function fail(message,use_cache)
        if host.book_reading_context ~= context then return end
        if not current() then M.cancel(host); return end
        M.cancel(host)
        local function unavailable()
            host:showInfo(_(message or "Could not prepare this book for reading. Check your connection and login, then try again."))
        end
        if use_cache and cached_fallback and cached_fallback(unavailable) then return end
        unavailable()
    end
    context.on_network_disconnected=function()
        -- The downloader handles a transfer in flight. A completed file can
        -- still open on the next UI tick after the connection drops.
        if context.complete then return end
        if WorkerSettings.fingerprint(host.settings)~=context.fingerprint then M.cancel(host);return end
        fail('Could not connect to WeRead.',true)
    end
    host:showBusy(_("Preparing book for reading..."), function() M.cancel(host) end)
    context.busy = host.busy_message
    if not host.book_reading_worker then
        local ok, worker = pcall(function()
            return require("weread.lib.memory_worker"):new{ scheduler = UIManager, codec = host.client,
                max_bytes = 4 * 1024 * 1024 }
        end)
        if not ok then fail(); return false end
        host.book_reading_worker = worker
    end
    local launch, recover
    recover=function()
        context.recovery_schedule=nil
        if not current() then M.cancel(host);return end
        if WorkerSettings.fingerprint(host.settings)~=context.fingerprint then M.cancel(host);return end
        if not Link.available(host) then
            fail('Could not connect to WeRead.',true);return
        end
        if context.recovery_attempted then
            fail('WeRead login expired. Please sign in again and retry.',true);return
        end
        context.recovery_attempted,context.renewing=true,true
        if not context.busy then
            host:showBusy(_('Renewing WeRead login…\nTap or press a key to cancel.'),function() M.cancel(host) end)
            context.busy=host.busy_message
        end
        local Renewal=require('weread.ui.web_renewal')
        local disconnected
        local called,started,request=pcall(Renewal.run,host,{is_current=function()
            if not current() then return false end
            disconnected=not Link.available(host)
            return not disconnected
        end},function(ok,receipt)
            if host.book_reading_context~=context then return end
            context.web_request,context.renewing=nil,false
            if not current() then M.cancel(host);return end
            if receipt=='session_changed' then
                if disconnected and WorkerSettings.fingerprint(host.settings)==context.fingerprint then
                    fail('Could not connect to WeRead.',true)
                else M.cancel(host) end
                return
            end
            if not ok then
                if WorkerSettings.fingerprint(host.settings)==context.fingerprint then
                    fail(Renewal.error_text(receipt),true)
                else M.cancel(host) end
                return
            end
            local verified,fresh=pcall(require('weread.lib.web_authorization').capture,host.settings)
            if not verified or type(receipt)~='table' or type(receipt.revision)~='string'
                or #receipt.revision~=64 or not receipt.revision:match('^[0-9a-f]+$')
                or type(fresh)~='table' or fresh.revision~=receipt.revision or type(fresh.scope)~='table' or fresh.scope.vid~=context.scope.vid or fresh.scope.epoch~=context.scope.epoch
                or not Source.web_access(host.settings) then M.cancel(host);return end
            context.fingerprint=WorkerSettings.fingerprint(host.settings)
            launch()
        end)
        if host.book_reading_context==context and context.renewing then
            if called and started then context.web_request=request
            else context.renewing=false;fail(nil,true) end
        elseif called and started and request then Renewal.cancel(host,request) end
    end
    launch=function()
        context.generation=(context.generation or 0)+1
        local generation=context.generation
        local ok,started=pcall(host.book_reading_worker.start,host.book_reading_worker,function()
            local good,value=pcall(function()
                local auth_result=WorkerSettings.capture(host.settings)
                local copy={book_id=id,title=book.title,author=book.author,reader_url=book.reader_url}
                local client=require('weread.lib.book_reading_client').wrap(host.client,copy,nil,
                    {reading_cached_fallback=cached_fallback~=nil})
                local state=Content.ensure_reader_state(client,copy)
                local progress,chapter=state.progress or {},state.current_chapter or {}
                local chapters,version=Content.fetch_catalog(client,copy,{reading_fallback=true})
                chapters=M.catalog(chapters)
                if not chapters then return {error='reading_unavailable'} end
                return {book_id=id,chapters=chapters,source_version=version or 0,auth=auth_result(),
                    reader=prepared_reader(copy.reader_url,state),
                    remote={chapter_uid=progress.chapterUid or chapter.chapterUid,chapter_idx=progress.chapterIdx or chapter.chapterIdx}}
            end)
            if good then return value end
            return {error=value=='book_reading/web_expired' and 'web_expired'
                or value=='download_read/rate_limited' and 'rate_limited'
                or (value=='book_reading/unavailable' or value=='book_reading/catalog_unavailable')
                    and 'reading_unavailable' or 'failed'}
        end,function(result,reason)
            if host.book_reading_context~=context or generation~=context.generation then return end
            if not current() or WorkerSettings.fingerprint(host.settings)~=context.fingerprint then M.cancel(host);return end
            if reason=='worker_timeout' then fail('Could not connect to WeRead.',true);return end
            if type(result)=='table' and result.error=='web_expired' then recover();return end
            if type(result)=='table' and result.error=='rate_limited' then
                fail(rate_limit_message,true);return
            end
            if type(result)=='table' and result.error=='reading_unavailable' then fail(nil,true);return end
            local chapters=type(result)=='table' and result.book_id==id and M.catalog(result.chapters)
            if not chapters or type(result.source_version)~='number' or result.source_version%1~=0
                or result.source_version<0 or result.source_version>2147483647 then fail();return end
            if result.auth and not WorkerSettings.merge(host.settings,context.fingerprint,result.auth) then fail();return end
            context.fingerprint=WorkerSettings.fingerprint(host.settings)
            local latest=host.settings:get_book(id) or book
            local target=M.choose(chapters,latest,result.remote,context.account)
            local saved=pcall(function()
                local encoded=Content.encode_catalog_cache(host.client,chapters)
                if not encoded or host.library_db and not host.library_db:putChapters(id,chapters,encoded) then
                    error('catalog_save_failed',0)
                end
                if not Content.save_catalog_cache(host.client,host.settings,latest,chapters,encoded) then error('catalog_save_failed',0) end
            end)
            if not saved then fail(nil,true);return end
            latest.chapters=chapters
            close_busy(host,context)
            local download_book
            context.complete=function(success,path,receipt)
                if host.book_reading_context~=context then return end
                if not download_current() then M.cancel(host);return end
                if not success then
                    if path=='web_expired' then
                        context.complete=nil
                        context.recovery_schedule=function() if host.book_reading_context==context then recover() end end
                        UIManager:scheduleIn(0.1,context.recovery_schedule)
                    elseif path=='reading_unavailable' or path=='offline' then fail(nil,true)
                    elseif path=='rate_limited' and cached_fallback then fail(rate_limit_message,true)
                    elseif path=='reading_handoff_changed' then fail(handoff_changed_message)
                    else M.cancel(host) end
                    return
                end
                local uid=target.chapterUid
                if type(receipt)~='table' or receipt.book_id~=id or receipt.chapter_uid~=uid
                    or receipt.path~=path or type(receipt.stamp)~='string' then
                    fail(handoff_changed_message)
                    return
                end
                local stamp=receipt.stamp
                local function archive_current()
                    if CachePath.file_stamp(path)~=stamp then return false end
                    local record=Access.load_cached_book(settings,id)
                    local cached=record and record.cached_chapters
                    return type(cached)=='table' and cached[uid]==path
                end
                local function open_current(closed)
                    if host.book_reading_context or not identity_current()
                        or WorkerSettings.fingerprint(settings)~=context.fingerprint then return false end
                    if not closed then return origin_current() end
                    return (host.discovery_epoch or 0)==context.epoch+1 and not host._book_detail_view and not host.shelf_view
                end
                local function dispatch_guard(closed)
                    if not open_current(closed) then return false end
                    if archive_current() then return true end
                    host:showInfo(_(handoff_changed_message))
                    return false
                end
                context.open_schedule=function()
                    context.open_schedule=nil
                    if host.book_reading_context~=context then return end
                    if not download_current() then M.cancel(host);return end
                    if not archive_current() then fail(handoff_changed_message);return end
                    -- The real UI close cancels active work and advances the
                    -- navigation epoch. Both sides of it still own this file.
                    host.book_reading_context=nil
                    host:openFile(path,nil,download_book,open_current,{
                        archive_stamp=stamp,dispatch_guard=dispatch_guard,
                    })
                end
                UIManager:scheduleIn(0.1,context.open_schedule)
            end
            download_book={};for key,value in pairs(latest) do download_book[key]=value end
            download_book.bookVersion=result.source_version
            local reader=type(result.reader)=="table" and result.reader or nil
            if reader then reader.fingerprint=context.fingerprint end
            local launched,accepted=pcall(host.downloader.start,host.downloader,download_book,{target},'chapter',{
                single_chapter=true,offer_read=false,silent_completion=true,on_complete=context.complete,reading_auth_recovery=true,
                prepared_reader=reader,reading_cached_fallback=cached_fallback~=nil,
                bind_reader_open=true,read_current=download_current,
                on_reading_auth_updated=function(before,after)
                    if current() and context.fingerprint==before and Source.web_access(host.settings) then
                        context.fingerprint=after
                    end
                end,
            })
            if not launched then fail() elseif not accepted then M.cancel(host) end
        end)
        if not ok or not started then fail();return false end
        return true
    end
    if not launch() then return false end
    return true
end

return M
