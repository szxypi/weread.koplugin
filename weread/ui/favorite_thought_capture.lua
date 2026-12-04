-- Attach actions to this popup's profile, book and reader session at display time.
local Favorites = require('weread.lib.favorite_thoughts')
local _ = require('weread.lib.plugin_util').tr
local M = {}

function M.bind(host, info, shown, download_dir)
    local account = Favorites.account(host)
    if not account or not require('weread.lib.native_book_reviews').list_book_id(info.book_id) then return end
    local context, document = host._annotation_context, host.ui and host.ui.document
    if not document or context and context.book_id and tostring(context.book_id) ~= info.book_id then return end
    local session, dir = host._reader_session_gen, host.settings.data_dir
    local function current()
        return Favorites.account(host) == account and host.settings.data_dir == dir
            and host.ui and host.ui.document == document and host._reader_session_gen == session
            and host._annotation_context == context
    end
    local function confirm(target, item, popup, still_open)
        local saved, reason = Favorites.peek(host, account, info.book_id, target.review_id)
        if reason then host:showInfo(_('Could not read favorite thoughts on this device.')); return end
        local actions = require('weread.ui.thought_popup.actions')
        local UI = require('ui/uimanager')
        local dialog
        local function apply()
            if popup._thought_action_dialog ~= dialog or UI:getTopmostVisibleWidget() ~= dialog then return end
            actions.close(popup)
            if not still_open() then return end
            local result, why
            if saved then
                result, why = Favorites.remove(host, saved)
            else
                result, why = Favorites.add(host, account, {
                    book_id = info.book_id, book_title = info.book_title, chapter_uid = info.chapter_uid,
                    chapter_title = target.chapter_title, range = target.range, abstract = target.abstract,
                    review_id = target.review_id, author = item.author, content = item.content,
                })
            end
            if not result then
                host:showInfo(why == 'full' and _('Favorite thoughts storage is full.')
                    or _('Could not update favorite thoughts on this device.'))
            end
        end
        dialog = require('ui/widget/buttondialog'):new{
            title = item.author, buttons = {
                {{text = saved and _('Remove from favorite thoughts') or _('Add to favorite thoughts'), callback = apply}},
                {{text = _('Cancel'), callback = function()
                    if popup._thought_action_dialog == dialog then actions.close(popup) end
                end}},
            },
        }
        actions.show(popup, dialog)
    end
    local action = {account = function() return Favorites.account(host) end,
        current = current, confirm = confirm, download_dir = download_dir}
    return function(item, popup)
        if current() then return require('weread.ui.thought_replies').open(host, info, shown, item, popup, action) end
    end
end

return M
