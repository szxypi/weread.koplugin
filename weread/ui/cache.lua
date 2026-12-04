-- Cache settings, directory selection, scanning, and cleanup UI.
local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local Content = require("weread.lib.content")
local logger = require("weread.lib.logger")
local NetworkLink = require("weread.lib.network_link")
local PathChooser = require("ui/widget/pathchooser")
local Scan = require("weread.lib.scan")
local ReadAccess = require("weread.lib.read_access")
local ShelfFilters = require("weread.lib.shelf_filters")
local ShelfFlags = require("weread.lib.shelf_flags")
local ShelfSnapshot = require("weread.lib.shelf_snapshot")
local UIManager = require("ui/uimanager")
local WeRead = require("weread.lib.protocol")

local PluginUtil = require("weread.lib.plugin_util")
local _ = PluginUtil.tr
local T = PluginUtil.T
local log_error = PluginUtil.log_error
local display_error = PluginUtil.display_error
local file_exists = PluginUtil.file_exists

local M = {}

function M:setMPImageDownload(enabled)
    local cache = self.settings:get("cache")
    cache.download_mp_images = enabled == true
    self.settings:set("cache", cache)
    self.settings:flush()
    logger.info(
        "image download setting changed:",
        "target=mp",
        "enabled=", tostring(cache.download_mp_images)
    )
end

-- Returns true if the directory is usable (creatable and writable), else false + message.
function M:validateDownloadDir(path)
    local lfs = require("libs/libkoreader-lfs")
    if type(path) ~= "string" or path == "" then
        return false, _("Invalid path.")
    end
    if not lfs.attributes(path, "mode") then
        os.execute("mkdir -p " .. string.format("%q", path))
        if not lfs.attributes(path, "mode") then
            return false, _("Directory does not exist and could not be created.")
        end
    end
    local test_file = path .. "/.weread_write_test"
    local f = io.open(test_file, "w")
    if not f then
        return false, _("Directory is not writable.")
    end
    f:close()
    os.remove(test_file)
    return true
end

function M:showDownloadDirPicker(touchmenu_instance)
    local current = self.settings:get_download_dir()
    local path_chooser = PathChooser:new{
        select_directory = true,
        select_file = false,
        path = current,
        onConfirm = function(path)
            local ok, err = self:validateDownloadDir(path)
            if not ok then
                self:showInfo(T(_("Cannot use this directory: %1"), err))
                return
            end
            local old_dir = self.settings:get_download_dir()
            self.settings:set_download_dir(path)
            logger.info("download directory changed:", path)
            if touchmenu_instance then
                touchmenu_instance:updateItems()
            end
            self:offerMoveBooksToNewDir(old_dir, path)
        end,
    }
    UIManager:show(path_chooser)
end

