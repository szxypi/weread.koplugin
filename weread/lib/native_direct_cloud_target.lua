-- Resolve a cloud chapter using the verified native catalog and account cache.
-- Downloads are local only; cloud progress is read before and after the work.
local Access=require('weread.lib.native_read_access')
local Auth=require('weread.lib.native_authorization')
local Cache=require('weread.lib.native_direct_cache')
local Catalog=require('weread.lib.native_book_catalog')
local SavedCatalog=require('weread.lib.native_direct_catalog_store')
local Cloud=require('weread.lib.native_direct_cloud')
local Currentness=require('weread.lib.source_currentness')
local Crypto=require('weread.lib.crypto')
local Reader=require('weread.lib.native_direct_reader')
local Source=require('weread.lib.native_chapter_source')
local M={}
function M.resolve(client,settings,entry,file,context,native,web,current,wanted,book)
    local function active()
        local ok,value=pcall(current)
        return ok and value==true and Access.matches(settings,native) and Currentness.matches(settings,web)
    end
    if type(current)~='function' or not Cloud.valid_target(wanted) or type(entry)~='table'
        or wanted.book_id~=entry.book_id or wanted.chapter_uid==entry.chapter_uid
        or type(book)~='table' or book.book_id~=entry.book_id or type(native)~='table'
        or type(native.scope)~='table' or type(native.credentials)~='table'
        or native.scope.vid~=native.credentials.vid or not active() then return nil,'invalid' end
    local initial,why=Cloud.prepare(client,settings,entry,file,context,native,web,active)
    if not initial then return nil,why end
    if initial.relation~='other_chapter' or not Cloud.same_target(initial.target,wanted) then return nil,'cloud_changed' end
    local auth=Auth:new(client,{expected_vid=native.scope.vid,is_current=active})
    local ok,result=pcall(function()
        local model=Catalog.read(auth,native.credentials,entry.book_id,'native_catalog')
        local catalog=require('weread.ui.native_direct_reading').project(model,entry.book_id)
        local digest=entry.source_catalog_sha256 or entry.catalog_sha256
        if not catalog or catalog.version~=entry.book_version
            or digest and digest~=catalog.reading_digest or entry.catalog_sha256 and entry.catalog_sha256~=digest
            or entry.catalog_count and entry.catalog_count~=#catalog.chapters then return {error='catalog_changed'} end
        local chapter,source_chapter,ids,indexes=nil,nil,0,0
        for _,row in ipairs(catalog.chapters) do
            if row.chapterUid==wanted.chapter_uid then chapter=row;ids=ids+1 end
            if row.chapterIdx==wanted.chapter_idx then indexes=indexes+1 end
            if row.chapterUid==entry.chapter_uid then source_chapter=row end
        end
        if ids~=1 or indexes~=1 or not chapter or chapter.chapterIdx~=wanted.chapter_idx or not source_chapter
            or source_chapter.chapterIdx and entry.chapter_idx~=source_chapter.chapterIdx then return {error='catalog_changed'} end
        if not chapter.downloadable then return {error='not_entitled'} end
        local source,source_error=Source.fetch(client,settings,native,entry.book_id,wanted.chapter_uid,{
            is_current=active,expected_catalog={book_version=catalog.version,reading_catalog_sha256=catalog.reading_digest}})
        if not source then return {error=source_error or 'unavailable'} end
        if type(source.is_text)~='boolean' or source.book_version~=catalog.version or source.reading_catalog_sha256~=catalog.reading_digest
            or type(source.body)~='string' or source.body=='' then return {error='source_changed'} end
        local body_digest=Crypto.sha256_hex(source.body)
        local function matches(candidate)
            return Cache.valid_entry(candidate,entry.book_id,native.scope.vid)
                and candidate.chapter_idx==wanted.chapter_idx and candidate.source_sha256==body_digest
                and SavedCatalog.matches_chapter(candidate,chapter,catalog)
        end
        local rows=Cache.list(settings,native.scope.vid,entry.book_id,active,wanted.chapter_uid)
        if not rows then return {error='storage'} end
        local opened,target_entry,reused
        for _,candidate in ipairs(rows) do
            if matches(candidate) then
                local saved,checked=Cache.open(settings,native.scope.vid,entry.book_id,candidate,active,true)
                if saved and matches(checked) then opened=saved;target_entry=checked;reused=true;break end
            end
        end
        if not opened then
            local expected={book_id=entry.book_id,chapter_uid=wanted.chapter_uid,book_version=catalog.version,
                reading_catalog_sha256=catalog.reading_digest,access_fingerprint=native.fingerprint}
            local built,build_error=Reader.build(client,settings,book,chapter,expected,{is_current=active,allow_missing_images=true})
            if not built then return {error=build_error or 'unavailable'} end
            if built.source_sha256~=body_digest or built.book_version~=catalog.version then return {error='source_changed'} end
            opened=built;target_entry=built.saved_entry;reused=false
        end
        if not matches(target_entry) or not active() then return {error='source_changed'} end
        -- Refuse to switch documents if this cloud coordinate cannot already
        -- be mapped to the exact target source. The new reader rechecks it.
        local destination,destination_error=Cloud.prepare_destination(client,settings,target_entry,opened.path,native,web,active,wanted)
        if not destination then return {error=destination_error or 'target_unavailable'} end
        if not Cloud.same_target(destination.target,wanted) or type(destination.anchor)~='table'
            or destination.anchor.co~=wanted.chapter_offset then return {error='target_unavailable'} end
        local final,final_error=Cloud.prepare(client,settings,entry,file,context,native,web,active,true)
        if not final then return {error=final_error or 'unavailable'} end
        if final.relation~='other_chapter' or not Cloud.same_target(final.target,wanted) then return {error='cloud_changed'} end
        if not Cache.open_current(settings,native.scope.vid,entry,final.opened)
            or not Cache.open_current(settings,native.scope.vid,target_entry,opened) then return {error='file_changed'} end
        return {path=opened.path,entry=target_entry,target=wanted,reused=reused,
            open_snapshot=opened.open_snapshot,source_proof=final.opened}
    end)
    auth:cancel()
    if not ok then
        if not active() then return nil,'session_changed' end
        if result=='native_auth/native_catalog_info/http_401' or result=='native_auth/native_catalog_catalog/http_401' then return nil,'auth_expired' end
        if result=='native_auth/native_catalog_info/http_429' or result=='native_auth/native_catalog_catalog/http_429' then return nil,'rate_limited' end
        return nil,'unavailable'
    end
    if result.error then return nil,result.error end
    return result
end
return M
