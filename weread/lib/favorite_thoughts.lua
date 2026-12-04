-- A favorite is a durable local copy of one identified public review, separate
-- from chapter caches. The small list rows live apart from the full texts.
local DB = require('weread.lib.local_collection_db')
local Profile = require('weread.lib.official_gateway_profile')
local Query = require('weread.lib.search_query')
local Search = require('weread.lib.shelf_search')
local Text = require('weread.lib.utf8_text')
local M = { LIMIT = 2000, BYTE_LIMIT = 32 * 1024 * 1024, PAGE_SIZE = 16, MAX_PAGE = 32 }
local whitespace = {[9]=true, [10]=true, [13]=true}
local schema = [[
    CREATE TABLE IF NOT EXISTS favorite_thought (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        account TEXT NOT NULL, book_id TEXT NOT NULL, review_id TEXT NOT NULL,
        book_title TEXT NOT NULL, author TEXT NOT NULL, chapter_uid TEXT NOT NULL,
        chapter_title TEXT NOT NULL, preview TEXT NOT NULL, token TEXT NOT NULL,
        added_at INTEGER NOT NULL, bytes INTEGER NOT NULL,
        UNIQUE(account, book_id, review_id));
    CREATE INDEX IF NOT EXISTS favorite_thought_account ON favorite_thought(account,id);
    CREATE INDEX IF NOT EXISTS favorite_thought_book ON favorite_thought(account,book_id,id);
    CREATE TABLE IF NOT EXISTS favorite_thought_text (
        id INTEGER PRIMARY KEY, content TEXT NOT NULL, abstract TEXT NOT NULL,
        source_range TEXT NOT NULL, search_text TEXT NOT NULL);
]]
local columns = 'f.id,f.account,f.book_id,f.review_id,f.book_title,f.author,f.chapter_uid,'
    ..'f.chapter_title,f.preview,f.token,f.added_at'

function M.account(host) return host and Profile.account(host) end

local function access(host, account, write, run)
    if not Text.valid(account, 128) then return nil, 'invalid' end
    return DB.access(host, account, write, 'favorite-thoughts.sqlite3', schema, run)
end

local function book_id(value)
    return require('weread.lib.read_access').display_book_id(require('weread.lib.shelf_snapshot').persisted_identity(value))
end

local function review_id(value)
    return Text.valid(value,256) and not value:find('%s') and value
end

local function record(raw, dir)
    if not raw then return end
    return {
        id=tonumber(raw[1]), account=raw[2], book_id=raw[3], review_id=raw[4],
        book_title=raw[5], author=raw[6], chapter_uid=raw[7] ~= '' and raw[7] or nil,
        chapter_title=raw[8], preview=raw[9], token=raw[10], added_at=tonumber(raw[11]),
        content=raw[12], abstract=raw[13], range=raw[14], _profile=dir,
    }
end

local function lookup(db, dir, account, book, review, full)
    if not db then return end
    local sql = full and 'SELECT '..columns..',t.content,t.abstract,t.source_range FROM favorite_thought f '
        ..'INNER JOIN favorite_thought_text t ON f.id=t.id' or 'SELECT '..columns..' FROM favorite_thought f'
    return record(DB.query(db,sql..' WHERE f.account=? AND f.book_id=? AND f.review_id=?',{account,book,review}), dir)
end

local function find(host, account, book, review, full)
    book = book_id(book)
    if not book or not review_id(review) then return nil, 'invalid' end
    return access(host, account, false, function(db, dir)
        return lookup(db,dir,account,book,review,full)
    end)
end

function M.peek(host, account, book, review) return find(host, account, book, review, false) end
function M.find(host, account, book, review) return find(host, account, book, review, true) end

-- Only explicitly projected fields enter SQLite. Original line breaks and
-- Unicode are preserved in the full text; the folded copy is only for lookup.
local function project(item)
    if type(item) ~= 'table' or item.isPrivate ~= nil and item.isPrivate ~= false and item.isPrivate ~= 0 then return end
    local book, review = book_id(item.book_id), review_id(item.review_id)
    if not book or not review or not Text.valid(item.content,131072,false,whitespace)
        or Query.trim(item.content) == '' then return end
    local row = { book_id=book, review_id=review, content=item.content }
    for _, key in ipairs({'book_title','author','chapter_title'}) do
        local value = item[key]
        if value ~= nil and not Text.valid(value,1024,true) then return end
        row[key] = value or ''
    end
    if item.chapter_uid ~= nil and item.chapter_uid ~= '' then
        row.chapter_uid = require('weread.lib.native_position_protocol').id(item.chapter_uid)
        if not row.chapter_uid then return end
    end
    row.range = item.range or ''
    if row.range ~= '' and (not row.chapter_uid or not pcall(require('weread.lib.native_annotation_data').range,row.range)) then return end
    row.abstract = item.abstract or ''
    if not Text.valid(row.abstract,65536,true,whitespace) then return end
    return row
