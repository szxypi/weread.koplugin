-- Bounded, verified offline chapter-link history per book.
local Access=require('weread.lib.read_access')
local Identity=require('weread.lib.book_file_identity')
local M={}
local KEY='chapter_link_return_v1'
local MAX_BOOKS=16
local MAX_HOPS=4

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

local function hop(scope,account,value)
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

local function same(left,right)
    if type(left)~=type(right) then return false end
    if type(left)~='table' then return left==right end
    for key,value in pairs(left) do if not same(value,right[key]) then return false end end
    for key in pairs(right) do if left[key]==nil then return false end end
    return true
end

local function same_scope(left,right)
    return left.book_id==right.book_id and left.version==right.version and left.catalog==right.catalog
        and left.catalog_kind==right.catalog_kind
end

local function same_file(source,arrival)
    return source.path==arrival.path and source.uid==arrival.uid and source.file_id==arrival.file_id
        and source.sha256==arrival.sha256 and source.archive_sha256==arrival.archive_sha256
        and source.native==arrival.native and same(source.combined,arrival.combined)
        -- KOReader can change ctime when touching the file's access time.
        and source.stamp:match('^(.+):')==arrival.stamp:match('^(.+):')
end

local function connected(newer,older)
    return same_scope(newer,older) and same_file(newer.origin,older.arrival)
end

local function chain(scope,account,items,limit,head)
    if type(items)~='table' or #items>limit then return end
    local length,count=#items,0
    for index in pairs(items) do
        if type(index)~='number' or index%1~=0 or index<1 or index>length then return end
        count=count+1
    end
    if count~=length then return end
    local result,prior={},head
    for index,item in ipairs(items) do
        local edge=hop(scope,account,item)
        if not edge or item.previous~=nil or prior and not connected(prior,edge)
            or head and edge.revision and prior.revision and edge.revision>=prior.revision then return end
        result[index],prior=edge,edge
    end
    return result
end

local function record(scope,account,value)
    if type(value)~='table' then return end
    local back,forward
    if value.schema==1 then
        local head=hop(scope,account,value)
        if not head then return end
        local tail=chain(scope,account,value.previous or {},MAX_HOPS-1,head)
        if not tail or value.previous~=nil and #tail==0 then return end
        back,forward=tail,{}
        table.insert(back,1,head)
    elseif value.schema==2 and revision(value.revision) then
        back=chain(scope,account,value.back,MAX_HOPS)
        forward=chain(scope,account,value.forward,MAX_HOPS)
        if not back or not forward then return end
    else return end
    local before,after=back[1],forward[1]
    if not (before or after) or (before or after).book_id~=value.book_id then return end
    if before and after and (not same_scope(before,after) or not same_file(before.arrival,after.arrival)) then return end
    return {schema=2,book_id=value.book_id,revision=value.revision,back=back,forward=forward}
end

local function read(library)
    if not library or not library.getProfileState then return end
    local ok,value=pcall(library.getProfileState,library,KEY)
    if ok then return value end
end

local function entries(state)
    if state==nil then return {},0 end
    if type(state)~='table' then return end
    if state.schema==1 then return {state},revision(state.revision) and state.revision or 0 end
    if state.schema~=2 or not revision(state.revision) or type(state.books)~='table' or #state.books>MAX_BOOKS then return end
    local seen,count={},0
    for i,item in pairs(state.books) do
        if type(i)~='number' or i%1~=0 or i<1 or i>#state.books or type(item)~='table'
            or item.schema~=1 and item.schema~=2 or type(item.book_id)~='string' or not Access.display_book_id(item.book_id)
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

function M.load(host,current,raw,direction)
    if not current or not raw or not bound(host,current.auth,current.owner) then return end
    local history=record(current.auth,current.owner,raw)
    local stack=history and history[direction or 'back']
    local value=stack and stack[1]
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

local function receipt(scope,account,value)
    if not value then return end
    value.schema,value.account,value.vid,value.epoch,value.revision=1,account,scope.vid,scope.epoch,nil
    return hop(scope,account,value)
end

local function push(stack,edge)
    if edge then table.insert(stack,1,edge) end
    if #stack>MAX_HOPS then table.remove(stack) end
end

local function original_book(books,book_id)
    for _,item in ipairs(books) do
        if item.book_id==book_id then return item end
    end
end

local function replace(books,book_id,current,scope,account)
    local result={}
    if current and (#current.back>0 or #current.forward>0) then result[1]=current end
    for _,item in ipairs(books) do
        if #result==MAX_BOOKS then break end
        if item.book_id~=book_id and record(scope,account,item) then result[#result+1]=item end
    end
    return result
end

function M.remember(host,scope,account,value,expected)
    local saved=receipt(scope,account,value)
    if not saved then return end
    return change(host,scope,account,function(books,next_revision)
        local original=original_book(books,saved.book_id)
        -- Only extend the history that this reader saw before switching files.
        if expected~=nil and not same(original,expected or nil) then return end
        local older=record(scope,account,original)
        local back=older and older.back[1] and connected(saved,older.back[1]) and older.back or {}
        push(back,saved)
        return replace(books,saved.book_id,{schema=2,book_id=saved.book_id,revision=next_revision,back=back,forward={}},
            scope,account)
    end)
end

function M.current(host,raw)
    return same(raw,M.read(host,raw.book_id))
end

function M.move(host,scope,account,raw,direction,value)
    local reverse=receipt(scope,account,value)
    return change(host,scope,account,function(books,next_revision)
        if not same(raw,original_book(books,raw.book_id)) then return end
        local current=record(scope,account,raw)
        local stack=current and current[direction]
        local edge=stack and table.remove(stack,1)
        if not edge then return end
        local opposite=direction=='back' and 'forward' or 'back'
        if reverse and connected(reverse,edge) and connected(edge,reverse) then
            push(current[opposite],reverse)
        else
            -- Without a verified reverse edge, the other stack still starts
            -- at the file that was just left.
            current[opposite]={}
        end
        current.revision=next_revision
        return replace(books,raw.book_id,current,scope,account)
    end)
end

function M.clear(host,scope,account,raw,direction)
    return change(host,scope,account,function(books,next_revision)
        if not same(raw,original_book(books,raw.book_id)) then return end
        local current=record(scope,account,raw)
        if not current then return end
        if direction then
            if not current[direction][1] then return end
            current[direction]={}
            current.revision=next_revision
        else
            current=nil
        end
        return replace(books,raw.book_id,current,scope,account)
    end)
end

return M
