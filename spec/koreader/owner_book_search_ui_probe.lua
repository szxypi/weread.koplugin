-- Real-account read-only UI validation. No source text, account data, search
-- term, paths or credentials may be written to output or screenshots.
require('setupkoenv')
local ffi=require('ffi')
local home=assert(os.getenv('KO_HOME'))
G_defaults=require('luadefaults'):open()
G_reader_settings=require('luasettings'):open(home..'/settings.reader.lua')
G_reader_settings:saveSetting('language','zh_CN')
G_reader_settings:saveSetting('extra_plugin_paths',{home..'/plugins'})
require('gettext').changeLang('zh_CN')
local Device=require('device');require('document/canvascontext'):init(Device)
Device.screen.shot=function() error('screenshots_disabled',0) end
local Network=require('ui/network/manager');Network.isOnline=function() return true end;Network.isConnected=Network.isOnline
package.path=home..'/plugins/weread.koplugin/?.lua;'..package.path
local json=require('json')
local raw=io.stdin:read(8*1024*1024+1)
local phase='decode'
local navigation_diagnostic='unknown'
local full_diagnostic='not_started'
local counters,download_counters
local ok,result=pcall(function()
    assert(#raw<=8*1024*1024)
    local input=json.decode(raw);raw=nil
    assert(type(input.cookies)=='table' and input.owner==input.cookies.wr_vid and type(input.chapters)=='table'
        and #input.chapters>0 and #input.chapters<=10000 and type(input.allowed)=='table' and #input.allowed>0 and #input.allowed<=4)
    if input.synthetic_port~=nil then
        assert(type(input.synthetic_port)=='number' and input.synthetic_port%1==0 and input.synthetic_port>=1
            and input.synthetic_port<=65535 and input.owner=='900000' and input.book=='CB_SyntheticResume'
            and input.cookies.wr_skey=='synthetic-search-session'
            and (input.full_download_search==true or input.cached_catalog_restore==true))
    end
    pcall(ffi.cdef,'int memfd_create(const char *, unsigned int); void *mmap(void *, unsigned long, int, int, int, long);')
    local function anonymous(value)
        local fd=tonumber(ffi.C.memfd_create('weread-book-search-auth',1));assert(fd>=0)
        local bytes='return '..require('dump')(value,nil,true);local at=0
        while at<#bytes do local n=tonumber(ffi.C.write(fd,ffi.cast('const char *',bytes)+at,#bytes-at));assert(n>0);at=at+n end
        return '/proc/self/fd/'..fd
    end
    local auth={auth_schema_version=1,auth_epoch=1,account={user_vid=input.owner,name=''},cookies=input.cookies,api_key=''}
    local auth_path=anonymous(auth)
    local Settings=require('weread.lib.settings');local new=Settings.new
    function Settings:new()
        local value=new(self);assert(not value.mock_endpoint)
        if input.synthetic_port then value.mock_endpoint='http://127.0.0.1:'..input.synthetic_port end
        local flush=value.store.flush
        value.store.flush=function(store,...)
            local held={};local secrets={'account','cookies','api_key','wr_ticket','wr_wrpa','device_fingerprint'}
            for _i,key in ipairs(secrets) do held[key]=store.data[key];store.data[key]=nil end
            local result={pcall(flush,store,...)}
            for _i,key in ipairs(secrets) do store.data[key]=held[key] end
            assert(result[1]);return unpack(result,2)
        end
        for key,item in pairs(auth) do value.store:saveSetting(key,item) end
        value.settings_file=auth_path
        local sync=value:get('sync',{});sync.pull_on_open=false;sync.upload_on_close=false;sync.upload_interval_minutes=0;value:set('sync',sync)
        local reporting=value:get('read_report',{});reporting.enabled=false;value:set('read_report',reporting)
        local cache=value:get('cache',{});cache.auto_prefetch_next_chapter=false;cache.download_underlines_and_thoughts=false
        cache.download_book_images=false;value:set('cache',cache)
        return value
    end
    local memory=ffi.C.mmap(nil,4096,3,0x21,-1,0);assert(memory~=ffi.cast('void *',-1))
    counters=ffi.cast('int *',memory)
    download_counters=counters+16
    local missing=input.download_missing==true
    local catalog_missing=input.catalog_missing==true
    local full_search=input.full_download_search==true
    local cached_catalog=input.cached_catalog_restore==true
    assert(not (missing and catalog_missing) and not (full_search and (missing or catalog_missing or cached_catalog))
        and not (cached_catalog and (missing or catalog_missing)))
    if missing or full_search then assert(type(input.local_chapter)=='string' and input.local_chapter~=input.chapter) end
    local Protocol=require('weread.lib.protocol');local allowed={}
    for _i,cursor in ipairs(input.allowed) do
        local url='https://weread.qq.com/web/book/search_v2?'..Protocol.sorted_query({bookId=input.book,
            chapterUid=cursor.chapter,keyword=input.keyword,posBegin=cursor.start,posEnd=cursor.finish,mode='scrollDown',count=50})
        allowed[url]=true
    end
    local account_url='https://weread.qq.com/api/userInfo?userVid='..Protocol.urlencode(input.owner)
    local Client=require('weread.lib.client');local request=Client.request
    local gate
    if missing or catalog_missing or full_search or cached_catalog then
        local fixtures=assert(debug.getinfo(1,'S').source:match('^@(.*/)'))
        local permitted={}
        if full_search or cached_catalog then
            for _i,chapter in ipairs(input.chapters) do permitted[#permitted+1]={chapter_uid=tostring(chapter.chapterUid)} end
        else permitted={{chapter_uid=input.chapter}} end
        gate=dofile(fixtures..'note_download_transport.lua'):new({book_id=input.book,owner=input.owner,
            chapters=permitted},'live',download_counters,tonumber(ffi.C.getpid()))
    end
    if catalog_missing then download_counters[5]=1 end
    function Client:request(options)
        local search_request=options.method=='GET' and options.body==nil and options.sensitive and options.skip_cookie
            and (options.url==account_url or allowed[options.url])
        if gate and download_counters[5]==1 and not search_request then
            local kind=gate:classify(self,options)
            local limits=cached_catalog and {2,1,0}
                or full_search and {#input.chapters*4,#input.chapters,#input.chapters*8} or {4,1,8}
            if not kind or catalog_missing and kind==3 or download_counters[kind]>=limits[kind]
                or tonumber(ffi.C.getpid())==gate.parent then
                counters[2]=counters[2]+1;counters[3]=1;error('owner_search_download_scope',0)
            end
            download_counters[0]=download_counters[0]+1;download_counters[kind]=download_counters[kind]+1
            options.sensitive,options.diagnostic_api=true,'note_download_source'
            local body,code,headers,status=request(self,options)
            if tonumber(code)~=200 then download_counters[6]=download_counters[6]+1 end
            return body,code,headers,status
        end
        if options.method~='GET' or options.body~=nil or not options.sensitive or not options.skip_cookie then
            counters[2]=counters[2]+1;counters[3]=2;error('owner_search_scope',0)
        end
        if options.url==account_url and counters[0]<#input.allowed then
            counters[0]=counters[0]+1
            if catalog_missing then download_counters[5]=0 end
        elseif allowed[options.url] and counters[1]<#input.allowed then counters[1]=counters[1]+1
        else
            counters[2]=counters[2]+1
            counters[3]=type(options.url)=='string' and options.url:find('https://weread.qq.com/web/book/search_v2?',1,true)==1 and 3 or 4
            error('owner_search_scope',0)
        end
        return request(self,options)
    end
    local Worker=require('weread.lib.memory_worker');local start=Worker.start;local workers={}
    function Worker:start(...)
        local returned={start(self,...)}
        if self.job then workers[#workers+1]=self.job.pid end
        return unpack(returned)
    end
    local Loader=require('pluginloader');Loader.enabled_plugins,Loader.disabled_plugins,Loader.loaded_plugins={},{},{}
    for _i,entry in ipairs(Loader:_discover()) do if entry.name=='weread' then Loader:_load{entry} end end
    assert(#Loader.enabled_plugins==1)
    local settings=Settings:new();local Content=require('weread.lib.content')
    local Source=require('weread.lib.position_source');local Identity=require('weread.lib.book_file_identity')
    local chapter,local_chapter
    for _i,row in ipairs(input.chapters) do
        if tostring(row.chapterUid)==input.chapter then chapter=row end
        if tostring(row.chapterUid)==input.local_chapter then local_chapter=row end
    end
    assert(chapter and (not (missing or full_search) or local_chapter))
    local book={book_id=input.book,bookId=input.book,title='阅读样本',bookVersion=0,chapters=input.chapters,cached_chapters={}}
    local initial_uid=(missing or full_search) and input.local_chapter or input.chapter
    local initial_chapter=(missing or full_search) and local_chapter or chapter
    local initial_source=(missing or full_search) and '<html><body><p>本地测试章节。</p></body></html>' or input.source
    local sources={[initial_uid]=assert(Source.capture(book,initial_chapter,initial_source,'web_xhtml'))}
    local bodies={[initial_uid]=initial_source}
    local file=Content.save_book_epub(settings,book,{initial_chapter},bodies,'owner-search',{},nil,nil,Identity.capture(book),sources)
    book.cached_file=file;book.cached_chapters[initial_uid]=file
    if catalog_missing or cached_catalog then book.chapters=nil end
    if cached_catalog then
        book.pending_upload_position={book_id=input.book,chapter_uid=input.chapter,chapter_offset=19,percent=12}
        book.pending_upload_reason='synthetic_pending'
        book.pending_upload_account=require('weread.lib.crypto').sha256_hex('weread-library:'..input.owner):sub(1,20)
    end
    settings:set('books',{[input.book]=book});settings:flush()
    if not catalog_missing and not cached_catalog then assert(Content.save_catalog_cache(Client:new(settings),settings,book,input.chapters)) end
    phase='reader'
    local UI=require('ui/uimanager');UI:setRunForeverMode();UI:setInputTimeout(0)
    local socket=require('socket')
    local reader=require('apps/reader/readerui'):new{dimen=Device.screen:getSize(),
        document=require('document/documentregistry'):openDocument(file)}
    UI:show(reader);UI:shiftScheduledTasksBy(-1e9);UI:handleInput()
    local plugin=assert(reader.weread)
    local function wait(predicate,seconds)
        local deadline=socket.gettime()+(seconds or 45)
        while not predicate() do
            UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
            assert(socket.gettime()<deadline,'owner_search_timeout')
        end
    end
    local function audit_credentials()
        local lfs=require('libs/libkoreader-lfs');local latest_cookies=plugin.settings:get('cookies',{})
        local function audit(dir)
            for entry in lfs.dir(dir) do
                if entry~='.' and entry~='..' and not (dir==home and entry=='plugins') then
                    local name=dir..'/'..entry;local stat=assert(lfs.symlinkattributes(name))
                    if stat.mode=='directory' then audit(name) else
                        assert(stat.mode=='file' and stat.size<=64*1024*1024)
                        local f=assert(io.open(name,'rb'));local bytes=f:read('*a');f:close()
                        for _i,cookies in ipairs({input.cookies,latest_cookies}) do
                            for key,secret in pairs(cookies) do
                                if key~='wr_vid' and type(secret)=='string' and #secret>=8 then assert(not bytes:find(secret,1,true)) end
                            end
                        end
                    end
                end
            end
        end
        audit(home)
    end
    if cached_catalog then
        phase='search'
        assert(require('weread.ui.cached_book_search').open(plugin,input.book,nil,input.keyword))
        local owner=assert(plugin._cached_book_search_owner);owner.input.buttons[1][2].callback()
        wait(function() return owner.finished and not owner.job end,120)
        assert(owner.catalog_missing and #owner.value>0 and download_counters[0]==0)
        local function action(label)
            for _i,item in ipairs(owner.menu.item_table) do if item.text==require('weread.lib.i18n').tr(label) then return item end end
            error('owner_catalog_restore_action',0)
        end
        local original_reader=Content.ensure_reader_state
        Content.ensure_reader_state=function(...) socket.sleep(.8);return original_reader(...) end
        owner.menu:onMenuSelect(action('Fetch chapter list for this search'))
        wait(function() return owner.catalog_worker and owner.catalog_worker.job end)
        local pid=owner.catalog_worker.job.pid;plugin.busy_message:onTapClose()
        wait(function() return require('ffi/util').isSubProcessDone(pid) end)
        assert(not owner.job and owner.catalog_missing and download_counters[0]==0)
        Content.ensure_reader_state=original_reader
        download_counters[5]=1;owner.menu:onMenuSelect(action('Fetch chapter list for this search'))
        wait(function() return owner.finished and not owner.job and not owner.catalog_missing and owner.total==#input.chapters end,120)
        download_counters[5]=0
        assert(owner.missing==#input.chapters-1 and #owner.value>0 and counters[2]==0
            and download_counters[1]==1 and download_counters[2]==1 and download_counters[3]==0)
        assert(action('Download full book and search again'))
        local saved=assert(plugin.settings:get_book(input.book))
        assert(saved.pending_upload_reason=='synthetic_pending' and saved.pending_upload_position.chapter_offset==19)
        assert(plugin.library_db:getChapters(input.book) and Content.load_catalog_cache(plugin.client,plugin.settings,saved))
        wait(function() for _i,child in ipairs(workers) do if not require('ffi/util').isSubProcessDone(child) then return false end end;return true end)
        audit_credentials()
        return {result='PASS',cached_catalog_restore=true,cancel_without_network=true,pending_preserved=true,
            workers_reaped=true,credential_audit=true,chapters=#input.chapters,missing=owner.missing,denied_requests=tonumber(counters[2]),
            reader_gets=tonumber(download_counters[1]),catalog_posts=tonumber(download_counters[2])}
    end
    if full_search then
        full_diagnostic='start'
        phase='search'
        assert(require('weread.ui.cached_book_search').open(plugin,input.book,input.chapters,input.keyword))
        local owner=assert(plugin._cached_book_search_owner);assert(owner.input:getInputText()==input.keyword)
        owner.input.buttons[1][2].callback();wait(function() return owner.finished and not owner.job end,120)
        full_diagnostic='initial_search'
        assert(owner.missing==#input.chapters-1 and #owner.value==0 and download_counters[0]==0)
        local function action()
            for _i,item in ipairs(owner.menu.item_table) do
                if item.text==require('weread.lib.i18n').tr('Download full book and search again') then return item end
            end
            error('owner_full_search_action',0)
        end
        owner.menu:onMenuSelect(action());local confirm=assert(owner.download.confirm);confirm.cancel_callback()
        assert(not owner.download and download_counters[0]==0)
        owner.menu:onMenuSelect(action());confirm=assert(owner.download.confirm)
        phase='navigate';download_counters[5]=1;confirm.ok_callback()
        wait(function() return owner.finished and not owner.job and not owner.download and owner.checked==#input.chapters end,720)
        full_diagnostic='downloaded'
        download_counters[5]=0
        assert(owner.missing==0 and reader.document.file==file and not plugin.read_report.job and counters[2]==0)
        local match,index
        for at,hit in ipairs(owner.value) do
            if hit.chapter_uid==input.chapter and hit.offset==input.expected_offset then match,index=hit,at;break end
        end
        assert(match,'owner_full_search_no_target')
        full_diagnostic='target_found'
        local stored=assert(plugin.settings:get_book(input.book));local path=assert(stored.cached_full_book)
        local snapshot=assert(require('weread.lib.cached_book_search').snapshot(path,input.book,input.chapter))
        assert(snapshot.record.raw_sha256==require('weread.lib.crypto').sha256_hex(input.source))
        full_diagnostic='source_checked'
        assert(download_counters[6]==0 and download_counters[1]>0 and download_counters[3]>0)
        local before_navigation=tonumber(download_counters[0])
        owner.menu:onMenuSelect(assert(owner.menu.item_table[index]))
        full_diagnostic='navigation_started'
        wait(function()
            local instance=require('apps/reader/readerui').instance
            if instance and instance.weread then reader=instance;plugin=instance.weread end
            local held=plugin.progress_sync and plugin.progress_sync:current_source_target()
            return plugin.source_navigation and plugin.source_navigation.state=='ready'
                and held and held.chapter_uid==input.chapter and held.chapter_offset==input.expected_offset
        end,120)
        assert(reader.document:isXPointerInCurrentPage(assert(plugin.progress_sync.source_anchor).xpointer))
        full_diagnostic='navigation_ready'
        assert(not plugin.progress_sync.verified and not plugin.read_report.job and download_counters[0]==before_navigation
            and counters[2]==0,'owner_full_search_navigation')
        wait(function() for _i,pid in ipairs(workers) do if not require('ffi/util').isSubProcessDone(pid) then return false end end;return true end)
        audit_credentials()
        full_diagnostic='audited'
        return {result='PASS',full_download_search=true,cancel_without_download=true,current_file_preserved=true,
            source_verified=true,navigation_verified=true,workers_reaped=true,credential_audit=true,
            chapters=#input.chapters,checked=owner.checked,
            denied_requests=tonumber(counters[2]),download_gets=tonumber(download_counters[1]),
            catalog_posts=tonumber(download_counters[2]),content_posts=tonumber(download_counters[3])}
    end
    assert(plugin:showEndOfBookDialog(input.book))
    wait(function() return not plugin._cached_chapter_open end,20)
    local quick=assert(UI:getTopmostVisibleWidget());local button
    for _i,row in ipairs(quick.buttons) do for _j,item in ipairs(row) do
        if item.text==require('weread.lib.i18n').tr('Search entire book') then button=item end
    end end
    assert(button and button.enabled~=false);button.callback()
    wait(function() return plugin._book_search_owner and plugin._book_search_owner.input end)
    local owner=plugin._book_search_owner;owner.input:setInputText(input.keyword);owner.input.buttons[1][2].callback()
    phase='search'
    local selected,index
    local function find_selected()
        for at,hit in ipairs(owner.value) do
            if hit.chapter_uid==input.chapter and hit.start==input.start and hit.finish==input.finish then
                assert(not selected);selected,index=hit,at
            end
        end
    end
    if input.current_fallback then
        assert(not missing and #input.allowed==(input.selected_resume and 4 or input.early_resume and 3 or 2))
        local original_cursor
        local function first_page(label)
            for position,item in ipairs(owner.menu.item_table) do
                if item.text==require('weread.lib.i18n').tr(label) then
                    return owner.menu.page==1 and position<=owner.menu.perpage
                end
            end
            return false
        end
        local function choose_chapter(resumed)
            local picker=assert(owner.menu._shelf_popup);local chosen,chapter_index
            for i,entry in ipairs(input.chapters) do if entry.chapterUid==input.chapter then chapter_index=i;break end end
            assert(chapter_index)
            for _i=1,math.floor((chapter_index-1)/40) do
                local next_page
                for _j,item in ipairs(picker.item_table) do
                    if item.text==require('weread.lib.i18n').tr('Next chapters') then next_page=item end
                end
                assert(next_page);picker:onMenuSelect(next_page)
            end
            local label=tostring(chapter_index)..'. '..input.chapters[chapter_index].title
            for _i,item in ipairs(picker.item_table) do if item.text==label then chosen=item end end
            assert(chosen and (not resumed or chosen.mandatory==require('weread.lib.i18n').tr('Continue')))
            picker:onMenuSelect(chosen)
        end
        if input.early_fallback then
            wait(function() return owner.state and owner.state.pages==1 and not owner.job end)
            assert(not owner.state.finished and owner.fallback_state)
            if input.verify_first_page then
                assert(#owner.value>=10 and first_page('Search from another chapter')
                    and first_page('Search results may be incomplete for this book.'),
                    'search actions were hidden by the real result list')
            end
            original_cursor={chapter=owner.state.cursor.chapter,start=owner.state.cursor.start,finish=owner.state.cursor.finish}
            local action
            for _i,item in ipairs(owner.menu.item_table) do
                local label=input.select_chapter and 'Search from another chapter' or 'Search from current chapter'
                if item.text==require('weread.lib.i18n').tr(label) then action=item end
            end
            assert(action);owner.menu:onMenuSelect(action)
            if input.select_chapter then choose_chapter(false) end
        end
        wait(function() return owner.fallback_attempted and owner.state.pages==2 and not owner.job end)
        if input.verify_first_page then
            assert(owner.manual_origin and #owner.value>=10 and first_page('Return to previous search')
                and first_page('Search results may be incomplete for this book.'),
                'return action was hidden by the real result list')
        end
        if original_cursor then
            local original=owner.manual_origin and owner.manual_origin.state or owner.primary_state or owner.state
            assert(not original.finished and original.cursor.chapter==original_cursor.chapter
                and original.cursor.start==original_cursor.start and original.cursor.finish==original_cursor.finish)
        end
        if input.early_resume then
            assert(original_cursor and original_cursor.chapter==input.allowed[3].chapter
                and original_cursor.start==input.allowed[3].start and original_cursor.finish==input.allowed[3].finish)
            local translate=require('weread.lib.i18n').tr
            local function action(label)
                for _i,item in ipairs(owner.menu.item_table) do if item.text==translate(label) then return item end end
            end
            if owner.manual_origin then owner.menu:onMenuSelect(assert(action('Return to previous search')))
            elseif owner.primary_state then owner.menu:onMenuSelect(assert(action('Continue original search'))) end
            assert(owner.state.cursor.chapter==original_cursor.chapter and owner.state.cursor.start==original_cursor.start
                and owner.state.cursor.finish==original_cursor.finish)
            if input.selected_resume then
                local saved=assert(owner.manual_cursors[input.chapter]).state.cursor
                local expected=input.allowed[4]
                assert(saved.chapter==expected.chapter and saved.start==expected.start and saved.finish==expected.finish)
                owner.menu:onMenuSelect(assert(action('Search from another chapter')));choose_chapter(true)
                wait(function() return owner.state.pages==3 and not owner.job end)
                if owner.manual_origin then owner.menu:onMenuSelect(assert(action('Return to previous search'))) end
                assert(owner.state.cursor.chapter==original_cursor.chapter and owner.state.cursor.start==original_cursor.start
                    and owner.state.cursor.finish==original_cursor.finish)
            end
            owner.menu:onMenuSelect(assert(action('Load more results')))
            wait(function() return owner.state.pages==(input.selected_resume and 4 or 3) and not owner.job end)
            assert(not owner.state.finished and (owner.state.cursor.chapter~=original_cursor.chapter
                or owner.state.cursor.start~=original_cursor.start or owner.state.cursor.finish~=original_cursor.finish))
        end
        find_selected()
    else
        for page=1,#input.allowed do
            wait(function() return owner.state and owner.state.pages==page and not owner.job end)
            find_selected()
            if selected then break end
            assert(not owner.state.finished and owner.menu.item_table[1].text==require('weread.lib.i18n').tr('Load more results'))
            owner.menu:onMenuSelect(owner.menu.item_table[1])
        end
    end
    assert(selected and selected.source_verified==false)
    phase='navigate'
    local target=assert(require('weread.lib.book_search_target').project(input.source,input.book,selected))
    assert(target.chapter_offset==input.start and target.upload_verified==false)
    local row=assert(require('weread.lib.book_search_target').row(input.book,selected))
    local bound=require('weread.lib.book_search_target').resolve(book,file,row,1)
    if missing then assert(not bound.position)
    elseif not bound.position then navigation_diagnostic='bind_failed';error('bind_failed',0) end
    local reported=false
    local report_code='other'
    local translate=require('weread.lib.i18n').tr
    local known_reports={
        [translate('Could not locate this search result in the original text. Try downloading the chapter again.')]='locate_failed',
        [translate('Reading position is temporarily unavailable. Please try again shortly.')]='position_unavailable',
        [translate('Reading position opened, but it could not be saved. Check storage before continuing.')]='save_failed',
    }
    local show_info=plugin.showInfo
    function plugin:showInfo(message,...)
        reported=true;report_code=known_reports[message] or 'other'
        return show_info(self,message,...)
    end
    local source_opened=false
    local open_source=plugin.openSourcePosition
    function plugin:openSourcePosition(...)
        source_opened=true
        return open_source(self,...)
    end
    -- Count the available actions before hits; either cursor may be parked.
    local prefix=0
    local actions={['Load more results']=true,['Search downloaded chapters']=true,
        ['Search from current chapter']=true,['Continue original search']=true,
        ['Search from another chapter']=true,['Return to previous search']=true,
        ['Search results may be incomplete for this book.']=true,
        ['Search limit reached; results may be incomplete.']=true}
    for _i,item in ipairs(owner.menu.item_table) do
        local is_action=false
        for label in pairs(actions) do if item.text==translate(label) then is_action=true;break end end
        if not is_action then break end
        prefix=prefix+1
    end
    local item=assert(owner.menu.item_table[index+prefix]);phase='navigate';owner.menu:onMenuSelect(item)
    local cancelled=false
    if missing then
        wait(function() return owner.navigation and owner.navigation.confirm end)
        local confirm=owner.navigation.confirm
        assert(download_counters[0]==0);confirm.cancel_callback();UI:close(confirm)
        assert(not owner.navigation and download_counters[0]==0);cancelled=true
        owner.menu:onMenuSelect(item)
        wait(function() return owner.navigation and owner.navigation.confirm end)
        assert(download_counters[0]==0);confirm=owner.navigation.confirm
        download_counters[5]=1;confirm.ok_callback()
    end
    wait(function()
        if missing then
            local current=require('apps/reader/readerui').instance
            if current and current.weread and current~=reader then reader=current;plugin=current.weread end
        end
        local held=plugin.progress_sync and plugin.progress_sync:current_source_target()
        if owner.navigation and owner.navigation.confirm then navigation_diagnostic='confirm'
        elseif owner.navigation then navigation_diagnostic='working'
        elseif plugin.source_navigation and plugin.source_navigation.state=='ready' then navigation_diagnostic=held and 'ready_target' or 'ready_no_target'
        elseif source_opened then navigation_diagnostic='source_opened'
        elseif reported then navigation_diagnostic=report_code
        else navigation_diagnostic='inactive' end
        return not owner.navigation and plugin.source_navigation and plugin.source_navigation.state=='ready'
            and held and held.chapter_uid==input.chapter and held.chapter_offset==target.chapter_offset
    end,missing and 90 or 15)
    download_counters[5]=0
    assert(reader.document:isXPointerInCurrentPage(assert(plugin.progress_sync.source_anchor).xpointer))
    assert(not plugin.progress_sync.verified and not plugin.read_report.job and counters[2]==0)
    if input.current_fallback then
        local expected=input.selected_resume and 4 or input.early_resume and 3 or 2
        assert(counters[0]==expected and counters[1]==expected)
    end
    wait(function() for _i,pid in ipairs(workers) do if not require('ffi/util').isSubProcessDone(pid) then return false end end;return true end)
    local value={result='PASS',native_menu=true,search_result_verified=true,source_navigation=true,
        workers_reaped=true,account_gets=tonumber(counters[0]),search_gets=tonumber(counters[1]),denied_requests=tonumber(counters[2])}
    if missing then
        local point=assert(plugin.progress_sync:current_source_target())
        local snapshot=assert(Source.document_metadata(reader.document,input.book,point.chapter_uid,point.render_path))
        assert(snapshot.record.raw_sha256==require('weread.lib.crypto').sha256_hex(input.source))
        local stored=assert(plugin.settings:get_book(input.book))
        assert(stored.cached_chapters[input.chapter]==reader.document.file and reader.document.file~=file)
        assert(download_counters[6]==0 and download_counters[1]>0 and download_counters[2]>0 and download_counters[3]>0)
    end
    if catalog_missing then
        local stored=assert(plugin.settings:get_book(input.book))
        assert(type(Content.load_catalog_cache(plugin.client,plugin.settings,stored))=='table')
        assert(type(plugin.library_db:getChapters(input.book))=='table')
        assert(download_counters[6]==0 and download_counters[1]>0 and download_counters[2]>0 and download_counters[3]==0)
        value.catalog_restored=true;value.catalog_gets=tonumber(download_counters[1]);value.catalog_read_posts=tonumber(download_counters[2])
    end
    if missing or catalog_missing then
        local current_cookies=plugin.settings:get('cookies',{})
        local lfs=require('libs/libkoreader-lfs')
        local function audit(dir)
            for entry in lfs.dir(dir) do
                if entry~='.' and entry~='..' and not (dir==home and entry=='plugins') then
                    local path=dir..'/'..entry;local stat=assert(lfs.symlinkattributes(path))
                    if stat.mode=='directory' then audit(path) else
                        assert(stat.mode=='file' and stat.size<=16*1024*1024)
                        local f=assert(io.open(path,'rb'));local bytes=f:read('*a');f:close()
                        for _i,cookies in ipairs({input.cookies,current_cookies}) do
                            for key,secret in pairs(cookies) do
                                if key~='wr_vid' and type(secret)=='string' and #secret>=8 then assert(not bytes:find(secret,1,true)) end
                            end
                        end
                    end
                end
            end
        end
        audit(home)
        value.credential_audit=true
        if missing then
            value.download_confirmed=true;value.cancel_without_download=cancelled;value.downloaded_source_verified=true
            value.download_gets=tonumber(download_counters[1]);value.catalog_posts=tonumber(download_counters[2])
            value.content_posts=tonumber(download_counters[3])
        end
    end
    return value
end)
local failure_detail='unknown'
if not ok and counters then
    if counters[2]>0 then
        local kinds={[1]='blocked_catalog',[2]='blocked_policy',[3]='blocked_search',[4]='blocked_other'}
        failure_detail=kinds[tonumber(counters[3])] or 'blocked'
    elseif download_counters[6]>0 then failure_detail='http_failed'
    elseif download_counters[2]==0 then failure_detail='no_catalog'
    elseif counters[1]==0 then failure_detail='no_search'
    else failure_detail='after_search' end
end
print('\nWEREAD_OWNER_BOOK_SEARCH_UI='..json.encode(ok and result or {result='UNVERIFIED',phase=phase,
    navigation_diagnostic=navigation_diagnostic,failure_detail=failure_detail,full_diagnostic=full_diagnostic}))
os.exit(ok and result.result=='PASS' and 0 or 1)
