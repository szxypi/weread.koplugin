-- Deferred quick-menu actions must not use an old book, account or catalog.
package.path='./?.lua;'..package.path
local callbacks,options
local searches=0
package.preload['weread.ui.end_of_book_dialog']=function() return {show=function(opts,value) options,callbacks=opts,value end} end
package.preload['weread.ui.book_search']=function() return {open=function() searches=searches+1 end} end
package.preload['ui/event']=function() return {new=function(_,name) return {name=name} end} end
package.preload['weread.lib.plugin_util']=function() return {tr=function(value) return value end} end
package.preload['weread.lib.protocol']=function()
    return {is_mp_book=function(id) return type(id)=='string' and id:sub(1,7)=='MP_WXS_' end}
end
local catalog={{chapterUid='1'},{chapterUid='2'},{chapterUid='3'}}
package.preload['weread.lib.content']=function() return {load_catalog_cache=function() return catalog end} end
local Navigation=require('weread.ui.reader_navigation')
local doc={file='/synthetic/2.epub'}
local epoch,account=1,'one'
local original={book_id='123',bookVersion=1,cache_dir='/cache/123',chapters=catalog,
    cached_chapters={['2']=doc.file}}
local fresh={book_id='123',bookVersion=1,cache_dir='/cache/123',cached_chapters={['2']=doc.file}}
local building_menu,lookups=false,0
local opened,listing,details,sync,notice
local network=true
local host={ui={document=doc},_reader_session_gen=7,settings={}}
function host.settings:get(key,default)
    assert(key~='books','reading navigation hydrated the whole library')
    if key=='auth_epoch' then return epoch end
    return default
end
function host.settings:get_book(id,legacy_numeric)
    assert(id=='123' and legacy_numeric,'reading navigation did not use the indexed book lookup')
    lookups=lookups+1
    return building_menu and original or fresh
end
function host.settings:get_auth_scope() return {account=account} end
function host.settings:auth_scope_matches(scope) return scope.account==account end
function host:ensureChaptersLoaded(book,read_only)
    assert(read_only==true,'opening the menu must not rewrite the catalog')
    return book.chapters
end
function host:getChapterInfoFromFile(book,file)
    for index,row in ipairs(book.chapters) do
        if book.cached_chapters[tostring(row.chapterUid)]==file then return index,row,false end
    end
end
function host:isNetworkLinkAvailable() return network end
function host:openChapter(book,chapter,_,opts) opened={book=book,chapter=chapter,options=opts} end
function host:showChapterList(book) listing=book end
local saved_picker
function host:showSavedChapters(id, detail, reader)
    assert(id=='123' and detail==nil and reader.is_current())
    saved_picker=reader
end
function host:showCurrentBookDetails() details=true end
function host:onWeReadSyncProgress() sync=true end
function host:showTransientInfo(value) notice=value end
for key,value in pairs(Navigation) do if host[key]==nil then host[key]=value end end
local function menu(at_end,open_downloads)
    building_menu=true
    assert(host:showEndOfBookDialog('123',at_end,open_downloads))
    building_menu=false
    return callbacks
end
local c=menu();c.on_next()
assert(opened and opened.book==fresh and opened.chapter==catalog[3] and opened.options.background
    and not opened.options.cached_only,
    'online next used a stale book, wrong chapter or restricted download')
do
    local eink,continued
    local previous=package.loaded['weread.ui.native_direct_reading']
    package.loaded['weread.ui.native_direct_reading']={start=function(owner,book,view,opts)
        assert(owner==host and book==fresh and view==host.ui and opts.reader_current())
        assert(opts.cached and opts.from_reader and opts.saved_chapter_uid=='3')
        eink=opts
        return true
    end}
    host.client={}
    function host:detectWeReadBook() return '123' end
    assert(opened.options.try_cached_alternative(function() continued=true end) and eink and not continued)
    eink.on_saved_unavailable()
    assert(continued and not opened.options.try_cached_alternative(function() error('duplicate cache probe') end))
    host.client=nil
    package.loaded['weread.ui.native_direct_reading']=previous
