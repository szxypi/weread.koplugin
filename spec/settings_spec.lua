package.path = "./?.lua;./?/init.lua;" .. package.path

local checks = 0
local function expect(condition, message)
    checks = checks + 1
    if not condition then error(message or ("check " .. checks .. " failed")) end
end

local values = {
    auth_schema_version = 0,
    api_key = "legacy-key",
    cookies = { wr_skey = "legacy-cookie" },
    wr_ticket = "old-ticket",
    wr_wrpa = "legacy-wrpa",
    account = { name = "legacy-user" },
    books = { ["42"] = { cache_dir = "/cache/42" } },
    cache = { download_images = false, book_footnotes_in_popup = true },
    config_loaded = true,
}
local flush_count = 0
local store = {
    readSetting = function(_self, key, default)
        local value = values[key]
        if value == nil then return default end
        return value
    end,
    saveSetting = function(_self, key, value)
        values[key] = value
    end,
    delSetting = function(_self, key)
        values[key] = nil
    end,
    flush = function()
        flush_count = flush_count + 1
    end,
}

package.preload["datastorage"] = function()
    return {
        getFullDataDir = function() return "/data" end,
        getSettingsDir = function() return "/settings" end,
    }
end
package.preload["luasettings"] = function()
    return {
        open = function(_self, path)
            expect(path == "/settings/weread.lua", "wrong settings file path")
            return store
        end,
    }
end
package.preload["weread.lib.mock_environment"] = function()
    return { active = function() return { enabled = false } end, is_endpoint = function() return false end }
