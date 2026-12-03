-- Search terms are independent of the optional saved result batches.
local History=require('weread.lib.recent_searches')
local OfficialProfile=require('weread.lib.official_gateway_profile')
local Popup=require('weread.ui.shelf_popup')
local Query=require('weread.lib.search_query')
local Scope=require('weread.ui.page_scope')
local Search=require('weread.lib.shelf_search')
local SearchText=require('weread.lib.utf8_text')
local Util=require('weread.lib.plugin_util')
local _,T=Util.tr,Util.T
local M={}

local function find_term(rows,term)
    if not term then return end
    for index,row in ipairs(rows) do
        local entry=row.term
        if entry and entry.keyword==term.keyword and entry.public==term.public then return index end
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
    local query=position and position.query or ''
    local unfiltered=position and position.unfiltered
    local normalize=Search.cached_fold(History.LIMIT)
    local function current()
        return not host._weread_suspended and scope() and OfficialProfile.account(host)==account and host._discovery_menu==menu and Popup.current(owner,menu)
    end
    local function visible(row)
        if not current() or type(row)~='table' or not row.index or row.select_enabled==false then return false end
        local index=row.index
        return menu.item_table[index]==row and menu:getPageNumber(index)==menu.page
    end
    local function idle()
        local request=host.discovery_request_context
        return current() and not menu._shelf_popup and (not request or request.source~=menu)
    end
    local function ready(row)
        return idle() and visible(row)
    end
    local function subtitle()
        return query~='' and T(_('Filter: %1'),query) or _('Hold a search for options')
    end
    local function list_anchor()
        local focus=menu:getFocusItem()
        local index=focus and focus.idx or menu:getFirstVisibleItemIndex()
        local row=menu.item_table[index]
        return {index=index,term=row and row.term}
    end
    local function select_row(items,anchor)
        local index=anchor and (find_term(items,anchor.term) or math.min(anchor.index,#items)) or 1
        menu.itemnumber=index
        menu:switchItemTable(nil,items,index,nil,subtitle())
    end
    local function open_saved(row,selection_current)
        if not ready(row) then return end
        local entry=row.term
        return require('weread.ui.discovery_request').read_saved_search(host,menu,entry.keyword,entry.public,
            selection_current,function(value)
                if not value then host:showInfo(_('No saved results for this search. Search online to save them.'));return end
                local resume={index=row.index,term=entry,query=query,unfiltered=unfiltered}
                Popup.close(owner)
                require('weread.ui.bookstore_navigation').show(host,value,owner,nil,nil,function()
                    if not host._weread_suspended and OfficialProfile.account(host)==account then M.open(host,nil,resume) end
                end)
            end)
    end
    local function rows()
        local items={}
        local needle=Search.prepare(query)
        local terms=Search.terms(needle)
        for index,entry in ipairs(snapshot.entries) do
            if Search.matches({title=entry.keyword},needle,terms,normalize) then
                local row={text=entry.keyword,mandatory=_(entry.public and 'Public search' or 'WeRead search'),
                    index=#items+1,recent_index=index,term=entry}
                row.callback=function()
                    if not ready(row) then return end
                    Popup.close(owner)
                    host:loadDiscoveryBatch('search',entry.keyword,0,false,false,entry.public and {public_search=true} or nil)
                end
                items[row.index]=row
            end
        end
        if query=='' then
            items[#items+1]={text=_('Clear recent searches'),clear_recent=true,index=#items+1}
        elseif #items==0 then
            items[1]={text=_('No matching recent searches.'),select_enabled=false}
        end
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
                    local previous=menu.item_table
                    snapshot,original=latest,latest_original
                    local items=rows()
                    local focus=#items
                    if index then
                        local following,preceding=previous[row.index+1],previous[row.index-1]
                        focus=(not saved and find_term(items,row.term))
                            or find_term(items,following and following.term)
                            or find_term(items,preceding and preceding.term)
                            or math.min(row.index,#items)
                    end
                    select_row(items,{index=focus})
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
    local items=rows()
    menu=host:showList(_('Recent searches'),items,nil,{left_icon='appbar.search',subtitle=subtitle()})
    if not menu then return false end
    host._discovery_menu=menu
    if position then select_row(items,position) end
    function menu:onLeftButtonTap()
        if not idle() then return true end
        local dialog,visit=nil,page_visit
        local function submit(value)
            if not current() or page_visit~=visit or not Popup.current(menu,dialog) then return end
            local next_query=Query.trim(value)
            if not SearchText.valid(next_query,4096,true) then
                host:showInfo(_('Search text is too long or invalid.'));return
            end
            Popup.close(menu)
            if not current() or next_query==query then return end
            if query=='' then unfiltered=list_anchor() end
            query=next_query
            select_row(rows(),query=='' and unfiltered or nil)
            if query=='' then unfiltered=nil end
        end
        dialog=require('ui/widget/inputdialog'):new{title=_('Filter'),input=query,input_type='text',buttons={{
            {text=_('Clear'),callback=function() submit('') end},
            {text=_('Search'),is_enter_default=true,callback=function() submit(dialog:getInputText()) end},
            {text=_('Cancel'),id='close',callback=function() if Popup.current(menu,dialog) then Popup.close(menu) end end},
        }}}
        Popup.show(menu,dialog,function(widget) host:showInputDialog(widget) end)
        return true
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
