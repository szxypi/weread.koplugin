-- The most recent offline Back destination for each of several books.
local Access=require('weread.lib.read_access')
local Identity=require('weread.lib.book_file_identity')
local M={}
local KEY='chapter_link_return_v1'
local MAX_BOOKS=16

local function revision(value)
    return type(value)=='number' and value>0 and value%1==0 and value<1e15
end

local function text(value,limit)
    return type(value)=='string' and #value>0 and #value<=limit and not value:find('[%z%c]')
end

local function digest(value)
    return type(value)=='string' and #value==64 and value:match('^[a-f0-9]+$')~=nil
end

local function bounded_number(value)
    return type(value)=='number' and value>=0 and value<1e15
end

local function viewport(value)
    if type(value)~='table' or value.view_mode~='scroll' then return end
    local result={view_mode='scroll'}
    for _,name in ipairs({'pos','height','pages','viewport_height','viewport_width','footer_height'}) do
        if bounded_number(value[name]) then result[name]=value[name] end
    end
    for _,name in ipairs({'footer_visible','footer_reclaims'}) do
        if type(value[name])=='boolean' then result[name]=value[name] end
    end
    local hash=value.rendering_hash
    if type(hash)=='number' and math.abs(hash)<1e15 or text(hash,4096) then result.rendering_hash=hash end
    return result
end

local function position(value)
    if type(value)~='table' or not text(value.xpointer,8192) then return end
    return {xpointer=value.xpointer,
        marker_xpointer=text(value.marker_xpointer,8192) and value.marker_xpointer or nil,
        viewport=viewport(value.viewport)}
end

local function file(value)
    if type(value)~='table' or not text(value.path,4096) or value.path:sub(1,1)~='/'
        or not value.path:lower():match('%.epub$') or type(value.uid)~='string' or not Access.book_id(value.uid)
        or not digest(value.file_id) or not digest(value.sha256) or not text(value.stamp,144)
        or not value.stamp:match('^%-?%d+:%-?%d+:%d+:%-?%d+:%-?%d+$') then return end
    local copy={path=value.path,uid=value.uid,file_id=value.file_id,sha256=value.sha256,stamp=value.stamp}
    if digest(value.archive_sha256) then copy.archive_sha256=value.archive_sha256 end
    if value.combined then
        local combined=value.combined
        if value.native or type(combined)~='table' or not digest(combined.opf_hash)
            or not text(combined.render_path,1024) or type(combined.partial)~='boolean' then return end
        copy.combined={kind='combined',file_id=value.file_id,opf_hash=combined.opf_hash,
            render_path=combined.render_path,partial=combined.partial}
    elseif value.native==true then
        copy.native=true
    end
    return copy
end

function M.imported(id)
    return type(id)=='string' and id:sub(1,3)=='CB_' and Access.display_book_id(id)==id
end

local function bound(host,scope,account)
    return type(scope)=='table' and host.library_db and host.library_db:accountKey()==account
        and host.settings:auth_scope_matches(scope)
end

local function record(scope,account,value)
    if type(scope)~='table' or type(value)~='table' or value.schema~=1 or not text(account,64)
        or value.account~=account or value.vid~=scope.vid or value.epoch~=scope.epoch
        or type(value.book_id)~='string' or not Access.display_book_id(value.book_id)
        or value.revision~=nil and not revision(value.revision)
        or type(value.version)~='number' or Identity.version(value.version)~=value.version or not digest(value.catalog) then return end
    local origin,arrival=file(value.origin),file(value.arrival)
    local location=position(value.location)
    if not origin or not arrival or origin.path==arrival.path or not location then return end
    local kind=value.catalog_kind
    if kind=='native_sources' and (not origin.native or not arrival.native)
        or kind~='native_sources' and kind~='download' and kind~='regular' then return end
    if value.version==0 and (not M.imported(value.book_id) or kind~='regular' or origin.native or arrival.native
        or origin.combined or arrival.combined or origin.uid==arrival.uid
        or not origin.archive_sha256 or not arrival.archive_sha256) then return end
    return {schema=1,account=account,vid=scope.vid,epoch=scope.epoch,book_id=value.book_id,version=value.version,
        catalog=value.catalog,catalog_kind=kind,origin=origin,arrival=arrival,location=location,revision=value.revision}
