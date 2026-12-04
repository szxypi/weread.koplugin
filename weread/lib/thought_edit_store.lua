-- Account-local bounded drafts and one crash-safe write intent. SQLite FULL
-- commits precede dispatch; claim is atomic across processes. No credentials,
-- original snapshots, quotes or request bodies enter the intent record.
local Contract=require('weread.lib.thought_edit_contract')
local Crypto=require('weread.lib.crypto')
local M={MAX_DRAFTS=16,MAX_DRAFT_BYTES=2*1024*1024,MAX_RECORD_BYTES=8192};M.__index=M
local function nonce()
    local file=io.open('/dev/urandom','rb');if not file then return nil end
    local raw=file:read(16);file:close();if not raw or #raw~=16 then return nil end
    return (raw:gsub('.',function(c) return string.format('%02x',c:byte()) end))
end
local function token(v) return type(v)=='string' and #v==32 and v:match('^[a-f0-9]+$')~=nil end
local function integer(v) return type(v)=='number' and v>=0 and v%1==0 and v<2^53-1 end
M.valid_token,M.new_token=token,nonce
local function same_metadata(a,b)
    for k,v in pairs(a) do if b[k]~=v then return false end end
    for k,v in pairs(b) do if a[k]~=v then return false end end
    return true
end
local function statement(db,sql,...)
    local stmt=db:prepare(sql);local args={...};local ok,row=pcall(function() return stmt:bind(unpack(args)):step() end)
    stmt:close();if not ok then error('thought_store/statement',0) end;return row
end
function M:new(library,codec,options)
    options=options or {}
    assert(options.variant==nil or options.variant=='marks','invalid write journal')
    return setmetatable({library=library,codec=codec,nonce=options.nonce or nonce,contract=options.contract or Contract,
        marks=options.variant=='marks',
        draft_table=options.variant=='marks' and (options.highlights and 'highlight_drafts' or 'bookmark_drafts') or 'thought_drafts',
        state_table=options.variant=='marks' and 'mark_write_state' or 'thought_write_state'},self)
end
local function intent_drafts(self,operation)
    if not self.marks then return self.draft_table end
    if operation=='bookmark_create' or operation=='bookmark_delete' then return 'bookmark_drafts' end
    if operation=='create' or operation=='delete' or operation=='appearance' then return 'highlight_drafts' end
end
local function draft_operation(self,operation)
    if not self.marks then return operation=='create' or operation=='edit' or operation=='delete' end
    return intent_drafts(self,operation)==self.draft_table
end
function M.draft_key(book,operation,reference) return Crypto.sha256_hex(book..'\0'..operation..'\0'..reference) end
local function run(self,task,write,drafts)
    local account=self.library and self.library:accountKey();if not account then return nil,'account' end
    local opened,db=pcall(self.library.open,self.library);if not opened or not db then return nil,'storage' end
    local transaction=false
    local ok,value=pcall(function()
        db:exec('PRAGMA synchronous=FULL')
        db:exec([[CREATE TABLE IF NOT EXISTS ]]..self.state_table..[[ (
            id INTEGER PRIMARY KEY CHECK(id=1),revision INTEGER NOT NULL,payload TEXT NOT NULL
            CHECK(length(CAST(payload AS BLOB))<=8192))]])
        if drafts then db:exec([[CREATE TABLE IF NOT EXISTS ]]..self.draft_table..[[ (
            draft_key TEXT PRIMARY KEY,book_id TEXT NOT NULL,operation TEXT NOT NULL,reference_id TEXT NOT NULL,
            base_hash TEXT NOT NULL,content TEXT NOT NULL,token TEXT NOT NULL,serial INTEGER NOT NULL,
            CHECK(length(CAST(content AS BLOB))<=131072))]]) end
        if write then db:exec('BEGIN IMMEDIATE');transaction=true end
        if self.library:accountKey()~=account then error('thought_store/account',0) end
        local result=task(db,account)
        if transaction then db:exec('COMMIT');transaction=false end
        return result
    end)
    if transaction then pcall(db.exec,db,'ROLLBACK') end;pcall(db.close,db)
    if not ok then return nil,'storage' end
    return value
