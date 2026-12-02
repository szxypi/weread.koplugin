-- Per-account imported Reader links. Does not change cloud shelf membership.
local Link=require('weread.lib.reader_link')
local Access=require('weread.lib.read_access')
local Search=require('weread.lib.shelf_search')
local Text=require('weread.lib.utf8_text')
local M={};M.__index=M
local ROWS=[[SELECT CASE WHEN length(CAST(payload AS BLOB))<=262144 THEN payload END,
    CAST(imported_at AS TEXT),book_id,reader_url FROM reader_links]]
local ORDER=' ORDER BY imported_at DESC,book_id'
local function close(value) if value then pcall(value.close,value) end end
local function run(self,task,writable,empty)
    local db
    if writable then db=self.library:open() else db=self.library:openRead() end
    if not db then
        local path=empty and self.library:databasePath()
        if path then
            local file,_,code=io.open(path,'rb')
            close(file)
            if code==2 then return empty end
        end
        return nil
    end
    local stmt
    local ok,result=pcall(function()
        if writable then
            db:exec([[CREATE TABLE IF NOT EXISTS reader_links (
                book_id TEXT PRIMARY KEY, reader_url TEXT NOT NULL UNIQUE,
                payload TEXT NOT NULL, imported_at INTEGER NOT NULL
            ) WITHOUT ROWID]])
        elseif not db:rowexec("SELECT 1 FROM sqlite_master WHERE type='table' AND name='reader_links'") then
            return empty
        end
        return task(function(sql) stmt=db:prepare(sql);return stmt end)
    end)
    close(stmt);close(db)
    return ok and result or nil
end
function M:new(library,codec) return setmetatable({library=library,codec=codec},self) end
function M:put(record,now)
    local ok,bounded=pcall(Link.record,record)
    now=now or os.time()
    if not ok or type(now)~='number' or now<0 or now>2^53 or now%1~=0 then return false end
    local encoded,payload=pcall(self.codec.json_encode,self.codec,bounded)
    if not encoded or type(payload)~='string' or #payload>256*1024 then return false end
    return run(self,function(prepare)
        prepare([[INSERT INTO reader_links (book_id,reader_url,payload,imported_at) VALUES (?,?,?,?)
            ON CONFLICT(book_id) DO UPDATE SET reader_url=excluded.reader_url,payload=excluded.payload,imported_at=excluded.imported_at]])
            :bind(bounded.metadata.bookId,bounded.reader_url,payload,now):step()
        return true
    end,true)==true
end
local function decode(self,row)
    if not row or type(row[1])~='string' or #row[1]>256*1024 then return nil end
    local ok,record=pcall(function() return Link.record(self.codec:json_decode(row[1])) end)
    if not ok or row[3]~=record.metadata.bookId or row[4]~=record.reader_url then return nil end
    record.imported_at=tonumber(row[2]) or 0
    return record
end
function M:find(url)
    url=Link.canonical(url)
    if not url then return nil end
    return run(self,function(prepare)
        return decode(self,prepare(ROWS..' WHERE reader_url=?'):bind(url):step())
    end)
end
function M:get(id)
    id=Access.book_id(id)
    if not id then return nil end
    return run(self,function(prepare)
        return decode(self,prepare(ROWS..' WHERE book_id=?'):bind(id):step())
    end)
end
local function projection(record)
    local metadata=record.metadata
    return {book_id=metadata.bookId,title=metadata.title,author=metadata.author}
end

local function valid_limit(limit)
    return type(limit)=='number' and limit>=1 and limit<=50 and limit%1==0
end

function M:list(offset,limit)
    offset,limit=offset or 0,limit or 20
    if type(offset)~='number' or offset<0 or offset>1e6 or offset%1~=0
        or not valid_limit(limit) then return nil end
    return run(self,function(prepare)
        local stmt=prepare(ROWS..ORDER..' LIMIT ? OFFSET ?'):bind(limit+1,offset)
        local result={books={},has_more=false}
        for i=1,limit+1 do
            local row=stmt:step()
            if not row then break end
            if i>limit then result.has_more=true;break end
            local record=decode(self,row)
            if record then
                local book=projection(record)
                book.reader_url,book.imported_at=record.reader_url,record.imported_at
                result.books[#result.books+1]=book
            end
        end
        return result
    end,false,{books={},has_more=false})
end

local function valid_cursor(after)
    return type(after)=='table' and type(after.book_id)=='string' and Access.book_id(after.book_id)==after.book_id
        and type(after.imported_at)=='string' and #after.imported_at<=16
        and after.imported_at:match('^%d+$') and (#after.imported_at<16 or after.imported_at<='9007199254740992')
end

function M:search(query,after,limit)
    if not Text.valid(query,1024) or not valid_limit(limit) or after~=nil and not valid_cursor(after) then return nil end
    local needle=Search.prepare(query)
    local terms,fold=Search.terms(needle),Search.cached_fold()
    return run(self,function(prepare)
        local stmt
        if after then
            stmt=prepare(ROWS..' WHERE imported_at<CAST(? AS INTEGER) OR (imported_at=CAST(? AS INTEGER) AND book_id>?)'..ORDER)
                :bind(after.imported_at,after.imported_at,after.book_id)
        else
            stmt=prepare(ROWS..ORDER)
        end
        local result,last={books={},has_more=false}
        while true do
            local row=stmt:step()
            if not row then break end
            local record=decode(self,row)
            local cursor=record and {imported_at=row[2],book_id=row[3]}
            if valid_cursor(cursor) and Search.matches(record.metadata,needle,terms,fold) then
                if #result.books==limit then
                    result.has_more,result.after=true,last
                    break
                end
                result.books[#result.books+1]=projection(record)
                last=cursor
            end
        end
        return result
    end,false,{books={},has_more=false})
end
function M:remove(id)
    id=Access.book_id(id)
    if not id then return false end
    return run(self,function(prepare) prepare('DELETE FROM reader_links WHERE book_id=?'):bind(id):step();return true end,true)==true
end
return M
