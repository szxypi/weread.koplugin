-- A file indexed by WeRead can also be first saved and then read through the device library.
return function(stage,path,host,Reader,FM,UI,pump,invoke,tr)
    local Store = require('weread.lib.read_later')
    local Recent = require('weread.lib.device_epub_recent')
    local directory = assert(path:match('^(.+)/[^/]+$'))
    local id = '900001'
    local function find_book(plugin)
        invoke(plugin,'Local EPUB library')
        local menu, row
        pump(function()
            local owner = plugin._device_library
            menu = owner and owner.menu
            if menu and not plugin._cached_chapter_open and UI:getTopmostVisibleWidget()==menu then
                for _,item in ipairs(menu.item_table) do
                    if item.entry and item.entry.path==path then row=item; return true end
                end
            end
        end,'saved folder did not list indexed EPUB')
        menu:onGotoPage(menu:getPageNumber(row.index))
        return menu,row
    end
    local function toggle(plugin,label)
        local menu,row = find_book(plugin)
        menu:onMenuHold(row)
        local box = assert(menu._shelf_popup)
        assert(UI:getTopmostVisibleWidget()==box)
        local button = assert(box:getButtonById('read_later'))
        assert(button.text==tr(label))
        button.callback()
        pump(function() return not menu._shelf_popup and UI:getTopmostVisibleWidget()==menu end,'book action did not return')
        menu:onClose()
    end
    local function open_book(plugin)
        local menu,row = find_book(plugin)
        menu:onMenuSelect(row)
    end
    local function reader_ready(before)
        pump(function()
            local r = Reader.instance
            return r and r~=before and r.document and r.document.file==path and r.weread and not r.postReaderReadyCallback
        end,'indexed EPUB did not open')
        return Reader.instance
    end
    local function local_reader(reader)
        assert(reader.weread._device_epub_document==reader.document and not reader.weread:detectWeReadBook())
        assert(not reader.weread.progress_sync.current_book_id and reader.weread.settings:find_book_by_file(path)==id)
    end
    if stage=='lib-open-save' then
        G_reader_settings:saveSetting('weread_device_library_root',directory)
        G_reader_settings:flush()
        assert(host.settings:update_auth{account={user_vid='900000',name='Synthetic'},
            cookies={wr_vid='900000',wr_skey='synthetic-session'}})
        local book={book_id=id,bookId=id,title='Indexed EPUB',cache_dir=directory,cached_full_book=path,cached_file=path}
        host.settings:set('books',{[id]=book})
        host.settings:flush()
        assert(host.library_db:cacheShelf({book},{}))
        toggle(host,'Add to Read later')
        assert(not Reader.instance and #Recent.list(host)==0)
        local member = assert(Store.find_device(host,path))
        assert(member.kind=='device' and Store.device_stamp(host,member))
        toggle(host,'Remove from Read later')
        assert(not Store.find_device(host,path) and #Recent.list(host)==0)
        toggle(host,'Add to Read later')
        return
    end
    local account = assert(host.library_db:accountKey())
    local receipt = os.getenv('KO_HOME')..'/local-library-open-positions'
    if stage=='lib-open-account' then
        FM.instance:openFile(path)
        local managed = reader_ready()
        assert(managed.weread:detectWeReadBook()==id and not managed.weread._device_epub_document)
        managed.rolling:onGotoPage(2)
        assert(managed:getCurrentPage()==2 and #Recent.list(managed.weread)==0)
        managed:onFlushSettings()
        local official = assert(managed.doc_settings:readSetting('weread_account_locations').entries[account].xpointer)
        open_book(managed.weread)
        local standalone = reader_ready(managed)
        local_reader(standalone)
        standalone.rolling:onGotoPage(4)
        assert(standalone:getCurrentPage()==4)
        local pointer = assert(standalone.rolling.xpointer)
        assert(pointer~=official)
        open_book(standalone.weread)
        pump(function() return UI:getTopmostVisibleWidget()==standalone and not standalone.weread._device_library end,
            'selecting current local file reopened the reader or lost the position')
        assert(Reader.instance==standalone and standalone.rolling.xpointer==pointer and #Recent.list(standalone.weread)==1)
        standalone:onFlushSettings()
        assert(standalone.doc_settings:readSetting('weread_account_locations').entries[account].xpointer==official)
        local out=assert(io.open(receipt,'w'))
        assert(out:write(official,'\n',pointer));assert(out:close())
        standalone:onClose(false)
        return
    end
    assert(stage=='lib-open-reopen')
    local src=assert(io.open(receipt,'r'))
    local official,pointer=src:read('*l'),src:read('*a');assert(src:close())
    open_book(host)
    local local_book = reader_ready()
    local_reader(local_book)
    assert(local_book:getCurrentPage()==4 and local_book.rolling.xpointer==pointer)
    assert(Store.find_device(local_book.weread,path))
    toggle(local_book.weread,'Remove from Read later')
    assert(not Store.find_device(local_book.weread,path) and local_book.rolling.xpointer==pointer)
    local_book:onClose(false)
    if not FM.instance then FM:showFiles(directory) end
    FM.instance:openFile(path)
    local managed = reader_ready(local_book)
    assert(managed.weread:detectWeReadBook()==id and managed:getCurrentPage()==2 and managed.rolling.xpointer==official)
    managed:onClose(false)
end