end
assert(opened.options.on_network_unavailable() and saved_picker.unavailable_chapter=='3'
    and saved_picker.current_chapter=='2','unavailable service did not offer saved chapters from the current page')
assert(opened.options.on_network_unavailable('rate_limited') and saved_picker.unavailable_chapter=='3'
    and saved_picker.current_chapter=='2' and saved_picker.subtitle=='WeRead is limiting requests. Please try again later.',
    'rate limiting did not show the saved picker with the right status')
saved_picker=nil
c.on_previous()
assert(options.show_previous_chapter and options.enable_previous_chapter and opened.chapter==catalog[1],
    'quick menu did not open the previous standalone chapter')
network=false
c=menu();c.on_next()
assert(opened.options.cached_only and opened.options.on_cache_miss())
assert(saved_picker and saved_picker.load_book()==fresh and saved_picker.unavailable_chapter=='3'
    and saved_picker.subtitle=='Chapter unavailable offline','offline cache miss did not offer the saved picker')
do
    local live=true
    function host:startReaderAdjacent(id,expected,direction,current,unavailable)
        assert(id=='123' and expected.current=='2' and direction==1 and current())
        unavailable('order_unavailable',function() return live end,'2')
        return true
    end
    saved_picker=nil;menu().on_next()
    assert(saved_picker and saved_picker.subtitle=='Chapter order is unavailable offline' and saved_picker.is_current()
        and saved_picker.current_chapter=='2','a missing offline order lost the current chapter or the saved picker')
    live=false;assert(not saved_picker.is_current(),'fallback accepted a stale viewport')
    host.startReaderAdjacent=Navigation.startReaderAdjacent
    live=true
    host:openReaderChapter(fresh,catalog[3],
        {cached_only=true,get_current_chapter=function() return '2' end,is_current=function() return live end})
    assert(opened.options.on_cache_invalid() and saved_picker.current_chapter=='2' and saved_picker.unavailable_chapter=='3')
    live=false;assert(not saved_picker.is_current(),'cache-miss picker accepted an old reading position')
end
network=true
do
    fresh.chapters=catalog
    local content=require('weread.lib.content')
    local load_catalog=content.load_catalog_cache
    content.load_catalog_cache=function() error('legacy inline chapters do not need an external catalog') end
    opened=nil
    local actions=menu();actions.on_next()
    assert(opened and opened.book==fresh and opened.chapter==catalog[3],'next lost a legacy inline chapter')
    content.load_catalog_cache=load_catalog
    fresh.chapters=nil
end
opened=nil;c=menu();catalog[3]={chapterUid='4'};c.on_next()
assert(not opened and notice:find('Chapter information changed',1,true),'changed catalog was used')
catalog[3]={chapterUid='3'};notice=nil
c=menu();fresh.bookVersion=2;c.on_next()
assert(not opened and notice,'changed book version was used');fresh.bookVersion=1;notice=nil
c=menu();original.bookVersion=2;fresh.bookVersion=2;c.on_next()
assert(not opened and notice,'mutating a captured book defeated the version snapshot')
original.bookVersion=1;fresh.bookVersion=1;notice=nil
c=menu();c.on_chapter_list();assert(listing==fresh,'chapter list did not use the latest book')
listing=nil;c=menu();fresh.cache_dir='/cache/other';c.on_chapter_list()
assert(not listing and notice,'chapter list accepted a different book cache');fresh.cache_dir='/cache/123'
c=menu();account='two';c.on_next();c.on_chapter_list();c.on_book_details();c.on_sync_progress();c.on_close_book()
assert(not opened and not listing and not details and not sync,'changed account accepted a deferred action')
account='one';c=menu();epoch=2;c.on_next();c.on_book_details();c.on_sync_progress();c.on_search_book()
assert(not opened and not details and not sync and searches==0,'changed authorization accepted a deferred action')
epoch=1;c=menu();host._reader_session_gen=8;c.on_next();assert(not opened,'new session accepted an old action')
host._reader_session_gen=7;c=menu();doc.file='/synthetic/other.epub';c.on_next();c.on_book_details();c.on_sync_progress()
assert(not opened and not details and not sync,'changed file accepted an old action')
doc.file='/synthetic/2.epub'
do
    original.chapters=nil
    local actions=menu()
    assert(options.chapter_list_downloaded and options.enable_chapter_list and not options.enable_next_chapter,
        'saved chapters needed the full catalog')
    actions.on_chapter_list()
    assert(saved_picker and saved_picker.load_book()==fresh and not listing,'quick menu did not use the saved picker')
    fresh.bookVersion=2
    assert(not saved_picker.load_book(),'saved picker accepted a changed book version')
    fresh.bookVersion=1
    epoch=2
    assert(not saved_picker.is_current() and not saved_picker.load_book(),'saved picker accepted a changed session')
    epoch=1
    saved_picker=nil
    menu(true,{})
    assert(saved_picker and saved_picker.load_book()==fresh,'automatic end-of-file fallback did not open the saved picker')
    original.cached_chapters={}
    saved_picker=nil
    menu(true,{})
    assert(not saved_picker and not options.enable_chapter_list,'no catalog or saved chapters enabled the picker')
    original.cached_chapters={['2']=doc.file}
    original.chapters=catalog
