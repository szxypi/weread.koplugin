-- Browse only the library folder explicitly selected on this device. Native
-- menu page turns reuse the current batch; directory I/O stays in a worker.
local UI = require('ui/uimanager')
local Root = require('weread.ui.device_library_root')
local Catalog = require('weread.lib.device_library_catalog')
local EPUB = require('weread.ui.device_epub')
local Open = require('weread.ui.cached_chapter_open')
local Scope = require('weread.ui.page_scope')
local Popup = require('weread.ui.shelf_popup')
local _ = require('weread.lib.plugin_util').tr
local T = require('ffi/util').template
local M = {}

function M.cancel(host)
    local owner = host._device_library
    if not owner then return end
    host._device_library = nil
    Open.cancel(host, owner)
    if owner.menu then
        Popup.close(owner.menu)
        UI:close(owner.menu)
    end
end

local function view(directory, folder, query, parent)
    return {directory=directory, folder=folder, query=query, parent=parent, batch=1, cursors={}, positions={}}
end

local function display(path)
    return path:gsub('%c',' ')
end

function M.show(host)
    if not host.ui or host._weread_suspended then return end
    M.cancel(host)
    local parent = host.shelf_view
    local scope = Scope.capture(host,parent)
    local owner = {root=Root.get(host), sort=Root.sort(host)}
    host._device_library = owner
    local state = view(owner.root,nil,'')
    local menu, load, choose_root, options, select
    local items = {}
    local function current()
        return host._device_library == owner and not host._weread_suspended and scope()
    end
    local function selected_root()
        return current() and Root.get(host) == owner.root
    end
    local function top(widget)
        return current() and UI:getTopmostVisibleWidget() == widget
    end
    local function visible(item)
        return selected_root() and item and items[item.index] == item and menu.page == menu:getPageNumber(item.index)
    end
    local function location()
        local focus = menu:getFocusItem()
        return focus and focus.idx or menu:getFirstVisibleItemIndex()
    end
    local function back()
        if not state.parent then return false end
        load(state.parent,state.parent.batch)
        return true
    end
    local function render(result, error_message, position)
        local rows = {}
        local function action(id, label)
            rows[#rows+1] = {action=id,text=_(label)}
        end
        if not owner.root then
            action('choose','Choose library folder')
        else
            if state.parent then
                action('back', state.query ~= '' and 'Return to folder' or 'Parent folder')
            end
            action('options','Library options')
            if error_message then
                rows[#rows+1] = {text=_(error_message),select_enabled=false}
                action('retry','Retry')
            elseif result then
                if result.partial then
                    rows[#rows+1] = {text=_('Some folders or files could not be searched.'),select_enabled=false}
                end
                if state.batch > 1 then action('previous','Previous results') end
                for _, entry in ipairs(result.rows) do
                    local name = display(entry.name)
                    if entry.kind == 'directory' then
                        name = name..'/'
                    elseif state.query ~= '' then
                        local prefix = state.directory == '/' and '/' or state.directory..'/'
                        name = display(entry.path:sub(#prefix+1))
                    end
                    rows[#rows+1] = {entry=entry,text=name}
                end
                if result.next_after then action('next','More results') end
                if #result.rows == 0 and not result.partial then
                    rows[#rows+1] = {text=_(state.query ~= '' and 'No matching EPUB files.' or 'No EPUBs or folders here.'),select_enabled=false}
                end
            else
                action('retry','Refresh')
            end
        end
        for index, item in ipairs(rows) do item.index=index end
        local subtitle = state.query ~= '' and T(_('Search: %1'),state.query) or display(state.directory or '')
        items = rows
        if menu then
            position = math.min(position or 1,#rows)
            menu.subtitle, menu.itemnumber = subtitle, position
            menu:switchItemTable(nil,rows,position,nil,subtitle)
            menu.itemnumber = nil
        end
    end
    load = function(next_state,batch)
        if not selected_root() or not owner.root or not top(menu) then return end
        if next_state.order ~= owner.sort then
            next_state.order, next_state.cursors, next_state.positions = owner.sort, {}, {}
            batch = 1
        end
        -- Cursors from a parent folder or search use the order of their previous scan.
        if next_state.sort ~= owner.sort then
            next_state.sort, next_state.cursors, next_state.positions = owner.sort, {}, {}
            batch = 1
        end
        local page, previous = menu.page, items
        local function valid()
            local widget = UI:getTopmostVisibleWidget()
            return selected_root() and items == previous and page == menu.page and not menu._shelf_popup
                and (widget == menu or host.busy_message and widget == host.busy_message)
        end
        local root, sort = owner.root, owner.sort
        return Open.start(host,owner,valid,function()
            if next_state.folder and not Catalog.current(root,next_state.folder) then return {error='unavailable'} end
            local result, why = Catalog.scan(root,next_state.directory,{
                sort=sort, query=next_state.query, after=next_state.cursors[batch],
            })
            if not result or next_state.folder and result.stamp ~= next_state.folder.stamp then
                return {error=why or 'unavailable'}
            end
            return result
        end,function(result)
            state = next_state
            state.batch = batch
            if not result or not result.rows then
                local why = result and result.error
                render(nil,why == 'choose_folder' and 'Choose a smaller library folder to search.' or 'This folder is unavailable.')
                return
            end
            if batch > 1 and #result.rows == 0 and not result.partial then return load(state,batch-1) end
            state.cursors[batch+1] = result.next_after
            render(result,nil,state.positions[batch])
        end,{max_bytes=2*1024*1024,message=_('Reading local EPUB library…')})
    end
    choose_root = function()
        local before, page = items, menu.page
        Root.choose(host,menu,function() return current() and items == before and menu.page == page end,function(path)
            if not top(menu) or Root.get(host) ~= path then return end
            owner.root = path
            state = view(path,nil,'')
            render()
            load(state,1)
        end)
    end
    options = function()
        local dialog
        local function button(id,label,callback,enabled)
            return {{id=id,text=_(label),enabled=enabled,callback=function()
                if not selected_root() or not top(dialog) or not Popup.current(menu,dialog) then return end
                Popup.close(menu)
                callback()
            end}}
        end
        local function sort(order)
            Root.set_sort(host,order)
            owner.sort = order
            load(view(state.directory,state.folder,state.query,state.parent),1)
        end
        dialog = require('ui/widget/buttondialog'):new{title=_('Library options'),buttons={
            button('choose','Choose library folder',choose_root),
            button('name','Filename order',function() sort('name') end,owner.sort ~= 'name'),
            button('modified','Newest files first',function() sort('modified') end,owner.sort ~= 'modified'),
            button('refresh','Refresh',function() load(view(state.directory,state.folder,state.query,state.parent),1) end),
        }}
        Popup.show(menu,dialog)
    end
    local function open(item)
        return EPUB.open_library_entry(host,owner.root,item.entry,function()
            return visible(item) and top(menu)
        end)
    end
    select = function(item)
        if not visible(item) or not top(menu) or host._cached_chapter_open then return end
        if item.entry then
            if item.entry.kind == 'file' then return open(item) end
            state.positions[state.batch] = item.index
            return load(view(item.entry.path,item.entry,'',state),1)
        end
        if item.action == 'choose' then return choose_root() end
        if item.action == 'options' then return options() end
        if item.action == 'back' then return back() end
        if item.action == 'retry' then return load(state,state.batch) end
        if item.action == 'next' or item.action == 'previous' then
            state.positions[state.batch] = location()
            return load(state,state.batch + (item.action == 'next' and 1 or -1))
        end
    end
    render()
    menu = host:showList(_('Local EPUB library'),items,nil,{
        left_icon='appbar.search', subtitle=display(state.directory or ''), on_choice=select,
    })
    if not menu then M.cancel(host); return end
    owner.menu = menu
    if parent then Popup.show(parent,menu,function() end) end
    local close = menu.onCloseWidget
    menu.onCloseWidget = function(widget,...)
        if host._device_library == owner then host._device_library = nil end
        Open.cancel(host,owner)
        Popup.close(menu)
        if close then return close(widget,...) end
    end
    local on_close = menu.onClose
    menu.onClose = function(widget,...)
        if selected_root() and top(menu) and not host._cached_chapter_open and back() then return true end
        return on_close(widget,...)
    end
    menu.onMenuHold = function(_widget,item)
        if not visible(item) or not top(menu) or host._cached_chapter_open or not item.entry or item.entry.kind ~= 'file' then return true end
        local dialog
        local function live() return visible(item) and top(dialog) and Popup.current(menu,dialog) end
        local function dismiss() Popup.close(menu) end
        local buttons = {{{id='open',text=_('Open'),callback=function()
            if live() then dismiss();open(item) end
        end}},{{id='book_details',text=_('Book details'),callback=function()
            if not live() then return end
            dismiss()
            require('weread.ui.device_library_details').show(host,owner.root,item.entry,menu,function() return visible(item) end)
        end}}}
        local later = EPUB.library_read_later_action(host,owner.root,item.entry,live,dismiss)
        if later then later.id='read_later';buttons[#buttons+1] = {later} end
        buttons[#buttons+1] = {{id='close',text=_('Close'),callback=function() if live() then dismiss() end end}}
        dialog = require('ui/widget/buttondialog'):new{title=display(item.entry.path),buttons=buttons}
        Popup.show(menu,dialog)
        return true
    end
    menu.onLeftButtonTap = function()
        if not selected_root() or not top(menu) or host._cached_chapter_open then return true end
        if not owner.root then choose_root();return true end
        local dialog
        local function submit(value)
            if not selected_root() or not Popup.current(menu,dialog) then return end
            local query = require('weread.lib.search_query').trim(value)
            if not require('weread.lib.utf8_text').valid(query,160,true) then return host:showInfo(_('Search text is too long or invalid.')) end
            Popup.close(menu)
            if query == state.query then return end
            if query == '' then return back() end
            local folder = state
            if state.query ~= '' then folder = state.parent else state.positions[state.batch] = location() end
            load(view(folder.directory,folder.folder,query,folder),1)
        end
        dialog = require('ui/widget/inputdialog'):new{title=_('Search EPUB filenames'),input=state.query,input_type='text',
            buttons={{
                {id='clear',text=_('Clear'),callback=function() submit('') end},
                {id='search',text=_('Search'),is_enter_default=true,callback=function() submit(dialog:getInputText()) end},
                {id='close',text=_('Cancel'),callback=function() if Popup.current(menu,dialog) then Popup.close(menu) end end},
            }}}
        Popup.show(menu,dialog,function(widget) host:showInputDialog(widget) end)
        return true
    end
    menu.onShowMenu = menu.onLeftButtonTap
    if owner.root then load(state,1) end
    return menu
end

return M
