local DataStorage = require("datastorage")
local BookStore = require("weread.lib.book_store")
local Cookie = require("weread.lib.cookie")
local LuaSettings = require("luasettings")
local lfs = require("libs/libkoreader-lfs")

local Settings = {}
Settings.__index = Settings
Settings.AUTH_SCHEMA_VERSION = 1

local defaults = {
    auth_schema_version = Settings.AUTH_SCHEMA_VERSION,
    auth_epoch = 0,
    device_fingerprint = "",
    api_key = "",
    cookies = {},
    wr_ticket = "",
    wr_wrpa = "",
    account = {
        name = "",
        user_vid = "",
        login_method = "",
        login_time = 0,
    },
    books = {},
    downloads = {},
    prefer_eink_chapters = false,
    sync = {
        pull_on_open = false,
        upload_on_close = false,
        ask_on_conflict = true,
        upload_interval_minutes = 0,
    },
    cache = {
        download_book_images = true,
        native_chapter_resources = false,
        native_full_book_resources = false,
        download_mp_images = false,
        download_underlines_and_thoughts = false,
        prefetch_annotations = false,
        auto_prefetch_next_chapter = false,
        show_prefetch_notifications = true,
        show_annotations = true,
        -- When true, taps in the left/right edge zones never open thought popups
        -- (and native #wrthought link follow is suppressed there too).
        ignore_edge_thought_taps = true,
        -- Fraction of screen width on each side treated as the page-turn edge zone.
        edge_tap_ratio = 0.20,
        max_size_mb = 1024,
    },
    read_report = {
        enabled = false,
        mode = "manual",
        book_id = "",
        book_title = "",
        interval_seconds = 30,
        report_on_open = true,
    },
    offline_time = { enabled = false, auto_native = false },
    cloud_highlight_style = 1,
    cloud_highlight_color = 0,
    thought_popup = {
        -- Thought popup height as a fraction of the screen height.
        height_ratio = 0.70,
        -- Popup font size relative to the document font size; used while
        -- font_size is unset. Zero follows the document font size exactly.
        font_size_relative = 0,
        -- Fixed absolute popup font size (unscaled px); when set it takes
        -- precedence over font_size_relative.
        font_size = nil,
        -- Popup position: "center" (TextViewer-style centered window with
        -- page buttons, default) or "bottom" (solid-line bottom bar).
        position = "center",
        -- Centered popup width as a fraction of the screen width (only used
        -- when position is "center").
        width_ratio = 0.8,
        -- Text contrast delta for the popup blocks: +9 (the default) renders
        -- every text block in pure black; lower values progressively lighten it.
        contrast = 9,
        -- Tap the left/right half of the popup to turn pages (bottom and
        -- centered positions; off by default).
        tap_to_page = false,
    },
    advanced = {
        developer_logs = false,
    },
    update = {
        auto_check = false,
        prefer_proxy = true,
        last_check = 0,
        skipped_version = "",
        snoozed_version = "",
        snooze_until = 0,
        available_version = "",
        archive_url = "",
        checksum_url = "",
        archive_size = 0,
        release_notes = "",
        release_url = "",
    },
    shelf = {
        source = "auto",
        sort_order = "time_desc",
        paginated = true,
        view_mode = "cover",
        tap_to_read = false,
    },
    home = {
        view_mode = "cover", density = "comfortable", recent_limit = 12,
        show_status = true, show_summary = true, show_shortcuts = true,
        sections = { "status", "summary", "shortcuts", "recent" },
        shortcuts = { "shelf", "store", "search", "settings" },
    },
    download_dir = "",
}

local function deepcopy(value)
    if type(value) ~= "table" then
        return value
    end
    local out = {}
    for key, item in pairs(value) do
        out[key] = deepcopy(item)
    end
    return out
end

local function ensure_dir(path)
    if not lfs.attributes(path, "mode") then
        lfs.mkdir(path)
    end
end

local function clear_auth_store(store, keep_epoch)
    if not keep_epoch then store:saveSetting("auth_epoch", (tonumber(store:readSetting("auth_epoch", 0)) or 0) + 1) end
    store:saveSetting("api_key", "")
    store:saveSetting("cookies", {})
    store:saveSetting("wr_ticket", "")
    store:saveSetting("wr_wrpa", "")
    store:saveSetting("account", deepcopy(defaults.account))
end

function Settings:new()
    local Environment = require("weread.lib.mock_environment")
    local environment = Environment.active()
    local mock_endpoint
    if environment.enabled then
        -- Invalid saved configuration must never silently select production.
        mock_endpoint = assert(Environment.endpoint(environment))
    end
    local name = mock_endpoint and "weread-mock" or "weread"
    local data_dir = DataStorage:getFullDataDir() .. "/" .. name
    ensure_dir(data_dir)
    local obj = {
        data_dir = data_dir,
        default_cache_dir = data_dir .. "/cache",
        settings_file = DataStorage:getSettingsDir() .. "/" .. name .. ".lua",
        mock_endpoint = mock_endpoint,
        collection_name = name,
    }
    obj.store = LuaSettings:open(obj.settings_file)
    if mock_endpoint then
        obj.store:saveSetting("auth_schema_version", Settings.AUTH_SCHEMA_VERSION)
        obj.store:saveSetting("api_key", "mock-api-key")
        obj.store:saveSetting("cookies", { wr_skey = "mock-only", wr_vid = "900000" })
        obj.store:saveSetting("account", { name = "Mock", user_vid = "900000", login_method = "mock" })
        obj.store:saveSetting("wr_ticket", "")
        obj.store:saveSetting("wr_wrpa", "")
        -- A test must not move downloaded files into a production cache.
        obj.store:saveSetting("download_dir", "")
        obj.store:flush()
    end
    -- cache_dir is the download root; defaults to <data_dir>/cache unless overridden.
    local download_dir = obj.store:readSetting("download_dir", "")
    obj.cache_dir = (type(download_dir) == "string" and download_dir ~= "") and download_dir or obj.default_cache_dir
    ensure_dir(obj.cache_dir)
    local cache = obj.store:readSetting("cache", deepcopy(defaults.cache))
    local cache_changed = false
    if cache.download_book_images == nil then
        cache.download_book_images = cache.download_images ~= false
        cache_changed = true
    end
    if cache.download_mp_images == nil then
        cache.download_mp_images = false
        cache_changed = true
    end
    if cache.book_footnotes_in_popup ~= nil then
        cache.book_footnotes_in_popup = nil
        cache_changed = true
    end
    if cache.download_underlines_and_thoughts == nil then
        cache.download_underlines_and_thoughts = false
        cache_changed = true
    end
    if cache.prefetch_annotations == nil then
        -- Annotation prefetch now stores reusable source data instead of
        -- embedding marks in downloaded EPUBs, so it starts as a new opt-in.
        cache.prefetch_annotations = false
        cache_changed = true
    end
    if cache.auto_prefetch_next_chapter == nil then
        cache.auto_prefetch_next_chapter = false
        cache_changed = true
    end
    if cache.show_prefetch_notifications == nil then
        cache.show_prefetch_notifications = true
        cache_changed = true
    end
    if cache.show_annotations == nil then
        cache.show_annotations = true
        cache_changed = true
    end
    if cache.ignore_edge_thought_taps == nil then
        cache.ignore_edge_thought_taps = true
        cache_changed = true
    end
    if cache.edge_tap_ratio == nil then
        cache.edge_tap_ratio = 0.20
        cache_changed = true
    end
    if cache.download_images ~= nil then
        cache.download_images = nil
        cache_changed = true
    end
    if cache_changed then
        obj.store:saveSetting("cache", cache)
        obj.store:flush()
    end
    local legacy_changed = false
    for _, key in ipairs({
        "config_auth_fingerprint",
        "config_preferences_fingerprint",
        "config_loaded",
        "curl_payload",
    }) do
        if obj.store:readSetting(key, nil) ~= nil then
            if type(obj.store.delSetting) == "function" then
                obj.store:delSetting(key)
            else
                obj.store:saveSetting(key, nil)
            end
            legacy_changed = true
        end
    end
    local stored_auth_version = tonumber(obj.store:readSetting("auth_schema_version", 0)) or 0
    if stored_auth_version < Settings.AUTH_SCHEMA_VERSION then
        -- Authentication before schema v1 may have come from legacy manual
        -- flows and has no reliable QR account provenance.
        -- Invalidate only credentials; books, downloads and user preferences
        -- remain intact and the UI will guide the user through a fresh QR login.
        clear_auth_store(obj.store)
        obj.store:saveSetting("auth_schema_version", Settings.AUTH_SCHEMA_VERSION)
        legacy_changed = true
    end
    if legacy_changed then
        obj.store:flush()
    end
    return setmetatable(obj, self)
end

function Settings:get(key, default)
    if default == nil then
        default = defaults[key]
    end
    if key ~= "books" then
        return self.store:readSetting(key, deepcopy(default))
    end
    local indexes = self.store:readSetting("books", {})
    local books = {}
    for book_id, index in pairs(indexes or {}) do
        books[book_id] = BookStore.load(self, book_id, index)
    end
    return books
end

-- Route files without hydrating unrelated per-book collections.
function Settings:get_book_indexes()
    local value=self.store:readSetting('books',{})
    return type(value)=='table' and value or nil
end

function Settings:home_recent_books(account, minimum_time, only_ids)
    local indexes=self:get_book_indexes() or {}
    if only_ids then
        local selected={}
        for key,index in pairs(indexes) do
            if only_ids[tostring(key)] then selected[key]=index end
        end
        indexes=selected
    end
    return BookStore.home_books(self,indexes,account,minimum_time)
end

function Settings:download_books()
    return BookStore.download_books(self,self:get_book_indexes() or {})
end

-- Retain the stored key when loading a legacy numeric index.
local function indexed_book_lookup(settings, load_book, scope)
    local indexes = settings:get_book_indexes() or {}
    local loaded = {}
    local cached_key = require("weread.lib.read_access").cached_key
    return function(id)
        local book = loaded[id]
        if book then return book end
        local index = cached_key(indexes, id)
        if index == nil then return nil end
        local key = indexes[id] ~= nil and id or tonumber(id)
        book = load_book(settings, key, index, scope)
        loaded[id] = book
        return book
    end
end

function Settings:book_lookup()
    return indexed_book_lookup(self, BookStore.load)
end

function Settings:book_title_lookup()
    return indexed_book_lookup(self, BookStore.load_title)
end

function Settings:pending_progress_lookup()
    return indexed_book_lookup(self, BookStore.load_pending_progress, self:account_state_scope())
end

function Settings:find_book_by_file(path)
    if type(path) ~= "string" or path == "" then return nil end
    return BookStore.find_file(self, self:get_book_indexes(), path)
end

-- Match the library database's stable account key without exposing a VID in
-- reading-state paths. Signed-out reading has a separate local namespace.
function Settings:account_state_scope()
    local account=self:get('account',{})
    local vid=type(account)=='table' and account.user_vid
    if vid==nil or tostring(vid)=='' then return 'anonymous' end
    return require('weread.lib.crypto').sha256_hex('weread-library:'..tostring(vid)):sub(1,20)
end

-- Hydrate one indexed book without loading unrelated per-book collections.
function Settings:get_book(book_id, legacy_numeric)
    book_id = tostring(book_id)
    local indexes=self.store:readSetting("books", {})
    if type(indexes) ~= "table" then return nil end
    local index = indexes[book_id]
    if index == nil and legacy_numeric then
        index = require("weread.lib.read_access").cached_key(indexes, book_id)
    end
    return index and BookStore.load(self, book_id, index) or nil
end

local function updated_book_indexes(indexes, book_id, index, legacy_key)
    local updated = {}
    for key, value in pairs(indexes) do updated[key] = value end
    if legacy_key then updated[legacy_key] = nil end
    updated[book_id] = index
    return updated
end

local function save_book_index(settings, indexes, book_id, index, legacy_key)
    settings.store:saveSetting("books", updated_book_indexes(indexes, book_id, index, legacy_key))
    settings:flush()
end

local function save_download_index(settings, indexes, book_id, index, legacy_key)
    local Access = require("weread.lib.read_access")
    local util = require("ffi/util")
    local path = settings.settings_file
    local read_ok, disk = pcall(dofile, path)
    local disk_indexes = read_ok and type(disk) == "table" and disk.books
    if type(disk_indexes) == "table" then
        local saved, reason, numeric_key = Access.cached_book_for_update(disk_indexes, book_id)
        if reason or saved and saved.cache_dir and saved.cache_dir ~= index.cache_dir then return false end
        if saved and not numeric_key and saved.cache_dir == index.cache_dir then
            -- This covers retries where the rename succeeded but the settings
            -- directory could not be synchronized.
            local file = io.open(path, "rb")
            if not file then return false end
            local called, synced = pcall(util.fsyncOpenedFile, file, true)
            local closed = file:close()
            if not called or synced ~= true or not closed or util.fsyncDirectory(path) ~= true then return false end
            if indexes[book_id] ~= index or legacy_key then
                settings.store:saveSetting("books", updated_book_indexes(indexes, book_id, index, legacy_key))
            end
            return true
        end
    end

    -- LuaSettings:flush truncates the primary file and ignores I/O errors.
    -- Write its usual format to a temporary file and publish it atomically.
    local updated = updated_book_indexes(indexes, book_id, index, legacy_key)
    local data = {}
    for key, value in pairs(settings.store.data) do data[key] = value end
    data.books = updated
    local content = "return " .. require("dump")(data, nil, true) .. "\n"
    local output = require("weread.lib.notes_export_file").create(path:match("^(.*)/[^/]+$"), "weread-settings", "lua_part")
    if not output then return false end
    local called, saved = pcall(function()
        if not output:write(content) or not output:sync() or not output:accept(#content)
            or not os.rename(output.path, path) then return false end
        settings.store:saveSetting("books", updated)
        return util.fsyncDirectory(path) == true
    end)
    output:abort()
    return called and saved
end

-- Register a first catalog or retire a superseded inline copy for one book.
-- The caller saves the separate catalog before retiring any legacy data.
function Settings:remember_catalog_book(book_id, book)
    local indexes = self:get_book_indexes()
    if not indexes then return false, "invalid book index" end
    local Access = require("weread.lib.read_access")
    local index, reason, legacy_key = Access.cached_book_for_update(indexes, book_id)
    if reason then return false, reason end
    if not Access.cached_book({ [book_id] = book }, book_id) then return false, "book identity conflict" end

    if index then
        local ok, err = BookStore.clear_legacy_catalog(self, book_id, index)
        if not ok then return false, err end
        if index.chapters == nil then return true end
        local trimmed = {}
        for key, value in pairs(index) do
            if key ~= "chapters" then trimmed[key] = value end
        end
        index = trimmed
    else
        local ok, value = BookStore.save(self, book_id, book)
        if not ok then return false, value end
        index = value
    end
    save_book_index(self, indexes, legacy_key or book_id, index)
    return true
end

function Settings:record_download(book_id, book, change, durable)
    local indexes = self:get_book_indexes()
    local Access = require("weread.lib.read_access")
    local index, reason, legacy_key = Access.cached_book_for_update(indexes, book_id)
    if not indexes or reason or not Access.cached_book({ [book_id] = book }, book_id) then
        return false, "book_identity_conflict"
    end
    local ok, record, new_index = BookStore.record_download(self, book_id, index, book, change, durable)
    if not ok then return false, record end
    if durable then
        local download_index = new_index or index
        if download_index.cache_dir ~= record.cache_dir then
            download_index = deepcopy(download_index)
            download_index.cache_dir = record.cache_dir
        end
        if not save_download_index(self, indexes, book_id, download_index, legacy_key) then
            return false, "could not synchronize the download index"
        end
    elseif new_index or legacy_key then
        save_book_index(self, indexes, book_id, new_index or index, legacy_key)
    end
    return true, record
end

function Settings:patch_reading_state(book_id, patch, durable, expected)
    book_id = tostring(book_id)
    local indexes = self.store:readSetting('books',{})
    return BookStore.patch_reading(self,book_id,type(indexes)=='table' and indexes[book_id],patch,durable,expected)
end

function Settings:set(key, value)
    if key == "account" then
        local old = self:get("account", {})
        if tostring(old.user_vid or "") ~= tostring(type(value) == "table" and value.user_vid or "")
            or old.login_time ~= (type(value) == "table" and value.login_time or nil) then
            self:_advance_auth_epoch()
        end
    end
    if key == "books" and type(value) == "table" then
        local indexes = {}
        for book_id, book in pairs(value) do
            local ok, index_or_err = BookStore.save(self, book_id, book)
            if not ok then
                error("Could not save book data: " .. tostring(index_or_err))
            end
            indexes[book_id] = index_or_err
        end
        value = indexes
    end
    self.store:saveSetting(key, value)
end

-- Native grants belong to one Web login session, including a fresh login to
-- the same VID. Cookie renewal does not advance this epoch.
function Settings:_advance_auth_epoch()
    local ok, disk = pcall(dofile, self.settings_file)
    local disk_epoch = ok and type(disk) == "table" and tonumber(disk.auth_epoch) or 0
    self.store:saveSetting("auth_epoch", math.max(tonumber(self:get("auth_epoch", 0)) or 0, disk_epoch or 0) + 1)
end

function Settings:get_auth_scope(from_disk)
    local account, cookies, epoch
    if from_disk then
        -- Do not resurrect an older account from LuaSettings' .old fallback.
        local ok, data = pcall(dofile, self.settings_file)
        if not ok or type(data) ~= "table" then return nil end
        account, cookies, epoch = data.account, data.cookies, data.auth_epoch or 0
    else
        account, cookies, epoch = self:get("account", {}), self:get("cookies", {}), self:get("auth_epoch", 0)
    end
    local owner = type(account) == "table" and tostring(account.user_vid or "") or ""
    if #owner > 32 or not owner:match("^[1-9]%d*$") or type(epoch) ~= "number"
        or epoch < 0 or epoch % 1 ~= 0 or epoch > 9007199254740990 then return nil end
    if type(cookies) == "table" and cookies.wr_vid ~= nil and tostring(cookies.wr_vid) ~= owner then return nil end
    return { vid = owner, epoch = epoch }
end

function Settings:auth_scope_matches(scope)
    local current, disk = self:get_auth_scope(), self:get_auth_scope(true)
    return type(scope) == "table" and current ~= nil and disk ~= nil
        and current.vid == scope.vid and disk.vid == scope.vid
        and current.epoch == scope.epoch and disk.epoch == scope.epoch
end

function Settings:set_shelf_source(source)
    if source ~= "auto" and source ~= "native" and source ~= "gateway" then return false end
    local scope, disk = self:get_auth_scope(), self:get_auth_scope(true)
    if (scope or disk) and not self:auth_scope_matches(scope) then return false end
    local previous = deepcopy(self:get("shelf", {}))
    local updated = deepcopy(previous)
    updated.source = source
    local ok = pcall(function() self:set("shelf", updated) self:flush() end)
    local read_ok, data = pcall(dofile, self.settings_file)
    if ok and read_ok and type(data) == "table" and type(data.shelf) == "table" and data.shelf.source == source then return true end
    self:set("shelf", previous)
    pcall(self.flush, self)
    return false
end

function Settings:delete(key)
    if type(self.store.delSetting) == "function" then
        self.store:delSetting(key)
    else
        self.store:saveSetting(key, nil)
    end
end

function Settings:has_legacy_book_records()
    local books = self.store:readSetting("books", {})
    if not BookStore.is_minimal_index(books) then return true end
    for id, index in pairs(books or {}) do
        if BookStore.has_legacy_catalog(self, id, index) then return true end
    end
    return false
end

function Settings:flush()
    return self.store:flush()
end

function Settings:get_device_fingerprint()
    local fingerprint = self:get("device_fingerprint", "")
    if type(fingerprint) == "string" and #fingerprint <= 10
        and fingerprint:match("^%d+$") and tonumber(fingerprint) <= 4294967295 then
        return fingerprint
    end

    -- Match the website's unsigned 32-bit decimal wr_fp format. This identifies
    -- an installation, not an account, and must survive logout and QR retries.
    local source = io.open("/dev/urandom", "rb")
    if not source then error("Could not generate WeRead device fingerprint") end
    local bytes = source:read(4)
    source:close()
    if not bytes or #bytes ~= 4 then
        error("Could not generate WeRead device fingerprint")
    end
    local a, b, c, d = bytes:byte(1, 4)
    fingerprint = string.format("%.0f", ((a * 256 + b) * 256 + c) * 256 + d)
    self:set("device_fingerprint", fingerprint)
    self:flush()
    return fingerprint
end

function Settings:update_auth(credentials, options)
    credentials = credentials or {}
    options = options or {}
    local changed = false

    if type(credentials.cookies) == "table" then
        local cookies = credentials.cookies
        if options.replace_cookies ~= true then
            cookies = Cookie.merge(self:get("cookies", {}), cookies)
        else
            cookies = deepcopy(cookies)
        end
        self:set("cookies", cookies)
        changed = true
    end

    for _, key in ipairs({ "api_key", "wr_ticket", "wr_wrpa" }) do
        local value = credentials[key]
        if type(value) == "string" then
            self:set(key, value)
            changed = true
        end
    end
    if type(credentials.account) == "table" then
        self:_advance_auth_epoch()
        self.store:saveSetting("account", deepcopy(credentials.account))
        changed = true
    end

    if changed and options.flush ~= false then
        self:flush()
    end
    return changed
end

function Settings:merge_set_cookie(set_cookie, options)
    if not set_cookie or set_cookie == "" then
        return false
    end
    local cookies = Cookie.merge_set_cookie(self:get("cookies", {}), set_cookie)
    return self:update_auth({ cookies = cookies }, {
        replace_cookies = true,
        flush = not options or options.flush ~= false,
    })
end

function Settings:get_all()
    local all = {}
    for key in pairs(defaults) do
        all[key] = self:get(key)
    end
    return all
end

function Settings:get_download_dir()
    return self.cache_dir
end

-- Pass nil or "" to reset to the default download directory.
function Settings:set_download_dir(path)
    if self.mock_endpoint then return self.cache_dir end
    if type(path) ~= "string" or path == "" then
        self:set("download_dir", "")
        self.cache_dir = self.default_cache_dir
    else
        self:set("download_dir", path)
        self.cache_dir = path
    end
    self:flush()
    ensure_dir(self.cache_dir)
    return self.cache_dir
end

function Settings:reset_account()
    self:_advance_auth_epoch()
    clear_auth_store(self.store, true)
    self:flush()
end

function Settings:is_cookie_configured()
    return Cookie.has_login_cookie(self:get("cookies", {})) == true
end

function Settings:is_api_configured()
    return self:get("api_key", "") ~= ""
end

function Settings:set_official_api_key(value)
    local ServicePolicy = require("weread.lib.service_policy")
    if ServicePolicy.allows_legacy(self) or (value ~= "" and not ServicePolicy.valid_api_key(value)) then
        return false
    end
    local previous = self:get("api_key", "")
    self:set("api_key", value)
    local ok = pcall(self.flush, self)
    local read_ok, disk = pcall(dofile, self.settings_file)
    if ok and read_ok and type(disk) == "table" and disk.api_key == value then return true end
    self:set("api_key", previous)
    return false
end

return Settings
