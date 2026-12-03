-- Device-only shelf organisation. This module never sends account requests.
local Model=require('weread.lib.local_shelf_groups')
local OfficialProfile=require('weread.lib.official_gateway_profile')
local Identity=require('weread.lib.shelf_snapshot')
local Popup=require('weread.ui.shelf_popup')
local ShelfSearch=require('weread.lib.shelf_search')
local ShelfGroups=require('weread.lib.shelf_groups')
local Query=require('weread.lib.search_query')
local Text=require('weread.lib.utf8_text')
local UI=require('ui/uimanager')
local _=require('weread.lib.plugin_util').tr
local T=require('weread.lib.plugin_util').T
local M={}
local KEY='shelf_local_groups_v1'

local function commit(host,owner,alive,on_change,base,original,value)
    if not alive() or host.shelf_local_state~=base or host.shelf_local_original~=original then return false end
    if not value then host:showInfo(_('Could not update local group. Check the name and limits.'));return false end
    local db=OfficialProfile.library(host)
    local ok,saved=pcall(db.compareProfileState,db,KEY,original,value)
    if not ok or saved~=true or not alive() then
        if alive() then host:showInfo(_('Local groups changed or could not be saved. Reopen the bookshelf and try again.')) end
        return false
    end
    host.shelf_local_state,host.shelf_local_original=value,value
    Popup.close(owner);on_change();return true
end

function M.available(host,book)
    local db=OfficialProfile.library(host)
    local id=Identity.persisted_id(book)
    if not id or not db or type(db.accountKey)~='function' or type(db.compareProfileState)~='function'
        or not host.shelf_local_owner or db:accountKey()~=host.shelf_local_owner or not Model.valid(host.shelf_local_state) then return false end
    for _,row in ipairs(host.shelf_regular or {}) do if Identity.persisted_id(row)==id then return true end end
    return false
end

