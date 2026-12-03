local LocalExport=require('weread.lib.local_export')
local Notes=require('weread.lib.notes_export')
local Text=require('weread.lib.utf8_text')
local Open=require('weread.ui.cached_chapter_open')
local Popup=require('weread.ui.shelf_popup')
local Query=require('weread.lib.search_query')
local Scope=require('weread.ui.page_scope')
local Search=require('weread.lib.shelf_search')
local UI=require('ui/uimanager')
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

local function scan(lfs,dir,query)
    local directory,missing=directory_stamp(lfs,dir)
    if not directory then return missing and {rows={}} or nil end
    local needle=Search.prepare(query)
    local terms=needle and Search.terms(needle)
    local rows,limited,count={},false,0
    local iterate,handle=lfs.dir(dir)
    for name in iterate,handle do
        if name~='.' and name~='..' then
            count=count+1
            if count>SCAN_LIMIT then handle:close();limited=true;break end
            if format(name) and (not needle or Search.matches({title=name},needle,terms)) then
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

local function menu_rows(result)
    local rows={}
    for _,file in ipairs(result.rows) do
        local ext=format(file.name)
        if ext then rows[#rows+1]={text=file.name,stamp=file.stamp,format=ext,index=#rows+1} end
    end
    return rows
end

local function subtitle(result,query)
    if not result.limited then return query end
    local limit=_('Showing a limited number of exports.')
    return query=='' and limit or T(_('%1 · %2'),limit,query)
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
    return Open.start(host,nil,current,function() return scan(lfs,dir,'') end,function(result)
        if not result or result.directory and directory_stamp(lfs,dir)~=result.directory then
            host:showInfo(_('Could not read the exported notes folder.'))
            return
        end
        local rows,menu=menu_rows(result),nil
        local query,browse='',nil
        local function active()
            return host._discovery_menu==menu and not menu._shelf_closed and current()
        end
        local function open(item)
            if not active() or UI:getTopmostVisibleWidget()~=menu or host._cached_chapter_open
                or not item.index or rows[item.index]~=item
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
            subtitle=subtitle(result,query),left_icon='appbar.search',on_choice=open,
        })
        if not menu then return end
        host._discovery_menu=menu

        local function search(next_query)
            local page=menu.page
            local focused=menu:getFocusItem()
            local position={first=menu:getFirstVisibleItemIndex(),name=focused and focused.entry and focused.entry.text}
            local function live()
                local top,job=UI:getTopmostVisibleWidget(),host._cached_chapter_open
                return active() and menu.page==page and not menu._shelf_popup
                    and (top==menu or job and job.owner==menu and top==job.busy)
            end
            return Open.start(host,menu,live,function() return scan(lfs,dir,next_query) end,function(found)
                if not found or found.directory~=result.directory or directory_stamp(lfs,dir)~=found.directory then
                    host:showInfo(_('Could not read the exported notes folder.'))
                    return
                end
                if query=='' and next_query~='' then browse=position end
                local restore=next_query=='' and browse or nil
                if next_query=='' then browse=nil end
                result,query=found,next_query
                rows=menu_rows(found)
                if #rows==0 then
                    local empty=query=='' and 'No exported notes found.' or 'No matching exported notes.'
                    rows[1]={text=_(empty),select_enabled=false}
                end
                local focus
                if restore and restore.name then
                    for index,row in ipairs(rows) do if row.text==restore.name then focus=index;break end end
                end
                menu.itemnumber=focus
                menu.subtitle=subtitle(found,query)
                menu:switchItemTable(nil,rows,focus or restore and restore.first,nil,menu.subtitle)
                menu.itemnumber=nil
            end,{max_bytes=65536,message=_('Finding exported notes…')})
        end

        menu.onLeftButtonTap=function()
            if not active() or UI:getTopmostVisibleWidget()~=menu or menu._shelf_popup
                or host.busy_message or host._cached_chapter_open then return true end
            local dialog
            local function submit(value)
                if not active() or not Popup.current(menu,dialog) then return end
                local next_query=Query.trim(value)
                if not Text.valid(next_query,1024,true) then host:showInfo(_('Search text is too long or invalid.'));return end
                Popup.close(menu)
                if query~='' or next_query~='' then search(next_query) end
            end
            dialog=require('ui/widget/inputdialog'):new{
                title=_('Find exported notes'),input=query,input_type='text',buttons={{
                    {text=_('Clear'),callback=function() submit('') end},
                    {text=_('Search'),is_enter_default=true,callback=function() submit(dialog:getInputText()) end},
                    {text=_('Cancel'),id='close',callback=function()
                        if Popup.current(menu,dialog) then Popup.close(menu) end
                    end},
                }},
            }
            return Popup.show(menu,dialog,function(widget) host:showInputDialog(widget) end)
        end
        local goto_page=menu.onGotoPage
        menu.onGotoPage=function(widget,page,...)
            if widget.page~=page then
                Open.cancel(host,widget)
                Popup.close(widget)
            end
            return goto_page(widget,page,...)
        end
        local on_close=menu.onCloseWidget
        menu.onCloseWidget=function(widget,...)
            widget._shelf_closed=true
            if host._discovery_menu==widget then host._discovery_menu=nil end
            Open.cancel(host,widget)
            Popup.close(widget)
            if on_close then return on_close(widget,...) end
        end
    end,{max_bytes=65536,message=_('Finding exported notes…')})
end

return M