end
do
    local previous_info=host.getChapterInfoFromFile
    local page,target,events=5,8,{}
    function host.ui:getCurrentPage() return page end
    function host.ui:handleEvent(event) events[#events+1]=event.name end
    function doc:getPageCount() return 10 end
    function doc:getVisiblePageNumberCount() return 2 end
    host.ui.view={view_mode='page'}
    host.ui.rolling={}
    host.ui.toc={
        getPreviousChapter=function(_,current) if current>3 then return 3 end end,
        getNextChapter=function(_,current)
            assert(current==page+1,'next chapter query ignored the visible spread')
            if target>current then return target end
        end,
    }
    function host:getChapterInfoFromFile() return nil,nil,true,false end
    local actions=menu()
    assert(options.enable_previous_chapter and options.enable_next_chapter)
    actions.on_previous();actions.on_next()
    assert(events[1]=='GotoPrevChapter' and events[2]=='GotoNextChapter' and #events==2,
        'complete EPUB bypassed native chapter navigation')
    actions=menu();page=7;actions.on_previous();actions.on_next()
    assert(#events==2,'a stale quick action jumped after leaving its page')
    page=5;actions=menu();target=9;actions.on_next()
    assert(#events==2,'a changed native chapter target was used')
    actions=menu();host._weread_suspended=true;actions.on_previous();host._weread_suspended=false
    assert(#events==2,'a suspended reader accepted the deferred chapter action')
    host.progress_sync={generation=1,navigation_generation=0,chapter_navigation_generation=0}
    actions=menu();host.progress_sync.generation=2;actions.on_previous()
    assert(#events==2,'a quick action survived a suspend and resume on the same page')
    actions=menu();host.progress_sync.navigation_generation=1;actions.on_previous()
    assert(events[3]=='GotoPrevChapter' and #events==3,'losing Wi-Fi invalidated a local chapter action')
    actions=menu();host.progress_sync.navigation_generation=2;host.progress_sync.chapter_navigation_generation=1
    actions.on_previous()
    assert(#events==3,'a new navigation accepted the previous quick chapter action')
    host.progress_sync=nil
    local previous_catalog=original.chapters
    original.chapters=nil
    actions=menu();saved_picker=nil
    actions.on_chapter_list();assert(saved_picker and saved_picker.is_current())
    page=6;assert(not saved_picker.is_current(),'saved list survived a viewport change')
    saved_picker=nil;actions.on_chapter_list()
    assert(not saved_picker,'an old quick menu could still open the saved list')
    actions=menu();host._weread_suspended=true;actions.on_chapter_list();host._weread_suspended=false
    assert(not saved_picker,'a suspended reader opened the saved list')
    original.chapters=previous_catalog
    page=1;menu();assert(not options.enable_previous_chapter)
    page=10;menu();assert(not options.enable_next_chapter)
    function host:getChapterInfoFromFile() return nil,nil,true,true end
    page=5;menu();assert(not options.enable_next_chapter and not options.enable_previous_chapter,
        'partial book reused unrelated chapter targets from the native table of contents')
    host.getChapterInfoFromFile=previous_info
    host.ui.getCurrentPage,host.ui.handleEvent,host.ui.view,host.ui.rolling,host.ui.toc=nil,nil,nil,nil,nil
    doc.getPageCount,doc.getVisiblePageNumberCount=nil,nil
end
local home_opens,browser_opens,reader_closes,after_scope=0,0,0,'one'
local fm={showFiles=function(self)
    self.instance={weread={settings={auth_scope_matches=function(_,scope) return scope.account==after_scope end},
        library_db={accountKey=function() return after_scope end},launch=function() home_opens=home_opens+1 end}}
end}
package.loaded['apps/filemanager/filemanager']=fm
host.library_db={accountKey=function() return account end}
host.ui.onClose=function(reader,refresh)
    assert((refresh==false)==options.close_to_home)
    reader_closes=reader_closes+1;reader.document=nil
end
host.ui.showFileManager=function(_,path)
    assert(path==doc.file);browser_opens=browser_opens+1
end
c=menu();assert(options.close_to_home);c.on_close_book()
assert(home_opens==1 and reader_closes==1 and browser_opens==0,'WeRead book closed to the file browser')
host.ui.document=doc;fm.instance=nil;after_scope='two';c=menu();c.on_close_book()
assert(home_opens==1 and reader_closes==2,'a different account opened the old book home')
do
    local native_opens=0
    local toc={onShowToc=function(self)
        assert(self==host.ui.toc)
        native_opens=native_opens+1
    end}
    host.ui.document,host.ui.toc=doc,toc
    doc.file='/synthetic/Local.EPUB'
    network=false
    assert(host:showEndOfBookDialog(nil) and options.enable_chapter_list and not options.chapter_list_downloaded)
    local open_toc=callbacks.on_chapter_list
    open_toc()
    assert(native_opens==1,'offline local EPUB did not open the native table of contents')
    host._weread_suspended=true;open_toc();host._weread_suspended=false
    host._reader_session_gen=8;open_toc();host._reader_session_gen=7
    host.ui.document=nil;open_toc();host.ui.document=doc
    doc.file='/synthetic/Other.epub';open_toc();doc.file='/synthetic/Local.EPUB'
    host.ui.toc={};open_toc()
    assert(native_opens==1,'a deferred table of contents action survived a reader change')
    assert(host:showEndOfBookDialog(nil) and not options.enable_chapter_list,'missing native support enabled the directory')
    host.ui.toc=toc;doc.file='/synthetic/Local.pdf'
    assert(host:showEndOfBookDialog(nil) and not options.enable_chapter_list,'non-EPUB document enabled the new action')
    doc.file='/synthetic/2.epub'
    c=menu();c.on_chapter_list()
    assert(listing==fresh and native_opens==1,'WeRead book bypassed its catalog')
    host.ui.toc=nil
end
do
    local original_path=doc.file
    local page,total,spread=1,12,1
    local ticks,events={1,5,9},{}
    local toc={onShowToc=function() end}
    function toc:getPreviousChapter(current)
        for index=#ticks,1,-1 do if ticks[index]<current then return ticks[index] end end
    end
    function toc:getNextChapter(current)
        for _,tick in ipairs(ticks) do if tick>current then return tick end end
    end
    function toc:getTocTicksFlattened(for_navigation) assert(for_navigation);return ticks end
    function doc:getPageCount() return total end
    function doc:getVisiblePageNumberCount() return spread end
    function host.ui:getCurrentPage() return page end
    function host.ui:handleEvent(event) events[#events+1]=event.name end
    host.ui.toc,host.ui.view,host.ui.rolling=toc,{view_mode='page'},{}
    doc.file='/synthetic/native-reader-v1/book.EPUB'
    host.settings.data_dir='/synthetic'
    assert(host:showEndOfBookDialog(nil) and not options.show_previous_chapter and not options.enable_next_chapter,
        'opening an ordinary EPUB enabled the standalone shortcuts')
    host._device_epub_document=doc
    function host:detectWeReadBook() return nil end
    local function quick() assert(host:onShowWeReadQuickMenu());return callbacks end
    local bound_lookups=lookups
    local actions=quick()
    assert(options.show_previous_chapter and not options.enable_previous_chapter and options.enable_next_chapter)
    actions.on_previous();actions.on_next()
    page=9;actions=quick()
    assert(options.enable_previous_chapter and not options.enable_next_chapter)
    actions.on_next();actions.on_previous()
    assert(events[1]=='GotoNextChapter' and events[2]=='GotoPrevChapter' and #events==2)

    page=4;spread=2;ticks={1,5}
    actions=quick();assert(not options.enable_next_chapter,'chapter already visible on facing page');actions.on_next()
    ticks={1,5,9};actions=quick();ticks[3]=10;actions.on_next()
    actions=quick();total=11;actions.on_next();total=12
    actions=quick();page=3;actions.on_previous();page=4
    actions=quick();host.ui.toc={};actions.on_next();host.ui.toc=toc
    actions=quick();host._device_epub_document=nil;actions.on_previous();host._device_epub_document=doc
    actions=quick();host._weread_suspended=true;actions.on_next();host._weread_suspended=false
    assert(#events==2,'a stale device EPUB shortcut sent a navigation event')
    ticks={};actions=quick()
    assert(not options.enable_previous_chapter and not options.enable_next_chapter)
    actions.on_previous();actions.on_next()
    ticks={1,5,9};page=1;spread=1
    function doc:hasHiddenFlows() return true end
    function doc:getPageFlow(tick) return tick==5 and 1 or 0 end
    actions=quick();ticks[3]=11;actions.on_next()
    assert(#events==2,'a skipped nonlinear chapter hid a change to the actual target')
    actions=quick();actions.on_next()
    ticks={1,5};actions=quick();assert(not options.enable_next_chapter);actions.on_next()
    assert(#events==3 and events[3]=='GotoNextChapter' and lookups==bound_lookups)
    doc.file,doc.getPageCount,doc.getVisiblePageNumberCount,doc.hasHiddenFlows,doc.getPageFlow=original_path,nil,nil,nil,nil
    host.ui.toc,host.ui.view,host.ui.rolling,host.ui.getCurrentPage,host.ui.handleEvent=nil,nil,nil,nil,nil
    host.settings.data_dir,host._device_epub_document,host.detectWeReadBook=nil,nil,nil
end
local earlier_lookups=lookups
host.ui.document=doc;assert(host:showEndOfBookDialog(nil));assert(not options.close_to_home);callbacks.on_close_book()
assert(lookups==earlier_lookups,'ordinary local document looked up a WeRead book')
assert(browser_opens==1 and reader_closes==3,'ordinary book did not keep KOReader close behavior')
do
    local id='MP_WXS_990081'
    local picker_opens=0
    package.loaded['weread.ui.mp_reader_saved']={open=function(owner,book_id)
        assert(owner==host and book_id==id)
        picker_opens=picker_opens+1
    end}
    function host.settings:get_book(book_id) assert(book_id==id);return {book_id=id} end
    host.ui.document=doc;doc.file='/synthetic/article.html'
    host.discovery_epoch=1
    assert(host:showEndOfBookDialog(id) and options.is_mp_article and options.enable_chapter_list
        and not options.show_next_chapter and not options.show_previous_chapter,'MP quick menu lost its offline chooser')
    local choose=callbacks.on_chapter_list
    host._weread_suspended=true;choose();host._weread_suspended=false
    account='two';choose();account='one'
    assert(picker_opens==0,'inactive reader or different account opened the saved articles')
    choose()
    host.discovery_epoch=2;choose()
    assert(picker_opens==1,'the saved articles action ignored its quick-menu lifetime')
end
print('reader_quick_navigation_spec: fresh chapters and deferred session guards passed')
