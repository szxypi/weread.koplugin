return function(stage, path, host, Reader, UI, pump, invoke)
    local id = '900001'
    local tr = require('weread.lib.plugin_util').tr
    local Store = require('weread.lib.read_later')
    local receipt = os.getenv('KO_HOME')..'/read-later-xpointer'
    if stage == 'later-account-add' then
        assert(host.settings:update_auth{account={user_vid='900000',name='Synthetic'},
            cookies={wr_vid='900000',wr_skey='synthetic-session'}})
        local book = {book_id=id,bookId=id,title='Indexed Reading List EPUB',author='Synthetic author',
            cache_dir=assert(path:match('^(.*)/')),cached_file=path,cached_full_book=path}
        host.settings:set('books',{[id]=book})
        host.settings:flush()
        assert(host.library_db:cacheShelf({book},{}))
        host:showBookRecord(book,{cached_only=true})
        local detail = assert(host._book_detail_view)
        local button
        for _, item in ipairs(detail._action_buttons) do
            if item.text == tr('Add to Read later') then button = item end
        end
        UI:forceRePaint()
        assert(button,'missing detail action'):onTapSelectButton()
        assert(Store.find_book(host,Store.account(host),id))
        host:closeWeReadUI()
    end
    if stage == 'later-account-many' then
        local account = assert(Store.account(host))
        for index = 1, Store.LIMIT do
            assert(Store.add_book(host,account,{bookId=tostring(800000+index),title=index == 1 and 'Marked for later' or ('Saved title %03d'):format(index)}))
        end
        local function unexpected() error('the reading list scanned book downloads or covers') end
        host.getShelfCoverCache, host.isBookDownloaded, host.fetchVisibleShelfCovers = unexpected, unexpected, unexpected
        invoke(host,'Read later')
        local view = assert(host.shelf_view)
        assert(#view.books == Store.LIMIT and not view.cover_mode)
        view.on_page_changed(2)
        view = assert(host.shelf_view)
        assert(view.page == 2)
        view.on_search()
        local input = assert(view._shelf_popup)
        input:setInputText('MARKED for later')
        input.buttons[1][2].callback()
        view = assert(host.shelf_view)
        assert(#view.books == 1 and view.books[1].bookId == '800001')
        view.on_select(view.books[1])
        local message = UI:getTopmostVisibleWidget()
        assert(not Reader.instance and message ~= view and message.text == tr('No cached file.'))
        assert(#Store.list(host) == Store.LIMIT)
        return
    end
    invoke(host,'Read later')
    local view = assert(host.shelf_view)
    assert(view._discovery_tab == 'read_later' and #view.books == 1 and view.books[1].bookId == id)
    if stage == 'later-account-forget' then
        view.on_hold(view.books[1])
        local confirm = assert(view._shelf_popup)
        confirm.cancel_callback()
        assert(host.shelf_view == view and #view.books == 1)
        view.on_hold(view.books[1])
        assert(view._shelf_popup).ok_callback()
        assert(#assert(host.shelf_view).books == 0 and not Store.find_book(host,Store.account(host),id))
        assert(host.library_db:getShelfEntry(id) and host.settings:get_book(id).cached_full_book == path)
        return
    end
    if stage == 'later-account-reopen' then
        view.on_search()
        local input = assert(view._shelf_popup)
        input:setInputText('synthetic AUTHOR')
        input.buttons[1][2].callback()
        view = assert(host.shelf_view)
        assert(#view.books == 1 and view.books[1].bookId == id and not view._shelf_popup)
    end
    view.on_select(view.books[1])
    pump(function()
        local reader = Reader.instance
        return reader and reader.document and reader.document.file == path and reader.weread and not reader.postReaderReadyCallback
    end,'reading list did not open the downloaded WeRead file')
    local reader = Reader.instance
    assert(reader.weread:detectWeReadBook() == id and not reader.weread._device_epub_document)
    if stage == 'later-account-add' then
        reader.rolling:onGotoPage(3)
        pump(function() return reader:getCurrentPage() == 3 end,'indexed book did not turn')
        local out = assert(io.open(receipt,'w'))
        assert(out:write(reader.rolling.xpointer))
        assert(out:close())
    else
        local saved = assert(io.open(receipt,'r'))
        assert(reader.rolling.xpointer == saved:read('*a'),'reading list lost the saved location')
        assert(saved:close())
    end
    reader:onClose(false)
end
