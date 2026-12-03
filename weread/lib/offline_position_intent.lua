-- A local checkpoint may be cancelled only if it carries proof that the
-- exact pending snapshot was saved before any dispatch could claim it.
local Access=require('weread.lib.read_access')
local Readback=require('weread.lib.progress_readback')
local Source=require('weread.lib.position_source')
local SourceView=require('weread.lib.source_view')
local M={REASON='offline_position_unsent'}

function M.ordinary(id)
    return type(id)=='string' and id:match('^[1-9]%d*$')~=nil
end

function M.supports_book(id)
    return M.ordinary(id) or type(id)=='string' and Access.display_book_id(id)==id
end

local function hex(value,length)
    return type(value)=='string' and #value==length and value:match('^[0-9a-f]+$')~=nil
end

local function source_point(id,value)
    if type(value)~='table' or value.book_id~=id or not Source.is_coordinate_basis(value.basis)
        or value.upload_verified~=false or type(value.chapter_uid)~='string'
        or not value.chapter_uid:match('^[1-9]%d*$') or type(value.chapter_offset)~='number'
        or value.chapter_offset<0 or value.chapter_offset>2147483647 or value.chapter_offset%1~=0
        or not hex(value.raw_sha256,64) or not hex(value.file_id,64)
        or type(value.book_version)~='number' or value.book_version<0 or value.book_version%1~=0
        or type(value.render_path)~='string' or #value.render_path==0 or #value.render_path>1024
        or value.render_path:find('[%z%c]') then return end
    -- Older XHTML intents have no basis field. Keep their stored shape.
    local basis=value.basis=='raw_txt_utf16' and value.basis or nil
    if basis and value.chapter_offset>Source.MAX_BYTES*8 then return end
    return {chapter_uid=value.chapter_uid,chapter_offset=value.chapter_offset,raw_sha256=value.raw_sha256,basis=basis,
        file_id=value.file_id,book_version=value.book_version,render_path=value.render_path}
end

local function same(a,b)
    if type(a)~=type(b) then return false end
    if type(a)~='table' then return a==b end
    for key,value in pairs(a) do if not same(value,b[key]) then return false end end
    for key in pairs(b) do if a[key]==nil then return false end end
    return true
end
M.same=same

local function page(id,position,account)
    if not M.supports_book(id) then return end
    local wire=Readback.expected(id,position)
    local source=type(position)=='table' and source_point(id,position.source_position)
    if source and wire and (not source.basis or SourceView.matches_point(position.source_view,account,position.source_position)) then
        return {wire=wire,source=source,percent=position.percent}
    end
end

local function cancellation(state)
    local intent=state.cancelled_local_position
    if type(intent)=='table' and hex(intent.id,32) and type(intent.page)=='table' then return intent end
end

function M.moved(id,state,position,queued)
    local previous=state.last_local_position
    local b=type(position)=='table' and source_point(id,position.source_position)
    local a=type(previous)=='table' and source_point(id,previous.source_position)
    if not a and b and b.basis then
        -- A provisional save after reopening may not yet have source data.
        local intent=queued or cancellation(state)
        local saved=intent and intent.page.source
        if type(saved)=='table' and saved.basis==b.basis then a=saved end
    end
    -- TXT and imported XHTML can move within a single estimated wire position.
    if a and b and (not M.ordinary(id) or a.basis or b.basis) then
        return a.basis~=b.basis or a.chapter_uid~=b.chapter_uid or a.raw_sha256~=b.raw_sha256
            or a.chapter_offset~=b.chapter_offset
    end
    return not Readback.same_wire_position(previous,position)
end

function M.create(id,position,reason,account)
    local point=page(id,position,account)
    if not point or reason~=M.REASON then return end
    local file=io.open('/dev/urandom','rb')
    if not file then return end
    local raw=file:read(16);file:close()
    if raw and #raw==16 then
        local token=raw:gsub('.',function(byte) return string.format('%02x',byte:byte()) end)
        return {id=token,page=point,reason=reason}
    end
end

function M.same_page(intent,id,position,account)
    local point=page(id,position,account)
    return point~=nil and same(intent.page,point)
end

function M.queued(state,id,account)
    local intent=state.unsent_local_position
    if not account or state.pending_upload_account~=account or state.source_dispatch
        or type(intent)~='table' or not hex(intent.id,32) or intent.reason~=M.REASON
        or intent.reason~=state.pending_upload_reason then return end
    if M.same_page(intent,id,state.pending_upload_position,account) then return intent end
end

function M.cancelled(state,id,position,source)
    if not M.supports_book(id) then return end
    local intent=cancellation(state)
    if not intent then return end
    local saved=intent.page
    source=source or (type(position)=='table' and position.source_position)
    local original=source_point(id,source)
    if type(saved.source)=='table' and saved.source.basis=='raw_txt_utf16' then
        -- No estimated coordinate can establish whether this is a new TXT page.
        if not original then return nil,true end
        if same(saved.source,original) then return intent end
        return
    end
    if type(source)=='table' and source.basis=='raw_txt_utf16' then return end
    if original and type(saved.source)=='table' then
        if saved.source.chapter_uid==original.chapter_uid and saved.source.raw_sha256==original.raw_sha256 then
            if saved.source.chapter_offset==original.chapter_offset then return intent end
            return
        end
        if not M.ordinary(id) then return end
    end
    local wire=Readback.expected(id,position)
    if wire and same(saved.wire,wire) then return intent end
end

return M
