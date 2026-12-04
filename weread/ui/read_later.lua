local Store = require('weread.lib.read_later')
local Search = require('weread.lib.shelf_search')
local Query = require('weread.lib.search_query')
local Popup = require('weread.ui.shelf_popup')
local UI = require('ui/uimanager')
local Profile = require('weread.lib.official_gateway_profile')
local _ = require('weread.lib.plugin_util').tr
local T = require('ffi/util').template
local M = {}

local function find(host, view, current, query, apply)
    local dialog
    local function submit(value)
        if not current() or not Popup.current(view, dialog) or UI:getTopmostVisibleWidget() ~= dialog then return end
        value = Query.trim(value)
        if not require('weread.lib.utf8_text').valid(value, 160, true) then
            return host:showInfo(_('Search text is too long or invalid.'))
        end
        Popup.close(view)
        if current() and value ~= query then apply(value) end
    end
    dialog = require('ui/widget/inputdialog'):new{
        title = _('Search Read later'), input = query, input_type = 'text',
        buttons = {{
            {text=_('Clear'), callback=function() submit('') end},
            {text=_('Search'), is_enter_default=true, callback=function() submit(dialog:getInputText()) end},
            {text=_('Cancel'), id='close', callback=function()
                if Popup.current(view, dialog) then Popup.close(view) end
            end},
        }},
    }
    Popup.show(view, dialog, function(widget) host:showInputDialog(widget) end)
end

local function books_for(rows, query)
    local books = {}
    local needle = Search.prepare(query)
    local terms = needle and Search.terms(needle)
    for _index, row in ipairs(rows) do
        local book = {title=row.title, author=row.author, bookId=row.book_id, later_entry=row}
        if row.kind == 'device' then
            book.author = _('Local EPUB')..' · '..row.path
        end
        if Search.matches(book, needle, terms) then books[#books + 1] = book end
    end
    return books
end

function M.show(host)
    if host._weread_suspended then return end
    local account = Store.account(host)
    local rows = Store.list(host)
    if not rows then return host:showInfo(_('Could not load Read later.')) end
    local back = require('weread.ui.download_origin').capture(host)
    if not back then host:closeWeReadUI() end
    local token = {}
    local function render(query, page)
        local function live(current)
            return not host._weread_suspended and current() and Store.account(host) == account
        end
        local function reload(view, current)
            if not live(current) then return end
            local fresh = Store.list(host)
            if not fresh then return host:showInfo(_('Could not load Read later.')) end
            rows = fresh
            render(query, view.page)
        end
        local function valid(book, view, current)
            if not live(current) or UI:getTopmostVisibleWidget() ~= view then return false end
            if Store.contains(host, book.later_entry) then return true end
            reload(view, current)
            return false
        end
        host:showDiscoveryPage('read_later', books_for(rows, query), {
            title = query == '' and _('Read later') or T(_('Read later · %1'),query),
            empty_text = query == '' and _('Your Read later list is empty.') or _('No matching books.'),
            cached_only = true, page = page, download_view = token,
            on_refresh = function()
                local view = host.shelf_view
                if view and view._download_view == token then reload(view, view._discovery_current) end
            end,
            on_back = back and function() return back(token) end,
            on_search = function(view, current)
                if live(current) then find(host, view, function() return live(current) end, query, render) end
            end,
            on_select = function(book, view, current)
                local row = book.later_entry
                if not valid(book, view, current) then return end
                if row.kind == 'device' then
                    return require('weread.ui.device_epub').resume_read_later(host, row)
                end
                local saved = {bookId=row.book_id, title=row.title, author=row.author}
                if Profile.owns_cache(host, row.account) then return host:showOfficialBookRecord(saved, row.account) end
                return host:readFromBookList(saved, view, function() return live(current) end, true)
            end,
            on_hold = function(book, view, current)
                if not valid(book, view, current) then return end
                local dialog
                dialog = require('ui/widget/confirmbox'):new{
                    text = T(_('Remove “%1” from Read later?'),book.title), ok_text = _('Remove'), keep_dialog_open = true,
                    cancel_callback = function() if Popup.current(view, dialog) then Popup.close(view) end end,
                    ok_callback = function()
                        if not current() or not Popup.current(view, dialog) or UI:getTopmostVisibleWidget() ~= dialog then return end
                        Popup.close(view)
                        if not valid(book, view, current) then return end
                        if not Store.remove(host, book.later_entry) then
                            return host:showInfo(_('Could not update Read later. Check local storage and try again.'))
                        end
                        reload(view, current)
                    end,
                }
                Popup.show(view, dialog)
            end,
        })
    end
    render('')
    return host.shelf_view
end

return M
