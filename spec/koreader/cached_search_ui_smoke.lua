-- Offline search and cross-chapter navigation in a real synthetic reader.
require('setupkoenv')
io.stdout:setvbuf('no')
local home,evidence=assert(os.getenv('KO_HOME')),assert(os.getenv('WEREAD_EVIDENCE'))
local signed_out=os.getenv('WEREAD_TEST_CACHED_SIGNED_OUT')=='1'
local test_return=os.getenv('WEREAD_TEST_CACHED_RETURN')=='1'
local no_catalog=os.getenv('WEREAD_TEST_CACHED_NO_CATALOG')=='1'
local newer_catalog=os.getenv('WEREAD_TEST_CACHED_NEWER_CATALOG')=='1'
local full=os.getenv('WEREAD_TEST_CACHED_FULL')=='1'
local alternate_full=os.getenv('WEREAD_TEST_CACHED_ALTERNATE_FULL')=='1'
local incomplete=os.getenv('WEREAD_TEST_CACHED_INCOMPLETE')=='1'
local damage=os.getenv('WEREAD_TEST_CACHED_DAMAGED') or ''
local damaged=damage~=''
local legacy_copies=os.getenv('WEREAD_TEST_CACHED_LEGACY_COPIES')=='1'
local dual=os.getenv('WEREAD_TEST_CACHED_DUAL')=='1'
local ignore_case=os.getenv('WEREAD_TEST_CACHED_IGNORE_CASE')=='1'
local unicode_case=os.getenv('WEREAD_TEST_CACHED_UNICODE_CASE')=='1'
local txt_source=os.getenv('WEREAD_TEST_CACHED_TXT_SOURCE')=='1'
local canonical_case=os.getenv('WEREAD_TEST_CACHED_CANONICAL_CASE') or ''
assert(canonical_case=='' or unicode_case and (canonical_case=='source' or canonical_case=='query'))
local accented=canonical_case=='source' and ('E'..string.char(204,129)..'clair') or 'Éclair'
assert(not txt_source or unicode_case)
assert(not unicode_case or ignore_case)
local restore_catalog=os.getenv('WEREAD_TEST_CACHED_RESTORE_CATALOG')=='1'
local restore_matches_per_chapter=restore_catalog and 17
local limit_test=os.getenv('WEREAD_TEST_CACHED_LIMIT')=='1'
local large_uid=os.getenv('WEREAD_TEST_CACHED_LARGE_UID')=='1'
local long_full=tonumber(os.getenv('WEREAD_TEST_CACHED_LONG_FULL'))
local sparse_full=tonumber(os.getenv('WEREAD_TEST_CACHED_SPARSE_FULL'))
local archive_budget=os.getenv('WEREAD_TEST_CACHED_ARCHIVE_BUDGET')=='1'
local dense_chapters=os.getenv('WEREAD_TEST_CACHED_DENSE_CHAPTER')=='1' and 64 or nil
local long_catalog=long_full or sparse_full or dense_chapters or tonumber(os.getenv('WEREAD_TEST_SEARCH_LONG_CATALOG'))
local second_uid=long_catalog and tostring(long_catalog) or large_uid and '9007199254740993' or '2'
local target_uid=incomplete and '1' or second_uid
local imported=os.getenv('WEREAD_TEST_SEARCH_CB')=='1'
local book_id=imported and 'CB_SyntheticCached' or '900001'
G_defaults=require('luadefaults'):open()
G_reader_settings=require('luasettings'):open(home..'/settings.reader.lua')
G_reader_settings:saveSetting('language','zh_CN')
G_reader_settings:saveSetting('extra_plugin_paths',{home..'/plugins'})
require('gettext').changeLang('zh_CN')
local Device=require('device');require('document/canvascontext'):init(Device)
local Loader=require('pluginloader')
Loader.enabled_plugins,Loader.disabled_plugins,Loader.loaded_plugins={},{},{}
for _i,entry in ipairs(Loader:_discover()) do if entry.name=='weread' then Loader:_load{entry} end end
assert(#Loader.enabled_plugins==1)
package.path=home..'/plugins/weread.koplugin/?.lua;'..package.path
local Content=require('weread.lib.content')
local Source=require('weread.lib.position_source')
local Identity=require('weread.lib.book_file_identity')
local Settings=require('weread.lib.settings')
local settings=Settings:new()
assert(settings.mock_endpoint and settings.data_dir:match('/weread%-mock$'))
local function load_legacy_chapter_map(path,previous)
    local damaged_path=path..'.damaged.epub'
    local load=Settings.get_book
    function Settings:get_book(id,...)
        local record,reason=load(self,id,...)
        if record and tostring(id)==book_id then
            -- JSON normalizes object keys. Simulate the mixed legacy map at
            -- the settings boundary, including in a fresh reader process.
            record.cached_chapters={['1']=previous,[second_uid]=damaged_path,
                [tonumber(second_uid)]=path,['3']='/invalid\ncache.epub'}
        end
        return record,reason
    end
    return damaged_path
end
if signed_out then
    -- Mock settings inject a synthetic login on each construction. Preserve
    -- the explicit logout across reader and process reopening without changing
    -- the auth epoch when another settings instance is created.
    local function clear_mock_login(instance)
        instance.store:saveSetting('api_key','')
        instance.store:saveSetting('cookies',{})
        instance.store:saveSetting('account',{})
        instance.store:flush()
    end
    if os.getenv('WEREAD_TEST_CACHED_REOPEN')=='1' or os.getenv('WEREAD_TEST_CACHED_STALE')=='1' then
        clear_mock_login(settings)
    else
        settings:reset_account()
    end
    local original_new=Settings.new
    function Settings:new(...)
        local instance=original_new(self,...)
        clear_mock_login(instance)
        return instance
    end
end
if os.getenv('WEREAD_TEST_CACHED_REOPEN')=='1' or os.getenv('WEREAD_TEST_CACHED_STALE')=='1' then
    local stale=os.getenv('WEREAD_TEST_CACHED_STALE')=='1'
    local persisted=assert(settings:get_book(book_id))
    local path=assert(alternate_full and persisted.cached_file
        or full and persisted.cached_full_book or persisted.cached_chapters[second_uid])
    if legacy_copies then load_legacy_chapter_map(path,persisted.cached_chapters['1']) end
    if stale then
        assert(persisted.unindexed_resume.raw_sha256~=string.rep('f',64))
        persisted.unindexed_resume.raw_sha256=string.rep('f',64)
        assert(settings:patch_reading_state(book_id,{unindexed_resume=persisted.unindexed_resume}))
    end
    local input=assert(io.open(evidence..'/cached-synthetic-xpointer.txt','rb'))
    local xpointer=input:read('*a');input:close();assert(#xpointer>0 and #xpointer<4096)
    local Client=require('weread.lib.client')
    local ffi=require('ffi')
    pcall(ffi.cdef,'void *mmap(void *, unsigned long, int, int, int, long);')
    local memory=ffi.C.mmap(nil,4096,3,0x21,-1,0);assert(memory~=ffi.cast('void *',-1))
    local requests=ffi.cast('int *',memory);requests[0]=0
    function Client:request() requests[0]=requests[0]+1;error('offline reopen attempted a network request') end
    require('ui/network/manager').isConnected=function() return false end
    local UI=require('ui/uimanager');UI:setRunForeverMode();UI:setInputTimeout(0)
    local socket=require('socket');local FM=require('apps/filemanager/filemanager')
    FM:showFiles(home);UI:shiftScheduledTasksBy(-1e9);UI:handleInput()
    local host=assert(FM.instance.weread)
    local view=legacy_copies and assert(host:showBookMenu(persisted)) or nil
    local function start_reading()
        assert(host:startBookReading(assert(host.settings:get_book(book_id)),view))
    end
    local foreground=tonumber(ffi.C.getpid())
    local full_path,load_catalog,load_rows=host.getFullBookCachePath,Content.load_catalog_cache,host.library_db.getChapters
    local function guard_lookup()
        assert(not host._unindexed_resume_job or tonumber(ffi.C.getpid())~=foreground,
            'catalog-free resume repeated a full cache read on the interface')
    end
    host.getFullBookCachePath=function(...) guard_lookup();return full_path(...) end
    Content.load_catalog_cache=function(...) guard_lookup();return load_catalog(...) end
    host.library_db.getChapters=function(...) guard_lookup();return load_rows(...) end
    local Reader=require('apps/reader/readerui')
    if not stale then
        local Cache=require('weread.lib.cached_book_search')
        local lfs=require('libs/libkoreader-lfs')
        local scan,pid=Cache.snapshot,tonumber(ffi.C.getpid())
        local reached,release=home..'/resume-verified',home..'/resume-release'
        local function touch(name) assert(assert(io.open(name,'wb')):close()) end
        local function wait(test)
            local limit=socket.gettime()+15
            while not test() do
                UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
                assert(socket.gettime()<limit,'catalog-free reopen verification timed out')
            end
        end
        Cache.snapshot=function(filename,...)
            local value=scan(filename,...)
            if filename==path then
                assert(tonumber(ffi.C.getpid())~=pid,'source verification blocked the interface')
                touch(reached)
                local limit=socket.gettime()+12
                while not lfs.attributes(release) do
                    assert(socket.gettime()<limit);socket.sleep(.01)
                end
            end
            return value
        end
        local notice
        local show=host.showInfo
        host.showInfo=function(_,message) notice=message end
        start_reading()
        wait(function() return lfs.attributes(reached)~=nil end)
        host:onSuspend()
        assert(host._weread_suspended and not host._unindexed_resume_job and not host.busy_message and not Reader.instance)
        host:onResume()
        assert(os.remove(reached))
        start_reading()
        wait(function() return lfs.attributes(reached)~=nil end)
        local original=path..'.original'
        assert(os.rename(path,original))
        local original_file=assert(io.open(original,'rb'))
        local replacement=assert(io.open(path,'wb'))
        assert(replacement:write(assert(original_file:read('*a'))))
        assert(replacement:close());assert(original_file:close())
        touch(release)
        wait(function() return not host._unindexed_resume_job end)
        assert(not Reader.instance and notice==require('weread.lib.plugin_util').tr('Reading position or cache changed. Please try again.'),
            'catalog-free resume opened a replacement file after verification')
        assert(os.rename(original,path))
        Cache.snapshot=scan

        -- The worker has finished by the time this final close runs. Even an
        -- identical replacement must not be sent to the native renderer.
        local closed=host.closeWeReadUI
        local replaced=false
        notice=nil
        function host:closeWeReadUI()
            closed(self)
            if replaced then return end
            replaced=true
            assert(os.rename(path,original))
            local source=assert(io.open(original,'rb'))
            local output=assert(io.open(path,'wb'))
            assert(output:write(assert(source:read('*a'))));assert(output:close());assert(source:close())
        end
        start_reading()
        wait(function() return replaced and (Reader.instance or notice) end)
        host.closeWeReadUI=closed
        assert(not Reader.instance and notice==require('weread.lib.plugin_util').tr('Reading position or cache changed. Please try again.'),
            'catalog-free resume dispatched a replacement when closing the menu')
        assert(os.rename(original,path))
        local unchanged=assert(host.settings:get_book(book_id))
        assert(unchanged.pending_upload_position.chapter_uid=='1' and unchanged.pending_upload_reason=='synthetic_pending'
            and unchanged.unindexed_resume.file_id==persisted.unindexed_resume.file_id,
            'a rejected open changed the saved position or pending progress')
        host.showInfo=show
    end
    start_reading()
    local deadline=socket.gettime()+45
    if stale then
        local label=require('weread.lib.i18n').tr('Could not verify the saved chapter. Open a cached copy instead?')
        local function confirmation()
            while true do
                UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
                assert(socket.gettime()<deadline,'stale chapter confirmation timed out')
                local dialog=UI:getTopmostVisibleWidget()
                if dialog and dialog.text==label then return dialog end
            end
        end
        local dialog=confirmation();assert(not Reader.instance);dialog.cancel_callback()
        assert(not Reader.instance and not host._unindexed_resume_job)
        start_reading()
        dialog=confirmation();assert(not Reader.instance);dialog.ok_callback()
        local previous=assert(full and persisted.cached_full_book or persisted.cached_chapters['1'])
        while not (Reader.instance and Reader.instance.document and Reader.instance.document.file==previous) do
            UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01);assert(socket.gettime()<deadline,'fallback timed out')
        end
        if signed_out then assert(not Reader.instance.weread.settings:get_auth_scope()
            and not Reader.instance.weread.library_db:accountKey(), 'fallback reader was not signed out') end
        local saved=assert(Reader.instance.weread.settings:get_book(book_id))
        assert(saved.pending_upload_position.chapter_uid=='1' and saved.pending_upload_reason=='synthetic_pending')
        local active_reader=Reader.instance
        local plugin=active_reader.weread
        assert(not plugin.library_db:getChapters(book_id))
        local catalog_path=assert(Content.catalog_cache_path(plugin.settings,saved))
        if full then
            local broken=assert(io.open(catalog_path,'wb'))
            assert(broken:write('{broken catalog'));assert(broken:close())
            -- The fallback can reopen on chapter two's own saved page. Start
            -- in chapter one so this selection actually tests a chapter jump.
            local proof=assert(require('weread.lib.chapter_cache_claim').combined(saved,path))
            local first=assert(require('weread.lib.source_dom').chapter_start(active_reader.document,book_id,'1',proof))
            active_reader.rolling:onGotoXPointer(first)
            assert(active_reader.document:isXPointerInCurrentPage(first),'combined fallback did not reach chapter one')
        end
        assert(not Content.load_catalog_cache(plugin.client,plugin.settings,saved))
        assert(plugin:onShowWeReadQuickMenu())
        deadline=socket.gettime()+45
        while plugin._cached_chapter_open do
            UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01);assert(socket.gettime()<deadline,'quick menu timed out')
        end
        local quick=assert(UI:getTopmostVisibleWidget())
        local chapter_button=assert(quick:getButtonById('chapter_list'))
        assert(chapter_button.enabled~=false)
        chapter_button.callback()
        deadline=socket.gettime()+45
        while not plugin._saved_chapter_menu do
            UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01);assert(socket.gettime()<deadline,'saved chapter list timed out')
        end
        local picker=plugin._saved_chapter_menu
        local selected
        for _,item in ipairs(picker.item_table) do if item.chapter_id==second_uid then selected=item end end
        assert(#picker.item_table==(dense_chapters or 2) and selected and selected.chapter.title=='合成第二章',
            ('saved chapter picker lost the archived title (%d rows, chapter title %s)')
                :format(#picker.item_table,tostring(selected and selected.chapter.title)))
        local target_path=path
        local target
        if full then
            local proof=assert(require('weread.lib.chapter_cache_claim').combined(saved,target_path))
            target=assert(require('weread.lib.source_dom').chapter_start(active_reader.document,book_id,second_uid,proof))
        end
        picker:onMenuSelect(selected)
        deadline=socket.gettime()+45
        while not (Reader.instance and Reader.instance.document and Reader.instance.document.file==target_path
            and (not target or Reader.instance.document:isXPointerInCurrentPage(target))) do
            UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01);assert(socket.gettime()<deadline,'saved chapter picker timed out')
        end
        saved=assert(Reader.instance.weread.settings:get_book(book_id))
        assert(saved.pending_upload_position.chapter_uid=='1' and saved.pending_upload_reason=='synthetic_pending')
        assert(requests[0]==0,'offline fallback attempted a network request')
        print('\nWEREAD_CACHED_SEARCH_STALE='..require('json').encode({result='PASS',cancel_preserved=true,explicit_fallback=true,saved_picker=true}))
        os.exit(0)
    end
    while not (Reader.instance and Reader.instance.document and Reader.instance.document.file==path
        and Reader.instance.weread and Reader.instance.weread.progress_sync.file_resume) do
        UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01);assert(socket.gettime()<deadline,'bookshelf reopen timed out')
    end
    local reader=Reader.instance
    assert(not reader.weread:isNetworkConnected())
    if signed_out then assert(not reader.weread.settings:get_auth_scope()
        and not reader.weread.library_db:accountKey(), 'new-process reader was not signed out') end
    assert(reader.document:isXPointerInCurrentPage(xpointer),'reopened chapter lost its saved page')
    assert(reader.weread.progress_sync.file_resume.local_only and not reader.weread.progress_sync.verified)
    local saved=assert(reader.weread.settings:get_book(book_id))
    assert(saved.pending_upload_position.chapter_uid=='1' and saved.pending_upload_position.chapter_offset==19
        and saved.pending_upload_reason=='synthetic_pending' and saved.last_local_position.chapter_uid=='1')
    assert(saved.unindexed_resume.chapter_uid==target_uid)
    assert(reader.weread.progress_sync:sync_now()==false)
    if not signed_out and os.getenv('WEREAD_TEST_CACHED_REFINE')=='1' then
        local probe=dofile(assert(arg[0]:match('^(.*)/[^/]+$'))..'/downloaded_query_history_reopen.lua')
        probe(reader,book_id,function(test)
            local until_time=socket.gettime()+45
            while not test() do
                UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01);assert(socket.gettime()<until_time,'history replay timed out')
            end
        end)
        assert(reader.document:isXPointerInCurrentPage(xpointer))
    end
    reader.weread:onFlushSettings();reader:onClose(false)
    saved=assert(settings:get_book(book_id))
    assert(saved.pending_upload_position.chapter_uid=='1' and saved.pending_upload_reason=='synthetic_pending')
    assert(requests[0]==0,'offline reopen attempted a network request')
    print('\nWEREAD_CACHED_SEARCH_REOPEN='..require('json').encode({result='PASS',file_position=true,
        pending_preserved=true,legacy_copy=legacy_copies}))
    os.exit(0)
