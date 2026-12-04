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
local function preview(row)
    local text=row.markText or row.abstract or ''
    return Protocol.utf8_substr(text,160):gsub('[%z%c]',' ')
end

function M.deletion_reference(operation,row)
    if not Contract.can_delete(operation,row) then return nil end
    return {bookmarkId=row.bookmarkId,delete_hash=Contract.row_hash(row),markText=preview(row)}
end

function M.appearance_reference(row)
    if not Contract.can_delete('delete',row) or not Style.editable(row) then return nil end
    return {bookmarkId=row.bookmarkId,appearance_hash=Contract.row_hash(row),markText=preview(row),
        style=Style.valid(row.style) and row.style or nil,colorStyle=row.colorStyle}
end

local function valid_preview(row)
    return type(row)=='table' and Base.key(row.bookmarkId) and type(row.markText)=='string' and #row.markText<=640
end

local function valid_appearance_reference(row)
    return valid_preview(row) and Base.hash(row.appearance_hash)
        and (row.style==nil or Style.valid(row.style)) and Color.valid(row.colorStyle)
end

local function valid(value,book,operation)
    if type(value)~='table' or type(value.direct)~='boolean' then return false end
    if deleting(operation) then
        return not value.direct and valid_preview(value.reference) and Base.hash(value.reference.delete_hash)
    end
    if operation=='appearance' then
        return not value.direct and valid_appearance_reference(value.reference)
            and Style.valid(value.style) and Color.valid(value.color)
            and (value.style~=value.reference.style or value.color~=value.reference.colorStyle)
    end
    if operation=='bookmark_create' then return Bookmark.valid(value.reference,book,value.direct) end
    return operation=='create' and Selection.valid(value.reference,book,value.direct)
        and Style.valid(value.style) and Color.valid(value.color)
end

local function persist(store,codec,book,operation,value,expected)
    local ok,content=pcall(codec.json_encode,codec,value)
    if not ok or type(content)~='string' or #content>32768 then return nil end
    local saved=store:save_draft(book,operation,value.reference.bookmarkId,Crypto.sha256_hex(content),content,expected)
    return saved
end

local function persist_appearance(store,codec,book,value,existing)
    if value.style==value.reference.style and value.color==value.reference.colorStyle then
        return nil,not existing or store:delete_draft(existing)==true
    end
    return persist(store,codec,book,'appearance',value,existing and existing.token or false)
end

local function save_appearance(store,codec,book,value)
    if type(value)~='table' then return false end
    local row=value.reference
    if value.direct~=false or not valid_appearance_reference(row) or value.style==nil and value.color==nil
        or value.style~=nil and not Style.valid(value.style) or value.color~=nil and not Color.valid(value.color) then return false end
    local existing,reason=store:draft(Store.draft_key(book,'appearance',row.bookmarkId))
    if reason then return false end
    local saved
    if existing then
        saved=M.decode(codec,existing,book,'appearance')
        if not saved or saved.reference.appearance_hash~=row.appearance_hash then return false end
    end
    local style=value.style or (saved and saved.style) or row.style
    local color=value.color or (saved and saved.color) or row.colorStyle
    if not Style.valid(style) or not Color.valid(color) then return false end
    if saved and style==saved.style and color==saved.color then return true end
    local updated,cleared=persist_appearance(store,codec,book,{reference=row,direct=false,style=style,color=color},existing)
    local changed=updated~=nil or cleared==true
    return changed,changed,cleared
end

function M.save(store,codec,book,operation,value)
    if operation=='appearance' then return save_appearance(store,codec,book,value) end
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
        or not Style.valid(style) or not Color.valid(color)
        or draft.operation~='create' and draft.operation~='appearance' then return nil end
    local value=M.decode(codec,draft,draft.book_id,draft.operation)
    if not value then return nil end
    value.style,value.color=style,color
    if draft.operation=='appearance' then return persist_appearance(store,codec,draft.book_id,value,draft) end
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

function M.find_appearance(store,codec,book,row)
    if type(row)~='table' or not Base.key(row.bookmarkId) then return nil end
    local draft=store:draft(Store.draft_key(book,'appearance',row.bookmarkId))
    local value=M.decode(codec,draft,book,'appearance')
    if value and value.reference.appearance_hash==Contract.row_hash(row) then return value end
end

function M.rows(library,codec,book,direct)
    local Service=require('weread.lib.mark_edit_service')
    local rows,appearances={},{}
    local function append(operation,highlights)
        local journal=Service.new_journal(library,codec,{highlights=highlights})
        for _,draft in ipairs(journal:drafts(book) or {}) do
            local value=M.decode(codec,draft,book,operation)
            if value and value.direct==direct then
                local row=value.reference
                row.style=value.style
                rows[#rows+1]={row=row,draft_key=draft.draft_key,token=draft.token}
            elseif highlights and draft.operation=='appearance' then
                local saved=M.decode(codec,draft,book,'appearance')
                if saved then appearances[saved.reference.bookmarkId]={hash=saved.reference.appearance_hash,style=saved.style} end
            end
        end
    end
    append('create',true)
    append('bookmark_create',false)
    return rows,next(appearances) and appearances or nil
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