end
local function decode(self,row,account)
    if not row then return {schema=1,revision=0,phase='idle',account=account} end
    row[1]=tonumber(row[1]) -- KOReader SQLite returns integer columns as int64 cdata.
    if not integer(row[1]) or row[1]==0 or type(row[2])~='string' or #row[2]>M.MAX_RECORD_BYTES then error('thought_store/record',0) end
    local value=self.codec:json_decode(row[2])
    if type(value)~='table' or value.schema~=1 or value.account~=account or value.revision~=row[1]
        or value.phase~='idle' and value.phase~='prepared' and value.phase~='pending' then error('thought_store/record',0) end
    local allowed={schema=true,revision=true,phase=true,account=true}
    if value.phase~='idle' then
        allowed.id,allowed.epoch,allowed.metadata,allowed.draft_key,allowed.draft_token=true,true,true,true,true
        if not token(value.id) or not integer(value.epoch) or not self.contract.validate_metadata(value.metadata)
            or not (value.draft_key=='' and value.draft_token=='' or Contract.hash(value.draft_key) and token(value.draft_token)) then error('thought_store/record',0) end
    end
    for key in pairs(value) do if not allowed[key] then error('thought_store/record',0) end end
    return value
end
local function read(self,db,account)
    return decode(self,statement(db,'SELECT revision,payload FROM '..self.state_table..' WHERE id=1'),account)
end
local function save(self,db,previous,value)
    if previous.revision>=2^53-2 then error('thought_store/revision',0) end
    value.schema,value.account,value.revision=1,previous.account,previous.revision+1
    local raw=self.codec:json_encode(value)
    if type(raw)~='string' or #raw>M.MAX_RECORD_BYTES then error('thought_store/record',0) end
    statement(db,'INSERT INTO '..self.state_table..'(id,revision,payload) VALUES(1,?,?) ON CONFLICT(id) DO UPDATE SET revision=excluded.revision,payload=excluded.payload',value.revision,raw)
    local actual=read(self,db,previous.account)
    if actual.revision~=value.revision or actual.id~=value.id or actual.phase~=value.phase then error('thought_store/readback',0) end
    return actual
end
function M:read() return run(self,function(db,account) return read(self,db,account) end) end
function M.intent(record)
    if not record or not record.metadata then return nil end
    return {id=record.id,revision=record.revision,phase=record.phase,
        book_id=record.metadata.book_id,operation=record.metadata.operation}
end
function M.same_intent(record,expected)
    return record and record.metadata and expected and record.id==expected.id and record.revision==expected.revision
        and record.phase==expected.phase and record.metadata.book_id==expected.book_id and record.metadata.operation==expected.operation
end
local function matches(actual,record)
    return type(record)=='table' and actual.phase~='idle' and actual.account==record.account and actual.id==record.id
        and actual.epoch==record.epoch and same_metadata(actual.metadata,record.metadata)
        and actual.draft_key==record.draft_key and actual.draft_token==record.draft_token
end
function M:owns(record,phase)
    local value=self:peek();return value~=nil and matches(value,record) and (phase==nil or value.phase==phase)
end
local function require_draft(self,db,metadata,key,version)
    local name=intent_drafts(self,metadata.operation)
    if not name or key~=M.draft_key(metadata.book_id,metadata.operation,metadata.target_id) then
        error('thought_store/draft_changed',0)
    end
    local row=statement(db,'SELECT token FROM '..name..' WHERE draft_key=? AND book_id=? AND operation=? AND reference_id=?',
        key,metadata.book_id,metadata.operation,metadata.target_id)
    if not row or row[1]~=version then error('thought_store/draft_changed',0) end
