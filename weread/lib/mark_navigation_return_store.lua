-- One verified cross-file return per account and navigation kind.
local M={}
local KEYS={note='mark_navigation_return_v1',search='search_navigation_return_v1'}

local function text(value,limit)
    return type(value)=='string' and #value>0 and #value<=limit and not value:find('[%z%c]')
end

local function file(value)
    return type(value)=='table' and text(value.path,4096) and value.path:sub(1,1)=='/'
        and value.path:lower():match('%.epub$') and text(value.stamp,144)
        and value.stamp:match('^%-?%d+:%-?%d+:%d+:%-?%d+:%-?%d+$')
        and type(value.sha256)=='string' and #value.sha256==64 and value.sha256:match('^[a-f0-9]+$')
end

local function point(value)
    if type(value)~='table' or not text(value.xpointer,8192) then return end
    local saved={xpointer=value.xpointer}
    local viewport=value.viewport
    if type(viewport)~='table' or viewport.view_mode~='scroll' then return saved end
    saved.viewport={view_mode='scroll'}
    for _,key in ipairs({'pos','height','pages','viewport_width','viewport_height','footer_height'}) do
        local n=viewport[key]
        if type(n)=='number' and n>=0 and n<1e15 then saved.viewport[key]=n end
    end
    for _,key in ipairs({'footer_visible','footer_reclaims'}) do
        if type(viewport[key])=='boolean' then saved.viewport[key]=viewport[key] end
    end
    local hash=viewport.rendering_hash
    if type(hash)=='number' and math.abs(hash)<1e15 or text(hash,4096) then saved.viewport.rendering_hash=hash end
    return saved
end

local function read(db,kind)
    local ok,value=pcall(db.getProfileState,db,KEYS[kind])
    return ok and value or nil
end

local function write(db,kind,old,value)
    local ok,changed=pcall(db.compareProfileState,db,KEYS[kind],old,value,true)
    return ok and changed==true
end

local function revision(state)
    local value=type(state)=='table' and state.revision
    if type(value)=='number' and value>=1 and value<1e15 and value%1==0 then return value end
end

function M.reserve(db,kind)
    local old=read(db,kind)
    local next_revision=(revision(old) or 0)+1
    if next_revision>=1e15 then return end
    local reservation={revision=next_revision}
    if write(db,kind,old,reservation) then return reservation end
end

function M.save(db,reservation,origin,result)
    local location=point(origin.point)
    if not location or not file(result.origin) or not file(result.arrival) then return end
    local state={revision=reservation.revision,account=origin.account,vid=origin.scope.vid,epoch=origin.scope.epoch,
        data_dir=origin.data_dir,origin=result.origin,arrival=result.arrival,point=location}
    if write(db,origin.kind,reservation,state) then return state end
end

function M.load(db,kind,account,scope,data_dir)
    local state=read(db,kind)
    if not revision(state) or state.account~=account or state.vid~=scope.vid or state.epoch~=scope.epoch
        or state.data_dir~=data_dir or not file(state.origin) or not file(state.arrival)
        or state.origin.path==state.arrival.path then return end
    local location=point(state.point)
    if location then
        return state,{path=state.origin.path,stamp=state.origin.stamp,data_dir=data_dir,account=account,
            scope=scope,point=location,kind=kind}
    end
end

function M.owns(db,kind,state)
    local current=read(db,kind)
    return current and current.revision==state.revision and current.point~=nil
end

function M.consume(db,kind,state)
    write(db,kind,state,{revision=state.revision})
end

return M
