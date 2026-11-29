-- Exercise the installed reader's mixed-format navigation with networking blocked.
return function(input,id,host,home,pump)
    local UI=require('ui/uimanager')
    local Reader=require('apps/reader/readerui')
    local Content=require('weread.lib.content')
    local Identity=require('weread.lib.book_file_identity')
    local tr=require('weread.lib.plugin_util').tr
    require('ui/network/manager').isConnected=function() return false end
    -- Keep the selected native copy's original page from the preceding process.
    local file=assert(io.open(home..'/anchor','rb'))
    local anchor=assert(file:read('*a'));assert(file:close())
    local book=assert(host.settings:get_book(id))
    local catalog,paths={},{}
    for uid=34,38 do
        local key=tostring(uid)
        local chapter={chapterUid=key,chapterIdx=uid,title='Synthetic chapter '..key,wordCount=4000}
        catalog[#catalog+1]=chapter
        if uid==35 or uid==36 or uid==38 then
            local text='<p>'..string.rep('Synthetic sentence in chapter '..key..'. ',450)..'</p>'
            paths[key]=assert(Content.save_chapter_epub(host.settings,book,chapter,text,{},'',Identity.capture(book)))
        end
    end
    book.cached_full_book,book.cached_file,book.cached_chapters=nil,nil,paths
    local books=host.settings:get('books',{});books[id]=book
    host.settings:set('books',books);host.settings:flush()
    assert(host.library_db:putChapters(id,catalog))
    local function open_standard(uid)
        local opener=Reader.instance and Reader.instance.weread or host
        opener:openFile(paths[uid])
        pump(function() return Reader.instance and Reader.instance.document.file==paths[uid] end)
        local reader=Reader.instance
        assert(tostring(reader.weread:detectWeReadBook())==id and reader.document:getPageCount()>=2)
        return reader,reader.weread
    end
    local function press(button_id)
        local top=assert(UI:getTopmostVisibleWidget())
        local button=assert(top:getButtonById(button_id),button_id)
        assert(button.enabled~=false,button_id..' was disabled')
        UI:forceRePaint();button:onTapSelectButton()
    end
    local function quick(active,button_id)
        assert(active:onShowWeReadQuickMenu())
        pump(function() return not active._cached_chapter_open end)
        press(button_id)
    end
    local function choose(reader,active)
        pump(function() return active._native_direct_reading and active._native_direct_reading.menu end)
        local menu=assert(active._native_direct_reading.menu)
        assert(Reader.instance==reader and #menu.item_table==1 and menu.title==tr('Choose a saved chapter copy'),
            'adjacent reading did not offer only the matching E-Ink chapter')
        return menu
    end
    local function expect_eink(menu)
        menu:onMenuSelect(menu.item_table[1])
        pump(function() return Reader.instance and Reader.instance.document.file==input.path end)
        assert(Reader.instance.document:isXPointerInCurrentPage(anchor),'E-Ink chapter lost its saved page')
    end

    local reader,active=open_standard('36')
    local standard_page=reader:getCurrentPage()
    quick(active,'next_chapter')
    local menu=choose(reader,active)
    UI:close(menu)
    assert(not active._native_direct_reading and reader:getCurrentPage()==standard_page)
    quick(active,'next_chapter')
    choose(reader,active)
    reader.rolling:onGotoPage(standard_page==1 and 2 or 1)
    assert(not active._native_direct_reading and Reader.instance==reader,
        'a page turn retained the E-Ink chapter chooser')
    quick(active,'next_chapter');expect_eink(choose(reader,active))

    reader,active=open_standard('38')
    quick(active,'reader_progress')
    pump(function() return active._weread_reader_progress and active._weread_reader_progress.dialog end)
    press('progress_previous_chapter');expect_eink(choose(reader,active))

    reader,active=open_standard('35')
    quick(active,'previous_chapter')
    pump(function() return active._saved_chapter_menu~=nil end)
    assert(Reader.instance==reader and not active._native_direct_reading
        and active._saved_chapter_menu.subtitle==tr('Chapter unavailable offline'),
        'a different E-Ink chapter replaced the unavailable target')

    reader,active=open_standard('36')
    G_reader_settings:saveSetting('end_document_action','next_file')
    reader.rolling:onGotoPage(reader.document:getPageCount())
    reader.rolling:onGotoViewRel(1)
    expect_eink(choose(reader,active))
end
