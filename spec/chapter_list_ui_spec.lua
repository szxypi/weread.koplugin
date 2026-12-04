-- Focused tests for paginated chapter actions and visible multi-selection state.

package.path = "./?.lua;" .. package.path

local function empty_module() return {} end
local catalog_view_data
local catalog_view_callbacks
local defer_status_update, complete_status_update
local invalidated_widths={}
package.preload["weread.ui.chapter_list_view"] = function()
    return {
        invalidate_width = function(layout,index) invalidated_widths[layout]=index end,
        show = function(data, callbacks)
            catalog_view_data = data
            catalog_view_callbacks = callbacks
            return {position=data.browsing_position,browsingPosition=function(view) return view.position end,
                focusChapter=function(view,index) view.focused_chapter=data.chapters[index].source end,
                updateChapterStatuses=function(_,changed,complete)
                if defer_status_update then complete_status_update=complete;return end
                for _,row in ipairs(data.chapters) do
                    if changed[row.source] then row.status=changed[row.source] end
                end
                return true
            end}
        end,
    }
end
package.preload["weread.lib.book_reviews"] = function()
    return { format_date = function() return "" end }
end
package.preload["weread.ui.book_reviews_view"] = empty_module
package.preload["weread.ui.catalog_download_status"] = function()
    return {
        start=function(_host,_view,_id,_count,scan,apply)
            if scan then apply(scan(function() return true end),{}) end
        end,
        cancel=function() end,
    }
end
package.preload["ui/widget/buttondialog"] = function() return {new=function(_, options) return options end} end
package.preload["ui/widget/confirmbox"] = empty_module
package.preload["weread.lib.content"] = empty_module
package.preload["ui/widget/infomessage"] = empty_module
package.preload["ui/widget/inputdialog"] = function()
    return { new = function(_, options)
        options.getInputText = function(self) return self.input end
        return options
    end }
end
package.preload["weread.lib.logger"] = function()
    return { info = function() end, warn = function() end, err = function() end }
end
package.preload["ui/widget/progressbardialog"] = empty_module
package.preload["ui/widget/textviewer"] = empty_module
package.preload["weread.lib.protocol"] = empty_module

local closed = 0
local existing_files = {}
local damaged_files = {}
package.preload['weread.lib.chapter_cache_claim']=function()
    return {
        combined=function() end,
        usable=function(_,_,_,_,verify_source)
            assert(verify_source,'catalog status did not check chapter ownership')
            return true
        end,
        inspect=function() return {kind='single'} end,
        chapter_readable=function(_,path) return not damaged_files[path] end,
    }
end
package.preload['weread.lib.source_archive']=function()
    return {epub_container_readable=function(path) return existing_files[path] end}
end
package.preload["ui/uimanager"] = function()
    return {
        scheduleIn = function(_self, _delay, callback) callback() end,
        close = function() closed = closed + 1 end,
        show = function() end,
        nextTick = function(_self, callback) callback() end,
    }
end
package.preload["weread.lib.plugin_util"] = function()
    return {
        tr = function(text) return text end,
        T = function(text, ...)
            local values = { ... }
            return (text:gsub("%%(%d+)", function(index)
                return tostring(values[tonumber(index)] or "")
            end))
        end,
        log_error = tostring,
        display_error = tostring,
        file_exists = function(path) return existing_files[path] == true end,
    }
end

G_reader_settings = {
    readSetting = function(_self, key)
        return key == "items_per_page" and 5 or nil
    end,
}

local Library = require("weread.ui.library")

local checks, failures = 0, 0
local function expect(value, label)
    checks = checks + 1
    if not value then
        failures = failures + 1
        print("FAIL " .. label)
    end
end

local chapters = {}
for index = 1, 7 do
    chapters[index] = {
        chapterUid = index,
        title = "Chapter " .. tostring(index),
        wordCount = index * 100,
    }
end

local shown = {}
local fake_menu
local function choose(state,index)
    local item=state.items[index]
    if item.select_enabled~=false then state.options.on_choice(item) end
end
local function chapter_item(state, number)
    for _, item in ipairs(state.items) do
        if item.chapter_index == number then return item end
    end
