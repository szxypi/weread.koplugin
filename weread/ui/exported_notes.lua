local Notes=require('weread.lib.notes_export')
local Search=require('weread.lib.exported_notes_search')
local Text=require('weread.lib.utf8_text')
local Open=require('weread.ui.cached_chapter_open')
local Popup=require('weread.ui.shelf_popup')
local Query=require('weread.lib.search_query')
local Scope=require('weread.ui.page_scope')
local UI=require('ui/uimanager')
local Util=require('weread.lib.plugin_util')
local _,T=Util.tr,Util.T
local M={}

local function menu_rows(result,batch)
    local rows={}
    if batch then
        if batch>1 then rows[1]={text=_('Previous results'),batch=batch-1} end
        rows[#rows+1]={text=T(_('Notes searched: %1. Files skipped: %2.'),result.checked,result.skipped),select_enabled=false}
        if #result.rows==0 then
            rows[#rows+1]={text=_('No matching note text in this batch.'),select_enabled=false}
        end
    end
    for _,file in ipairs(result.rows) do
        local ext=Search.format(file.name)
        if ext then rows[#rows+1]={text=file.name,stamp=file.stamp,format=ext,separate_terms=file.separate_terms} end
    end
    if batch and result.after then rows[#rows+1]={text=_('Continue searching note text'),batch=batch+1} end
    for index,row in ipairs(rows) do row.index=index end
    return rows
end

local function subtitle(result,query,body)
    if body then query=T(_('Note text: %1'),query) end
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
    return Open.start(host,nil,current,function() return Search.names(lfs,dir,'') end,function(result)
        if not result or result.directory and Search.directory_stamp(lfs,dir)~=result.directory then
            host:showInfo(_('Could not read the exported notes folder.'))
            return
        end
        local rows,menu=menu_rows(result),nil
        local query,browse,body='',nil,nil
        local search
        local function active()
            return host._discovery_menu==menu and not menu._shelf_closed and current()
        end
        local function open(item)
            if not active() or UI:getTopmostVisibleWidget()~=menu or host._cached_chapter_open
                or not item.index or rows[item.index]~=item
                or menu:getPageNumber(item.index)~=menu.page then return end
            if item.batch then return search(query,body,item.batch) end
            if not item.format then return end
            local path=dir..'/'..item.text
            if Search.directory_stamp(lfs,dir)~=result.directory or Search.file_stamp(lfs,path)~=item.stamp then
                host:showInfo(_('The exported notes file is unavailable or has changed.'))
                return
            end
            if item.format=='json' and not require('document/documentregistry'):getProviders(path) then
                host:showInfo(T(_('JSON export saved to:\n%1'),path))
                return
            end
            local match
            if body then
                match={text=item.separate_terms and Query.words(query)[1] or query,
                    stamp=item.stamp,directory=result.directory}
            end
            return require('weread.ui.exported_note_return').open(host,path,match)
        end
        menu=host:showList(_('Exported notes'),rows,_('No exported notes found.'),{
            subtitle=subtitle(result,query),left_icon='appbar.search',on_choice=open,
        })
        if not menu then return end
        host._discovery_menu=menu

        search=function(next_query,next_body,batch)
            local page=menu.page
            local focused=menu:getFocusItem()
            local position={first=menu:getFirstVisibleItemIndex(),name=focused and focused.entry and focused.entry.text}
            local function live()
                local top,job=UI:getTopmostVisibleWidget(),host._cached_chapter_open
                return active() and menu.page==page and not menu._shelf_popup
                    and (top==menu or job and job.owner==menu and top==job.busy)
            end
            return Open.start(host,menu,live,function()
                if next_body then return Search.text(lfs,dir,next_query,next_body.cursors[batch],next_body.manifest) end
                return Search.names(lfs,dir,next_query)
            end,function(found)
                if not found or found.directory~=result.directory or Search.directory_stamp(lfs,dir)~=found.directory then
                    host:showInfo(_('Could not read the exported notes folder.'))
                    return
                end
                if found.changed then
                    host:showInfo(_('The exported notes list changed. Start the text search again.'))
                    return
                end
                if query=='' and next_query~='' then browse=position end
                local restore=next_query=='' and browse or nil
                if next_query=='' then browse=nil end
                if next_body then
                    if next_body==body then next_body.positions[body.batch]=position end
                    restore=next_body.positions[batch]
                    next_body.manifest,next_body.batch=found.manifest,batch
                    local index=batch+1
                    if next_body.cursors[index]~=found.after then
                        while next_body.cursors[index] do
                            next_body.cursors[index],next_body.positions[index]=nil,nil
                            index=index+1
                        end
                    end
                    next_body.cursors[batch+1]=found.after
                end
                result,query,body=found,next_query,next_body
                rows=menu_rows(found,batch)
                if #rows==0 then
                    local empty=query=='' and 'No exported notes found.' or 'No matching exported notes.'
                    rows[1]={text=_(empty),select_enabled=false}
                end
                local focus
                if restore and restore.name then
                    for index,row in ipairs(rows) do if row.text==restore.name then focus=index;break end end
                end
                menu.itemnumber=focus
                menu.subtitle=subtitle(found,query,body)
                menu:switchItemTable(nil,rows,focus or restore and restore.first,nil,menu.subtitle)
                menu.itemnumber=nil
            end,{max_bytes=65536,message=_(next_body and 'Searching note text…' or 'Finding exported notes…')})
        end

        menu.onLeftButtonTap=function()
            if not active() or UI:getTopmostVisibleWidget()~=menu or menu._shelf_popup
                or host.busy_message or host._cached_chapter_open then return true end
            local dialog
            local function submit(value,search_text)
                if not active() or not Popup.current(menu,dialog) then return end
                local next_query=Query.trim(value)
                if not Text.valid(next_query,1024,true) then host:showInfo(_('Search text is too long or invalid.'));return end
                Popup.close(menu)
                if search_text and next_query~='' then
                    search(next_query,{cursors={},positions={}},1)
                elseif query~='' or next_query~='' then search(next_query) end
            end
            dialog=require('ui/widget/inputdialog'):new{
                title=_('Find exported notes'),input=query,input_type='text',buttons={{
                    {text=_('Clear'),callback=function() submit('') end},
                    {text=_('Search file names'),is_enter_default=not body,callback=function() submit(dialog:getInputText()) end},
                    {text=_('Cancel'),id='close',callback=function()
                        if Popup.current(menu,dialog) then Popup.close(menu) end
                    end},
                },{{text=_('Search note text'),is_enter_default=body~=nil,callback=function() submit(dialog:getInputText(),true) end}}},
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
