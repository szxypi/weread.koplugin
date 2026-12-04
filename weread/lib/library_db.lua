-- SQLite-backed offline index for shelf entries, book details, and catalogs.
-- Downloaded EPUB/HTML files remain in the ordinary cache directory; this
-- database only stores small, queryable metadata needed to browse offline.

local logger = require("weread.lib.logger")
local Crypto = require("weread.lib.crypto")
local ShelfSnapshot = require("weread.lib.shelf_snapshot")
local BookStore = require("weread.lib.book_store")
local OfficialProfile = require('weread.lib.official_gateway_profile')

local ok_json, json = pcall(require, "json")
if not ok_json then
    ok_json, json = pcall(require, "rapidjson")
end

local LibraryDB = {}
LibraryDB.__index = LibraryDB

local function getSQ3()
    local ok, SQ3 = pcall(require, "lua-ljsqlite3/init")
    return ok and SQ3 or nil
end

local function encode(value)
    if not ok_json then return nil, "JSON module is not available" end
    local ok, result = pcall(function()
        return json.encode and json.encode(value) or json:encode(value)
    end)
    return ok and result or nil, ok and nil or result
end

local function decode(value)
    if type(value) ~= "string" or value == "" or not ok_json then return nil end
    local ok, result = pcall(function()
        return json.decode and json.decode(value) or json:decode(value)
    end)
    return ok and type(result) == "table" and result or nil
end

local function copy(value)
    local result={};for key,item in pairs(value) do result[key]=item end
    local mt=getmetatable(value);if type(mt)=='table' then setmetatable(result,mt) end
    return result
end

-- Older caches retained the exact book identity in the SQLite primary key,
-- while their JSON numeric field could have lost digits during serialization.
local function shelf_book(value, key)
    if type(value)~='table' or type(key)~='string' or not ShelfSnapshot.identity(key) then return nil end
    local seen=false
    for _,field in ipairs({'book_id','bookId'}) do
        local id=value[field]
        if id~=nil then
            seen=true
            if type(id)=='number' then
                local number=tonumber(key)
                if not number or not ShelfSnapshot.identity(id) or ShelfSnapshot.identity(number)~=key then return nil end
                local expected,actual=encode(number),encode(id)
                if type(expected)~='string' or expected~=actual then return nil end
                value[field]=key
            elseif ShelfSnapshot.identity(id)~=key then return nil end
        end
    end
    return seen and value or nil
end

local function shelf_archives(archives)
    if type(archives)~='table' then return archives end
    local result=copy(archives)
    for i,archive in ipairs(archives) do
        if type(archive)~='table' then return nil end
        local row=copy(archive)
        for _,key in ipairs({'archiveId','archive_id','id'}) do
            if type(row[key])=='number' then
                row[key]=ShelfSnapshot.identity(row[key]);if not row[key] then return nil end
            end
        end
        if type(row.bookIds)=='table' then
            row.bookIds=copy(row.bookIds)
            for index,id in ipairs(row.bookIds) do
                if type(id)=='number' then
                    row.bookIds[index]=ShelfSnapshot.identity(id);if not row.bookIds[index] then return nil end
                end
            end
        end
        result[i]=row
    end
    return result
end

local function close_statement(stmt)
    if stmt then pcall(function() stmt:close() end) end
end

function LibraryDB:new(settings)
    local data_dir = settings.data_dir or settings.cache_dir or "."
    return setmetatable({
        settings = settings,
        data_dir = data_dir,
    }, self)
end

-- The hash keeps the user VID out of filenames while giving each login a
-- stable database that can be reused when the user switches back.
function LibraryDB:accountKey()
    if self.official_profile then
        local identity=OfficialProfile.identity(self.settings)
        return identity and identity.account==self.official_profile and identity.account or nil
    end
    local account = self.settings:get("account", {})
    local user_vid = type(account) == "table" and account.user_vid or nil
    if user_vid == nil or tostring(user_vid) == "" then return nil end
    return string.sub(Crypto.sha256_hex("weread-library:" .. tostring(user_vid)), 1, 20)
end

-- Shelf and bookstore data read with a Skill key remain independent of the
-- previous login database, which is still used by the Downloads library.
function LibraryDB:forOfficialProfile()
    local identity=OfficialProfile.identity(self.settings)
    if not identity then return self end
    local cached = self._official_profile
    if cached and cached.official_profile == identity.account then return cached end
    local profile = setmetatable({
        settings = self.settings, data_dir = self.data_dir, official_profile = identity.account,
    }, getmetatable(self))
    -- An old key without a saved Skill database must not hide the legacy shelf.
    local path = profile:databasePath()
    local file = path and io.open(path, "rb")
    if not file then return self end
    file:close()
    self._official_profile = profile
    return profile
end

function LibraryDB:databasePath()
    local account_key = self:accountKey()
    if not account_key then return nil end
    return self.data_dir .. "/library-" .. account_key .. ".db"
end