end
local function choose_chapter(state, number)
    choose(state, assert(chapter_item(state, number)).idx)
end
local downloaded_options, downloaded_targets
local returned_to_parent = false
local opened_chapter
local single_chapter_refresh
local chapter_open_options
local host = {
    safeCallback = function(_self, _label, callback) return callback end,
    loadChapters = function(_self, _book, callback) callback(chapters) end,
    showList = function(_self, title, items, _empty, options)
        local state = { title = title, items = items, options = options }
        shown[#shown + 1] = state
        fake_menu = {
            item_group = {{},{}},
            getFocusItem = function(menu) return menu.item_group[2] end,
            getFirstVisibleItemIndex = function() return state.first_visible_item or 1 end,
            updateItems = function(_,focus,skip_layout)
                state.updates=(state.updates or 0)+1
                state.focus,state.skip_layout=focus,skip_layout
            end,
            switchItemTable = function(menu, _title, next_items, number, _match, subtitle)
                state.items, state.subtitle, state.restore_item = next_items, subtitle, number
                state.restore_focus = menu.itemnumber
            end,
        }
        return fake_menu
    end,
    confirmAndDownloadChapters = function(_self, _book, targets, _suffix, options)
        downloaded_options = options
        downloaded_targets = targets
    end,
    showTransientInfo = function() end,
    openChapter = function(_self, _book, chapter, on_downloaded, options)
        opened_chapter = chapter
        single_chapter_refresh = on_downloaded
        chapter_open_options = options
    end,
}
for key, value in pairs(Library) do
    if host[key] == nil then host[key] = value end
end

local persisted_books = {}
local book_reads = 0
host.settings = {
    get = function(_self, key, default)
        assert(key ~= "books", "catalog read the complete book collection")
        return default
    end,
    get_book = function(_self, id)
        assert(id == "book-1", "catalog read an unrelated book")
        book_reads = book_reads + 1
        return persisted_books[id]
    end,
}
local book = { bookId = "book-1", title = "Book", cached_chapters = {} }
host.library_db = {
    accountKey = function() return "synthetic-library" end,
    putBook = function() error("catalog display wrote unrelated book metadata") end,
}
local cancelled_view
package.loaded['weread.ui.catalog_request']={cancel=function(_,view) cancelled_view=view end}
host:showChapterList(book)
local original_view=host._chapter_list_view
original_view:onCloseWidget()
expect(cancelled_view==original_view,'closing chapter view immediately cancels its pending refresh')
original_view._catalog_closed=nil
expect(catalog_view_data.title == "Book" and #catalog_view_data.chapters == 7 and catalog_view_data.chapter_layout.fixed_width,
    "chapter catalog view receives the title and all chapters with a fixed row width")
expect(catalog_view_data.chapters[1].status == "100 words",
    "chapter catalog preserves the right-side word-count status")
expect(type(catalog_view_callbacks.on_refresh) == "function"
    and type(catalog_view_callbacks.on_select_download) == "function",
    "chapter catalog keeps refresh and multi-download actions")
local original_load,offline_notice=host.loadChapters,false
host.isNetworkLinkAvailable=function() return false end
host.loadChapters=function() error('offline refresh launched a catalog request') end
host.showOffline=function() offline_notice=true end
catalog_view_callbacks.on_refresh()
expect(offline_notice and host._chapter_list_view==original_view,'offline refresh interrupted the saved catalog')
host.loadChapters,host.isNetworkLinkAvailable,host.showOffline=original_load,nil,nil
catalog_view_callbacks.on_select(chapters[1])
expect(opened_chapter == chapters[1], "chapter row opens the selected chapter")
expect(type(single_chapter_refresh) == "function",
    "chapter row passes a post-download refresh callback")
expect(chapter_open_options.owner==original_view and chapter_open_options.is_current()
    and chapter_open_options.background and type(chapter_open_options.on_network_unavailable)=='function',
    'ordinary catalog selection did not own its background cache check and offline fallback')
existing_files["/cache/chapter-1.epub"] = true
persisted_books["book-1"] = {cached_chapters={["1"]="/cache/chapter-1.epub"}}
single_chapter_refresh("/cache/chapter-1.epub", function(rebuild) rebuild() end)
expect(host._chapter_list_view==original_view and catalog_view_data.chapters[1].status=="Cached",
    "single download updates its status without reopening the catalog")

host:showChapterDownloadSelection(book, chapters, function()
    returned_to_parent = true
    host:showChapterList(book)
end)
local selection_menu = shown[1]
expect(selection_menu.items[1].text == "[Download] Selected chapters (0)",
    "selection page starts with a distinct download action")
expect(selection_menu.items[6].text == "[Download] Selected chapters (0)",
    "download action repeats at the top of the second page")
expect(selection_menu.items[1].select_enabled==false, "empty selection did not disable download")

choose_chapter(selection_menu,1)
expect(chapter_item(selection_menu,1).text:find("[✓]", 1, true) == 1,
    "selected chapter gets an explicit visible marker")
expect(chapter_item(selection_menu,1).mandatory == "Selected",
    "selected chapter gets a visible right-side status")
expect(selection_menu.items[1].text == "[Download] Selected chapters (1)",
    "download action count updates after selection")
expect(selection_menu.focus==2 and selection_menu.skip_layout,
    "another layout pass or a focus reset was requested when selecting a chapter")

choose_chapter(selection_menu,1)
expect(chapter_item(selection_menu,1).text:find("[  ]", 1, true) == 1,
    "tapping a selected chapter removes its marker")
expect(selection_menu.items[1].text == "[Download] Selected chapters (0)",
    "download action count decreases after deselection")
choose_chapter(selection_menu,1)

choose(selection_menu,1)
expect(downloaded_options and downloaded_options.separate_chapters == true,
    "multi-selection starts a separate-chapter download")
expect(downloaded_options.offer_read == nil,
    "multi-selection preserves the read-after-download prompt")
existing_files["/cache/chapter-1.epub"] = true
persisted_books["book-1"] = {
    cached_chapters = { ["1"] = "/cache/chapter-1.epub" },
}
downloaded_options.on_complete(true)
expect(closed == 1 and returned_to_parent,
    "successful multi-download closes selection and returns to parent list")
expect(catalog_view_data.chapters[1].status == "Cached",
    "successful multi-download refreshes cached chapter status")
expect(book_reads == 3, "opening and refreshing the catalog read one book each")

local batch_view=host._chapter_list_view
catalog_view_callbacks.on_select_download()
local batch_menu=shown[#shown]
choose_chapter(batch_menu,2)
choose_chapter(batch_menu,3)
choose(batch_menu,1)
existing_files['/cache/second.epub']=true
persisted_books['book-1'].cached_chapters['2']='/cache/second.epub'
persisted_books['book-1'].cached_chapters['3']='/cache/not-saved.epub'
downloaded_options.on_complete(true)
expect(host._chapter_list_view==batch_view and catalog_view_data.chapters[2].status=='Cached'
    and catalog_view_data.chapters[3].status=='300 words',
    'a partial batch updated only the saved chapter and kept the catalog open')

local claims=require('weread.lib.chapter_cache_claim')
local old_combined,old_inspect,old_usable=claims.combined,claims.inspect,claims.usable
local proof={kind='combined',items={chapter_1=true,chapter_3=true,chapter_7=true},order={'chapter_1','chapter_3','chapter_7'},
    rendered_paths={chapter_1='first',chapter_3='third',chapter_7='seventh'}}
local Open=require('weread.ui.cached_chapter_open')
local old_stamp=Open.stamp
Open.stamp=function() end
local Archive=require('weread.lib.source_archive')
local scans=0
Archive.epub_chapters_readable=function(path,members)
    assert(path=='/cache/full.epub' and members==proof.rendered_paths)
    scans=scans+1
    return {first=true,third=true,seventh=false}
end
claims.combined=function(_,path) if path=='/cache/full.epub' then return proof end end
claims.inspect=function(record,path,...)
    return claims.combined(record,path) or old_inspect(record,path,...)
end
claims.usable=function(_,path) return path~='/cache/wrong.epub' end
host.getFullBookCachePath=function() return '/cache/full.epub' end
existing_files['/cache/full.epub']=true
existing_files['/cache/numeric.epub']=true
existing_files['/cache/wrong.epub']=true
local mappings={[2]='/cache/numeric.epub',['4']='/cache/missing.epub',['5']='/cache/wrong.epub'}
existing_files['/cache/broken.epub']=true
damaged_files['/cache/broken.epub']=true
mappings['6']='/cache/broken.epub'
book.cached_chapters=mappings
persisted_books['book-1']={cached_chapters=mappings,cached_full_book='/cache/full.epub'}
host:showChapterList(book)
expect(catalog_view_data.chapters[1].status=='Cached' and catalog_view_data.chapters[3].status=='Cached',
    'combined-book chapters were not marked cached')
expect(catalog_view_data.chapters[2].status=='Cached','numeric single-chapter key was not marked cached')
expect(catalog_view_data.chapters[4].status=='400 words' and catalog_view_data.chapters[5].status=='500 words',
    'missing or unverified cache was shown as available')
expect(catalog_view_data.chapters[6].status=='600 words','damaged chapter was marked cached')
expect(catalog_view_data.chapters[7].status=='700 words' and scans==1,
    'the catalog rechecked the same combined EPUB or marked its broken chapter cached')
expect(mappings['4']=='/cache/missing.epub','display removed the stale cache mapping')
host:showChapterDownloadSelection(book,chapters)
local status_menu=shown[#shown]
expect(chapter_item(status_menu,1).mandatory=='Cached' and chapter_item(status_menu,3).mandatory=='Cached',
    'combined-book status was missing from download selection')
expect(chapter_item(status_menu,2).mandatory=='Cached' and chapter_item(status_menu,4).mandatory=='400 words'
    and chapter_item(status_menu,5).mandatory=='500 words' and chapter_item(status_menu,6).mandatory=='600 words',
    'download selection used incorrect cache status')
expect(chapter_item(status_menu,7).mandatory=='700 words' and scans==2,
    'download selection rechecked the same combined EPUB or marked its broken chapter cached')
claims.combined,claims.inspect,claims.usable=old_combined,old_inspect,old_usable
Archive.epub_chapters_readable=nil
Open.stamp=old_stamp
host.getFullBookCachePath=nil

local manager=require('ui/uimanager')
local old_schedule,late=manager.scheduleIn,nil
manager.scheduleIn=function(_,_,callback) late=callback end
local reopened=false
host:showChapterDownloadSelection(book,chapters,function() reopened=true end)
local stale_selection=shown[#shown]
choose_chapter(stale_selection,1)
choose(stale_selection,1)
downloaded_options.on_complete(true)
expect(type(late)=='function','completed selection did not schedule its return')
fake_menu:onCloseWidget();late()
expect(not reopened,'closed selection reopened its parent after a late completion')
manager.scheduleIn=old_schedule

local input
host.showInputDialog = function(_, widget) input = widget end
local chapter_loads = 0
host.loadChapters = function(_, _, callback, force_refresh, read_only_cache, request_current)
    assert(force_refresh == true or read_only_cache == true, "catalog browsing allowed cache writes")
    if force_refresh then assert(not read_only_cache and request_current and request_current(),'catalog refresh lost its view') end
    chapter_loads = chapter_loads + 1
    callback(chapters)
end
chapters[1].title = "Chapter Alpha"
chapters[4].title = "Chapter Alpha"
host:showChapterList(book)
local before_search={offset={x=0,y=480},x=1,y=5,focused=true}
local original_layout=catalog_view_data.chapter_layout
host._chapter_list_view.position=before_search
catalog_view_callbacks.on_search()
input.input = "　ALPHA  chapter　"
input.buttons[1][2].callback()
local results = catalog_view_data.chapters
expect(chapter_loads == 1 and catalog_view_data.subtitle and #results == 2,
    "filter matches words without loading the catalog again")
expect(results[1].source == chapters[1] and results[2].source == chapters[4],
    "duplicate title results keep catalog order and chapter identity")
expect(results[1].title == "1. Chapter Alpha" and results[2].title == "4. Chapter Alpha",
    "duplicate title results are labeled by their original catalog index")
expect(catalog_view_data.chapter_layout==original_layout and results[2].catalog_index==4 and results[2].numbered,
    'filtered rows lost the identity of their measurements')
local filtered_view=host._chapter_list_view
catalog_view_callbacks.on_select(results[2].source)
expect(opened_chapter == chapters[4], "filtered selection opens the matching chapter")
existing_files['/cache/four.epub']=true
persisted_books['book-1'].cached_chapters['4']='/cache/four.epub'
single_chapter_refresh('/cache/four.epub',function(rebuild) rebuild() end)
expect(host._chapter_list_view==filtered_view and results[2].status=='Cached' and results[1].source==chapters[1],
    'a filtered download kept the view and updated the matching result')
expect(invalidated_widths[original_layout]==4,'filtered download left the original width cached')
catalog_view_callbacks.on_search()
input.buttons[1][1].callback()
expect(catalog_view_data.browsing_position==before_search and not catalog_view_data.subtitle,
    'clearing restored the browsing position of the full catalog')
expect(catalog_view_data.chapter_layout==original_layout,'clearing discarded the original catalog measurements')
catalog_view_callbacks.on_search()
input.input='Alpha'
input.buttons[1][2].callback()
catalog_view_callbacks.on_refresh()
expect(chapter_loads == 2 and #catalog_view_data.chapters == 2, "refresh preserves the active filter")
expect(catalog_view_data.chapter_layout~=original_layout,'refreshed data reused measurements from the previous catalog')
catalog_view_callbacks.on_search()
input.input = "missing chapter"
input.buttons[1][2].callback()
expect(catalog_view_data.empty_text == "No matching chapters.", "no matches have a visible message")
catalog_view_callbacks.on_search()
input.buttons[1][1].callback()
expect(not catalog_view_data.subtitle and #catalog_view_data.chapters == 7 and chapter_loads == 2,
    "clearing restores the catalog from memory")
expect(not catalog_view_data.browsing_position,'a refreshed catalog did not inherit an old row position')
expect(catalog_view_data.chapters[4].status=='Cached','clearing the filter kept the downloaded status')
do
    local full, opened = host._chapter_list_view, opened_chapter
    catalog_view_callbacks.on_search()
    input.input = "　7　"
    input.buttons[2][1].callback()
    expect(host._chapter_list_view == full and full.focused_chapter == chapters[7] and not full._shelf_popup,
        "jump did not focus the last row in place")
    catalog_view_callbacks.on_search()
    input.input = "Alpha"
    input.buttons[1][2].callback()
    local filtered = host._chapter_list_view
    catalog_view_callbacks.on_search()
    local notice, old_info
    old_info, host.showInfo = host.showInfo, function(_, message) notice = message end
    for _, value in ipairs({"", "0", "8", "-3", "1.5", "1e0", "Chapter 4"}) do
        notice, input.input = nil, value
        input.buttons[2][1].callback()
        expect(notice and filtered._shelf_popup == input and #catalog_view_data.chapters == 2,
            "invalid list number changed the filter or closed the dialog")
    end
    host.showInfo = old_info
    input.input = "3"
    local stale = input
    input.buttons[2][1].callback()
    local jumped = host._chapter_list_view
    expect(jumped ~= filtered and #catalog_view_data.chapters == 7 and jumped.focused_chapter == chapters[3],
        "jump while filtered used the filtered list instead of the full catalog")
    stale.input = "1"
    stale.buttons[2][1].callback()
    expect(jumped.focused_chapter == chapters[3] and chapter_loads == 2 and opened_chapter == opened,
        "jumping reloaded the catalog, opened a chapter, or revived a replaced dialog")
end
catalog_view_callbacks.on_search()
local old_query = input
host._chapter_list_view:onCloseWidget()
old_query.input = "Alpha"
old_query.buttons[1][2].callback()
expect(not catalog_view_data.subtitle and #catalog_view_data.chapters == 7, "closed catalog rejects a queued search")

host:showChapterList(book)
catalog_view_callbacks.on_select_download()
local filtered_selection = shown[#shown]
expect(filtered_selection.options.left_icon == "appbar.search", "download selection has a search entry")
filtered_selection.first_visible_item=6
local original_focus=chapter_item(filtered_selection,5)
fake_menu.item_group[2].entry=original_focus
fake_menu.item_group[2].idx=original_focus.idx
choose_chapter(filtered_selection,2)
local old_item = chapter_item(filtered_selection,3)
local function filter_selection(query)
    fake_menu:onLeftButtonTap()
    input.input = query
    input.buttons[1][2].callback()
end
filter_selection("　ALPHA chapter　")
expect(#filtered_selection.items == 4 and filtered_selection.items[3].text == "[  ] 1. Chapter Alpha"
    and filtered_selection.items[4].text == "[  ] 4. Chapter Alpha", "selection filter preserves duplicate positions")
filtered_selection.options.on_choice(old_item)
choose(filtered_selection,4)
expect(filtered_selection.items[1].text == "[Download] Selected chapters (2)", "hidden selection counts toward download")
fake_menu:onLeftButtonTap()
input.input = "unsubmitted"
local cancel = assert(input.buttons[1][3])
expect(cancel.id == "close", "chapter search binds Cancel to the native Back key")
local before_cancel = filtered_selection.items
cancel.callback()
expect(not fake_menu._shelf_popup and filtered_selection.items == before_cancel,
    "cancelling search preserved the active filter and its selections")
filter_selection("not a chapter title")
expect(#filtered_selection.items == 3 and filtered_selection.items[3].select_enabled == false
    and filtered_selection.items[3].text == "No matching chapters.", "empty selection filter has a visible message")
choose(filtered_selection,1)
expect(#downloaded_targets == 2 and downloaded_targets[1] == chapters[2] and downloaded_targets[2] == chapters[4],
    "filter downloads all selected chapters in original catalog order")
fake_menu:onLeftButtonTap()
input.buttons[1][1].callback()
expect(filtered_selection.subtitle == "" and chapter_item(filtered_selection,2).mandatory == "Selected"
    and chapter_item(filtered_selection,4).mandatory == "Selected" and filtered_selection.restore_item==original_focus.idx
    and filtered_selection.restore_focus==original_focus.idx and fake_menu.itemnumber==nil,
    "clearing the filter kept the selected chapters, original page and focused chapter")
filtered_selection.options.on_choice(old_item)
expect(filtered_selection.items[1].text=="[Download] Selected chapters (2)",
    "returning to the full list revived a stale chapter action")
fake_menu:onLeftButtonTap()
local old_selection_query = input
fake_menu:onCloseWidget()
old_selection_query.input = "Alpha"
old_selection_query.buttons[1][2].callback()
expect(not fake_menu._shelf_popup and filtered_selection.subtitle == "", "closing selection dismisses and invalidates its search")

chapters[2].title = "Introduction"
host:showChapterList(book)
catalog_view_callbacks.on_select_download()
local bulk = shown[#shown]
choose_chapter(bulk,2)
local old_download = bulk.items[1]
filter_selection("chapter")
expect(#bulk.items == 10 and bulk.items[7].text == "Matching chapters…",
    "matching chapter actions are reachable on a later page")
choose(bulk,7)
local options = assert(fake_menu._shelf_popup)
options.buttons[1][1].callback()
expect(bulk.items[1].text == "[Download] Selected chapters (7)"
    and bulk.items[10].text:find("[✓]",1,true)==1, "select matched every page and retained the hidden chapter")
local updates=bulk.updates
choose(bulk,7)
fake_menu._shelf_popup.buttons[1][1].callback()
expect(bulk.updates==updates, "selecting the same matches requested another page redraw")
local last_targets = downloaded_targets
bulk.options.on_choice(old_download)
expect(downloaded_targets == last_targets, "an old filter's download button started a different selection")
choose(bulk,1)
expect(#downloaded_targets == 7 and downloaded_targets[2] == chapters[2] and downloaded_targets[7] == chapters[7],
    "bulk download did not preserve original chapter order")
choose(bulk,2)
options = assert(fake_menu._shelf_popup)
options.buttons[2][1].callback()
choose(bulk,1)
expect(#downloaded_targets == 1 and downloaded_targets[1] == chapters[2],
    "deselecting matches removed a hidden selection")
choose(bulk,2)
options = assert(fake_menu._shelf_popup)
local old_tick, queued = manager.nextTick
manager.nextTick = function(_, callback) queued = callback end
options.buttons[1][1].callback()
fake_menu:onCloseWidget();queued()
manager.nextTick = old_tick
expect(bulk.items[1].text == "[Download] Selected chapters (1)", "a closed menu applied deferred bulk selection")

host:showChapterList(book)
catalog_view_callbacks.on_select_download()
local range = shown[#shown]
choose_chapter(range,1)
choose_chapter(range,5)
expect(range.items[7].text == "Select range", "later pages have the range action")
choose(range,7)
expect(range.items[7].text == "Cancel range" and range.items[1].select_enabled == false
    and range.items[1].text == "Choose the first chapter to download", "entering range mode gives instructions")
choose_chapter(range,6)
expect(chapter_item(range,6).mandatory == "Range start"
    and range.items[1].text == "Choose the last chapter (start: 6)", "range start is shown before choosing the end")
local old_endpoint = chapter_item(range,3)
filter_selection("missing title")
range.options.on_choice(old_endpoint)
expect(range.items[2].text == "Cancel range" and range.items[1].text == "Choose the last chapter (start: 6)",
    "missing matches keep the range mode and a stale endpoint cannot apply it")
fake_menu:onLeftButtonTap()
input.input = "7"
input.buttons[2][1].callback()
expect(range.restore_item == chapter_item(range,7).idx and range.restore_focus == range.restore_item
    and range.subtitle == "" and chapter_item(range,6).mandatory == "Range start"
    and chapter_item(range,1).mandatory == "Selected" and chapter_item(range,7).mandatory ~= "Selected",
    "ordinal jump in download selection lost the range, changed checkmarks or focused a page action")
filter_selection("Introduction")
choose_chapter(range,2)
expect(range.items[1].text == "[Download] Selected chapters (6)"
    and chapter_item(range,2).mandatory == "Selected", "range adds the inclusive catalog span across filters")
choose(range,1)
for index=1,6 do
    expect(downloaded_targets[index] == chapters[index], "range targets use catalog order and retain existing selections")
end
expect(#downloaded_targets == 6, "range selects no chapters beyond its endpoints")
filter_selection("Chapter")
choose(range,2)
assert(fake_menu._shelf_popup).buttons[3][1].callback()
choose_chapter(range,7)
choose(range,2)
expect(range.items[1].text == "[Download] Selected chapters (6)" and chapter_item(range,7).mandatory ~= "Selected",
    "cancel leaves the selected chapters untouched")
choose(range,2)
assert(fake_menu._shelf_popup).buttons[3][1].callback()
choose_chapter(range,7)
choose_chapter(range,7)
expect(range.items[1].text == "[Download] Selected chapters (7)", "matching endpoints add one chapter")

host:showChapterList(book)
defer_status_update=true
catalog_view_callbacks.on_select(chapters[7])
persisted_books['book-1'].cached_chapters['7']='/cache/status-seven.epub'
existing_files['/cache/status-seven.epub']=true
single_chapter_refresh('/cache/status-seven.epub',function(rebuild) rebuild() end)
expect(type(complete_status_update)=='function','the catalog did not retain the deferred layout callback')
catalog_view_callbacks.on_search()
input.input=chapters[7].title
input.buttons[1][2].callback()
local after_deferred_filter=host._chapter_list_view
expect(#catalog_view_data.chapters==1 and catalog_view_data.chapters[1].source==chapters[7]
    and catalog_view_data.chapters[1].status=='Cached','a filter lost the status from a pending layout update')
complete_status_update(false)
expect(host._chapter_list_view==after_deferred_filter,'a stale status callback rebuilt the replaced catalog')

print(string.format(
    "chapter_list_ui_spec: %d checks, %d failure(s)", checks, failures))
os.exit(failures == 0 and 0 or 1)
