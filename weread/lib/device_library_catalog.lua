-- File names and stat metadata suffice to browse an unopened EPUB library.
-- The caller runs scans off the UI thread and keeps each result batch for paging.
local lfs = require('libs/libkoreader-lfs')
local ffiUtil = require('ffi/util')
local FileChooser = require('ui/widget/filechooser')
local CachedOpen = require('weread.ui.cached_chapter_open')
local Search = require('weread.lib.shelf_search')
local Query = require('weread.lib.search_query')
local Text = require('weread.lib.utf8_text')
local M = {}

local BATCH = 128
local MAX_ENTRIES, MAX_DIRS, MAX_DEPTH = 24000, 512, 32

local function clean(path)
    return Text.valid(path,4095) and path:sub(1,1) == '/'
        and (path == '/' or path:sub(-1) ~= '/')
        and not path:find('//',1,true) and not (path..'/'):find('/%.%./')
        and not (path..'/'):find('/%./')
end

local function inside(root,path)
    if not clean(root) or not clean(path) then return false end
    if root == path then return true end
    local prefix = root == '/' and '/' or root..'/'
    if path:sub(1,#prefix) ~= prefix then return false end
    for name in path:sub(#prefix+1):gmatch('[^/]+') do
        if name:sub(1,1) == '.' or name:lower():match('%.sdr$') then return false end
    end
    return true
end

local function dir_stamp(info)
    if info and info.mode == 'directory' then return ('%.0f:%.0f'):format(info.dev,info.ino) end
end

function M.current(root,row)
    if type(row) ~= 'table' or not inside(root,row.path) or
        type(row.stamp) ~= 'string' or ffiUtil.realpath(row.path) ~= row.path then return false end
    local info = lfs.symlinkattributes(row.path)
    if row.kind == 'directory' then return dir_stamp(info) == row.stamp end
    return row.kind == 'file' and row.path:lower():match('%.epub$') ~= nil and CachedOpen.stamp_info(info) == row.stamp
end

-- Prefix each numerical run with its significant length. This orders even
-- very long chapter numbers without converting them to floating point.
local function sort_key(folded)
    return (folded:gsub('%d+',function(run)
        local digits = run:match('[1-9]%d*$') or '0'
        return ('0%03d%s'):format(#digits,digits)
    end))
end

local function before(a,b,sort)
    if a.kind ~= b.kind then return a.kind == 'directory' end
    if sort == 'modified' and a.mtime ~= b.mtime then return a.mtime > b.mtime end
    if a.key ~= b.key then return a.key < b.key end
    if #a.name ~= #b.name then return #a.name < #b.name end
    return a.path < b.path
end

-- Only the next batch needs memory, even for directories with thousands of books.
local function insert(rows,row,sort,info)
    local count = #rows
    if count == BATCH then
        if not before(row,rows[count],sort) then return end
        rows[count] = nil
        count = count - 1
    end
    row.stamp = row.kind == 'file' and CachedOpen.stamp_info(info) or dir_stamp(info)
    local low, high = 1, count+1
    while low < high do
        local mid = math.floor((low+high)/2)
        if before(rows[mid],row,sort) then low=mid+1 else high=mid end
    end
    table.insert(rows,low,row)
end

local function cursor(directory,raw)
    if type(raw) ~= 'table' or (raw.kind ~= 'directory' and raw.kind ~= 'file') or
        not inside(directory,raw.path) or not Text.valid(raw.name,255) or
        raw.name ~= raw.path:match('([^/]+)$') or type(raw.mtime) ~= 'number' then return end
    return {kind=raw.kind,path=raw.path,mtime=raw.mtime,name=raw.name,key=sort_key(Search.prepare(raw.name))}
end

function M.scan(root,directory,options)
    options = options or {}
    if type(options) ~= 'table' or not inside(root,directory) then return nil,'invalid' end
    local query, sort = options.query or '', options.sort or 'name'
    if not Text.valid(query,160,true) or (sort ~= 'name' and sort ~= 'modified') then return nil,'invalid' end
    local needle = Search.prepare(Query.trim(query))
    if needle and directory == '/' then return nil,'choose_folder' end
    local terms = needle and Search.terms(needle)
    local after = options.after and cursor(directory,options.after)
    if options.after and not after then return nil,'invalid' end
    local original = lfs.symlinkattributes(directory)
    local stamp = dir_stamp(original)
    if not stamp or ffiUtil.realpath(directory) ~= directory then return nil,'unavailable' end

    local rows, partial, matched = {}, false, 0
    local visited, opened = 0, 0
    local function consider(path,name,kind,info)
        local folded = Search.prepare(name)
        if terms then
            for _,term in ipairs(terms) do
                if not folded:find(term,1,true) then return end
            end
        end
        local row = {kind=kind,path=path,name=name,mtime=info.modification,key=sort_key(folded)}
        if after and not before(after,row,sort) then return end
        matched = matched + 1
        insert(rows,row,sort,info)
    end

    local function visit(folder,expected,depth)
        if depth > MAX_DEPTH or opened >= MAX_DIRS then partial=true; return end
        if ffiUtil.realpath(folder) ~= folder or dir_stamp(lfs.symlinkattributes(folder)) ~= dir_stamp(expected) then
            partial=true; return
        end
        local ok, iter, handle = pcall(lfs.dir,folder)
        if not ok or not iter then partial=true; return end
        opened = opened + 1
        while true do
            local read, name = pcall(iter,handle)
            if not read then
                partial=true
                if handle then pcall(handle.close,handle) end
                break
            end
            if not name then break end
            if name ~= '.' and name ~= '..' then
                visited = visited + 1
                if visited > MAX_ENTRIES then
                    partial=true
                    if handle then pcall(handle.close,handle) end
                    break
                end
                if name:sub(1,1) ~= '.' then
                    local path = (folder == '/' and '' or folder)..'/'..name
                    if not Text.valid(name,255) or #path > 4095 then
                        partial=true
                    else
                        local info = lfs.symlinkattributes(path)
                        if not info then
                            partial=true
                        elseif info.mode == 'directory' and not name:lower():match('%.sdr$') and FileChooser:show_dir(name) then
                            if needle then visit(path,info,depth+1) else consider(path,name,'directory',info) end
                        elseif info.mode == 'file' and name:lower():match('%.epub$') then
                            consider(path,name,'file',info)
                        end
                    end
                end
            end
        end
        local latest = lfs.symlinkattributes(folder)
        if dir_stamp(latest) ~= dir_stamp(expected) or latest.modification ~= expected.modification
            or latest.change ~= expected.change then partial=true end
        return true
    end
    if not visit(directory,original,0) or ffiUtil.realpath(directory) ~= directory
        or dir_stamp(lfs.symlinkattributes(directory)) ~= stamp then return nil,'unavailable' end
    for _,row in ipairs(rows) do row.key=nil end
    return {rows=rows,next_after=matched > BATCH and rows[BATCH] or nil,partial=partial,directory=directory,stamp=stamp}
end

return M
