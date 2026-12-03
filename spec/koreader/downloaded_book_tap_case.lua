return function(host, pump, stage, path)
    local Reader = require('apps/reader/readerui')
    local tap_book = dofile(arg[1]..'/spec/koreader/tap_book_cell.lua')
    local settings = host.settings
    local account = assert(host.library_db:accountKey())
    local id = '900001'
    local first = stage == 'direct'
    if first then
        local book = {book_id=id, bookId=id, title='Indexed test book', readUpdateTime=os.time(),
            cache_dir=path:match('^(.+)/'), cached_file=path, cached_full_book=path, _library_account_key=account}
        settings:set('books', {[id]=book})
        settings:flush()
        assert(host.library_db:cacheShelf({book}, {}))
    end
    require('weread.ui.download_library').show(host)
    pump(function() return host.shelf_view and host.shelf_view._discovery_tab=='downloads' and not host._download_library_job end)
    local function tap()
        local view = assert(host.shelf_view)
        local book = assert(view.books[1])
        assert(#view.books==1 and book.bookId==id and book._download_standard)
        tap_book(view,book)
    end
    if first then
        assert(settings:get('shelf').tap_to_read~=true)
        tap()
        pump(function() return host._book_detail_view end)
        local before = host.shelf_view
        host._book_detail_view:onClose()
        pump(function() return host.shelf_view and host.shelf_view~=before and not host._download_library_job end)
        local shelf = settings:get('shelf')
        shelf.tap_to_read = true
        settings:set('shelf', shelf)
        settings:flush()
    end
    assert(settings:get('shelf').tap_to_read==true)
    tap()
    pump(function()
        assert(not host._book_detail_view, 'a tap with direct reading enabled opened the details instead')
        local reader = Reader.instance
        return reader and reader.document and reader.weread and not reader.postReaderReadyCallback
    end)
    local reader = Reader.instance
    assert(reader.document.file==path and reader.weread:detectWeReadBook()==id)
    local marker = os.getenv('KO_HOME')..'/downloaded-book-anchor'
    if first then
        local before = reader:getCurrentPage()
        reader.rolling:onGotoViewRel(1)
        pump(function() return reader:getCurrentPage()>before end)
        local out = assert(io.open(marker,'w'))
        assert(out:write(assert(reader.rolling.xpointer))); assert(out:close())
    else
        local src = assert(io.open(marker,'r'))
        assert(reader.rolling.xpointer==src:read('*a'), 'downloaded book lost its native position')
        assert(src:close())
    end
    reader:onClose(false)
    print('PASS: '..stage..' downloaded book by tap, with the native reading position and no network')
end
