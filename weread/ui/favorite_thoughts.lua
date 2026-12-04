-- Offline browsing of explicitly saved public thoughts, independent of chapter caches.
local UI = require('ui/uimanager')
local Popup = require('weread.ui.shelf_popup')
local Open = require('weread.ui.cached_chapter_open')
local Scope = require('weread.ui.page_scope')
local Store = require('weread.lib.favorite_thoughts')
local Query = require('weread.lib.search_query')
local Text = require('weread.lib.utf8_text')
local Protocol = require('weread.lib.protocol')
local _ = require('weread.lib.plugin_util').tr
local T = require('ffi/util').template
local M = {}

local function close_popup(widget)
    if widget and widget._shelf_popup then
        Popup.close(widget._shelf_popup)
        Popup.close(widget)
    end
end

local function cancel_navigation(host,owner)
    if owner.navigation then require('weread.ui.my_mark_navigation').cancel(host,owner) end
end

function M.cancel(host)
    local owner = host._favorite_thoughts
    if not owner then return end
    host._favorite_thoughts = nil
    cancel_navigation(host,owner)
    Open.cancel(host,owner)
    close_popup(owner.menu)
    if owner.menu then UI:close(owner.menu) end
end

local function label(text, chars)
    text = (text or ''):gsub('%s+', ' ')
    local short = Protocol.utf8_substr(text,chars)
    return #short < #text and short..'…' or short
end

local function location(menu)
    local focus = menu:getFocusItem()
    return focus and focus.idx or menu:getFirstVisibleItemIndex()
end

