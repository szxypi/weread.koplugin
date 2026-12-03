-- Offline inventory. Neither coordinates nor status from this module grant
-- permission to move the reader, resolve a receipt, or upload a position.
local Access=require('weread.lib.read_access')
local BookStore=require('weread.lib.book_store')
local Readback=require('weread.lib.progress_readback')
local Text=require('weread.lib.utf8_text')
local Identity=require('weread.lib.book_file_identity')
local Crypto=require('weread.lib.crypto')
local NativeContract=require('weread.lib.native_position_contract')
local OfflineIntent=require('weread.lib.offline_position_intent')
local M={}

local function title(value)
    if Text.valid(value,1024) then return value end
end

local function point(id,value,percent)
    if type(value)~='table' or value.book_id~=nil and Access.display_book_id(value.book_id)~=id then return end
    local uid=Access.book_id(value.chapter_uid)
    if not uid then return end
    local fraction=tonumber(value[percent])
    return {book_id=id,chapter_uid=uid,percent=fraction and fraction>=0 and fraction<=100 and fraction or nil}
end

local function native_stamp(record)
    return Crypto.sha256_hex(table.concat({record.account,record.id,record.revision,record.epoch,record.phase,
        NativeContract.hash(record.metadata)},'\0'))
end

function M.matches_review(row,record)
    return row.kind=='review' and type(row.review_stamp)=='string' and record
        and (record.phase=='pending' or record.phase=='acknowledged') and record.metadata.book_id==row.book_id
        and record.metadata.desired.chapter_uid==row.chapter_uid and native_stamp(record)==row.review_stamp
end

function M.cancel_prepared(host,scope,row,current)
    local account=NativeContract.account_key(type(scope)=='table' and scope.vid)
    local settings,library=host.settings,host.library_db
    local function valid()
        return account and current() and settings==host.settings and library==host.library_db
            and library:accountKey()==account and settings:auth_scope_matches(scope)
    end
    if type(row)~='table' or row.kind~='unsent' or type(row.cancel_stamp)~='string' or not valid() then return 'changed' end
    local journal=require('weread.lib.native_position_store'):new(library,host.client)
    local function peek()
        local db=library:openRead()
        if not db then return false end
        local ok,record=pcall(journal.peek,journal,db,account)
        pcall(db.close,db)
        return ok,record
    end
    local function matches(record)
        return record and record.account==account and record.phase=='prepared' and record.metadata.book_id==row.book_id
            and record.metadata.desired.chapter_uid==row.chapter_uid and native_stamp(record)==row.cancel_stamp
    end
    local ok,record=peek()
    if not ok then return 'storage' end
    if not matches(record) or not valid() then return 'changed' end
    if journal:finish(record,'prepared',valid) then return 'cancelled' end
    if not valid() then return 'changed' end
    ok,record=peek()
    return ok and not matches(record) and 'changed' or 'storage'
end

function M.cancel_checkpoint(host,scope,row,current)
    local account=NativeContract.account_key(type(scope)=='table' and scope.vid)
    local settings,library=host.settings,host.library_db
    local function active()
        return account and current() and host.settings==settings and host.library_db==library
            and settings:account_state_scope()==account and library:accountKey()==account
            and settings:auth_scope_matches(scope)
    end
    if type(row)~='table' or row.kind~='pending' or not OfflineIntent.supports_book(row.book_id)
        or type(row.checkpoint_cancel_id)~='string' or not active() then return 'changed' end
    local id=row.book_id
    local cached=settings:get_book(id,true)
    if not Access.cached_book({[id]=cached},id) then return 'changed' end
    local intent=OfflineIntent.queued(cached,id,account)
    if not intent or intent.id~=row.checkpoint_cancel_id then return 'changed' end
    local ok,saved,err=pcall(settings.patch_reading_state,settings,id,{
        pending_upload_position=false,pending_upload_reason=false,pending_upload_account=false,
        unsent_local_position=false,cancelled_local_position={id=intent.id,page=intent.page},
    },true,function(state)
        return active() and OfflineIntent.same(OfflineIntent.queued(state,id,account),intent)
    end)
    if ok and saved then return 'cancelled' end
    if not active() or ok and err=='reading state changed' then return 'changed' end
    return 'storage'