function LibraryDB:open()
    local path = self:databasePath()
    if not path then
        logger.info("library_db skipped without an identified account")
        return nil
    end
    local SQ3 = getSQ3()
    if not SQ3 then
        logger.warn("library_db lua-ljsqlite3 unavailable")
        return nil
    end
    local ok, db = pcall(SQ3.open, path)
    if not ok or not db then
        logger.warn("library_db open failed:", path, db)
        return nil
    end
    local schema_ok, schema_err = pcall(function()
        db:exec("PRAGMA journal_mode=WAL")
        db:exec("PRAGMA synchronous=NORMAL")
        db:exec([[
            CREATE TABLE IF NOT EXISTS books (
                book_id           TEXT PRIMARY KEY,
                kind              TEXT NOT NULL DEFAULT 'book',
                payload           TEXT NOT NULL,
                on_shelf          INTEGER NOT NULL DEFAULT 0,
                shelf_position    INTEGER,
                shelf_updated_at  INTEGER,
                detail_updated_at INTEGER,
                detail_payload    TEXT
            ) WITHOUT ROWID
        ]])
        db:exec([[
            CREATE TABLE IF NOT EXISTS chapters (
                book_id      TEXT NOT NULL,
                chapter_uid  TEXT NOT NULL,
                position     INTEGER NOT NULL,
                payload      TEXT NOT NULL,
                updated_at   INTEGER NOT NULL,
                PRIMARY KEY (book_id, chapter_uid)
            ) WITHOUT ROWID
        ]])
        db:exec([[
            CREATE TABLE IF NOT EXISTS chapter_catalog_revision (
                book_id TEXT PRIMARY KEY,
                revision TEXT NOT NULL
            ) WITHOUT ROWID
        ]])
        db:exec([[
            CREATE TABLE IF NOT EXISTS shelf_state (
                name TEXT PRIMARY KEY,
                payload TEXT NOT NULL
            ) WITHOUT ROWID
        ]])
        -- Adds the richer detail snapshot for databases created by an early
        -- development build. Duplicate-column errors are intentionally ignored.
        pcall(function() db:exec("ALTER TABLE books ADD COLUMN detail_payload TEXT") end)
        db:exec("CREATE INDEX IF NOT EXISTS chapters_position ON chapters(book_id, position)")
        db:exec([[
            CREATE TABLE IF NOT EXISTS shelf_progress (
                book_id TEXT PRIMARY KEY,
                payload TEXT NOT NULL
            ) WITHOUT ROWID
        ]])
        db:exec([[
            CREATE TABLE IF NOT EXISTS profile_state (
                name TEXT PRIMARY KEY,
                payload TEXT NOT NULL
            ) WITHOUT ROWID
        ]])
    end)
    if not schema_ok then
        logger.warn("library_db schema init failed:", schema_err)
        pcall(function() db:close() end)
        return nil
    end
    return db
end

-- Cached reads must not try to initialize or change the journal mode.
-- An existing database can be readable while another connection prevents a
-- WAL migration; treating that as a missing catalog breaks reader recovery.
function LibraryDB:openRead()
    local path = self:databasePath()
    local SQ3 = path and getSQ3()
    if not SQ3 then return nil end
    local ok, db = pcall(SQ3.open, path, "ro")
    return ok and db or nil
end

-- Skip queue setup and journal reads when there is nothing to send.
function LibraryDB:queuedOfflineShelfChanges()
    local db = self:openRead()
    if not db then return false, false end
    local ok, finish, membership = pcall(function()
        db:set_busy_timeout(0)
        local finish_table, membership_table = db:rowexec([[
            SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='finish_offline_queue'),
                   EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='membership_offline_queue')
        ]])
        return tonumber(finish_table) == 1 and db:rowexec(
            "SELECT 1 FROM finish_offline_queue WHERE phase='queued' LIMIT 1") ~= nil,
            tonumber(membership_table) == 1 and db:rowexec(
                "SELECT 1 FROM membership_offline_queue WHERE phase='queued' LIMIT 1") ~= nil
    end)
    pcall(db.close, db)
    if not ok then
        local code = type(finish) == 'string' and finish:match('ljsqlite3%[([a-z]+)%]')
        return false, false, (code == 'busy' or code == 'locked') and 'busy' or 'storage'
    end
    return finish, membership
end

