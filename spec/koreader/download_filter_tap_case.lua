return function(host, id, native, pump)
    local UI = require('ui/uimanager')
    local tr = require('weread.lib.plugin_util').tr
    local Browse = require('weread.lib.download_browse')
    local db = host.library_db
    local previous_browse = db:getProfileState(Browse.KEY) or Browse.new()
    assert(db:putProfileState(Browse.KEY, Browse.new()))
    local shelf = host.settings:get('shelf')
    local previous_tap = shelf.tap_to_read
    shelf.tap_to_read = true
    host.settings:set('shelf', shelf)
    host.settings:flush()

    require('weread.ui.download_library').show(host)
    pump(function() return host.shelf_view and host.shelf_view._discovery_tab=='downloads' end)
    local previous = host.shelf_view
    UI:forceRePaint()
    previous.settings_button:onTapSelectButton()
    pump(function() return previous._shelf_popup end)
    local label = tr(native and 'Saved E-Ink chapters' or 'Standard downloads')
    local choice
    for _,row in ipairs(previous._shelf_popup.buttons) do
        if row[1].text==label then choice=row[1];break end
    end
    assert(choice, 'missing download filter').callback()
    pump(function() return host.shelf_view and host.shelf_view~=previous end)
    local view = host.shelf_view
    local book = assert(view.books[1])
    assert(view.title==label and #view.books==1 and book.bookId==id and book._download_standard and book._download_eink,
        'the filter lost the mixed-format book or the other copy')
    dofile(arg[1]..'/spec/koreader/tap_book_cell.lua')(view,book)
    return function()
        local fresh = require('weread.lib.settings'):new()
        local preferences = fresh:get('shelf')
        preferences.tap_to_read = previous_tap
        fresh:set('shelf', preferences)
        fresh:flush()
        assert(db:putProfileState(Browse.KEY, previous_browse))
    end
end