end
function M:begin(metadata,scope,revision,draft)
    if not self.contract.validate_metadata(metadata) or not scope or not integer(scope.epoch) or not integer(revision) then return nil,'invalid' end
    local id=self.nonce();if not token(id) then return nil,'storage' end
    local value,reason=run(self,function(db,account)
        local previous=read(self,db,account)
        if previous.phase~='idle' or previous.revision~=revision then error('thought_store/replaced',0) end
        local copy={};for k,v in pairs(metadata) do copy[k]=v end
        local key,version='',''
        if draft then
            key,version=draft.draft_key,draft.token
            if not Contract.hash(key) or not token(version) then error('thought_store/draft',0) end
            require_draft(self,db,metadata,key,version)
        end
        return save(self,db,previous,{phase='prepared',id=id,epoch=scope.epoch,metadata=copy,draft_key=key,draft_token=version})
    end,true,draft~=nil and not self.marks)
    if not value then return nil,reason end
    local actual=self:peek()
    if actual and actual.revision==value.revision and actual.phase=='prepared' and matches(actual,value) then return actual end
    return nil,'storage'
end
function M:claim(record)
    local value=run(self,function(db,account)
        local previous=read(self,db,account)
        if previous.phase~='prepared' or previous.revision~=record.revision or not matches(previous,record) then error('thought_store/replaced',0) end
        -- Editing text can replace a draft while a worker verifies the cloud snapshot.
        if previous.draft_key~='' then
            require_draft(self,db,previous.metadata,previous.draft_key,previous.draft_token)
        end
        local changed={};for k,v in pairs(previous) do changed[k]=v end;changed.phase='pending'
        return save(self,db,previous,changed)
    end,true)
    return value and self:owns(value,'pending') and value or nil
end
function M:finish(record,phase,keep_draft)
    if phase~='prepared' and phase~='pending' then return false end
    return run(self,function(db,account)
        local previous=read(self,db,account)
        if previous.phase~=phase or not matches(previous,record) then error('thought_store/replaced',0) end
        save(self,db,previous,{phase='idle'})
        if phase=='pending' and not keep_draft and previous.draft_key~='' then
            local name=intent_drafts(self,previous.metadata.operation)
            if not name then error('thought_store/draft',0) end
            statement(db,'DELETE FROM '..name..' WHERE draft_key=? AND token=?',previous.draft_key,previous.draft_token)
        end
        return true
    end,true)==true
end
function M:save_draft(book,operation,reference,base_hash,content,expected,recovery)
    if not require('weread.lib.my_cloud_marks').display_id(book) or not draft_operation(self,operation)
        or not Contract.key(reference) or not Contract.hash(base_hash) or not Contract.valid_content(content)
        or expected~=nil and expected~=false and not token(expected)
        or recovery and (self.marks or operation=='delete' or type(recovery)~='table' or not token(recovery.id)
            or not integer(recovery.revision) or recovery.revision==0)
        then return nil,'invalid' end
    local version=self.nonce();if not token(version) then return nil,'storage' end
    local key=M.draft_key(book,operation,reference)
    return run(self,function(db,account)
        local count,bytes=db:rowexec('SELECT COUNT(*),COALESCE(SUM(length(CAST(content AS BLOB))),0) FROM '..self.draft_table)
        count,bytes=tonumber(count),tonumber(bytes)
        if count>M.MAX_DRAFTS or bytes>M.MAX_DRAFT_BYTES then error('thought_store/quota',0) end
        local previous=statement(db,'SELECT length(CAST(content AS BLOB)),token FROM '..self.draft_table..' WHERE draft_key=?',key)
        if expected~=nil and (expected==false and previous or expected~=false and (not previous or previous[2]~=expected)) then
            error('thought_store/draft_changed',0)
        end
        if previous and (self.marks or operation=='delete') then
            local intent=read(self,db,account)
            if intent.draft_key==key and intent.draft_token==previous[2] then error('thought_store/draft_pending',0) end
        end
        if count+(previous and 0 or 1)>M.MAX_DRAFTS or bytes-(previous and previous[1] or 0)+#content>M.MAX_DRAFT_BYTES then error('thought_store/quota',0) end
        local serial=tonumber(db:rowexec('SELECT COALESCE(MAX(serial),0)+1 FROM '..self.draft_table));if not integer(serial) then error('thought_store/serial',0) end
        statement(db,[[INSERT INTO ]]..self.draft_table..[[(draft_key,book_id,operation,reference_id,base_hash,content,token,serial) VALUES(?,?,?,?,?,?,?,?)
            ON CONFLICT(draft_key) DO UPDATE SET base_hash=excluded.base_hash,content=excluded.content,token=excluded.token,serial=excluded.serial]],key,book,operation,reference,base_hash,content,version,serial)
        if recovery then
            -- This receipt commits with the draft, even if the separate
            -- recovery database cannot be cleaned up immediately.
            db:exec('CREATE TABLE IF NOT EXISTS thought_recovery_saved (id TEXT PRIMARY KEY, revision INTEGER NOT NULL) WITHOUT ROWID')
            local saved=statement(db,'SELECT revision FROM thought_recovery_saved WHERE id=?',recovery.id)
            if saved and tonumber(saved[1])>=recovery.revision then error('thought_store/recovery_saved',0) end
            statement(db,[[INSERT INTO thought_recovery_saved(id,revision) VALUES(?,?)
                ON CONFLICT(id) DO UPDATE SET revision=excluded.revision]],recovery.id,recovery.revision)
        end
        return {draft_key=key,book_id=book,operation=operation,reference_id=reference,base_hash=base_hash,content=content,token=version,serial=serial}
    end,true,true)
