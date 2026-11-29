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
    for uid=34,40 do
        local key=tostring(uid)
        local chapter={chapterUid=key,chapterIdx=uid,title='Synthetic chapter '..key,wordCount=4000}
        catalog[#catalog+1]=chapter
        if uid==35 or uid==36 or uid==38 or uid==39 then
            local text='<p>'..string.rep('Synthetic sentence in chapter '..key..'. ',450)..'</p>'
            paths[key]=assert(Content.save_chapter_epub(host.settings,book,chapter,text,{},'',Identity.capture(book)))
        end
    end
    local combined=assert(Content.save_book_epub(host.settings,book,{catalog[6],catalog[7]},{
        ['39']='<p>'..string.rep('Combined EPUB chapter 39. ',250)..'</p>',
        ['40']='<p>'..string.rep('Combined EPUB chapter 40. ',250)..'</p>',
    },'mixed-offline',{},'',nil,Identity.capture(book)))
    book.cached_full_book,book.cached_file,book.cached_chapters=combined,nil,paths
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
        pump(function()
            local top=UI:getTopmostVisibleWidget()
            return top and top.getButtonById and top:getButtonById(button_id)
        end)
        press(button_id)
    end
    local function choose(reader,active)
        pump(function() return active._native_direct_reading and active._native_direct_reading.menu end)
        local menu=assert(active._native_direct_reading.menu)
        assert(Reader.instance==reader and #menu.item_table==1 and menu.title==tr('Choose a saved chapter copy'),
            'adjacent reading did not offer only the matching E-Ink chapter')
        return menu
    end
    local function expect_eink(menu,path)
        path=path or input.path
        menu:onMenuSelect(menu.item_table[1])
        pump(function() return Reader.instance and Reader.instance.document.file==path end)
        if path==input.path then
            assert(Reader.instance.document:isXPointerInCurrentPage(anchor),'E-Ink chapter lost its saved page')
        end
    end
    local function forget_standard(active,uid)
        local stored=active.settings:get('books',{})
        stored[id].cached_chapters[uid]=nil
        active.settings:set('books',stored);active.settings:flush()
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

    -- 37 and 38 are the downloaded native chapters. 38 is also available as
    -- a regular chapter in this fixture, so verify native still takes priority.
    reader=Reader.instance;active=reader.weread
    quick(active,'next_chapter')
    pump(function() return Reader.instance and Reader.instance.document.file==input.alternative end)
    reader,active=open_standard('39')
    reader.rolling:onGotoPage(2)
    local saved_page=reader:getCurrentPage()
    assert(saved_page==2)
    forget_standard(active,'38')
    quick(active,'previous_chapter');expect_eink(choose(reader,active),input.alternative)
    reader=Reader.instance;active=reader.weread
    local source_page=reader:getCurrentPage()
    local Archive=require('weread.lib.source_archive')
    local probe=Archive.epub_container_readable
    local pid=tonumber(require('ffi').C.getpid())
    function Archive.epub_container_readable(path)
        if path==paths['39'] then
            assert(tonumber(require('ffi').C.getpid())~=pid,'regular EPUB was checked on the interface')
            require('socket').sleep(.85)
        end
        return probe(path)
    end
    quick(active,'next_chapter')
    pump(function() return active._cached_chapter_open~=nil end)
    reader.rolling:onGotoPage(source_page==1 and 2 or 1)
    assert(not active._cached_chapter_open and not active._native_direct_navigation and Reader.instance==reader,
        'turning the E-Ink page did not cancel the pending EPUB open')
    Archive.epub_container_readable=probe
    reader.rolling:onGotoPage(source_page)
    quick(active,'reader_progress')
    pump(function() return active._weread_reader_progress and active._weread_reader_progress.dialog end)
    press('progress_next_chapter')
    pump(function() return Reader.instance and Reader.instance.document.file==paths['39'] end)
    assert(Reader.instance:getCurrentPage()==saved_page,'the regular chapter lost its saved page after the round trip')

    reader=Reader.instance;active=reader.weread
    forget_standard(active,'39')
    quick(active,'previous_chapter');expect_eink(choose(reader,active),input.alternative)
    reader=Reader.instance
    reader.rolling:onGotoPage(reader.document:getPageCount())
    reader.rolling:onGotoViewRel(1)
    pump(function() return Reader.instance and Reader.instance.document.file==combined end)
    local Dom=require('weread.lib.source_dom')
    local target=assert(Dom.chapter_start(Reader.instance.document,id,'39'))
    pump(function() return Reader.instance.document:isXPointerInCurrentPage(target) end)
end
