-- Resolve and verify a personal note's native chapter in the background before
-- switching readers. A note must match the account's verified source.
local Cache=require('weread.lib.native_direct_cache')
local Protocol=require('weread.lib.native_position_protocol')
local Path=require('weread.lib.native_direct_path')
local Contract=require('weread.lib.mark_edit_contract')
local Bookmark=require('weread.lib.bookmark_point')
local Task=require('weread.lib.personal_mark_task')
local M={}

local function same_source(a,b)
    for _,key in ipairs({'book_id','chapter_uid','book_version','file_id','key','copy','source_sha256',
        'source_catalog_sha256','catalog_sha256','catalog_order','catalog_count','catalog_prev','catalog_next'}) do
        if a[key]~=b[key] then return false end
    end
    return true
end

function M.prepare(client,settings,library,pinned,opened,row,online,local_source_sha,active)
    local path=opened and opened.path
    local scope=settings:get_auth_scope()
    if not pinned or not scope or not Path.contains(settings,path) or opened.file_id~=pinned.file_id
        or not active() or not Cache.open_current(settings,scope.vid,pinned,opened) then return nil end
    local metadata=pinned.file_id..pinned.source_sha256..pinned.key
    local ok,value=pcall(Task.prepare_direct,client,settings,library,path,pinned,metadata,{row},online,local_source_sha)
    local item=ok and type(value)=='table' and value.metadata==metadata and type(value.rows)=='table'
        and #value.rows==1 and value.rows[1]
    if type(item)~='table' or item.bookmarkId~=row.bookmarkId
        or item.reference_hash~=Contract.row_hash(row) or item.bookmark~=(row.type==0 and true or nil)
        or not active() or not Cache.open_current(settings,scope.vid,pinned,opened) then return nil end
    return {path=path,entry=pinned,file=opened,saved_source=online==false}
end

-- A draft already records its exact raw source. Try each verified copy until
-- both the archive and the saved point or range can be resolved offline.
function M.resolve_draft(client,settings,library,source,row,active)
    local scope=settings:get_auth_scope()
    if not scope or not active() then return nil end
    local function matches(entry)
        return Cache.valid_entry(entry,source.book_id,scope.vid) and entry.chapter_uid==source.chapter_uid
            and entry.source_sha256==source.raw_sha256 and (source.chapter_idx==nil or entry.chapter_idx==source.chapter_idx)
    end
    local rows=Cache.list(settings,scope.vid,source.book_id,active,source.chapter_uid,matches,{matches=matches})
    for _,entry in ipairs(rows or {}) do
        if not active() then return nil end
        if matches(entry) then
            local opened,pinned=Cache.open(settings,scope.vid,source.book_id,entry,active,true)
            if opened and pinned and matches(pinned) then
                local result=M.prepare(client,settings,library,pinned,opened,row,false,source.raw_sha256,active)
                if result then return result end
            end
        end
    end
end

function M.resolve_saved(client,settings,library,book_id,row,current)
    local scope=settings:get_auth_scope()
    local uid=type(row)=='table' and type(row.chapterUid)=='number' and Protocol.id(row.chapterUid)
    if not scope or type(current)~='function' or type(book_id)~='string'
        or Protocol.id(book_id)~=book_id or not uid then return nil,'invalid' end
    -- A point alone cannot distinguish editions when opened from a notebook.
    if row.type==0 and not Bookmark.can_locate(row,true) then return nil,'not_saved' end
    local function active() return current() and settings:auth_scope_matches(scope) end
    if not active() then return nil,'session_changed' end
    local rows=Cache.list(settings,scope.vid,book_id,active,uid)
    if not active() then return nil,'session_changed' end
    if not rows then return nil,'storage' end
    local result
    for _,candidate in ipairs(rows) do
        if not active() then return nil,'session_changed' end
        if Cache.valid_entry(candidate,book_id,scope.vid) and candidate.chapter_uid==uid
            and (not result or result.entry.source_sha256~=candidate.source_sha256
                or result.entry.book_version~=candidate.book_version) then
            local opened,pinned=Cache.open(settings,scope.vid,book_id,candidate,active,true)
            local match=opened and M.prepare(client,settings,library,pinned,opened,row,false,nil,active)
            if match then
                -- With no source reader, the note cannot choose between two
                -- different editions whose sources both match its reference.
                if result then return nil,'ambiguous' end
                result=match
            end
        end
    end
    if not active() then return nil,'session_changed' end
    if not result then return nil,'not_saved' end
    return result
end

function M.matches_saved_target(source,target,uid)
    return target.chapter_uid==uid and (source.source_catalog_sha256 or source.catalog_sha256)~=nil
        and (target.source_catalog_sha256 or target.catalog_sha256)~=nil
        and Cache.same_edition(source,target)
        and (not source.catalog_count or not target.catalog_count or source.catalog_count==target.catalog_count)
end