-- After the download directory changes, offer to move already-cached books from
-- their old locations into the new directory. Without this, old files stay behind
-- as orphans (still reachable via the stored paths, but not under the new root).
function M:offerMoveBooksToNewDir(old_dir, new_dir)
    if old_dir == new_dir then
        self:offerScanNewDir(new_dir, T(_("Download directory set to:\n%1"), new_dir))
        return
    end
    local lfs = require("libs/libkoreader-lfs")
    local books = self.settings:get("books", {})
    local movable = {}
    for book_id, book in pairs(books) do
        local src = Content.book_resolved_dir(self.settings, book_id, book)
        local dst = Content.book_cache_dir(self.settings, book_id)
        if src ~= dst then
            local attr = lfs.attributes(src)
            if attr and attr.mode == "directory" then
                table.insert(movable, { book_id = book_id, src = src, dst = dst })
            end
        end
    end
    if #movable == 0 then
        self:offerScanNewDir(new_dir, T(_("Download directory set to:\n%1"), new_dir))
        return
    end
    UIManager:show(ConfirmBox:new{
        text = T(_("Download directory changed. Move %1 cached book(s) to the new location?"), tostring(#movable)),
        ok_text = _("Move"),
        ok_callback = function()
            self:moveBooksToNewDir(movable, new_dir)
        end,
        cancel_text = _("Keep"),
        cancel_callback = function()
            self:offerScanNewDir(new_dir, T(_("Download directory set to:\n%1\nExisting downloads stay in the old location."), new_dir))
        end,
    })
end

function M:moveBooksToNewDir(movable, new_dir)
    self:showBusy(_("Moving cached books..."))
    UIManager:scheduleIn(0.1, function()
        local books = self.settings:get("books", {})
        local moved, skipped, failed = 0, 0, 0
        local collection_updates = {}
        for _i, m in ipairs(movable) do
            local ok, reason = self:moveBookDir(m.src, m.dst)
            if ok then
                local book = books[m.book_id]
                if book then
                    local old_cached_full_book = book.cached_full_book or book.cached_file
                    book.cache_dir = m.dst
                    book.cached_file = self:remapCachedPath(book.cached_file, m.dst)
                    book.cached_full_book = self:remapCachedPath(
                        book.cached_full_book, m.dst)
                    local new_cached_full_book = book.cached_full_book or book.cached_file
                    if old_cached_full_book and new_cached_full_book ~= old_cached_full_book then
                        table.insert(collection_updates, {
                            old_path = old_cached_full_book,
                            new_path = new_cached_full_book,
                        })
                    end
                    if type(book.cached_chapters) == "table" then
                        for uid, path in pairs(book.cached_chapters) do
                            book.cached_chapters[uid] = self:remapCachedPath(path, m.dst)
                        end
                    end
                end
                moved = moved + 1
            elseif reason == "target_exists" then
                skipped = skipped + 1
                logger.warn("skip move, target exists:", m.dst)
            else
                failed = failed + 1
                logger.err("move book cache failed:", m.src, "->", m.dst)
            end
        end
        if #collection_updates > 0 then
            -- After mv, updateItem may miss the old key (realpath fails).
            -- remove + add is more reliable while the new file is on disk.
            pcall(function()
                local ReadCollection = require("readcollection")
                local name = self.settings.collection_name or "weread"
                if not ReadCollection.coll then
                    ReadCollection:_read()
                end
                for _i, update in ipairs(collection_updates) do
                    ReadCollection:removeItem(update.old_path, name, true)
                    if file_exists(update.new_path)
                        and not ReadCollection:isFileInCollection(update.new_path, name) then
                        ReadCollection:addItem(update.new_path, name)
                    end
                end
                ReadCollection:write({ [name] = true })
            end)
        end
        self.settings:set("books", books)
        self.settings:flush()
        self:closeBusy()
        local message
        if skipped == 0 and failed == 0 then
            message = T(_("Moved %1 book(s) to:\n%2"), tostring(moved), new_dir)
        else
            message = T(_("Moved %1 book(s). %2 skipped (target already exists), %3 failed. These stay in the old location."), tostring(moved), tostring(skipped), tostring(failed))
        end
        self:offerScanNewDir(new_dir, message)
    end)
end

-- Move one book directory to dst. Uses `mv`, which (unlike os.rename) handles
-- moves across filesystems, e.g. internal storage to an SD card. Returns
-- true on success, or false plus a reason ("target_exists" / "move_failed").
function M:moveBookDir(src, dst)
    if src == dst then
        return true
    end
    local lfs = require("libs/libkoreader-lfs")
    if lfs.attributes(dst) then
        -- The target already exists. Since the new directory is user-selected, it
        -- may be unrelated user data that only happens to share the sanitized name.
        -- Never delete it; leave the book in its old location instead.
        return false, "target_exists"
    end
    local parent = dst:match("^(.*)/[^/]+$")
    if parent then
        os.execute("mkdir -p " .. string.format("%q", parent))
    end
    local status = os.execute("mv -f " .. string.format("%q", src) .. " " .. string.format("%q", dst))
    if status == true or status == 0 then
        return true
    end
    return false, "move_failed"
end

-- Rewrite a stored absolute file path to sit under the new book directory,
-- keeping the original filename.
function M:remapCachedPath(path, dst)
    if type(path) ~= "string" then
        return path
    end
    local name = path:match("[^/]+$")
    if not name then
        return path
    end
    return dst .. "/" .. name
end

local SHELF_SORT_OPTIONS = {
    { key = "time_desc", label = _("Last read time (newest first)"), short = _("Newest") },
    { key = "time_asc",  label = _("Last read time (oldest first)"), short = _("Oldest") },
    { key = "default",   label = _("Default order"), short = _("Default") },
    { key = "name_asc",  label = _("Title A-Z"), short = "A–Z" },
    { key = "name_desc", label = _("Title Z-A"), short = "Z–A" },
    { key = "author_asc", label = _("Author A-Z"), short = _("Author A-Z") },
    { key = "author_desc", label = _("Author Z-A"), short = _("Author Z-A") },
    { key = "progress_desc", label = _("Cached progress (highest first)"), short = _("Progress descending") },
    { key = "progress_asc", label = _("Cached progress (lowest first)"), short = _("Progress ascending") },
}

local function shelfSortLabel(sort_key)
    for _i, opt in ipairs(SHELF_SORT_OPTIONS) do
        if opt.key == sort_key then
            return opt.label
        end
    end
    return SHELF_SORT_OPTIONS[1].label
end

function M:shelfSortSummary()
    local sort_key = self.settings:get("shelf").sort_order
    for _i, opt in ipairs(SHELF_SORT_OPTIONS) do
        if opt.key == sort_key then return opt.short end
    end
    return SHELF_SORT_OPTIONS[1].short
end

local SHELF_FILTER_OPTIONS = {
    { dim = "reading",  value = "finished",       label = _("Only show finished books"),       short = _("Finished") },
    { dim = "reading",  value = "unfinished",     label = _("Only show unfinished books"),     short = _("Unfinished") },
    { dim = "reading",  value = "progress_zero",  label = _("Unread (known progress is 0%)"), short = _("Unread · progress") },
    { dim = "reading",  value = "progress_active",label = _("Reading (known progress above 0%)"), short = _("Reading · progress") },
    { dim = "download", value = "downloaded",     label = _("Only show downloaded books"),     short = _("Downloaded") },
    { dim = "download", value = "not_downloaded", label = _("Only show not-downloaded books"), short = _("Not downloaded") },
    { dim = "pin", value = "pinned", label = _("Only show pinned books"), short = _("Pinned") },
}

function M:shelfFilterSummary()
    local filters = self.shelf_filters or {}
    local parts = {}
    for _i, opt in ipairs(SHELF_FILTER_OPTIONS) do
        if filters[opt.dim] == opt.value then
            table.insert(parts, opt.short)
        end
    end
    if #parts == 0 then
        return _("All")
    end
    return table.concat(parts, " / ")
end

function M:saveShelfFilters()
    local db = self.library_db
    local account = db and db.accountKey and db:accountKey()
    local filters = ShelfFilters.normalize(self.shelf_filters)
    if account and type(db.putProfileState) == 'function' then
        local ok, saved = pcall(db.putProfileState, db, ShelfFilters.KEY, filters)
        if db:accountKey() ~= account then return end
        if ok and saved == true then
            self._shelf_unsaved_filters = nil
        else
            self._shelf_unsaved_filters = account
            if self.showTransientInfo then
                self:showTransientInfo(_('Could not save the bookshelf filters. They are still active for this session.'), 4)
            end
        end
        return
    end
    local shelf = self.settings:get("shelf")
    shelf.filter_reading = filters.reading
    shelf.filter_download = filters.download
    shelf.filter_pin = filters.pin
    self.settings:set("shelf", shelf)
    self.settings:flush()
end

function M:bookMatchesFilters(book, saved_books, downloaded_cache, pending_downloads, local_pins)
    local filters = self.shelf_filters or {}
    if filters.pin == "pinned" and not ShelfFlags.is_pinned(book, local_pins) then return false end
    local finished=ShelfFlags.display(book,'finished')
    if filters.reading == "finished" and finished~=true then return false end
    if filters.reading == "unfinished" and finished~=false then return false end
    if filters.reading == "progress_zero" or filters.reading == "progress_active" then
        local value=book._shelf_progress_exact
        if finished~=false or type(value)~='number' or value~=value or value<0 or value>100 then return false end
        if filters.reading=='progress_zero' and value~=0 or filters.reading=='progress_active' and value<=0 then return false end
    end
    if filters.download then
        local is_downloaded = self:isBookDownloaded(book, saved_books, downloaded_cache, pending_downloads)
        if filters.download == "downloaded" and not is_downloaded then return false end
        if filters.download == "not_downloaded" and is_downloaded then return false end
    end
    return true
end

function M:showShelfSortOptions(on_sorted, origin)
    local Popup=require('weread.ui.shelf_popup')
    local dialog
    local function current()
        return not origin or origin.is_current() and Popup.current(origin.owner,dialog)
    end
    local current_sort = self.settings:get("shelf").sort_order or "default"
    local buttons = {}
    for _i, opt in ipairs(SHELF_SORT_OPTIONS) do
        table.insert(buttons, {
            {
                text = opt.label,
                checked_func = function()
                    return opt.key == current_sort
                end,
                -- Defer close+refresh so Button's post-tap checkmark repaint runs
                -- against the still-shown dialog (avoids a ghost label on close).
                callback = function()
                    UIManager:nextTick(function()
                        if not current() then return end
                        if origin then Popup.close(origin.owner) else UIManager:close(dialog) end
                        local shelf = self.settings:get("shelf")
                        shelf.sort_order = opt.key
                        self.settings:set("shelf", shelf)
                        self.settings:flush()
                        on_sorted()
                    end)
                end,
            },
        })
    end
    if origin and type(self.shelf_regular)=='table' then
        buttons[#buttons+1]={{text=_('Update all bookshelf progress'),callback=function()
            UIManager:nextTick(function()
                if not current() then return end
                if self.cancelShelfProgress then self:cancelShelfProgress() end
                Popup.close(origin.owner)
                require('weread.ui.shelf_progress_all').start(self,origin,on_sorted)
            end)
        end}}
    end
    dialog = ButtonDialog:new{
        title = _("Sort by"),
        title_align = "center",
        buttons = buttons,
    }
    if origin then Popup.show(origin.owner,dialog) else UIManager:show(dialog) end
end

function M:showShelfFilterOptions(on_changed, origin)
    local Popup=require('weread.ui.shelf_popup')
    local dialog
    if not self.shelf_filters and self.loadShelfFilters then self:loadShelfFilters() end
    self.shelf_filters = self.shelf_filters or {}
    local filters = self.shelf_filters
    local db = self.library_db
    local account = db and db.accountKey and db:accountKey()
    local auth = not origin and self.settings.get_auth_scope and self.settings:get_auth_scope()
    local selected = false
    local function current()
        if selected or self.shelf_filters ~= filters or self.library_db ~= db then return false end
        if origin then return origin.is_current() and Popup.current(origin.owner,dialog) end
        if db and db.accountKey and db:accountKey() ~= account then return false end
        if auth then return self.settings:auth_scope_matches(auth) end
        return not self.settings.get_auth_scope or not self.settings:get_auth_scope()
    end
    local buttons = {
        {
            {
                text = _("All"),
                checked_func = function()
                    return filters.reading == nil and filters.download == nil and filters.pin == nil
                end,
                callback = function()
                    UIManager:nextTick(function()
                        if not current() then return end
                        selected = true
                        if origin then Popup.close(origin.owner) else UIManager:close(dialog) end
                        filters.reading = nil
                        filters.download = nil
                        filters.pin = nil
                        self:saveShelfFilters()
                        on_changed()
                    end)
                end,
            },
        },
    }
    for _i, opt in ipairs(SHELF_FILTER_OPTIONS) do
        table.insert(buttons, {
            {
                text = opt.label,
                checked_func = function()
                    return filters[opt.dim] == opt.value
                end,
                callback = function()
                    UIManager:nextTick(function()
                        if not current() then return end
                        selected = true
                        if origin then Popup.close(origin.owner) else UIManager:close(dialog) end
                        -- Toggle within the dimension: re-tapping clears it, else select.
                        if filters[opt.dim] == opt.value then filters[opt.dim] = nil
                        else filters[opt.dim] = opt.value end
                        self:saveShelfFilters()
                        on_changed()
                        if (filters.reading=='progress_zero' or filters.reading=='progress_active') and self.showTransientInfo then
                            self:showTransientInfo(_('Progress filters use cached values, which may be old. Unknown progress is hidden; update all bookshelf progress to refresh.'), 5)
                        end
                    end)
                end,
            },
        })
    end
    if origin and type(self.shelf_regular)=='table' then
        buttons[#buttons+1]={{text=_('Update all bookshelf progress'),callback=function()
            UIManager:nextTick(function()
                if not current() then return end
                if self.cancelShelfProgress then self:cancelShelfProgress() end
                Popup.close(origin.owner)
                require('weread.ui.shelf_progress_all').start(self,origin,on_changed)
            end)
        end}}
    end
    dialog = ButtonDialog:new{
        title = _("Filter by"),
        title_align = "center",
        buttons = buttons,
    }
    if origin then Popup.show(origin.owner,dialog) else UIManager:show(dialog) end