function LibraryDB:cacheShelf(books, archives)
    local snapshot = ShelfSnapshot.metadata(books, os.time())
    if not snapshot then return false end
    local db = self:open()
    if not db or type(books) ~= "table" then return false end
    local transaction_open = false
    local stmt
    local ok, err = pcall(function()
        db:exec("BEGIN")
        transaction_open = true
        db:exec("UPDATE books SET on_shelf=0, shelf_position=NULL")
        stmt = db:prepare([[
            INSERT INTO books
                (book_id, kind, payload, on_shelf, shelf_position, shelf_updated_at)
            VALUES (?, ?, ?, 1, ?, ?)
            ON CONFLICT(book_id) DO UPDATE SET
                kind=excluded.kind,
                payload=excluded.payload,
                on_shelf=1,
                shelf_position=excluded.shelf_position,
                shelf_updated_at=excluded.shelf_updated_at
        ]])
        local now = snapshot.cached_at
        for position, book in ipairs(books) do
            local book_id = ShelfSnapshot.id(book)
            local stored=copy(book)
            if type(stored.book_id)=='number' then stored.book_id=book_id end
            if type(stored.bookId)=='number' then stored.bookId=book_id end
            local payload, encode_err = encode(stored)
            if type(payload) ~= "string" then error(encode_err or "invalid shelf payload") end
            local kind = book_id:match("^MP_WXS_") and "mp" or "book"
            stmt:reset():bind(book_id, kind, payload, position, now):step()
        end
        close_statement(stmt)
        stmt = nil
        -- Keep groups and their membership in the same snapshot as the books.
        if archives ~= nil then
            local stored=shelf_archives(archives)
            if not stored then error('invalid shelf archive identity') end
            local payload, encode_err = encode(stored)
            if not payload then error(encode_err) end
            stmt = db:prepare([[
                INSERT INTO shelf_state (name, payload) VALUES ('archives', ?)
                ON CONFLICT(name) DO UPDATE SET payload=excluded.payload
            ]])
            stmt:reset():bind(payload):step()
            close_statement(stmt)
            stmt = nil
        end
        local payload, encode_err = encode(snapshot)
        if not payload then error(encode_err) end
        stmt = db:prepare([[
            INSERT INTO shelf_state (name, payload) VALUES ('membership_snapshot', ?)
            ON CONFLICT(name) DO UPDATE SET payload=excluded.payload
        ]])
        stmt:bind(payload):step()
        close_statement(stmt)
        stmt = nil
        db:exec("COMMIT")
        transaction_open = false
    end)
    close_statement(stmt)
    if not ok and transaction_open then pcall(function() db:exec("ROLLBACK") end) end
    pcall(function() db:close() end)
    if not ok then logger.warn("library_db shelf write failed:", err) end
    return ok
end

local function read_shelf_archives(db)
    local stmt, archives
    local ok = pcall(function()
        stmt = db:prepare("SELECT payload FROM shelf_state WHERE name='archives'")
        local row = stmt:reset():step()
        archives = row and decode(row[1]) or nil
    end)
    close_statement(stmt)
    return ok and archives or nil
end