end
if not signed_out then
    settings:update_auth({account={user_vid='900000',name='Synthetic'},
        cookies={wr_vid='900000',wr_skey='synthetic-search-session'}},{replace_cookies=true})
end
local chapters={{chapterUid='1',chapterIdx=1,title='合成第一章',wordCount=1000},
    {chapterUid=second_uid,chapterIdx=long_catalog or 2,title='合成第二章',wordCount=1000},
    {chapterUid='3',chapterIdx=3,title='未下载章节',wordCount=1000}}
local book={book_id=book_id,bookId=book_id,bookVersion=7,title='合成本地搜索',chapters=chapters,cached_chapters={}}
local bodies,sources={},{}
for i=1,2 do
    local chapter=chapters[i];local uid=chapter.chapterUid
    local text='chapter '..uid..' '..string.rep('ordinary synthetic text ',80)
        ..(unicode_case and ('Straße '..accented..' Σίσυφος') or 'amberneedle')
        ..(restore_matches_per_chapter and string.rep(' amberneedle',restore_matches_per_chapter-1) or '')
        ..(limit_test and ' amberneedle amberneedle' or '')
        ..(limit_test and i==1 and ' quartzneedle quartzneedle' or '')
        ..(limit_test and i==2 and ' cobaltneedle cobaltneedle cobaltneedle' or '')
        ..(canonical_case~='' and (' S'..string.char(204,135,204,163)..' canonical') or '')..' distinct ending '..uid
    if dense_chapters and i==1 then
        local samples={text}
        for index=1,90 do samples[index+1]=(' Passage %03d amberneedle Section %03d.'):format(index,index) end
        text=table.concat(samples)
    end
    local raw=txt_source and ('chapter '..uid..'\n\n    '..text) or '<html><body><p>'..text..'</p></body></html>'
    bodies[uid]=txt_source and Content.txt_to_xhtml(raw) or raw
    sources[uid]=assert(Source.capture(book,chapter,raw,txt_source and 'web_txt' or 'web_xhtml'))
    book.cached_chapters[uid]=assert(Content.save_book_epub(settings,book,{chapter},bodies,'cached-search-'..uid,{},nil,nil,Identity.capture(book),sources))
