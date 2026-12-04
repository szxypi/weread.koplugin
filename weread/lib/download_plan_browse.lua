-- View preferences for the two local download task lists.
local Access=require('weread.lib.read_access')
local Text=require('weread.lib.utf8_text')
local M={}

function M.key(saved_only,source)
    return 'download_plan_browse_v1:'..(saved_only and 'saved:' or 'unfinished:')..source
end

local function hex(value,length)
    return #value==length and value:find('[^0-9a-f]')==nil
end

local function identity(value)
    if type(value)~='string' or #value>175 then return end
    local kind,book,slot,revision=value:match('^([^:]+):([^:]+):([^:]*):([^:]+)$')
    if not kind or not hex(revision,32) then return end
    if kind=='eink' and slot=='' and Access.book_id(book)==book
        or (kind=='standard' or kind=='selected') and (slot=='' or hex(slot,64)) and Access.display_book_id(book)==book then
        return value
    end
end

function M.identity(entry)
    local record=entry and entry.record
    if type(record)=='table' and type(record.book_id)=='string' and type(record.revision)=='string'
        and (not record.slot or type(record.slot)=='string') then
        return identity(entry.kind..':'..record.book_id..':'..(record.slot or '')..':'..record.revision)
    end
end

local function position(value)
    if type(value)~='table' or type(value.page)~='number' or value.page<1
        or value.page>1000000 or value.page%1~=0 then return end
    return {page=value.page,anchor=identity(value.anchor),focus=identity(value.focus)}
end

function M.read(value,epoch)
    if type(value)~='table' or value.epoch~=epoch or not Text.valid(value.query,1024,true) then
        return {epoch=epoch,query=''}
    end
    return {epoch=epoch,query=value.query,unfiltered=position(value.unfiltered),
        matches=value.query~='' and position(value.matches) or nil}
end

local function same_position(a,b)
    return a==b or a and b and a.page==b.page and a.anchor==b.anchor and a.focus==b.focus
end

function M.same(a,b)
    return a.epoch==b.epoch and a.query==b.query
        and same_position(a.unfiltered,b.unfiltered) and same_position(a.matches,b.matches)
end

return M
