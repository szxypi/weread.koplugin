-- Local resume plans for E-Ink chapter ranges and standard EPUB downloads.
-- A new process verifies the current catalog before offering confirmation.
local Contract=require('weread.lib.native_position_contract')
local Protocol=require('weread.lib.native_position_protocol')
local Access=require('weread.lib.read_access')
local M={}
M.__index=M
local PREFIX={eink='eink_batch_v1:',standard='standard_full_v1:',selected='standard_selected_v1:'}
local MAX_SELECTION_BYTES=20000*21
local MAX_DOWNLOADABLE_BYTES=20000

local function hex(value,length)
    return type(value)=='string' and #value==length and value:match('^[a-f0-9]+$')~=nil
end

local function key(kind,id,slot)
    if not PREFIX[kind] or type(id)~='string' then return end
    local valid=kind=='eink' and Protocol.id(id) or kind~='eink' and Access.display_book_id(id)
    if valid==id and (slot==nil or kind~='eink' and hex(slot,64)) then
        return PREFIX[kind]..id..(slot and ':'..slot or '')
    end
end

local fields={schema=true,account=true,book_id=true,version=true,digest=true,count=true,first=true,last=true,revision=true}
local function valid(record,id,account,kind)
    if type(record)~='table' or record.schema~=1 or record.book_id~=id or record.account~=account
        or not hex(record.revision,32) or not hex(record.digest,64)
        or not Protocol.integer(record.version,0,2147483647) or not Protocol.integer(record.count,1,20000)
        or not Protocol.integer(record.first,1,record.count)
        or not Protocol.integer(record.last,record.first,record.count) then return false end
    if record.downloadable~=nil and (kind~='eink' or type(record.downloadable)~='string'
        or #record.downloadable~=record.last-record.first+1 or record.downloadable:find('[^01]')
        or not record.downloadable:find('1',1,true)) then return false end
    for field in pairs(record) do
        if not fields[field] and (kind~='selected' or field~='selection')
            and (kind~='selected' or field~='catalog_digest' or not record.slot or not hex(record.catalog_digest,64))
            and (kind=='eink' or field~='slot' or not hex(record.slot,64))
            and (kind~='selected' or field~='chapter_label' or type(record.chapter_label)~='string'
                or #record.chapter_label>256 or record.chapter_label:find('[%z%c]'))
            and (kind=='eink' or field~='saved_only' or record.saved_only~=true)
            and (kind~='eink' or field~='downloadable')
            and (kind=='eink' or field~='completed' or record.completed~=true or record.saved_only) then return false end
    end
    if kind=='selected' then
        if type(record.selection)~='string' or #record.selection>MAX_SELECTION_BYTES
            or record.selection:find('[^%d,]') or record.selection:find(',,',1,true)
            or record.selection:sub(1,1)==',' or record.selection:sub(-1)==',' then return false end
        local count,seen=0,{}
        for uid in record.selection:gmatch('%d+') do
            if Access.book_id(uid)~=uid or seen[uid] then return false end
            seen[uid]=true
            count=count+1
        end
        return count==record.count
    end
    return true
end

local function revision()
    local file=io.open('/dev/urandom','rb')
    if not file then return end
    local bytes=file:read(16)
    if not file:close() or not bytes or #bytes~=16 then return end
    return (bytes:gsub('.',function(char) return string.format('%02x',char:byte()) end))
end

function M:new(library,scope,kind)
    kind=kind or 'eink'
    return setmetatable({library=library,account=Contract.account_key(scope.vid),kind=kind},self)
end

function M:_current(guard)
    local ok,result=pcall(function()
        return self.account and guard()==true and self.library:accountKey()==self.account
    end)
    return ok and result==true
end

function M:verified(record,id)
    return key(self.kind,id)~=nil and self.account~=nil and valid(record,id,self.account,self.kind)
        and (self.kind=='eink' or record.first==1 and record.last==record.count)
end

function M:read(id,guard,slot)
    local name=key(self.kind,id,slot)
    if not name or not self:_current(guard) or type(self.library.getProfileState)~='function' then return end
    local ok,value=pcall(self.library.getProfileState,self.library,name)
    if ok and self:verified(value,id) and value.slot==slot and self:_current(guard) then return value end
end

function M:list(guard,book_id,include_completed)
    if not self:_current(guard) or type(self.library.openRead)~='function' then return end
    local prefix=book_id and key(self.kind,book_id) or PREFIX[self.kind]
    if not prefix then return end
    local opened,db=pcall(self.library.openRead,self.library)
    if not opened or not db then return end
    local statement
    local ok,records,completed=pcall(function()
        local json=require('json')
        statement=db:prepare([[SELECT name,CASE WHEN length(CAST(payload AS BLOB))<=? THEN payload END
            FROM profile_state WHERE name GLOB ? ORDER BY name]])
        local maximum=self.kind=='selected' and MAX_SELECTION_BYTES or self.kind=='eink' and MAX_DOWNLOADABLE_BYTES or 0
        statement:bind(maximum+1024,prefix..'*')
        local result,finished={},{}
        while true do
            local row=statement:step()
            if not row then break end
            if type(row[2])=='string' then
                local decoded,record=pcall(json.decode,row[2])
                local id=decoded and type(record)=='table' and record.book_id
                if id and (not book_id or id==book_id) and self:verified(record,id)
                    and key(self.kind,id,record.slot)==row[1] then
                    if not record.completed then
                        result[#result+1]=self.kind=='selected' and not book_id and {book_id=id,count=record.count,
                            revision=record.revision,saved_only=record.saved_only,slot=record.slot,
                            chapter_label=record.chapter_label} or record
                    elseif include_completed and record.slot then
                        finished[#finished+1]=record
                    end
                end
            end
        end
        return result,finished
    end)
    if statement then pcall(statement.close,statement) end
    pcall(db.close,db)
    if ok and self:_current(guard) then return records,completed end
end

function M:range(record,catalog)
    if self:verified(record,catalog.book_id) and not record.completed
        and (record.version==catalog.version
            or not record.catalog_digest and self.kind~='eink' and (record.version==0 or catalog.version==0))
        and record.digest==catalog.reading_digest
        and record.count==(catalog.chapter_count or #catalog.chapters)
        and (self.kind~='selected' or record.selection==catalog.selection) then
        return {first=record.first,last=record.last}
    end
end

-- A verified chapter reference proves its order. When it is missing, use
-- the catalog snapshot bound to the saved copy and the download plan.
function M.saved_chapter_order(record,entry,lookup,reference)
    if entry.book_id~=record.book_id or entry.book_version~=record.version
        or entry.source_catalog_sha256 and entry.source_catalog_sha256~=record.digest then return nil end
    reference=reference or entry
    local order
    if reference.catalog_sha256 then
        if reference.catalog_sha256~=record.digest or reference.catalog_count~=record.count then return nil end
        order=reference.catalog_order
    elseif lookup and entry.source_catalog_sha256==record.digest then
        order=lookup(entry.chapter_uid)
    end
    if Protocol.integer(order,record.first,record.last) then return order end
end

-- Only an online catalog can identify the chapters the task was allowed to
-- download. Legacy plans without this evidence still resume online.
local function downloadable_flags(chapters,first,last)
    if not Protocol.integer(first,1,#chapters) or not Protocol.integer(last,first,#chapters)
        or last-first+1>MAX_DOWNLOADABLE_BYTES then return end
    local flags,any={},false
    for index=first,last do
        local chapter=chapters[index]
        if type(chapter)~='table' or type(chapter.downloadable)~='boolean' then return end
        flags[#flags+1]=chapter.downloadable and '1' or '0'
        any=any or chapter.downloadable
    end
    if any then return table.concat(flags) end
end

function M:catalogSlot(catalog)
    if self.kind=='eink' or not self.account or not key(self.kind,catalog.book_id)
        or not hex(catalog.reading_digest,64) or not Protocol.integer(catalog.version,0,2147483647) then return end
    local parts={'weread-standard-checkpoint-v1',self.kind,self.account,catalog.book_id,catalog.reading_digest,tostring(catalog.version)}
    return require('weread.lib.crypto').sha256_hex(table.concat(parts,'\0'))
end

function M:checkpointScope(record)
    if type(record)~='table' or not self:verified(record,record.book_id) then return end
    return self:catalogSlot({book_id=record.book_id,reading_digest=record.digest,version=record.version})
end

-- The ordered UIDs and ordinals define the whole EPUB's chapter scope.
-- The downloader still validates each staged chapter's content and version.
function M.standard_catalog(id,version,chapters)
    if not key('standard',id) or not chapters then return end
    local rows,uids={},{}
    for i,row in ipairs(chapters) do
        rows[i]=row.chapterUid..':'..tostring(row.chapterIdx or '')
        uids[i]=row.chapterUid
    end
    return {book_id=id,version=version,chapters=chapters,selection=table.concat(uids,','),
        reading_digest=require('weread.lib.crypto').sha256_hex(table.concat(rows,'\n'))}
end

-- Offline selections bind the entire normalized catalog, not just the
-- chapters that will be transferred. The normalizer rejects control bytes.
function M.selectionCatalogDigest(chapters)
    if not chapters then return end
    local rows={}
    for i,row in ipairs(chapters) do
        rows[i]=table.concat({row.chapterUid,tostring(row.chapterIdx or ''),tostring(row.wordCount or 0),
            tostring(row.level or 1),row.title},'\0')
    end
    return require('weread.lib.crypto').sha256_hex(table.concat(rows,'\1'))
end

function M.matchesSelectionCatalog(record,version,chapters)
    if type(record)~='table' then return false end
    if not record.catalog_digest then return true end
    return record.version==version and record.catalog_digest==M.selectionCatalogDigest(chapters)
end

local function selection_label(chapters)
    local clip=require('weread.lib.protocol').utf8_substr
    local start_title=clip(chapters[1].title,24)
    local end_title=clip(chapters[#chapters].title,24)
    if start_title~='' and end_title~='' then
        return #chapters==1 and start_title or start_title..' – '..end_title
    end
end

-- A worker can return the selected task without copying the catalog back
-- into the UI process. begin() still validates the complete profile row.
function M.selectionQueueIdentity(id,version,selected,complete)
    local identity=M.standard_catalog(id,version,selected)
    if not identity then return end
    identity.chapter_count=#selected
    identity.chapter_label=selection_label(selected)
    identity.catalog_digest=M.selectionCatalogDigest(complete)
    identity.chapters=nil
    return identity
end

function M.einkQueueIdentity(catalog,range)
    local count=#catalog.chapters
    local first,last=1,count
    if range then first,last=range.first,range.last end
    if not Protocol.integer(first,1,count) or not Protocol.integer(last,first,count) then return end
    local flags=downloadable_flags(catalog.chapters,first,last)
    if flags then
        return {book_id=catalog.book_id,version=catalog.version,reading_digest=catalog.reading_digest,
            chapter_count=count,first=first,last=last,downloadable=flags}
    end
end

function M:selectChapters(id,version,chapters,reference,guard)
    if self.kind~='selected' or type(reference)~='table' then return end
    local record=reference.book_id==id and self:read(id,guard,reference.slot)
    if not record or record.revision~=reference.revision or not M.matchesSelectionCatalog(record,version,chapters) then return end
    local selected={}
    local uids=record.selection:gmatch('%d+')
    local uid=uids()
    for _,chapter in ipairs(chapters) do
        if chapter.chapterUid==uid then
            selected[#selected+1]=chapter
            uid=uids()
        end
    end
    if not uid and self:range(record,M.standard_catalog(id,version,selected)) then return selected,record end
end

function M:begin(catalog,range,expected,guard,slot)
    local id=catalog.book_id
    local name=key(self.kind,id,slot)
    if not name or not self:_current(guard) or type(self.library.compareProfileState)~='function'
        or range~=nil and type(range)~='table'
        or slot~=nil and slot~=self:catalogSlot(catalog)
        or expected~=nil and (not self:verified(expected,id) or expected.slot~=slot) then return end
    if catalog.chapter_count~=nil then
        if self.kind=='eink' then
            if not range or range.first~=catalog.first or range.last~=catalog.last
                or type(catalog.downloadable)~='string' then return end
        elseif self.kind~='selected' or not slot or not hex(catalog.catalog_digest,64) then return end
    end
    local count=catalog.chapter_count or #catalog.chapters
    local first,last=1,count
    if range then first,last=range.first,range.last end
    local record={schema=1,account=self.account,book_id=id,version=catalog.version,digest=catalog.reading_digest,
        count=count,first=first,last=last,revision=revision(),slot=slot}
    if self.kind=='eink' then
        record.downloadable=catalog.chapter_count and catalog.downloadable or downloadable_flags(catalog.chapters,first,last)
    end
    if self.kind=='selected' then
        record.selection=catalog.selection
        record.catalog_digest=catalog.catalog_digest
        if catalog.chapter_count then record.chapter_label=catalog.chapter_label
        elseif slot and count>0 then record.chapter_label=selection_label(catalog.chapters) end
    end
    if not self:verified(record,id) or expected and expected.revision==record.revision then return end
    local ok,saved=pcall(self.library.compareProfileState,self.library,name,expected,record,true)
    if ok and saved==true and self:_current(guard) then return record end
end

-- Moving a paused EPUB out of the queue keeps its account-bound chapter
-- index. A new revision invalidates confirmations captured in the old queue.
function M:setSavedOnly(id,reference,saved_only,guard)
    if self.kind=='eink' or type(reference)~='table'
        or type(saved_only)~='boolean' or type(self.library.compareProfileState)~='function' then return false end
    local latest=self:read(id,guard,reference.slot)
    if not latest or latest.completed or (latest.saved_only==true)==saved_only or latest.revision~=reference.revision then return false end
    local saved={}
    for field,value in pairs(latest) do saved[field]=value end
    saved.saved_only=saved_only or nil
    saved.revision=revision()
    if not self:verified(saved,id) or saved.revision==latest.revision or not self:_current(guard) then return false end
    local ok,written=pcall(self.library.compareProfileState,self.library,key(self.kind,id,saved.slot),latest,saved)
    return ok and written==true and self:_current(guard)
end

-- Persist completion before removing any chapter bytes. A completed record
-- stays available for cleanup if the process dies after this transaction.
function M:markCompleted(id,record,guard)
    if self.kind=='eink' or not self:verified(record,id) or record.completed or record.saved_only
        or not self:_current(guard) then return end
    local completed={}
    for field,value in pairs(record) do completed[field]=value end
    completed.completed=true
    completed.revision=revision()
    if not completed.revision or completed.revision==record.revision then return end
    local ok,saved=pcall(self.library.compareProfileState,self.library,key(self.kind,id,record.slot),record,completed,true)
    if ok and saved==true and self:_current(guard) then return completed end
end

function M:remove(id,record,guard)
    if type(record)~='table' then return false end
    if self.kind=='selected' then
        local latest=self:read(id,guard,record.slot)
        if not latest or latest.revision~=record.revision then return false end
        record=latest
    end
    if not self:verified(record,id) or not self:_current(guard)
        or type(self.library.deleteProfileStateIf)~='function' then return false end
    local ok,removed=pcall(self.library.deleteProfileStateIf,self.library,key(self.kind,id,record.slot),record,self.kind=='eink')
    return ok and removed==true and self:_current(guard)
end
return M
