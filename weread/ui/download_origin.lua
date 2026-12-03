-- Back from downloads restores the source page, independently of the download
-- list's own saved filter and position. The source widgets may already be freed.
local Profile = require('weread.lib.official_gateway_profile')
local Navigation = require('weread.ui.bookstore_navigation')
local M = {}

function M.capture(host)
    host._download_origin_token = nil
    local view = host.shelf_view
    if not view or view._shelf_closed or view._shelf_popup or host._book_detail_view or host._profile_view then return end
    local account = Profile.account(host)
    local tab, state = view._discovery_tab, host.discovery_state
    local position
    if view._shelf_return_position then
        tab = 'shelf'
        position = view._shelf_return_position()
        if not account and not position then
            position = view:getBrowsePosition()
            position.mode, position.keyword = view.mode, view.keyword
        end
        if not position or position.account ~= account then return end
    elseif tab == 'home' then
        if view._browse_account ~= account then return end
        position = Navigation.position(view)
        position.account = account
    elseif tab == 'store' then
        if view._bookstore_state ~= state or state and state.account ~= account then return end
        if state then position = Navigation.position(view) end
    else
        return
    end

    local token = {}
    host._download_origin_token = token
    local settings, db = host.settings, host.library_db
    local download_account = db and db:accountKey()
    local auth_epoch, source = settings:get('auth_epoch', 0), settings:get('shelf').source
    local session, document = host._reader_session_gen, host.ui and host.ui.document
    return function(download_view)
        local function current()
            local page = host.shelf_view
            return page and page._download_view == download_view and not page._shelf_closed and not page._shelf_popup
                and host._download_origin_token == token and not host._weread_suspended
                and not host._book_detail_view and not host._profile_view
                and host.settings == settings and settings:get('auth_epoch', 0) == auth_epoch and settings:get('shelf').source == source
                and host.library_db == db and (db and db:accountKey()) == download_account and Profile.account(host) == account
                and host._reader_session_gen == session and (host.ui and host.ui.document) == document
                and host.discovery_state == state
        end
        local function restore()
            if not current() then return false end
            host._download_origin_token = nil
            if tab == 'home' then host._home_browse_position = position end
            return true
        end
        if not current() then return false end
        if tab == 'home' then
            host:openCachedHome(restore)
        elseif tab == 'shelf' then
            host:openCachedBookshelf(false, position, restore)
        elseif restore() then
            if state then state._browse_position = position end
            host:showBookstore()
        end
        return true
    end
end

return M
