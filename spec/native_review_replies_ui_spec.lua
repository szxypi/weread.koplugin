package.path = './?.lua;' .. package.path
local pending, started, views, closed = {}, {}, {}, 0
local source_error, valid, recovery_callback, allow_recovery = nil, true, nil, false
local capture_available,cancel_recovery=true,nil
local saved,reads,writes=nil,0,0
local extends=require('weread.lib.native_review_replies_cache').extends
package.loaded['weread.lib.native_review_replies_cache']=nil
package.preload['weread.lib.native_review_replies_cache']=function() return {extends=extends,validate=function(_codec,page)
    assert(type(page)=='table' and type(page.items)=='table');return page
end,new=function()
    return {write=function(_self,_book,_id,_kind,page) writes=writes+1;saved=page;return true end,
        read=function() reads=reads+1;if not saved then return nil end
            return {items=saved.items,ids=saved.ids,limit=saved.limit,saved_at=1000,
                has_more=saved.has_more,limited=false} end}
end} end
local selected = {native = {scope = {vid = '123'}, revision = 1}}
local source = {capture = function() if capture_available then return selected end end,
    matches = function(_, value) return valid and value == selected end}
source.fetch_replies = function(_, book, review, limit, previous, access)
    assert(book == '42' and review == 'review_1' and access == selected)
    if source_error then error(source_error, 0) end
    local items, ids = {}, {}
    for i = 1, limit do
        ids[i] = 'reply_' .. i
        items[i] = {review_id = ids[i], author = 'Reader', content = 'Reply ' .. i, rating = 0, create_time = 1700000000}
    end
    if previous then for i, id in ipairs(previous) do assert(id == ids[i]) end end
    return {items = items, ids = ids, limit = limit, has_more = limit < 40}
end
package.preload['weread.lib.native_book_reviews_source'] = function() return source end
package.preload['weread.lib.native_read_recovery'] = function()
    return {cancel = function(_,context) if context.renewing and cancel_recovery then cancel_recovery() end end,
        current = function() return true end,
        start = function(_, context, _, options)
            if not allow_recovery then return false end
            context.renewing = true
            recovery_callback = function(success,grant) context.renewing = false; options.complete(success,grant or selected) end
            return true
        end}
end
package.preload['weread.lib.plugin_util'] = function() return {tr = function(v) return v end,
    T=function(value,arg) return value:gsub('%%1',arg) end} end
package.preload['ui/widget/textviewer'] = function() return {new = function(_, value) return value end} end
package.preload['ui/uimanager'] = function()
    return {show = function() end, close = function(_, view)
        closed = closed + 1
        if view.callbacks then view.callbacks.on_close() end
    end}
