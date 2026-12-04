-- A bounded per-book dispatch journal. Persist before a possible write and
-- retain uncertainty across process loss; receipts cannot clear newer work.
local Crypto = require('weread.lib.crypto')
local Readback = require('weread.lib.progress_readback')
local OfflineIntent = require('weread.lib.offline_position_intent')
local M = {}; M.__index = M
local function nonce()
    local file = io.open('/dev/urandom','rb')
    if not file then return end
    local bytes = file:read(16); file:close()
    if not bytes or #bytes ~= 16 then return end
    return (bytes:gsub('.',function(char) return string.format('%02x',char:byte()) end))
end
local function copy(value)
    if type(value) ~= 'table' then return value end
    local out={}; for key,item in pairs(value) do out[key]=copy(item) end; return out
end
local function same(a,b)
    if type(a)~=type(b) then return false end
    if type(a)~='table' then return a==b end
    for key,value in pairs(a) do if not same(value,b[key]) then return false end end
    for key in pairs(b) do if a[key]==nil then return false end end
    return true
end
local function blocked(record,account)
    return record~=nil and record~=false and (type(record)~='table' or record.account==nil or record.account==account)
end
local function matches(record,receipt)
    return type(record)=='table' and record.id==receipt.id and record.account==receipt.account and record.epoch==receipt.epoch
end
function M:new(options)
    return setmetatable({settings=assert(options.settings),now=options.now or os.time,nonce=options.nonce or nonce},self)
end
function M:_account()
    local account=self.settings:get('account',{})
    local vid=type(account)=='table' and account.user_vid
    if vid==nil or tostring(vid)=='' then return end
    local scope
    if self.settings.get_auth_scope then
        scope=self.settings:get_auth_scope()
        if not scope or not self.settings:auth_scope_matches(scope) then return end
    end
    return Crypto.sha256_hex('weread-library:'..tostring(vid)):sub(1,20),scope and scope.epoch
end
function M:_book(book_id)
    local book=self.settings.get_book and self.settings:get_book(book_id) or self.settings:get('books',{})[book_id]
    return type(book)=='table' and book or {}
end
function M:_record(book_id)
    return self:_book(book_id).source_dispatch
end
function M:pending(book_id)
    local record=self:_record(tostring(book_id))
    if record==nil or record==false then return false end
    return blocked(record,self:_account())
end
function M:_save(book_id,record,account,epoch,expected,drop_unsent)
    local function compare(book)
        local live_account,live_epoch=self:_account()
        return live_account==account and live_epoch==epoch and expected(book.source_dispatch,book)
    end
    if self.settings.patch_reading_state then
        local patch={source_dispatch=record and copy(record) or false}
        if drop_unsent then patch.unsent_local_position=false end
        return self.settings:patch_reading_state(book_id,patch,true,compare)==true
    end
    local books=self.settings:get('books',{})
    local book=books[book_id] or {book_id=book_id}
    if not compare(book) then return false end
    book.source_dispatch=record and copy(record) or nil; books[book_id]=book
    if drop_unsent then book.unsent_local_position=nil end
    self.settings:set('books',books); self.settings:flush()
    return true
end
function M:owns(receipt)
    local account,epoch=self:_account()
    if type(receipt)~='table' or receipt.account~=account or receipt.epoch~=epoch then return false end
    return matches(self:_record(receipt.book_id),receipt)
end
function M:begin(book_id,position,source,kind)
    book_id=tostring(book_id)
    local target=Readback.expected(book_id,position)
    local account,epoch=self:_account()
    local saved=self:_book(book_id)
    local imported_txt=book_id:sub(1,3)=='CB_' and type(source)=='table' and source.basis=='raw_txt_utf16'
    if not target or not account or blocked(saved.source_dispatch,account) or type(source)~='table'
        or source.book_id~=book_id or source.basis~='filtered_xhtml_utf16' and not imported_txt or source.upload_verified~=false
        or source.chapter_uid~=target.chapter_uid or source.chapter_offset~=target.chapter_offset
        or kind~='position' and kind~='time' then return nil end
    if OfflineIntent.supports_book(book_id) and OfflineIntent.cancelled(saved,book_id,position,source) then return nil end
    local id=self.nonce()
    if type(id)~='string' or #id~=32 or not id:match('^[0-9a-f]+$') then return nil end
    local origin={}
    for _i,key in ipairs({'book_id','chapter_uid','chapter_offset','file_id','book_version','raw_sha256','render_path','basis','upload_verified'}) do
        if type(source[key])~='string' and type(source[key])~='number' and type(source[key])~='boolean' then return nil end
        origin[key]=source[key]
    end
    local receipt={book_id=book_id,id=id,account=account,epoch=epoch}
    local record={schema=1,id=id,account=account,epoch=epoch,book_id=book_id,position=target,source_position=origin,kind=kind,started_at=self.now()}
    local ok,written=pcall(self._save,self,book_id,record,account,epoch,function(current,state)
        return not blocked(current,account)
            and OfflineIntent.same(saved.unsent_local_position,state.unsent_local_position)
            and OfflineIntent.same(saved.cancelled_local_position,state.cancelled_local_position)
    end,saved.unsent_local_position~=nil)
    return ok and written and self:owns(receipt) and receipt or nil
end
function M:finish(receipt,outcome)
    if not self:owns(receipt) then return false end
    if type(outcome)=='table' and (outcome.acknowledged==true and outcome.position_confirmed==true
        or outcome.enter_attempted==false and outcome.report_attempted==false) then
        local ok,changed=pcall(self._save,self,receipt.book_id,nil,receipt.account,receipt.epoch,
            function(current) return matches(current,receipt) end)
        return ok and changed==true
    end
    return true
end
-- Call only after an exact read-only comparison or an explicit sync choice.
function M:resolve(book_id)
    book_id=tostring(book_id)
    local record=self:_record(book_id)
    local account,epoch=self:_account()
    if not account or not record or type(record)=='table' and record.account~=nil and record.account~=account then return false end
    local ok,changed=pcall(self._save,self,book_id,nil,account,epoch,function(current) return same(current,record) end)
    return ok and changed==true
end
return M
