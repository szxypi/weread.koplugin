local Store = require('weread.lib.favorite_thoughts')
local Popup = require('weread.ui.shelf_popup')
local UI = require('ui/uimanager')
local _ = require('weread.lib.plugin_util').tr
local M = {}

function M.action(host,row,current)
    if type(row.content) ~= 'string' or row.content == '' then return end
    local function open()
        if not current() then return end
        local browser = host._favorite_thoughts
        local viewer = browser and browser.menu and browser.menu._shelf_popup
        if not viewer or UI:getTopmostVisibleWidget() ~= viewer then return end
        local function same_favorite()
            if not current() or host.settings.data_dir ~= row._profile or Store.account(host) ~= row.account then return false end
            local found = Store.peek(host,row.account,row.book_id,row.review_id)
            return found and found.token == row.token
        end
        if not same_favorite() then return host:showInfo(_('This saved thought has changed. Reopen the list.')) end
        local context = require('weread.lib.excerpt_context').favorite(row)
        if not context then return host:showInfo(_('The thought and its byline exceed the 4096-byte card limit.')) end
        local ok, opened = pcall(require('weread.ui.excerpt_card').show, host, context, {
            parent=viewer, is_current=same_favorite,
            is_visible=function(editor) return Popup.current(viewer,editor) and UI:getTopmostVisibleWidget() == editor end,
            show=function(editor) Popup.show(viewer,editor) end,
        })
        if not ok or not opened then host:showInfo(_('Could not open the excerpt card.')) end
    end
    return {id='favorite_thought_card',text=_('Create thought card'),callback=open}
end

return M