end

function M:bookRecordHasDownload(record)
    if type(record) ~= "table" then return false end
    if file_exists(record.cached_full_book) or file_exists(record.cached_file) then
        return true
    end
    for _uid, path in pairs(type(record.cached_chapters)=='table' and record.cached_chapters or {}) do
        if file_exists(path) then return true end
    end
    return false
end

local function native_cache_scope(host)
    if not host.settings.get_auth_scope or not host.settings.auth_scope_matches
        or not host.library_db or not host.library_db.accountKey then return end
    local scope=host.settings:get_auth_scope()
    if not scope or type(scope.vid)~='string' then return end
    local owner
    return scope,function()
        owner=owner or require('weread.lib.crypto').sha256_hex('weread-library:'..scope.vid):sub(1,20)
        return host.library_db:accountKey()==owner and host.settings:auth_scope_matches(scope)
    end
end

function M:nativeChapterCachePresent(book_id, repair_current)
    local scope,authorized=native_cache_scope(self)
    if not scope then return false end
    local cache=require('weread.lib.native_direct_cache')
    if not repair_current then
        return cache.present(self.settings,scope.vid,book_id,nil,authorized)
    end
    -- Check for a book directory before reading authorization. The worker still
    -- checks authorization before reading a marker and during repair.
    return cache.present(self.settings,scope.vid,book_id,function()
        return repair_current() and authorized()
    end,authorized)
