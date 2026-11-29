-- A draft is a local bookmark reference. Only the mark service can turn it
-- into a cloud request after verifying the source and obtaining confirmation.
local Bookmark=require('weread.lib.bookmark_reference')
local Crypto=require('weread.lib.crypto')
local Store=require('weread.lib.thought_edit_store')
local M={}

function M.save(store,codec,book,row,direct)
    if not Bookmark.valid(row,book,direct) then return false end
    local key=Store.draft_key(book,'bookmark_create',row.bookmarkId)
    local existing,reason=store:draft(key)
    if reason then return false end
    if existing then return M.decode(codec,existing,book)~=nil end
    local ok,content=pcall(codec.json_encode,codec,{direct=direct==true,reference=row})
    if not ok or type(content)~='string' or #content>8192 then return false end
    return store:save_draft(book,'bookmark_create',row.bookmarkId,Crypto.sha256_hex(content),content,false)~=nil
end

function M.decode(codec,draft,book)
    if type(draft)~='table' or draft.book_id~=book or draft.operation~='bookmark_create'
        or type(draft.content)~='string' or #draft.content>8192
        or Crypto.sha256_hex(draft.content)~=draft.base_hash then return nil end
    local ok,value=pcall(codec.json_decode,codec,draft.content)
    local row=ok and type(value)=='table' and value.reference
    if type(value)~='table' or type(value.direct)~='boolean' or not Bookmark.valid(row,book,value.direct)
        or row.bookmarkId~=draft.reference_id then return nil end
    return value
end

function M.source_file(settings,scope,reference)
    local book,source=reference.source.book_id,reference.source
    local Cache=require('weread.lib.native_direct_cache')
    local function live() return settings:auth_scope_matches(scope) end
    if not live() then return nil end
    for _,entry in ipairs(Cache.list(settings,scope.vid,book,live,source.chapter_uid) or {}) do
        if not live() then return nil end
        if entry.source_sha256==source.raw_sha256 and (source.chapter_idx==nil or entry.chapter_idx==source.chapter_idx) then
            local opened,pinned=Cache.open(settings,scope.vid,book,entry,live,true)
            if opened and pinned and pinned.source_sha256==source.raw_sha256 and live() then return opened.path end
        end
    end
end
return M
