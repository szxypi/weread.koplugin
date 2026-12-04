-- Keep the visible results in place until a replacement scan completes.
local Popup=require('weread.ui.shelf_popup')
local History=require('weread.lib.downloaded_query_history')
local UI=require('ui/uimanager')
local _=require('weread.lib.plugin_util').tr
local M={}

function M.finish(host,actions,owner,completed)
    actions.stop(host,owner)
    local refinement=owner.refinement
    if refinement then
        owner.refinement=nil
        local previous=refinement.previous
        if host._weread_suspended or not actions.current(host,owner) then
            if host[actions.key]==owner then actions.cancel(host) end
            return
        end
        local menu=owner.menu
        if not completed or menu.page~=refinement.page or menu.item_table~=refinement.items then
            owner.menu=nil
            host[actions.key]=previous
            return
        end
        previous.closed=true
        previous.menu=nil
        menu.itemnumber=nil
        menu.prev_itemnumber=nil
    end
    if completed and not owner.history_recorded and not host._weread_suspended and actions.current(host,owner) then
        owner.history_recorded=true
        History.record(host.library_db,owner.account,owner.keyword,owner[actions.case_key]==true)
    end
    actions.render(host,owner)
end

function M.prompt(host,actions,owner,initial_keyword)
    if not actions.current(host,owner) or owner.input or owner.job or owner.navigation or owner.download
        or host._weread_suspended or host.busy_message then return false end
    local menu=owner.menu
    if menu and not Popup.current(menu,nil) then return false end
    local page,items=menu and menu.page,menu and menu.item_table
    local input
    local function valid()
        return actions.current(host,owner) and owner.input==input
            and not host._weread_suspended and not owner.job and not owner.navigation and not owner.download
            and (not menu or owner.menu==menu and Popup.current(menu,input)
                and menu.page==page and menu.item_table==items)
    end
    local function close()
        owner.input=nil
        if menu then Popup.close(menu) else UI:close(input) end
    end
    local function search(keyword,ignore_case)
        if not valid() or input._shelf_popup then return end
        if type(keyword)~='string' or #keyword>160 or keyword:find('[%z%c]') then
            host:showInfo(_('Search text is too long or invalid.'))
            return
        end
        local normalized=require('weread.lib.source_dom').normalize(keyword)
        if not normalized or normalized=='' then
            host:showInfo(_('Enter search text.'))
            return
        end
        close()
        if not actions.current(host,owner) then return end
        if menu then
            local candidate=actions.new_search(host,owner.search_context,owner)
            candidate.menu=menu
            candidate.refinement={previous=owner,page=page,items=items}
            candidate.keyword,candidate[actions.case_key]=keyword,ignore_case
            host[actions.key]=candidate
            actions.start(host,candidate)
        else
            owner.keyword,owner[actions.case_key]=keyword,ignore_case
            M.show_results(host,actions,owner)
        end
    end
    local insensitive=menu and owner[actions.case_key]==true or false
    input=require('ui/widget/inputdialog'):new{
        title=_(menu and 'Edit search text' or 'Search downloaded chapters (ignores spaces)'),
        input=menu and owner.keyword or initial_keyword or '',buttons={{
            {text=_('Cancel'),id='close',callback=function()
                if not valid() or input._shelf_popup then return end
                if menu then close() else actions.cancel(host) end
            end},
            {text=_('Search (match case)'),is_enter_default=not insensitive,
                callback=function() search(input:getInputText(),false) end},
        },{
            {text=_(actions.unicode_available() and 'Search (ignore case)' or 'Search (ignore English case)'),
                is_enter_default=insensitive,callback=function() search(input:getInputText(),true) end},
            History.available(host.library_db,owner.account) and {
                text=_('Recent searches'), id='downloaded_query_history',
                callback=function()
                    require('weread.ui.downloaded_query_history').open(host,owner.account,input,valid,search,actions.unicode_available())
                end,
            } or nil,
        }},
    }
    owner.input=input
    local closed=input.onCloseWidget
    input.onCloseWidget=function(instance,...)
        Popup.close(instance)
        if owner.input==instance then
            owner.input=nil
            if not menu and host[actions.key]==owner then actions.cancel(host) end
        end
        if closed then return closed(instance,...) end
    end
    local function show(dialog) UI:show(dialog);dialog:onShowKeyboard() end
    if menu then return Popup.show(menu,input,show) end
    show(input)
    return true
end

function M.show_results(host,actions,owner)
    local menu=host:showList(_('Downloaded search results'),{{text=_('Searching downloaded chapters…'),select_enabled=false}},
        nil,{left_icon='appbar.search'})
    if not menu then actions.cancel(host);return end
    owner.menu=menu
    local function visible_owner()
        local active=host[actions.key]
        return active and active.menu==menu and active
    end
    menu.onLeftButtonTap=function()
        local active=visible_owner()
        if active then M.prompt(host,actions,active) end
        return true
    end
    local goto_page=menu.onGotoPage
    if goto_page then
        menu.onGotoPage=function(instance,page,...)
            if instance.page~=page then
                local active=visible_owner()
                if active and active.refinement then
                    M.finish(host,actions,active,false)
                elseif active and active.input and Popup.current(menu,active.input) then
                    Popup.close(menu)
                end
            end
            return goto_page(instance,page,...)
        end
    end
    local closed=menu.onCloseWidget
    menu.onCloseWidget=function(instance,...)
        instance._shelf_closed=true;Popup.close(instance)
        local active=visible_owner()
        if active then active.menu=nil;actions.cancel(host) end
        if closed then return closed(instance,...) end
    end
    if actions.render_pending then actions.render(host,owner) end
    actions.start(host,owner)
end

return M
