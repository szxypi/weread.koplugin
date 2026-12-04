-- Open a saved reader's quote against this account's downloaded source.
local Store = require('weread.lib.favorite_thoughts')
local Target = require('weread.lib.my_thought_target')
local _ = require('weread.lib.plugin_util').tr
local M = {}

function M.action(host, row, current)
    local library = host.library_db
    local scope = host.settings:get_auth_scope()
    if not scope or not library or library:accountKey() ~= row.account then return end
    local quote = {type=1, bookId=row.book_id, reviewId=row.review_id,
        chapterUid=tonumber(row.chapter_uid), abstract=row.abstract, range=row.range}
    if tostring(quote.chapterUid) ~= row.chapter_uid or not Target.can_locate(quote) then return end
    -- Retain only the small identity during a cross-reader handoff.
    local account, book, review, token, profile = row.account, row.book_id, row.review_id, row.token, row._profile
    local function saved(next_host)
        if Store.account(next_host) ~= account then return false end
        local entry = Store.peek(next_host,account,book,review)
        return entry and entry.token == token and entry._profile == profile
    end
    return {id='open_thought_quote', text=_('Open thought quoted text'), callback=function()
        local owner = host._favorite_thoughts
        if not owner or owner.account ~= account or owner.navigation or not current()
            or library ~= host.library_db or library:accountKey() ~= account
            or not host.settings:auth_scope_matches(scope) then return end
        local viewer = owner.menu and owner.menu._shelf_popup
        if not viewer or require('ui/uimanager'):getTopmostVisibleWidget() ~= viewer then return end
        if not saved(host) then
            host:showInfo(_('This saved thought has changed. Reopen the list.'))
            return
        end
        owner.id, owner.scope, owner.value, owner.thoughts = book, scope, quote, true
        owner.saved_favorite = saved
        return require('weread.ui.my_mark_navigation').start(host,owner,quote,current,nil,nil,true)
    end}
end

return M
