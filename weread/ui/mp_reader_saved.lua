-- Browse verified local article copies from an open public-account document.
local CacheOpen = require('weread.ui.cached_chapter_open')
local Content = require('weread.lib.content')
local Identity = require('weread.lib.mp_cache_identity')
local Protocol = require('weread.lib.protocol')
local UIManager = require('ui/uimanager')
local _ = require('weread.lib.plugin_util').tr

local M = {}

local function account(host)
    return host.library_db and host.library_db:accountKey()
end

local function reader_guard(host, ui, document, file)
    local settings = host.settings
    local auth = settings.get_auth_scope and settings:get_auth_scope()
    local auth_epoch = settings:get('auth_epoch', 0)
    local session = host._reader_session_gen
    local owner_account = account(host)
    return function()
        if host._weread_suspended or host.ui ~= ui or ui.document ~= document or document.file ~= file
            or host._reader_session_gen ~= session or host.settings ~= settings or account(host) ~= owner_account
            or settings:get('auth_epoch', 0) ~= auth_epoch then return false end
        if auth then return settings:auth_scope_matches(auth) end
        return not settings.get_auth_scope or not settings:get_auth_scope() and not settings:get_auth_scope(true)
    end
end

local function owns_file(settings, book, id, file)
    if type(book) ~= 'table' or (book.book_id or book.bookId) ~= id then return false end
    local root = Content.book_resolved_dir(settings, id, book):gsub('/+$', '') .. '/'
    return file:sub(1, #root) == root
end

function M.cached_copy(settings, book, article, index, key, exact_path)
    local path, reason
    if exact_path then
        local input = require('weread.lib.mp_record_recovery').capture(settings, book, article, exact_path)
        if not input or input.key ~= key or not input.info or input.info.size == 0 then return end
        path, reason = exact_path, input.legacy and 'legacy' or nil
    else
        path, reason = Content.mp_article_cached_path(settings, book, article)
    end
    local stamp = CacheOpen.stamp(path)
    if not stamp then return end
    if reason == 'legacy' and not exact_path then
        local input = require('weread.lib.mp_record_recovery').capture(settings, book, article, path)
        if not input or not input.info or input.info.size == 0 then return end
    end
    if path:match('%.epub$') and require('weread.lib.source_archive').epub_container_readable(path) == false then return end
    if CacheOpen.stamp(path) ~= stamp then return end
    return { index = index, key = key, path = path, stamp = stamp, reason = reason }
end

function M.open_and_remember(host, book, article, path)
    local owner = account(host)
    local scope = owner and host.settings.get_auth_scope and host.settings:get_auth_scope()
    local key = scope and Identity.key(book, article)
    local stamp = key and CacheOpen.stamp(path)
    if not stamp then return host:openFile(path) end
    return host:openFile(path, function(reader)
        local next_host = reader and reader.weread
        if not next_host or not reader.document or reader.document.file ~= path
            or account(next_host) ~= owner or not next_host.settings:auth_scope_matches(scope)
            or not CacheOpen.matches_opened_file(path, stamp) then return end
        pcall(require('weread.lib.mp_saved_article_store').remember, next_host.library_db, owner,
            book.book_id or book.bookId, key, path, CacheOpen.stamp(path))
    end)
end

local function verified_copies(settings, book, articles)
    local copies, seen = {}, {}
    for index, article in ipairs(articles) do
        local key = Identity.key(book, article)
        if key and not seen[key] then
            local ok, copy = pcall(M.cached_copy, settings, book, article, index, key)
            if ok and copy then
                seen[key] = true
                copies[#copies + 1] = copy
            end
        end
    end
    return copies
end

local function current_copy(host, id, file, proof)
    local articles, book = host:getCachedMPArticles(id)
    if not owns_file(host.settings, book, id, file) or type(articles) ~= 'table' then return end
    local article = articles[proof.index]
    if Identity.key(book, article) ~= proof.key then return end
    local path = Content.mp_article_cached_path(host.settings, book, article)
    if path == proof.path and CacheOpen.stamp(path) == proof.stamp then return book, article end
end

local function show_changed(host)
    host:showInfo(_('The saved article changed or is unavailable. Reopen its article list and try again.'))
end

function M.open(host, id)
    local ui = host.ui
    local document = ui and ui.document
    local file = document and document.file
    if not Protocol.is_mp_book(id) or type(file) ~= 'string' or host._weread_suspended then return false end
    local reader_current = reader_guard(host, ui, document, file)
    local epoch = host.discovery_epoch
    local function current() return reader_current() and host.discovery_epoch == epoch end
    if not current() then return false end

    local articles, book = host:getCachedMPArticles(id)
    local settings = host.settings
    if type(articles) ~= 'table' or #articles == 0 or #articles > Identity.MAX_CATALOG
        or not owns_file(settings, book, id, file) then
        host:showInfo(_('No downloaded articles.'))
        return true
    end

    local before = host._mp_article_list_view
    return CacheOpen.start(host, document, function()
        return current() and host._mp_article_list_view == before
    end, function()
        return verified_copies(settings, book, articles)
    end, function(result)
        if type(result) ~= 'table' then return show_changed(host) end
        local rows, saved = {}, {}
        for _, proof in ipairs(result) do
            local article = articles[proof.index]
            if article and proof.key == Identity.key(book, article) then
                rows[#rows + 1] = article
                saved[article] = proof
            end
        end
        if #rows == 0 then return host:showInfo(_('No downloaded articles.')) end
        host:showMPArticleList(book, rows, {
            current = current,
            saved = saved,
            open = function(proof, menu)
                if not current() or host._mp_article_list_view ~= menu then return end
                local ok, fresh, article = pcall(current_copy, host, id, file, proof)
                if not ok or not fresh then return show_changed(host) end
                if proof.path == file then return UIManager:close(menu) end
                -- Recovery keeps its own menu/epoch guard across the handoff.
                -- The external guard follows the original reader and login.
                return require('weread.ui.mp_record_recovery').open(host, fresh, article, proof.path, {
                    context_valid = reader_current,
                })
            end,
        })
        return true
    end, { message = _('Checking downloaded articles…\nTap or press a key to cancel.') })
end

return M
