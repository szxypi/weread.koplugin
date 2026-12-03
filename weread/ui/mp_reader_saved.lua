-- Browse verified local article copies from an open public-account document.
local Access = require('weread.lib.read_access')
local CacheOpen = require('weread.ui.cached_chapter_open')
local Content = require('weread.lib.content')
local Downloads = require('weread.lib.mp_saved_article_store')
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

function M.open_and_remember(host, book, article, path, dispatch_guard)
    local owner = account(host)
    local scope = owner and host.settings.get_auth_scope and host.settings:get_auth_scope()
    local key = scope and Identity.key(book, article)
    local stamp = key and CacheOpen.stamp(path)
    if not stamp then
        if dispatch_guard then
            dispatch_guard(false)
            return false
        end
        return host:openFile(path)
    end
    return host:openFile(path, function(reader)
        local next_host = reader and reader.weread
        if not next_host or not reader.document or reader.document.file ~= path
            or account(next_host) ~= owner or not next_host.settings:auth_scope_matches(scope)
            or not CacheOpen.matches_opened_file(path, stamp) then return end
        pcall(require('weread.lib.mp_saved_article_store').remember, next_host.library_db, owner,
            book.book_id or book.bookId, key, path, CacheOpen.stamp(path))
    end, nil, nil, dispatch_guard and { dispatch_guard=dispatch_guard })
end