end

function M:nativeChapterPresenceRecovery(current)
    local scope,authorized=native_cache_scope(self)
    if scope then
        return require('weread.lib.native_direct_cache').presence_recovery(self.settings,scope.vid,function()
            return current() and authorized()
        end)
    end
end

function M:nativeChapterPresenceMatches(book_id,proof)
    local scope,authorized=native_cache_scope(self)
    if not scope then return false end
    return require('weread.lib.native_direct_cache').matches_presence(self.settings,scope.vid,book_id,proof,authorized)
end

function M:isBookDownloaded(book, saved_books, downloaded_cache, pending_downloads)
    local book_id = ShelfSnapshot.persisted_id(book)
    if not book_id then
        return false
    end
    if downloaded_cache and downloaded_cache[book_id] ~= nil then
        return downloaded_cache[book_id]
    end
    local record,conflict = ReadAccess.cached_book(saved_books or ReadAccess.book_lookup(self.settings),book_id)
    if conflict then
        if downloaded_cache then downloaded_cache[book_id]=false end
        return false
    end
    local is_downloaded = self:bookRecordHasDownload(record)
    local native_directory
    if not is_downloaded then is_downloaded,native_directory=self:nativeChapterCachePresent(book_id) end
    if not is_downloaded and pending_downloads then
        local retained=require('weread.ui.retained_chapters').may_have_copies(self,record) and record
        if native_directory or retained then pending_downloads[book_id]={native=native_directory,retained=retained} end
    end
    if downloaded_cache then
        downloaded_cache[book_id] = is_downloaded or false
    end
    return is_downloaded
