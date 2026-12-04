local UIManager = require('ui/uimanager')
local OfficialProfile=require('weread.lib.official_gateway_profile')
local ShelfSnapshot = require('weread.lib.shelf_snapshot')
local M = {}
local MAX_PARENTS = 4

function M.position(view)
    local anchor = (view.page - 1) * view.page_size + 1
    return { anchor = anchor, book_id = view.books and ShelfSnapshot.persisted_id(view.books[anchor]),
        focus = view.getFocusedBookId and view:getFocusedBookId() }
end

local function history(host, state)
    local trail = host._bookstore_history
    if state and trail and trail.state == state and state.account == OfficialProfile.account(host) then
        return trail.parents
    end
end

local function return_target(host, state, prior, origin)
    if not origin or host.shelf_view ~= origin or origin._shelf_closed then return nil end
    if prior and prior.account ~= state.account then prior = nil end
    if prior and origin._bookstore_state == prior then
        prior._browse_position = M.position(origin)
        return { state = prior }
    elseif origin._discovery_tab == 'home' and origin._browse_account == state.account then
        local position = M.position(origin)
        position.account = state.account
        position.book_id = state.book_id or position.book_id
        return { state = prior, home = position }
    elseif origin._shelf_return_position then
        local position = origin._shelf_return_position()
        if position and position.account == state.account then
            return { state = prior, shelf = position }
        end
    elseif origin._capture_download_return and origin._browse_account == state.account then
        local restore = origin._capture_download_return(origin)
        if restore then return { state = prior, downloads = restore } end
    end
end

function M.show(host, state, origin, continuation, batch_direction, reopen)
    local prior = host.discovery_state
    local parents = history(host, prior)
    local target = return_target(host, state, prior, origin)
    -- An empty bookstore has no previous result batch to redraw under the menu.
    if reopen and not target and not prior and origin and origin._discovery_tab=='store'
        and host.shelf_view==origin and not origin._shelf_closed then
        target = { keep_view = true }
    end
    if target then
        target.reopen = reopen
        parents = parents or {}
        parents[#parents + 1] = target
        if #parents > MAX_PARENTS then table.remove(parents, 1) end
    elseif not continuation or continuation ~= prior then
        parents = nil
    end
    host._bookstore_history = parents and { state = state, parents = parents } or nil
    host.discovery_state = state
    if host._book_detail_view then
        local detail = host._book_detail_view
        host._book_detail_view = nil
        UIManager:close(detail)
    end
    host:showBookstore(batch_direction)
end

function M.back(host, state)
    local parents = history(host, state)
    if not parents or host.discovery_state ~= state then return false end
    host:cancelDiscoveryRequest()
    local target = parents[#parents]
    if target.keep_view then
        table.remove(parents)
        host._bookstore_history=#parents>0 and {state=state,parents=parents} or nil
        target.reopen()
        return true
    end
    local function restore()
        if host.discovery_state~=state or history(host,state)~=parents or parents[#parents]~=target then return false end
        table.remove(parents)
        local prior=target.state
        -- Saving the related list can replace the persisted bookstore position.
        if prior then prior._browse_saved=nil end
        host._bookstore_history=prior and #parents>0 and {state=prior,parents=parents} or nil
        host.discovery_state=prior
        if target.home then host._home_browse_position=target.home end
        if target.reopen then
            local leaving=host.shelf_view
            -- A cached home return calls closeWeReadUI before rebuilding the view.
            local epoch=(host.discovery_epoch or 0)+(target.home and 1 or 0)
            UIManager:nextTick(function()
                local view=host.shelf_view
                if view and view~=leaving and not view._shelf_closed and not view._shelf_popup
                    and not host._book_detail_view and not host._weread_suspended
                    and epoch==(host.discovery_epoch or 0) and host.discovery_state==prior
                    and state.account==OfficialProfile.account(host) then
                    target.reopen()
                end
            end)
        end
        return true
    end
    if target.home then
        host:openCachedHome(restore)
    elseif target.shelf then
        host:openCachedBookshelf(false,target.shelf,restore)
    elseif restore() then
        if target.downloads then target.downloads() else host:showBookstore() end
    end
    return true
end

return M