local function verified_copies(host, id, file, owner, expected, active_stamp)
    local settings = host.settings
    local book, conflict = Access.load_cached_book(settings, id)
    if conflict then return end
    book = book or {book_id=id}
    local dir = Content.book_resolved_dir(settings, id, book):gsub('/+$', '')
    if (book.book_id or book.bookId) ~= id or file:sub(1, #dir + 1) ~= dir..'/' then return end

    local catalog = book.mp_articles
    if book._library_account_key and book._library_account_key ~= owner
        or type(catalog) ~= 'table' or #catalog > Identity.MAX_CATALOG then catalog = nil end
    local requested_key = expected and expected.reason ~= 'legacy' and expected.key
    local groups = owner and Downloads.candidates(host.library_db, owner, id, requested_key)
    local saved = groups and groups[id]
    local registered = saved and saved.articles or {}
    local result = {book={book_id=id, title=book.title or saved and saved.title, cache_dir=dir}, articles={}}
    local seen, registered_paths = {}, nil
    local relative_file = file:sub(#dir + 2)
    local active_key = relative_file:match('^mp%-articles/([a-f0-9]+)/[^/]+$')
    local legacy_file = not relative_file:find('/', 1, true)
    local checked_open_copy = false
    local function legacy_unambiguous(copy, key)
        if not registered_paths then
            registered_paths = {}
            for _, article in ipairs(registered) do
                local path = Content.mp_article_legacy_path(settings, book, article)
                local registered_key = Identity.key(book, article)
                local previous = registered_paths[path]
                registered_paths[path] = (previous == nil or previous == registered_key) and registered_key or false
            end
        end
        local path = copy.path:gsub('%.epub$', '.html')
        return registered_paths[path] == nil or registered_paths[path] == key
    end

    local function check(article, index, key, allow_legacy, exact_path)
        local ok, copy = pcall(M.cached_copy, settings, book, article, index, key, exact_path)
        if ok and copy and (copy.reason ~= 'legacy' or allow_legacy and legacy_unambiguous(copy, key)) then
            copy.exact = exact_path and true or nil
            return copy
        end
    end

    local function active_candidate(article, key, allow_legacy)
        if key == active_key then return true end
        if not legacy_file or not allow_legacy then return false end
        local path = Content.mp_article_legacy_path(settings, book, article)
        return file == path or file == path:gsub('%.html$', '.epub')
    end

    local function append(articles, allow_legacy)
        for index, article in ipairs(articles or {}) do
            local key = Identity.key(book, article)
            if key and not seen[key] and (not expected or key == expected.key) then
                local copy = check(article, index, key, allow_legacy, expected and expected.exact and expected.path)
                if active_stamp and not checked_open_copy and (not copy or copy.path ~= file)
                    and active_candidate(article, key, allow_legacy) then
                    -- The reader may still be using a retained version or an exact legacy copy.
                    -- One legacy check covers every identity sharing the old filename.
                    checked_open_copy = true
                    local exact = check(article, index, key, allow_legacy, file)
                    if exact and exact.stamp == active_stamp then copy = exact end
                end
                if copy and (not expected or copy.path == expected.path and copy.stamp == expected.stamp) then
                    seen[key] = true
                    local selected = {title=type(article.title) == 'string' and article.title or nil,
                        createTime=tonumber(article.createTime)}
                    if expected then
                        selected.reviewId, selected.originalId, selected.bookId = article.reviewId, article.originalId, article.bookId
                    end
                    result.articles[#result.articles + 1] = {copy=copy, article=selected}
                    if expected then return true end
                end
            end
        end
    end
    if not append(catalog, true) then append(registered, false) end
    return result
end

local function show_changed(host)
    host:showInfo(_('The saved article changed or is unavailable. Reopen its article list and try again.'))
end

local function reader_scope(host, id)
    local ui = host.ui
    local document = ui and ui.document
    local file = document and document.file
    if not Protocol.is_mp_book(id) or type(file) ~= 'string' or host._weread_suspended then return end
    local reader_current = reader_guard(host, ui, document, file)
    local epoch = host.discovery_epoch
    local owner = account(host)
    local root = host.settings.cache_dir
    local function same_reader()
        return reader_current() and host.settings.cache_dir == root
    end
    local function current() return same_reader() and host.discovery_epoch == epoch end
    return {ui=ui,document=document,file=file,owner=owner,same_reader=same_reader,current=current}
end

local function file_identity(stamp)
    return stamp:match('^[^:]+:[^:]+:')
end

local function resolve_adjacent(host,context,id,direction,active_stamp)
    local file,owner=context.file,context.owner
    local list=verified_copies(host,id,file,owner,nil,active_stamp)
    if not list then return end
    local open_identity=file_identity(active_stamp)
    local position
    for index,row in ipairs(list.articles) do
        local copy=row.copy
        if file_identity(copy.stamp)==open_identity then
            if position or copy.path~=file or copy.stamp~=active_stamp then return end
            position=index
        end
    end
    if not position then return end
    local source=list.articles[position].copy
    local active=verified_copies(host,id,file,owner,source)
    if not active or not active.articles[1] then return end
    local index=position+direction
    local target=list.articles[index]
    if not target then return {boundary=true} end
    local target_identity=file_identity(target.copy.stamp)
    for i,row in ipairs(list.articles) do
        if i~=index and file_identity(row.copy.stamp)==target_identity then return end
    end
    local fresh=verified_copies(host,id,file,owner,target.copy)
    if fresh and fresh.articles[1] then return {book=fresh.book,target=fresh.articles[1]} end
end

function M.move(host,id,direction)
    local context=reader_scope(host,id)
    if not context or direction~=-1 and direction~=1 or host.busy_message then return false end
    local origin=CacheOpen.active_file_stamp(host,context.file)
    if not origin then return show_changed(host) end
    local function current()
        local top=UIManager:getTopmostVisibleWidget()
        local job=host._cached_chapter_open
        return context.current() and (top==context.ui or job and job.owner==context.document and top==job.busy)
    end
    return CacheOpen.start(host,context.document,current,function()
        return resolve_adjacent(host,context,id,direction,origin)
    end,function(result)
        if not context.current() then return end
        if not result or CacheOpen.active_file_stamp(host,context.file)~=origin then return show_changed(host) end
        if result.boundary then
            return host:showInfo(_(direction<0 and 'You have reached the first downloaded article.'
                or 'You have reached the last downloaded article.'))
        end
        local target=result.target
        if not target then return show_changed(host) end
        local path,stamp=target.copy.path,target.copy.stamp
        local function context_valid()
            return context.same_reader() and CacheOpen.active_file_stamp(host,context.file)==origin
                and require('libs/libkoreader-lfs').symlinkattributes(path,'mode')=='file'
                and CacheOpen.stamp(path)==stamp
        end
        if not context_valid() then return show_changed(host) end
        return require('weread.ui.mp_record_recovery').open(host,result.book,target.article,path,{
            context_valid=context_valid,
            open_file=function(selected)
                if context_valid() then return M.open_and_remember(host,result.book,target.article,selected) end
            end,
        })
    end,{message=_('Checking downloaded articles…\nTap or press a key to cancel.'),max_bytes=65536})
end

function M.open(host, id)
    local context=reader_scope(host,id)
    if not context then return false end
    local document,file,owner,current=context.document,context.file,context.owner,context.current
    if not current() then return false end

    local before = host._mp_article_list_view
    local active_stamp = CacheOpen.active_file_stamp(host, file)
    local options = { message = _('Checking downloaded articles…\nTap or press a key to cancel.') }
    return CacheOpen.start(host, document, function()
        return current() and host._mp_article_list_view == before
    end, function()
        return verified_copies(host, id, file, owner, nil, active_stamp)
    end, function(result)
        if type(result) ~= 'table' or type(result.articles) ~= 'table' then return show_changed(host) end
        local rows, saved, active = {}, {}, nil
        local current_stamp = CacheOpen.active_file_stamp(host, file)
        for _, row in ipairs(result.articles) do
            rows[#rows + 1] = row.article
            saved[row.article] = row.copy
            if current_stamp and row.copy.path == file and row.copy.stamp == current_stamp then active = row.article end
        end
        if #rows == 0 then return host:showInfo(_('No downloaded articles.')) end
        host:showMPArticleList(result.book, rows, {
            current = current,
            saved = saved,
            active = active,
            open = function(proof, menu)
                local items = menu.item_table
                local function selected()
                    return current() and host._mp_article_list_view == menu and menu.item_table == items
                end
                if not selected() or host.busy_message then return end
                return CacheOpen.start(host, menu, selected, function()
                    return verified_copies(host, id, file, owner, proof)
                end, function(fresh)
                    local row = type(fresh) == 'table' and type(fresh.articles) == 'table' and fresh.articles[1]
                    if not row then return show_changed(host) end
                    if proof.path == file then
                        if CacheOpen.active_file_stamp(host, file) ~= proof.stamp then return show_changed(host) end
                        return UIManager:close(menu)
                    end
                    if CacheOpen.stamp(proof.path) ~= proof.stamp then return show_changed(host) end
                    -- Recovery keeps its own menu/epoch guard across the handoff.
                    return require('weread.ui.mp_record_recovery').open(host, fresh.book, row.article, proof.path, {
                        context_valid = context.same_reader,
                    })
                end, options)
            end,
        })
        return true
    end, options)
end

return M
