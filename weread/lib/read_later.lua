-- On-device reading list. Membership lookups use the (scope, item) index;
-- only opening the list enumerates books. No cached book or EPUB is opened here.
local Profile = require('weread.lib.official_gateway_profile')
local Text = require('weread.lib.utf8_text')
local Shelf = require('weread.lib.shelf_snapshot')
local M = { LIMIT = 200 }
local DEVICE = 'device'
local columns = 'scope, item, title, author, stamp, checksum, token, added_at'
local create = [[CREATE TABLE IF NOT EXISTS read_later (
    scope TEXT NOT NULL, item TEXT NOT NULL, title TEXT NOT NULL, author TEXT NOT NULL,
    stamp TEXT NOT NULL, checksum TEXT NOT NULL, token TEXT NOT NULL, added_at REAL NOT NULL,
    PRIMARY KEY(scope, item))]]

function M.account(host)
    return host and Profile.account(host)
end

local function book_scope(account)
    if Text.valid(account, 128) then return 'account:'..account end
end

local function book_id(book)
    local id = type(book) == 'table' and Shelf.persisted_id(book) or Shelf.persisted_identity(book)
    if not id or #id > 128 or not id:match('^[A-Za-z0-9][A-Za-z0-9_-]*$') then return end
    if id:match('^%d+$') and not require('weread.lib.read_access').book_id(id) then return end
    return id
end

local function epub(path)
    return Text.valid(path,4096) and path:sub(1,1) == '/' and path:lower():sub(-5) == '.epub'
end

