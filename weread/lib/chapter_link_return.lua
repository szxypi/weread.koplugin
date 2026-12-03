-- One offline Back destination per account. Native history stays in memory.
local Access=require('weread.lib.read_access')
local Identity=require('weread.lib.book_file_identity')
local M={}
local KEY='chapter_link_return_v1'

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
    return host.library_db and host.library_db:accountKey()==account and host.settings:auth_scope_matches(scope)
end

local function record(host,scope,account,value)
    if type(value)~='table' or value.schema~=1 or not text(account,64) or not bound(host,scope,account)
        or value.account~=account or value.vid~=scope.vid or value.epoch~=scope.epoch
        or type(value.book_id)~='string' or not Access.display_book_id(value.book_id)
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
        catalog=value.catalog,catalog_kind=kind,origin=origin,arrival=arrival,location=location}
end

local function read(library)
    if not library or not library.getProfileState then return end
    local ok,value=pcall(library.getProfileState,library,KEY)
    if ok then return value end
end

function M.read(host)
    local raw=read(host.library_db)
    if type(raw)=='table' and raw.schema==1 then return raw end
end

function M.load(host,current,raw)
    if not current or not raw then return end
    local value=record(host,current.auth,current.owner,raw)
    if value and value.book_id==current.book_id and value.version==current.book_version
        and value.arrival.path==current.path and value.arrival.file_id==current.file_id
        and (value.arrival.native==true)==(current.native~=nil)
        and (value.arrival.combined~=nil)==(current.combined~=nil) then
        return value
    end
end

function M.remember(host,scope,account,value)
    local library=host.library_db
    if not library or not library.compareProfileState then return end
    value.schema,value.account,value.vid,value.epoch=1,account,scope.vid,scope.epoch
    local saved=record(host,scope,account,value)
    if not saved then return end
    local previous=read(library)
    if bound(host,scope,account) then
        pcall(library.compareProfileState,library,KEY,previous,saved,true)
    end
end

function M.consume(host,scope,account,raw)
    local library=host.library_db
    if library and library.deleteProfileStateIf and record(host,scope,account,raw) then
        pcall(library.deleteProfileStateIf,library,KEY,raw,true)
    end
end

return M
