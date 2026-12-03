-- Shared plan and cursor for bounded searches over saved E-Ink chapters.
local Cache=require('weread.lib.native_direct_cache')
local Catalog=require('weread.lib.native_direct_catalog_store')
local Coordinates=require('weread.lib.source_coordinates')
local NativeProtocol=require('weread.lib.native_position_protocol')
local Search=require('weread.lib.native_direct_search')
local M={}

local function matches_edition(row,anchor,catalog_reference)
    if not anchor then return true end
    if row.book_version~=anchor.book_version then return false end
    local catalog=anchor.source_catalog_sha256 or anchor.catalog_sha256
    if not catalog then return true end
    local actual=row.source_catalog_sha256 or catalog_reference
    if not actual or catalog_reference and catalog_reference~=actual then return nil end
    return actual==catalog
end

-- Use the same edition filter before repairing a missing index and before
-- grouping all indexed copies, without opening another edition's archive.
function M.list(settings,account,book_id,current,anchor)
    local matches=anchor and function(entry,reference) return matches_edition(entry,anchor,reference) end
    local rows,_,incomplete=Cache.list(settings,account,book_id,current,nil,nil,{matches=matches})
    return rows,incomplete
end

-- Read the exact saved edition in the worker. Pass only one position per
-- indexed copy across the pipe, even when the catalog has thousands of rows.
function M.saved_catalog(library,settings,codec,scope,anchor,rows,current)
    if not rows then return nil end
    local snapshot=Catalog.read_saved_catalog(library,settings,codec,scope,anchor,current)
    if not snapshot then return nil end
    local saved=Catalog.saved_orders(snapshot,rows)
    local orders={}
    for index=1,#rows do orders[index]=saved and saved[index] or false end
    return {total=#snapshot.chapters,orders=orders}
end

local function catalog_positions(rows,catalog)
    if type(catalog)~='table' or not NativeProtocol.integer(catalog.total,1,Catalog.MAX_CHAPTERS)
        or type(catalog.orders)~='table' or #catalog.orders~=#rows then return nil end
    local by_uid,by_order={},{}
    for index,row in ipairs(rows) do
        local order=catalog.orders[index]
        if order~=false then
            if not NativeProtocol.integer(order,1,catalog.total)
                or by_uid[row.chapter_uid] and by_uid[row.chapter_uid]~=order
                or by_order[order] and by_order[order]~=row.chapter_uid then return nil end
            by_uid[row.chapter_uid],by_order[order]=order,row.chapter_uid
        end
    end
    return by_uid
end

-- Copies with identical source text only need one search. An optional
-- originating chapter limits the search to its edition even if its catalog
-- reference is missing. Prefer that exact copy for same-chapter hits.
function M.group(rows,book_id,account,anchor,saved_catalog)
    if type(rows)~='table' or #rows>Cache.MAX_ENTRIES then return nil end
    local groups,by_key={},{}
    local count=0
    for index in pairs(rows) do
        if not NativeProtocol.integer(index,1,#rows) then return nil end
        count=count+1
    end
    if count~=#rows then return nil end
    for _,row in ipairs(rows) do
        if not Cache.valid_entry(row,book_id,account) then return nil end
        if matches_edition(row,anchor,row.catalog_sha256) then
            local key=row.chapter_uid..'\0'..row.source_sha256
            local chapter=by_key[key]
            if not chapter then
                chapter={title=row.title,uid=row.chapter_uid,copies={}};by_key[key]=chapter;groups[#groups+1]=chapter
            end
            if anchor and row.chapter_uid==anchor.chapter_uid and row.key==anchor.key and row.copy==anchor.copy then
                table.insert(chapter.copies,1,row)
            else
                chapter.copies[#chapter.copies+1]=row
            end
        end
    end
    local positions=saved_catalog and catalog_positions(rows,saved_catalog)
    if not positions then return groups end
    local sort_order,indexed={},{}
    local available=0
    for index,chapter in ipairs(groups) do
        local order=positions[chapter.uid]
        sort_order[chapter]=index
        if order and not indexed[order] then indexed[order]=true;available=available+1 end
    end
    table.sort(groups,function(a,b)
        local left,right=positions[a.uid] or math.huge,positions[b.uid] or math.huge
        if left~=right then return left<right end
        return sort_order[a]<sort_order[b]
    end)
    return groups,{total=saved_catalog.total,indexed=available}
end

function M.requests(state,limit)
    local chapter=state.queue[state.index]
    local requests={{entry=chapter.copies[state.copy],from=state.from,render_sha256=state.render_sha256}}
    for index=state.index+1,math.min(#state.queue,state.index+limit-1) do
        requests[#requests+1]={entry=state.queue[index].copies[1],from=1}
    end
    return requests
end

local function valid_result(result,request,room)
    local entry,from=request.entry,request.from
    if type(result)~='table' or result.error or type(result.hits)~='table' or #result.hits>room
        or not NativeProtocol.integer(result.unresolved,0,Search.MAX_EXAMINED)
        or type(result.complete)~='boolean'
        or not result.complete and not NativeProtocol.integer(result.next_byte,from+1,Coordinates.MAX_BYTES*4+1)
        or (not result.complete or request.render_sha256~=nil or #result.hits>0)
            and not Search.valid_render_digest(result.render_sha256)
        or request.render_sha256 and result.render_sha256~=request.render_sha256
        or result.complete and result.next_byte~=nil then return false end
    local last=from-1
    for _,hit in ipairs(result.hits) do
        if type(hit)~='table' or hit.chapter_uid~=entry.chapter_uid
            or not NativeProtocol.integer(hit.byte,last+1,Coordinates.MAX_BYTES*4)
            or result.next_byte and hit.byte>=result.next_byte
            or type(hit.file_id)~='string' or #hit.file_id~=64
            or not hit.file_id:match('^[a-f0-9]+$') or type(hit.context)~='string' or #hit.context>1024
            or type(hit.anchor)~='table' then return false end
        last=hit.byte
    end
    return true
end

function M.accept(state,request,result,room)
    local chapter=state.queue[state.index]
    if not chapter or chapter.copies[state.copy]~=request.entry or state.from~=request.from
        or state.render_sha256~=request.render_sha256 then return nil end
    if not valid_result(result,request,math.min(Search.MAX_HITS,room)) then
        for index=state.copy+1,#chapter.copies do
            -- The entry digest rules out different text cheaply. The search
            -- worker still checks the entire rendered XHTML before resuming.
            if state.from==1 or request.entry.text_digest==chapter.copies[index].text_digest then
                state.copy=index
                return nil
            end
        end
        state.unavailable=state.unavailable+1
        state.index,state.copy,state.from,state.render_sha256=state.index+1,1,1,nil
        return nil
    end
    if result.complete then
        state.checked=state.checked+1
        state.index,state.copy,state.from,state.render_sha256=state.index+1,1,1,nil
    else state.from,state.render_sha256=result.next_byte,result.render_sha256 end
    for _,hit in ipairs(result.hits) do hit.render_sha256=result.render_sha256 end
    return chapter
end

function M.scan_batch(settings,account,keyword,ignore_case,current,requests,room,time_limit_reached)
    local results={}
    for index,request in ipairs(requests) do
        local result=Search.scan(settings,account,request.entry,keyword,request.from,ignore_case,current,
            {max_hits=math.min(Search.MAX_HITS,room),render_sha256=request.render_sha256})
        results[index]=type(result)=='table' and result or {error='unavailable'}
        if type(result)~='table' or result.error or type(result.hits)~='table' then break end
        room=room-#result.hits
        if result.complete~=true or room<=0 or time_limit_reached() then break end
    end
    return {results=results}
end

return M
