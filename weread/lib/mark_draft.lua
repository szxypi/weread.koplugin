-- A draft is a local annotation reference. Only the mark service can turn it
-- into a cloud request after verifying the source and obtaining confirmation.
local Bookmark=require('weread.lib.bookmark_reference')
local Selection=require('weread.lib.selection_reference')
local Style=require('weread.lib.mark_style')
local Color=require('weread.lib.mark_color')
local Crypto=require('weread.lib.crypto')
local Store=require('weread.lib.thought_edit_store')
local Contract=require('weread.lib.mark_edit_contract')
local Base=require('weread.lib.thought_edit_contract')
local Protocol=require('weread.lib.protocol')
local M={}

local function deleting(operation) return operation=='delete' or operation=='bookmark_delete' end

function M.deletion_reference(operation,row)
    if not Contract.can_delete(operation,row) then return nil end
    local text=row.markText or row.abstract or ''
    return {bookmarkId=row.bookmarkId,delete_hash=Contract.row_hash(row),
        markText=Protocol.utf8_substr(text,160):gsub('[%z%c]',' ')}
end

local function valid(value,book,operation)
    if type(value)~='table' or type(value.direct)~='boolean' then return false end
    if deleting(operation) then
        local row=value.reference
        return not value.direct and type(row)=='table' and Base.key(row.bookmarkId) and Base.hash(row.delete_hash)
            and type(row.markText)=='string' and #row.markText<=640
    end
    if operation=='bookmark_create' then return Bookmark.valid(value.reference,book,value.direct) end
    return operation=='create' and Selection.valid(value.reference,book,value.direct)
        and Style.valid(value.style) and Color.valid(value.color)
end

local function persist(store,codec,book,operation,value,expected)
    local ok,content=pcall(codec.json_encode,codec,value)
    if not ok or type(content)~='string' or #content>32768 then return nil end
    return store:save_draft(book,operation,value.reference.bookmarkId,Crypto.sha256_hex(content),content,expected)
end

function M.save(store,codec,book,operation,value)
    if not valid(value,book,operation) then return false end
    local row=value.reference
    local key=Store.draft_key(book,operation,row.bookmarkId)
    local existing,reason=store:draft(key)
    if reason then return false end
    if existing then
        local saved=M.decode(codec,existing,book,operation)
        if not saved then return false end
        if not deleting(operation) or saved.reference.delete_hash==row.delete_hash then return true end
    end
    local saved=persist(store,codec,book,operation,value,existing and existing.token or false)~=nil
    return saved,saved
end

function M.update_appearance(store,codec,draft,style,color)
    if type(draft)~='table' or not Store.valid_token(draft.token)
        or not Style.valid(style) or not Color.valid(color) then return nil end
    local value=M.decode(codec,draft,draft.book_id,'create')
    if not value then return nil end
    value.style,value.color=style,color
    return persist(store,codec,draft.book_id,'create',value,draft.token)
end

function M.decode(codec,draft,book,operation)
    if type(draft)~='table' or draft.book_id~=book or draft.operation~=operation
        or type(draft.content)~='string' or #draft.content>32768
        or Crypto.sha256_hex(draft.content)~=draft.base_hash then return nil end
    local ok,value=pcall(codec.json_decode,codec,draft.content)
    if not ok or not valid(value,book,operation) or value.reference.bookmarkId~=draft.reference_id then return nil end
    return value
end

function M.rows(library,codec,book,direct)
    local Service=require('weread.lib.mark_edit_service')
    local rows={}
    local function append(operation,highlights)
        local journal=Service.new_journal(library,codec,{highlights=highlights})
        for _,draft in ipairs(journal:drafts(book) or {}) do
            local value=M.decode(codec,draft,book,operation)
            if value and value.direct==direct then
                local row=value.reference
                row.style=value.style
                rows[#rows+1]={row=row,draft_key=draft.draft_key,token=draft.token}
            end
        end
    end
    append('create',true)
    append('bookmark_create',false)
    return rows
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
            if opened and pinned and pinned.source_sha256==source.raw_sha256 and live() then return opened.path,pinned,opened end
        end
    end
end
return M
