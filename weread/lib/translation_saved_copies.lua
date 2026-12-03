-- Per-account inventory of exact archives published by the translation flow.
local Text=require('weread.lib.utf8_text')
local Access=require('weread.lib.read_access')
local directory=require('weread.lib.translation_record_isolation').epub_directory
local M={MAX_COPY_BYTES=48*1024*1024}

local function hash(value,length)
    return type(value)=='string' and #value==length and value:match('^[a-f0-9]+$')~=nil
end
local function valid(value)
    if type(value)~='table' then return false end
    local dir=directory(value.path)
    return dir and value.path~=value.source and directory(value.source)
        and (value.relocated and hash(value.archive_sha256,64) or not value.relocated and directory(value.source)==dir)
        and (value.archive_sha256==nil or hash(value.archive_sha256,64))
        and type(value.book_id)=='string' and Access.book_id(value.book_id)==value.book_id
        and type(value.chapter_uid)=='string' and Access.book_id(value.chapter_uid)==value.chapter_uid
        and hash(value.file_id,64) and hash(value.source_file_id,64) and hash(value.source_hash,32)
        and type(value.bytes)=='number' and value.bytes%1==0 and value.bytes>=1 and value.bytes<=M.MAX_COPY_BYTES
        and Text.valid(value.title,4096,true)
end

local columns='rowid,path,source,book_id,chapter_uid,file_id,source_file_id,source_hash,bytes,title'
local function has_column(db,name)
    local stmt=db:prepare('PRAGMA table_info(saved_translation_copies)')
    local value=stmt:step()
    while value and value[2]~=name do value=stmt:step() end
    stmt:close()
    return value~=nil
end

local function migrate(db)
    db:exec([[CREATE TABLE IF NOT EXISTS saved_translation_copies (
        path TEXT PRIMARY KEY, source TEXT NOT NULL, book_id TEXT NOT NULL,
        chapter_uid TEXT NOT NULL, file_id TEXT NOT NULL, source_file_id TEXT NOT NULL,
        source_hash TEXT NOT NULL, bytes INTEGER NOT NULL, title TEXT NOT NULL,
        archive_sha256 TEXT, relocated INTEGER NOT NULL DEFAULT 0)]])
    if not has_column(db,'archive_sha256') then
        db:exec('ALTER TABLE saved_translation_copies ADD COLUMN archive_sha256 TEXT')
    end
    if not has_column(db,'relocated') then
        db:exec('ALTER TABLE saved_translation_copies ADD COLUMN relocated INTEGER NOT NULL DEFAULT 0')
    end
end

function M.record(library,account,value)
    if not account or library:accountKey()~=account or not valid(value) or value.relocated then return false end
    local db=library:open()
    if not db then return false end
    local stmt
    local ok=pcall(function()
        db:exec('BEGIN IMMEDIATE')
        migrate(db)
        assert(library:accountKey()==account)
        stmt=db:prepare([[INSERT INTO saved_translation_copies
            (path,source,book_id,chapter_uid,file_id,source_file_id,source_hash,bytes,title,archive_sha256)
            VALUES (?,?,?,?,?,?,?,?,?,?) ON CONFLICT(path) DO UPDATE SET
            source=excluded.source,book_id=excluded.book_id,chapter_uid=excluded.chapter_uid,file_id=excluded.file_id,
            source_file_id=excluded.source_file_id,source_hash=excluded.source_hash,bytes=excluded.bytes,title=excluded.title,
            archive_sha256=excluded.archive_sha256 WHERE saved_translation_copies.relocated=0
            AND (saved_translation_copies.file_id<>excluded.file_id OR saved_translation_copies.bytes<>excluded.bytes)]])
        stmt:bind(value.path,value.source,value.book_id,value.chapter_uid,value.file_id,value.source_file_id,
            value.source_hash,value.bytes,value.title,value.archive_sha256):step()
        db:exec('COMMIT')
    end)
    if stmt then pcall(stmt.close,stmt) end
    if not ok then pcall(db.exec,db,'ROLLBACK') end
    pcall(db.close,db)
    return ok
end

