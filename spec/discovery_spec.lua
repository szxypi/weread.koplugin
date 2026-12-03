package.path = "./?.lua;./?/init.lua;" .. package.path
local Data = require("weread.lib.discovery_data")
local Header = require("weread.lib.home_header_layout")
local checks = 0
local function expect(value, message)
    checks = checks + 1
    assert(value, message)
end

local result = Data.page("search", { hasMore = 1, results = {
    { books = { { searchIdx = 4, bookInfo = { bookId = "a", title = "A" } },
        { searchIdx = 8, bookInfo = { bookId = "a" } }, false, { bookId = "b", idx = 9 } } },
} }, 0)
expect(#result.books == 2 and result.next_cursor == 9 and result.has_more, "search deduplication or cursor lost")
expect(not Data.page("recommend", { books = { { bookId = "a" } }, hasMore = true }, 9).has_more,
    "non-advancing cursor must not cause an endless next-batch loop")
expect(not pcall(Data.page, "recommend", {}, 0), "malformed response treated as empty success")
local with_reason=Data.book{reason=' 推荐\n理由 ',bookInfo={bookId='3',title='Book',author='Author'}}
expect(with_reason.reason=='推荐 理由' and with_reason.author=='Author','recommendation reason lost or not normalized')
expect(Data.book{bookId='3',reason=string.rep('书',101)}.reason==string.rep('书',100)..'…',
    'recommendation reason was not truncated on a character boundary')
expect(Data.book{bookId='3',reason=string.char(255)}.reason==nil
    and Data.book{bookId='3',reason=string.rep('x',8193)}.reason==nil,
    'invalid recommendation reason reached the display')
expect(#Data.page("search", { results = {} }, 0).books == 0, "empty search rejected")
local similar = Data.page("similar", { booksimilar = { sessionId = "session-a", hasMore = true, books = {
    { idx = 21, book = { bookInfo = { bookId = "similar-a", title = "Similar A" } } },
    { idx = 22, book = { bookInfo = { bookId = "similar-a" } } },
} } }, 0)
expect(#similar.books == 1 and similar.books[1].title == "Similar A"
    and similar.next_cursor == 22 and similar.session_id == "session-a" and similar.has_more,
    "nested similar response or cursor/session lost")
expect(not pcall(Data.page, "similar", { books = {} }, 0), "similar container silently ignored")
expect(#Data.page("similar", { booksimilar = { books = {} } }, 0).books == 0, "empty similar rejected")
local books = { { bookId = "a", readUpdateTime = 10 }, { bookId = "b", readUpdateTime = 20 }, { bookId = "c" } }
expect(Data.recent(books)[1].bookId == "b" and books[1].bookId == "a", "recent sort mutated shelf order")
expect(#Data.recent(books) == 2, "unread books included in recent reading")
local broken_recent=Data.recent({{bookId='good',readUpdateTime='20'},
    {bookId='bad',readUpdateTime=253402300800}},
    {['900008']={book_id='900008',recent_read_at=253402300800,recent_read_account='a'}},'a')
expect(#broken_recent==1 and broken_recent[1].bookId=='good',
    'out-of-range cloud or local timestamps polluted recent reading')
local saved_reading = { c = { recent_read_at = 30, recent_read_account = "a" } }
expect(Data.recent(books, saved_reading, "a")[1].bookId == "c", "offline reading missing from home")
expect(#Data.recent(books, saved_reading, "b") == 2, "local reading leaked across accounts")
expect(books[1]._recent_time == nil, "recent metadata mutated cloud shelf")
local event={['900001']={book_id='900001',home_recent_at=40,home_recent_account='a'}}
local event_book={bookId='900001',readUpdateTime=20}
expect(Data.recent_time(event_book,event,'a')==40 and Data.recent_time(event_book,event,'b')==20
    and Data.recent_time(event_book,event,nil)==20,'recent time did not isolate local events by account')
event['900001']._library_account_key='b'
expect(Data.recent_time(event_book,event,'a')==20,'foreign metadata owner supplied a local time')
event['900001']._library_account_key='a';event['900001'].book_id='900002'
expect(Data.recent_time(event_book,event,'a')==20,'mismatched book supplied a local time')
event['900001'].book_id='900001';event['900001'].home_recent_at=10
expect(Data.recent_time(event_book,event,'a')==20,'older local time replaced a newer cloud time')
local clock = require('weread.lib.shelf_time')
local mixed_book = {bookId='900001',readUpdateTime='1700000000123'}
local mixed_local = {['900001']={book_id='900001',home_recent_at=1700000001,home_recent_account='a'}}
expect(Data.recent_time(mixed_book,mixed_local,'a')==1700000001
    and Data.recent_time(mixed_book,mixed_local,'b')==1700000000,'mixed timestamp units changed the latest event')
mixed_book.readUpdateTime,mixed_local['900001'].home_recent_at=1700000000,'1700000001999'
expect(Data.recent_time(mixed_book,mixed_local,'a')==1700000001,'millisecond local event was dropped')
expect(clock.date(1700000000999)==os.date('%Y-%m-%d',1700000000)
    and clock.value(253402300799)==253402300799,'reading date or valid seconds changed')
for _,time in ipairs({0,253402300800,999999999999,1000000000000.5,10000000000000,math.huge}) do
    expect(clock.value(time)==nil,'invalid reading timestamp accepted')
end
local off_shelf={
    ['900001']={book_id='900001',title='Local book',author='Local author',recent_read_at=50,recent_read_account='a',_library_account_key='a'},
    ['CB_LocalBook']={book_id='CB_LocalBook',title='Imported local book',recent_read_at=40,recent_read_account='a'},
    ['900002']={book_id='900002',title='Other account',recent_read_at=60,recent_read_account='b',_library_account_key='b'},
    ['900003']={book_id='900004',title='Mismatched record',recent_read_at=70,recent_read_account='a'},
    ['MP_WXS_123']={book_id='MP_WXS_123',title='Article container',recent_read_at=80,recent_read_account='a'},
    ['900005']={book_id='900005',title='Foreign metadata',recent_read_at=90,recent_read_account='a',_library_account_key='b'},
}
local recent_local=Data.recent(books,off_shelf,'a')
expect(#recent_local==4 and recent_local[1].bookId=='900001' and recent_local[2].bookId=='CB_LocalBook',
    'recent reading omitted an off-shelf local book or accepted a foreign or mismatched record')
expect(recent_local[1].title=='Local book' and recent_local[1].author=='Local author'
    and not recent_local[1].pending_upload_position and not off_shelf['900001']._recent_time,
    'local recent reading exposed internal state or modified its source')
expect(#Data.recent(books,off_shelf,nil)==2,'signed-out home displayed another account\'s local records')
expect(#Data.recent(books,off_shelf,'b')==3,'home showed other-account local reading')
local original={path='/local/original.epub'}
local original_events={
    ['CB_LocalBook']={at=60,record=original,book={title='Local original'}},
    ['CB_OnlyOriginal']={at=45,record=original,book={title='Only the local original'}},
}
local with_original=Data.recent({{bookId='CB_LocalBook',title='Shelf title',readUpdateTime=30}},off_shelf,'a',nil,original_events)
expect(#with_original==3 and with_original[1].title=='Shelf title' and with_original[1]._recent_time==60
    and with_original[1]._personal_original_record==original,'recent linked original displaced shelf metadata or duplicated a row')
expect(with_original[3].title=='Only the local original' and with_original[3]._personal_original_record==original,
    'an off-shelf linked original did not enter the recent list')
local newer_cloud=Data.recent({{bookId='CB_LocalBook',readUpdateTime=70}},off_shelf,'a',nil,original_events)
expect(newer_cloud[1]._recent_time==70 and not newer_cloud[1]._personal_original_record,
    'an older original displaced normal newer reading')
expect(#Data.recent({},off_shelf,nil,nil,original_events)==0,'a signed-out home received a local original')
local edge_shelf={{bookId='900001',title='Cloud title',readUpdateTime=1},
    {bookId='900001',title='Duplicate',readUpdateTime=2}}
local edge_saved={
    ['900001']={book_id='900001',title='Private local title',recent_read_at=100,recent_read_account='a'},
    ['900002']={book_id='900002',bookId='900003',recent_read_at=99,recent_read_account='a'},
    ['900004']={book_id='900004',title='invalid\nname',recent_read_at=98,recent_read_account='a'},
    ['900005']={book_id='900005',recent_read_at=math.huge,recent_read_account='a'},
    ['900006']={book_id='900006',recent_read_at=0/0,recent_read_account='a'},
    ['900007']={book_id='900007',recent_read_at=-1,recent_read_account='a'},
}
local edge=Data.recent(edge_shelf,edge_saved,'a')
expect(#edge==2 and edge[1].title=='Cloud title' and edge[2].title=='900004',
    'recent books failed identity deduplication or safe local display fallback')
expect(#Data.recent({},off_shelf,'')==0 and #Data.recent({},edge_saved,nil)==0,
    'unscoped recent readings appeared on home')
expect(#Data.recent({},off_shelf,'a',1)==2,'invalid home limit changed the configured default')
local cutoff_shelf,cutoff_saved={},{}
for i=30,1,-1 do
    local id=tostring(100+i)
    if i%2==0 then
        cutoff_shelf[#cutoff_shelf+1]={bookId=id,title='Cloud title',readUpdateTime=10,extra='kept'}
    else
        cutoff_saved[id]={book_id=id,home_recent_account='a',home_recent_at=10,title=' ',pending_upload_position={}}
    end
end
for _,limit in ipairs({6,12,24}) do
    local rows=Data.recent(cutoff_shelf,cutoff_saved,'a',limit)
    expect(#rows==limit,'recent reading did not enforce the configured limit')
    for i,row in ipairs(rows) do
        expect(row.bookId==tostring(100+i) and row._recent_time==10,'recent readings tied at the cutoff lost ID order')
    end
    expect(rows[1].title=='101' and not rows[1].pending_upload_position
        and rows[2].title=='Cloud title' and rows[2].extra=='kept','recent rows lost their display projection')
end
local safe_legacy={{bookId='42',title='Legacy',readUpdateTime=1},{bookId='43',title='Other',readUpdateTime=2}}
local safe_records={[42]={recent_read_at=20,recent_read_account='a'}}
expect(Data.recent(safe_legacy,safe_records,'a')[1].bookId=='42',
    'safe legacy numeric book key did not restore the recent reading time')
local large_shelf={{bookId='9007199254740993',title='Adjacent',readUpdateTime=1},
                   {bookId='9000001',title='Other',readUpdateTime=2}}
local large_records={[9007199254740992]={recent_read_at=100,recent_read_account='a'}}
local large_recent=Data.recent(large_shelf,large_records,'a')
expect(large_recent[1].bookId=='9000001' and large_recent[2]._recent_time==1,
    'rounded legacy numeric book key was matched to a different large book ID')
large_records['9007199254740993']={recent_read_at=90,recent_read_account='a'}
large_recent=Data.recent(large_shelf,large_records,'a')
expect(large_recent[1].bookId=='9007199254740993' and large_recent[1]._recent_time==90,
    'exact large string book key did not retain its recent reading time')
for _, width in ipairs({ 120, 320, 600, 1072, 1440 }) do
    local layout = Header.arrange(width, {
        { key = "back", width = 72 }, { key = "title", width = 200 },
        { key = "search", width = 72 }, { key = "refresh", width = 72 },
    }, 0)
    for i, item in ipairs(layout) do
        expect(item.x >= 0 and item.x + item.width <= width, "header exceeds viewport")
        expect(i == 1 or item.x >= layout[i - 1].x + layout[i - 1].width, "header overlaps")
    end
end

package.preload["ui/uimanager"] = function() return { close = function() end } end
package.preload["weread.lib.plugin_util"] = function()
    return { tr = function(s) return s end, T = function(s) return s end, display_error = tostring }
end
local Discovery = require("weread.ui.discovery")
local queued, requests, rendered, error_text, account = nil, {}, 0, nil, "account-a"
local fail = false
local plugin = setmetatable({
    library_db = { accountKey = function() return account end },
    requireLogin = function() return true end,
    runOnlineTask = function(_self, _title, fn) queued = fn return true end,
    client = { gateway = function(_self, api, params)
        requests[#requests + 1] = { api = api, params = params }
        if fail then error("offline") end
        return { books = { { bookId = "a", searchIdx = params.maxIdx + 20 } }, hasMore = true }
    end },
    showInfo = function(_self, message) error_text = message end,
    showBookstore = function() rendered = rendered + 1 end,
}, { __index = Discovery })
require("spec.helpers.discovery_fixture").attach(plugin)
plugin:loadDiscoveryBatch("recommend", nil, 0)
expect(#requests == 0 and plugin.discovery_loading, "request bypassed online task")
queued()
expect(rendered == 1 and requests[1].api == "/book/recommend", "recommendations not displayed")
expect(plugin.discovery_state.next_cursor == 20, "next cursor lost")
plugin:loadDiscoveryBatch("recommend", nil, 20)
queued()
expect(plugin.discovery_state.history[1] == 0, "previous batch cursor not retained")
plugin:loadDiscoveryBatch("recommend", nil, 0, true)
queued()
expect(#plugin.discovery_state.history == 0, "back navigation did not consume cursor")
local saved = plugin.discovery_state
fail = true
plugin:loadDiscoveryBatch("recommend", nil, 20)
queued()
expect(plugin.discovery_state == saved and error_text, "failure discarded visible books")
fail = false
plugin:loadDiscoveryBatch("recommend", nil, 20)
plugin.discovery_epoch = 1
queued()
expect(plugin.discovery_state == saved and rendered == 3, "late result reopened a closed page")
plugin:loadDiscoveryBatch("recommend", nil, 20)
account = "account-b"
queued()
expect(plugin.discovery_state == saved, "result crossed account boundary")
plugin.runOnlineTask = function() return false end
plugin:loadDiscoveryBatch("recommend", nil, 20)
expect(not plugin.discovery_loading, "cancelled network task left loading locked")

-- Cover completion rebuilds widgets; it must not invalidate the current request.
plugin.runOnlineTask = function(_self, _title, fn) queued = fn return true end
plugin:loadDiscoveryBatch("recommend", nil, 0)
plugin.shelf_view = {}
queued()
expect(plugin.discovery_state.account == "account-b" and rendered == 4, "cover redraw discarded current result")

local shown, opened, fetched, selected_record
package.preload["weread.ui.library_view"] = function()
    return {
        getLayout = function(_cover, _count, _mode, reserved)
            expect(reserved == 108, "home did not reserve actions and navigation")
            return { page_size = 6, columns = 3, rows = 2 }
        end,
        show = function(data, callbacks)
            shown = { data = data, callbacks = callbacks }
            return { page = data.page, page_size = data.page_size }
        end,
    }
end
plugin.settings = { get = function() return { a = { book_id = "a", cached_chapters = {} } } end }
plugin.getShelfCoverCache = function() return { pathFor = function() return nil end } end
plugin.cancelShelfCovers = function(self) self.shelf_cover_generation=(self.shelf_cover_generation or 0)+1 end
plugin.isBookDownloaded = function() return true end
plugin.bookRecordHasDownload = function(_self,book) return book.cached_chapters~=nil end
plugin.fetchVisibleShelfCovers = function(_self, _view, _books, options) fetched = options end
plugin.startBookReading = function(_self, book, _detail, _origin, options)
    opened,selected_record=book,options.record
end
plugin.closeWeReadUI = function(self) self.shelf_view = nil self.discovery_epoch = self.discovery_epoch + 1 end
plugin:showDiscoveryPage("home", { { bookId = "a" } }, { title = "Home" })
expect(shown.data.portal and #shown.data.navigation == 4, "home navigation missing")
shown.callbacks.on_select({ bookId = "a", _cached = true })
expect(opened and opened.cached_chapters and selected_record==opened,
    "offline continue did not carry the verified record into the read action")
local selected_detail
plugin.showBookRecord=function(_self,book) selected_detail=book end
local native_only={book_id='42'}
plugin.settings.get=function() return {['42']=native_only} end
opened=nil;shown.callbacks.on_select({bookId='42',_cached=true})
expect(not opened and selected_detail and selected_detail.bookId=='42',
    'native-only downloaded badge incorrectly started the ordinary reader')
local home_saved={[42]={book_id='42',cached_chapters={['1']='/synthetic/book.epub'}}}
plugin.settings.get=function() return home_saved end
opened=nil;shown.callbacks.on_select({bookId='42',_cached=true})
expect(opened==home_saved[42],'home resume did not resolve a safe legacy numeric key')
home_saved['42']={book_id='43',cached_chapters={['1']='/synthetic/wrong.epub'}}
opened=nil;shown.callbacks.on_select({bookId='42',_cached=true})
expect(not opened and selected_detail.bookId=='42','home resume opened a conflicting cached book')
home_saved['42']=nil;home_saved[42]=nil
selected_detail=nil;shown.callbacks.on_select({bookId='42',_cached=true})
expect(not opened and selected_detail.bookId=='42','home resume ignored a removed cached record')
local old_resume=package.loaded['weread.ui.native_home_resume']
local selected_native,allow_native
package.loaded['weread.ui.native_home_resume']={
    can_resume=function() return allow_native end,
    open=function(_,book,id,view,current)
        selected_native={book=book,id=id,view=view,current=current};return true
    end,
}
home_saved['42']={book_id='42',native_home_resume={at=1}}
allow_native=true;selected_detail=nil
shown.callbacks.on_select({bookId='42',_cached=false})
expect(selected_native and selected_native.id=='42' and selected_native.book==home_saved['42'] and not selected_detail,
    'native home entry did not take precedence without an ordinary download')
allow_native=false;selected_detail=nil;selected_native=nil;opened=nil
shown.callbacks.on_select({bookId='42',_cached=true})
expect(selected_detail and not selected_native and not opened,'invalid native pointer fell back to another reader')
package.loaded['weread.ui.native_home_resume']=old_resume
fetched.on_redraw(1)
expect(shown.data.title == "Home", "cover completion lost home context")
shown.callbacks.on_close()
expect(plugin.shelf_view == nil, "close left stale discovery view")
local persisted, flushed
plugin.settings = {
    patch_reading_state = function(_self,id,value) expect(id=='a','recent event addressed the wrong book');persisted=value;return true end,
    set = function() error('recent event rewrote all books') end,
    flush = function() flushed = true end,
}
plugin:recordRecentReading("a")
expect(not flushed and persisted.home_recent_at > 0 and persisted.home_recent_account == "account-b"
    and persisted.recent_read_account==nil, "recent event overwrote legacy position ownership")
local legacy={book_id='900001',recent_read_at=30,recent_read_account='a',home_recent_at=40,home_recent_account='b'}
expect(Data.recent({}, {['900001']=legacy},'b')[1].bookId=='900001'
    and #Data.recent({}, {['900001']=legacy},'a')==0,'new home event did not supersede its legacy event')
legacy.home_recent_account=''
expect(#Data.recent({}, {['900001']=legacy},'a')==0,'signed-out event revived a legacy account')

-- A successful network read must remain visible when saving the shelf fails.
local cached={{bookId='old',title='Old',readUpdateTime=10}}
local fresh={{bookId='new',title='Fresh',readUpdateTime=20}}
local refresh_saved=false
local home_render,home_notice
local home=setmetatable({
    library_db={accountKey=function() return 'home-account' end,getShelfSnapshot=function() return cached,{} end},
    settings={get=function(_self,key) if key=='books' then return {} end end},
    homePreferences=function() return {recent_limit=12} end,
    homeShortcuts=function() return {} end,
    applyShelfSnapshot=function(self,rows) self.shelf_regular=rows end,
    showDiscoveryPage=function(_self,_tab,rows,options) home_render={books=rows,options=options} end,
    showTransientInfo=function(_self,message) home_notice=message end,
    refreshBookshelf=function(self,_view,options)
        self:applyShelfSnapshot(fresh,{})
        options.on_loaded(refresh_saved,{books=fresh,archives={}})
    end,
}, {__index=Discovery})
home:showHome();expect(home_render.books[1].bookId=='old','cached home setup failed')
home_render.options.on_refresh()
expect(home_render.books[1].bookId=='new','home refresh hid fresh books after cache failure')
expect(home_notice and home_notice:find('offline',1,true),'home refresh did not explain the cache failure')
refresh_saved=true;home_notice=nil;home:refreshHome()
expect(home_render.books[1].bookId=='new' and not home_notice,'successful refresh reported a cache failure')
print("discovery_spec: " .. checks .. " checks")
