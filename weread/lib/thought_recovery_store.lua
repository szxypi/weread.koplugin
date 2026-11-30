-- Account-local fallback for valid thought text that could not enter the
-- library database. A separate rollback journal keeps it writable when the
-- library database is locked. Previews never read the full bodies.
local Contract=require('weread.lib.thought_edit_contract')
local Drafts=require('weread.lib.thought_edit_store')
local M={};M.__index=M

function M:new(data_dir,account)
    local path
    if type(data_dir)=='string' and type(account)=='string' and #account==20 and account:match('^[0-9a-f]+$') then
        path=data_dir..'/thought-recovery-'..account..'.db'
    end
    return setmetatable({path=path},self)
end

local function mode(path)
    return path and require('libs/libkoreader-lfs').symlinkattributes(path,'mode')
end

function M:exists() return mode(self.path)~=nil end

local function query(db,sql,read,...)
    local statement=db:prepare(sql)
    local params={...}
    local ok,value=pcall(function()
        return read(statement:bind(unpack(params)))
    end)
    statement:close()
    if not ok then error('thought_recovery/statement',0) end
    return value
end

local function first(statement) return statement:step() end

local function run(self,write,task)
    local db,transaction
    local ok,value=pcall(function()
        local kind=mode(self.path)
        if not self.path or kind and kind~='file' then return nil end
        if not kind and not write then return end
        local sqlite=require('lua-ljsqlite3/init')
        if write then
            if not kind then
                -- Create the directory entry with the same private permissions
                -- used for other KOReader local outputs (on platforms with modes).
                local guard=require('weread.lib.file_lease').open(self.path,{create=true})
                if not guard then return nil end
                guard:release()
            end
            db=sqlite.open(self.path)
            db:exec('PRAGMA synchronous=EXTRA; PRAGMA secure_delete=ON')
            db:exec('BEGIN IMMEDIATE');transaction=true
            db:exec([[CREATE TABLE IF NOT EXISTS recovery (
                id TEXT PRIMARY KEY, revision INTEGER NOT NULL, book_id TEXT NOT NULL,
                operation TEXT NOT NULL, reference_id TEXT NOT NULL, base_hash TEXT NOT NULL,
                expected TEXT NOT NULL, content TEXT NOT NULL CHECK(length(CAST(content AS BLOB))<=131072)
            ) WITHOUT ROWID]])
        else
            db=sqlite.open(self.path,'ro')
            if not db:rowexec("SELECT 1 FROM sqlite_master WHERE type='table' AND name='recovery'") then return end
        end
        local result=task(db)
        if transaction then db:exec('COMMIT');transaction=false end
        return result
    end)
    if db then
        if transaction then pcall(db.exec,db,'ROLLBACK') end
        pcall(db.close,db)
    end
    if ok then return value end
end

local function valid_identity(record)
    return type(record)=='table' and Drafts.valid_token(record.id) and type(record.revision)=='number'
        and record.revision>=1 and record.revision%1==0 and record.revision<2^53-1
end

local function valid_body(record)
    return require('weread.lib.my_cloud_marks').display_id(record.book_id)
        and (record.operation=='create' or record.operation=='edit')
        and Contract.key(record.reference_id) and Contract.hash(record.base_hash)
        and (record.token==false or Drafts.valid_token(record.token)) and Contract.valid_content(record.content)
end

function M:put(record)
    if type(record)~='table' or not valid_body(record)
        or (record.id~=nil or record.revision~=nil) and not valid_identity(record) then return end
    local id=record.id or Drafts.new_token()
    if not id then return end
    local previous=record.revision or 0
    return run(self,true,function(db)
        if previous==0 then
            if tonumber(db:rowexec('SELECT COUNT(*) FROM recovery'))>=Drafts.MAX_DRAFTS then return end
            query(db,[[INSERT INTO recovery(id,revision,book_id,operation,reference_id,base_hash,expected,content)
                VALUES(?,?,?,?,?,?,?,?)]],first,id,1,record.book_id,record.operation,record.reference_id,record.base_hash,
                record.token or '',record.content)
        else
            query(db,[[UPDATE recovery SET revision=?,content=? WHERE id=? AND revision=?
                AND book_id=? AND operation=? AND reference_id=? AND base_hash=? AND expected=?]],
                first,previous+1,record.content,id,previous,record.book_id,record.operation,record.reference_id,
                record.base_hash,record.token or '')
        end
        if tonumber(db:rowexec('SELECT changes()'))==1 then return {id=id,revision=previous+1} end
    end)
end

function M:previews()
    return run(self,false,function(db)
        return query(db,'SELECT id,revision,substr(content,1,60) FROM recovery ORDER BY id LIMIT ?',function(statement)
            local values={}
            while true do
                local row=statement:step()
                if not row then break end
                local item={id=row[1],revision=tonumber(row[2]),preview=row[3]}
                if valid_identity(item) and type(item.preview)=='string' then values[#values+1]=item end
            end
            return values
        end,Drafts.MAX_DRAFTS)
    end)
end

function M:read(record)
    if not valid_identity(record) then return end
    return run(self,false,function(db)
        local row=query(db,[[SELECT book_id,operation,reference_id,base_hash,expected,content FROM recovery
            WHERE id=? AND revision=? AND length(CAST(content AS BLOB))<=?]],first,record.id,record.revision,Contract.MAX_CONTENT)
        if not row then return end
        local draft={id=record.id,revision=record.revision,book_id=row[1],operation=row[2],reference_id=row[3],
            base_hash=row[4],token=row[5]~='' and row[5] or false,content=row[6]}
        if valid_body(draft) then return draft end
    end)
end

function M:matches(record)
    if not valid_identity(record) then return false end
    return run(self,false,function(db)
        return query(db,'SELECT 1 FROM recovery WHERE id=? AND revision=?',first,record.id,record.revision)~=nil
    end)==true
end

function M:remove(record)
    if not valid_identity(record) or not self:exists() then return false end
    return run(self,true,function(db)
        query(db,'DELETE FROM recovery WHERE id=? AND revision=?',first,record.id,record.revision)
        return tonumber(db:rowexec('SELECT changes()'))==1
    end)==true
end

return M
