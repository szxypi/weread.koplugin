-- One physical EPUB can be opened from the WeRead shelf or as a local book.
return function(stage, path, host, Reader, FM, UI, pump, invoke_menu, open_picker)
    local id = '900001'
    local dir = assert(path:match('^(.*)/'))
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
    local function opened(previous)
        pump(function()
            local reader = Reader.instance
            return reader and reader ~= previous and reader.weread and reader.document
                and reader.document.file == path and not reader.postReaderReadyCallback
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
        device:onClose(false)
    else
        local src = assert(io.open(receipt, 'r'))
        local account_pointer, local_pointer = src:read('*l'), src:read('*a')
        src:close()
        assert(managed.rolling.xpointer == account_pointer, 'the account inherited the device position')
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
