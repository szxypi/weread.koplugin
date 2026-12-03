-- Search terms are independent of the optional saved result batches.
local History=require('weread.lib.recent_searches')
local Popup=require('weread.ui.shelf_popup')
local Scope=require('weread.ui.page_scope')
local _=require('weread.lib.plugin_util').tr
local M={}

local function find_term(entries,term)
    if term then
        for index,entry in ipairs(entries) do
            if entry.keyword==term.keyword and entry.public==term.public then return index end
        end
    end
end

function M.open(host,input,position)
    local owner=host.shelf_view
    if host._weread_suspended or not owner or owner._shelf_closed or input and not Popup.current(owner,input) then return false end
    local scope=Scope.capture(host,owner)
    local snapshot,err,account,original=History.list(host)
    if not scope() then return false end
    if err then host:showInfo(_('Could not load recent searches.'));return false end
    if #snapshot.entries==0 then host:showInfo(_('No recent searches yet.'));return false end
    local menu,page_visit
    local function current()
        return not host._weread_suspended and scope() and host._discovery_menu==menu and Popup.current(owner,menu)
    end
    local function visible(row)
        if not current() or type(row)~='table' or row.select_enabled==false then return false end
        local index=row.recent_index or #menu.item_table
        return menu.item_table[index]==row and menu:getPageNumber(index)==menu.page
    end
    local function ready(row)
        local request=host.discovery_request_context
        return visible(row) and not menu._shelf_popup and (not request or request.source~=menu)
    end
    local function open_saved(row,selection_current)
        if not ready(row) then return end
        local entry=snapshot.entries[row.recent_index]
        return require('weread.ui.discovery_request').read_saved_search(host,menu,entry.keyword,entry.public,
            selection_current,function(value)
                if not value then host:showInfo(_('No saved results for this search. Search online to save them.'));return end
                Popup.close(owner)
                require('weread.ui.bookstore_navigation').show(host,value,owner,nil,nil,function()
                    if not host._weread_suspended and host.library_db:accountKey()==account then M.open(host,nil,entry) end
                end)
            end)
    end
    local function rows()
        local items={}
        for index,entry in ipairs(snapshot.entries) do
            local row={text=entry.keyword,mandatory=_(entry.public and 'Public search' or 'WeRead search'),recent_index=index}
            row.callback=function()
                if not ready(row) then return end
                Popup.close(owner)
                host:loadDiscoveryBatch('search',entry.keyword,0,false,false,entry.public and {public_search=true} or nil)
            end
            items[index]=row
        end
        items[#items+1]={text=_('Clear recent searches'),clear_recent=true}
        return items
    end
    local function confirm(row)
        if not ready(row) then return end
        local index=row.recent_index
        local dialog
        dialog=require('ui/widget/confirmbox'):new{
            text=_(index and 'Remove this search from recent searches?' or 'Clear all recent searches on this device?'),
            ok_text=_(index and 'Remove' or 'Clear'),cancel_text=_('Cancel'),keep_dialog_open=true,
            ok_callback=function()
                if not Popup.current(menu,dialog) then return end
                Popup.close(menu)
                if not visible(row) then return end
                local saved=index and History.remove(host,snapshot,account,original,index)
                    or not index and History.clear(host,snapshot,account,original)
                local latest,load_error,latest_account,latest_original=History.list(host)
                if not current() or not load_error and latest_account~=account then return end
                if load_error or #latest.entries==0 then
                    Popup.close(owner)
                    if saved then
                        host:showInfo(_(load_error and 'Could not load recent searches.' or 'No recent searches yet.'))
                    end
                else
                    local focus=#latest.entries+1
                    if index then
                        local previous,entries=snapshot.entries,latest.entries
                        focus=(not saved and find_term(entries,previous[index]))
                            or find_term(entries,previous[index+1]) or find_term(entries,previous[index-1])
                            or math.min(index,#entries)
                    end
                    snapshot,original=latest,latest_original
                    menu.itemnumber=focus
                    menu:switchItemTable(nil,rows(),focus)
                end
                if not saved then host:showInfo(_('Recent searches changed or could not be saved. Please try again.')) end
            end,
            cancel_callback=function() if Popup.current(menu,dialog) then Popup.close(menu) end end,
        }
        Popup.show(menu,dialog)
    end
    local function show_actions(row)
        if not ready(row) or not row.recent_index then return end
        local dialog,visit=nil,page_visit
        local function selection_current() return visible(row) and page_visit==visit end
        local function act(action)
            if not selection_current() or not Popup.current(menu,dialog) then return end
            Popup.close(menu)
            return action(row,selection_current)
        end
        dialog=require('ui/widget/buttondialog'):new{title=_('Recent searches'),buttons={
            {{text=_('Open saved results'),callback=function() return act(open_saved) end}},
            {{text=_('Remove'),callback=function() return act(confirm) end}},
            {{text=_('Cancel'),callback=function() if Popup.current(menu,dialog) then Popup.close(menu) end end}},
        }}
        Popup.show(menu,dialog)
    end
    menu=host:showList(_('Recent searches'),rows(),nil,{subtitle=_('Hold a search for options')})
    if not menu then return false end
    host._discovery_menu=menu
    if position then
        local index=find_term(snapshot.entries,position) or 1
        menu.itemnumber=index
        menu:switchItemTable(nil,nil,index)
    end
    function menu:onMenuSelect(row)
        if ready(row) then
            if row.clear_recent then confirm(row) else row.callback() end
        end
        return true
    end
    function menu:onMenuHold(row)
        if type(row)=='table' then show_actions(row) end
        return true
    end
    local function retire(widget)
        page_visit={}
        local request=package.loaded['weread.ui.discovery_request']
        if request then request.cancel_search_source(host,widget) end
        Popup.close(widget)
    end
    local goto_page=menu.onGotoPage
    menu.onGotoPage=function(widget,page,...)
        if widget.page~=page then retire(widget) end
        return goto_page(widget,page,...)
    end
    local closed=menu.onCloseWidget
    menu.onCloseWidget=function(widget,...)
        retire(widget)
        if host._discovery_menu==widget then host._discovery_menu=nil end
        if closed then return closed(widget,...) end
    end
    return Popup.show(owner,menu,function() end)
end
return M
