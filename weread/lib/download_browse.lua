local Protocol=require('weread.lib.protocol')
local Query=require('weread.lib.search_query')
local Search=require('weread.lib.shelf_search')
local ShelfSnapshot=require('weread.lib.shelf_snapshot')
local ShelfTime=require('weread.lib.shelf_time')
local M={KEY='download_library_browse_v1',copy_types={'all','standard','eink','both','saved_text'},
    sort_orders={'title','author_asc','author_desc','recent','oldest','progress_desc','progress_asc'}}
local known={}
for _,kind in ipairs(M.copy_types) do known[kind]=true end
local known_sort={}
for _,order in ipairs(M.sort_orders) do known_sort[order]=true end

function M.new()
    return {version=1,copy_type='all',sort='title',query='',unfiltered={},matches={}}
end

function M.positions(browse)
    return browse.query=='' and browse.unfiltered or browse.matches
end

local function position_map(value)
    local positions={}
    if type(value)~='table' then return positions end
    for _,kind in ipairs(M.copy_types) do
        local position=value[kind]
        if type(position)=='table' then
            local anchor=position.anchor
            if type(anchor)~='number' or not (anchor>=1 and anchor%1==0) then anchor=nil end
            local book=ShelfSnapshot.persisted_identity(position.book_id)
            local focus=ShelfSnapshot.persisted_identity(position.focus_book_id)
            if anchor or book or focus then positions[kind]={anchor=anchor,book_id=book,focus_book_id=focus} end
        end
    end
    return positions
end

function M.normalize(value)
    if type(value)~='table' or value.version~=1 or not known[value.copy_type] then return end
    local query=value.query
    if type(query)~='string' or #query>1024 or query:find('[%z%c]')
        or Protocol.utf8_substr(query,#query)~=query then return end
    return {version=1,copy_type=value.copy_type,sort=known_sort[value.sort] and value.sort or 'title',
        query=query,unfiltered=position_map(value.unfiltered),
        matches=query~='' and position_map(value.matches) or {}}
end

local function same_positions(left,right)
    for _,kind in ipairs(M.copy_types) do
        local a,b=left[kind],right[kind]
        if (a==nil)~=(b==nil) then return false end
        if a and (a.anchor~=b.anchor or a.book_id~=b.book_id or a.focus_book_id~=b.focus_book_id) then return false end
    end
    return true
end

function M.same(a,b)
    return a and b and a.copy_type==b.copy_type and a.sort==b.sort and a.query==b.query
        and same_positions(a.unfiltered,b.unfiltered) and same_positions(a.matches,b.matches)
end

function M.needs_worker(rows,query)
    if query=='' then return false end
    if #rows>128 then return true end
    local bytes=0
    for _,row in ipairs(rows) do
        bytes=bytes+#(row.title or '')+#(row.author or '')+#(row.authors or '')+#row.bookId
        if bytes>64*1024 then return true end
    end
    return false
end

-- Return one byte per row so a background search can reuse the original
-- inventory without serializing large matching books again.
function M.match(rows,query,normalize)
    if query=='' then return '' end
    local needle=Search.prepare(query)
    local terms=Search.terms(needle)
    normalize=normalize or Search.cached_fold()
    local flags={}
    for index,row in ipairs(rows) do
        flags[index]=Search.matches(row,needle,terms,normalize) and '1' or '0'
    end
    return table.concat(flags)
end

function M.matching(rows,query,flags)
    if type(flags)~='string' then return nil end
    if query=='' then return flags=='' and rows or nil end
    if #flags~=#rows or flags:find('[^01]') then return nil end
    local matches={}
    for index,row in ipairs(rows) do
        if flags:byte(index)==49 then matches[#matches+1]=row end
    end
    return matches
end

function M.filter(rows,kind)
    if kind=='all' then return rows end
    local books={}
    for _,row in ipairs(rows) do
        local standard=row._download_standard or row._retained_epub
        if kind=='standard' and standard or kind=='eink' and row._download_eink
            or kind=='both' and standard and row._download_eink
            or kind=='saved_text' and row._saved_text then
            books[#books+1]=row
        end
    end
    return books
end

function M.progress_sort(sort)
    return sort=='progress_asc' or sort=='progress_desc'
end

-- The inventory arrives in title order. Keep it for ties and unknown values.
function M.order(rows,sort,normalize)
    local progress=M.progress_sort(sort)
    local author=sort=='author_asc' or sort=='author_desc'
    local by_time=sort=='recent' or sort=='oldest'
    if (not progress and not author and not by_time) or #rows<2 then return rows end
    if author then normalize=normalize or Search.cached_fold() end
    local ranked={}
    for index,row in ipairs(rows) do
        local value
        if progress then
            value=row._shelf_progress_local and row._shelf_progress_exact
                or row._shelf_native_estimate or row._shelf_progress_exact
            if type(value)~='number' or not (value>=0 and value<=100) then value=nil end
        elseif author then
            local name=Query.trim(row.author)
            if name=='' then name=Query.trim(row.authors) end
            if name~='' then value=normalize(name) end
            if value=='' then value=nil end
        else
            value=ShelfTime.value(row.readUpdateTime)
        end
        ranked[index]={row=row,index=index,value=value}
    end
    table.sort(ranked,function(a,b)
        if a.value==b.value then return a.index<b.index end
        if a.value==nil then return false end
        if b.value==nil then return true end
        if sort=='progress_asc' or sort=='author_asc' or sort=='oldest' then return a.value<b.value end
        return a.value>b.value
    end)
    local books={}
    for index,item in ipairs(ranked) do books[index]=item.row end
    return books
end

return M