function M.open(host,owner,is_current,on_change)
    local db=OfficialProfile.library(host)
    local account=host.shelf_local_owner
    local base,original=host.shelf_local_state,host.shelf_local_original
    if not account or not Model.valid(base) or not db or type(db.compareProfileState)~='function' then return false end
    local function alive()
        return not host._weread_suspended and not owner._shelf_closed and is_current() and OfficialProfile.library(host)==db
            and db:accountKey()==account and host.shelf_local_owner==account
            and host.shelf_local_state==base and host.shelf_local_original==original
    end
    local function save(action)
        if not alive() then return false end
        return commit(host,owner,alive,on_change,base,original,Model.change(base,action))
    end
    local function transition(widget,callback,selected)
        UI:nextTick(function()
            if not alive() or not Popup.current(owner,widget) or selected and not selected() then return end
            Popup.close(owner)
            if alive() then callback() end
        end)
    end
    local function show_returning(widget,back,show)
        if not Popup.show(owner,widget,show) then return end
        local closed=widget.onCloseWidget
        widget.onCloseWidget=function(instance,...)
            local dismissed=Popup.current(owner,instance)
            local result=closed(instance,...)
            if dismissed then UI:nextTick(function()
                if alive() and Popup.current(owner,nil) then back() end
            end) end
            return result
        end
    end
    local show_list,show_group,show_books,show_input,show_copy
    local list_query,list_position,unfiltered_position='',nil,nil
    show_input=function(group)
        local dialog
        dialog=require('ui/widget/inputdialog'):new{
            title=group and _('Rename local group') or _('Create local group'),input=group and group.name or '',input_type='text',
            buttons={{{text=_('Cancel'),id='close',callback=function()
                if Popup.current(owner,dialog) then UI:close(dialog) end
            end},
                {text=_('Save'),is_enter_default=true,callback=function()
                    if not alive() or not Popup.current(owner,dialog) then return end
                    save{kind=group and 'rename' or 'create',id=group and group.id,name=dialog:getInputText()}
                end}}},
        }
        show_returning(dialog,show_list,function(widget) host:showInputDialog(widget) end)
    end
    show_books=function(group,state)
        if not state then
            state={selected={},query=''}
            for _,id in ipairs(group.books) do state.selected[id]=true end
        end
        local selected=state.selected
        local rows,menu={},nil
        local function ordered_books(selection)
            local ordered,seen={},{}
            for _,id in ipairs(group.books) do
                if selection[id] and not seen[id] then ordered[#ordered+1]=id;seen[id]=true end
            end
            for _,book in ipairs(host.shelf_regular or {}) do
                local id=Identity.persisted_id(book)
                if id and selection[id] and not seen[id] then ordered[#ordered+1]=id;seen[id]=true end
            end
            return ordered
        end
        rows[#rows+1]={text=_('Save local group books'),callback=function()
            if not alive() or not Popup.current(owner,menu) then return end
            save{kind='books',id=group.id,books=ordered_books(selected)}
        end}
        rows[#rows+1]={text=state.query~='' and T(_('Search: %1'),state.query) or _('Search shelf'),callback=function()
            transition(menu,function()
                local dialog
                dialog=require('ui/widget/inputdialog'):new{title=_('Search shelf'),input=state.query,input_type='text',
                    buttons={{{text=_('Cancel'),id='close',callback=function() transition(dialog,function() show_books(group,state) end) end},
                        {text=_('Search'),is_enter_default=true,callback=function()
                            if not alive() or not Popup.current(owner,dialog) then return end
                            local value=Query.trim(dialog:getInputText())
                            transition(dialog,function() state.query=value;show_books(group,state) end)
                        end}}}}
                Popup.show(owner,dialog,function(widget) host:showInputDialog(widget) end)
                -- A hardware back key may dismiss the input without invoking
                -- either button. Return to the unsaved selection in that case.
                local close=dialog.onCloseWidget
                dialog.onCloseWidget=function(widget,...)
                    local dismissed=Popup.current(owner,widget)
                    local result=close(widget,...)
                    if dismissed then UI:nextTick(function()
                        if alive() and not owner._shelf_popup then show_books(group,state) end
                    end) end
                    return result
                end
            end)
        end}
        if state.query~='' then
            rows[#rows+1]={text=_('Show all shelf books'),callback=function()
                transition(menu,function() state.query='';show_books(group,state) end)
            end}
        end
        local needle=ShelfSearch.prepare(state.query)
        local terms=ShelfSearch.terms(needle)
        local matches={}
        for _,book in ipairs(host.shelf_regular or {}) do
            local id=Identity.persisted_id(book)
            if id and ShelfSearch.matches(book,needle,terms) then
                local row={text=type(book.title)=='string' and book.title~='' and book.title or _('Untitled book'),
                    mandatory=selected[id] and '✓' or ''}
                row.callback=function()
                    if not alive() or not Popup.current(owner,menu) then return end
                    selected[id]=not selected[id] or nil;row.mandatory=selected[id] and '✓' or '';menu:updateItems()
                end
                matches[#matches+1]={id=id,row=row}
            end
        end
        if #matches==0 then rows[#rows+1]={text=_('No matching shelf books.')}
        else
            local function set_matches(checked)
                if not alive() or not Popup.current(owner,menu) then return end
                local proposed={};for id,value in pairs(selected) do proposed[id]=value end
                for _,item in ipairs(matches) do proposed[item.id]=checked or nil end
                if not Model.change(base,{kind='books',id=group.id,books=ordered_books(proposed)}) then
                    host:showInfo(_('Could not update local group. Check the name and limits.'));return
                end
                for _,item in ipairs(matches) do
                    selected[item.id]=checked or nil;item.row.mandatory=checked and '✓' or ''
                end
                menu:updateItems()
            end
            rows[#rows+1]={text=_('Select matching shelf books'),callback=function() set_matches(true) end}
            rows[#rows+1]={text=_('Deselect matching shelf books'),callback=function() set_matches(false) end}
            for _,item in ipairs(matches) do rows[#rows+1]=item.row end
        end
        menu=require('ui/widget/menu'):new{title=T(_('Books in local group: %1'),group.name),item_table=rows,
            subtitle=_('Books missing from the current shelf stay in this local group.'),items_per_page=12}
        show_returning(menu,function() show_group(group) end)
    end
    show_group=function(group)
        local dialog
        dialog=require('ui/widget/buttondialog'):new{title=T(_('Local group: %1'),group.name),buttons={
            {{text=_('Choose books'),callback=function() transition(dialog,function() show_books(group) end) end}},
            {{text=_('Rename'),callback=function() transition(dialog,function() show_input(group) end) end}},
            {{text=_('Delete local group'),callback=function() transition(dialog,function()
                local confirm
                confirm=require('ui/widget/confirmbox'):new{
                    text=_('Delete this local group? Books and cloud groups are kept.'),ok_text=_('Delete'),cancel_text=_('Cancel'),
                    keep_dialog_open=true,ok_callback=function()
                        if alive() and Popup.current(owner,confirm) then save{kind='delete',id=group.id} end
                    end,
                }
                show_returning(confirm,show_list)
            end) end}},
            {{text=_('Cancel'),callback=function()
                if Popup.current(owner,dialog) then UI:close(dialog) end
            end}},
        }}
        show_returning(dialog,show_list)
    end
    show_copy=function()
        local menu,rows=nil,{}
        for _index,group in ipairs(host.shelf_cloud_groups or {}) do
            if group.key~='__ungrouped__' and type(group.member_ids)=='table'
                and ShelfGroups.unique(host.shelf_cloud_groups,group.key)==group then
                rows[#rows+1]={text=group.label,mandatory=tostring(#group.member_ids),callback=function()
                    transition(menu,function()
                        local dialog
                        dialog=require('ui/widget/inputdialog'):new{
                            title=_('Name the local group copy'),input=group.label,input_type='text',
                            buttons={{{text=_('Cancel'),id='close',callback=function()
                                if Popup.current(owner,dialog) then UI:close(dialog) end
                            end},
                                {text=_('Save'),is_enter_default=true,callback=function()
                                    if not alive() or not Popup.current(owner,dialog) then return end
                                    commit(host,owner,alive,on_change,base,original,Model.copy_cloud(base,group,dialog:getInputText()))
                                end}}},
                        }
                        show_returning(dialog,show_copy,function(widget) host:showInputDialog(widget) end)
                    end)
                end}
            end
        end
        if #rows==0 then rows[1]={text=_('No cloud groups available to copy.'),select_enabled=false} end
        menu=require('ui/widget/menu'):new{title=_('Copy a cloud group to this device'),item_table=rows,
            subtitle=_('Copies books and personal uploads. Saved on this device.'),items_per_page=12}
        show_returning(menu,show_list)
    end
    show_list=function()
        if not alive() then return end
        local menu
        local function rows()
            local result={{text=_('Create local group'),action=function() show_input(nil) end},
                {text=_('Copy a cloud group to this device'),action=show_copy}}
            local needle=ShelfSearch.prepare(list_query)
            local terms=ShelfSearch.terms(needle)
            for _,group in ipairs(base.groups) do
                if ShelfSearch.matches({title=group.name},needle,terms) then
                    result[#result+1]={text=group.name,mandatory=tostring(#group.books),action=function() show_group(group) end}
                end
            end
            if #result==2 and list_query~='' then
                result[3]={text=_('No matching local groups.'),select_enabled=false}
            end
            return result
        end
        local function subtitle()
            return list_query~='' and T(_('Search: %1'),list_query) or _('Local groups do not sync to WeRead.')
        end
        local function current()
            return alive() and Popup.current(owner,menu)
        end
        local function position(focus)
            local focused=menu:getFocusItem()
            return {first=menu:getFirstVisibleItemIndex(),focus=focus or focused and focused.entry and focused.idx}
        end
        local function redraw(items,restore)
            menu.itemnumber=restore and restore.focus
            menu:switchItemTable(nil,items,restore and (restore.focus or restore.first),nil,subtitle())
            menu.itemnumber=nil
        end
        menu=require('ui/widget/menu'):new{title=_('Local groups on this device'),item_table=rows(),
            title_bar_left_icon='appbar.search',subtitle=subtitle(),items_per_page=12}
        menu.onMenuChoice=function(_,row)
            local page=menu.page
            local function selected()
                return current() and not menu._shelf_popup and UI:getTopmostVisibleWidget()==menu
                    and menu.page==page and row.idx and menu.item_table[row.idx]==row and menu:getPageNumber(row.idx)==page
            end
            if row.action and selected() then
                local focused=position(row.idx)
                transition(menu,function() list_position=focused;row.action() end,selected)
            end
            return true
        end
        menu.onLeftButtonTap=function()
            if not current() or menu._shelf_popup or UI:getTopmostVisibleWidget()~=menu then return true end
            local dialog
            local function submit(value)
                if not current() or not Popup.current(menu,dialog) then return end
                local query=Query.trim(value)
                if not Text.valid(query,1024,true) then host:showInfo(_('Search text is too long or invalid.'));return end
                Popup.close(menu)
                if query==list_query then return end
                if list_query=='' then unfiltered_position=position() end
                list_query=query
                list_position=query=='' and unfiltered_position or nil
                if query=='' then unfiltered_position=nil end
                redraw(rows(),list_position)
            end
            dialog=require('ui/widget/inputdialog'):new{title=_('Find local groups'),input=list_query,input_type='text',buttons={{
                {text=_('Clear'),callback=function() submit('') end},
                {text=_('Search'),is_enter_default=true,callback=function() submit(dialog:getInputText()) end},
                {text=_('Cancel'),id='close',callback=function()
                    if Popup.current(menu,dialog) then Popup.close(menu) end
                end},
            }}}
            return Popup.show(menu,dialog,function(widget) host:showInputDialog(widget) end)
        end
        local goto_page,closed=menu.onGotoPage,menu.onCloseWidget
        menu.onGotoPage=function(widget,page,...)
            if widget.page~=page then Popup.close(widget) end
            return goto_page(widget,page,...)
        end
        menu.onCloseWidget=function(widget,...)
            Popup.close(widget)
            return closed(widget,...)
        end
        Popup.show(owner,menu)
        if list_position then redraw(nil,list_position) end
    end
    show_list();return true
end

-- Change memberships for a single visible shelf book in one local transaction.
function M.book(host,owner,book,is_current,on_change)
    if not M.available(host,book) then return false end
    local id=Identity.persisted_id(book);local account=host.shelf_local_owner
    local base,original=host.shelf_local_state,host.shelf_local_original
    local function alive()
        return not owner._shelf_closed and is_current() and Identity.persisted_id(book)==id
            and host.shelf_local_owner==account and M.available(host,book)
    end
    local selected={}
    for _,group in ipairs(base.groups) do
        for _,member in ipairs(group.books) do if member==id then selected[group.id]=true;break end end
    end
    local function ids()
        local result={};for _,group in ipairs(base.groups) do if selected[group.id] then result[#result+1]=group.id end end
        return result
    end
    local menu
    local rows={{text=_('Save local groups for this book'),callback=function()
        if alive() and Popup.current(owner,menu) then
            commit(host,owner,alive,on_change,base,original,Model.assign(base,id,ids()))
        end
    end}}
    rows[#rows+1]={text=_('Create local group for this book'),callback=function()
        UI:nextTick(function()
            if not alive() or not Popup.current(owner,menu) then return end
            Popup.close(owner)
            local dialog
            dialog=require('ui/widget/inputdialog'):new{title=_('Create local group for this book'),input='',input_type='text',
                buttons={{{text=_('Cancel'),callback=function() if Popup.current(owner,dialog) then Popup.close(owner) end end},
                    {text=_('Save'),is_enter_default=true,callback=function()
                        if not alive() or not Popup.current(owner,dialog) then return end
                        local created=Model.change(base,{kind='create',name=dialog:getInputText()})
                        local choices=ids()
                        if created then choices[#choices+1]=created.groups[#created.groups].id end
                        local value=created and Model.assign(created,id,choices)
                        commit(host,owner,alive,on_change,base,original,value)
                    end}}}}
            Popup.show(owner,dialog,function(widget) host:showInputDialog(widget) end)
        end)
    end}
    for _,group in ipairs(base.groups) do
        local row={text=group.name,mandatory=selected[group.id] and '✓' or ''}
        row.callback=function()
            if not alive() or not Popup.current(owner,menu) then return end
            selected[group.id]=not selected[group.id] or nil
            row.mandatory=selected[group.id] and '✓' or '';menu:updateItems()
        end
        rows[#rows+1]=row
    end
    menu=require('ui/widget/menu'):new{title=_('Local groups for this book'),item_table=rows,
        subtitle=_('Local groups do not sync to WeRead.'),items_per_page=12}
    Popup.show(owner,menu);return true
end
return M
