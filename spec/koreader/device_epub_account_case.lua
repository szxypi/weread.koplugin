-- One physical EPUB can be opened from the WeRead shelf or as a local book.
return function(stage, path, host, Reader, FM, UI, pump, invoke_menu, open_picker)
    local id = '900001'
    local dir = assert(path:match('^(.*)/'))
    local companion = dir..'/companion.epub'
    local receipt = os.getenv('KO_HOME')..'/indexed-epub-positions'
    if stage == 'managed-switch' then
        assert(host.settings:update_auth{account={user_vid='900000', name='Synthetic'},
            cookies={wr_vid='900000', wr_skey='synthetic-session'}})
        local book = {book_id=id, bookId=id, title='Indexed synthetic EPUB',
            cache_dir=dir, cached_file=path, cached_full_book=path, readUpdateTime=os.time()}
        host.settings:set('books', {[id]=book})
        host.settings:flush()
        assert(host.library_db:cacheShelf({book}, {}))
    end
    local account = assert(host.library_db:accountKey())
    local function opened(previous, expected)
        pump(function()
            local reader = Reader.instance
            return reader and reader ~= previous and reader.weread and reader.document
                and reader.document.file == (expected or path) and not reader.postReaderReadyCallback
        end, 'indexed book did not open')
        return Reader.instance
    end
    local function next_page(reader)
        local page = reader:getCurrentPage()
        reader.rolling:onGotoViewRel(1)
        pump(function() return reader:getCurrentPage() > page end, 'indexed book did not turn')
    end
    local function standalone(reader)
        assert(reader.weread._device_epub_document == reader.document and not reader.weread:detectWeReadBook())
        assert(not reader.weread.progress_sync.current_book_id and reader.weread.library_db:accountKey() == account)
        assert(reader.weread.settings:find_book_by_file(path) == id)
    end
    FM.instance:openFile(path)
    local managed = opened(nil)
    assert(managed.weread:detectWeReadBook() == id and managed.weread._native_account_location.allowed)
    if stage == 'managed-switch' then
        assert(managed.weread:onShowWeReadQuickMenu())
        local quick
        pump(function()
            quick = UI:getTopmostVisibleWidget()
            return quick and quick.getButtonById and quick:getButtonById('local_marks')
        end,'managed reader quick actions did not open')
        assert(not quick:getButtonById('device_read_later'), 'managed EPUB offered a device-only list shortcut')
        UI:close(quick)
        dofile(assert(arg[0]:match('^(.*)/'))..'/local_mark_search_case.lua')(managed, UI, pump)
        next_page(managed)
        managed:onFlushSettings()
        local map = assert(managed.doc_settings:readSetting('weread_account_locations'))
        local account_pointer = assert(map.entries[account].xpointer)
        local chooser, file = open_picker(function() invoke_menu(managed.weread, 'Open local EPUB') end)
        chooser:onMenuSelect(file)
        local device = opened(managed)
        standalone(device)
        next_page(device)
        next_page(device)
        local local_pointer = assert(device.rolling.xpointer)
        assert(local_pointer ~= account_pointer)
        device:onFlushSettings()
        assert(device.doc_settings:readSetting('weread_account_locations').entries[account].xpointer == account_pointer)
        local out = assert(io.open(receipt, 'w'))
        assert(out:write(account_pointer, '\n', local_pointer))
        assert(out:close())
        chooser, file = open_picker(function() invoke_menu(device.weread, 'Open local EPUB') end, companion)
        chooser:onMenuSelect(file)
        local other = opened(device, companion)
        assert(other.weread._device_epub_document == other.document and not other.weread:detectWeReadBook())
        other:onClose(false)
    else
        local src = assert(io.open(receipt, 'r'))
        local account_pointer, local_pointer = src:read('*l'), src:read('*a')
        src:close()
        assert(managed.rolling.xpointer == account_pointer, 'the account inherited the device position')
        invoke_menu(managed.weread, 'Local reading history')
        local menu = assert(UI:getTopmostVisibleWidget())
        assert(menu.item_table[1].record.path == companion and menu.item_table[2].record.path == path,
            'an ordinary account open reordered the local reading history')
        UI:forceRePaint()
        local item = assert(menu.item_group[2])
        assert(item.entry == menu.item_table[2])
        local d = item.dimen
        local pos = require('ui/geometry'):new{x=d.x+math.floor(d.w/2), y=d.y+math.floor(d.h/2)}
        UI:sendEvent(require('ui/event'):new('Gesture', {ges='tap', pos=pos}))
        local history_reader = opened(managed)
        standalone(history_reader)
        assert(history_reader.rolling.xpointer == local_pointer, 'the older history entry inherited the account position')
        next_page(history_reader)
        local_pointer = assert(history_reader.rolling.xpointer)
        history_reader:onFlushSettings()
        assert(history_reader.doc_settings:readSetting('weread_account_locations').entries[account].xpointer == account_pointer)
        history_reader:onClose(false)
        if not FM.instance then FM:showFiles(dir) end
        local plugin = FM.instance.weread
        invoke_menu(plugin, 'Bookshelf')
        pump(function() return plugin.shelf_view and plugin.shelf_view.books[1] end, 'saved shelf missing')
        local shelf = plugin.shelf_view
        local book = assert(shelf.books[1])
        assert(#shelf.books==1 and book.bookId==id)
        dofile(assert(arg[0]:match('^(.*)/'))..'/tap_book_cell.lua')(shelf,book)
        pump(function() return plugin._book_detail_view end, 'shelf book details missing')
        UI:forceRePaint()
        local read = plugin._book_detail_view._footer_actions[3]
        assert(read.text == require('weread.lib.plugin_util').tr('▤ Read'))
        read:onTapFooterAction()
        managed = opened(history_reader)
        assert(managed.weread:detectWeReadBook()==id and not managed.weread._device_epub_document)
        assert(managed.rolling.xpointer==account_pointer, 'reading via history changed the shelf reading position')
        managed:onClose(false)
        if not FM.instance then FM:showFiles(dir) end
        local manager = FM.instance.weread
        invoke_menu(manager, 'WeRead home')
        pump(function() return manager.shelf_view and manager.shelf_view._device_resume_button end, 'signed-in home lost its device book')
        local books = manager.shelf_view.books
        assert(#books == 1 and books[1].bookId == id, 'the local shortcut displaced the account book on the home screen')
        UI:forceRePaint()
        manager.shelf_view._device_resume_button:onTapSelectButton()
        local device = opened(managed)
        standalone(device)
        assert(device.rolling.xpointer == local_pointer, 'the home shortcut inherited the account position')
        device:onClose(false)
    end
end
