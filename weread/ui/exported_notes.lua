local LocalExport=require('weread.lib.local_export')
local Notes=require('weread.lib.notes_export')
local Text=require('weread.lib.utf8_text')
local Open=require('weread.ui.cached_chapter_open')
local Scope=require('weread.ui.page_scope')
local Util=require('weread.lib.plugin_util')
local _,T=Util.tr,Util.T
local M={}
local SCAN_LIMIT=4096
local LIST_LIMIT=128
local formats={txt=true,md=true,json=true}

local function format(name)
    if not Text.valid(name,192) or name:find('[/\\:*?"<>|]') or name:sub(1,1)=='.' then return end
    -- Match names produced by notes_export_file, including legacy exports.
    local serial,ext=name:match('^.+%-%d%d%d%d%d%d%d%d%-%d%d%d%d%d%d%-([1-9]%d*)%.([a-z]+)$')
    if serial and #serial<=5 and tonumber(serial)<=10000 and formats[ext] then return ext end
end

local function directory_stamp(lfs,dir)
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

local function file_stamp(lfs,path)
    local info=lfs.symlinkattributes(path)
    if info and info.mode=='file' and (not info.nlink or info.nlink<=1)
        and info.size>0 and info.size<=Notes.MAX_OUTPUT_BYTES then
        return Open.stamp(path),info.modification
    end
end

local function scan(lfs,dir)
    local directory,missing=directory_stamp(lfs,dir)
    if not directory then return missing and {rows={}} or nil end
    local rows,limited,count={},false,0
    local iterate,handle=lfs.dir(dir)
    for name in iterate,handle do
        if name~='.' and name~='..' then
            count=count+1
            if count>SCAN_LIMIT then handle:close();limited=true;break end
            if format(name) then
                local stamp,modified=file_stamp(lfs,dir..'/'..name)
                if stamp then rows[#rows+1]={name=name,stamp=stamp,modified=modified} end
            end
        end
    end
    if directory_stamp(lfs,dir)~=directory then return end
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

function M.show(host)
    if host._weread_suspended then return false end
    host:closeWeReadUI()
    local lfs=require('libs/libkoreader-lfs')
    local settings=host.settings
    local dir=Notes.directory(settings)
    if not dir then host:showInfo(_('Could not read the exported notes folder.'));return false end
    local scope=Scope.capture(host,host.shelf_view)
    local function current()
        return not host._weread_suspended and host.settings==settings and Notes.directory(settings)==dir and scope()
    end
    return Open.start(host,nil,current,function() return scan(lfs,dir) end,function(result)
        if not result or result.directory and directory_stamp(lfs,dir)~=result.directory then
            host:showInfo(_('Could not read the exported notes folder.'))
            return
        end
        local rows,menu={},nil
        for _i,file in ipairs(result.rows) do
            local ext=format(file.name)
            if ext then rows[#rows+1]={text=file.name,stamp=file.stamp,format=ext,index=#rows+1} end
        end
        local function open(item)
            if host._discovery_menu~=menu or not current() or not item.index or rows[item.index]~=item
                or menu:getPageNumber(item.index)~=menu.page then return end
            local path=dir..'/'..item.text
            if directory_stamp(lfs,dir)~=result.directory or file_stamp(lfs,path)~=item.stamp then
                host:showInfo(_('The exported notes file is unavailable or has changed.'))
                return
            end
            if item.format=='json' and not require('document/documentregistry'):getProviders(path) then
                host:showInfo(T(_('JSON export saved to:\n%1'),path))
                return
            end
            return LocalExport.open(host,path)
        end
        menu=host:showList(_('Exported notes'),rows,_('No exported notes found.'),{
            subtitle=result.limited and _('Showing a limited number of exports.') or nil,
            on_choice=open,
        })
        if not menu then return end
        host._discovery_menu=menu
        local on_close=menu.onCloseWidget
        menu.onCloseWidget=function(widget,...)
            if host._discovery_menu==widget then host._discovery_menu=nil end
            if on_close then return on_close(widget,...) end
        end
    end,{max_bytes=65536,message=_('Finding exported notes…')})
end

return M
