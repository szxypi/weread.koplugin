-- Actual PluginLoader, FileManager/ReaderUI, native button and source navigator.
-- Private input and diagnostics use anonymous pipes; profiles must be tmpfs.
require('ffi').log=function() end
require('setupkoenv')
local ffi,json=require('ffi'),require('json');require('ffi/posix_h')
local mode=arg[1]
local report={result='UNVERIFIED',mode=mode,phase='init',failed_line=0,requests=0,located=0,buttons=0,
    native_filemanager=false,native_reader=false,archive_worker=false,heartbeat=false,exact_targets=false,
    workers_reaped=false,credential_audit=false,source_files=0,screenshots=0}
local descriptors,workers={},{};local counters,memory,plugin,reader,latest_cookies
local downloading=false
local ok,reason=pcall(function()
    local home=assert(os.getenv('KO_HOME'));assert(home:match('^/dev/shm/weread%-marknav%-[%w_]+/profile$'))
    assert(mode=='live' or mode=='reopen')
    local raw=assert(io.stdin:read(12*1024*1024+1));assert(#raw<=12*1024*1024)
    local input=json.decode(raw);assert(type(input.chapters)=='table' and #input.chapters>0 and #input.chapters<=8)
    downloading=input.download_missing==true;assert(downloading==(os.getenv('WEREAD_NOTE_DOWNLOAD')=='1'))
    if downloading then
        assert(type(input.cookies)=='table' and input.cookies.wr_vid == input.owner);latest_cookies=input.cookies
        for _i,key in ipairs({'missing_cache','download_confirmed','cancel_zero_requests','downloaded_source_verified','no_data_posts'}) do report[key]=false end
        for _i,key in ipairs({'confirmations','downloaded_chapters','http_gets','catalog_posts','content_posts','forbidden_requests','http_failures'}) do report[key]=0 end
    end
    local thoughts=input.variant=='thoughts';assert(thoughts==(os.getenv('WEREAD_MARKNAV_VARIANT')=='thoughts'))
    local bookmarks=input.variant=='bookmarks';assert(bookmarks==(os.getenv('WEREAD_MARKNAV_VARIANT')=='bookmarks'))
    local personal=os.getenv('WEREAD_PERSONAL_DISPLAY')=='1';assert(not personal or not thoughts and not downloading)
    if personal then
        report.personal_display=false;report.personal_native_text=false;report.personal_spans=0
        report.personal_position_notes_unchanged=false;report.personal_file_unchanged=false
    end
    local synthetic=os.getenv('WEREAD_MARKNAV_SYNTHETIC')=='1'
    local no_catalog=input.no_catalog==true
    local partial_book=input.partial_book==true
    local retained_copy=input.retained_copy==true
    local retained_choice=input.retained_choice==true
    if partial_book then report.partial_offline_reopen=false;report.partial_replacement_preserved=false end
    local checkpoint=input.checkpoint
    assert(checkpoint==os.getenv('WEREAD_NOTE_CHECKPOINT'))
    if checkpoint then
        assert((checkpoint=='standard' or checkpoint=='selected') and synthetic and not downloading
            and not personal and not partial_book)
        report.checkpoint_verified,report.unmatched_note_preserved,report.checkpoint_entry=false,false,false
    end
    assert(not (no_catalog or partial_book or retained_copy) or synthetic and not downloading and not personal)
    assert(not retained_choice or retained_copy)
    assert((input.synthetic==true)==synthetic)
    if synthetic then assert(input.owner=='900000' and (input.book_id=='900001' or input.book_id=='CB_SyntheticNotes')) end
    G_defaults=require('luadefaults'):open();G_reader_settings=require('luasettings'):open(home..'/settings.reader.lua')
    G_reader_settings:saveSetting('language','zh_CN');G_reader_settings:saveSetting('flash_ui',false)
    G_reader_settings:saveSetting('color_rendering',false);G_reader_settings:saveSetting('extra_plugin_paths',{home..'/plugins'})
    require('gettext').changeLang('zh_CN')
    local Device=require('device');require('document/canvascontext'):init(Device)
    local screen_shot=Device.screen.shot
    Device.screen.shot=function(self,path)
        assert(synthetic and os.getenv('WEREAD_MARKNAV_SHOTS') and type(path)=='string'
            and path:sub(1,#os.getenv('WEREAD_MARKNAV_SHOTS')+1)==os.getenv('WEREAD_MARKNAV_SHOTS')..'/')
        report.screenshots=report.screenshots+1;return screen_shot(self,path)
    end
    local function shot(name)
        if synthetic and os.getenv('WEREAD_MARKNAV_SHOTS') then Device.screen:shot(os.getenv('WEREAD_MARKNAV_SHOTS')..'/'..mode..'-'..name..'.png') end
    end
    local link_up=downloading and mode=='live'
    local Network=require('ui/network/manager');Network.isOnline=function() return link_up end;Network.isConnected=Network.isOnline
    package.path=home..'/plugins/weread.koplugin/?.lua;'..package.path
    pcall(ffi.cdef,'int memfd_create(const char *, unsigned int); void *mmap(void *, unsigned long, int, int, int, long); int munmap(void *, unsigned long);')
    local function anonymous(data)
        local fd=tonumber(ffi.C.memfd_create('weread-mark-navigation',1));assert(fd>=0);descriptors[#descriptors+1]=fd
        local bytes='return '..require('dump')(data,nil,true);local offset=0
        while offset<#bytes do local n=tonumber(ffi.C.write(fd,ffi.cast('const char *',bytes)+offset,#bytes-offset));assert(n>0);offset=offset+n end
        return '/proc/self/fd/'..fd
    end
    local cookies=latest_cookies or (checkpoint and {wr_vid = input.owner, wr_skey = 'XXXcheckpoint-cookie'}) or {}
    local auth={auth_schema_version=1,auth_epoch=1,account={user_vid=input.owner,name=''},cookies=cookies,api_key=''}
    local auth_path=anonymous(auth)
    local Settings=require('weread.lib.settings');local new=Settings.new
    function Settings:new()
        local value=new(self);assert(not value.mock_endpoint)
        if downloading and synthetic then
            assert(type(input.mock_endpoint)=='string' and input.mock_endpoint:match('^http://127%.0%.0%.1:%d+$'))
            value.mock_endpoint=input.mock_endpoint
        end
        local flush=value.store.flush
        value.store.flush=function(store,...)
            local held={};local secrets={'account','cookies','api_key','wr_ticket','wr_wrpa','device_fingerprint'}
            for _i,key in ipairs(secrets) do held[key]=store.data[key];store.data[key]=nil end
            local result={pcall(flush,store,...)}
            for _i,key in ipairs(secrets) do store.data[key]=held[key] end
            if downloading then latest_cookies=held.cookies end
            assert(result[1]);return unpack(result,2)
        end
        for key,item in pairs(auth) do value.store:saveSetting(key,key=='cookies' and latest_cookies or item) end
        value.settings_file=auth_path
        local sync=value:get('sync');sync.pull_on_open=false;sync.upload_on_close=false;sync.upload_interval_minutes=0;value:set('sync',sync)
        local reporting=value:get('read_report');reporting.enabled=false;value:set('read_report',reporting)
        local cache=value:get('cache');cache.download_book_images=false;cache.download_underlines_and_thoughts=false;cache.auto_prefetch_next_chapter=false;value:set('cache',cache)
        return value
    end
    memory=ffi.C.mmap(nil,4096,3,0x21,-1,0);assert(memory~=ffi.cast('void *',-1));counters=ffi.cast('int *',memory)
    local navigation_reason,dom_reason,dom_phase,active_anchor
    local extracted,full_match,prefix_match=0,false,false
    local actual_contains_expected,expected_contains_actual,same_byte_length,same_first_scalar,same_last_scalar=false,false,false,false,false
    local Navigation=require('weread.lib.source_navigation');local finish_navigation=Navigation._finish
    function Navigation:_finish(job,position,why)
        if not position then navigation_reason=why end
        return finish_navigation(self,job,position,why)
    end
    local SourceDom=require('weread.lib.source_dom');local open_dom=SourceDom.open_prepared
    function SourceDom.open_prepared(...)
        local index,why=open_dom(...)
        if not index then dom_reason=why;return index,why end
        local locate=index.locate_anchor
        local endpoints=index._endpoints
        local page_checkpoint=index._page_checkpoint
        local extract=index._extract
        index._extract=function(self,...)
            local text=extract(self,...)
            if dom_phase=='verification' and active_anchor then
                extracted=extracted+1
                local normalized=SourceDom.normalize(text)
                if extracted==1 then
                    full_match=normalized==active_anchor.text
                    actual_contains_expected=normalized:find(active_anchor.text,1,true)~=nil
                    expected_contains_actual=#normalized>0 and active_anchor.text:find(normalized,1,true)~=nil
                    same_byte_length=#normalized==#active_anchor.text
                    local function scalars(value)
                        local first,last
                        for scalar in value:gmatch('[%z\1-\127\194-\244][\128-\191]*') do first=first or scalar;last=scalar end
                        return first,last
                    end
                    local actual_first,actual_last=scalars(normalized);local expected_first,expected_last=scalars(active_anchor.text)
                    same_first_scalar=actual_first~=nil and actual_first==expected_first
                    same_last_scalar=actual_last~=nil and actual_last==expected_last
                elseif extracted==2 then
                    prefix_match=normalized==require('weread.lib.protocol').utf8_substr(active_anchor.text,active_anchor.point_offset)
                end
            end
            return text
        end
        index._endpoints=function(self,...)
            dom_phase='endpoints'
            local a,b,c=endpoints(self,...)
            dom_phase='verification'
            return a,b,c
        end
        index._page_checkpoint=function(self,...)
            dom_phase='checkpoint'
            local value=page_checkpoint(self,...)
            dom_phase='endpoints'
            return value
        end
        index.locate_anchor=function(self,anchor)
            dom_phase='verification';active_anchor=anchor;extracted,full_match,prefix_match=0,false,false
            local point,reason_=locate(self,anchor)
            if not point then dom_reason=reason_ end
            return point,reason_
        end
        return index,why
    end
    local Client=require('weread.lib.client')
    if downloading then
        local fixtures=assert(debug.getinfo(1,'S').source:match('^@(.*/)'))
        local gate=dofile(fixtures..'note_download_transport.lua'):new(input,mode,counters,tonumber(ffi.C.getpid()))
        gate:install(Client)
        if synthetic then
            local guarded=Client.request
            function Client:request(options)
                if counters[9]==1 and tonumber(ffi.C.getpid())~=gate.parent and gate:classify(self,options)==1 then
                    counters[9]=2
                    require('socket').sleep(20)
                    error('interrupted catalog worker was not cancelled',0)
                end
                return guarded(self,options)
            end
        end
    else
        Client.request=function(_,options)
            if checkpoint and counters[7]==1 and options.sensitive==true and not options.body
                and options.url==require('weread.lib.protocol').reader_url(input.book_id) then
                counters[7]=2
                return '',503,{}
            end
            counters[0]=counters[0]+1
            error('all network requests forbidden',0)
        end
    end
    local Worker=require('weread.lib.memory_worker');local start=Worker.start
    function Worker:start(...)
        local result={start(self,...)}
        if self.job then workers[#workers+1]={pid=self.job.pid,runner=self.runner};report.archive_worker=true end
        return unpack(result)
    end
    local Loader=require('pluginloader');Loader.enabled_plugins,Loader.disabled_plugins,Loader.loaded_plugins={},{},{}
    for _i,entry in ipairs(Loader:_discover()) do if entry.name=='weread' then Loader:_load{entry} end end
    assert(#Loader.enabled_plugins==1)
    local FM=require('apps/filemanager/filemanager');FM:showFiles(home);plugin=assert(FM.instance.weread)
    report.native_filemanager=not plugin.ui.document
    local UI,socket=require('ui/uimanager'),require('socket')
    local tr=require('weread.lib.plugin_util').tr
    local resume_unavailable=tr('Reading position is temporarily unavailable. Please try again shortly.')
    local function tick() UI:setInputTimeout(0);UI:handleInput();socket.sleep(.005) end
    local function wait(predicate,seconds,on_timeout)
        local deadline=socket.gettime()+(seconds or 75)
        while not predicate() do
            local top=on_timeout and UI:getTopmostVisibleWidget()
            if top and (top.text==tr('Could not locate this highlight in the original text. Try downloading the chapter again.')
                or top.text==tr('Could not locate this thought quote in the original text. Try downloading the chapter again.')
                or top.text==resume_unavailable) then
                on_timeout();error('navigation unavailable',0)
            end
            if socket.gettime()>=deadline then if on_timeout then on_timeout() end;error('navigation deadline',0) end
            tick()
        end
    end
    local Content=require('weread.lib.content');local Source=require('weread.lib.position_source');local Identity=require('weread.lib.book_file_identity')
    local id=input.book_id;local book=plugin.settings:get_book(id)
    local extra_uid='5'
    local plan_store,plan_revision,plan_slot
    local function unchanged_plan()
        return assert(plan_store:read(id,function() return true end,plan_slot)).revision==plan_revision
    end
    if checkpoint then
        plan_store=require('weread.lib.native_direct_batch_plan'):new(
            plugin.library_db,assert(plugin.settings:get_auth_scope()),checkpoint)
    end
    local prior={book_id=id,chapter_uid='1',chapter_offset=19,percent=12}
    local function seed_pending(record)
        record.pending_upload_account=plugin.library_db:accountKey()
        record.pending_upload_reason='synthetic_pending'
        record.pending_upload_position=prior
        record.last_local_position=prior
    end
    local function pending_preserved()
        local saved=assert(plugin.settings:get_book(id))
        assert(saved.pending_upload_account==plugin.library_db:accountKey()
            and saved.pending_upload_reason=='synthetic_pending')
        for key,value in pairs(prior) do
            assert(saved.pending_upload_position[key]==value and saved.last_local_position[key]==value)
        end
        return saved
    end
    if mode=='live' and downloading then
        book={book_id=id,bookId=id,title='所选书籍',bookVersion=0,cached_chapters={},chapters={}}
        local books=plugin.settings:get('books',{});books[id]=book;plugin.settings:set('books',books);plugin.settings:flush()
        assert(not plugin:bookRecordHasDownload(book));report.missing_cache=true
        assert(require('weread.lib.my_cloud_marks_store'):new(plugin.library_db,plugin.client,thoughts and 'thoughts' or nil):write(input.model))
    elseif mode=='live' then
        local chapters,bodies,sources={},{},{}
        book={book_id=id,bookId=id,title='所选书籍',bookVersion=checkpoint and no_catalog and 7 or 0,cached_chapters={}}
        for index,sample in ipairs(input.chapters) do
            local uid=sample.chapter_uid;chapters[index]={chapterUid=uid,chapterIdx=index,title='章节 '..index,wordCount=1000}
            local format=sample.format or 'web_xhtml'
            assert(format=='web_xhtml' or format=='web_txt')
            bodies[uid]=format=='web_txt' and Content.txt_to_xhtml(sample.raw) or sample.raw
            sources[uid]=assert(Source.capture(book,chapters[index],sample.raw,format))
        end
        if not no_catalog then
            book.chapters=chapters
            if partial_book then
                book.chapters={chapters[1],chapters[2],{chapterUid='3',chapterIdx=3,title='未下载章节',wordCount=1000}}
            end
        end
        if checkpoint then
            local Plan=require('weread.lib.native_direct_batch_plan')
            local missing={chapterUid='3',chapterIdx=3,title='未完成的合成章节',wordCount=1000}
            local extra={chapterUid=extra_uid,chapterIdx=5,title='用于离线入口的合成章节',wordCount=1000}
            local selection={chapters[1],chapters[2],extra,missing}
            book.chapters=checkpoint=='selected'
                and {chapters[1],{chapterUid='4',chapterIdx=4,title='未选择章节'},chapters[2],extra,missing} or selection
            local candidate=assert(Plan.standard_catalog(id,book.bookVersion,selection))
            local lease=assert(require('weread.lib.book_operation').prepare(Content.book_resolved_dir(plugin.settings,id,book)))
            if no_catalog then plan_slot=assert(plan_store:catalogSlot(candidate)) end
            local record=assert(plan_store:begin(candidate,nil,nil,function() return true end,plan_slot))
            plan_revision=record.revision
            local marker=checkpoint=='selected'
                and require('weread.lib.crypto').sha256_hex(plan_store.account..':'..candidate.reading_digest)
            local workspace=assert(Content.open_full_download_workspace(plugin.settings,book,marker,nil,nil,plan_slot))
            workspace.checkpoint_scope=assert(plan_store:checkpointScope(record))
            assert(Content.save_full_download_css(workspace,''))
            if no_catalog then assert(Content.save_download_catalog(workspace,book.chapters,true)) end
            for index,chapter in ipairs(chapters) do
                local uid=chapter.chapterUid
                local source=assert(Content.store_position_source(workspace,book,chapter,sources[uid]))
                assert(Content.save_full_download_chapter(workspace,chapter,index,bodies[uid],book.bookVersion,source))
            end
            local extra_source=assert(Source.capture(book,extra,input.chapters[1].raw,input.chapters[1].format))
            extra_source=assert(Content.store_position_source(workspace,book,extra,extra_source))
            assert(Content.save_full_download_chapter(workspace,extra,3,bodies['1'],book.bookVersion,extra_source))
            lease:release()
            if no_catalog then book.chapters=nil else assert(plugin.library_db:putChapters(id,book.chapters)) end
            assert(not plugin:bookRecordHasDownload(book))
        elseif partial_book then
            book.cached_full_book=assert(Content.save_book_epub(plugin.settings,book,{chapters[1]},bodies,
                'navigation-primary',{},nil,nil,Identity.capture(book),sources))
            book.cached_file=assert(Content.save_book_epub(plugin.settings,book,chapters,bodies,
                'navigation-alternate',{},nil,nil,Identity.capture(book),sources))
            report.source_files=2
        elseif retained_copy then
            for index,chapter in ipairs(chapters) do
                local path=assert(Content.save_book_epub(plugin.settings,book,{chapter},bodies,'navigation-retained-'..index,
                    {},nil,nil,Identity.capture(book),sources))
                assert(require('weread.lib.chapter_cache_claim').retained_single(book,path)==chapter.chapterUid)
                if retained_choice then
                    local uid=chapter.chapterUid
                    local altered=bodies[uid]:gsub('</body>','<p>另一份保存副本保留了同一处引用。</p></body>',1)
                    assert(altered~=bodies[uid])
                    local source=assert(Source.capture(book,chapter,altered,'web_xhtml'))
                    local alternate=assert(Content.save_book_epub(plugin.settings,book,{chapter},{[uid]=altered},
                        'navigation-other-'..index,{},nil,nil,Identity.capture(book),{[uid]=source}))
                    assert(alternate~=path and require('weread.lib.chapter_cache_claim').retained_single(book,alternate)==uid)
                end
            end
            local replacements,updated_sources={},{}
            for _i,chapter in ipairs(chapters) do
                local uid=chapter.chapterUid
                local replacement='<html><body><p>新下载的章节内容 '..uid..'</p></body></html>'
                replacements[uid]=replacement
                updated_sources[uid]=assert(Source.capture(book,chapter,replacement,'web_xhtml'))
            end
            book.cached_full_book=assert(Content.save_book_epub(plugin.settings,book,chapters,replacements,'navigation-current',
                {},nil,nil,Identity.capture(book),updated_sources))
            report.source_files=#chapters*(retained_choice and 2 or 1)+1
        else
            book.cached_full_book=Content.save_book_epub(plugin.settings,book,chapters,bodies,'navigation-full',{},nil,nil,Identity.capture(book),sources)
            report.source_files=1
            for index,chapter in ipairs(chapters) do
                local path=Content.save_book_epub(plugin.settings,book,{chapter},bodies,'navigation-'..index,{},nil,nil,Identity.capture(book),sources)
                book.cached_chapters[tostring(chapter.chapterUid)]=path;report.source_files=report.source_files+1
            end
        end
        if no_catalog then
            seed_pending(book)
        else
            assert(Content.save_catalog_cache(plugin.client,plugin.settings,book,book.chapters))
            if partial_book or retained_copy then
                seed_pending(book)
                book.home_recent_at,book.home_recent_account=os.time(),plugin.library_db:accountKey()
            end
        end
        local books=plugin.settings:get('books',{});books[id]=book;plugin.settings:set('books',books);plugin.settings:flush()
        assert(require('weread.lib.my_cloud_marks_store'):new(plugin.library_db,plugin.client,thoughts and 'thoughts' or nil):write(input.model))
    elseif downloading or checkpoint then
        assert(book and not book.cached_full_book and type(book.cached_chapters)=='table')
        if checkpoint then
            local records=assert(plan_store:list(function() return true end,id))
            assert(#records==1)
            plan_revision,plan_slot=records[1].revision,records[1].slot
        end
        report.source_files=#input.chapters
    else
        assert(book and book.cached_full_book)
        report.source_files=partial_book and 2 or #input.chapters*(retained_choice and 2 or 1)+1
    end
    if mode=='reopen' and (no_catalog or partial_book) then
        local hint=assert(book.unindexed_resume)
        local path=assert(partial_book and book.cached_file or book.cached_chapters[hint.chapter_uid])
        local saved=assert(io.open(home..'/offline-note-xpointer','rb'))
        local xpointer=assert(saved:read(4096));assert(saved:close())
        local Reader=require('apps/reader/readerui')
        if partial_book then
            plugin:showHome()
            local view=assert(plugin.shelf_view)
            local row
            for _,item in ipairs(view.books) do if item.bookId==id then row=item;break end end
            UI:forceRePaint()
            view.on_select(assert(row,'the offline note was missing from Home'))
        else assert(plugin:startBookReading(book)) end
        wait(function()
            local active=Reader.instance
            return active and active.document and active.document.file==path and active.weread
                and active.weread.progress_sync.file_resume
        end)
        local active=assert(Reader.instance)
        plugin=active.weread
        assert(plugin.progress_sync.file_resume.local_only and active.document:isXPointerInCurrentPage(xpointer))
        pending_preserved()
        if partial_book then report.partial_offline_reopen=true end
        active:onClose(false);FM:showFiles(home);plugin=assert(FM.instance.weread)
        book=assert(plugin.settings:get_book(id))
    end
    if mode=='reopen' and not checkpoint and not downloading and not partial_book then
        book.cached_chapters={};book.cached_file=nil
        local books=plugin.settings:get('books',{});books[id]=book;plugin.settings:set('books',books);plugin.settings:flush()
    end
    if checkpoint and not no_catalog and mode=='live' then
        local Reader=require('apps/reader/readerui')
        local detail=assert(plugin:showBookMenu(book))
        local function check_list()
            wait(function() return plugin._saved_chapter_menu~=nil end)
            local menu=plugin._saved_chapter_menu
            assert(#menu.item_table==3 and menu.item_table[1].chapter_id=='1' and menu.item_table[2].chapter_id=='2'
                and menu.item_table[3].chapter_id==extra_uid)
            for _,item in ipairs(menu.item_table) do assert(item.mandatory==tr('Saved text')) end
            assert(not Reader.instance and not next(assert(plugin.settings:get_book(id)).cached_chapters))
            UI:close(menu)
        end
        local list_button
        for _,button in ipairs(detail._action_buttons) do
            if button.text==tr('Downloaded chapters') then list_button=button;break end
        end
        assert(list_button):onTapSelectButton()
        check_list()
        detail._footer_actions[3].callback()
        check_list()
        local connected=Network.isConnected
        Network.isConnected=function() return true end
        counters[7]=1
        detail._footer_actions[3].callback()
        check_list()
        assert(counters[7]==2 and not plugin.book_reading_context)
        Network.isConnected=connected
        detail._footer_actions[2].callback()
        wait(function() return plugin._chapter_list_view~=nil end)
        local catalog=plugin._chapter_list_view
        local notice
        local show=plugin.showInfo
        plugin.showInfo=function(_,message) notice=message end
        catalog.on_select(book.chapters[#book.chapters])
        wait(function() return notice~=nil end)
        assert(notice==tr('This chapter is not saved on this device. Connect to download it.')
            and not plugin.downloader._active_job and not Reader.instance)
        plugin.showInfo=show

        Network.isConnected=function() return true end
        for _,chapter in ipairs(book.chapters) do
            if chapter.chapterUid==extra_uid then catalog.on_select(chapter);break end
        end
        wait(function() return Reader.instance and Reader.instance.weread end)
        Network.isConnected=connected
        local active=Reader.instance
        assert(Source.read_document(active.document,id,extra_uid) and unchanged_plan() and counters[0]==0)
        active:onClose(false);FM:showFiles(home);plugin=assert(FM.instance.weread)
        book=assert(plugin.settings:get_book(id))
        report.checkpoint_entry=true
    end
    local preserve_pending=no_catalog or partial_book or retained_copy
    if no_catalog then
        assert(not book.chapters and not plugin.library_db:getChapters(id)
            and not Content.load_catalog_cache(plugin.client,plugin.settings,book))
    end
    if preserve_pending then pending_preserved() end
    local check_report_handoff=synthetic and no_catalog and not checkpoint
    local time_report_receipt
    if check_report_handoff and mode=='reopen' then
        assert(plugin.source_dispatch:pending(id),'the unfinished reading report did not survive reopening')
    end
    local Target=require(thoughts and 'weread.lib.my_thought_target' or bookmarks and 'weread.lib.my_bookmark_target' or 'weread.lib.my_mark_target')
    local function note_id(row) return thoughts and row.reviewId or row.bookmarkId end
    local expected={}
    for _i,sample in ipairs(input.chapters) do
        for index,row in ipairs(sample.rows) do
            local target=assert(Target.project(sample.raw,id,sample.chapter_uid,row,sample.format))
            assert(target.chapter_offset==sample.targets[index].chapter_offset and target.raw_sha256==sample.targets[index].raw_sha256)
            expected[note_id(row)]=target
        end
    end
    local entries={}
    for _i,row in ipairs(thoughts and input.model.reviews or input.model.updated) do if expected[note_id(row)] then entries[#entries+1]=row end end
    assert(#entries>0)
    if mode=='reopen' then local reversed={};for index=#entries,1,-1 do reversed[#reversed+1]=entries[index] end;entries=reversed end
    report.phase='navigate'
    local downloaded,previous_uid={}
    local function file_bytes(path) local f=assert(io.open(path,'rb'));local bytes=f:read('*a');f:close();return bytes end
    for _i,row in ipairs(entries) do
        local requests_before=tonumber(counters[0]);local uid=tostring(row.chapterUid)
        local history,cross_return
        if synthetic and partial_book and mode=='live' and uid=='2' and previous_uid~='2' then
            local source=assert(reader)
            source.rolling:onGotoPage(2);UI:forceRePaint()
            cross_return={path=source.document.file,page=source.document:getCurrentPage(),xpointer=source.rolling.xpointer}
        end
        if synthetic and partial_book and _i==2 then
            assert(reader and previous_uid==uid)
            reader.rolling:onGotoPage(1);UI:forceRePaint()
            history={reader=reader,page=reader.document:getCurrentPage(),location=reader.link:getCurrentLocation(),
                count=#reader.link.location_stack}
        end
        local before_publication
        local old_copy=checkpoint and assert(plugin.settings:get_book(id)).cached_chapters[uid]
        if not reader and no_catalog and checkpoint and mode=='live' then
            assert(require('weread.ui.notebook_catalog').show(plugin))
            local notebook=assert(plugin._notebook_owner)
            wait(function() return not notebook.context end)
            local browse
            for _,item in ipairs(notebook.menu.item_table) do if item.text==tr('Browse saved notes by book') then browse=item;break end end
            notebook.menu:onMenuSelect(assert(browse))
            wait(function() return not notebook.context end)
            local books=assert(notebook.menu._shelf_popup)
            local entry
            for _,item in ipairs(books.item_table) do if item.notebook_id==id then entry=item;break end end
            books:onMenuSelect(assert(entry))
            local label=tr(thoughts and 'My cloud thoughts' or bookmarks and 'My cloud bookmarks' or 'My cloud highlights')
            local choice
            for _,buttons in ipairs(assert(books._shelf_popup).buttons) do
                if buttons[1].text:sub(1,#label)==label then choice=buttons[1];break end
            end
            assert(choice).callback()
            wait(function() return notebook.child and notebook.child==plugin._my_marks_owner end)
            assert(counters[0]==requests_before)
        elseif not reader and no_catalog then
            assert(require('weread.ui.notebook_catalog').show(plugin))
            local notebook=assert(plugin._notebook_owner)
            wait(function() return not notebook.context end)
            local search_action
            for _,item in ipairs(notebook.menu.item_table) do
                if item.text==tr('Search all saved notes') then search_action=item;break end
            end
            notebook.menu:onMenuSelect(assert(search_action))
            local input_dialog=assert(notebook.menu._shelf_popup)
            input_dialog:setInputText(require('weread.lib.protocol').utf8_substr(thoughts and row.content or row.markText,14))
            input_dialog.buttons[1][2].callback()
            wait(function() return not notebook.note_search_job end)
            local results=assert(notebook.menu._shelf_popup)
            local match
            for _,item in ipairs(results.item_table) do
                if item.saved_note_id==note_id(row) and item.saved_book_id==id then match=item;break end
            end
            results:onMenuSelect(assert(match,'saved note was missing from the notebook search'))
            wait(function() return not results.saved_note_open end)
            assert(results._shelf_popup==plugin._my_marks_menu and counters[0]==requests_before,
                'opening the saved notebook result fetched data or replaced its source')
        elseif not reader then
            plugin:showBookMenu(book)
            local detail=assert(plugin._book_detail_view);local entry
            for _j,button in ipairs(detail._action_buttons) do if button.text==tr(thoughts and 'My cloud thoughts' or bookmarks and 'My cloud bookmarks' or 'My cloud highlights') then entry=button end end
            assert(entry);entry.callback()
            wait(function() return not plugin._my_marks_loading_source end)
        else
            assert(require('weread.ui.my_cloud_marks').show(plugin,id,thoughts and 'thoughts' or bookmarks and 'bookmarks' or nil))
            wait(function() return not plugin._my_marks_loading_source end)
        end
        local owner=assert(plugin._my_marks_owner);assert(not owner.context)
        local menu=owner.menu;local index
        for at,item in ipairs(menu.item_table) do if item.my_note_id==note_id(row) then index=at end end
        assert(index)
        if not menu._shelf_popup then
            menu:onGotoPage(menu:getPageNumber(index));menu:onMenuSelect(menu.item_table[index])
        end
        UI:forceRePaint()
        local popup=assert(menu._shelf_popup);local button=assert(popup.button_table:getButtonById(thoughts and 'open_thought_quote' or bookmarks and 'open_bookmark' or 'open_highlight'))
        if _i==1 then shot('highlight') end
        local delayed_report,report_job,report_task
        if check_report_handoff and mode=='live' and reader and not time_report_receipt then
            local origin=assert(plugin.progress_sync:current_source_target())
            if origin.chapter_uid==uid then
                time_report_receipt=assert(plugin.source_dispatch:begin(id,{book_id=id,chapter_uid=uid,
                    chapter_idx=row.chapterIdx,chapter_offset=origin.chapter_offset,percent=12},origin,'time'))
                delayed_report=plugin.read_report
                report_task=function() end
                delayed_report.task=report_task
                delayed_report._child_report=function() socket.sleep(25);return {accepted=false} end
                assert(delayed_report:_start_job(id,false,delayed_report.generation,report_task,nil,nil,time_report_receipt))
                delayed_report._child_report=nil
                report_job=assert(delayed_report.job)
            end
        end
        if partial_book and mode=='live' and uid=='2' and not report.partial_replacement_preserved then
            local first_reader=assert(reader)
            local first_document=first_reader.document
            local first_page=first_document:getXPointer()
            local path=assert(plugin.settings:get_book(id)).cached_file
            assert(first_document.file~=path)
            local client,decode=plugin.client,plugin.client.json_decode
            local replaced,attempted
            local open=plugin.openFile
            plugin.openFile=function(self,...)
                attempted=true
                return open(self,...)
            end
            function client:json_decode(payload)
                local value=decode(self,payload)
                if type(value)=='table' and value.file==path and value.position then
                    local bytes=file_bytes(path)
                    assert(os.rename(path,path..'.verified'))
                    local output=assert(io.open(path,'wb'));assert(output:write(bytes));assert(output:close())
                    replaced=true
                    self.json_decode=decode
                end
                return value
            end
            button:onTapSelectButton()
            wait(function() return replaced and not owner.navigation end)
            plugin.openFile=open
            assert(not attempted and require('apps/reader/readerui').instance==first_reader
                and first_reader.document==first_document and first_document:getXPointer()==first_page,
                'the note opened an EPUB that was replaced during handoff')
            pending_preserved()
            assert(os.rename(path..'.verified',path))
            local notice=UI:getTopmostVisibleWidget()
            assert(notice and notice~=popup);UI:close(notice)
            local cleanup=plugin.closeWeReadUI
            local sync=plugin.progress_sync
            local generation=sync.navigation_generation
            replaced=false
            plugin.closeWeReadUI=function(self)
                cleanup(self)
                plugin.closeWeReadUI=cleanup
                local bytes=file_bytes(path)
                assert(os.rename(path,path..'.verified'))
                local output=assert(io.open(path,'wb'));assert(output:write(bytes));assert(output:close())
                replaced=true
            end
            button:onTapSelectButton()
            wait(function() return replaced and not owner.navigation end)
            assert(require('apps/reader/readerui').instance==first_reader
                and first_reader.document==first_document and first_document:getXPointer()==first_page
                and sync.navigation_generation==generation,
                'the note accepted a replacement made during menu cleanup')
            pending_preserved()
            assert(os.rename(path..'.verified',path))
            notice=UI:getTopmostVisibleWidget()
            assert(notice.text==tr('Reading position or cache changed. Please try again.'));UI:close(notice)
            local variant=thoughts and 'thoughts' or bookmarks and 'bookmarks' or nil
            assert(require('weread.ui.my_cloud_marks').show(plugin,id,variant))
            wait(function() return not plugin._my_marks_loading_source end)
            owner=assert(plugin._my_marks_owner);menu=owner.menu
            for at,item in ipairs(menu.item_table) do if item.my_note_id==note_id(row) then index=at;break end end
            menu:onGotoPage(menu:getPageNumber(index));menu:onMenuSelect(menu.item_table[index])
            popup=assert(menu._shelf_popup)
            button=assert(popup.button_table:getButtonById(thoughts and 'open_thought_quote' or bookmarks
                and 'open_bookmark' or 'open_highlight'))
            report.partial_replacement_preserved=true
        end
        if checkpoint and mode=='live' and _i==1 then
            local displayed=assert(menu.item_table[index].note)
            local key=thoughts and 'abstract' or 'markText'
            local original=displayed[key]
            local notice
            local show=plugin.showInfo
            plugin.showInfo=function(_,value) notice=value end
            displayed[key]='这一段合成引用与原来的文字不一致，定位应停在当前页面。'
            button:onTapSelectButton()
            wait(function() return notice and not owner.navigation end)
            local paths=assert(plugin.settings:get_book(id)).cached_chapters
            assert(not require('apps/reader/readerui').instance and not paths['1'] and not paths['2']
                and (no_catalog or paths[extra_uid]) and unchanged_plan() and counters[0]==0)
            displayed[key]=original
            plugin.showInfo=show
            report.unmatched_note_preserved=true
        end
        if downloading then
            button:onTapSelectButton()
            if mode=='live' and not downloaded[uid] then
                wait(function() return owner.navigation and owner.navigation.confirm end)
                local confirm=owner.navigation.confirm;UI:forceRePaint()
                assert(counters[0]==requests_before)
                if report.confirmations==0 then
                    assert(requests_before==0);shot('download-confirm')
                    confirm.cancel_callback();UI:close(confirm);assert(not owner.navigation and counters[0]==0)
                    report.cancel_zero_requests=true
                    button:onTapSelectButton();wait(function() return owner.navigation and owner.navigation.confirm end)
                    confirm=owner.navigation.confirm;UI:forceRePaint()
                    if synthetic then
                        local notice,show=nil,plugin.showInfo
                        plugin.showInfo=function(_,message) notice=message end
                        counters[5],counters[9]=1,1
                        confirm.ok_callback();wait(function() return counters[9]==2 end)
                        local child=assert(owner.navigation.worker.job).pid
                        link_up=false;plugin:onNetworkDisconnected()
                        wait(function() return not owner.navigation end)
                        wait(function() return require('ffi/util').isSubProcessDone(child) end)
                        assert(notice==tr('The target chapter or its verified source is unavailable offline. Connect and try again.')
                            and plugin._my_marks_owner==owner and menu._shelf_popup==popup
                            and not plugin.busy_message and not plugin.downloader._active_job and counters[0]==requests_before)
                        counters[5],counters[9]=0,0;link_up=true;plugin.showInfo=show
                        button:onTapSelectButton();wait(function() return owner.navigation and owner.navigation.confirm end)
                        confirm=owner.navigation.confirm
                    end
                end
                counters[5]=1;report.confirmations=report.confirmations+1;confirm.ok_callback();downloaded[uid]=true
                if synthetic and report.confirmations==1 then
                    local download
                    wait(function()
                        download=plugin.downloader._active_job
                        return download and download.index>download.total
                    end)
                    before_publication=tonumber(counters[0]);link_up=false
                    plugin:onNetworkDisconnected()
                    assert(owner.navigation and plugin.downloader._active_job==download and not download.cancelled,
                        'disconnect stopped local EPUB publication')
                end
            end
        elseif synthetic and _i==1 then
            local resolve=Target.resolve
            Target.resolve=function(...) socket.sleep(.8);return resolve(...) end
            button:onTapSelectButton()
            local active=assert(owner.navigation);local busy=assert(plugin.busy_message)
            local old_dismiss=assert(busy.dismiss_callback)
            wait(function() return active.worker.job~=nil end)
            local child=active.worker.job.pid
            busy:onTapClose()
            assert(not owner.navigation and not require('apps/reader/readerui').instance)
            wait(function() return require('ffi/util').isSubProcessDone(child) end)
            button:onTapSelectButton()
            local replacement=assert(owner.navigation)
            local local_work=assert(replacement.worker.job)
            old_dismiss()
            assert(owner.navigation==replacement,'old busy action cancelled new lookup')
            plugin:onNetworkDisconnected()
            assert(owner.navigation==replacement and replacement.worker.job==local_work,
                'disconnect replaced the in-flight local archive reader')
            Target.resolve=resolve
        else button:onTapSelectButton() end
        if retained_choice and uid~=previous_uid then
            local function saved_choice()
                wait(function() return owner.navigation and owner.navigation.choice end)
                local picker=owner.navigation.choice
                assert(picker.title==tr('Choose a saved chapter copy') and #picker.item_table==2)
                for _,item in ipairs(picker.item_table) do
                    if item.retained_copy.file:find('navigation-retained-',1,true) then return picker,item end
                end
                error('original verified copy is missing from the chooser')
            end
            local picker,item=saved_choice()
            if _i==1 and mode=='live' then
                UI:close(picker)
                assert(not owner.navigation and not require('apps/reader/readerui').instance)
                picker:onMenuSelect(item)
                assert(not owner.navigation and counters[0]==requests_before)
                button:onTapSelectButton()
                picker,item=saved_choice()
            end
            picker:onMenuSelect(item)
        end
        if delayed_report then
            assert(owner.navigation and delayed_report.job==report_job,'local lookup interrupted the report before verification')
        end
        assert(button.text==tr(thoughts and 'Open thought quoted text' or bookmarks and 'Open bookmark position' or 'Open highlighted text'));report.buttons=report.buttons+1
        local beat=false;UI:scheduleIn(.1,function() beat=true end)
        wait(function()
            reader=require('apps/reader/readerui').instance
            if reader and reader.weread then plugin=reader.weread end
            local held=reader and plugin.progress_sync:current_source_target()
            local target=expected[note_id(row)]
            return beat and not owner.navigation and reader and plugin.source_navigation.state=='ready'
                and held and held.chapter_uid==target.chapter_uid and held.chapter_offset==target.chapter_offset
        end,nil,function()
            local current=require('apps/reader/readerui').instance
            local active=current and current.weread or plugin
            local top=UI:getTopmostVisibleWidget()
            report.diagnostic={reader_open=current~=nil,owner_navigating=owner.navigation~=nil,
                busy_visible=active.busy_message~=nil,target_present=active.progress_sync:current_source_target()~=nil,
                source_ready=active.source_navigation and active.source_navigation.state=='ready' or false,
                resume_unavailable=top and top.text==resume_unavailable or false,
                error_visible=top and top.text==tr('Could not locate this highlight in the original text. Try downloading the chapter again.') or false,
                finish_target_unavailable=navigation_reason=='target_unavailable',
                finish_navigation_unavailable=navigation_reason=='navigation_unavailable',finish_target_changed=navigation_reason=='target_changed',
                finish_other=navigation_reason~=nil and navigation_reason~='target_unavailable'
                    and navigation_reason~='navigation_unavailable' and navigation_reason~='target_changed',
                dom_anchor_missing=dom_reason=='source_dom/anchor_missing',dom_anchor_ambiguous=dom_reason=='source_dom/anchor_ambiguous',
                dom_walk_diverged=dom_reason=='source_dom/walk_diverged',dom_other=dom_reason~=nil and dom_reason~='source_dom/anchor_missing'
                    and dom_reason~='source_dom/anchor_ambiguous' and dom_reason~='source_dom/walk_diverged',
                dom_failed_endpoints=dom_phase=='endpoints',dom_failed_checkpoint=dom_phase=='checkpoint',
                dom_failed_verification=dom_phase=='verification',dom_full_returned=extracted>=1,dom_full_match=full_match,
                dom_prefix_returned=extracted>=2,dom_prefix_match=prefix_match,
                dom_actual_contains_expected=actual_contains_expected,dom_expected_contains_actual=expected_contains_actual,
                dom_same_byte_length=same_byte_length,dom_same_first_scalar=same_first_scalar,dom_same_last_scalar=same_last_scalar}
        end)
        report.heartbeat=true;report.native_reader=reader.document~=nil
        local anchor=assert(plugin.progress_sync.source_anchor)
        assert(reader.document:isXPointerInCurrentPage(anchor.xpointer))
        local point=assert(plugin.source_position:current());assert(point.upload_verified==false and point.retained_source_target)
        previous_uid=uid
        local snapshot=assert(Source.document_metadata(reader.document,id,point.chapter_uid,point.render_path))
        assert(snapshot.record.raw_sha256==expected[note_id(row)].raw_sha256)
        assert(not plugin.progress_sync.verified and not plugin.read_report.job)
        if delayed_report then
            assert(delayed_report==plugin.read_report and delayed_report.task==report_task
                and plugin.source_dispatch:owns(time_report_receipt),'the verified jump lost the report cadence or receipt')
            wait(function() return report_job.read_fd==nil and require('ffi/util').isSubProcessDone(report_job.pid) end,5)
            delayed_report:stop('synthetic_report_checked')
        end
        if preserve_pending then
            local saved=pending_preserved()
            local frame=assert(plugin.progress_sync.file_resume)
            assert(frame.local_only)
            if retained_copy then
                assert(frame.retained_chapter and not saved.unindexed_resume and plugin:isRetainedChapter())
                assert(saved.cached_full_book~=reader.document.file and not next(saved.cached_chapters)
                    and require('weread.lib.chapter_cache_claim').retained_single(saved,reader.document.file)==uid)
            elseif no_catalog then
                assert(saved.unindexed_resume and saved.unindexed_resume.chapter_uid==uid)
                assert(not saved.chapters and not plugin.library_db:getChapters(id)
                    and not Content.load_catalog_cache(plugin.client,plugin.settings,saved),
                    'the note jump recreated the shared catalog')
            else
                local hint=assert(saved.unindexed_resume,'partial note position was not saved for offline reopening')
                assert(frame.preserve_only and hint.chapter_uid==uid and hint.file_id==snapshot.identity.file_id)
                if uid=='2' then assert(reader.document.file==saved.cached_file,'the note did not use the alternate EPUB') end
            end
            assert(plugin.progress_sync:sync_now()==false)
        end
        if downloading then
            counters[5]=0
            if before_publication then
                assert(counters[0]==before_publication,'local EPUB publication used the network')
                link_up=true
            end
            if mode=='live' and tonumber(counters[0])>requests_before then
                report.downloaded_chapters=report.downloaded_chapters+1
                local record=assert(plugin.settings:get_book(id));local path=assert(record.cached_chapters[uid])
                assert(path==reader.document.file and not record.cached_full_book);report.source_files=report.source_files+1
            else assert(tonumber(counters[0])==requests_before) end
        else assert(counters[0]==0) end
        if checkpoint then
            local record=assert(plugin.settings:get_book(id))
            local path=assert(record.cached_chapters[uid])
            assert(path==reader.document.file and path:find('-saved-',1,true)
                and not record.cached_full_book and unchanged_plan())
            if old_copy then assert(old_copy==path) else report.source_files=report.source_files+1 end
            if no_catalog and mode=='live' and _i==1 then report.checkpoint_entry=true end
        end
        if personal then
            local origin=reader.document:getXPointer();local native_notes=json.encode(reader.annotation.annotations)
            local bytes=file_bytes(reader.document.file)
            wait(function() return plugin._personal_marks and plugin._personal_marks.complete end)
            local s=plugin._personal_marks;local own
            for _j,record in ipairs(bookmarks and s.bookmarks or s.records) do if record.bookmarkId==row.bookmarkId then own=record;break end end
            assert(own)
            if bookmarks then
                assert(not own.pos1 and reader.document:compareXPointers(own.pos0,anchor.xpointer)==0)
            else
                local text=reader.document:getTextFromXPointers(own.pos0,own.pos1);reader.document:clearSelection()
                local Dom=require('weread.lib.source_dom')
                assert(Dom.normalize(text)==Dom.normalize(row.markText))
            end
            assert(reader.document:getXPointer()==origin and json.encode(reader.annotation.annotations)==native_notes)
            assert(file_bytes(reader.document.file)==bytes)
            UI:forceRePaint();assert(bookmarks and s.indicator.enabled or not bookmarks and s.overlay.enabled)
            local box
            if bookmarks then
                for _j,entry in ipairs(s.indicator.visible) do if entry.bookmarkId==row.bookmarkId then box=s.indicator.rect;break end end
            else
                for _j,entry in ipairs(s.overlay.visible) do if entry.record.bookmarkId==row.bookmarkId then box=entry.rect;break end end
            end
            assert(box)
            if synthetic and _i==1 then
                assert(plugin:_onXPointerOverlayTap{pos={x=box.x+box.w/2,y=box.y+box.h/2}},'personal note tap was not routed')
                if s.picker then
                    local picked
                    for _,item in ipairs(s.picker.item_table) do if item.my_note_id==row.bookmarkId then picked=item;break end end
                    assert(picked,'the displayed note was missing from the picker');picked.callback()
                end
                wait(function() return not plugin._my_marks_loading_source end)
                local tapped=assert(plugin._my_marks_owner)
                assert(tapped.menu._shelf_popup and tapped.bookmarks==bookmarks,'personal note detail was not opened')
                require('weread.ui.my_cloud_marks').cancel(plugin)
            end
            report.personal_spans=report.personal_spans+1
        end
        if history then
            local target_page=reader.document:getCurrentPage()
            assert(reader==history.reader and target_page~=history.page)
            assert(#reader.link.location_stack==history.count+1,'note jump did not remember its reading page')
            assert(reader.link:onGoBackLink() and reader.document:getCurrentPage()==history.page
                and reader.link:getCurrentLocation().xpointer==history.location.xpointer)
            assert(reader.link:onGoForwardLink() and reader.document:getCurrentPage()==target_page
                and reader.document:isXPointerInCurrentPage(anchor.xpointer))
        end
        if cross_return then
            local action
            for _,item in ipairs(plugin:getMainMenuItems()) do
                if item.text==tr('Return to page before note') then action=item;break end
            end
            local destination=reader
            assert(destination.document.file~=cross_return.path and action,'ordinary cross-file note has no return action')
            local source_settings=require('docsettings'):open(cross_return.path)
            local previous=source_settings:readSetting('last_xpointer')
            assert(previous==cross_return.xpointer)
            source_settings:delSetting('last_xpointer')
            assert(source_settings:flush())
            action.callback()
            wait(function()
                reader=require('apps/reader/readerui').instance
                return reader and reader.document and reader.document.file==cross_return.path
            end)
            plugin=reader.weread
            assert(reader~=destination and reader.document:getCurrentPage()==cross_return.page
                and reader.rolling.xpointer==cross_return.xpointer,'ordinary note return lost its original page')
            assert(require('weread.lib.local_export').in_local_resume(plugin) and counters[0]==requests_before)
            pending_preserved()
        end
        UI:forceRePaint();report.located=report.located+1
        if _i==1 then shot('located') end
    end
    report.exact_targets=true;report.phase='close'
    if checkpoint then report.checkpoint_verified=unchanged_plan() and report.source_files==#input.chapters end
    if personal then
        assert(report.personal_spans==#entries)
        report.personal_display=true;report.personal_native_text=true;report.personal_position_notes_unchanged=true;report.personal_file_unchanged=true
    end
    if (no_catalog or partial_book) and mode=='live' then
        local output=assert(io.open(home..'/offline-note-xpointer','wb'))
        assert(output:write(assert(plugin.progress_sync.source_anchor).xpointer));assert(output:close())
    end
    plugin:closeWeReadUI();if reader then reader:onClose() end
    plugin.settings:flush();G_reader_settings:flush()
    if preserve_pending then pending_preserved() end
    if check_report_handoff and mode=='live' then assert(time_report_receipt and plugin.source_dispatch:owns(time_report_receipt)) end
    for _i,worker in ipairs(workers) do wait(function() return worker.runner.done(worker.pid) end) end
    report.workers_reaped=true
    local lfs=require('libs/libkoreader-lfs')
    local function audit(dir)
        for entry in lfs.dir(dir) do
            if entry~='.' and entry~='..' and not (dir==home and entry=='plugins') then
                local path=dir..'/'..entry;local stat=assert(lfs.symlinkattributes(path))
                if stat.mode=='directory' then audit(path) else
                    assert(stat.mode=='file' and stat.size<=16*1024*1024)
                    if downloading then
                        local file=assert(io.open(path,'rb'));local bytes=file:read('*a');file:close()
                        -- Short status flags (e.g. wr_ql=0) are not secret
                        -- tokens. The verified login key is at least 8 bytes.
                        for key,value in pairs(input.cookies) do if key~='wr_vid' and #value>=8 then assert(not bytes:find(value,1,true)) end end
                        for key,value in pairs(latest_cookies) do if key~='wr_vid' and #value>=8 then assert(not bytes:find(value,1,true)) end end
                    end
                end
            end
        end
    end
    audit(home);report.credential_audit=true
    if downloading then
        assert(counters[4]==0 and counters[6]==0)
        report.download_confirmed=mode=='live' and report.confirmations==#input.chapters
        report.downloaded_source_verified,report.no_data_posts=true,true
    else assert(counters[0]==0) end
    report.result,report.phase='PASS','complete'
end)
if not ok then report.failed_line=tonumber(type(reason)=='string' and reason:match('my_mark_navigation_probe%.lua:(%d+):')) or 0 end
if plugin then pcall(plugin.closeWeReadUI,plugin) end
if counters then
    report.requests=tonumber(counters[0])
    if downloading then report.http_gets,report.catalog_posts,report.content_posts,report.forbidden_requests,report.http_failures=tonumber(counters[1]),tonumber(counters[2]),tonumber(counters[3]),tonumber(counters[4]),tonumber(counters[6]) end
    ffi.C.munmap(memory,4096)
end
for _i,fd in ipairs(descriptors) do ffi.C.close(fd) end
io.write('\nWEREAD_MY_MARK_NAVIGATION_RESULT='..json.encode(downloading and {report=report,cookies=latest_cookies} or report)..'\n')
os.exit(ok and 0 or 1)