end

function M:shelfToolbarItems(with_filters, refresh)
    local sort_order = self.settings:get("shelf").sort_order
    local items = {
        {
            text = _("Sort"),
            mandatory = T(_("%1 \u{25BE}"), shelfSortLabel(sort_order)),
            callback = self:safeCallback(_("Sort"), function()
                self:showShelfSortOptions(refresh)
            end),
        },
    }
    if with_filters then
        table.insert(items, {
            text = _("Filter"),
            mandatory = T(_("%1 \u{25BE}"), self:shelfFilterSummary()),
            callback = self:safeCallback(_("Filter"), function()
                self:showShelfFilterOptions(refresh)
            end),
        })
    end
    items[#items].separator = true -- divide the toolbar rows from the book list
    return items
end

local function scan_cache_inventory(host)
    local entries = {}
    local seen_dirs = {}
    local total_size = 0
    local mp_total_size = 0
    local scan = require("weread.lib.book_cache_cleanup").scan

    local function add_cache_entry(book_id, title, book_dir)
        if seen_dirs[book_dir] then
            return
        end
        seen_dirs[book_dir] = true
        local ok, plan = pcall(scan, book_dir, book_id)
        local size, file_count = ok and plan.bytes or 0, ok and plan.files or 0
        if file_count == 0 then
            return
        end
        local is_mp = WeRead.is_mp_book(book_id)
        total_size = total_size + size
        if is_mp then
            mp_total_size = mp_total_size + size
        end
        table.insert(entries, {
            book_id = book_id,
            title = title or book_id,
            size = size,
            file_count = file_count,
            is_mp = is_mp,
        })
    end

    -- Only list plugin-owned entries tracked in the books table. Scanning the
    -- filesystem would list unrelated subfolders when cache_dir is a user-selected
    -- library directory, and deleting one would rm -rf a non-WeRead folder.
    for book_id, book in pairs(host.settings:get("books", {})) do
        add_cache_entry(book_id, book.title, Content.book_resolved_dir(host.settings, book_id, book))
    end

    table.sort(entries, function(a, b)
        if a.is_mp ~= b.is_mp then
            return a.is_mp
        end
        return tostring(a.title):lower() < tostring(b.title):lower()
    end)
    return {entries=entries, total_size=total_size, mp_total_size=mp_total_size}
end

local function format_cache_size(bytes)
    return bytes < 1024 * 1024 and string.format("%.0f KB", bytes / 1024)
        or string.format("%.1f MB", bytes / 1024 / 1024)
end

local function cancel_cache_inventory(host)
    local worker=host._cache_inventory
    if not worker then return end
    host._cache_inventory=nil
    worker:cancel()
end

function M:closeCacheManagement()
    cancel_cache_inventory(self)
    if self._cache_relink then require("weread.ui.cache_relink").cancel(self) end
    local menu=self.cache_menu
    self.cache_menu=nil
    if menu then UIManager:close(menu) end
end

function M:showCacheManagement()
    self:closeCacheManagement()
    local menu, in_scope
    local cache_dir=self.settings.cache_dir
    local function current()
        return in_scope and in_scope() and not self._weread_suspended and self.settings.cache_dir==cache_dir
    end
    local function guarded(label,callback)
        return self:safeCallback(label,function()
            if current() then callback() end
        end)
    end
    local manage={
        text = _("Manage unfinished downloads"),
        post_text = _("Unfinished EPUB downloads are kept during cache cleanup."),
        callback = guarded(_("Manage unfinished downloads"), function()
            self:closeCacheManagement()
            require('weread.ui.download_library').show(self)
        end),
    }
    local loading={manage,{text=_("Scanning local cache..."),select_enabled=false}}
    local function display(result)
        local items={manage,{
            text = T(_("[Cleanup] Clear all public account cache (%1)"),format_cache_size(result.mp_total_size)),
            callback = guarded(_("Clear all public account cache"),function() self:confirmClearSelectedCaches(true) end),
        },{
            text = T(_("[Cleanup] Clear all cache (%1)"),format_cache_size(result.total_size)),
            separator = true,
            callback = guarded(_("Clear all cache"),function() self:confirmClearSelectedCaches(false) end),
        }}
        for _index,entry in ipairs(result.entries) do
            items[#items+1]={
                text = entry.title,
                post_text = T(_("%1 files, %2"),tostring(entry.file_count),format_cache_size(entry.size)),
                mandatory = entry.is_mp and _("Public Account") or "",
                callback = guarded(entry.title,function() self:confirmClearBookCache(entry.book_id,entry.title) end),
            }
        end
        menu:switchItemTable(nil,items)
    end
    local function start()
        if not current() or self._cache_inventory then return end
        local function failed()
            menu:switchItemTable(nil,{manage,{
                text=_("Could not scan local cache. Tap to retry."),
                callback=guarded(_("Scanning local cache..."),function()
                    menu:switchItemTable(nil,loading)
                    start()
                end),
            }})
        end
        local ok,worker=pcall(function()
            return require('weread.lib.memory_worker'):new{
                scheduler=UIManager,codec=self.client,max_bytes=8*1024*1024,fast_start=true,
            }
        end)
        if not ok or not worker then failed();return end
        self._cache_inventory=worker
        local function complete(result)
            if self._cache_inventory~=worker then return end
            cancel_cache_inventory(self)
            if not current() then
                if self.cache_menu==menu then self:closeCacheManagement() end
            elseif result then display(result)
            else failed() end
        end
        local called,started=pcall(worker.start,worker,function() return scan_cache_inventory(self) end,complete)
        if not called or not started then complete(nil) end
    end

    menu=self:showList(_("Cache management"),loading)
    if not menu then return end
    self.cache_menu=menu
    in_scope=require('weread.ui.page_scope').capture(self,menu,'cache_menu',{allow_shelf_snapshot_change=true})
    local closed=menu.onCloseWidget
    menu.onCloseWidget=function(widget,...)
        widget._shelf_closed=true
        if self.cache_menu==widget then
            self.cache_menu=nil
            cancel_cache_inventory(self)
            if self._cache_relink then require("weread.ui.cache_relink").cancel(self) end
        end
        local cleanup=self.book_cache_cleanup_job
        if cleanup and cleanup.owner.menu==widget then self:cancelBookCacheCleanup() end
        if closed then return closed(widget,...) end
    end
    start()
    return menu
end

function M:refreshCacheManagement(message)
    self:showCacheManagement()
    if message then
        self:showTransientInfo(message)
    end
end

-- Register manually copied content under a download root into the books table.
-- Only directories whose name matches a shelf book id in `allowed` are imported
-- (see weread/lib/scan.lua), so unrelated folders in a user-selected download dir can
-- never be registered and later removed by cache cleanup.
function M:scanLocalCache(root, allowed, dry_run)
    local lfs = require("libs/libkoreader-lfs")
    local books = self.settings:get("books", {})
    local added, updated = Scan.scan_root({
        root = root,
        fs = lfs,
        books = books,
        allowed = allowed,
        is_mp = WeRead.is_mp_book,
        dry_run = dry_run,
        now = os.time(),
    })
    if not dry_run then
        self.settings:set("books", books)
        self.settings:flush()
    end
    return added, updated
end

-- Build the set of importable directory names from the user's WeRead shelf.
-- Must be called from an online context; raises on API failure.
function M:fetchShelfAllowedMap()
    local result = self.client:get_shelf()
    local allowed = {}
    local books = type(result) == "table"
        and type(result.books) == "table"
        and result.books
        or {}
    for _i, book in ipairs(books) do
        if book.bookId then
            allowed[Content.book_dir_name(book.bookId)] = {
                book_id = book.bookId,
                title = book.title,
                author = book.author,
            }
        end
    end
    return allowed
end

function M:confirmScanLocalCache()
    if NetworkLink.protected(self) then
        return require("weread.ui.cache_relink").start(self, self.settings.cache_dir)
    end
    if not self.settings:is_api_configured() then
        self:showInfo(_("Scanning requires the official API key to match folders against your WeRead shelf."))
        return
    end
    self:runOnlineTask(_("Scan and match local books"), function()
        self:showBusy(_("Scanning local cache..."))
        local ok, allowed = pcall(function()
            return self:fetchShelfAllowedMap()
        end)
        if not ok then
            self:closeBusy()
            logger.err("scan shelf fetch failed:", log_error(allowed))
            self:showInfo(T(_("%1 failed:\n%2"), _("Scan and match local books"), display_error(allowed)))
            return
        end
        local added, updated = self:scanLocalCache(self.settings.cache_dir, allowed)
        self:closeBusy()
        self:refreshCacheManagement(T(_("Scan complete. %1 added, %2 updated."),
            tostring(added), tostring(updated)))
    end)
end

-- After the download directory changes, offer to register untracked items
-- already sitting in the new directory (e.g. manually copied in), as well as
-- known books whose stored paths became stale and need rebinding to the files
-- found here. base_message is shown when there is nothing to import or the user
-- skips. Importing requires matching against the shelf, so without an API key
-- or network the scan is silently skipped; it can be run later from Cache
-- management.
function M:offerScanNewDir(new_dir, base_message)
    if NetworkLink.protected(self) then
        return require("weread.ui.cache_relink").start(self, new_dir, base_message)
    end
    if not self.settings:is_api_configured() or not self:isNetworkOnline() then
        self:showInfo(base_message)
        return
    end
    self:runOnlineTask(_("Scan and match local books"), function()
        local ok, allowed = pcall(function()
            return self:fetchShelfAllowedMap()
        end)
        if not ok then
            logger.warn("skip scan, shelf fetch failed:", log_error(allowed))
            self:showInfo(base_message)
            return
        end
        local pending_added, pending_updated = self:scanLocalCache(new_dir, allowed, true)
        if pending_added + pending_updated == 0 then
            self:showInfo(base_message)
            return
        end
        UIManager:show(ConfirmBox:new{
            text = T(_("Found %1 new and %2 outdated item(s) in the new directory. Import them?"),
                tostring(pending_added), tostring(pending_updated)),
            ok_text = _("Import"),
            ok_callback = function()
                local added, updated = self:scanLocalCache(new_dir, allowed)
                self:showInfo(T(_("Imported %1 new and %2 updated item(s)."), tostring(added), tostring(updated)))
            end,
            cancel_text = _("Skip"),
            cancel_callback = function()
                self:showInfo(base_message)
            end,
        })
    end)
end

function M:confirmClearBookCache(book_id, title, on_cleared, full_path)
    local copy=full_path and {path=full_path}
    return require('weread.ui.book_cache_cleanup').show(self,{book_id},title,on_cleared,copy)
end

local function cache_ids(host,mp_only)
    local ids={}
    local books=host.settings.get_book_indexes and host.settings:get_book_indexes() or host.settings:get('books',{})
    for id in pairs(books) do
        if not mp_only or WeRead.is_mp_book(id) then ids[#ids+1]=id end
    end
    table.sort(ids,function(a,b) return tostring(a)<tostring(b) end)
    return ids
end

function M:confirmClearSelectedCaches(mp_only)
    return require('weread.ui.book_cache_cleanup').show(self,cache_ids(self,mp_only))
end

function M:cancelBookCacheCleanup()
    return require('weread.ui.book_cache_cleanup').cancel(self)
end

local function annotation_document_paths(book)
    local paths, seen = {}, {}
    local function add(path)
        if type(path) == "string" and path ~= "" and not seen[path] then
            seen[path] = true
            paths[#paths + 1] = path
        end
    end
    if type(book) ~= "table" then return paths end
    add(book.cached_file)
    add(book.cached_full_book)
    for _, path in pairs(book.cached_chapters or {}) do add(path) end
    for path in pairs(book.annotation_documents or {}) do add(path) end
    return paths
end

function M:clearBookAnnotationData(book_id, book)
    local request = self._external_annotation_sync
    if request and request.context
        and tostring(request.context.book_id) == tostring(book_id)
        and self._cancelUnifiedAnnotationSync then
        self:_cancelUnifiedAnnotationSync()
    end
    local pending = self._annotation_pending_prefetch
    if pending and pending.context
        and tostring(pending.context.book_id) == tostring(book_id) then
        self._annotation_pending_prefetch = nil
    end

    local ok, clear_err = pcall(function()
        local store = self.annotation_store
            or require("weread.lib.annotation_store"):new(self.settings)
        local cleared, err = store:clearBook(book_id)
        if not cleared then error(err or "annotation database delete failed") end
        local legacy = self.external_annotations_db
        if legacy then
            for _, path in ipairs(annotation_document_paths(book)) do
                local removed, legacy_err = legacy:clearDocument(path)
                if not removed then error(legacy_err or "legacy annotation database delete failed") end
            end
        end
    end)
    if not ok then
        logger.warn("annotation cache cleanup failed:", tostring(clear_err))
        return false, tostring(clear_err)
    end

    if self._annotation_context
        and tostring(self._annotation_context.book_id) == tostring(book_id) then
        self._annotation_context = nil
        self._unified_annotations_active = nil
        if self._xpointer_overlay then self._xpointer_overlay:setRecords({}) end
    end
    return true
end

-- Direct entry points share the same checked backend as the interactive flow.
function M:clearBookCache(book_id)
    return require('weread.ui.book_cache_cleanup').run(self,{book_id})
end

function M:clearAllMPCache()
    return require('weread.ui.book_cache_cleanup').run(self,cache_ids(self,true))
end

function M:clearAllCache()
    return require('weread.ui.book_cache_cleanup').run(self,cache_ids(self,false))
end

return M
