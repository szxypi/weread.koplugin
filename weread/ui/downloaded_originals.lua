-- The downloads page can open a linked original without a cloud copy.
local Open=require('weread.ui.cached_chapter_open')
local Original=require('weread.lib.personal_original')
local Popup=require('weread.ui.shelf_popup')
local Protocol=require('weread.lib.protocol')
local Query=require('weread.lib.search_query')
local Text=require('weread.lib.utf8_text')
local _=require('weread.lib.plugin_util').tr
local M={}

local function same_record(a,b)
    if not a or a.path~=b.path then return false end
    for field,value in pairs(b.identity) do
        if a.identity[field]~=value then return false end
    end
    return true
end

function M.open(host,view,current)
    local library,settings=host.library_db,host.settings
    local account=library:accountKey()
    local scope=settings:get_auth_scope()
    local menu,load,shown
    local browse={query='',cursors={},positions={}}
    local function active()
        return account and scope and current() and host.settings==settings and host.library_db==library
            and not host._weread_suspended and library:accountKey()==account and settings:auth_scope_matches(scope)
            and Popup.current(view,menu)
    end
    local function ready()
        return active() and (not menu or not menu._shelf_closed and not menu._shelf_popup)
    end
    local function idle()
        return ready() and not host.busy_message and not host._cached_chapter_open
    end
    local function work(task,done)
        local source=menu
        local page,items=source and source.page,source and source.item_table
        local function current_page()
            return ready() and menu==source and (not source or source.page==page and source.item_table==items)
        end
        return Open.start(host,source or view,current_page,task,done,{shelf_owner=view,
            message=_('Loading downloaded books…'),max_bytes=1024*1024})
    end
    local function open_entry(entry)
        work(function()
            local path=Original.resolve(host,entry.book_id,entry.record)
            if path then return {path=path,stamp=Open.stamp(path)} end
        end,function(proof)
            if type(proof)~='table' or not proof.stamp or proof.stamp~=Open.stamp(proof.path)
                or not same_record(Original.snapshot(host,entry.book_id),entry.record) then
                host:showInfo(_('The local original file is unavailable or has changed.'));return
            end
            Original.open(host,proof.path,entry.book_id)
        end)
    end
    local function render(result,state,index)
        local items={}
        if index>1 then items[#items+1]={text=_('Previous results'),batch=index-1} end
        for _,entry in ipairs(result.items) do
            local name=entry.name
            items[#items+1]={text=entry.title or name,entry=entry,
                post_text=entry.title and entry.title~=name and Protocol.utf8_substr(name,60) or nil}
        end
        state.cursors[index+1]=result.after
        if result.after then items[#items+1]={text=_('More results'),batch=index+1} end
        if #items==0 then
            local empty=_(state.query=='' and 'No readable linked local originals.' or 'No matching linked local originals.')
            if not menu then host:showInfo(empty);return end
            items[1]={text=empty,select_enabled=false}
        end
        shown,state.batch=state,index
        if menu then
            local position=state.positions[index]
            menu.page=position and position.page or 1
            if position and position.book_id then
                for row,item in ipairs(items) do
                    if item.entry and item.entry.book_id==position.book_id then
                        menu.page=math.ceil(row/menu.perpage)
                        menu.itemnumber=row
                        break
                    end
                end
            end
            menu:switchItemTable(nil,items,-1,nil,state.query)
            return
        end
        menu=host:showList(_('Linked local originals'),items,nil,{left_icon='appbar.search',subtitle=state.query,
            on_choice=function(item)
                if not idle() or not item.idx or menu.item_table[item.idx]~=item
                    or menu:getPageNumber(item.idx)~=menu.page then return end
                if item.batch then load(shown,item.batch)
                elseif item.entry then open_entry(item.entry) end
            end})
        if not menu then return end
        local goto_page=menu.onGotoPage
        menu.onGotoPage=function(widget,page,...)
            -- Cancel even when the user returns to this page before the worker finishes.
            if widget.page~=page then Open.cancel(host,widget) end
            return goto_page(widget,page,...)
        end
        local closed=menu.onCloseWidget
        menu.onCloseWidget=function(widget,...)
            widget._shelf_closed=true
            Open.cancel(host,widget)
            Popup.close(widget)
            if closed then return closed(widget,...) end
        end
        menu.onLeftButtonTap=function()
            if not idle() then return true end
            local dialog
            local function submit(value)
                if not active() or not Popup.current(menu,dialog) then return end
                local query=Query.trim(value)
                if not Text.valid(query,1024,true) then host:showInfo(_('Search text is too long or invalid.'));return end
                Popup.close(menu)
                if query==shown.query then return end
                local state_for_query=query=='' and browse or {query=query,cursors={},positions={}}
                return load(state_for_query,state_for_query.batch or 1)
            end
            dialog=require('ui/widget/inputdialog'):new{title=_('Find linked local originals'),input=shown.query,
                input_type='text',buttons={{
                    {text=_('Clear'),callback=function() submit('') end},
                    {text=_('Search'),is_enter_default=true,callback=function() submit(dialog:getInputText()) end},
                    {text=_('Cancel'),id='close',callback=function()
                        if Popup.current(menu,dialog) then Popup.close(menu) end
                    end},
                }}}
            return Popup.show(menu,dialog,function(widget) host:showInputDialog(widget) end)
        end
        Popup.show(view,menu,function() end)
    end
    load=function(state,index)
        if not idle() then return false end
        if shown then
            local focus=menu:getFocusItem()
            shown.positions[shown.batch]={page=menu.page,book_id=focus and focus.entry and focus.entry.book_id}
        end
        local after,query=state.cursors[index],state.query
        return work(function() return Original.list(host,account,after,query) end,function(result)
            if type(result)~='table' or type(result.items)~='table' then
                host:showInfo(_('Could not read linked local originals.'));return
            end
            render(result,state,index)
        end)
    end
    if not account or not scope then host:showInfo(_('No readable linked local originals.'));return false end
    return load(browse,1)
end

return M