end
local created_dirs = {}
package.preload["libs/libkoreader-lfs"] = function()
    return {
        attributes = function() return nil end,
        mkdir = function(path)
            created_dirs[#created_dirs + 1] = path
            return true
        end,
    }
end

local saved_books = {}
local loaded_book_keys = {}
local minimal_index_checked = false
local minimal_index, legacy_catalog = false, false
local retired_catalog_id
package.preload["weread.lib.book_store"] = function()
    return {
        load = function(_settings, book_id, index)
            loaded_book_keys[#loaded_book_keys + 1] = book_id
            return {
                book_id = book_id,
                cache_dir = index.cache_dir,
                loaded = true,
            }
        end,
        save = function(_settings, book_id, book)
            saved_books[book_id] = book
            return true, { cache_dir = "/saved/" .. book_id }
        end,
        patch_reading = function(_settings, book_id, index, patch)
            expect(book_id=='7' and index==values.books['7'] and patch.progress==38,'reading patch did not use one indexed book')
            return true
        end,
        is_minimal_index = function(books)
            minimal_index_checked = books == values.books
            return minimal_index
        end,
        has_legacy_catalog = function(_settings, id, index)
            expect(id == "7" and index == values.books["7"], "legacy catalog check did not use the stored book directory")
            return legacy_catalog
        end,
        clear_legacy_catalog = function(_settings, id)
            retired_catalog_id = id
            return true
        end,
        record_download = function(_settings, id, index, _book, _change)
            return true, { cache_dir = index and index.cache_dir or "/saved/"..id },
                not index and {cache_dir="/saved/"..id} or nil
        end,
    }
end

local Settings = require("weread.lib.settings")
local settings = Settings:new()

expect(settings.data_dir == "/data/weread", "data directory was wrong")
expect(settings.cache_dir == "/data/weread/cache", "default cache directory was wrong")
expect(settings:get("update").prefer_proxy == true,
    "update proxy should be preferred by default")
expect(settings:get("shelf").paginated == true,
    "bookshelf pagination should be enabled by default")
local thought_popup = settings:get("thought_popup")
expect(thought_popup.height_ratio == 0.70
    and thought_popup.font_size_relative == 0
    and thought_popup.font_size == nil
    and thought_popup.position == "center"
    and thought_popup.width_ratio == 0.8
    and thought_popup.contrast == 9
    and thought_popup.tap_to_page == false,
    "thought popup preferences should use the defaults")
expect(settings:get("shelf").view_mode == "cover",
    "bookshelf should default to the e-ink cover view")
expect(created_dirs[1] == "/data/weread"
    and created_dirs[2] == "/data/weread/cache",
    "settings directories were not initialized")
expect(values.api_key == "" and next(values.cookies) == nil
    and values.wr_ticket == "" and values.wr_wrpa == "",
    "legacy authentication data was not invalidated")
expect(values.account.name == "" and values.auth_schema_version == 1,
    "authentication schema migration was incomplete")
expect(values.books["42"].cache_dir == "/cache/42",
    "authentication migration changed the book index")
expect(values.config_loaded == nil, "legacy setting was not removed")
expect(values.cache.download_book_images == false
    and values.cache.download_mp_images == false
    and values.cache.book_footnotes_in_popup == nil
    and values.cache.download_underlines_and_thoughts == false
    and values.cache.prefetch_annotations == false
    and values.cache.auto_prefetch_next_chapter == false
    and values.cache.show_prefetch_notifications == true
    and values.cache.show_annotations == true
    and values.cache.download_images == nil,
    "legacy cache preferences were not migrated")
expect(flush_count == 2,
    "cache and authentication migrations should each flush once")

local books = settings:get("books")
expect(books["42"].loaded and books["42"].book_id == "42",
    "book indexes were not hydrated through BookStore")
expect(settings:get_book("42").book_id=="42" and settings:get_book("42").loaded,
    "one indexed book was not hydrated")
expect(settings:get_book("missing")==nil,"unknown book read an unindexed cache")
settings:set("books", {
    ["7"] = { title = "Seven" },
})
expect(saved_books["7"].title == "Seven",
    "book was not persisted through BookStore")
expect(values.books["7"].cache_dir == "/saved/7",
    "settings did not store the minimal book index")
local patch_flushes=flush_count
expect(settings:patch_reading_state('7',{progress=38}) and flush_count==patch_flushes,
    'late reading patch flushed an older global settings snapshot')
values.large_runtime_data = { "temporary" }
settings:delete("large_runtime_data")
expect(values.large_runtime_data == nil,
    "settings delete did not remove the requested key")
expect(settings:has_legacy_book_records(),
    "legacy book record check was not delegated")
expect(minimal_index_checked, "book index was not passed to BookStore")
minimal_index = true
expect(not settings:has_legacy_book_records(), "a modern catalog forced a full book migration")
legacy_catalog = true
expect(settings:has_legacy_book_records(), "a legacy metadata catalog was missed in a modern index")
legacy_catalog = false
local stored_books = values.books
values.books = false
expect(not settings:has_legacy_book_records(), "an empty legacy book index forced migration")
values.books = stored_books

do
    local before_flush = flush_count
    local other = stored_books["7"]
    expect(settings:remember_catalog_book("42", {book_id="42",title="First catalog"})
        and saved_books["42"].title=="First catalog" and values.books["42"].cache_dir=="/saved/42"
        and values.books["7"]==other and not stored_books["42"] and flush_count==before_flush+1,
        "first catalog registration changed another book or reused the old index snapshot")
    values.books[53]={cache_dir="/old/53",chapters={{chapterUid=1}},cached_file="/old/53/chapter.epub"}
    local older_index=values.books
    expect(settings:remember_catalog_book("53", {book_id="53"})
        and retired_catalog_id=="53" and not saved_books["53"] and not values.books["53"]
        and not values.books[53].chapters and values.books[53].cached_file=="/old/53/chapter.epub"
        and older_index[53].chapters and flush_count==before_flush+2,
        "legacy retirement rewrote book state or lost the original numeric index")
    values.books["53"]={cache_dir="/conflict"}
    retired_catalog_id=nil
    expect(not settings:remember_catalog_book("53", {book_id="53"}) and not retired_catalog_id
        and flush_count==before_flush+2, "ambiguous catalog target was updated")
    values.books["53"]=nil
    local indexed=values.books[53]
    local recorded, record=settings:record_download("53",{book_id="53"},{})
    expect(recorded and record.cache_dir=="/old/53" and values.books["53"]==indexed and not values.books[53]
        and flush_count==before_flush+3, "download did not retain and canonicalize the legacy index")
    local current_indexes=values.books
    expect(settings:record_download("53",{book_id="53"},{}) and values.books==current_indexes
        and flush_count==before_flush+3, "existing download unnecessarily rewrote the global index")
    values.books=stored_books
end

settings:update_auth({
    cookies = { wr_gid = "12345" },
    api_key = "new-key",
    account = { name = "new-user" },
})
expect(values.cookies.wr_gid == "12345" and values.api_key == "new-key",
    "authentication update did not persist credentials")
expect(values.account.name == "new-user" and settings:is_api_configured(),
    "authentication account/API state was wrong")
expect(settings:is_cookie_configured(),
    "modern wr_gid login cookie was not recognized")

expect(settings:set_download_dir("/external/books") == "/external/books",
    "custom download directory was not selected")
expect(values.download_dir == "/external/books",
    "custom download directory was not persisted")
expect(settings:set_download_dir("") == "/data/weread/cache",
    "download directory did not reset to default")

local original_environment = getfenv(Settings.get_device_fingerprint)
local random_reads = 0
local random_bytes = string.char(255, 254, 253, 252)
local random_closed = false
local function open_random(path, mode)
    expect(path == "/dev/urandom" and mode == "rb", "wrong randomness source")
    random_reads = random_reads + 1
    return {
        read = function(_self, length)
            expect(length == 4, "fingerprint should use 32 random bits")
            return random_bytes
        end,
        close = function() random_closed = true end,
    }
end
setfenv(Settings.get_device_fingerprint, setmetatable({ io = { open = open_random } }, {
    __index = original_environment,
}))
local before_fingerprint_flush = flush_count
local fingerprint = settings:get_device_fingerprint()
expect(fingerprint == "4294901244" and random_closed,
    "fingerprint must use unsigned decimal format and close the random source")
expect(values.device_fingerprint == fingerprint and flush_count == before_fingerprint_flush + 1,
    "fingerprint must be persisted before login begins")
expect(Settings:new():get_device_fingerprint() == fingerprint and random_reads == 1,
    "reopening settings should reuse the existing fingerprint")

settings:reset_account()
expect(values.api_key == "" and next(values.cookies) == nil
    and values.account.name == "",
    "account reset left credentials behind")
expect(settings:get_device_fingerprint() == fingerprint and random_reads == 1,
    "logout must not rotate the device fingerprint")

values.device_fingerprint = ""
random_bytes = string.char(1, 2, 3, 4)
expect(settings:get_device_fingerprint() ~= fingerprint and random_reads == 2,
    "a separate installation should generate its own fingerprint")
values.device_fingerprint = "invalid; cookie=value"
random_bytes = "short"
local ok = pcall(function() settings:get_device_fingerprint() end)
expect(not ok and values.device_fingerprint == "invalid; cookie=value",
    "failed entropy reads must not save a partial or shared fallback fingerprint")
setfenv(Settings.get_device_fingerprint, original_environment)

local scope_path = os.tmpname()
local original_path = settings.settings_file
settings.settings_file = scope_path
local function persist_scope()
    local file = assert(io.open(scope_path, "w"))
    file:write(string.format("return { account={user_vid=%q}, cookies={wr_vid=%q}, auth_epoch=%d }",
        tostring(values.account.user_vid or ""), tostring(values.cookies.wr_vid or ""), values.auth_epoch))
    file:close()
end
settings:update_auth({ account = { user_vid = "123", login_time = 10 }, cookies = { wr_vid = "123" } })
persist_scope()
local scope = settings:get_auth_scope()
expect(scope and settings:auth_scope_matches(scope), "matching primary-file Web session was rejected")
settings:merge_set_cookie("wr_skey=mocknew; Path=/")
expect(settings:get_auth_scope().epoch == scope.epoch, "Cookie renewal must preserve native authorization owner")
settings:update_auth({ account = { user_vid = "123", login_time = 10 } })
expect(not settings:auth_scope_matches(scope) and settings:get_auth_scope().epoch > scope.epoch,
    "same account re-login in the same second must invalidate old native grants")
persist_scope()
scope = settings:get_auth_scope()
values.cookies.wr_vid = "456"
expect(settings:get_auth_scope() == nil, "inconsistent cookie VID cannot authorize native access")
values.cookies.wr_vid = "123"
local file = assert(io.open(scope_path, "w"))
file:write("return {account={user_vid='456'}, cookies={wr_vid='456'}, auth_epoch=999}") file:close()
expect(not settings:auth_scope_matches(scope), "stale Settings instance cannot authorize another on-disk login")
settings:update_auth({ account = { user_vid = "123", login_time = 10 } })
expect(values.auth_epoch == 1000, "new Web login advances beyond disk session generation")
settings:reset_account()
expect(settings:get_auth_scope() == nil, "logout invalidates native account scope")
persist_scope()
local old_flush = store.flush
local source_failure = false
store.flush = function()
    if source_failure then error("synthetic write failure") end
    local source_file = assert(io.open(scope_path, "w"))
    source_file:write(string.format("return {shelf={source=%q}}", values.shelf.source))
    source_file:close()
end
expect(settings:set_shelf_source("native") and settings:get("shelf").source == "native",
    "source preference did not survive primary-file readback")
source_failure = true
expect(not settings:set_shelf_source("gateway") and settings:get("shelf").source == "native",
    "failed source preference write must restore prior selection")
source_failure = false
expect(not settings:set_shelf_source("invalid"), "unknown source preference accepted")
local source_file = assert(io.open(scope_path, "w"))
source_file:write("return {account={user_vid='456'}, cookies={wr_vid='456'}, auth_epoch=2000}") source_file:close()
expect(not settings:set_shelf_source("gateway"), "stale source picker overwrote a new on-disk account")
store.flush = old_flush
os.remove(scope_path)
settings.settings_file = original_path

local old_books = values.books
values.books = { [42] = { cache_dir = "/legacy/42" }, [9007199254740992] = { cache_dir = "/rounded" } }
expect(settings:get_book("42") == nil and settings:get_book("42", true).cache_dir == "/legacy/42",
    "optional numeric lookup changed ordinary settings lookup or lost a legacy book")
expect(settings:get_book("9007199254740993", true) == nil, "legacy numeric lookup rounded a large book ID")
local Access = require("weread.lib.read_access")
local load_count = #loaded_book_keys
local lookup = Access.book_lookup(settings)
expect(#loaded_book_keys == load_count, "creating a view lookup loaded stored books eagerly")
local legacy_book = Access.cached_book(lookup, "42")
expect(legacy_book and legacy_book.cache_dir == "/legacy/42" and loaded_book_keys[load_count + 1] == 42,
    "view lookup did not use the original legacy key")
expect(Access.cached_book(lookup, 42) == legacy_book and #loaded_book_keys == load_count + 1,
    "view lookup loaded the same book twice")
expect(Access.cached_book(lookup, "9007199254740993") == nil and Access.cached_book(lookup, "43") == nil
    and #loaded_book_keys == load_count + 1, "view lookup loaded an unrelated record")
values.books["42"] = { cache_dir = "/exact/42" }
expect(settings:get_book("42", true).cache_dir == "/exact/42", "exact saved key must precede a legacy numeric key")
local fresh = Access.cached_book(Access.book_lookup(settings), "42")
expect(fresh and fresh.cache_dir == "/exact/42" and loaded_book_keys[#loaded_book_keys] == "42",
    "a subsequent view must load the exact key and see the update")
local conflict, reason = Access.cached_book(function() return { book_id = "43" } end, "42")
expect(conflict == nil and reason == "identity_conflict", "view lookup accepted a conflicting book identity")
local _, write_reason = Access.cached_book_for_update(lookup, "42")
expect(write_reason == "invalid_identity", "a read-only book lookup was accepted for an update")
values.books = old_books

do
    local path = os.tmpname()
    settings.settings_file,store.data = path,values
    local primary = assert(io.open(path,"wb"))
    assert(primary:write("return {books={},setting_to_keep='original'}"))
    assert(primary:close())
    values.books,values.setting_to_keep = {},"original"
    local allow_write,allow_directory = false,false
    local writes,directory_syncs = 0,0
    package.loaded["ffi/util"] = {
        fsyncOpenedFile = function() return true end,
        fsyncDirectory = function(candidate)
            expect(candidate==path,"download index synchronized the wrong directory")
            directory_syncs=directory_syncs+1
            return allow_directory
        end,
    }
    package.loaded["dump"] = function(data)
        return string.format("{books={['54']={cache_dir=%q}},setting_to_keep=%q}",
            data.books["54"].cache_dir,data.setting_to_keep)
    end
    package.loaded["weread.lib.notes_export_file"] = {create=function()
        local stage=path..".part"
        local output={path=stage}
        function output:write(bytes)
            writes=writes+1
            local pending=assert(io.open(stage,"wb"))
            assert(pending:write(allow_write and bytes or bytes:sub(1,8)))
            assert(pending:close())
            return allow_write
        end
        function output:sync() return true end
        function output:accept() return true end
        function output:abort() os.remove(stage) end
        return output
    end}
    local function record()
        return settings:record_download("54",{book_id="54"},{},true)
    end
    expect(not record() and not values.books["54"] and not dofile(path).books["54"]
        and dofile(path).setting_to_keep=="original" and directory_syncs==0,
        "a partial settings write replaced the primary file or committed the in-memory index")
    allow_write=true
    expect(not record() and dofile(path).books["54"].cache_dir=="/saved/54" and directory_syncs==1,
        "the download index was treated as durable before directory synchronization")
    allow_directory=true
    expect(record() and writes==2 and directory_syncs==2 and dofile(path).setting_to_keep=="original",
        "retry could not confirm the on-disk index without rewriting the settings file")
    os.remove(path)
    settings.settings_file=original_path
end

do
    local original_path, original_flush = settings.settings_file, store.flush
    settings.settings_file = os.tmpname()
    local writes = 0
    local old_cookies, old_account = values.cookies, values.account
    function store.flush()
        writes = writes + 1
        local primary = assert(io.open(settings.settings_file, "wb"))
        assert(primary:write(("return {api_key=%q}"):format(values.api_key)))
        assert(primary:close())
    end
    expect(not settings:set_official_api_key("synthetic-web-cookie") and writes == 0,
        "invalid Skills key was written")
    expect(settings:set_official_api_key("wrk-synthetic-skill-key") and writes == 1,
        "could not verify persisted Skills key")
    store.flush = function() end
    expect(not settings:set_official_api_key("wrk-new-synthetic-key") and values.api_key == "wrk-synthetic-skill-key",
        "failed key write replaced the previously verified key")
    store.flush = original_flush
    expect(not settings:set_official_api_key("") and values.api_key == "wrk-synthetic-skill-key",
        "unverified key deletion was treated as saved")
    expect(values.cookies == old_cookies and values.account == old_account,
        "Skills key management touched the saved Web account")
    os.remove(settings.settings_file)
    settings.settings_file = original_path
end

print(("settings_spec: %d checks"):format(checks))
