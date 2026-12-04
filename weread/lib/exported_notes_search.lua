local Crypto=require('weread.lib.crypto')
local Notes=require('weread.lib.notes_export')
local Search=require('weread.lib.shelf_search')
local Text=require('weread.lib.utf8_text')
local M={}
local SCAN_LIMIT=4096
local LIST_LIMIT=128
local TEXT_FILES_PER_BATCH=24
local TEXT_BYTES_PER_BATCH=4*1024*1024
local TEXT_BYTES_PER_FILE=2*1024*1024
local READ_BLOCK=65536
local formats={txt=true,md=true,json=true}
local controls={[9]=true,[10]=true,[13]=true}
local entities={amp='&',lt='<',gt='>'}

function M.format(name)
    if not Text.valid(name,192) or name:find('[/\\:*?"<>|]') or name:sub(1,1)=='.' then return end
    -- Match names produced by notes_export_file, including legacy exports.
    local serial,ext=name:match('^.+%-%d%d%d%d%d%d%d%d%-%d%d%d%d%d%d%-([1-9]%d*)%.([a-z]+)$')
    if serial and #serial<=5 and tonumber(serial)<=10000 and formats[ext] then return ext end
end

function M.directory_stamp(lfs,dir)
    local root=dir:match('^(.*)/exports/notes$')
    if not root or root=='' then return end
    local stamps={}
    for i,path in ipairs({root,root..'/exports',dir}) do
        local info,_,reason=lfs.symlinkattributes(path)
        if not info or info.mode~='directory' then return nil,not info and reason==2 end
        stamps[i]=('%.0f:%.0f'):format(info.dev,info.ino)
    end
    return table.concat(stamps,':')
end

function M.file_stamp(lfs,path)
    local info=lfs.symlinkattributes(path)
    if info and info.mode=='file' and (not info.nlink or info.nlink<=1)
        and info.size>0 and info.size<=Notes.MAX_OUTPUT_BYTES then
        local stamp=('%.0f:%.0f:%.0f:%.0f:%.0f'):format(info.dev,info.ino,info.size,info.modification,info.change)
        return stamp,info.modification,info
    end
end

local function visit(lfs,dir,visit_name)
    local count=0
    local iterate,handle=lfs.dir(dir)
    for name in iterate,handle do
        if name~='.' and name~='..' then
            count=count+1
            if count>SCAN_LIMIT then handle:close();return true end
            local format=M.format(name)
            if format then visit_name(name,format) end
        end
    end
    return false
end

function M.names(lfs,dir,query)
    local directory,missing=M.directory_stamp(lfs,dir)
    if not directory then return missing and {rows={}} or nil end
    local needle=Search.prepare(query)
    local terms=needle and Search.terms(needle)
    local rows={}
    local limited=visit(lfs,dir,function(name)
        if not needle or Search.matches({title=name},needle,terms) then
            local stamp,modified=M.file_stamp(lfs,dir..'/'..name)
            if stamp then rows[#rows+1]={name=name,stamp=stamp,modified=modified} end
        end
    end)
    if M.directory_stamp(lfs,dir)~=directory then return end
    table.sort(rows,function(a,b)
        if a.modified~=b.modified then return a.modified>b.modified end
        return a.name<b.name
    end)
    if #rows>LIST_LIMIT then
        limited=true
        for i=#rows,LIST_LIMIT+1,-1 do rows[i]=nil end
    end
    return {directory=directory,rows=rows,limited=limited}
end

local function read_text(lfs,path,stamp,info)
    -- Reuse the descriptor identity checks and the non-following regular-file
    -- open. The worker closes the descriptor even if the read raises an error.
    local file=require('weread.lib.personal_upload_file').open{path=path,identity=info}
    if not file then return end
    local ok,raw=pcall(function()
        local blocks,remaining={},info.size
        while remaining>0 do
            local block=file:read(math.min(remaining,READ_BLOCK))
            if not block then return end
            blocks[#blocks+1]=block
            remaining=remaining-#block
        end
        return table.concat(blocks)
    end)
    file:close()
    if not ok or not Text.valid(raw,TEXT_BYTES_PER_FILE,false,controls) or M.file_stamp(lfs,path)~=stamp then return end
    if path:sub(-3)=='.md' then
        -- Undo only the literal escaping used by the two export writers.
        raw=raw:gsub('^> ',''):gsub('\n> ','\n'):gsub('\\([\\`*_{}%[%]()#+%.!|~%-])','%1')
        raw=raw:gsub('&([a-z]+);',entities)
    end
    return raw
end

function M.text(lfs,dir,query,first,previous_manifest)
    local directory,missing=M.directory_stamp(lfs,dir)
    if not directory then return missing and {rows={},checked=0,skipped=0} or nil end
    local names={}
    local limited=visit(lfs,dir,function(name,format)
        if format~='json' then names[#names+1]=name end
    end)
    table.sort(names)
    local manifest=Crypto.sha256_hex(table.concat(names,'\0'))
    if previous_manifest and manifest~=previous_manifest then return {changed=true,directory=directory} end
    local needle=Search.prepare(query)
    local terms=Search.terms(needle)
    local rows,checked,skipped,bytes={},0,0,0
    local index=first or 1
    while index<=#names and checked+skipped<TEXT_FILES_PER_BATCH do
        local name=names[index]
        local path=dir..'/'..name
        local stamp,_,info=M.file_stamp(lfs,path)
        local raw
        if info and info.size<=TEXT_BYTES_PER_FILE then
            if bytes+info.size>TEXT_BYTES_PER_BATCH then break end
            bytes=bytes+info.size
            raw=read_text(lfs,path,stamp,info)
        end
        if raw then
            checked=checked+1
            local phrase,folded=Search.find(raw,needle)
            local matched=phrase~=nil
            if not matched and #terms>1 then
                matched=true
                for _,term in ipairs(terms) do
                    if not folded:find(term,1,true) then matched=false;break end
                end
            end
            if matched then rows[#rows+1]={name=name,stamp=stamp,separate_terms=not phrase or nil} end
        else skipped=skipped+1 end
        index=index+1
    end
    if M.directory_stamp(lfs,dir)~=directory then return end
    return {directory=directory,rows=rows,limited=limited,manifest=manifest,checked=checked,skipped=skipped,
        after=index<=#names and index or nil}
end

return M
