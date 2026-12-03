-- Local reminders only: never a grant to send a cloud position.
local P=require('weread.lib.native_position_protocol')
local Contract=require('weread.lib.native_position_contract')
local Crypto=require('weread.lib.crypto')
local M={MAX_RECORDS=256}
local function pointer(value)
    return type(value)=='string' and #value>0 and #value<=4096 and not value:find('[%z%c]')
end
local function current(library,settings,scope,guard)
    if type(library)~='table' or type(library.accountKey)~='function' or type(settings)~='table'
        or type(settings.auth_scope_matches)~='function' or type(scope)~='table' or type(guard)~='function' then return false end
    local ok,value=pcall(function()
        return guard()==true and settings:auth_scope_matches(scope)==true
            and library:accountKey()==Contract.account_key(scope.vid)
    end)
    return ok and value==true
end
local function valid_entry(entry,scope)
    return type(scope)=='table' and require('weread.lib.native_direct_cache').valid_entry(entry,entry and entry.book_id,scope.vid)
        and type(entry.file_id)=='string' and #entry.file_id==64 and entry.file_id:match('^[a-f0-9]+$')~=nil
end
local function query(db,sql,...)
    local stmt=db:prepare(sql);local args={...}
    local ok,result=pcall(function()
        if #args>0 then stmt:bind(unpack(args)) end
        local rows={};while true do local row=stmt:step();if not row then break end;rows[#rows+1]=row end
        return rows
    end)
    stmt:close();if not ok then error('native_direct_pending/query',0) end;return result
end
local function schema(db,name)
    local rows=query(db,'SELECT type FROM sqlite_master WHERE name=?',name or 'native_direct_offline_pending')
    return #rows==0 and 'missing' or #rows==1 and rows[1][1]=='table' and 'present' or 'invalid'
end
local display_table='native_direct_offline_display'
local function percentage(value)
    return type(value)=='number' and value>=0 and value<=100
end

local display_query=[[SELECT d.book_id,d.percent FROM native_direct_offline_display d
    JOIN native_direct_offline_pending p ON p.book_id=d.book_id AND p.file_id=d.file_id AND p.xpointer=d.xpointer]]
local display_limit=' LIMIT '..(M.MAX_RECORDS+1)
-- Typical viewports need a few IDs. A whole-shelf sort can use one capped scan.
local DISPLAY_LOOKUP_LIMIT=32

-- An exact join keeps removed or replaced reminders from leaving stale estimates.
function M.display_estimates(db,ids)
    if type(ids)~='table' or #ids==0 then return {} end
    local ok,value=pcall(function()
        if schema(db,display_table)~='present' then return {} end
        local rows
        if #ids<=DISPLAY_LOOKUP_LIMIT then
            local placeholders=string.rep('?,',#ids-1)..'?'
            rows=query(db,display_query..' WHERE d.book_id IN ('..placeholders..')'..display_limit,unpack(ids))
        else
            rows=query(db,display_query..display_limit)
        end
        if #rows==0 or #rows>M.MAX_RECORDS then return {} end
        local wanted={};for _,id in ipairs(ids) do wanted[id]=true end
        local result={}
        for _,row in ipairs(rows) do
            local estimate=tonumber(row[2])
            if wanted[row[1]] and percentage(estimate) then result[row[1]]=estimate end
        end
        return result
    end)
    return ok and value or {}
end

local resume_fields='p.book_id,p.chapter_uid,p.version,p.file_id,p.source_sha256,p.cache_key,p.copy,p.xpointer'
local pending_rows=' FROM native_direct_offline_pending p'

local function hash(value)
    return type(value)=='string' and #value==64 and value:match('^[a-f0-9]+$')~=nil
end

local function has_render_column(db)
    for _,column in ipairs(query(db,'PRAGMA table_info(native_direct_offline_pending)')) do
        if column[2]=='render_sha256' then return true end
    end
    return false
end

local function select_resume(has_render)
    return 'SELECT '..resume_fields..(has_render and ',p.render_sha256' or ',NULL')
end

local function resume_record(row,max_copy)
    local book,uid,version,copy=row[1],row[2],tonumber(row[3]),tonumber(row[7])
    if type(book)~='string' or P.id(book)~=book or type(uid)~='string' or P.id(uid)~=uid
        or not P.integer(version,0,2147483647) or not hash(row[4]) or not hash(row[5]) or not hash(row[6])
        or not P.integer(copy,0,max_copy) or not pointer(row[8]) or row[9]~=nil and not hash(row[9]) then return end
    return {book_id=book,chapter_uid=uid,version=version,file_id=row[4],source_sha256=row[5],
        key=row[6],copy=copy,xpointer=row[8],render_sha256=row[9]}
end

local function resume_stamp(account,record)
    local fields={'native-direct-offline-reminder',account,record.book_id,record.chapter_uid,record.version,
        record.file_id,record.source_sha256,record.key,record.copy,record.xpointer}
    if record.render_sha256 then fields[#fields+1]=record.render_sha256 end
    return Crypto.sha256_hex(table.concat(fields,'\0'))
end

-- Project display coordinates and an opaque binding to the exact reminder.
function M.saved_positions(db,account)
    local pending=schema(db)
    if pending=='missing' then return {} end
    assert(pending=='present','native_direct_pending/schema')
    local select=select_resume(has_render_column(db))
    local estimates=schema(db,display_table)
    local invalid=estimates=='invalid'
    local rows
    if estimates=='present' then
        local ok,joined=pcall(query,db,select..',d.percent'..pending_rows
            ..' LEFT JOIN native_direct_offline_display d ON d.book_id=p.book_id AND d.file_id=p.file_id AND d.xpointer=p.xpointer'
            ..display_limit)
        if ok and #joined<=M.MAX_RECORDS then rows=joined else invalid=true end
    end
    rows=rows or query(db,select..pending_rows..display_limit)
    assert(#rows<=M.MAX_RECORDS,'native_direct_pending/overflow')
    local result={}
    local max_copy=require('weread.lib.native_direct_cache').MAX_COPIES-1
    for _,row in ipairs(rows) do
        local record=resume_record(row,max_copy)
        if record then
            local estimate=tonumber(row[10])
            result[#result+1]={book_id=record.book_id,chapter_uid=record.chapter_uid,
                percent=percentage(estimate) and estimate or nil,
                resume_stamp=account and resume_stamp(account,record) or nil}
        else invalid=true end
    end
    return result,invalid
end

local function saved_row(row)
    return type(row)=='table' and row.kind=='reminder' and type(row.book_id)=='string' and P.id(row.book_id)==row.book_id
        and type(row.chapter_uid)=='string' and P.id(row.chapter_uid)==row.chapter_uid and hash(row.resume_stamp)
end

local function find_saved(db,account,row)
    local rows=query(db,select_resume(has_render_column(db))..pending_rows..' WHERE p.book_id=? AND p.chapter_uid=?'..display_limit,
        row.book_id,row.chapter_uid)
    if #rows>M.MAX_RECORDS then return end
    local max_copy=require('weread.lib.native_direct_cache').MAX_COPIES-1
    for _,raw in ipairs(rows) do
        local record=resume_record(raw,max_copy)
        if record and resume_stamp(account,record)==row.resume_stamp then return record end
    end
end

function M.resume_position(library,settings,scope,row,guard)
    if not saved_row(row) or not current(library,settings,scope,guard) then return end
    local opened,db=pcall(library.openRead,library);if not opened or not db then return end
    local ok,result=pcall(function()
        db:exec('PRAGMA busy_timeout=200')
        if schema(db)~='present' then return end
        local record=find_saved(db,Contract.account_key(scope.vid),row)
        if record and current(library,settings,scope,guard) then return record end
    end)
    pcall(db.close,db)
    if ok then return result end
end

local function save_display(db,entry,xpointer,estimate)
    if percentage(estimate) then
        db:exec([[CREATE TABLE IF NOT EXISTS native_direct_offline_display (
            book_id TEXT PRIMARY KEY NOT NULL,file_id TEXT NOT NULL,xpointer TEXT NOT NULL,percent REAL NOT NULL)]])
        query(db,[[INSERT INTO native_direct_offline_display(book_id,file_id,xpointer,percent) VALUES(?,?,?,?)
            ON CONFLICT(book_id) DO UPDATE SET file_id=excluded.file_id,xpointer=excluded.xpointer,percent=excluded.percent]],
            entry.book_id,entry.file_id,xpointer,estimate)
    elseif schema(db,display_table)=='present' then
        query(db,'DELETE FROM native_direct_offline_display WHERE book_id=?',entry.book_id)
    end
end
local function read_row(db,entry,has_render,copy)
    if has_render==nil then has_render=has_render_column(db) end
    local rows=query(db,select_resume(has_render)..pending_rows..' WHERE p.file_id=?',entry.file_id)
    if #rows==0 then return nil end
    assert(#rows==1)
    local record=resume_record(rows[1],require('weread.lib.native_direct_cache').MAX_COPIES-1)
    if record and record.book_id==entry.book_id and record.chapter_uid==entry.chapter_uid and record.version==entry.book_version
        and record.source_sha256==entry.source_sha256 and record.key==entry.key and record.copy==(copy or entry.copy) then return record end
end
local function same_record(a,b)
    if type(a)~='table' or type(b)~='table' then return false end
    for _,field in ipairs({'file_id','book_id','chapter_uid','version','source_sha256','key','copy','xpointer','render_sha256'}) do
        if a[field]~=b[field] then return false end
    end
    return true
end
function M.read(library,settings,scope,entry,guard)
    if not valid_entry(entry,scope) or not current(library,settings,scope,guard)
        or type(library.openRead)~='function' then return nil end
    local opened,db=pcall(library.openRead,library);if not opened or not db then return nil end
    local ok,result=pcall(function()
        db:exec('PRAGMA busy_timeout=200')
        if schema(db)~='present' then return nil end
        local value=read_row(db,entry)
        if not current(library,settings,scope,guard) then return nil end
        return value
    end)
    pcall(db.close,db);return ok and result or nil
end

-- The caller has opened a verified, identically rendered replacement. Change
-- only the copy binding of the exact reminder it observed before opening.
function M.rebind_copy(library,settings,scope,from,to,expected,guard)
    if not valid_entry(from,scope) or not valid_entry(to,scope) or from.copy==to.copy
        or from.file_id~=to.file_id or from.book_id~=to.book_id or from.chapter_uid~=to.chapter_uid
        or from.book_version~=to.book_version or from.key~=to.key or from.source_sha256~=to.source_sha256
        or not current(library,settings,scope,guard) or type(library.open)~='function' then return nil end
    local opened,db=pcall(library.open,library)
    if not opened or not db then return nil end
    local transaction=false
    local ok,result=pcall(function()
        db:exec('PRAGMA busy_timeout=0');db:exec('PRAGMA synchronous=FULL')
        db:exec('BEGIN IMMEDIATE');transaction=true
        assert(current(library,settings,scope,guard) and same_record(read_row(db,from),expected))
        query(db,'UPDATE native_direct_offline_pending SET copy=? WHERE file_id=?',to.copy,to.file_id)
        local rebound=read_row(db,to)
        assert(rebound and rebound.xpointer==expected.xpointer and current(library,settings,scope,guard))
        db:exec('COMMIT');transaction=false
        return rebound
    end)
    if transaction then pcall(db.exec,db,'ROLLBACK') end
    pcall(db.close,db)
    return ok and result or nil
end
-- Decorate saved-chapter candidates only after reopening each matching file.
-- The hint carries no location and grants no sync authority.
function M.mark(library,settings,scope,book,entries,guard)
    local Cache=require('weread.lib.native_direct_cache')
    if type(book)~='string' or P.id(book)~=book or type(entries)~='table' or #entries>Cache.MAX_ENTRIES
        or not current(library,settings,scope,guard) or type(library.openRead)~='function' then return false end
    local opened,db=pcall(library.openRead,library);if not opened or not db then return false end
    local ok,result=pcall(function()
        db:exec('PRAGMA busy_timeout=200')
        if schema(db)~='present' then return {} end
        local rows=query(db,[[SELECT file_id,chapter_uid,version,source_sha256,cache_key,copy,xpointer
            FROM native_direct_offline_pending WHERE book_id=? LIMIT 257]],book)
        assert(#rows<=M.MAX_RECORDS)
        local candidates={}
        for _,row in ipairs(rows) do
            if type(row[5])=='string' and #row[5]==64 and row[5]:match('^[a-f0-9]+$')
                and P.integer(tonumber(row[6]),0,Cache.MAX_COPIES-1) and pointer(row[7]) then
                candidates[row[5]..':'..tostring(tonumber(row[6]))]=row
            end
        end
        local matches={}
        for index,entry in ipairs(entries) do
            assert(Cache.valid_entry(entry,book,scope.vid) and current(library,settings,scope,guard))
            local row=candidates[entry.key..':'..tostring(entry.copy)]
            if row and row[2]==entry.chapter_uid and tonumber(row[3])==entry.book_version
                and row[4]==entry.source_sha256 then
                local file=Cache.open(settings,scope.vid,book,entry,guard)
                if file and file.file_id==row[1] then matches[index]=true end
            end
        end
        assert(current(library,settings,scope,guard))
        return matches
    end)
    pcall(db.close,db)
    if not ok then return false end
    for index in pairs(result) do entries[index].pending_offline=true end
    return true
end
-- expected=nil means the caller observed no prior reminder. An existing row
-- may only be replaced if it still matches the caller's full snapshot.
-- An equivalent copy can advance that snapshot only with the same rendered
-- digest and a new anchor. Update the copy and anchor in one transaction.
function M.save(library,settings,scope,entry,xpointer,guard,expected,estimate,busy_timeout,render_sha256)
    if not valid_entry(entry,scope) or not pointer(xpointer) or not current(library,settings,scope,guard)
        or render_sha256~=nil and not hash(render_sha256)
        or type(library.open)~='function' then return false end
    local previous_copy=type(expected)=='table' and expected.copy or entry.copy
    if previous_copy~=entry.copy and (not render_sha256 or expected.render_sha256~=render_sha256
        or expected.xpointer==xpointer) then return false end
    local opened,db=pcall(library.open,library);if not opened or not db then return false end
    local transaction=false
    local ok=pcall(function()
        db:exec(busy_timeout==0 and 'PRAGMA busy_timeout=0' or 'PRAGMA busy_timeout=200')
        db:exec('PRAGMA synchronous=FULL')
        db:exec([[CREATE TABLE IF NOT EXISTS native_direct_offline_pending (
            file_id TEXT PRIMARY KEY NOT NULL,book_id TEXT NOT NULL,chapter_uid TEXT NOT NULL,version INTEGER NOT NULL,
            source_sha256 TEXT NOT NULL,cache_key TEXT NOT NULL,copy INTEGER NOT NULL,xpointer TEXT NOT NULL)]])
        assert(schema(db)=='present');db:exec('BEGIN IMMEDIATE');transaction=true
        assert(current(library,settings,scope,guard))
        local has_render=has_render_column(db)
        if render_sha256 and not has_render then
            db:exec('ALTER TABLE native_direct_offline_pending ADD COLUMN render_sha256 TEXT')
            has_render=true
        end
        local existing=query(db,'SELECT file_id FROM native_direct_offline_pending WHERE file_id=?',entry.file_id)
        local count=query(db,'SELECT COUNT(*) FROM native_direct_offline_pending')
        assert(#existing<=1 and #count==1 and P.integer(tonumber(count[1][1]),0,M.MAX_RECORDS))
        assert(#existing==1 or tonumber(count[1][1])<M.MAX_RECORDS)
        local previous=#existing==1 and read_row(db,entry,has_render,previous_copy) or nil
        assert(#existing==0 and expected==nil or #existing==1 and same_record(previous,expected),
            'existing reminder changed')
        query(db,[[INSERT INTO native_direct_offline_pending(file_id,book_id,chapter_uid,version,source_sha256,cache_key,copy,xpointer)
            VALUES(?,?,?,?,?,?,?,?) ON CONFLICT(file_id) DO UPDATE SET copy=excluded.copy,xpointer=excluded.xpointer]],
            entry.file_id,entry.book_id,entry.chapter_uid,entry.book_version,entry.source_sha256,entry.key,entry.copy,xpointer)
        if render_sha256 then
            query(db,'UPDATE native_direct_offline_pending SET render_sha256=? WHERE file_id=?',render_sha256,entry.file_id)
        elseif has_render then
            query(db,'UPDATE native_direct_offline_pending SET render_sha256=NULL WHERE file_id=?',entry.file_id)
        end
        local saved=read_row(db,entry,has_render)
        assert(saved and saved.xpointer==xpointer and saved.render_sha256==render_sha256)
        -- A damaged display table cannot invalidate the offline page reminder.
        pcall(save_display,db,entry,xpointer,estimate)
        assert(current(library,settings,scope,guard));db:exec('COMMIT');transaction=false
    end)
    if transaction then pcall(db.exec,db,'ROLLBACK') end
    pcall(db.close,db);return ok
end
local function remove_record(library,settings,scope,guard,resolve,immediate)
    if not current(library,settings,scope,guard) or type(library.open)~='function' then return false end
    local opened,db=pcall(library.open,library);if not opened or not db then return false end
    local transaction=false
    local ok=pcall(function()
        db:exec(immediate and 'PRAGMA busy_timeout=0' or 'PRAGMA busy_timeout=200');db:exec('PRAGMA synchronous=FULL')
        assert(schema(db)=='present');db:exec('BEGIN IMMEDIATE');transaction=true
        assert(current(library,settings,scope,guard))
        local record=assert(resolve(db))
        query(db,'DELETE FROM native_direct_offline_pending WHERE file_id=? AND xpointer=?',record.file_id,record.xpointer)
        if schema(db,display_table)=='present' then
            pcall(query,db,'DELETE FROM native_direct_offline_display WHERE book_id=? AND file_id=?',record.book_id,record.file_id)
        end
        assert(#query(db,'SELECT file_id FROM native_direct_offline_pending WHERE file_id=?',record.file_id)==0
            and current(library,settings,scope,guard))
        db:exec('COMMIT');transaction=false
    end)
    if transaction then pcall(db.exec,db,'ROLLBACK') end
    pcall(db.close,db);return ok
end

function M.remove(library,settings,scope,entry,record,guard)
    if not valid_entry(entry,scope) then return false end
    return remove_record(library,settings,scope,guard,function(db)
        local actual=read_row(db,entry)
        if same_record(actual,record) then return actual end
    end)
end

-- The list can dismiss a reminder without reopening its EPUB. Existing cache
-- directories must still be locked against concurrent changes to this book.
function M.remove_saved_position(library,settings,scope,row,guard)
    if not saved_row(row) or not current(library,settings,scope,guard) then return false end
    local cache=require('weread.lib.native_direct_cache')
    local acquired,lease,reason=pcall(cache.acquire,settings,scope.vid,row.book_id)
    if not acquired or not lease and reason~='absent' then return false end
    local function owns()
        if not guard() then return false end
        if lease then return lease:owns() end
        -- Do not recreate missing book directories for a database-only action.
        return cache.book_directory(settings,scope.vid,row.book_id)==nil
    end
    local removed=remove_record(library,settings,scope,owns,function(db)
        return find_saved(db,Contract.account_key(scope.vid),row)
    end,true)
    if lease then lease:release() end
    return removed
end
return M