end

local function read(library)
    if not library or not library.getProfileState then return end
    local ok,value=pcall(library.getProfileState,library,KEY)
    if ok then return value end
end

local function entries(state)
    if state==nil then return {},0 end
    if type(state)~='table' then return end
    if state.schema==1 then return {state},0 end -- A previous single-book receipt.
    if state.schema~=2 or not revision(state.revision) or type(state.books)~='table' or #state.books>MAX_BOOKS then return end
    local seen,count={},0
    for i,item in pairs(state.books) do
        if type(i)~='number' or i%1~=0 or i<1 or i>#state.books or type(item)~='table'
            or item.schema~=1 or type(item.book_id)~='string' or not Access.display_book_id(item.book_id)
            or seen[item.book_id] or item.revision~=nil and (not revision(item.revision) or item.revision>state.revision) then return end
        count=count+1;seen[item.book_id]=true
    end
    if count==#state.books then return state.books,state.revision end
end

function M.read(host,book_id)
    if type(book_id)~='string' or not Access.display_book_id(book_id) then return end
    for _,item in ipairs(entries(read(host.library_db)) or {}) do
        if item.book_id==book_id then return item end
    end
end

function M.load(host,current,raw)
    if not current or not raw or not bound(host,current.auth,current.owner) then return end
    local value=record(current.auth,current.owner,raw)
    if value and value.book_id==current.book_id and value.version==current.book_version
        and value.arrival.path==current.path and value.arrival.file_id==current.file_id
        and (value.arrival.native==true)==(current.native~=nil)
        and (value.arrival.combined~=nil)==(current.combined~=nil) then
        return value
    end
end

local function change(host,scope,account,update)
    local library=host.library_db
    if not library or not library.compareProfileState then return end
    -- A second process may have updated a different book. Compare against the
    -- full current row again before attempting a bounded retry.
    for _=1,3 do
        if not bound(host,scope,account) then return end
        local previous=read(library)
        local books,last=entries(previous)
        if not books or not revision(last+1) then return end
        local next_books=update(books,last+1)
        if not next_books or not bound(host,scope,account) then return end
        local ok,changed=pcall(library.compareProfileState,library,KEY,previous,
            {schema=2,revision=last+1,books=next_books},true)
        if not ok or changed then return ok and changed end
    end
end

function M.remember(host,scope,account,value)
    value.schema,value.account,value.vid,value.epoch,value.revision=1,account,scope.vid,scope.epoch,nil
    local saved=record(scope,account,value)
    if not saved then return end
    return change(host,scope,account,function(books,next_revision)
        saved.revision=next_revision
        local next_books={saved}
        for _,item in ipairs(books) do
            if #next_books==MAX_BOOKS then break end
            if item.book_id~=saved.book_id then
                local other=record(scope,account,item)
                if other then next_books[#next_books+1]=other end
            end
        end
        return next_books
    end)
end

local function same(left,right)
    if type(left)~=type(right) then return false end
    if type(left)~='table' then return left==right end
    for key,value in pairs(left) do if not same(value,right[key]) then return false end end
    for key in pairs(right) do if left[key]==nil then return false end end
    return true
end

function M.current(host,raw)
    return same(raw,M.read(host,raw.book_id))
end

function M.consume(host,scope,account,raw)
    local previous=record(scope,account,raw)
    if not previous then return end
    return change(host,scope,account,function(books)
        local next_books,removed={},false
        for _,item in ipairs(books) do
            if item.book_id==previous.book_id then
                if not same(previous,record(scope,account,item)) then return end
                removed=true
            else
                next_books[#next_books+1]=item
            end
        end
        if removed then return next_books end
    end)
end

return M