end

local function saved_target(book,id,account)
    if (book.pending_upload_account or book.recent_read_account)~=account
        or book.pending_upload_reason=='upload_readback_unconfirmed' then return end
    local pending=book.pending_upload_position
    local wire=Readback.expected(id,pending)
    if not wire then return end
    local source=require('weread.ui.read_resume').position(pending.source_position,id)
    local version=Identity.version(book.bookVersion)
    if not source or version~=0 and source.book_version~=version then return end
    if source.chapter_uid~=wire.chapter_uid
        and source.chapter_uid~=require('weread.ui.book_reading').local_chapter_hint(pending,id,account) then return end
    local dispatch=book.source_dispatch
    if dispatch and (type(dispatch)~='table' or not dispatch.account
        or dispatch.account==account and (dispatch.schema~=1 or dispatch.book_id~=id
            or Readback.same_wire_position(pending,dispatch.position))) then return end
    local stamp=Crypto.sha256_hex(table.concat({account,id,wire.chapter_uid,source.chapter_uid,wire.chapter_idx,
        wire.chapter_offset,string.format('%.17g',pending.percent),version,source.book_version,source.chapter_offset,
        source.file_id,source.basis,source.raw_sha256,source.render_path},'\0'))
    return stamp,source
end

function M.resume_position(host,account,row)
    if not account or host.settings:account_state_scope()~=account or host.library_db:accountKey()~=account
        or type(row)~='table' or row.kind~='pending' or type(row.resume_stamp)~='string' then return end
    local id=Access.display_book_id(row.book_id)
    if id~=row.book_id then return end
    local indexes=host.settings:get_book_indexes() or {}
    local key=indexes[id] and id or tonumber(id)
    local index=key and indexes[key]
    if not index or tostring(key)~=id then return end
    local book=BookStore.load_pending_progress(host.settings,key,index,account,true)
    if not Access.cached_book({[id]=book},id) then return end
    local stamp,source=saved_target(book,id,account)
    if stamp==row.resume_stamp and source.chapter_uid==row.chapter_uid then return source end
end

