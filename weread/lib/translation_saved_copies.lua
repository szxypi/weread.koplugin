-- Per-account inventory of exact paths published by the translation flow.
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
    return dir and value.path~=value.source and directory(value.source)==dir
        and type(value.book_id)=='string' and Access.book_id(value.book_id)==value.book_id
        and type(value.chapter_uid)=='string' and Access.book_id(value.chapter_uid)==value.chapter_uid
        and hash(value.file_id,64) and hash(value.source_file_id,64) and hash(value.source_hash,32)
        and type(value.bytes)=='number' and value.bytes%1==0 and value.bytes>=1 and value.bytes<=M.MAX_COPY_BYTES
        and Text.valid(value.title,4096,true)
end

function M.record(library,account,value)
    if not account or library:accountKey()~=account or not valid(value) then return false end
    local db=library:open()
    if not db then return false end
    local stmt
    local ok=pcall(function()
        db:exec([[CREATE TABLE IF NOT EXISTS saved_translation_copies (
            path TEXT PRIMARY KEY, source TEXT NOT NULL, book_id TEXT NOT NULL,
            chapter_uid TEXT NOT NULL, file_id TEXT NOT NULL, source_file_id TEXT NOT NULL,
            source_hash TEXT NOT NULL, bytes INTEGER NOT NULL, title TEXT NOT NULL)]])
        assert(library:accountKey()==account)
        stmt=db:prepare([[INSERT INTO saved_translation_copies
            (path,source,book_id,chapter_uid,file_id,source_file_id,source_hash,bytes,title)
            VALUES (?,?,?,?,?,?,?,?,?) ON CONFLICT(path) DO UPDATE SET
            source=excluded.source,book_id=excluded.book_id,chapter_uid=excluded.chapter_uid,file_id=excluded.file_id,
            source_file_id=excluded.source_file_id,source_hash=excluded.source_hash,bytes=excluded.bytes,title=excluded.title
            WHERE saved_translation_copies.file_id<>excluded.file_id OR saved_translation_copies.bytes<>excluded.bytes]])
        stmt:bind(value.path,value.source,value.book_id,value.chapter_uid,value.file_id,value.source_file_id,
            value.source_hash,value.bytes,value.title):step()
    end)
    if stmt then pcall(stmt.close,stmt) end
    pcall(db.close,db)
    return ok
end

local function row(raw)
    local value={row=tonumber(raw[1]),path=raw[2],source=raw[3],book_id=raw[4],chapter_uid=raw[5],
        file_id=raw[6],source_file_id=raw[7],source_hash=raw[8],bytes=tonumber(raw[9]),title=raw[10]}
    if value.row and value.row>0 and value.row<=9007199254740991 and valid(value) then return value end
end

-- The visitor can stop once the requested page has enough valid copies.
-- Missing files and corrupt records do not count toward the page size.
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
        stmt=db:prepare([[SELECT rowid,path,source,book_id,chapter_uid,file_id,source_file_id,source_hash,bytes,title
            FROM saved_translation_copies]]..(path and ' WHERE path=?' or before and ' WHERE rowid<?' or '')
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