function M.resolve(client,settings,library,source,file,book,row,online,current,local_source_sha)
    local scope=settings:get_auth_scope()
    local uid=type(row)=='table' and Protocol.id(row.chapterUid)
    if not scope or type(current)~='function' or not settings:auth_scope_matches(scope)
        or not current() or not Cache.valid_entry(source,source and source.book_id,scope.vid)
        or type(book)~='table' or book.book_id~=source.book_id or type(row)~='table'
        or type(row.chapterUid)~='number' or not uid
        or uid==source.chapter_uid or type(online)~='boolean' and type(online)~='function'
        or local_source_sha and online~=false then return nil,'invalid' end
    local function active() return current() and settings:auth_scope_matches(scope) end
    local initial=Cache.identify(settings,scope.vid,file,active)
    if not initial or not same_source(source,initial) then return nil,'source_changed' end
    -- Recent cache entries bind the reading catalog independently of the
    -- sidecar that stores chapter order.
    local catalog_digest=source.source_catalog_sha256 or source.catalog_sha256
    if not catalog_digest then return nil,'catalog_missing' end
    if source.catalog_sha256 and source.catalog_sha256~=catalog_digest then return nil,'catalog_changed' end
    local function matches_identity(candidate)
        return Cache.valid_entry(candidate,source.book_id,scope.vid)
            and candidate.chapter_uid==uid and candidate.book_version==source.book_version
            and (not local_source_sha or candidate.source_sha256==local_source_sha)
    end
    local function matches(candidate)
        return matches_identity(candidate) and M.matches_saved_target(source,candidate,uid)
    end
    local function matches_recovery(candidate,_,reference)
        if not matches_identity(candidate) then return false end
        -- The recovered record may only have the independent catalog digest.
        -- Older records need their verified catalog sidecar to establish scope.
        if not reference then
            if not candidate.source_catalog_sha256 then return nil end
            return M.matches_saved_target(source,candidate,uid)
        end
        return reference.catalog_sha256==catalog_digest
            and (not candidate.source_catalog_sha256 or candidate.source_catalog_sha256==catalog_digest)
            and (not candidate.catalog_sha256 or candidate.catalog_sha256==catalog_digest)
            and (not source.catalog_count or reference.catalog_count==source.catalog_count)
    end
    local function prepare(pinned,opened,allow_online)
        if not matches(pinned) then return nil end
        return M.prepare(client,settings,library,pinned,opened,row,allow_online,local_source_sha,active)
    end
    local rows=Cache.list(settings,scope.vid,source.book_id,active,uid,nil,{matches=matches_recovery})
    if not rows then return nil,'storage' end
    local choices,digest,ambiguous={},nil,false
    for _,candidate in ipairs(rows) do
        if matches(candidate) then
            if digest and digest~=candidate.source_sha256 then ambiguous=true end
            digest=candidate.source_sha256;choices[#choices+1]=candidate
        end
    end
    -- Conflicting local editions cannot identify the current source. Online,
    -- bypass them and rebuild from the verified catalog and current source.
    local checked={}
    if not ambiguous then
        for _,candidate in ipairs(choices) do
            local opened,pinned=Cache.open(settings,scope.vid,source.book_id,candidate,active,true)
            if opened and pinned then
                local result=prepare(pinned,opened,false)
                if result then return result end
                checked[#checked+1]={opened=opened,pinned=pinned}
            end
        end
    end
    if not active() then return nil,'session_changed' end
    local available=type(online)=='function' and online()==true or online==true
    if not available then return nil,ambiguous and 'ambiguous' or 'not_saved' end
    for _,candidate in ipairs(checked) do
        local result=prepare(candidate.pinned,candidate.opened,true)
        if result then return result end
    end
    local Access=require('weread.lib.native_read_access')
    local native=Access.capture(settings)
    if not native or native.renewal_pending or not native.scope or native.scope.vid~=scope.vid
        or not Access.matches(settings,native) then return nil,'auth_expired' end
    local function online_active() return active() and Access.matches(settings,native) end
    local auth=require('weread.lib.native_authorization'):new(client,{expected_vid=scope.vid,is_current=online_active})
    local ok,result=pcall(function()
        local model=require('weread.lib.native_book_catalog').read(auth,native.credentials,source.book_id,'native_catalog')
        local catalog=require('weread.ui.native_direct_reading').project(model,source.book_id)
        if not catalog or catalog.version~=source.book_version or catalog.reading_digest~=catalog_digest
            or source.catalog_count and #catalog.chapters~=source.catalog_count then return {error='catalog_changed'} end
        local chapter,source_seen
        for _,candidate in ipairs(catalog.chapters) do
            if candidate.chapterUid==uid then chapter=candidate end
            if candidate.chapterUid==source.chapter_uid then source_seen=true end
        end
        if not chapter or not source_seen then return {error='catalog_changed'} end
        if not chapter.downloadable then return {error='not_entitled'} end
        local expected={book_id=source.book_id,chapter_uid=uid,book_version=catalog.version,
            reading_catalog_sha256=catalog.reading_digest,access_fingerprint=native.fingerprint}
        local built,why=require('weread.lib.native_direct_reader').build(client,settings,book,chapter,expected,
            {is_current=online_active,allow_missing_images=true})
        if not built or not Path.contains(settings,built.path) or not online_active() then return {error=why or 'unavailable'} end
        local prepared=prepare(built.saved_entry,built,true)
        return prepared or {error='target_unavailable'}
    end)
    auth:cancel()
    if not ok then
        if result=='native_auth/native_catalog_info/http_401' or result=='native_auth/native_catalog_catalog/http_401' then
            return nil,'auth_expired'
        end
        if result=='native_auth/native_catalog_info/http_429' or result=='native_auth/native_catalog_catalog/http_429' then
            return nil,'rate_limited'
        end
        return nil,'unavailable'
    end
    if not online_active() then return nil,'session_changed' end
    if result.error then return nil,result.error end
    return result
end
return M