local function read_shelf_books(db)
    local books = {}
    local stmt
    local ok = pcall(function()
        stmt = db:prepare([[
            SELECT book_id, payload FROM books
            WHERE on_shelf=1
            ORDER BY shelf_position, book_id
        ]])
        local row = stmt:reset():step()
        while row do
            local book = shelf_book(decode(row[2]),row[1])
            if not book then error('invalid shelf book identity') end
            books[#books + 1] = book
            row = stmt:step()
        end
    end)
    close_statement(stmt)
    return ok and books or nil
end

function LibraryDB:getShelfArchives()
    local db = self:openRead()
    if not db then return nil end
    local archives = read_shelf_archives(db)
    pcall(function() db:close() end)
    return archives
end

function LibraryDB:getShelf()
    local db = self:openRead()
    if not db then return nil end
    local books = read_shelf_books(db)
    pcall(function() db:close() end)
    return books
end

local function read_shelf_preferences(db, account)
    local stmt, values = nil, {}
    local ok = pcall(function()
        stmt = db:prepare([[
            SELECT name, payload FROM profile_state
            WHERE name IN ('shelf_multi_groups_v1', 'shelf_local_groups_v1', 'shelf_local_pins_v1',
                           'shelf_browse_v1', 'home_browse_v1', 'shelf_filters_v1')
        ]])
        local row = stmt:reset():step()
        while row do
            values[row[1]] = decode(row[2])
            row = stmt:step()
        end
    end)
    close_statement(stmt)
    if ok then return { account = account, values = values } end
end

function LibraryDB:getShelfSnapshot(with_preferences)
    local account = with_preferences and self:accountKey()
    local db = self:openRead()
    if not db then return nil, nil end
    local ok, books, archives, preferences = pcall(function()
        -- Retain the same read generation if a sync commits between queries.
        db:exec('BEGIN')
        local rows = read_shelf_books(db)
        local groups = read_shelf_archives(db)
        local profile = account and read_shelf_preferences(db, account)
        db:exec('COMMIT')
        return rows, groups, profile
    end)
    pcall(function() db:close() end)
    if ok and (not account or self:accountKey() == account) then return books, archives, preferences end
    return nil, nil
end

function LibraryDB:getShelfPreferences()
    local account = self:accountKey()
    if not account then return nil end
    local db = self:openRead()
    if not db then return nil end
    local preferences = read_shelf_preferences(db, account)
    pcall(function() db:close() end)
    if self:accountKey() == account then return preferences end
end

function LibraryDB:getProfileState(name)
    local db = self:openRead()
    if not db then return nil end
    local stmt, result
    local ok = pcall(function()
        stmt = db:prepare("SELECT payload FROM profile_state WHERE name=?")
        local row = stmt:reset():bind(name):step()
        result = row and decode(row[1])
    end)
    close_statement(stmt)
    pcall(function() db:close() end)
    return ok and result or nil
end

-- Visit decoded entries in an account-local primary-key range. A file which
-- has never been created is an empty library; a failed read is distinct.
function LibraryDB:visitProfileStateRange(account, first, last, visit)
    if not account or self:accountKey() ~= account then return false end
    local db = self:openRead()
    if not db then
        local path = self:databasePath()
        if not path then return false end
        local _, _, reason = require('libs/libkoreader-lfs').attributes(path)
        return reason == 2 and self:accountKey() == account
    end
    local stmt
    local ok = pcall(function()
        if not db:rowexec("SELECT 1 FROM sqlite_master WHERE type='table' AND name='profile_state'") then return end
        stmt = db:prepare([[
            SELECT name, CASE WHEN length(CAST(payload AS BLOB)) <= 32768 THEN payload END
            FROM profile_state WHERE name > ? AND name < ? ORDER BY name
        ]])
        local row = stmt:bind(first, last):step()
        while row do
            local value = decode(row[2])
            if value and visit(row[1], value) == false then break end
            row = stmt:step()
        end
    end)
    close_statement(stmt)
    pcall(db.close, db)
    return ok and self:accountKey() == account
end

-- Read only the indexed names. A detailed chart can be larger than the
-- payload limit used by visitProfileStateRange and is loaded only on selection.
function LibraryDB:readingStatisticsKeys(account, modes)
    if not account or self:accountKey() ~= account then return nil end
    local db = self:openRead()
    if not db then
        local path = self:databasePath()
        if not path then return nil end
        local _, _, reason = require('libs/libkoreader-lfs').attributes(path)
        if reason == 2 and self:accountKey() == account then return { keys = {} } end
        return nil
    end
    local stmt
    local ok, result = pcall(function()
        local keys, limited = {}, false
        if db:rowexec("SELECT 1 FROM sqlite_master WHERE type='table' AND name='profile_state'") then
            stmt = db:prepare([[
                SELECT name FROM profile_state WHERE name > ? AND name < ?
                AND length(CAST(name AS BLOB)) <= 38 ORDER BY name DESC LIMIT 129
            ]])
            for _, mode in ipairs(modes) do
                local prefix, count = 'reading-statistics:' .. mode, 0
                local row = stmt:reset():bind(prefix .. ':', prefix .. ';'):step()
                while row do
                    count = count + 1
                    if count > 128 then limited = true; break end
                    keys[#keys + 1] = row[1]
                    row = stmt:step()
                end
            end
        end
        return { keys = keys, limited = limited }
    end)
    close_statement(stmt)
    pcall(db.close, db)
    if ok and self:accountKey() == account then return result end
end

-- Reading the overview together avoids multiple opens and keeps the values
-- on the same account snapshot. The home clock has no use for the nickname.
local function read_profile_overview(self, with_name)
    local db = self:openRead()
    if not db then return nil, nil, nil end
    local stmt, statistics, goal, account_name
    local ok = pcall(function()
        local keys = with_name and "('statistics', 'goal', 'account_name')" or "('statistics', 'goal')"
        stmt = db:prepare("SELECT name, payload FROM profile_state WHERE name IN " .. keys)
        local row = stmt:reset():step()
        while row do
            if row[1] == 'statistics' then statistics = decode(row[2])
            elseif row[1] == 'goal' then goal = decode(row[2])
            elseif row[1] == 'account_name' then account_name = decode(row[2]) end
            row = stmt:step()
        end
    end)
    close_statement(stmt)
    pcall(function() db:close() end)
    if not ok then return nil, nil, nil end
    return statistics, goal, account_name
end

function LibraryDB:getHomeProfileState()
    local statistics, goal = read_profile_overview(self, false)
    return statistics, goal
end

function LibraryDB:getProfileOverview()
    return read_profile_overview(self, true)
end

-- An optional second key can mirror the value in the same SQLite statement.
function LibraryDB:putProfileState(name, value, mirror_name)
    if mirror_name ~= nil and (type(mirror_name) ~= 'string' or mirror_name == '' or mirror_name == name) then return false end
    local payload = encode(value)
    if not payload then return false end
    local db = self:open()
    if not db then return false end
    local stmt
    local ok = pcall(function()
        stmt = db:prepare('INSERT INTO profile_state (name, payload) VALUES (?, ?)'
            ..(mirror_name and ', (?, ?)' or '')..' ON CONFLICT(name) DO UPDATE SET payload=excluded.payload')
        if mirror_name then stmt:bind(name, payload, mirror_name, payload) else stmt:bind(name, payload) end
        stmt:step()
    end)
    close_statement(stmt)
    pcall(function() db:close() end)
    return ok
end

-- Replace only the state the caller actually reviewed. A corrupt existing
-- row is never treated as an absent row, and the account is checked again
-- before commit. This is for local metadata, not cloud mutations.
function LibraryDB:compareProfileState(name, expected, value, durable)
    if type(name)~='string' or name=='' or expected~=nil and type(expected)~='table' or type(value)~='table' then return false end
    local account=self:accountKey();local payload=encode(value)
    if not account or not payload then return false end
    local function equal(a,b)
        if type(a)~=type(b) then return false end
        if type(a)~='table' then return a==b end
        for k,v in pairs(a) do if not equal(v,b[k]) then return false end end
        for k in pairs(b) do if a[k]==nil then return false end end
        return true
    end
    local db=self:open();if not db then return false end
    local stmt,transaction,changed
    local ok=pcall(function()
        assert(self:accountKey()==account)
        if durable then db:exec('PRAGMA synchronous=FULL') end
        db:exec('BEGIN IMMEDIATE');transaction=true
        stmt=db:prepare('SELECT payload FROM profile_state WHERE name=?')
        local row=stmt:reset():bind(name):step();local previous=row and decode(row[1])
        close_statement(stmt);stmt=nil
        if (not row and expected==nil) or (row and type(previous)=='table' and expected~=nil and equal(previous,expected)) then
            stmt=db:prepare('INSERT INTO profile_state (name,payload) VALUES (?,?) ON CONFLICT(name) DO UPDATE SET payload=excluded.payload')
            stmt:reset():bind(name,payload):step();close_statement(stmt);stmt=nil;changed=true
        end
        assert(self:accountKey()==account)
        db:exec('COMMIT');transaction=false
    end)
    close_statement(stmt)
    if transaction then pcall(function() db:exec('ROLLBACK') end) end
    pcall(function() db:close() end)
    return ok and changed==true
end

-- Delete only the exact profile value the user reviewed. The immediate
-- transaction prevents a concurrent update from being removed accidentally.
function LibraryDB:deleteProfileStateIf(name, expected, durable)
    if type(name)~='string' or name=='' or type(expected)~='table' then return false end
    local function equal(a,b)
        if type(a)~=type(b) then return false end
        if type(a)~='table' then return a==b end
        for k,v in pairs(a) do if not equal(v,b[k]) then return false end end
        for k in pairs(b) do if a[k]==nil then return false end end
        return true
    end
    local db=self:open();if not db then return false end
    local stmt,transaction,removed
    local ok=pcall(function()
        if durable then db:exec('PRAGMA synchronous=FULL') end
        db:exec('BEGIN IMMEDIATE');transaction=true
        stmt=db:prepare('SELECT payload FROM profile_state WHERE name=?')
        local row=stmt:reset():bind(name):step()
        local payload=row and row[1];local value=payload and decode(payload)
        close_statement(stmt);stmt=nil
        if type(value)=='table' and equal(value,expected) then
            stmt=db:prepare('DELETE FROM profile_state WHERE name=? AND payload=?')
            stmt:reset():bind(name,payload):step();close_statement(stmt);stmt=nil;removed=true
        end
        db:exec('COMMIT');transaction=false
    end)
    close_statement(stmt)
    if transaction then pcall(function() db:exec('ROLLBACK') end) end
    pcall(function() db:close() end)
    return ok and removed==true
end

local PROGRESS_QUERY_BATCH = 256

function LibraryDB:getShelfProgress(ids,include_local_estimates)
    local result = {}
    if type(ids) ~= "table" or #ids == 0 then return result end
    local db = self:openRead()
    if not db then return result end
    local stmt, statement_size
    local function read_batch(batch)
        if statement_size ~= #batch then
            close_statement(stmt)
            stmt = nil
            -- Keep the number of parameters bounded on older SQLite builds.
            local placeholders = string.rep('?,', #batch - 1) .. '?'
            stmt = db:prepare('SELECT book_id, payload FROM shelf_progress WHERE book_id IN (' .. placeholders .. ')')
            statement_size = #batch
        end
        local row = stmt:reset():bind(unpack(batch)):step()
        while row do
            result[row[1]] = decode(row[2])
            row = stmt:step()
        end
    end
    local ok = pcall(function()
        -- All batches must see the same progress when a refresh writes in
        -- parallel. A single SELECT already has a consistent read snapshot.
        local multi_batch = #ids > PROGRESS_QUERY_BATCH
        if multi_batch then db:exec('BEGIN') end
        local batch = {}
        for _, id in ipairs(ids) do
            batch[#batch + 1] = tostring(id)
            if #batch == PROGRESS_QUERY_BATCH then
                read_batch(batch)
                batch = {}
            end
        end
        if #batch > 0 then read_batch(batch) end
        if multi_batch then db:exec('COMMIT') end
    end)
    close_statement(stmt)
    local estimates=ok and include_local_estimates and require('weread.lib.native_direct_pending').display_estimates(db,ids)
    pcall(function() db:close() end)
    return ok and result or {}, estimates or nil
end

local function prefer_summary(incoming, previous)
    if not incoming.updated_at then return false end
    if not previous or previous.book_id ~= incoming.book_id then return true end
    local observed = tonumber(previous.fetched_at) or 0
    if observed > incoming.fetched_at then return false end
    local updated = tonumber(previous.updated_at)
    local previous_percent = tonumber(previous.exact_percent) or tonumber(previous.percent)
    if updated then
        return incoming.updated_at > updated
            or incoming.updated_at == updated and incoming.exact_percent == previous_percent
    end
    -- A legacy per-book observation may know more than an older summary.
    return incoming.updated_at > observed or incoming.exact_percent == previous_percent
end

function LibraryDB:putShelfProgress(snapshots, merge_summary)
    if type(snapshots) ~= "table" or #snapshots == 0 then return false end
    local db = self:open()
    if not db then return false end
    local stmt, read, transaction_open
    local stored = merge_summary and {} or nil
    local ok = pcall(function()
        db:exec(merge_summary and "BEGIN IMMEDIATE" or "BEGIN")
        transaction_open = true
        if merge_summary then read = db:prepare("SELECT payload FROM shelf_progress WHERE book_id=?") end
        stmt = db:prepare([[
            INSERT INTO shelf_progress (book_id, payload) VALUES (?, ?)
            ON CONFLICT(book_id) DO UPDATE SET payload=excluded.payload
        ]])
        for _, snapshot in ipairs(snapshots) do
            local id = tostring(assert(snapshot.book_id))
            local previous = read and read:reset():bind(id):step()
            if not merge_summary or prefer_summary(snapshot, previous and decode(previous[1])) then
                local payload = assert(encode(snapshot))
                stmt:reset():bind(id, payload):step()
                if stored then stored[id] = true end
            end
        end
        close_statement(read); read = nil
        db:exec("COMMIT")
        transaction_open = false
    end)
    close_statement(read)
    close_statement(stmt)
    if not ok and transaction_open then pcall(function() db:exec("ROLLBACK") end) end
    pcall(function() db:close() end)
    return ok, ok and stored or nil
end

function LibraryDB:putBook(book)
    if type(book) ~= "table" then return false end
    local book_id = ShelfSnapshot.id(book)
    if not book_id then return false end
    local stored=BookStore.without_reading_state(book)
    if type(stored.book_id)=='number' then stored.book_id=book_id end
    if type(stored.bookId)=='number' then stored.bookId=book_id end
    local payload = encode(stored)
    if not payload then return false end
    local db = self:open()
    if not db then return false end
    local stmt
    local ok, err = pcall(function()
        stmt = db:prepare([[
            INSERT INTO books
                (book_id, kind, payload, detail_payload, detail_updated_at)
            VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(book_id) DO UPDATE SET
                kind=excluded.kind,
                detail_payload=excluded.detail_payload,
                detail_updated_at=excluded.detail_updated_at
        ]])
        local kind = tostring(book_id):match("^MP_WXS_") and "mp" or "book"
        stmt:reset():bind(tostring(book_id), kind, payload, payload, os.time()):step()
    end)
    close_statement(stmt)
    pcall(function() db:close() end)
    if not ok then logger.warn("library_db book write failed:", err) end
    return ok
end

local function prepare_book_payload(db, columns, where)
    local prepared, stmt = pcall(db.prepare, db,
        'SELECT '..columns..'COALESCE(detail_payload, payload) FROM books WHERE '..where)
    if prepared then return stmt end
    -- Verify the old schema before falling back from any preparation error.
    local schema = db:prepare('PRAGMA table_info(books)')
    local has_payload, has_detail = false, false
    local ok = pcall(function()
        local column = schema:step()
        while column do
            if column[2] == 'payload' then has_payload = true end
            if column[2] == 'detail_payload' then has_detail = true end
            column = schema:step()
        end
    end)
    close_statement(schema)
    assert(ok and has_payload and not has_detail, 'library_db/book_schema')
    return db:prepare('SELECT '..columns..'payload FROM books WHERE '..where)
end

function LibraryDB:getBook(book_id)
    book_id=ShelfSnapshot.identity(book_id)
    if not book_id then return nil end
    local db = self:openRead()
    if not db then return nil end
    local stmt
    local result
    local ok = pcall(function()
        stmt = prepare_book_payload(db, '', 'book_id=?')
        local row = stmt:reset():bind(book_id):step()
        local decoded = row and shelf_book(decode(row[1]),book_id) or nil
        -- Older detail rows may contain a checkpoint copied before a sync.
        -- Filter on read as well, without rewriting those legacy rows.
        result = decoded and BookStore.without_reading_state(decoded) or nil
    end)
    close_statement(stmt)
    pcall(function() db:close() end)
    return ok and result or nil
end

local function book_titles(self, ids, shelf_only)
    local titles={}
    -- The offline changes view can contain 1,000 intents of each kind.
    local limit=shelf_only and 2000 or 20
    if type(ids)~='table' or #ids>limit then return titles end
    local keys,seen={},{}
    for _,value in ipairs(ids) do
        local id=ShelfSnapshot.identity(value)
        if id and not seen[id] then keys[#keys+1]=id;seen[id]=true end
    end
    if #keys==0 then return titles end
    local account=self:accountKey()
    local db=account and self:openRead()
    if not db then return titles end
    local stmt
    local ok=pcall(function()
        local batch=256
        local multiple=#keys>batch
        if multiple then db:exec('BEGIN') end
        for first=1,#keys,batch do
            local last=math.min(first+batch-1,#keys)
            local parameters=string.rep('?,',last-first)..'?'
            local where='book_id IN ('..parameters..')'
            if shelf_only then
                -- The offline menu falls back to the saved shelf snapshot.
                stmt=db:prepare([[SELECT book_id, CASE WHEN length(CAST(payload AS BLOB))<=262144 THEN payload END
                    FROM books WHERE on_shelf=1 AND ]]..where)
            else stmt=prepare_book_payload(db,'book_id, ',where) end
            local row=stmt:bind(unpack(keys,first,last)):step()
            while row do
                local book=shelf_book(decode(row[2]),row[1])
                if book and type(book.title)=='string' and book.title~='' then titles[row[1]]=book.title end
                row=stmt:step()
            end
            close_statement(stmt);stmt=nil
        end
        if multiple then db:exec('COMMIT') end
    end)
    close_statement(stmt);pcall(function() db:close() end)
    return ok and self:accountKey()==account and titles or {}
end

-- The time ledger reads one page of titles, with detail metadata preferred.
function LibraryDB:getBookTitles(ids)
    return book_titles(self,ids,false)
end

function LibraryDB:getShelfTitles(ids)
    return book_titles(self,ids,true)
end

-- A shelf state must come from the last account shelf snapshot, never an old
-- detail payload. Opening a book/refreshing its metadata cannot change it.
function LibraryDB:getShelfEntry(book_id)
    if type(book_id)~='string' or book_id=='' or #book_id>256 or book_id:find('[%z%c]') then return nil end
    local db=self:openRead()
    if not db then return nil end
    local stmt,result
    local ok=pcall(function()
        stmt=db:prepare([[SELECT CASE WHEN length(CAST(payload AS BLOB))<=262144 THEN payload ELSE NULL END,
            shelf_updated_at FROM books WHERE book_id=? AND on_shelf=1]])
        local row=stmt:bind(book_id):step()
        local book=row and shelf_book(decode(row[1]),book_id)
        if not book then return end
        result={book=book,cached_at=tonumber(row[2]) or 0}
    end)
    close_statement(stmt);pcall(function() db:close() end)
    return ok and result or nil
end

-- Membership and flags share one SQLite read snapshot. An absent row only
-- means "not on shelf" when a complete validated list was committed with it.
function LibraryDB:getShelfStatus(book_id)
    if not ShelfSnapshot.id({bookId=book_id}) or type(book_id)~='string' then return nil end
    local db=self:openRead()
    if not db then return nil end
    local stmt,result
    local ok=pcall(function()
        stmt=db:prepare([[SELECT
            (SELECT CASE WHEN length(CAST(payload AS BLOB))<=4096 THEN payload ELSE '' END
                FROM shelf_state WHERE name='membership_snapshot'),
            (SELECT COUNT(*) FROM books WHERE on_shelf=1),
            b.on_shelf,b.shelf_updated_at,
            CASE WHEN length(CAST(b.payload AS BLOB))<=262144 THEN b.payload ELSE NULL END
            FROM (SELECT 1) AS singleton LEFT JOIN books AS b ON b.book_id=?]])
        local row=stmt:bind(book_id):step()
        if not row then return end
        local present,stamp=ShelfSnapshot.state(decode(row[1]),tonumber(row[2]),
            tonumber(row[3]),tonumber(row[4]),row[1]==nil)
        local book=tonumber(row[3])==1 and shelf_book(decode(row[5]),book_id) or nil
        result={present=present,cached_at=stamp or (book and tonumber(row[4])),book=book}
    end)
    close_statement(stmt);pcall(function() db:close() end)
    return ok and result or nil
end

-- encoded_catalog is the file payload for this same, normalized chapter list.
function LibraryDB:putChapters(book_id, chapters, encoded_catalog)
    if not book_id or type(chapters) ~= "table" then return false end
    local db = self:open()
    if not db then return false end
    local transaction_open = false
    local stmt
    local ok, err = pcall(function()
        db:exec("BEGIN")
        transaction_open = true
        local id = tostring(book_id)
        stmt = db:prepare("DELETE FROM chapters WHERE book_id=?")
        stmt:bind(id):step()
        stmt:close()
        stmt = nil

        local now = os.time()
        if type(encoded_catalog) == "string" then
            -- Older SQLite builds can lack the JSON functions.
            local supported, bulk = pcall(db.prepare, db, [[
                INSERT INTO chapters (book_id, chapter_uid, position, payload, updated_at)
                SELECT ?1, json_extract(value, '$.chapterUid'), key + 1, value, ?2
                FROM json_each(?3, '$.chapters')
                WHERE typeof(key) = 'integer' AND json_type(value, '$.chapterUid') = 'text'
            ]])
            if supported then stmt = bulk end
        end
        if stmt then
            stmt:bind(id, now, encoded_catalog):step()
            if db:rowexec("SELECT changes()") ~= #chapters then error("catalog payload count mismatch") end
        else
            stmt = db:prepare([[
                INSERT INTO chapters (book_id, chapter_uid, position, payload, updated_at)
                VALUES (?, ?, ?, ?, ?)
            ]])
            for position, chapter in ipairs(chapters) do
                local uid = chapter.chapterUid or chapter.chapterId or position
                local payload, encode_err = encode(chapter)
                if not payload then error(encode_err) end
                stmt:reset():bind(id, tostring(uid), position, payload, now):step()
            end
        end
        close_statement(stmt)
        stmt = db:prepare([[
            INSERT INTO chapter_catalog_revision (book_id, revision) VALUES (?, hex(randomblob(16)))
            ON CONFLICT(book_id) DO UPDATE SET revision=excluded.revision
        ]])
        stmt:bind(id):step()
        close_statement(stmt)
        stmt = nil
        db:exec("COMMIT")
        transaction_open = false
    end)
    close_statement(stmt)
    if not ok and transaction_open then pcall(function() db:exec("ROLLBACK") end) end
    pcall(function() db:close() end)
    if not ok then logger.warn("library_db catalog write failed:", err) end
    return ok
end

local function chapter_revision(db,book_id)
    local layouts=db:prepare("SELECT 1 FROM sqlite_master WHERE type='table' AND name='chapter_catalog_revision'")
    local ok,present=pcall(layouts.step,layouts)
    close_statement(layouts)
    if not ok then error(present,0) end
    if not present then return 'legacy' end
    local statement=db:prepare('SELECT revision FROM chapter_catalog_revision WHERE book_id=?')
    local read,row=pcall(function() return statement:bind(book_id):step() end)
    close_statement(statement)
    if not read then error(row,0) end
    return row and row[1] or 'legacy'
end

function LibraryDB:getChapterCatalogRevision(book_id)
    local db=book_id and self:openRead()
    if not db then return nil end
    local ok,value=pcall(chapter_revision,db,tostring(book_id))
    pcall(db.close,db)
    if ok then return value end
end

function LibraryDB:getChapters(book_id, with_revision)
    if not book_id then return nil end
    local db = self:openRead()
    if not db then return nil end
    local chapters = {}
    local stmt,revision
    local ok = pcall(function()
        if with_revision then
            db:exec('BEGIN')
            revision=chapter_revision(db,tostring(book_id))
        end
        stmt = db:prepare([[
            SELECT payload FROM chapters WHERE book_id=? ORDER BY position
        ]])
        local row = stmt:reset():bind(tostring(book_id)):step()
        while row do
            local chapter = decode(row[1])
            if chapter then chapters[#chapters + 1] = chapter end
            row = stmt:step()
        end
        if with_revision then db:exec('COMMIT') end
    end)
    close_statement(stmt)
    pcall(function() db:close() end)
    local result=ok and #chapters>0 and chapters or nil
    if with_revision then return result,ok and revision or nil end
    return result
end

-- Resolve metadata by primary key without decoding the rest of the catalog.
local function selected_chapters(self, book_id, ids, with_positions, with_revision)
    if not book_id or type(ids)~='table' or #ids==0 then return {} end
    local db=self:openRead()
    if not db then return nil end
    local titles,positions={},with_positions and {}
    local stmt,previous_size,revision
    local batch_size=256
    local transaction=with_positions or #ids>batch_size
    local ok=pcall(function()
        if transaction then db:exec('BEGIN') end
        if with_positions then
            -- An empty selection from an existing catalog is different from
            -- a book whose older catalog still lives in a separate file.
            stmt=db:prepare('SELECT 1 FROM chapters WHERE book_id=? LIMIT 1')
            local present=stmt:bind(tostring(book_id)):step()
            close_statement(stmt);stmt=nil
            if not present then error('catalog absent') end
            if with_revision then revision=chapter_revision(db,tostring(book_id)) end
        end
        for first=1,#ids,batch_size do
            local last=math.min(first+batch_size-1,#ids)
            local size=last-first+1
            if previous_size~=size then
                close_statement(stmt);stmt=nil
                local parameters=string.rep('?,',size-1)..'?'
                stmt=db:prepare('SELECT chapter_uid, payload, position FROM chapters WHERE book_id=? AND chapter_uid IN ('..parameters..')')
                previous_size=size
            end
            local args={tostring(book_id)}
            for index=first,last do args[#args+1]=ids[index] end
            local row=stmt:reset():bind(unpack(args)):step()
            while row do
                local uid=row[1]
                local chapter=decode(row[2])
                if with_positions then
                    local position=tonumber(row[3])
                    local id=type(chapter)=='table' and (chapter.chapterUid or chapter.chapterId)
                    if not id or tostring(id)~=uid or not position or position<1 or position%1~=0 then
                        error('invalid chapter metadata')
                    end
                    positions[uid]=position
                end
                if type(chapter)=='table' and type(chapter.title)=='string'
                    and (with_positions or tostring(chapter.chapterUid)==uid) then
                    titles[uid]=chapter.title
                end
                row=stmt:step()
            end
        end
        if transaction then db:exec('COMMIT') end
    end)
    close_statement(stmt)
    pcall(db.close,db)
    if ok then return titles,positions,revision end
end

function LibraryDB:getChapterTitles(book_id, ids)
    local titles=selected_chapters(self,book_id,ids,false)
    return titles
end

function LibraryDB:getChapterTitlePositions(book_id, ids, with_revision)
    return selected_chapters(self,book_id,ids,true,with_revision)
end

return LibraryDB