end

function M.add(host, account, item)
    local row = project(item)
    if not row then return nil, 'invalid' end
    return access(host,account,true,function(db,dir)
        local existing = lookup(db,dir,account,row.book_id,row.review_id,true)
        if existing then return existing end
        local raw = table.concat({row.book_title,row.author,row.chapter_title,row.abstract,row.content},'\n')
        local folded = Search.prepare(raw)
        local bytes = #raw + #folded
        local stats = DB.query(db,'SELECT count(*),coalesce(sum(bytes),0) FROM favorite_thought WHERE account=?',{account})
        if stats[1] >= M.LIMIT or stats[2] + bytes > M.BYTE_LIMIT then return nil, 'full' end
        local preview = require('weread.lib.protocol').utf8_substr(row.content,96):gsub('%s+',' ')
        DB.query(db,[[INSERT INTO favorite_thought
            (account,book_id,review_id,book_title,author,chapter_uid,chapter_title,preview,token,added_at,bytes)
            VALUES(?,?,?,?,?,?,?,?,lower(hex(randomblob(16))),strftime('%s','now'),?)]],
            {account,row.book_id,row.review_id,row.book_title,row.author,row.chapter_uid or '',row.chapter_title,preview,bytes})
        DB.query(db,[[INSERT INTO favorite_thought_text(id,content,abstract,source_range,search_text)
            VALUES(last_insert_rowid(),?,?,?,?)]],{row.content,row.abstract,row.range,folded})
        return lookup(db,dir,account,row.book_id,row.review_id,true)
    end)
end

local function snapshot(host, row)
    return type(row) == 'table' and row._profile == DB.directory(host) and row.account == M.account(host)
        and book_id(row.book_id) and review_id(row.review_id)
        and type(row.token) == 'string' and #row.token == 32 and row.token:match('^[a-f0-9]+$')
end

function M.get(host, row)
    if not snapshot(host,row) then return nil, 'stale' end
    local found, reason = M.find(host,row.account,row.book_id,row.review_id)
    if found and found.token == row.token then return found end
    return nil, reason or 'stale'
end

function M.remove(host, row)
    if not snapshot(host,row) then return nil, 'stale' end
    return access(host,row.account,true,function(db,dir)
        local found = lookup(db,dir,row.account,row.book_id,row.review_id,false)
        if not found or found.token ~= row.token then return nil, 'stale' end
        DB.query(db,'DELETE FROM favorite_thought_text WHERE id=?',{found.id})
        DB.query(db,'DELETE FROM favorite_thought WHERE id=?',{found.id})
        return true
    end)
end

local function integer(value, max)
    return type(value) == 'number' and value >= 1 and value <= max and value%1 == 0
end

function M.list(host, account, options)
    options = options or {}
    if type(options) ~= 'table' then return nil, 'invalid' end
    local limit, after, query = options.limit or M.PAGE_SIZE, options.after, options.query or ''
    local book = options.book_id and book_id(options.book_id)
    if not integer(limit,M.MAX_PAGE) or after ~= nil and not integer(after,9007199254740991)
        or options.book_id ~= nil and not book or not Text.valid(query,160,true) then return nil, 'invalid' end
    local terms = Query.words(Search.prepare(Query.trim(query)))
    return access(host,account,false,function(db,dir)
        local page = {rows={}}
        if not db then return page end
        local clauses, params = {'f.account=?'}, {account}
        local function condition(sql, value)
            clauses[#clauses+1], params[#params+1] = sql, value
        end
        if book then condition('f.book_id=?',book) end
        if after then condition('f.id<?',after) end
        local join = ''
        if #terms > 0 then
            join = ' INNER JOIN favorite_thought_text t ON t.id=f.id'
            for _, term in ipairs(terms) do condition('instr(t.search_text,?)>0',term) end
        end
        params[#params+1] = limit + 1
        local sql = 'SELECT '..columns..' FROM favorite_thought f'..join..' WHERE '
            ..table.concat(clauses,' AND ')..' ORDER BY f.id DESC LIMIT ?'
        for index, raw in ipairs(DB.query(db,sql,params,true)) do
            if index > limit then page.next_after = page.rows[limit].id; break end
            page.rows[index] = record(raw,dir)
        end
        return page
    end)
end

return M