local function standard(settings,account,rows,titles)
    local seen,failed={}
    local indexes=settings:get_book_indexes() or {}
    for key,index in pairs(indexes) do
        local id=Access.display_book_id(key)
        if id and not seen[id] and (type(key)=='string' or indexes[id]==nil) then
            seen[id]=true
            local book,err=BookStore.load_pending_progress(settings,key,index,account,true)
            if err then failed=true end
            if book and Access.cached_book({[id]=book},id) then
                local local_owner=book.pending_upload_account or book.recent_read_account
                local local_position=local_owner==account and point(id,book.pending_upload_position,'percent')
                local dispatch=book.source_dispatch
                local attempt=type(dispatch)=='table' and dispatch.account==account and dispatch.schema==1
                    and dispatch.book_id==id and point(id,dispatch.position,'percent')
                titles[id]=title(book.title)
                if local_position then
                    local_position.kind=book.pending_upload_reason=='upload_readback_unconfirmed' and 'review' or 'pending'
                    if attempt and Readback.same_wire_position(book.pending_upload_position,dispatch.position) then
                        local_position.kind='review'
                        attempt=nil
                    end
                    if local_position.kind=='pending' then
                        local stamp,source=saved_target(book,id,account)
                        local_position.resume_stamp=stamp
                        if source then local_position.chapter_uid=source.chapter_uid end
                        local intent=OfflineIntent.queued(book,id,account)
                        if intent then
                            local_position.checkpoint_cancel_id=intent.id
                            if intent.page.source.basis=='raw_txt_utf16' then
                                local_position.chapter_uid=intent.page.source.chapter_uid
                            end
                        end
                    end
                    rows[#rows+1]=local_position
                elseif local_owner==account and book.pending_upload_position then failed=true end
                if attempt then
                    attempt.kind='review'
                    rows[#rows+1]=attempt
                elseif dispatch and (type(dispatch)~='table' or not dispatch.account
                    or dispatch.account==account and (dispatch.schema~=1 or dispatch.book_id~=id
                    or not point(id,dispatch.position,'percent'))) then failed=true end
            elseif book then failed=true end
        end
    end
    return failed
end

local function native(host,account,rows)
    local library=host.library_db
    local db=library:openRead()
    if not db then
        local path=library:databasePath()
        if not path then return true end
        local _,_,code=require('libs/libkoreader-lfs').attributes(path)
        return code~=2
    end
    pcall(db.set_busy_timeout,db,200)
    local reminders_ok,reminders,invalid=pcall(function()
        return require('weread.lib.native_direct_pending').saved_positions(db,account)
    end)
    local intent_ok,intent=pcall(function()
        return require('weread.lib.native_position_store'):new(library,host.client):peek(db,account)
    end)
    pcall(db.close,db)
    if reminders_ok then
        for _,reminder in ipairs(reminders) do
            reminder.kind='reminder'
            rows[#rows+1]=reminder
        end
    end
    if intent_ok and intent and intent.phase~='idle' and intent.phase~='verified' then
        local target=point(intent.metadata.book_id,intent.metadata.desired,'raw_percent')
        if target then
            target.kind=intent.phase=='prepared' and 'unsent' or 'review'
            if intent.phase=='prepared' then target.cancel_stamp=native_stamp(intent)
            elseif intent.phase=='pending' or intent.phase=='acknowledged' then target.review_stamp=native_stamp(intent) end
            rows[#rows+1]=target
        else intent_ok=false end
    end
    return not reminders_ok or invalid or not intent_ok
end

function M.read(host,account)
    if not account or host.settings:account_state_scope()~=account or host.library_db:accountKey()~=account then return end
    local rows,titles={},{}
    local standard_failed=standard(host.settings,account,rows,titles)
    local native_ok,native_failed=pcall(native,host,account,rows)
    local missing,checked={},{}
    local title_lookup=host.settings:book_title_lookup()
    for _,item in ipairs(rows) do
        local id=item.book_id
        if not titles[id] and not checked[id] then
            titles[id]=title(title_lookup(id))
            if not titles[id] then missing[#missing+1]=id end
            checked[id]=true
        end
    end
    if #missing>0 then
        local shelf=host.library_db:getShelfTitles(missing) or {}
        local detail={}
        for _,id in ipairs(missing) do
            titles[id]=title(shelf[id])
            if not titles[id] then detail[#detail+1]=id end
        end
        for first=1,#detail,20 do
            local ids={unpack(detail,first,math.min(first+19,#detail))}
            local saved=host.library_db:getBookTitles(ids) or {}
            for _,id in ipairs(ids) do titles[id]=title(saved[id]) end
        end
    end
    for _,item in ipairs(rows) do item.title=titles[item.book_id] end
    table.sort(rows,function(a,b)
        if a.title~=b.title then return (a.title or a.book_id)<(b.title or b.book_id) end
        if a.book_id~=b.book_id then return a.book_id<b.book_id end
        if a.kind~=b.kind then return a.kind<b.kind end
        if a.chapter_uid~=b.chapter_uid then return a.chapter_uid<b.chapter_uid end
        return (a.percent or -1)<(b.percent or -1)
    end)
    if host.settings:account_state_scope()~=account or host.library_db:accountKey()~=account then return end
    return {rows=rows,partial=standard_failed or not native_ok or native_failed or false}
end

return M