end
package.preload['weread.ui.book_reviews_view'] = function()
    return {show = function(data, callbacks)
        local view = {data = data, result = data.result, callbacks = callbacks}; views[#views + 1] = view; return view
    end}
end
package.preload['weread.lib.memory_worker'] = function()
    return {new = function() return {start = function(_, task, callback)
        started[#started + 1] = {task = task, callback = callback}; return true
    end, cancel = function() end} end}
end
local Replies = require('weread.ui.native_review_replies')
local info, current, account, online = nil, true, 'a', true
local parent = {selected = selected, detail = {}}
local host = {settings = {}, client = {}, _native_reviews_owner = parent,
    library_db={accountKey=function() return account end},isNetworkConnected=function() return online end,
    isNetworkOnline=function() error('replies probed the Internet on the UI thread') end,
    showBusy = function(self, _, cancel) self.busy_message = {}; self.cancel_busy = cancel end,
    closeBusy = function(self) self.busy_message = nil end,
    showInfo = function(_, value) info = value end,
    runOnlineTask = function(_, _, fn, _, options)
        assert(options.link_only and options.silent_offline)
        pending[#pending + 1] = fn; return true
    end}
local book, review = {book_id = '42', title = 'Book'}, {review_id = 'review_1'}
local function parent_current() return current end
local function open() return Replies.open(host, parent, book, review, parent.detail, parent_current) end
local function schedule() table.remove(pending, 1)() end
local function tick() local job = table.remove(started, 1); job.callback(job.task()) end
local checks = 0
local function expect(value, message) checks = checks + 1; assert(value, message) end
expect(open(), 'reply UI did not open'); schedule(); tick()
local first = views[#views]
expect(first.data.title_text == 'Review replies' and #first.result.items == 20 and first.result.has_more,
    'first page did not render')
first.callbacks.on_select(first.result.items[1])
expect(host._native_review_replies_owner.viewer.text:find('Reply 1', 1, true), 'long reply viewer did not open')
host._native_review_replies_owner.viewer.close_callback()
local schedule_online=host.runOnlineTask
host.runOnlineTask=function() return false end
first.callbacks.on_load_more()
expect(host._native_review_replies_owner.view==first and #started==1,'link loss did not check saved replies')
tick()
expect(host._native_review_replies_owner.view==first and not host.busy_message,'same-size cache replaced visible replies')
host.runOnlineTask=schedule_online
first.callbacks.on_load_more(); schedule(); tick()
expect(#views[#views].result.items == 40 and not views[#views].result.has_more and closed > 0, 'pagination failed')
first.callbacks.on_load_more();first.callbacks.on_select(first.result.items[1])
expect(#pending==0 and not host._native_review_replies_owner.viewer,'replaced reply list reacted to stale actions')
views[#views].callbacks.on_close(); expect(not host._native_review_replies_owner, 'close did not cancel owner')
open(); schedule(); host.cancel_busy(); tick()
expect(not host._native_review_replies_owner and #views == 2, 'cancelled result reopened')
open(); schedule(); current = false; tick(); current = true
expect(not host._native_review_replies_owner and #views == 2, 'reply crossed parent scope')
open(); schedule(); valid = false; tick(); valid = true
expect(not host._native_review_replies_owner and #views == 2, 'reply crossed credentials')
open(); schedule(); tick(); first = views[#views]
source_error = 'review_replies/changed'; first.callbacks.on_load_more(); schedule(); tick()
expect(host._native_review_replies_owner.view == first and info == 'Replies changed. Close and open them again.',
    'changed prefix lost old page')
source_error = nil; Replies.cancel(host)
allow_recovery = true; host.native_renewal = {}; source_error = 'native_reviews/native_expired'
open(); schedule(); tick()
expect(recovery_callback and host._native_review_replies_owner.context.renewing, '401 did not start renewal')
source_error = nil; recovery_callback(true); tick()
expect(host._native_review_replies_owner.view ~= nil, 'successful renewal did not retry')
Replies.cancel(host)
expect(not Replies.open(host, parent, book, {review_id = 'bad id'}, parent.detail, parent_current), 'invalid id accepted')
saved={items={{review_id='saved',author='Reader',content='Cached reply',rating=0,create_time=1000}},
    ids={'saved'},limit=20,has_more=true}
online=false;parent.selected=nil;local before_views=#views;local before_pending=#pending
expect(open() and #pending==before_pending and #started==1,'offline reply requested network')
tick();local cached=views[#views]
expect(#views==before_views+1 and cached.data.tab_text=='Saved replies' and not cached.result.has_more
    and cached.data.incomplete_text:find('replies may be incomplete.',1,true),'saved replies were not labeled')
cached.callbacks.on_select(cached.result.items[1])
expect(host._native_review_replies_owner.viewer.text:find('Cached reply',1,true),'cached reply did not open')
host._native_review_replies_owner.viewer.close_callback();Replies.cancel(host)
online=true;parent.selected=selected;source_error='native_reviews/unavailable'
open();schedule();tick();expect(#started==1,'failed request did not check saved replies')
tick();expect(views[#views].data.tab_text=='Saved replies','failed request lost saved replies')
source_error=nil;Replies.cancel(host)
online=false;parent.selected=nil;before_views=#views;open();host.cancel_busy();tick()
expect(#views==before_views and not host._native_review_replies_owner,'cancelled cache read reopened replies')
open();account='b';tick();account='a'
expect(#views==before_views and not host._native_review_replies_owner,'cached replies crossed accounts')
saved=nil;open();tick()
expect(not host._native_review_replies_owner and info=='No saved replies. Connect and try again.',
    'missing reply cache was not explained')
expect(reads>=4 and writes>0,'reply cache was not exercised')
online=true;parent.selected=selected
open();schedule();tick();first=views[#views]
local extended=source.fetch_replies(nil,'42','review_1',40,first.result.ids,selected)
saved=extended
first._review_scroll={getScrolledOffset=function() return {x=0,y=200} end}
first.callbacks.on_load_more()
local queued=table.remove(pending,1)
local operation=host._native_review_replies_owner.context
online=false
if operation.on_disconnect then operation.on_disconnect() end
expect(host._native_review_replies_owner.view==first and #started==1,'disconnect did not start a saved reply lookup')
queued()
expect(#started==1,'scheduled HTTP started after takeover by the saved reply lookup')
tick()
expect(views[#views].data.tab_text=='Saved replies' and #views[#views].result.items==40
    and views[#views].data.scroll_offset.y==200 and not views[#views].result.has_more,
    'interrupted reply continuation lost the longer saved list or scroll')
Replies.cancel(host)
online=true;parent.selected=selected
open();schedule();tick()
first=views[#views]
first._review_scroll={getScrolledOffset=function() return {x=0,y=180} end}
first.callbacks.on_load_more();schedule()
local cancelled_page=table.remove(started,1)
local cancelled_dialog=host.cancel_busy
local owner=host._native_review_replies_owner
local detail=parent.detail
local previous_writes=writes
cancelled_dialog()
expect(host._native_review_replies_owner==owner and owner.view==first and parent.detail==detail
    and not owner.context and not host.busy_message,'cancelled pagination closed loaded replies or their parent')
first.callbacks.on_select(first.result.items[1]);expect(owner.viewer,'retained replies did not open')
owner.viewer.close_callback()
first.callbacks.on_load_more();schedule()
cancelled_dialog()
cancelled_page.callback({ok=true,page={items={}}})
expect(owner.view==first and owner.context and host.busy_message and writes==previous_writes,
    'cancelled pagination affected a newer reply request')
tick()
expect(owner.view~=first and #owner.view.result.items==40 and owner.view.data.scroll_offset.y==180,
    'retry did not extend the retained replies')
Replies.cancel(host)
open();schedule();tick()
owner=host._native_review_replies_owner
first=owner.view
source_error='native_reviews/native_expired'
first.callbacks.on_load_more();schedule();tick()
expect(owner.context.renewing,'reply pagination did not start expired-grant recovery')
cancel_recovery=function()
    recovery_callback(true,{native={scope={vid='123'},revision=9}})
    valid,capture_available=false,false
end
host.cancel_busy()
expect(owner.view==first and parent.selected==selected and not owner.context and #started==0,
    'synchronous renewal cancellation changed the parent grant or restarted reply pagination')
cancel_recovery=nil;source_error=nil
first.callbacks.on_load_more();schedule();tick()
expect(host._native_review_replies_owner==owner and owner.view==first and not owner.context and #started==0,
    'unable to recapture grant during cancellation lost the current replies')
valid,capture_available=true,true
first.callbacks.on_load_more();schedule();tick()
expect(owner.view~=first and #owner.view.result.items==40,'reply pagination did not recover when the grant returned')
Replies.cancel(host)
print('native_review_replies_ui_spec: ' .. checks .. ' checks')