end
local DRAFT_SELECT=[[SELECT draft_key,book_id,operation,reference_id,base_hash,
    CASE WHEN length(CAST(content AS BLOB))<=131072 THEN content ELSE NULL END,token,serial FROM ]]
local function decode_draft(self,row)
    local serial=tonumber(row[8])
    if not Contract.hash(row[1]) or not require('weread.lib.my_cloud_marks').display_id(row[2])
        or not draft_operation(self,row[3]) or not Contract.key(row[4]) or not Contract.hash(row[5])
        or row[1]~=M.draft_key(row[2],row[3],row[4]) or not Contract.valid_content(row[6])
        or not token(row[7]) or not integer(serial) then error('thought_store/draft',0) end
    return {draft_key=row[1],book_id=row[2],operation=row[3],reference_id=row[4],base_hash=row[5],
        content=row[6],token=row[7],serial=serial}
end
local function read_local(self,table_name,task,empty)
    local library=self.library
    local account=library and library:accountKey()
    if not account then return nil,'account' end
    if type(library.openRead)~='function' then
        if table_name==self.draft_table then return run(self,task,false,true) end
        return nil,'storage'
    end
    local opened,db=pcall(library.openRead,library)
    if not opened then return nil,'storage' end
    if not db then
        local checked,missing=pcall(function()
            local path=library:databasePath()
            if not path then return false end
            local attributes,_,code=require('libs/libkoreader-lfs').attributes(path)
            return not attributes and code==2
        end)
        if checked and missing and library:accountKey()==account then return empty end
        return nil,'storage'
    end
    local ok,value=pcall(function()
        if library:accountKey()~=account then error('thought_store/account',0) end
        local schema=statement(db,'SELECT type FROM sqlite_master WHERE name=? COLLATE NOCASE',table_name)
        if not schema then return empty end
        if schema[1]~='table' then error('thought_store/schema',0) end
        return task(db,account)
    end)
    pcall(db.close,db)
    if not ok then return nil,'storage' end
    return value
end
function M:recovery_receipts(records)
    return read_local(self,'thought_recovery_saved',function(db)
        local saved={}
        for _,record in ipairs(records) do
            local row=statement(db,'SELECT revision FROM thought_recovery_saved WHERE id=?',record.id)
            if row then saved[record.id]=tonumber(row[1]) end
        end
        return saved
    end,{})
