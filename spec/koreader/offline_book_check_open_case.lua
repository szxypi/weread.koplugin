-- Exercise the installed readers from the actual readiness report menus.
return function(host,view,pump,press,evidence,detail)
    local UI=require('ui/uimanager')
    local Reader=require('apps/reader/readerui')
    local FM=require('apps/filemanager/filemanager')
    local Client=require('weread.lib.client')
    local Common=require('weread.ui.common')
    local Archive=require('weread.lib.source_archive')
    local Cache=require('weread.lib.native_direct_cache')
    local Content=require('weread.lib.content')
    local Identity=require('weread.lib.book_file_identity')
    local Dom=require('weread.lib.source_dom')
    local Crypto=require('weread.lib.crypto')
    local LocalExport=require('weread.lib.local_export')
    local tr=require('weread.lib.plugin_util').tr
    local function bytes(path)
        local file=assert(io.open(path,'rb'))
        local value=assert(file:read('*a'));assert(file:close())
        return value
    end
    local function write(path,value)
        local file=assert(io.open(path,'wb'))
        assert(file:write(value));assert(file:close())
    end
    local function replace(path)
        local original=path..'.before-offline-open'
        assert(os.rename(path,original));write(path,bytes(original))
        return function() assert(os.rename(original,path)) end
    end
    local function dismiss(base)
        while UI:getTopmostVisibleWidget() and UI:getTopmostVisibleWidget()~=base do
            UI:close(UI:getTopmostVisibleWidget())
        end
    end
    UI:close(view)
    local id='900085'
    local book={book_id=id,title='Readiness selection',author='Synthetic',bookVersion=2,chapters={
        {chapterUid='1',chapterIdx=1,title='First combined member'},
        {chapterUid='2',chapterIdx=2,title='Single member'},
        {chapterUid='3',chapterIdx=3,title='Third combined member'},
        {chapterUid='4',chapterIdx=4,title='Missing member'},
    }}
    for index=5,36 do
        book.chapters[index]={chapterUid=tostring(index),chapterIdx=index,title=('Missing fixture %02d'):format(index)}
    end
    local settings=host.settings
    local identities=Identity.capture(book)
    local combined=assert(Content.save_book_epub(settings,book,{book.chapters[1],book.chapters[3]},
        {['1']='<p>Combined first opening.</p>',['3']='<p>Combined third opening.</p>'},
        'offline-check-reader',{},nil,nil,identities))
    local single=assert(Content.save_chapter_epub(settings,book,book.chapters[2],'<p>Single opening.</p>',{},nil,identities))
    book.cached_full_book,book.cached_chapters=combined,{['2']=single}
    local books=settings:get('books',{})
    books[id]=book;settings:set('books',books)
    assert(host.library_db:putChapters(id,book.chapters))
    local sync=settings:get('sync')
    local prior_pull=sync.pull_on_open;sync.pull_on_open=true
    settings:set('sync',sync);settings:flush()
    local scope=assert(settings:get_auth_scope())
    local chapter=book.chapters[3]
    local xhtml='<p>Native third opening.</p>'
    local digest=Crypto.sha256_hex('readiness reader catalog')
    local native=assert(Cache.publish(settings,scope.vid,book,chapter,{
        book_id=id,chapter_uid=chapter.chapterUid,book_version=2,source_channel='eink',
        coordinate_source_authoritative=false,missing_images=0,xhtml=xhtml,assets={},css='',
        source_sha256=Crypto.sha256_hex(xhtml),catalog_sha256=digest,reading_catalog_sha256=digest,
    },function() return true end))

    -- Simulate an active network so only the check's local reader opener can
    -- suppress automatic pull, even when configured to pull on ordinary opens.
    local request,online,connected=Client.request,Common.isNetworkOnline,Common.isNetworkConnected
    Common.isNetworkOnline=function() return true end
    Common.isNetworkConnected=Common.isNetworkOnline
    local network_marker=evidence..'/offline-book-check-open-network'
    Client.request=function()
        write(network_marker,'unexpected request')
        error('offline readiness reader attempted network access')
    end
    local function check(native_mode)
        view=assert(host:showBookMenu(host.settings:get_book(id)))
        pump(function() return not host._book_detail_cache_status end)
        press(view,native_mode and 'Check offline E-Ink chapters' or 'Check offline chapters')
        pump(function() return not host._cached_chapter_open end)
        return assert(view._shelf_popup)
    end
    local menu=check(false)
    local items=menu.item_table
    for index=1,3 do
        assert(items[index].select_enabled and items[index].callback,
            'verified chapter is not actionable: '..items[index].text..' '..tostring(items[index].mandatory))
    end
    assert(items[4].mandatory==tr('No saved EPUB') and items[4].select_enabled==false and not items[4].callback)
    local function choose(popup,label)
        for _,row in ipairs(popup.buttons) do
            for _,button in ipairs(row) do
                if button.text==tr(label) then return button.callback() end
            end
        end
        error('missing report control '..label)
    end
    local function report_action(label)
        menu:onLeftButtonTap()
        return choose(assert(menu._shelf_popup,'offline report has no chapter filter controls'),label)
    end
    local function query(text)
        report_action('Find chapter')
        local input=assert(menu._shelf_popup)
        input:setInputText(text)
        input.enter_callback()
        pump(function() return not host._chapter_title_search end)
    end
    local function filter(status)
        report_action('Filter by status')
        return choose(assert(menu._shelf_popup),status)
    end
    menu:onGotoPage(2)
    local before_page=menu.page
    assert(before_page==2,'report fixture did not make a second page')
    local focus=menu:getFocusItem()
    local before_index=focus and focus.idx
    filter('No saved EPUB')
    assert(#menu.item_table==33 and menu.item_table[1].mandatory==tr('No saved EPUB')
        and menu.item_table[1].text:match('^4%. '),'missing chapter filter lost the correct original order')
    filter('Ready offline')
    assert(#menu.item_table==3 and menu.item_table[3].text:match('^3%. '),'readable chapter filter lost verified chapters')
    query('Single member')
    assert(#menu.item_table==1 and menu.item_table[1].mandatory==tr('Ready offline')
        and menu.item_table[1].text:match('^2%. '),'title and status did not combine')
    items[3].callback()
    assert(not host._cached_chapter_open and not Reader.instance,'an item from the previous report page was accepted')
    filter('All statuses')
    assert(#menu.item_table==1 and menu.item_table[1].text:match('^2%. '),'clearing status lost the title filter')
    report_action('Find chapter')
    choose(assert(menu._shelf_popup),'Clear')
    focus=menu:getFocusItem()
    assert(menu.page==before_page and (not before_index or focus and focus.idx==before_index),
        'clearing the report filters lost the original page or focus')
    menu:onGotoPage(1)
    items=menu.item_table
    local scan=Archive.epub_chapters_readable
    Archive.epub_chapters_readable=function(...)
        require('socket').sleep(1)
        return scan(...)
    end
    menu:onMenuSelect(items[2])
    local job=assert(host._cached_chapter_open)
    pump(function() return job.busy~=nil end)
    job.busy:onTapClose()
    assert(not Reader.instance and view._shelf_popup==menu and not host._cached_chapter_open,'cancelled choice lost the report')
    Archive.epub_chapters_readable=scan
    local restore=replace(single)
    menu:onMenuSelect(items[2])
    pump(function() return not host._cached_chapter_open end)
    assert(not Reader.instance and view._shelf_popup==menu,'replaced choice opened or discarded the report')
    restore();dismiss(menu)
    local real_close=host.closeWeReadUI
    function host:closeWeReadUI(...)
        real_close(self,...)
        restore=replace(combined)
    end
    menu:onMenuSelect(items[3])
    pump(function() return not host._cached_chapter_open end)
    host.closeWeReadUI=real_close
    assert(not Reader.instance,'same bytes on a new inode passed the dispatch guard')
    restore();dismiss(FM.instance)

    local function read_chapter(chosen,path,uid,standalone,native_mode,keep_open)
        local receipt=standalone and {kind='single',opf_hash=Crypto.sha256_hex(assert(Archive.read(path,
            {['OEBPS/content.opf']=1024*1024}))['OEBPS/content.opf'])} or nil
        local previous=Reader.instance
        menu:onMenuSelect(chosen)
        pump(function()
            local next_reader=Reader.instance
            return next_reader and next_reader~=previous and next_reader.document.file==path and not next_reader.postReaderReadyCallback
        end)
        local reader=Reader.instance
        local point=assert(Dom.chapter_start(reader.document,id,uid,receipt))
        assert(reader.document:isXPointerInCurrentPage(point),'reader did not land at the selected chapter opening')
        assert(LocalExport.in_local_resume(reader.weread),'the offline check started an ordinary syncing reader')
        if native_mode then
            local saved=assert(reader.weread._native_home_verified_open)
            assert(saved.entry.chapter_uid==uid,'native reader lost the verified chapter receipt')
        end
        dismiss(reader)
        if keep_open then host=reader.weread;return end
        reader:onClose(false);assert(not Reader.instance)
        if not FM.instance then FM:showFiles(assert(os.getenv('KO_HOME'))) end
        host=assert(FM.instance.weread)
    end
    menu=check(false)
    read_chapter(menu.item_table[3],combined,'3',false,false,true)
    menu=check(false)
    read_chapter(menu.item_table[1],combined,'1',false,false)
    menu=check(false)
    read_chapter(menu.item_table[2],single,'2',true,false)
    menu=check(true)
    assert(menu.item_table[2].select_enabled and menu.item_table[2].callback,'native verified chapter is not actionable')
    real_close=host.closeWeReadUI
    function host:closeWeReadUI(...)
        real_close(self,...)
        restore=replace(assert(native.path:match('^(.+)/'))..'/receipt.txt')
    end
    menu:onMenuSelect(menu.item_table[2])
    pump(function() return not host._cached_chapter_open end)
    host.closeWeReadUI=real_close
    assert(not Reader.instance,'replaced native download receipt passed the dispatch guard')
    restore();dismiss(FM.instance)
    menu=check(true)
    query('3')
    assert(#menu.item_table==2 and menu.item_table[2].mandatory==tr('Ready offline'),
        'the native report could not find a chapter by its known ID')
    filter('No saved E-Ink chapter')
    assert(#menu.item_table==2 and menu.item_table[2].text==tr('No matching chapters.')
        and menu.item_table[2].select_enabled==false,'the native report hid its partial coverage or showed a false match')
    filter('Ready offline')
    read_chapter(menu.item_table[2],native.path,'3',true,true)

    Client.request,Common.isNetworkOnline,Common.isNetworkConnected=request,online,connected
    sync=host.settings:get('sync');sync.pull_on_open=prior_pull
    host.settings:set('sync',sync);host.settings:flush()
    assert(not require('libs/libkoreader-lfs').attributes(network_marker),'offline readiness requested a network connection')
    print('PASS: verified report rows open exact combined, single and E-Ink chapters, while cancel and stale copies preserve reading state')
    return detail()
end
