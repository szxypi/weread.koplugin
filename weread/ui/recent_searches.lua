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

function M.open(host,input)
    local owner=host.shelf_view
    if host._weread_suspended or not owner or owner._shelf_closed or input and not Popup.current(owner,input) then return false end
    local scope=Scope.capture(host,owner)
    local snapshot,err,account,original=History.list(host)
    if not scope() then return false end
    if err then host:showInfo(_('Could not load recent searches.'));return false end
    if #snapshot.entries==0 then host:showInfo(_('No recent searches yet.'));return false end
    local menu
    local function current()
        return not host._weread_suspended and scope() and host._discovery_menu==menu and Popup.current(owner,menu)
    end
    local function visible(row)
        if not current() or type(row)~='table' or row.select_enabled==false then return false end
        local index=row.recent_index or #menu.item_table
        return menu.item_table[index]==row and menu:getPageNumber(index)==menu.page
    end
    local function ready(row) return visible(row) and not menu._shelf_popup end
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
    menu=host:showList(_('Recent searches'),rows(),nil,{subtitle=_('Hold a search to remove it')})
    if not menu then return false end
    host._discovery_menu=menu
    function menu:onMenuSelect(row)
        if ready(row) then
            if row.clear_recent then confirm(row) else row.callback() end
        end
        return true
    end
    function menu:onMenuHold(row)
        if type(row)=='table' and row.recent_index then confirm(row) end
        return true
    end
    local closed=menu.onCloseWidget
    menu.onCloseWidget=function(widget,...)
        Popup.close(widget)
        if host._discovery_menu==widget then host._discovery_menu=nil end
        if closed then return closed(widget,...) end
    end
    return Popup.show(owner,menu,function() end)
end
return M