end
function M:peek()
    local key=self.library and self.library:accountKey()
    return read_local(self,self.state_table,function(db,account) return read(self,db,account) end,
        {schema=1,revision=0,phase='idle',account=key})
end
local function list_drafts(self,project,book,selections)
    return read_local(self,self.draft_table,function(db)
        local filter=book and ' WHERE book_id=?' or ''
        if selections then filter=filter.." AND operation='create' AND reference_id LIKE 'selection:%'" end
        local stmt=db:prepare(DRAFT_SELECT..self.draft_table..filter..' ORDER BY serial DESC LIMIT ?')
        local values={};local ok=pcall(function()
            if book then stmt:bind(book,M.MAX_DRAFTS+1) else stmt:bind(M.MAX_DRAFTS+1) end
            local row,count=stmt:step(),0
            while row do
                if count>=M.MAX_DRAFTS then error('thought_store/draft',0) end
                count=count+1
                local draft=decode_draft(self,row)
                if project then draft=project(draft) end
                if draft then values[#values+1]=draft end
                row=stmt:step()
            end
        end);stmt:close();if not ok then error('thought_store/draft',0) end
        return values
    end,{})
end
function M:drafts(book)
    if book and not require('weread.lib.my_cloud_marks').display_id(book) then return {} end
    return list_drafts(self,nil,book)
end
function M:draft_previews(include)
    local Protocol=require('weread.lib.protocol')
    return list_drafts(self,function(draft)
        if include and not include(draft) then return end
        return {draft_key=draft.draft_key,book_id=draft.book_id,token=draft.token,operation=draft.operation,
            preview=Protocol.utf8_substr(draft.content,60):gsub('[%z%c]',' ')}
    end)
end
function M:selection_previews(book)
    if not require('weread.lib.my_cloud_marks').display_id(book) then return {} end
    local Protocol=require('weread.lib.protocol')
    return list_drafts(self,function(draft)
        return {draft_key=draft.draft_key,token=draft.token,reference_id=draft.reference_id,base_hash=draft.base_hash,
            preview=Protocol.utf8_substr(draft.content,60):gsub('[%z%c]',' ')}
    end,book,true)
end
function M:draft(key)
    if not Contract.hash(key) then return nil end
    return read_local(self,self.draft_table,function(db)
        local stmt=db:prepare(DRAFT_SELECT..self.draft_table..' WHERE draft_key=? LIMIT 2')
        local ok,value=pcall(function()
            local row=stmt:bind(key):step()
            if not row then return nil end
            if row[1]~=key or stmt:step() then error('thought_store/draft_identity',0) end
            return decode_draft(self,row)
        end)
        stmt:close()
        if not ok then error('thought_store/draft',0) end
        return value
    end)
end
-- Recheck a displayed thought at publication without loading the text into the UI thread.
function M:matches_text_draft(draft)
    if self.marks or type(draft)~='table' or not Contract.hash(draft.draft_key) or not token(draft.token)
        or (draft.operation~='edit' and draft.operation~='create') then return false end
    return read_local(self,self.draft_table,function(db)
        return statement(db,'SELECT 1 FROM thought_drafts WHERE draft_key=? AND token=? AND operation=? AND book_id=?',
            draft.draft_key,draft.token,draft.operation,draft.book_id)~=nil
    end,false)==true
end
function M:delete_draft(draft)
    if type(draft)~='table' or not Contract.hash(draft.draft_key) or not token(draft.token) then return false end
    return run(self,function(db,account)
        local old=statement(db,'SELECT token,operation FROM '..self.draft_table..' WHERE draft_key=?',draft.draft_key)
        if not old or old[1]~=draft.token then return false end
        if self.marks or old[2]=='delete' then
            local record=read(self,db,account)
            if record.draft_key==draft.draft_key and record.draft_token==draft.token then return false end
        end
        statement(db,'DELETE FROM '..self.draft_table..' WHERE draft_key=? AND token=?',draft.draft_key,draft.token);return true
    end,true)==true
end
return M
