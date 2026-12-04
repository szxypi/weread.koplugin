-- Guest category batches only, beside the anonymous category hierarchy.
-- Account-local search/recommendation/similar caches never enter this file.
local Cache=require('weread.lib.discovery_cache')
local M={};M.__index=M
local function public(value)
    return type(value)=='table' and value.kind=='category' and value.source_kind=='public'
end
function M:new(settings,codec)
    local directory=settings.data_dir
    local path=type(directory)=='string' and directory~='' and directory..'/bookstore-public.db' or nil
    local function open(mode)
        if not path then return nil end
        local opened,db=pcall(function() return require('lua-ljsqlite3/init').open(path,mode) end)
        if opened then return db end
    end
    local library={databasePath=function() return path end,openRead=function() return open('ro') end,open=function()
        local db=open()
        if not db then return nil end
        local ok=pcall(function()
            db:exec('PRAGMA busy_timeout=1000')
            db:exec('PRAGMA journal_mode=WAL')
            db:exec('PRAGMA synchronous=NORMAL')
        end)
        if ok then return db end
        pcall(db.close,db);return nil
    end}
    return setmetatable({cache=Cache:new(library,codec)},self)
end
function M:read(query,cursor)
    if query and query.kind~='category' then return nil end
    local value=self.cache:read(query,cursor)
    if public(value) then return value end
end
function M:read_reference(key,generation,cursor)
    local value=self.cache:read_reference(key,generation,cursor)
    if public(value) then return value end
end
function M:visit_saved_books(visit)
    return self.cache:visit_saved_books(visit,true)
end
function M:write(state,previous,continuation)
    if not public(state) or previous and not public(previous) then return nil end
    return self.cache:write(state,previous,continuation)
end
function M:remember(state,position)
    if not public(state) then return false end
    return self.cache:remember(state,position)
end
return M