local function query(db, sql, values, collect)
    local stmt = db:prepare(sql)
    local ok, result = pcall(function()
        stmt:bind(unpack(values))
        if collect then
            local rows = {}
            for row in stmt:rows() do rows[#rows + 1] = row end
            return rows
        end
        return stmt:step()
    end)
    stmt:close()
    if not ok then error(result, 0) end
    return result
end

local function data_dir(host)
    local path = host and host.settings and host.settings.data_dir
    if type(path) == 'string' and path ~= '' then return path end
end

-- As with local recovery copies, a missing file is empty. Other filesystem,
-- schema and SQLite errors leave the existing list untouched.
local function access(host, expected_account, write, run)
    local dir = data_dir(host)
    if not dir then return nil, 'storage' end
    local function current()
        return data_dir(host) == dir and (expected_account == false or M.account(host) == expected_account)
    end
    if not current() then return nil, 'stale' end
    local db, transaction
    local ok, value, reason = pcall(function()
        local path = dir..'/read-later.sqlite3'
        local mode, _, errno = require('libs/libkoreader-lfs').symlinkattributes(path, 'mode')
        if not mode then
            if errno ~= 2 then return nil, 'storage' end
            if not write then return run(nil, dir) end
            local lease = require('weread.lib.file_lease').open(path, {create=true})
            if not lease then return nil, 'storage' end
            lease:release()
        elseif mode ~= 'file' then return nil, 'storage' end
        local sqlite = require('lua-ljsqlite3/init')
        db = write and sqlite.open(path) or sqlite.open(path, 'ro')
        db:set_busy_timeout(75)
        if write then
            db:exec('PRAGMA synchronous=FULL')
            db:exec('BEGIN IMMEDIATE')
            transaction = true
            db:exec(create)
        end
        local result, why = run(db, dir)
        if not current() then return nil, 'stale' end
        if transaction and result then
            db:exec('COMMIT')
            transaction = false
        end
        return result, why
    end)
    if transaction then pcall(db.exec, db, 'ROLLBACK') end
    if db then pcall(db.close, db) end
    if ok then return value, reason end
    return nil, 'storage'
end

local function record(raw, dir)
    if not raw then return end
    local scope, id = raw[1], raw[2]
    local row = {title=raw[3], author=raw[4], token=raw[7], added_at=raw[8], _profile=dir}
    if scope == DEVICE then
        row.kind, row.path, row.stamp, row.checksum = 'device', id, raw[5], raw[6]
    else
        row.kind, row.book_id, row.account = 'book', id, scope:sub(9)
    end
    return row
end

local function lookup(db, scope, id, dir)
    if db then return record(query(db, 'SELECT '..columns..' FROM read_later WHERE scope=? AND item=?',
        {scope,id}), dir) end
end

function M.list(host)
    local account = M.account(host)
    return access(host, account, false, function(db, dir)
        local rows = {}
        if db then
            local raw = query(db, 'SELECT '..columns..' FROM read_later WHERE scope IN (?,?) ORDER BY added_at DESC, rowid DESC',
                {DEVICE, book_scope(account) or DEVICE}, true)
            for _, item in ipairs(raw) do rows[#rows + 1] = record(item, dir) end
        end
        return rows
    end)
end

function M.find_book(host, account, book)
    local scope, id = book_scope(account), book_id(book)
    if not scope or not id then return nil, 'invalid' end
    return access(host, account, false, function(db,dir) return lookup(db,scope,id,dir) end)
end

function M.find_device(host, path)
    if not epub(path) then return nil, 'invalid' end
    return access(host, false, false, function(db,dir) return lookup(db,DEVICE,path,dir) end)
end

local function insert(host, account, scope, id, title, author, stamp, checksum)
    return access(host, account, true, function(db, dir)
        local existing = lookup(db, scope, id, dir)
        if existing then
            if scope == DEVICE and (existing.checksum ~= checksum
                or not require('weread.ui.cached_chapter_open').same_opened_file(existing.stamp,stamp)) then
                return nil, 'stale'
            end
            return existing
        end
        local count = query(db, 'SELECT count(*) FROM read_later WHERE scope=?', {scope})
        if tonumber(count[1]) >= M.LIMIT then return nil, 'full' end
        query(db, 'INSERT INTO read_later ('..columns..') VALUES (?,?,?,?,?,?,lower(hex(randomblob(16))),'
            .."(julianday('now')-2440587.5)*86400)", {scope,id,title,author,stamp,checksum})
        return lookup(db, scope, id, dir)
    end)
end

function M.add_book(host, account, book)
    local scope, id = book_scope(account), book_id(book)
    if not scope or not id or type(book) ~= 'table' or not Text.valid(book.title, 4096)
        or not Text.valid(book.author or '', 4096, true) then return nil, 'invalid' end
    if book._official_profile and book._official_profile ~= account then return nil, 'stale' end
    return insert(host, account, scope, id, book.title, book.author or '', '', '')
end

function M.add_device(host, row)
    if type(row) ~= 'table' or not epub(row.path) or not Text.valid(row.title,1024)
        or not Text.valid(row.stamp,256) or not Text.valid(row.checksum,128) then return nil, 'invalid' end
    local stamp = require('weread.lib.device_epub_recent').entry_stamp(host,row)
    if not stamp then return nil, 'unavailable' end
    return insert(host, false, DEVICE, row.path, row.title, '', stamp, row.checksum)
end

local function identity(host, row)
    if type(row) ~= 'table' or row._profile ~= data_dir(host) or not Text.valid(row.token,32)
        or #row.token ~= 32 or not row.token:match('^[a-f0-9]+$') then return end
    if row.kind == 'device' and epub(row.path) then return DEVICE, row.path, false end
    if row.kind == 'book' and M.account(host) == row.account and book_id(row.book_id) then
        return book_scope(row.account), row.book_id, row.account
    end
end

local function current_record(host, row)
    local scope,id,account = identity(host, row)
    if not scope then return nil, 'stale' end
    return access(host, account, false, function(db,dir)
        local found = lookup(db,scope,id,dir)
        if found and found.token == row.token then return found end
        return nil, 'stale'
    end)
end

function M.contains(host, row)
    return current_record(host, row) ~= nil
end

function M.device_stamp(host, row)
    if type(row) ~= 'table' or row.kind ~= 'device' then return end
    local current = current_record(host, row)
    if current then return require('weread.lib.device_epub_recent').file_stamp(current) end
end

function M.remove(host, row)
    local scope,id,account = identity(host, row)
    if not scope then return nil, 'stale' end
    return access(host, account, true, function(db)
        query(db, 'DELETE FROM read_later WHERE scope=? AND item=? AND token=?', {scope,id,row.token})
        if tonumber(db:rowexec('SELECT changes()')) == 1 then return true end
        return nil, 'stale'
    end)
end

return M
