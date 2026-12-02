package.path = "./?.lua;./?/init.lua;" .. package.path
local checks = 0
local function expect(value, message)
    checks = checks + 1
    assert(value, message)
end
local closed,scheduled_return = {},nil
package.preload["ui/uimanager"] = function()
    return { close = function(_self, view) closed[#closed + 1] = view end,
        nextTick = function(_self, callback) scheduled_return = callback end }
end
package.preload["weread.lib.plugin_util"] = function()
    return { tr = function(s) return s end, T = function(s, v) return (s:gsub("%%1", v)) end,
        display_error = tostring }
end
local Discovery = require("weread.ui.discovery")
local pending, requests, rendered, message, page, failure
local account, logged_in = "a", true
requests, rendered = {}, 0
local plugin = setmetatable({
    library_db = { accountKey = function() return account end },
    requireLogin = function() return logged_in end,
    runOnlineTask = function(_self, _title, fn) pending = fn return true end,
    client = { gateway = function(_self, api, params)
        requests[#requests + 1] = { api = api, params = params }
        if failure then error("offline") end
        return page
    end },
    showInfo = function(_self, text) message = text end,
    showBookstore = function() rendered = rendered + 1 end,
}, { __index = Discovery })
require("spec.helpers.discovery_fixture").attach(plugin, function() return logged_in end)
local function response(session, cursor, more)
    return { booksimilar = { sessionId = session, hasMore = more, books = {
        { idx = cursor, book = { bookInfo = { bookId = "result-" .. cursor, title = "Book" } } },
    } } }
end
local seed = { bookId = "seed-a", title = "Seed A" }
logged_in = false
plugin:showSimilarBooks(seed)
expect(not pending and #requests == 0, "logged-out similar request started")
logged_in = true
plugin:showSimilarBooks({})
expect(not pending, "missing seed accepted")
local detail = {}
plugin._book_detail_view = detail
page = response("session-a", 20, true)
plugin:showSimilarBooks(seed)
expect(#requests == 0 and plugin.discovery_loading and plugin._book_detail_view == detail,
    "request did not retain details while waiting")
pending()
local state = plugin.discovery_state
expect(requests[1].api == "/book/similar" and requests[1].params.bookId == "seed-a"
    and requests[1].params.sessionId == nil, "initial similar request parameters incorrect")
expect(state.kind == "similar" and state.book_id == "seed-a" and state.book_title == "Seed A"
    and state.session_id == "session-a" and #state.history == 0, "seed/session not saved")
expect(plugin._book_detail_view == nil and closed[1] == detail and rendered == 1,
    "successful similar request did not replace details")
page = response("session-a", 40, false)
plugin:loadDiscoveryBatch("similar", nil, state.next_cursor, false, false, state)
pending()
state = plugin.discovery_state
expect(requests[2].params.sessionId == "session-a" and requests[2].params.maxIdx == 20
    and requests[2].params.bookId == "seed-a", "next batch lost original session/seed")
expect(state.history[1] == 0 and not state.has_more, "next history or final batch incorrect")
page = response("session-a", 20, true)
plugin:loadDiscoveryBatch("similar", nil, state.history[1], true, false, state)
pending()
state = plugin.discovery_state
expect(#state.history == 0 and requests[3].params.sessionId == "session-a", "previous batch lost session")
plugin:loadDiscoveryBatch("similar", nil, state.cursor, false, true, state)
pending()
expect(#plugin.discovery_state.history == 0, "refresh appended cursor history")
state = plugin.discovery_state
failure = true
detail = {}
plugin._book_detail_view = detail
plugin:showSimilarBooks({ bookId = "seed-b", title = "Seed B" })
pending()
expect(plugin.discovery_state == state and plugin._book_detail_view == detail and message,
    "failed new seed discarded current list or details")
failure = false
page = response("wrong-session", 40, true)
plugin:loadDiscoveryBatch("similar", nil, 20, false, false, state)
pending()
expect(plugin.discovery_state == state and message:find("Similar recommendations changed", 1, true),
    "changed session mixed recommendation pages")
page = response(nil, 40, true)
plugin:loadDiscoveryBatch("similar", nil, 20, false, false, state)
pending()
expect(plugin.discovery_state == state, "missing continuation session accepted")
page = response("session-b", 20, true)
plugin:showSimilarBooks({ book_id = "seed-b", title = "Seed B" })
pending()
state = plugin.discovery_state
expect(state.book_id == "seed-b" and #state.history == 0 and state.session_id == "session-b",
    "different seed inherited previous cursor history")
page = response(nil, 20, true)
plugin:showSimilarBooks(seed)
pending()
expect(not plugin.discovery_state.has_more, "sessionless first page offered unsafe continuation")
local count = #requests
plugin:loadDiscoveryBatch("similar", nil, 20, false, false, plugin.discovery_state)
expect(#requests == count and not plugin.discovery_loading, "sessionless continuation requested")
state = plugin.discovery_state
page = response("session-a", 20, true)
plugin:showSimilarBooks(seed)
plugin.discovery_epoch = 1
pending()
expect(plugin.discovery_state == state and not plugin.discovery_loading, "closing detail reopened similar page")
plugin:showSimilarBooks(seed)
account = "b"
pending()
expect(plugin.discovery_state == state, "similar result crossed accounts")
account = "a"
plugin.runOnlineTask = function() return false end
plugin:showSimilarBooks(seed)
expect(not plugin.discovery_loading, "cancelled similar request locked loading")

-- Verify rendered title and the callbacks carry the seed/session in both directions.
plugin.discovery_state = {
    kind = "similar", account = "a", book_id = "seed-a", book_title = "Seed A",
    session_id = "session-a", books = {}, cursor = 20, next_cursor = 40,
    history = { 0 }, has_more = true, loaded_at = os.time(),
}
local shown, query
plugin.showDiscoveryPage = function(_self, _tab, _books, options) shown = options end
plugin.loadDiscoveryBatch = function(_self, ...) query = { ... } end
Discovery.showBookstore(plugin)
expect(shown.title == "Similar to: Seed A" and shown.empty_text == "No similar books found.",
    "similar title/empty state not rendered")
shown.actions[4].callback()
expect(query[3] == 40 and query[6].session_id == "session-a", "next UI callback lost session")
shown.actions[5].callback()
expect(query[3] == 0 and query[4] and query[6].book_id == "seed-a", "previous UI callback lost seed")
shown.on_refresh()
expect(query[3] == 20 and query[5] and query[6].session_id == "session-a", "refresh UI callback lost session")
shown.actions[1].callback()
expect(query[1] == "recommend" and query[6] == nil, "For you retained similar context")

local Navigation=require('weread.ui.bookstore_navigation')
local cancels=0
plugin.cancelDiscoveryRequest=function() cancels=cancels+1 end
local states={plugin.discovery_state}
for index=2,6 do
    local prior=states[index-1]
    local view={_bookstore_state=prior,page=2,page_size=6,getFocusedBookId=function() return '900001' end}
    plugin.shelf_view=view
    states[index]={kind='similar',account='a',cursor=0}
    Navigation.show(plugin,states[index],view)
end
local continued={kind='similar',account='a',cursor=20}
Navigation.show(plugin,continued,nil,states[6])
expect(not Navigation.back(plugin,states[6]),'a previous widget could pop the new batch history')
account='b'
expect(not Navigation.back(plugin,continued),'a different account could return to the earlier book list')
account='a'
for index=5,2,-1 do
    expect(Navigation.back(plugin,plugin.discovery_state) and plugin.discovery_state==states[index]
        and states[index]._browse_position.anchor==7 and states[index]._browse_position.focus=='900001',
        'return did not restore the correct parent after nested browsing')
end
expect(not Navigation.back(plugin,states[2]) and cancels==4,'return history exceeded its bound or cancelled an unrelated request')
plugin.shelf_view={_bookstore_state=states[2],page=1,page_size=6,getFocusedBookId=function() return nil end}
Navigation.show(plugin,continued,plugin.shelf_view)
local separate={kind='recommend',account='a',cursor=0}
Navigation.show(plugin,separate)
expect(not Navigation.back(plugin,separate),'a different search retained the related-book history')

do
    local shown_home, shown_shelf, open_parent
    plugin.openCachedHome=function(self,before_open)
        open_parent=function() if before_open() then shown_home=self._home_browse_position end end
    end
    plugin.openCachedBookshelf=function(_,restore,position,before_open)
        expect(restore==false,'return did not use the captured shelf position')
        open_parent=function() if before_open() then shown_shelf=position end end
    end
    plugin.discovery_state=nil
    plugin.shelf_view={_discovery_tab='home',_browse_account='a',page=2,page_size=6,
        getFocusedBookId=function() return '900001' end}
    local related={kind='similar',account='a',book_id='900002'}
    Navigation.show(plugin,related,plugin.shelf_view)
    expect(Navigation.back(plugin,related) and plugin.discovery_state==related and not shown_home,
        'pending home read consumed the related-book state')
    open_parent()
    expect(not plugin.discovery_state and shown_home.anchor==7
        and shown_home.focus=='900001' and shown_home.book_id=='900002',
        'home return required an existing bookstore query or lost its book')
    local position={account='a',group_key='archive:7',group_keys={},keyword='Test',scroll_offset={y=480}}
    plugin.discovery_state=separate
    plugin.shelf_view={_shelf_return_position=function() return position end}
    Navigation.show(plugin,related,plugin.shelf_view)
    expect(Navigation.back(plugin,related) and plugin.discovery_state==related and not shown_shelf,
        'pending shelf read consumed the related-book state')
    account='b';open_parent();account='a'
    expect(plugin.discovery_state==related and not shown_shelf,'stale shelf return crossed accounts')
    expect(Navigation.back(plugin,related),'cancelled shelf return could not be retried')
    open_parent()
    expect(plugin.discovery_state==separate and shown_shelf==position,
        'shelf return lost its browsing position or the independent bookstore query')

    local restored_downloads=0
    plugin.shelf_view={_browse_account='a',_capture_download_return=function()
        return function() restored_downloads=restored_downloads+1 end
    end}
    Navigation.show(plugin,related,plugin.shelf_view)
    local last_batch={kind='similar',account='a',cursor=20}
    Navigation.show(plugin,last_batch,nil,related)
    account='b'
    expect(not Navigation.back(plugin,last_batch) and restored_downloads==0,
        'another account could return to downloaded books')
    account='a'
    expect(Navigation.back(plugin,last_batch) and restored_downloads==1 and plugin.discovery_state==separate
        and not Navigation.back(plugin,last_batch),
        'return from a later related batch did not restore the downloads and independent bookstore query once')
end
do
    local reopen_count=0
    local reopened=function() reopen_count=reopen_count+1 end
    local parent={kind='search',account='a',cursor=0}
    local saved={kind='search',account='a',cursor=0}
    plugin.showBookstore=function(self)
        self.shelf_view={_discovery_tab='store',_bookstore_state=self.discovery_state,page=1,page_size=6}
    end
    plugin.discovery_state=parent;plugin:showBookstore()
    Navigation.show(plugin,saved,plugin.shelf_view,nil,nil,reopened)
    expect(Navigation.back(plugin,saved) and plugin.discovery_state==parent and scheduled_return,
        'return from saved search lost parent and deferred popup')
    account='b';scheduled_return();account='a'
    expect(reopen_count==0,'deferred saved search popup reopened for another account')
    Navigation.show(plugin,saved,plugin.shelf_view,nil,nil,reopened)
    expect(Navigation.back(plugin,saved),'saved search could not reopen its parent a second time')
    scheduled_return()
    expect(reopen_count==1,'valid deferred saved search popup did not reopen after parent redraw')
    plugin.discovery_state=nil;plugin:showBookstore()
    Navigation.show(plugin,saved,plugin.shelf_view,nil,nil,reopened)
    local result_view=plugin.shelf_view
    expect(Navigation.back(plugin,saved) and reopen_count==2 and plugin.shelf_view==result_view
        and not Navigation.back(plugin,saved),'empty bookstore did not reopen the saved search once over its results')
end
print("discovery_similar_spec: " .. checks .. " checks")