local function row(raw)
    if not raw then return end
    local value={row=tonumber(raw[1]),path=raw[2],source=raw[3],book_id=raw[4],chapter_uid=raw[5],
        file_id=raw[6],source_file_id=raw[7],source_hash=raw[8],bytes=tonumber(raw[9]),title=raw[10],
        archive_sha256=type(raw[11])=='string' and raw[11] or nil,relocated=tonumber(raw[12])==1}
    if value.row and value.row>0 and value.row<=9007199254740991 and valid(value) then return value end
end

function M.same(a,b)
    if not a or not b then return false end
    for _,key in ipairs({'row','path','source','book_id','chapter_uid','file_id','source_file_id','source_hash','bytes',
        'title','archive_sha256','relocated'}) do if a[key]~=b[key] then return false end end
    return true
end

function M.relocate(library,account,previous,path,current)
    if not account or library:accountKey()~=account or not valid(previous) or not hash(previous.archive_sha256,64)
        or not directory(path) or path==previous.path or path==previous.source or not current() then return false end
    local db=library:open()
    if not db then return false end
    local stmt
    local ok=pcall(function()
        db:exec('BEGIN IMMEDIATE')
        stmt=db:prepare('SELECT '..columns..',archive_sha256,relocated FROM saved_translation_copies WHERE path=?')
        stmt:bind(previous.path)
        local stored=row(stmt:step())
        stmt:close();stmt=nil
        assert(M.same(previous,stored) and library:accountKey()==account and current())
        -- The primary key prevents an occupied destination from being replaced.
        stmt=db:prepare('UPDATE saved_translation_copies SET path=?,relocated=1 WHERE rowid=?')
        stmt:bind(path,previous.row):step()
        db:exec('COMMIT')
    end)
    if stmt then pcall(stmt.close,stmt) end
    if not ok then pcall(db.exec,db,'ROLLBACK') end
    pcall(db.close,db)
    return ok
end

-- Resolve the reverse link without trusting the old path in the original's
-- sidecar. Check for a second row before accepting any matching registration.
function M.find_relocated(library,account,source,book_id,source_file_id,file_id)
    if not account or library:accountKey()~=account or type(library.openRead)~='function' then return end
    local db=library:openRead()
    if not db then return end
    local stmt
    local ok,copy,reason=pcall(function()
        if not has_column(db,'relocated') or not has_column(db,'archive_sha256') then return end
        stmt=db:prepare('SELECT '..columns..[[,archive_sha256,relocated FROM saved_translation_copies
            WHERE relocated=1 AND source=? AND book_id=? AND source_file_id=? AND file_id=? LIMIT 2]])
        stmt:bind(source,book_id,source_file_id,file_id)
        local first=stmt:step()
        if not first then return end
        local found=row(first)
        if stmt:step() or not found then return nil,'invalid' end
        return found
    end)
    if stmt then pcall(stmt.close,stmt) end
    pcall(db.close,db)
    if ok and library:accountKey()==account then return copy,reason end
    return nil,'invalid'
end

-- The visitor controls the page boundary and verifies files separately.
-- Structurally invalid registrations are skipped before calling it.
function M.visit(library,account,before,path,visit)
    if not account or library:accountKey()~=account then return false end
    local db=library:openRead()
    if not db then
        local db_path=library:databasePath()
        if not db_path then return false end
        local _,_,reason=require('libs/libkoreader-lfs').attributes(db_path)
        return reason==2
    end
    local stmt
    local ok=pcall(function()
        if not db:rowexec("SELECT 1 FROM sqlite_master WHERE type='table' AND name='saved_translation_copies'") then return end
        local digest=has_column(db,'archive_sha256') and ',archive_sha256' or ',NULL'
        local relocated=has_column(db,'relocated') and ',relocated' or ',0'
        stmt=db:prepare('SELECT '..columns..digest..relocated..' FROM saved_translation_copies'
            ..(path and ' WHERE path=?' or before and ' WHERE rowid<?' or '')
            ..' ORDER BY rowid DESC')
        if path or before then stmt:bind(path or before) end
        local raw=stmt:step()
        while raw do
            local value=row(raw)
            if value and visit(value)==false then break end
            raw=stmt:step()
        end
    end)
    if stmt then pcall(stmt.close,stmt) end
    pcall(db.close,db)
    return ok and library:accountKey()==account
end

return M