end
if long_catalog then
    local last=chapters[2]
    -- The separate-download fixture exceeds the single worker message limit.
    local long_title=(long_full or sparse_full) and '' or string.rep('长目录标题',36)
    for i=2,long_catalog-1 do
        local uid=tostring(i)
        local chapter={chapterUid=uid,chapterIdx=i,title='合成章节 '..i..long_title,wordCount=1000}
        chapters[i]=chapter
        if long_full or dense_chapters then
            local text=archive_budget and (' Ordinary synthetic text. '):rep(2400)
                or dense_chapters and (' Ordinary synthetic text. '):rep(270) or ''
            local raw='<html><body><p>Ordinary synthetic chapter '..uid..text..'</p></body></html>'
            bodies[uid]=raw;sources[uid]=assert(Source.capture(book,chapter,raw,'web_xhtml'))
        end
    end
    chapters[long_catalog]=last
end
if unicode_case then
    local Search=require('weread.lib.cached_book_search')
    local Target=require('weread.lib.cached_search_target')
    local cases={{'éCLAIR',accented},{'ΣΊΣΥΦΟΣ','Σίσυφος'}}
    if canonical_case~='' then cases[#cases+1]={'s'..string.char(204,163,204,135),'S'..string.char(204,135,204,163)} end
    for _,test in ipairs(cases) do
        local found=Search.scan({book=book_id,chapter='1',paths={book.cached_chapters['1']},
            keyword=test[1],from=1,ignore_ascii_case=true})
        assert(found and #found.hits==1 and found.hits[1].context:find(test[2],1,true))
        local row=assert(Target.row(book_id,test[1],found.hits[1]))
        assert(Target.bind_file(book.cached_chapters['1'],book_id,row,17).position)
    end
end
book.cached_file=book.cached_chapters['1']
if full then
    local full_sources=incomplete and {['1']=sources['1']} or sources
    local full_chapters=(long_full or dense_chapters) and chapters or {chapters[1],chapters[2]}
    if sparse_full then full_chapters={chapters[1]} end
    if damaged or alternate_full then
        local middle=chapters[3]
        local uid=middle.chapterUid
        local raw='<html><body><p>Searchable amberneedle in the damaged synthetic chapter</p></body></html>'
        bodies[uid]=raw
        sources[uid]=assert(Source.capture(book,middle,raw,'web_xhtml'))
        full_chapters=alternate_full and {chapters[1],middle} or {chapters[1],middle,chapters[2]}
    end
    if alternate_full then
        local extra={chapterUid='4',chapterIdx=4,title='备用副本章节',wordCount=1000}
        local raw='<html><body><p>Only the alternate EPUB contains this amberneedle.</p></body></html>'
        chapters[4]=extra;bodies['4']=raw
        sources['4']=assert(Source.capture(book,extra,raw,'web_xhtml'))
    end
    book.cached_full_book=assert(Content.save_book_epub(settings,book,full_chapters,bodies,
        'cached-search-full',{},nil,nil,Identity.capture(book),full_sources))
    if damaged or alternate_full then
        local fixture=assert(debug.getinfo(1,'S').source:match('^@(.*/)'))..'epub_member_damage.lua'
        local path=book.cached_full_book
        local broken=path:gsub('%.epub$','-damaged.epub')
        assert(broken~=path)
        local member=damage=='metadata' and Source.meta_path(chapters[3].chapterUid) or 'OEBPS/text/chapter-002.xhtml'
        dofile(fixture)(path,broken,member,false)
        book.cached_full_book=broken
    end
    book.cached_file=alternate_full and assert(Content.save_book_epub(settings,book,{chapters[3],chapters[2],chapters[4]},bodies,
        'cached-search-alternate-full',{},nil,nil,Identity.capture(book),sources)) or book.cached_full_book
    if sparse_full then
        book.cached_file=assert(Content.save_book_epub(settings,book,{chapters[sparse_full]},bodies,
            'cached-search-sparse-alternate',{},nil,nil,Identity.capture(book),sources))
    end
    if not dual then book.cached_chapters={} end
end
if newer_catalog then
    chapters={chapters[1]}
    book.chapters=chapters
    book.bookVersion=8
end
if no_catalog or newer_catalog then
    if no_catalog then book.chapters=nil end
    book.last_local_position={book_id=book_id,chapter_uid='1',chapter_offset=19,percent=12}
    book.pending_upload_position={book_id=book_id,chapter_uid='1',chapter_offset=19,percent=12}
    book.pending_upload_reason='synthetic_pending'
    if not signed_out then
        book.pending_upload_account=require('weread.lib.crypto').sha256_hex('weread-library:900000'):sub(1,20)
    end
end
settings:set('books',{[book_id]=book});settings:set('sync',{pull_on_open=false,upload_on_close=false})
local cache=settings:get('cache',{});cache.auto_prefetch_next_chapter=false;settings:set('cache',cache)
local report=settings:get('read_report',{});report.enabled=false;settings:set('read_report',report);settings:flush()
if not no_catalog then assert(Content.save_catalog_cache(require('weread.lib.client'):new(settings),settings,book,chapters)) end
local damaged_preferred
if legacy_copies then
    local valid=assert(book.cached_chapters[second_uid])
    local snapshot=assert(require('weread.lib.cached_book_search').snapshot(valid,book_id,second_uid))
    damaged_preferred=load_legacy_chapter_map(valid,book.cached_chapters['1'])
    local fixture=assert(debug.getinfo(1,'S').source:match('^@(.*/)'))..'epub_member_damage.lua'
    dofile(fixture)(valid,damaged_preferred,snapshot.record.render_path,false)
end
if long_full then
    for uid in pairs(bodies) do bodies[uid],sources[uid]=nil,nil end
    chapters=nil
    collectgarbage()
end
local Client=require('weread.lib.client')
local ffi=require('ffi')
pcall(ffi.cdef,'void *mmap(void *, unsigned long, int, int, int, long);')
local memory=ffi.C.mmap(nil,4096,3,0x21,-1,0);assert(memory~=ffi.cast('void *',-1))
local requests=ffi.cast('int *',memory);requests[0]=0
if long_full or damaged or alternate_full then
    requests[1]=0
    local Archive=require('weread.lib.source_archive')
    local read_batch=Archive.read_batch
    function Archive.read_batch(file,...)
        requests[1]=requests[1]+1
        if alternate_full and file==book.cached_file then requests[5]=requests[5]+1 end
        local members=read_batch(file,...)
        if not members then requests[4]=requests[4]+1 end
        return members
    end
end
local request=Client.request
function Client:request(options)
    requests[0]=requests[0]+1
    if restore_catalog then
        local Protocol=require('weread.lib.protocol')
        if options.method=='GET' and options.url==Protocol.reader_url(book_id) and not options.body then
            return request(self,options)
        end
        if options.method=='POST' and options.url=='https://weread.qq.com/web/book/chapterInfos' then
            local body=self:json_decode(options.body)
            if type(body)=='table' and type(body.bookIds)=='table' and #body.bookIds==1 and body.bookIds[1]==book_id then
                return request(self,options)
            end
        end
    end
    error('offline cached search attempted an unexpected network request')
end
local UI=require('ui/uimanager');UI:setRunForeverMode();UI:setInputTimeout(0)
local socket=require('socket')
local Reader=require('apps/reader/readerui')
local opening=(alternate_full or sparse_full) and book.cached_full_book or book.cached_file
local reader
if test_return then
    Reader:showReader(opening)
else
    reader=Reader:new{dimen=Device.screen:getSize(),document=require('document/documentregistry'):openDocument(opening)}
    UI:show(reader);UI:shiftScheduledTasksBy(-1e9);UI:handleInput()
end
local function wait(predicate)
    local deadline=socket.gettime()+(long_full and 160 or 45)
    while not predicate() do
        UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
        assert(socket.gettime()<deadline,'cached search UI timed out')
    end
end
if test_return then
    wait(function() return Reader.instance and Reader.instance.weread end)
    reader=Reader.instance
end
local plugin=assert(reader.weread)
if signed_out then
    assert(not plugin.settings:get_auth_scope() and not plugin.library_db:accountKey(), 'mock session was not signed out')
end
local connected=restore_catalog
plugin.isNetworkOnline=function() return connected end;plugin.isNetworkConnected=plugin.isNetworkOnline
plugin.isNetworkLinkAvailable=plugin.isNetworkOnline
if not no_catalog then
    wait(function() return plugin.progress_sync.current_book_id==book_id end)
    local startup_notice=UI:getTopmostVisibleWidget()
    if startup_notice and startup_notice~=reader then UI:close(startup_notice) end
end
assert(plugin:showEndOfBookDialog(book_id))
wait(function() return not plugin._cached_chapter_open end)
local quick=assert(UI:getTopmostVisibleWidget());local button
for _i,row in ipairs(quick.buttons) do for _j,item in ipairs(row) do
    if item.text==require('weread.lib.i18n').tr('Search downloaded chapters') then button=item end
end end
local pid=tonumber(require('ffi').C.getpid())
local ensure,full_path=plugin.ensureChaptersLoaded,plugin.getFullBookCachePath
local slow_plan=true
function plugin:ensureChaptersLoaded(...)
    assert(tonumber(require('ffi').C.getpid())~=pid,'search input read the full catalog on the interface')
    if slow_plan then socket.sleep(.8) end
    return ensure(self,...)
end
function plugin:getFullBookCachePath(...)
    assert(tonumber(require('ffi').C.getpid())~=pid,'search input inspected the EPUB on the interface')
    return full_path(self,...)
end
assert(button and button.enabled~=false);button.callback()
wait(function() return plugin._cached_book_search_owner and plugin._cached_book_search_owner.input end)
local Search=require('weread.lib.cached_book_search');local original=Search.scan;local original_discover=Search.discover
if full then Search.discover=function(...) socket.sleep(.8);return original_discover(...) end
else Search.scan=function(...) socket.sleep(.8);return original(...) end end
local owner=plugin._cached_book_search_owner
local discovery_frames,max_discovery_frame=0,0
local plan_bytes,path_frames=0,0
local transfer=require('weread.lib.search_catalog_transfer')
local decode=Client.json_decode
if long_full or sparse_full then
    local primary_name=book.cached_full_book:match('([^/]+)$')
    local alternate_name=book.cached_file:match('([^/]+)$')
    function Client:json_decode(bytes,...)
        local foreground=type(bytes)=='string' and tonumber(ffi.C.getpid())==pid
        if long_full and owner.discovery_pending and foreground then
            discovery_frames=discovery_frames+1
            max_discovery_frame=math.max(max_discovery_frame,#bytes)
        elseif sparse_full and owner.job and not owner.queue and foreground then
            plan_bytes=plan_bytes+#bytes
            if bytes:find(primary_name,1,true) or bytes:find(alternate_name,1,true) then
                path_frames=path_frames+1
            end
        end
        return decode(self,bytes,...)
    end
end
if limit_test then require('weread.ui.cached_book_search').MAX_RESULTS=2 end
if ignore_case then UI:forceRePaint();Device.screen:shot(evidence..'/cached-search-options.png') end
if unicode_case then
    assert(Search.unicode_casefold_available())
    if canonical_case~='' then assert(require('weread.lib.unicode_search').canonical_available()) end
    assert(owner.input.buttons[2][1].text==require('weread.lib.i18n').tr('Search (ignore case)'))
end
local keyword=canonical_case=='source' and 'ÉCLAIR'
    or canonical_case=='query' and ('E'..string.char(204,129)..'CLAIR')
    or unicode_case and 'STRASSE' or ignore_case and 'AmBeRnEeDlE' or 'amberneedle'
assert(not owner.queue and not owner.catalog_worker,'search read the catalog before accepting a query')
owner.input:setInputText(keyword)
if ignore_case then owner.input.buttons[2][1].callback() else owner.input.buttons[1][2].callback() end
local tick=false;UI:nextTick(function() tick=true end)
wait(function() return tick and owner.catalog_worker and owner.catalog_worker.job end)
assert(not owner.queue and plugin.busy_message)
local planning=owner.catalog_worker.job.pid
plugin.busy_message:onTapClose()
wait(function() return require('ffi/util').isSubProcessDone(planning) end)
assert(not owner.queue and not owner.job and #owner.value==0,'cancelled catalog loading published a plan')
slow_plan=false
plan_bytes,path_frames=0,0
owner.menu:onMenuSelect(owner.menu.item_table[1])
local resumed_busy=assert(plugin.busy_message)
wait(function() return owner.worker and owner.worker.job end)
assert(plugin.busy_message==resumed_busy,'preparation and scanning repainted the waiting dialog')
plugin.ensureChaptersLoaded,plugin.getFullBookCachePath=ensure,full_path
local initial_queue=owner.queue
if sparse_full then
    assert(initial_queue[1].paths==initial_queue[#initial_queue].paths,
        'the search plan allocated identical EPUB path lists for separate chapters')
end
if long_full and not archive_budget then
    wait(function() return discovery_frames>=4 end)
    assert(discovery_frames<math.ceil(long_full/transfer.MAX_BATCH_ROWS)
        and owner.discovery_pending and owner.queue==initial_queue,
        'archive index was applied before the full stream was delivered')
end
local scan_pid=owner.worker.job.pid;assert(plugin.busy_message);plugin.busy_message:onTapClose()
wait(function() return require('ffi/util').isSubProcessDone(scan_pid) end)
assert(not owner.job and #owner.value==0);Search.scan=original;Search.discover=original_discover
if long_full then assert(owner.discovery_pending and owner.queue==initial_queue,'cancelled stream published a partial index') end
if damaged then
    Search.scan=function(input,read_archive)
        local index=read_archive and 2 or 3
        requests[index]=requests[index]+1
        return original(input,read_archive)
    end
end
if sparse_full then
    Search.scan=function(...)
        requests[6]=requests[6]+1
        return original(...)
    end
end
if dense_chapters then
    local batch_reader=Search.batch_reader
    function Search.batch_reader(file,batch)
        if batch[1].from>1 then
            requests[7]=requests[7]+1
            requests[8]=requests[8]+#batch
        end
        return batch_reader(file,batch)
    end
end
local menu_rebuilds,busy_menu_rebuilds=0,0
discovery_frames,max_discovery_frame=0,0
local switch_items=owner.menu.switchItemTable
owner.menu.switchItemTable=function(menu,...)
    menu_rebuilds=menu_rebuilds+1
    if owner.job then busy_menu_rebuilds=busy_menu_rebuilds+1 end
    return switch_items(menu,...)
end
local search_start=socket.gettime()
owner.menu:onMenuSelect(owner.menu.item_table[1])
if sparse_full then
    wait(function() return not owner.discovery_pending end)
    assert(owner.total==sparse_full and #owner.queue==2 and owner.missing==sparse_full-2,
        ('partial EPUB discovery queued %d scans for two downloaded chapters'):format(#owner.queue))
end
wait(function() return (owner.finished or limit_test and owner.limit) and not owner.job end)
local search_ms=math.floor((socket.gettime()-search_start)*1000+.5)
Client.json_decode=decode
owner.menu.switchItemTable=switch_items
local count=restore_matches_per_chapter and restore_matches_per_chapter*2 or dense_chapters and 92 or incomplete and 1 or 2
local unavailable=(no_catalog or long_full or newer_catalog) and 0 or #chapters-2
local checked=long_full or dense_chapters or (limit_test and 1 or restore_catalog and 2 or count)
if legacy_copies then unavailable=1 end
if damage=='body' then unavailable,checked=1,3 end
if alternate_full then count,unavailable,checked=4,0,4 end
assert(#owner.value==count and owner.checked==checked and owner.missing==unavailable,
    'downloaded search lost healthy results or misreported coverage')
if legacy_copies then
    local candidates=assert(owner.queue[2]).paths
    assert(#owner.queue==2 and #candidates==2 and candidates[1]==damaged_preferred
        and candidates[2]==book.cached_chapters[second_uid],
        'a malformed mapping or a damaged preferred file hid the legacy download')
end
if damaged then
    assert(requests[1]==1 and requests[2]==checked and requests[3]==0,
        'one damaged chapter caused independent rereads of the archive')
end
if limit_test then
    local _=require('weread.lib.i18n').tr
    assert(owner.limit and not owner.finished and owner.menu.item_table[1].text==
        _('Downloaded search result limit reached; results may be incomplete.'))
    local action,index
    for i,item in ipairs(owner.menu.item_table) do
        if item.text==_('Download full book and search again') then action,index=item,i end
    end
    assert(action and index<=4,'download action was hidden behind search results')
    connected=true
    owner.menu:onMenuSelect(action);assert(owner.download and owner.download.confirm)
    owner.download.confirm.cancel_callback()
    assert(owner.limit and #owner.value==2 and not owner.download and requests[0]==0)
    local function select_action(label)
        for _i,item in ipairs(owner.menu.item_table) do if item.text==_(label) then owner.menu:onMenuSelect(item);return end end
        error('missing search action: '..label)
    end
    local first=owner.value
    assert(owner.overflow and #owner.overflow==1)
    select_action('Search next batch (keeps only the previous batch)')
    wait(function() return owner.limit and not owner.job and owner.page==2 end)
    assert(#owner.value==2 and owner.value[1].chapter_uid=='1' and owner.value[1].offset>first[2].offset
        and owner.value[2].chapter_uid=='2' and owner.overflow and #owner.overflow==2)
    select_action('Show previous result batch');assert(owner.show_previous and owner.previous==first)
    select_action('Show current result batch');assert(not owner.show_previous)
    select_action('Search next batch (keeps only the previous batch)')
    wait(function() return owner.finished and not owner.job and owner.page==3 end)
    assert(#owner.value==2 and owner.value[1].chapter_uid=='2' and owner.value[2].chapter_uid=='2'
        and owner.value[1].offset>owner.previous[2].offset and owner.value[2].offset>owner.value[1].offset)
    select_action('Show previous result batch');assert(owner.show_previous and #owner.previous==2)
    assert(requests[0]==0,'continued local search attempted a network request')
    UI:forceRePaint();Device.screen:shot(evidence..'/cached-search-batches.png')
    connected=false
    local function search_to_limit(term)
        owner.menu:onClose()
        assert(plugin:showEndOfBookDialog(book_id))
        wait(function() return not plugin._cached_chapter_open end)
        assert(UI:getTopmostVisibleWidget():getButtonById('search_cached')).callback()
        wait(function() return plugin._cached_book_search_owner and plugin._cached_book_search_owner.input end)
        owner=assert(plugin._cached_book_search_owner)
        owner.input:setInputText(term);owner.input.buttons[1][2].callback()
        wait(function() return owner.limit and not owner.job end)
    end
    search_to_limit('quartzneedle')
    assert(#owner.value==2 and owner.value[2].chapter_uid=='1')
    local kept_batch=owner.value
    select_action('Search next batch (keeps only the previous batch)')
    assert(owner.value==kept_batch and owner.page==1,'looking for more matches hid the visible batch')
    wait(function() return owner.finished and not owner.job end)
    assert(owner.value==kept_batch and owner.page==1 and not owner.previous and not owner.limit
        and not owner.next_batch and requests[0]==0,'a later chapter without matches created an empty batch')
    local scan_limit=Search.MAX_HITS;Search.MAX_HITS=2
    search_to_limit('cobaltneedle')
    local capture_id=assert(owner.capture_id)
    assert(owner.from>1 and owner.value[1].chapter_uid==second_uid and #owner.value==2)
    kept_batch=owner.value
    local changed_raw='<html><body><p>'..string.rep('Synthetic updated chapter text ',160)
        ..'cobaltneedle cobaltneedle cobaltneedle updated ending</p></body></html>'
    local updated_source=assert(Source.capture(book,chapters[2],changed_raw,'web_xhtml'))
    assert(updated_source.capture_id~=capture_id)
    local replacement=assert(Content.save_book_epub(settings,book,{chapters[2]},{[second_uid]=changed_raw},
        'cached-search-replacement',{},nil,nil,Identity.capture(book),{[second_uid]=updated_source}))
    local previous_path=assert(book.cached_chapters[second_uid])
    assert(previous_path~=reader.document.file and replacement~=previous_path)
    assert(os.rename(replacement,previous_path))
    select_action('Search next batch (keeps only the previous batch)')
    wait(function() return owner.finished and not owner.job end)
    assert(owner.value==kept_batch and owner.page==1 and not owner.capture_id and owner.source_changed
        and owner.missing==2,'search used the old cursor in a different chapter source')
    search_to_limit('cobaltneedle')
    assert(not owner.source_changed and owner.capture_id==updated_source.capture_id and owner.value[1].source_hash==updated_source.raw_sha256,
        'new search did not include the updated source')
    Search.MAX_HITS=scan_limit
    assert(requests[0]==0)
    print('\nWEREAD_CACHED_SEARCH_LIMIT='..require('json').encode({result='PASS',warning_first=true,
        download_available=true,cancel_preserved=true,continued_batches=3,previous_batch=true,no_empty_batch=true,
        changed_source_preserved=true,network_requests=0}))
    os.exit(0)
end
if unicode_case then for _i,hit in ipairs(owner.value) do
    assert(hit.context:find(canonical_case~='' and accented or 'Straße',1,true))
end end
if restore_catalog then
    local catalog_route='/web/book/chapterInfos'
    local http,ltn12=require('socket.http'),require('ltn12')
    local endpoint=settings.mock_endpoint
    local function control(value)
        local bytes=plugin.client:json_encode(value)
        local _,code=http.request{url=endpoint..'/__control',proxy=endpoint,method='POST',
            headers={['content-type']='application/json',['content-length']=#bytes},source=ltn12.source.string(bytes),sink=ltn12.sink.null()}
        assert(code==200)
    end
    local function action(label)
        for _i,item in ipairs(owner.menu.item_table) do if item.text==require('weread.lib.i18n').tr(label) then return item end end
        error('catalog restore action missing: '..label)
    end
    local menu=owner.menu
    assert(menu.page_num>1)
    menu:onGotoPage(2)
    local matches,items=owner.value,menu.item_table
    local x,y=menu.selected.x,menu.selected.y
    local function still_showing_results()
        assert(plugin._cached_book_search_owner==owner and owner.menu==menu and owner.value==matches and menu.item_table==items
            and menu.page==2 and menu.selected.x==x and menu.selected.y==y and owner.keyword==keyword,
            'interrupted catalog fetch changed the visible results, page or focus')
    end
    local function close_notice()
        local notice=UI:getTopmostVisibleWidget()
        if notice and notice~=menu then UI:close(notice) end
    end
    local original_reader=Content.ensure_reader_state
    Content.ensure_reader_state=function(...) socket.sleep(.8);return original_reader(...) end
    local fetch=action('Fetch chapter list for this search')
    menu:onMenuSelect(fetch)
    wait(function() return owner.catalog_worker and owner.catalog_worker.job end)
    local cancelled=owner.catalog_worker.job.pid;plugin.busy_message:onTapClose()
    wait(function() return require('ffi/util').isSubProcessDone(cancelled) end)
    assert(not owner.job and owner.catalog_missing and requests[0]==0,'cancelled catalog request sent network traffic')
    still_showing_results()
    Content.ensure_reader_state=original_reader
    menu:onMenuSelect(fetch)
    wait(function() return require('libs/libkoreader-lfs').attributes(evidence..'/cached-catalog-http-held') end)
    local catalog_pid=assert(owner.catalog_worker.job).pid
    connected=false;plugin:onNetworkDisconnected()
    assert(not owner.job and not plugin.busy_message and owner.catalog_missing and owner.finished and requests[0]==1,
        'disconnect left a busy catalog')
    still_showing_results()
    wait(function() return require('ffi/util').isSubProcessDone(catalog_pid) end)
    assert(not plugin.library_db:getChapters(book_id),'interrupted catalog was saved')
    close_notice()
    connected=true
    local function failed_fetch(expected_requests)
        wait(function() return not owner.job end)
        assert(owner.catalog_missing and not plugin.busy_message and requests[0]==expected_requests
            and not plugin.library_db:getChapters(book_id), 'failed enrichment stored a catalogue or sent extra requests')
        still_showing_results()
        close_notice()
    end
    control{match=catalog_route,times=1,status=503}
    menu:onMenuSelect(fetch);failed_fetch(3)
    Content.ensure_reader_state=function(...) socket.sleep(.8);return original_reader(...) end
    menu:onMenuSelect(fetch)
    wait(function() return owner.catalog_worker.job end)
    plugin.settings:update_auth({cookies={wr_vid='900000',wr_skey='synthetic-catalog-rotated'}},{replace_cookies=true})
    assert(plugin.settings:auth_scope_matches(owner.scope))
    failed_fetch(5)
    Content.ensure_reader_state=original_reader
    control{catalog_source_version=8}
    menu:onMenuSelect(fetch);failed_fetch(7)
    control{catalog_source_version=7}
    menu:onMenuSelect(fetch)
    local total=long_catalog or 6
    wait(function() return owner.finished and not owner.job and not owner.catalog_missing and owner.total==total end)
    assert(owner.missing==total-2 and #owner.value==count and owner.value[count].chapter_uid==second_uid
        and requests[0]==9 and action('Download full book and search again'))
    owner.menu:onMenuSelect(action('Download full book and search again'))
    local confirm=assert(owner.download.confirm)
    matches,items=owner.value,owner.menu.item_table
    connected=false;plugin:onNetworkDisconnected()
    confirm.ok_callback()
    assert(not owner.download and not owner.menu._shelf_popup and not plugin.downloader._active_job
        and owner.value==matches and owner.menu.item_table==items and requests[0]==9,
        'disconnect left a confirmation active or changed the saved matches')
    local saved=assert(plugin.settings:get_book(book_id))
    assert(saved.pending_upload_position.chapter_offset==19 and saved.pending_upload_reason=='synthetic_pending')
    assert(plugin.library_db:getChapters(book_id) and Content.load_catalog_cache(plugin.client,plugin.settings,saved))
    print('\nWEREAD_CACHED_CATALOG_RESTORE='..require('json').encode({result='PASS',catalog_restored=true,
        rescan=true,cancel_safe=true,disconnect_retains_results=true,offline_confirmation_closed=true,
        failed_enrichment_retains_results=true,missing=total-2,pending_preserved=true}))
    os.exit(0)
end
if newer_catalog then
    assert(owner.catalog and #owner.catalog==1 and owner.catalog[1].chapterUid=='1'
        and owner.queue[2].uid==second_uid and owner.queue[2].outside_catalog
        and owner.value[2].chapter_uid==second_uid,'updated catalog hid a chapter with a local source')
elseif alternate_full then
    local ids={}
    for _,hit in ipairs(owner.value) do
        assert(not ids[hit.chapter_uid],'overlapping copies yielded duplicate search hits')
        ids[hit.chapter_uid]=true
    end
    assert(ids['1'] and ids[second_uid] and ids['3'] and ids['4'],
        'search did not cover the independent chapters and the damaged member')
    if no_catalog then
        assert(owner.discovered and requests[5]>0,'missing catalog did not use the alternate EPUB index and batch')
    else
        assert(owner.catalog and owner.titles[second_uid]=='合成第二章','search did not preserve the saved catalog')
    end
elseif full and no_catalog then
    local partial_index=incomplete or damage=='metadata'
    assert(owner.discovered and owner.discovery_incomplete==partial_index
        and owner.queue[checked].uid==target_uid)
    if partial_index then
        local found=false
        for _i,item in ipairs(owner.menu.item_table) do
            if item.text==require('weread.lib.i18n').tr('Some chapters in the downloaded book could not be indexed.') then found=true end
        end
        assert(found)
    end
end
if os.getenv('WEREAD_TEST_CACHED_REFINE')=='1' then
    local probe=dofile(assert(arg[0]:match('^(.*)/[^/]+$'))..'/refine_downloaded_search_probe.lua')
    owner=probe(plugin,'_cached_book_search_owner',wait,evidence..'/cached-search-refinement.png')
end
UI:forceRePaint();Device.screen:shot(evidence..'/cached-search-results.png')
local target=owner.value[count];local selected
if alternate_full then
    for _,hit in ipairs(owner.value) do if hit.chapter_uid==target_uid then target=hit;break end end
end
local expected=target.offset
local label=owner.titles[target.chapter_uid]..' · '..target.context
for _i,item in ipairs(owner.menu.item_table) do if item.text==label then selected=item end end
assert(selected,'cached search result missing')
local expected_file=(alternate_full or sparse_full) and book.cached_file
    or full and book.cached_full_book or book.cached_chapters[second_uid]
local origin
if test_return then
    assert(reader.document.file~=expected_file,'search-return fixture needs a cross-file result')
    if not reader.bookmark:isPageBookmarked() then reader.bookmark:toggleBookmark() end
    origin={path=reader.document.file,xpointer=reader.rolling.xpointer,page=reader.document:getCurrentPage()}
end
if reader.document.file==expected_file and not long_catalog then
    local document=reader.document
    local page,position,session=reader:getCurrentPage(),document:getXPointer(),plugin._reader_session_gen
    local backup=expected_file..'.before-search-replacement'
    assert(os.rename(expected_file,backup))
    local input,replacement=assert(io.open(backup,'rb')),assert(io.open(expected_file,'wb'))
    assert(replacement:write(input:read('*a')));assert(input:close());assert(replacement:close())
    local notice,show_info=nil,plugin.showInfo
    plugin.showInfo=function(_,message) notice=message end
    owner.menu:onMenuSelect(selected)
    wait(function() return notice or plugin._cached_book_search_owner~=owner end)
    assert(os.rename(backup,expected_file))
    plugin.showInfo=show_info
    assert(notice==require('weread.lib.i18n').tr('Reading position or cache changed. Please try again.')
        and plugin._cached_book_search_owner==owner and not owner.navigation and not plugin._read_resume_active
        and require('apps/reader/readerui').instance==reader and reader.document==document
        and reader:getCurrentPage()==page and document:getXPointer()==position and plugin._reader_session_gen==session,
        'offline search accepted a same-path replacement as the open file')
    print('PASS: offline search refused a same-path replacement and preserved the open page and results')
end
owner.menu:onMenuSelect(selected)
wait(function()
    local instance=require('apps/reader/readerui').instance
    if instance and instance.weread then reader=instance;plugin=instance.weread end
    local held=reader and plugin.progress_sync and plugin.progress_sync:current_source_target()
    return reader and reader.document and reader.document.file==expected_file
        and plugin.source_navigation and plugin.source_navigation.state=='ready'
        and held and held.chapter_uid==target_uid and held.chapter_offset==expected
end)
if signed_out then
    assert(not plugin.settings:get_auth_scope() and not plugin.library_db:accountKey(), 'reopened reader was not signed out')
end
assert(reader.document:isXPointerInCurrentPage(assert(plugin.progress_sync.source_anchor).xpointer))
assert(not plugin.progress_sync.verified and not plugin.read_report.job)
if origin then
    local tr=require('weread.lib.plugin_util').tr
    local function return_action(active)
        for _,row in ipairs(active:getMainMenuItems()) do
            if row.text==tr('Return to page before search') then return row end
        end
    end
    assert(return_action(plugin),'ordinary EPUB search did not keep a return action').callback()
    wait(function() return Reader.instance and Reader.instance.document.file==origin.path end)
    local returned=Reader.instance
    assert(returned.rolling.xpointer==origin.xpointer and returned.document:getCurrentPage()==origin.page
        and returned.bookmark:isPageBookmarked() and not return_action(returned.weread),
        'ordinary EPUB search return lost the page or bookmark, or reused the return action')
    assert(require('weread.lib.local_export').in_local_resume(returned.weread))
    print('PASS: returned from a downloaded search hit to the original EPUB and bookmark')
end
if no_catalog or newer_catalog then
    assert(plugin.progress_sync.file_resume and plugin.progress_sync.file_resume.local_only)
    local saved=assert(plugin.settings:get_book(book_id))
    assert(saved.pending_upload_position.chapter_uid=='1' and saved.pending_upload_position.chapter_offset==19
        and saved.pending_upload_reason=='synthetic_pending' and saved.last_local_position.chapter_uid=='1')
    assert(plugin.progress_sync:sync_now()==false)
    local xpointer=assert(plugin.progress_sync.source_anchor.xpointer)
    local output=assert(io.open(evidence..'/cached-synthetic-xpointer.txt','wb'))
    assert(output:write(xpointer));assert(output:close())
    plugin:onFlushSettings();reader:onClose(false)
    saved=assert(settings:get_book(book_id))
    assert(saved.pending_upload_position.chapter_uid=='1' and saved.pending_upload_position.chapter_offset==19
        and saved.pending_upload_reason=='synthetic_pending' and saved.last_local_position.chapter_uid=='1')
end
assert(requests[0]==0,'offline cached search attempted a network request')
if dense_chapters then
    for index=1,count-1 do
        local hit=owner.value[index]
        assert(hit.chapter_uid=='1' and (index==1 or hit.offset>owner.value[index-1].offset),
            'search skipped, repeated, or reordered a match in the dense chapter')
    end
    print('\nWEREAD_CACHED_DENSE_CHAPTER='..require('json').encode({
        chapters=owner.checked,continuations=tonumber(requests[7]),
        prefetched_chapters=tonumber(requests[8]),search_ms=search_ms}))
end
if sparse_full then
    assert(requests[6]==2,'search started workers for chapters absent from both EPUBs')
    print('\nWEREAD_CACHED_SPARSE_FULL='..require('json').encode({
        chapters=owner.total,scans=tonumber(requests[6]),search_ms=search_ms,
        plan_bytes=plan_bytes,path_frames=path_frames}))
end
if long_full then
    assert(owner.total==long_full and owner.checked==long_full and requests[1]>0 and requests[1]<500)
    if not no_catalog then
        assert(owner.catalog and owner.titles[target_uid]=='合成第二章','whole-book batch replaced the catalog title')
    end
    print('\nWEREAD_CACHED_LONG_FULL='..require('json').encode({chapters=owner.checked,
        batch_reads=tonumber(requests[1]),budget_retries=tonumber(requests[4]),search_ms=search_ms,
        discovery_frames=discovery_frames,max_discovery_frame=max_discovery_frame,
        menu_rebuilds=menu_rebuilds,busy_menu_rebuilds=busy_menu_rebuilds}))
end
print('\nWEREAD_CACHED_SEARCH_UI='..require('json').encode({result='PASS',results=count,unavailable=unavailable,
    navigation=true,cancel_resume=true,signed_out=signed_out,imported=imported,no_catalog=no_catalog,
    full=full,incomplete=incomplete,dual=dual,ignore_ascii_case=ignore_case,legacy_copies=legacy_copies,alternate_full=alternate_full}))
os.exit(0)