function M.show(host)
    if host._weread_suspended then return end
    M.cancel(host)
    local account = Store.account(host)
    if not account then return host:showInfo(_('Open a local WeRead account library to view favorite thoughts.')) end
    local parent = host.shelf_view
    local scope = Scope.capture(host,parent)
    local owner = { account=account }
    host._favorite_thoughts = owner
    local items = {{text=_('Searching favorite thoughts…'), select_enabled=false}}
    local menu, browse, load
    local function current()
        return host._favorite_thoughts == owner and not host._weread_suspended and scope() and Store.account(host) == account
    end
    local function on_top(widget)
        return current() and UI:getTopmostVisibleWidget() == widget
    end
    local function selected(item)
        return current() and items[item.index] == item and menu.page == menu:getPageNumber(item.index)
    end
    local function open_detail(item)
        if not selected(item) or not on_top(menu) then return end
        local row = Store.get(host,item.match)
        if not row then
            host:showInfo(_('This saved thought has changed. Reopen the list.'))
            return
        end
        local viewer
        local function active()
            return selected(item) and Popup.current(menu,viewer)
        end
        local function remove()
            if not active() or not on_top(viewer) then return end
            local dialog
            dialog = require('ui/widget/confirmbox'):new{
                text=_('Remove this saved thought from favorites?'), ok_text=_('Remove'), keep_dialog_open=true,
                cancel_callback=function()
                    if Popup.current(viewer,dialog) then Popup.close(viewer) end
                end,
                ok_callback=function()
                    if not active() or not Popup.current(viewer,dialog) or not on_top(dialog) then return end
                    Popup.close(viewer)
                    local removed, reason = Store.remove(host,row)
                    if not removed then
                        host:showInfo(_(reason == 'stale' and 'This saved thought has changed. Reopen the list.'
                            or 'Could not remove this favorite thought.'))
                        return
                    end
                    Popup.close(menu)
                    browse.positions[browse.batch] = item.index
                    load(browse,browse.batch)
                end,
            }
            Popup.show(viewer,dialog)
        end
        local buttons = {}
        for _, name in ipairs({'favorite_thought_source','favorite_thought_card'}) do
            local button = require('weread.ui.'..name).action(host,row,active)
            if button then buttons[#buttons+1] = {button} end
        end
        buttons[#buttons+1] = {{id='remove_favorite',text=_('Remove from favorite thoughts'),callback=remove}}
        local parts = {}
        for _, field in ipairs({'book_title','chapter_title','author'}) do
            if row[field] and row[field] ~= '' then parts[#parts+1] = row[field] end
        end
        local body = {table.concat(parts,' · '),row.content}
        if row.abstract and row.abstract ~= '' then body[#body+1] = _('Quoted text')..'\n'..row.abstract end
        viewer = require('weread.ui.thought_text').viewer{title=_('Favorite thoughts'),text=table.concat(body,'\n\n'),
            buttons_table=buttons,add_default_buttons=true}
        local close = viewer.onCloseWidget
        viewer.onCloseWidget = function(widget,...)
            cancel_navigation(host,owner)
            Popup.close(widget)
            if close then return close(widget,...) end
        end
        Popup.show(menu,viewer)
    end
    local function select_item(item)
        if not selected(item) or not on_top(menu) or host._cached_chapter_open then return end
        if item.retry then return load(browse,browse.batch) end
        if item.batch then
            browse.positions[browse.batch] = location(menu)
            return load(browse,item.batch)
        end
        if item.match then open_detail(item) end
    end
    menu = host:showList(_('Favorite thoughts'),items,nil,{
        thought_text=true,left_icon='appbar.search',on_choice=select_item,
    })
    if not menu then M.cancel(host);return end
    owner.menu = menu
    local close = menu.onCloseWidget
    menu.onCloseWidget = function(widget,...)
        if host._favorite_thoughts == owner then host._favorite_thoughts = nil end
        cancel_navigation(host,owner)
        Open.cancel(host,owner)
        close_popup(menu)
        if close then return close(widget,...) end
    end
    if parent then Popup.show(parent,menu,function() end) end
    load = function(state,batch)
        if not on_top(menu) then return end
        local page, previous = menu.page, items
        local function valid()
            return current() and not menu._shelf_popup and items == previous and menu.page == page
                and (UI:getTopmostVisibleWidget() == menu or host.busy_message and UI:getTopmostVisibleWidget() == host.busy_message)
        end
        return Open.start(host,owner,valid,function()
            return Store.list(host,account,{query=state.query,after=state.cursors[batch],limit=32})
        end,function(result)
            if not result or not result.rows then
                state.batch = batch
                browse = state
                items = {{text=_('Retry'),index=1,retry=true}}
                menu:switchItemTable(nil,items,1,nil,_('Could not load favorite thoughts.'))
                return
            end
            if #result.rows == 0 and batch > 1 then return load(state,batch-1) end
            state.batch = batch
            if state.cursors[batch+1] ~= result.next_after then
                for index=batch+1,state.last do state.positions[index]=nil end
                for index=batch+1,state.last do state.cursors[index]=nil end
                state.last = batch
            end
            state.cursors[batch+1] = result.next_after
            if result.next_after then state.last = math.max(state.last,batch+1) end
            browse = state
            local rows = {}
            if batch > 1 then rows[1] = {text=_('Previous results'),batch=batch-1} end
            for _i, row in ipairs(result.rows) do
                local title = label(row.book_title,24)
                local preview = label(row.preview,96)
                rows[#rows+1] = {text=title ~= '' and title..' · '..preview or preview,mandatory=label(row.author,14),match=row}
            end
            if result.next_after then rows[#rows+1] = {text=_('Next batch'),batch=batch+1} end
            if #rows == 0 then rows[1] = {text=_(state.query == '' and 'No favorite thoughts yet.' or 'No matching favorite thoughts.'),select_enabled=false} end
            for index, row in ipairs(rows) do row.index=index end
            local focus = math.min(state.positions[batch] or 1,#rows)
            items = rows
            menu.itemnumber = focus
            menu.subtitle = state.query ~= '' and T(_('Search: %1'),label(state.query,40)) or ''
            menu:switchItemTable(nil,rows,focus,nil,menu.subtitle)
            menu.itemnumber = nil
        end,{max_bytes=1024*1024,message=_('Searching favorite thoughts…')})
    end
    local function first(query)
        return {query=query,batch=1,cursors={},positions={},last=1}
    end
    menu.onLeftButtonTap = function()
        if not on_top(menu) or host._cached_chapter_open then return true end
        local dialog
        local function submit(value)
            if not current() or not Popup.current(menu,dialog) then return end
            local query = Query.trim(value)
            if not Text.valid(query,160,true) then return host:showInfo(_('Search text is too long or invalid.')) end
            Popup.close(menu)
            if not browse or query ~= browse.query then load(first(query),1) end
        end
        dialog = require('weread.ui.thought_text').input{title=_('Search favorite thoughts'),input=browse and browse.query or '',
            input_type='text',buttons={{
                {text=_('Clear'),callback=function() submit('') end},
                {text=_('Search'),is_enter_default=true,callback=function() submit(dialog:getInputText()) end},
                {text=_('Cancel'),id='close',callback=function() if Popup.current(menu,dialog) then Popup.close(menu) end end},
            }}}
        Popup.show(menu,dialog,function(widget) host:showInputDialog(widget) end)
        return true
    end
    menu.onShowMenu = menu.onLeftButtonTap
    load(first(''),1)
    return menu
end

return M
