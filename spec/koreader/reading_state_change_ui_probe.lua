-- Packaged native menus, SQLite journal and closed synthetic transport.
require('ffi').log=function() end
require('setupkoenv')
local ffi,json=require('ffi'),require('json');require('ffi/posix_h')
local report={result='UNVERIFIED',phase='init',checks=0,posts=0,screenshots=0}
local function expect(value)
    report.checks=report.checks+1
    if not value then error('reading_state_change_ui:'..debug.getinfo(2,'l').currentline,0) end
end
local ok,reason=pcall(function()
    local stage=os.getenv('WEREAD_READING_CHANGE_REOPEN') or '0'
    local reopening=stage~='0'
    local home=assert(os.getenv('KO_HOME'));local source=home..'/plugins/weread.koplugin'
    package.path=source..'/?.lua;'..package.path
    G_defaults=require('luadefaults'):open();G_reader_settings=require('luasettings'):open(home..'/settings.reader.lua')
    G_reader_settings:saveSetting('language','zh_CN');require('gettext').changeLang('zh_CN')
    G_reader_settings:saveSetting('extra_plugin_paths',{home..'/plugins'})
    local Device=require('device');require('document/canvascontext'):init(Device)
    local SQ3=require('lua-ljsqlite3/init');local remote_path=home..'/synthetic-reading-state.db'
    local function remote(task)
        local db=SQ3.open(remote_path);db:exec('PRAGMA busy_timeout=3000')
        local good,value=pcall(task,db);db:close();assert(good);return value
    end
    local function load(db) return json.decode(db:rowexec('SELECT payload FROM remote WHERE id=1')) end
    local function save(db,value)
        local stmt=db:prepare('UPDATE remote SET payload=? WHERE id=1');stmt:bind(json.encode(value)):step();stmt:close()
    end
    local function change(task) remote(function(db)
        db:exec('BEGIN IMMEDIATE');local value=load(db);task(value);save(db,value);db:exec('COMMIT')
    end) end
    local function state() return remote(load) end
    local function no_requests(requests)
        local actual=state()
        if actual.requests~=requests then report.unexpected_path=actual.unexpected_path end
        expect(actual.requests==requests)
    end
    local function read_failure(kind,status)
        change(function(value) value.read_failure=kind and {kind=kind,status=status} or nil end)
    end
    local function shelf()
        return {books={{bookId='41',title='合成普通书',finishReading=0,secret=0},
            {bookId='42',title='合成其他书',finishReading=0,secret=0},
            {bookId='CB_abc',title='合成导入书',finishReading=0,secret=0}},
            archive={{archiveId=1,name='合成分组',bookIds={'41','CB_abc'}}}}
    end
    if not reopening then remote(function(db)
        db:exec('CREATE TABLE remote(id INTEGER PRIMARY KEY,payload TEXT NOT NULL)');db:exec("INSERT INTO remote VALUES(1,'{}')")
        save(db,{books={['41']=0,CB_abc=0},posts=0,requests=0,forbidden=0,fault='normal'})
    end) end
    local Settings=require('weread.lib.settings');local new=Settings.new
    function Settings:new()
        local value=new(self)
        if reopening then return value end
        value.store:saveSetting('auth_schema_version',1);value.store:saveSetting('auth_epoch',1)
        value.store:saveSetting('account',{user_vid='900000',name='合成用户'});value:flush()
        assert(require('weread.lib.native_credentials'):new(value):save({vid='900000',accessToken='synthetic-reading-access',
            refreshToken='synthetic-reading-refresh',deviceId=string.rep('1',32)},value:get_auth_scope(),0,2))
        return value
    end
    local parent=tonumber(ffi.C.getpid());local base='https://i.weread.qq.com';local plugin,position_review
    local Client=require('weread.lib.client');local Contract=require('weread.lib.reading_state_change_contract')
    function Client:request(options)
        local headers=options.headers or {};local id=options.url:match('^https://i%.weread%.qq%.com/book/getProgress%?bookId=(.+)$')
        local metadata=position_review and options.url==base..'/book/info?bookId=41'
        if metadata then id='41' end
        local writing=options.url==base..'/book/markstatus';local data=writing and json.decode(options.body)
        if writing then id=data.bookId end
        local kind=options.url==base..'/shelf/sync' and 'shelf' or metadata and 'metadata'
            or id and not writing and 'progress' or writing and 'write'
        local allowed=kind and (kind=='shelf' or id=='41' or id=='CB_abc')
            and options.method==(writing and 'POST' or 'GET') and options.skip_cookie
            and options.persist_response_cookies==false and options.sensitive and headers.vid=='900000'
            and headers.accessToken=='synthetic-reading-access' and not headers.Cookie and not headers.Authorization
            and tonumber(ffi.C.getpid())~=parent
        if writing then
            local record=require('weread.lib.reading_state_change_store'):new(plugin.library_db,self):read()
            local fields=0;for _ in pairs(data) do fields=fields+1 end
            allowed=allowed and record and record.phase=='pending' and record.metadata.book_id==id
                and Contract.valid_metadata(record.metadata) and fields==5 and data.status==2
                and data.isCancel==(record.metadata.desired and 0 or 1)
                and data.auto==0 and data.finishInfo==0
        end
        local result=remote(function(db)
            db:exec('BEGIN IMMEDIATE');local value=load(db);value.requests=value.requests+1
            if not allowed then
                value.forbidden=value.forbidden+1
                value.unexpected_path=options.url:match('^https?://[^/]+([^?]*)')
                save(db,value);db:exec('COMMIT');return {reject=true}
            end
            if writing then
                value.posts=value.posts+1
                if value.fault~='no_change' then value.books[id]=data.isCancel==0 and 1 or 0 end
            end
            save(db,value);db:exec('COMMIT');return value
        end)
        assert(not result.reject);require('socket').sleep(.15)
        if writing and result.fault=='lost' then error('synthetic lost receipt',0) end
        local failure=result.read_failure
        if failure and failure.kind==kind then return '{}',failure.status end
        if kind=='metadata' then return json.encode({bookId=id,version=0}),200 end
        if kind=='shelf' then return json.encode(shelf()),200 end
        if kind=='progress' then
            local flag=result.books[id]
            return json.encode({book={bookId=id,isStartReading=flag,startReadingTime=flag==1 and 123 or 0,
                chapterUid=0,chapterIdx=0,chapterOffset=0,progress=0,summary='',readingTime=0,recordReadingTime=0,ttsTime=0}}),200
        end
        return json.encode({status=1}),200
    end
    local UI=require('ui/uimanager');local socket=require('socket')
    local Loader=require('pluginloader');Loader.enabled_plugins,Loader.disabled_plugins,Loader.loaded_plugins={},{},{}
    for _,entry in ipairs(Loader:_discover()) do if entry.name=='weread' then Loader:_load{entry} end end
    expect(#Loader.enabled_plugins==1)
    local FM=require('apps/filemanager/filemanager');FM:showFiles(home);plugin=assert(FM.instance.weread)
    local connected=not reopening
    plugin.isNetworkOnline=function() return connected end;plugin.isNetworkConnected=plugin.isNetworkOnline
    local network=require('ui/network/manager')
    network.isConnected=plugin.isNetworkConnected
    network.isOnline=plugin.isNetworkConnected
    if not reopening then expect(plugin.library_db:cacheShelf(shelf().books,shelf().archive)) end
    local notices={};local old_info=plugin.showInfo
    function plugin:showInfo(text) notices[#notices+1]=text;return old_info(self,text) end
    local tr=require('weread.lib.plugin_util').tr
    local function tick() UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01) end
    local function wait(test) local deadline=socket.gettime()+45;while not test() do assert(socket.gettime()<deadline);tick() end end
    local function close_notice()
        local top=UI:getTopmostVisibleWidget()
        if top and top~=plugin._shelf_state_menu and top~=plugin._offline_changes_menu and top~=plugin.ui then UI:close(top) end
    end
    local function row(menu,label)
        for _,item in ipairs(menu.item_table) do if item.text==tr(label) then return item end end
        error('missing reading status action')
    end
    local function begin(id,resolving)
        notices={};assert(plugin:showShelfState(id));local menu=assert(plugin._shelf_state_menu)
        menu:onMenuSelect(row(menu,resolving and 'Check pending started-reading change' or 'Change started-reading status'))
    end
    local function open(id,resolving)
        begin(id,resolving)
        wait(function() return plugin._reading_state_change_ui and plugin._reading_state_change_ui.dialog end)
        return plugin._reading_state_change_ui.dialog
    end
    local function submit(id,fault,expected_flag)
        change(function(value) value.fault=fault end)
        local dialog=open(id,false)
        expect(dialog.ok_text==tr(expected_flag==1 and 'Mark as started' or 'Mark as not started'))
        UI:forceRePaint();Device.screen:shot(assert(os.getenv('WEREAD_READING_CHANGE_SHOTS'))..'/'..id..'-'..fault..'-'..expected_flag..'.png')
        report.screenshots=report.screenshots+1
        local heartbeat=false;UI:scheduleIn(.1,function() heartbeat=true end)
        dialog.ok_callback();wait(function() return heartbeat and not plugin._reading_state_change_ui end)
        expect(notices[#notices]==tr('The current started-reading status was verified in WeRead.'))
        expect(state().books[id]==expected_flag and plugin._reading_state_change_service:pending()==nil)
        local cache=require('weread.lib.reading_state_cache'):new(plugin.library_db,plugin.library_db:accountKey())
        local saved=cache:read(id);expect(saved and saved.started==(expected_flag==1))
        close_notice();require('weread.ui.shelf_state').cancel(plugin)
    end
    local reading_queue=require('weread.lib.finish_queue_store'):new(plugin.library_db,{kind='reading'})
    local function review_saved()
        local menu=assert(plugin._shelf_state_menu)
        menu:onMenuSelect(row(menu,'Saved started-reading request'))
        local dialog=assert(plugin._shelf_flag_offline_dialog)
        expect(dialog.ok_text==tr('Review saved change'))
        dialog.ok_callback()
    end
    local function prepared()
        wait(function() return plugin._reading_state_change_ui and plugin._reading_state_change_ui.dialog end)
        return plugin._reading_state_change_ui.dialog
    end
    if not reopening then
        report.phase='roundtrip'
        submit('41','normal',1);submit('41','normal',0)
        submit('CB_abc','normal',1);submit('CB_abc','normal',0)
        submit('41','lost',1);submit('41','lost',0)
        report.phase='outage_preview'
        local old_posts=state().posts
        local function fail_preview(id,status)
            read_failure('shelf',status)
            begin(id);expect(plugin._reading_state_change_ui)
            wait(function() return not plugin._reading_state_change_ui end)
            expect(state().posts==old_posts and not reading_queue:get(id))
        end
        fail_preview('41',503)
        local outage=plugin._shelf_flag_offline_dialog
        expect(outage and outage.ok_text==tr('Save offline change'))
        UI:close(outage);outage.ok_callback()
        expect(not reading_queue:get('41'))
        fail_preview('42',503)
        expect(not plugin._shelf_flag_offline_dialog
            and notices[#notices]==tr('Check the started-reading status online before saving a request.'))
        close_notice()
        for _,status in ipairs({401,403,429}) do
            fail_preview('41',status)
            expect(not plugin._shelf_flag_offline_dialog)
            close_notice()
        end
        read_failure()
        begin('CB_abc');expect(plugin._reading_state_change_ui)
        connected=false;plugin:onNetworkDisconnected()
        outage=plugin._shelf_flag_offline_dialog
        expect(outage and outage.ok_text==tr('Save offline change') and not plugin._reading_state_change_ui)
        UI:close(outage);outage.ok_callback()
        expect(not reading_queue:get('CB_abc') and state().posts==old_posts)
        connected=true
        report.outage_and_disconnect_offered_local_confirmation=true
        report.phase='pending'
        change(function(value) value.fault='no_change' end)
        local before=state().posts
        expect(reading_queue:put('41',false,true))
        expect(plugin:showShelfState('41'));review_saved();prepared().ok_callback()
        wait(function() return not plugin._reading_state_change_ui end)
        expect(state().posts==before+1 and plugin._reading_state_change_service:pending()~=nil)
        expect(reading_queue:get('41').phase=='dispatching')
        local cache=require('weread.lib.reading_state_cache'):new(plugin.library_db,plugin.library_db:accountKey())
        expect(cache:read('41').started==false)
        expect(notices[#notices]==tr('The started-reading change is unconfirmed. It will not be sent again automatically.'))
        close_notice()
        local menu=assert(plugin._shelf_state_menu)
        for _,label in ipairs({'Change finished mark','Change private reading','Change cloud pin','Change cloud membership'}) do
            menu:onMenuSelect(row(menu,label))
            expect(state().posts==before+1 and notices[#notices]==tr('A previous started-reading change is unconfirmed. Check it before making another change.'))
            close_notice()
        end
        require('weread.ui.shelf_state').cancel(plugin)
        local saved=state();expect(saved.forbidden==0 and saved.posts==7)
        report.posts=saved.posts;report.requests=saved.requests;report.result='PASS';report.phase='pending_saved'
        return
    end

    local before=state()
    local Changes=require('weread.ui.offline_changes')
    local journal=require('weread.lib.reading_state_change_store'):new(plugin.library_db,plugin.client)
    local finish=require('weread.lib.finish_change_store'):new(plugin.library_db,plugin.client)
    local flag=require('weread.lib.shelf_flag_change_store'):new(plugin.library_db,plugin.client)
    local queue=require('weread.lib.finish_queue_store'):new(plugin.library_db)
    local function offline_menu()
        expect(Changes.show(plugin))
        local changes=assert(plugin._offline_changes_menu)
        wait(function() return not changes._offline_worker end)
        return changes
    end
    local function focus(list,page)
        list:onGotoPage(page)
        local widget=assert(list.item_group[1])
        for y,row_widgets in ipairs(list.layout) do
            if row_widgets[1]==widget then
                list:moveFocusTo(1,y,require('ui/widget/focusmanager').FORCED_FOCUS)
                break
            end
        end
        expect(list:getFocusItem()==widget)
        return widget.entry
    end
    local function submit_search(input,value)
        input:setInputText(value)
        input.buttons[1][value=='' and 1 or 2].callback()
    end
    local function search_key(list)
        list:onKeyPress(require('device/key'):new('Menu',{}))
        return assert(list._shelf_popup)
    end
    local function open_statuses(list)
        list.title_bar.left_button.callback()
        local controls=assert(list._shelf_popup)
        for _,group in ipairs(controls.buttons) do
            local action=group[1]
            if action.text==tr('Filter by status') then
                action.callback()
                return assert(list._shelf_popup)
            end
        end
        error('missing status filter')
    end
    local function choose_status(picker,label)
        for _,group in ipairs(picker.buttons) do
            local choice=group[1]
            if choice.text==tr(label) then
                choice.callback()
                return
            end
        end
        error('missing status choice')
    end
    local function find_changes(changes)
        local old=state()
        changes.items_per_page=1
        changes.items_font_size=20
        changes.is_enable_shortcut=false
        changes:updateItems()
        local excluded=focus(changes,2)
        changes.title_bar.left_button.callback()
        local controls=assert(changes._shelf_popup)
        expect(controls.buttons[1][1].text==tr('Search offline changes'))
        controls.buttons[1][1].callback()
        local input=assert(changes._shelf_popup)
        expect(input.title==tr('Search offline changes'))
        submit_search(input,'　普通书 ４１　')
        expect(#changes.item_table==1 and changes.item_table[1].offline_record.value.book_id=='41' and changes.page==1)
        local matched=changes.item_table[1]
        local abandoned=open_statuses(changes)
        choose_status(abandoned,'Cancel')
        choose_status(abandoned,'Unsent')
        expect(changes.item_table[1]==matched and not changes._shelf_popup)
        choose_status(open_statuses(changes),'Awaiting confirmation')
        expect(#changes.item_table==1 and changes.item_table[1].offline_record.value.book_id=='41')
        choose_status(open_statuses(changes),'Unsent')
        expect(#changes.item_table==1 and changes.item_table[1].text==tr('No records match these filters.')
            and changes.item_table[1].select_enabled==false)
        changes:onMenuSelect(matched)
        expect(not changes._shelf_popup and not changes._offline_worker)
        choose_status(open_statuses(changes),'All statuses')
        expect(#changes.item_table==1 and changes.item_table[1].offline_record.value.book_id=='41' and changes.page==1)
        changes:onMenuSelect(excluded)
        expect(not changes._offline_worker and not changes._shelf_popup)
        submit_search(search_key(changes),'不存在的图书')
        expect(#changes.item_table==1 and not changes.item_table[1].select_enabled
            and changes.item_table[1].text==tr('No matching books.'))
        submit_search(search_key(changes),'')
        expect(#changes.item_table==2 and changes.page==2
            and changes:getFocusItem().entry.offline_record.value.book_id==excluded.offline_record.value.book_id)
        changes:onMenuSelect(excluded)
        expect(not changes._offline_worker and not changes._shelf_popup and state().requests==old.requests and state().posts==old.posts)
        submit_search(search_key(changes),'４１')
        report.filtered_offline_changes=true
        report.filtered_offline_change_status=true
    end
    local function position(id,uid,percent)
        return {book_id=id,chapter_uid=uid,chapter_idx=2,chapter_offset=123,percent=percent,summary='fixture-private-summary'}
    end
    local function source_text(format)
        local paragraphs={}
        for index=1,100 do
            local text='离线待同步验证独立段落 '..index..'。'..string.rep('当前段落阅读测试。',20)
            paragraphs[#paragraphs+1]=format=='web_txt' and text or '<p>'..text..'</p>'
        end
        if format=='web_txt' then return table.concat(paragraphs,'\n\n') end
        return '<html><body>'..table.concat(paragraphs)..'</body></html>'
    end
    local function publish_native_reminder(settings,scope,current)
        local sha256=require('weread.lib.crypto').sha256_hex
        local raw=source_text()
        local digest=sha256('synthetic offline reminder catalog')
        return assert(require('weread.lib.native_direct_cache').publish(settings,scope.vid,
            {book_id='42',title='合成其他书',author='合成作者'},
            {chapterUid='12',chapterIdx=1,title='本机提醒章节'},
            {book_id='42',chapter_uid='12',book_version=7,catalog_sha256=digest,reading_catalog_sha256=digest,
                source_sha256=sha256(raw),source_channel='eink',coordinate_source_authoritative=false,
                missing_images=0,xhtml=raw,css='',assets={}},current))
    end
    local function seed_resume_book(id,uid,version,percent,format,estimated)
        local settings=plugin.settings
        local account=plugin.library_db:accountKey()
        local Content=require('weread.lib.content')
        local Identity=require('weread.lib.book_file_identity')
        local Source=require('weread.lib.position_source')
        local chapter={chapterUid=uid,chapterIdx=2,title='已保存章节',wordCount=3000}
        local chapters={chapter}
        local book=assert(settings:get_book(id))
        book.bookVersion=version
        local raw=source_text(format)
        local target=assert(require('weread.lib.source_coordinates').build(raw,{format=format}))
        local anchor=assert(target:locate_point('离线待同步验证独立段落 73。',2))
        local rendered=format=='web_txt' and assert(Content.txt_to_xhtml(raw)) or raw
        local reference=assert(Source.capture(book,chapter,raw,format))
        local path
        if estimated then
            book._library_account_key=account
            table.insert(chapters,1,{chapterUid='98',chapterIdx=1,title='估算位置所在的章节',wordCount=20000})
            path=assert(Content.save_book_epub(settings,book,chapters,{['98']='<html><body><p>合成首章</p></body></html>',
                [uid]=rendered},'pending-estimated-chapter',nil,'',nil,Identity.capture(book),{[uid]=reference}))
            book.cached_full_book=path
        else
            path=assert(Content.save_chapter_epub(settings,book,chapter,rendered,nil,nil,Identity.capture(book),reference))
        end
        book.cached_chapters={[uid]=path};book.chapters=chapters
        expect(Content.save_catalog_cache(plugin.client,settings,book,chapters))
        local books=settings:get('books',{});books[id]=book;settings:set('books',books);settings:flush()
        local snapshot=assert(require('weread.lib.cached_book_search').snapshot(path,id,uid),
            'could not verify synthetic origin source for '..id..'/'..uid)
        expect(snapshot.identity.book_version==version)
        local saved=position(id,estimated and '98' or uid,percent)
        saved.source_position={book_id=id,chapter_uid=uid,chapter_offset=anchor.co,
            file_id=snapshot.identity.file_id,book_version=version,raw_sha256=snapshot.record.raw_sha256,
            render_path=snapshot.record.render_path,basis=target.basis,upload_verified=false}
        if estimated then
            saved.is_full_book=true;saved.chapter_idx=1
            saved.source_view=assert(require('weread.lib.source_view').capture({page=23,pages=50,pos=0,height=1000,
                viewport_height=600,view_mode='page',rendering_hash=1,xpointer='/body/DocFragment[2]/body/div/p/text().2'},
                account,saved.source_position))
        end
        expect(settings:patch_reading_state(id,{pending_upload_account=account,pending_upload_reason='offline',
            pending_upload_position=saved}))
    end
    local function seed_positions()
        local settings=plugin.settings
        local account=plugin.library_db:accountKey()
        for id,title in pairs({['41']='合成普通书',CB_abc='书架外的本机导入书',CB_resume='合成离线续读导入书',
            ['43']='发出后未核对的图书',['44']='外账号试验书'}) do
            expect(settings:remember_catalog_book(id,{book_id=id,title=title}))
        end
        seed_resume_book('41','7',7,18.5,'web_xhtml')
        seed_resume_book('CB_resume','10',0,27,'web_xhtml')
        expect(settings:patch_reading_state('CB_abc',{pending_upload_account=account,pending_upload_reason='upload_readback_unconfirmed',
            pending_upload_position=position('CB_abc','8',36)}))
        expect(settings:patch_reading_state('43',{source_dispatch={schema=1,account=account,book_id='43',
            position=position('43','9',41),kind='position'}}))
        local other=require('weread.lib.native_position_contract').account_key('900001')
        local foreign={cache_dir=settings.cache_dir,account_state_scope=function() return other end}
        expect(require('weread.lib.book_store').patch_reading(foreign,'44',settings:get_book_indexes()['44'],{
            pending_upload_account=other,pending_upload_position=position('44','13',91)}))
        local scope=settings:get_auth_scope()
        local current=function() return settings:auth_scope_matches(scope) end
        local archive=publish_native_reminder(settings,scope,current)
        local cre=require('document/credocument'):engineInit()
        local doc=cre.newDocView(600,800,0)
        expect(doc:loadDocument(archive.path,false))
        local pointer=doc:getNormalizedXPointer('/body/DocFragment[1]/body/p[73]/text().0')
        expect(pointer and doc:isXPointerInDocument(pointer))
        expect(require('weread.lib.native_direct_pending').save(plugin.library_db,settings,scope,archive.saved_entry,
            pointer,current,nil,23.5))
        local point={book_id='41',chapter_uid='3',chapter_idx=3,chapter_offset=12,raw_percent=17.5,summary='fixture-private-summary'}
        local store=require('weread.lib.native_position_store'):new(plugin.library_db,plugin.client)
        expect(store:begin({book_id='41',before=point,desired=point,counts={readingTime=10,recordReadingTime=20,ttsTime=0},
            version=0,shelf_sha256=string.rep('a',64),source_sha256=string.rep('b',64),file_id='synthetic-file',
            basis='raw_txt_utf16'},scope,assert(store:read()).revision))
    end
    local function verify_positions(changes)
        assert(changes.title_bar.left_button).callback()
        local controls=assert(changes._shelf_popup)
        expect(controls.buttons[2][1].text==tr('Pending reading positions'))
        controls.buttons[2][1].callback()
        wait(function() return not changes._offline_worker end)
        local list=assert(changes._shelf_popup)
        expect(list.title==tr('Pending reading positions') and #list.item_table==6)
        UI:forceRePaint()
        Device.screen:shot(assert(os.getenv('WEREAD_READING_CHANGE_SHOTS'))..'/pending-reading-positions.png')
        report.screenshots=report.screenshots+1
        local found={}
        local wanted={
            ['7']={'41','pending',18.5,'合成普通书'},
            ['10']={'CB_resume','pending',27,'合成离线续读导入书'},
            ['8']={'CB_abc','review',36,'书架外的本机导入书'},
            ['9']={'43','review',41,'发出后未核对的图书'},
            ['12']={'42','reminder',23.5,'合成其他书'},
            ['3']={'41','unsent',17.5,'合成普通书'},
        }
        local selected,ordinary
        for _,item in ipairs(list.item_table) do
            local point=assert(item.position)
            local expected=wanted[point.chapter_uid]
            expect(expected and not found[point.chapter_uid] and point.book_id==expected[1] and point.kind==expected[2]
                and point.percent==expected[3] and item.text==expected[4])
            expect(not json.encode(point):find('fixture-private',1,true))
            found[point.chapter_uid]=true
            if point.kind=='reminder' then selected=item end
            if point.chapter_uid=='7' then ordinary=item end
        end
        local restored=assert(require('weread.lib.native_position_store'):new(plugin.library_db,plugin.client):read())
        expect(restored.phase=='prepared' and restored.metadata.desired.chapter_uid=='3')
        list.items_per_page=2
        list.items_font_size=20
        list.is_enable_shortcut=false
        list:updateItems()
        local page=list:getPageNumber(ordinary.position_index)
        local other_page=page==1 and 2 or 1
        list:onGotoPage(other_page)
        list:onMenuSelect(ordinary)
        expect(not list._shelf_popup)
        list:onGotoPage(page)
        list:onMenuSelect(ordinary)
        local retired=assert(list._shelf_popup)
        list:onGotoPage(other_page)
        list:onGotoPage(page)
        retired.ok_callback()
        expect(not list._shelf_popup and not plugin._cached_chapter_open)
        list:onMenuSelect(ordinary)
        assert(list._shelf_popup).ok_callback()
        expect(plugin._cached_chapter_open and plugin._cached_chapter_open.owner==list)
        list:onGotoPage(other_page)
        list:onGotoPage(page)
        tick()
        expect(not plugin._cached_chapter_open and not require('apps/reader/readerui').instance)
        report.retired_offscreen_position_actions=true
        local excluded=focus(list,2)
        local count=#notices
        list.title_bar.left_button.callback()
        local commands=assert(list._shelf_popup)
        expect(commands.buttons[1][1].text==tr('Search pending reading positions'))
        commands.buttons[1][1].callback()
        local input=assert(list._shelf_popup)
        expect(input.title==tr('Search pending reading positions'))
        submit_search(input,'　本机导入书 ＣＢ＿ＡＢＣ　')
        expect(#list.item_table==1 and list.item_table[1].position.book_id=='CB_abc' and list.page==1)
        list:onMenuSelect(selected)
        expect(not list._shelf_popup and #notices==count)
        submit_search(search_key(list),'')
        expect(#list.item_table==6 and list.page==2
            and list:getFocusItem().entry.position.chapter_uid==excluded.position.chapter_uid)
        choose_status(open_statuses(list),'Needs review')
        expect(#list.item_table==2 and list.item_table[1].position.kind=='review' and list.item_table[2].position.kind=='review')
        submit_search(search_key(list),'ＣＢ＿ＡＢＣ')
        expect(#list.item_table==1 and list.item_table[1].position.book_id=='CB_abc')
        local obsolete=list.item_table[1]
        choose_status(open_statuses(list),'Unsent')
        expect(#list.item_table==1 and list.item_table[1].text==tr('No records match these filters.')
            and list.item_table[1].select_enabled==false)
        list:onMenuSelect(obsolete)
        expect(not list._shelf_popup and #notices==count)
        submit_search(search_key(list),'')
        expect(#list.item_table==1 and list.item_table[1].position.kind=='unsent')
        choose_status(open_statuses(list),'Offline position')
        expect(#list.item_table==1 and list.item_table[1].position.kind=='reminder')
        choose_status(open_statuses(list),'All statuses')
        expect(#list.item_table==6 and list.page==2
            and list:getFocusItem().entry.position.chapter_uid==excluded.position.chapter_uid)
        report.filtered_saved_position_status=true
        submit_search(search_key(list),'４２')
        expect(#list.item_table==1 and list.item_table[1].position.book_id=='42')
        selected=list.item_table[1]
        list:onMenuSelect(assert(selected))
        expect(list._shelf_popup.ok_text==tr('Continue on this device')
            and list._shelf_popup.text:find(tr('This E-Ink reading position is saved as a local reminder.'),1,true)~=nil)
        require('weread.ui.shelf_popup').close(list);UI:close(list)
        expect(not changes._shelf_popup and plugin._offline_changes_menu==changes)
        count=#notices
        list:onMenuSelect(selected)
        expect(#notices==count and state().requests==before.requests and state().posts==before.posts)
        report.saved_positions=true
        report.filtered_saved_positions=true
    end
    local function pending_item(id,active)
        active=active or plugin
        expect(Changes.show(active))
        local changes=assert(active._offline_changes_menu)
        wait(function() return not changes._offline_worker end)
        changes:onLeftButtonHold()
        wait(function() return not changes._offline_worker end)
        local list=assert(changes._shelf_popup)
        submit_search(search_key(list),id)
        for _,item in ipairs(list.item_table) do
            if item.position and item.position.kind=='pending' and item.position.book_id==id then return list,item end
        end
        error('pending position was missing')
    end
    local function pending_prompt(id,active,resume_uid)
        local list,item=pending_item(id,active)
        if resume_uid then expect(item.position.chapter_uid==resume_uid,'the list used the estimated chapter') end
        list:onMenuSelect(item)
        local note=assert(list._shelf_popup,'pending position did not have a resume action')
        expect(note.ok_text==tr('Continue on this device'))
        return list,note
    end
    local function during_position_dispatch(active,note,change_target)
        local close=active.closeWeReadUI
        local changed=false
        active.closeWeReadUI=function(self)
            close(self)
            if not changed then changed=true;change_target() end
        end
        note.ok_callback()
        wait(function() return not active._cached_chapter_open end)
        active.closeWeReadUI=close
        expect(changed)
    end
    local function replace_archive(path)
        local original=assert(io.open(path,'rb'))
        local bytes=assert(original:read('*a'))
        original:close()
        expect(os.rename(path,path..'.dispatch-original'))
        local twin=assert(io.open(path,'wb'))
        assert(twin:write(bytes))
        assert(twin:close())
    end
    local function restore_archive(path)
        expect(os.remove(path) and os.rename(path..'.dispatch-original',path))
    end
    local function verify_resume(id,uid,report_field)
        report.phase='resuming_pending_position'
        local requests=state().requests
        local settings=plugin.settings
        local Reader=require('apps/reader/readerui')
        local Popup=require('weread.ui.shelf_popup')
        local pending=assert(settings:get_book(id).pending_upload_position)
        local path=assert(settings:get_book(id).cached_chapters[uid])
        local function prompt(active) return pending_prompt(id,active) end
        connected=true
        local list,note=prompt()
        assert(os.rename(path,path..'.missing'))
        note.ok_callback()
        wait(function() return not plugin._cached_chapter_open end)
        expect(not Reader.instance and not list._shelf_popup and notices[#notices]==tr('The saved offline position changed. Please open it again.'))
        UI:close(UI:getTopmostVisibleWidget())
        assert(os.rename(path..'.missing',path))
        list,note=prompt()
        local changed=settings:get_book(id).pending_upload_position
        changed.chapter_offset=changed.chapter_offset+1
        expect(settings:patch_reading_state(id,{pending_upload_position=changed}))
        note.ok_callback()
        wait(function() return not plugin._cached_chapter_open end)
        expect(not Reader.instance and not list._shelf_popup and notices[#notices]==tr('The saved offline position changed. Please open it again.'))
        UI:close(UI:getTopmostVisibleWidget())
        expect(settings:patch_reading_state(id,{pending_upload_position=pending}))
        list,note=prompt()
        Popup.close(list)
        note.ok_callback()
        expect(not plugin._cached_chapter_open and not Reader.instance)
        local _,dispatch_note=prompt()
        during_position_dispatch(plugin,dispatch_note,function() replace_archive(path) end)
        assert(not Reader.instance,'replaced pending EPUB reached the reader')
        expect(notices[#notices]==tr('The saved offline position changed. Please open it again.'))
        close_notice()
        restore_archive(path)
        expect(require('weread.lib.progress_readback').same_intent(settings:get_book(id).pending_upload_position,pending))
        no_requests(requests)
        report.refused_pending_archive_at_dispatch=true
        if id=='41' then
            _,dispatch_note=prompt()
            local newer=assert(settings:get_book(id).pending_upload_position)
            newer.chapter_offset=newer.chapter_offset+1
            during_position_dispatch(plugin,dispatch_note,function()
                expect(settings:patch_reading_state(id,{pending_upload_position=newer}))
            end)
            expect(not Reader.instance and notices[#notices]==tr('The saved offline position changed. Please open it again.'))
            expect(require('weread.lib.progress_readback').same_intent(settings:get_book(id).pending_upload_position,newer))
            close_notice()
            expect(settings:patch_reading_state(id,{pending_upload_position=pending}))
            report.refused_newer_pending_at_dispatch=true
        end
        list,note=prompt()
        expect(list._shelf_popup==note)
        connected=id=='41'
        note.ok_callback()
        local opening=assert(plugin._cached_chapter_open)
        note.ok_callback()
        expect(plugin._cached_chapter_open==opening)
        connected=true
        local function at_pending()
            local active=Reader.instance
            local sync=active and active.weread and active.weread.progress_sync
            local point=sync and sync:current_source_target()
            return point and point.book_id==id and point.chapter_uid==uid
                and point.file_id==pending.source_position.file_id
                and point.chapter_offset==pending.source_position.chapter_offset
        end
        wait(at_pending)
        local reader=assert(Reader.instance)
        no_requests(requests)
        expect(reader.document.file==path)
        local active=assert(reader.weread)
        local sync=active.progress_sync
        local LocalExport=require('weread.lib.local_export')
        local readback=require('weread.lib.progress_readback')
        expect(LocalExport.in_local_resume(active) and not active._startup_shelf_sync
            and not active.read_report.task and not sync.pull_job)
        local _,_,report_target=active.read_report:resolve_target()
        expect(report_target=='saved_position_local_only')
        active:onNetworkConnected();tick()
        expect(not active.read_report.task and not sync.pull_job and state().requests==requests)
        expect(readback.same_intent(active.settings:get_book(id).pending_upload_position,pending))
        local page=reader:getCurrentPage()
        reader.rolling:onGotoPage(page==1 and 2 or 1)
        tick()
        expect(reader:getCurrentPage()~=page and not sync.file_resume)
        expect(sync:checkpoint_local('fixture_offline_followup') and not readback.same_intent(
            active.settings:get_book(id).pending_upload_position,pending))
        connected=id=='CB_resume'
        if not connected then active:onNetworkDisconnected() end
        expect(active.settings:patch_reading_state(id,{pending_upload_reason='offline',pending_upload_position=pending}))
        list,note=prompt(active)
        expect(list._shelf_popup==note)
        note.ok_callback()
        wait(at_pending)
        expect(Reader.instance==reader and readback.same_intent(active.settings:get_book(id).pending_upload_position,pending))
        connected=true;active:onNetworkConnected();tick()
        expect(state().requests==requests)
        if id=='CB_resume' then
            -- Stop before the progress transport to check that the explicit action
            -- leaves the local guard in place and enters the normal manual pull.
            local pull=sync._pull
            local manual=false
            sync._pull=function(_,options)
                if options.manual then manual=true end
                return true
            end
            expect(sync:sync_now() and manual and LocalExport.in_local_resume(active))
            sync._pull=pull
        end
        reader:onClose()
        wait(function() return not Reader.instance end)
        expect(require('weread.lib.progress_readback').same_intent(plugin.settings:get_book(id).pending_upload_position,pending))
        expect(state().requests==requests)
        report[report_field]=true
    end
    local function verify_alternate_resume(id,uid,combined_origin,report_field)
        report.phase='resuming_alternate_epub'
        local settings=plugin.settings
        local Archive=require('weread.lib.source_archive')
        local Content=require('weread.lib.content')
        local Identity=require('weread.lib.book_file_identity')
        local Source=require('weread.lib.position_source')
        local snapshots=require('weread.lib.cached_book_search')
        local Resume=require('weread.ui.read_resume')
        local Reader=require('apps/reader/readerui')
        local book=assert(settings:get_book(id))
        local saved=assert(book.pending_upload_position)
        local single=assert(book.cached_chapters[uid])
        local chapter=assert(Content.load_catalog_cache(plugin.client,settings,book))[1]
        local original=assert(snapshots.snapshot(single,id,uid))
        local raw=original.record.raw
        local extra={chapterUid='1',chapterIdx=1,title='组合副本首章',wordCount=100}
        local compatible=assert(Content.save_book_epub(settings,book,combined_origin and {chapter} or {extra,chapter},
            {['1']='<html><body><p>组合首段。</p></body></html>',[uid]=raw},'alternate-pending-resume',nil,'',nil,
            Identity.capture(book),{[uid]=assert(Source.capture(book,chapter,raw,'web_xhtml'))}))
        local changed=raw:gsub('73。','73 修改。',1)
        expect(raw~=changed)
        local bad=assert(Content.save_book_epub(settings,book,{extra,chapter},{['1']=raw,[uid]=changed},
            'unmatched-pending-resume',nil,'',nil,Identity.capture(book),
            {[uid]=assert(Source.capture(book,chapter,changed,'web_xhtml'))}))
        local selected=assert(snapshots.snapshot(compatible,id,uid))
        expect(selected.identity.file_id~=original.identity.file_id and selected.record.raw_sha256==original.record.raw_sha256
            and selected.record.render_path~=original.record.render_path)
        local function register(full,mapped)
            local books=settings:get('books',{})
            books[id].cached_full_book,books[id].cached_file=full,nil
            books[id].cached_chapters={[uid]=mapped}
            books[id]._library_account_key=plugin.library_db:accountKey()
            settings:set('books',books);settings:flush()
        end
        local missing,replacement,bound=single,compatible,selected
        if combined_origin then
            missing,replacement,bound=compatible,single,original
            local source_position={}
            for key,value in pairs(saved.source_position) do source_position[key]=value end
            source_position.file_id,source_position.render_path=selected.identity.file_id,selected.record.render_path
            local point={}
            for key,value in pairs(saved) do point[key]=value end
            point.source_position=source_position
            expect(settings:patch_reading_state(id,{pending_upload_position=point}))
        end
        local pending=assert(settings:get_book(id).pending_upload_position)
        local function pending_unchanged()
            local after=assert(settings:get_book(id).pending_upload_position)
            return require('weread.lib.progress_readback').same_intent(after,pending)
                and Resume.same_position(after.source_position,pending.source_position)
        end
        local intent_store=require('weread.lib.native_position_store'):new(plugin.library_db,plugin.client)
        local receipt=assert(intent_store:read())
        local requests=state().requests
        connected=false
        expect(os.rename(missing,missing..'.missing'))
        register(bad,missing)
        local _,note=pending_prompt(id)
        note.ok_callback()
        wait(function() return not plugin._cached_chapter_open end)
        expect(not Reader.instance and pending_unchanged()
            and notices[#notices]==tr('The saved offline position changed. Please open it again.'))
        close_notice()
        register(compatible,single)
        _,note=pending_prompt(id)
        local read=Archive.read
        Archive.read=function(path,...)
            if path==replacement then socket.sleep(1) end
            return read(path,...)
        end
        note.ok_callback()
        expect(plugin._cached_chapter_open)
        wait(function() return plugin.busy_message end)
        plugin.busy_message:onTapClose()
        Archive.read=read
        expect(not plugin._cached_chapter_open and not Reader.instance and pending_unchanged())
        if not combined_origin then
            _,note=pending_prompt(id)
            local Open=require('weread.ui.cached_chapter_open')
            local stamp=Open.stamp
            local replaced=false
            Open.stamp=function(path)
                -- The worker verified the old file; replace it when the
                -- result reaches the parent and must be rechecked.
                if path==replacement and tonumber(ffi.C.getpid())==parent then
                    Open.stamp=stamp
                    expect(os.rename(path,path..'.replacement-race'))
                    expect(os.rename(bad,path))
                    replaced=true
                end
                return stamp(path)
            end
            note.ok_callback()
            wait(function() return not plugin._cached_chapter_open end)
            Open.stamp=stamp
            expect(replaced and not Reader.instance and pending_unchanged()
                and notices[#notices]==tr('The saved offline position changed. Please open it again.'))
            close_notice()
            expect(os.rename(replacement,bad))
            expect(os.rename(replacement..'.replacement-race',replacement))
            report.stale_pending_epub_rejected=true
        end
        _,note=pending_prompt(id)
        note.ok_callback()
        wait(function() return not plugin._cached_chapter_open end)
        expect(Reader.instance and Reader.instance.document.file==replacement)
        local reader=Reader.instance
        local active=assert(reader.weread)
        wait(function()
            local point=active.progress_sync:current_source_target()
            return point and point.book_id==id and point.chapter_uid==uid and point.file_id==bound.identity.file_id
                and point.render_path==bound.record.render_path and point.chapter_offset==pending.source_position.chapter_offset
        end)
        expect(reader:getCurrentPage()>1 and require('weread.lib.local_export').in_local_resume(active))
        reader:onClose()
        wait(function() return not Reader.instance end)
        expect(pending_unchanged() and assert(intent_store:read()).revision==receipt.revision)
        no_requests(requests)
        expect(os.rename(missing..'.missing',missing))
        register(nil,single)
        expect(settings:patch_reading_state(id,{pending_upload_position=saved}))
        report[report_field]=true
    end
    local function verify_paused_resume(id,uid,kind,report_field)
        report.phase='resuming_paused_download_'..kind
        local settings=plugin.settings
        local Reader=require('apps/reader/readerui')
        local Content=require('weread.lib.content')
        local Source=require('weread.lib.position_source')
        local Resume=require('weread.ui.read_resume')
        local Readback=require('weread.lib.progress_readback')
        local Plan=require('weread.lib.native_direct_batch_plan')
        local scope=assert(settings:get_auth_scope())
        local function live() return settings:auth_scope_matches(scope) end
        local store=Plan:new(plugin.library_db,scope,kind)
        local book=assert(settings:get_book(id))
        local pending=assert(book.pending_upload_position)
        local version=pending.source_position.book_version
        local original=assert(book.cached_chapters[uid])
        local snapshot=assert(require('weread.lib.cached_book_search').snapshot(original,id,uid))
        local format,raw=snapshot.record.format,snapshot.record.raw
        local chapter
        for _,item in ipairs(assert(Content.load_catalog_cache(plugin.client,settings,book))) do
            if item.chapterUid==uid then chapter=item;break end
        end
        assert(chapter)
        local parts={chapter}
        if kind=='standard' then
            parts[2]={chapterUid='99',chapterIdx=3,title='尚未下载',wordCount=300}
        end
        local dir=Content.book_resolved_dir(settings,id,book)
        local lease=assert(require('weread.lib.book_operation').prepare(dir))
        local catalog=assert(Plan.standard_catalog(id,version,parts))
        local plan=assert(store:begin(catalog,nil,nil,live,store:catalogSlot(catalog)))
        local selection=kind=='selected'
            and require('weread.lib.crypto').sha256_hex(store.account..':'..plan.digest)
        local workspace=assert(Content.open_full_download_workspace(settings,book,selection or nil,nil,nil,plan.slot))
        workspace.checkpoint_scope=assert(store:checkpointScope(plan))
        assert(Content.save_download_catalog(workspace,parts,kind=='standard'))
        assert(Content.save_full_download_css(workspace,''))
        lease:release()
        local function save_checkpoint(text)
            local owner=assert(require('weread.lib.book_operation').open(dir,false))
            local reference=assert(Source.capture(book,chapter,text,format))
            local receipt=assert(Content.store_position_source(workspace,book,chapter,reference))
            local rendered=format=='web_txt' and assert(Content.txt_to_xhtml(text)) or text
            assert(Content.save_full_download_chapter(workspace,chapter,1,rendered,version,receipt))
            owner:release()
        end
        local function pending_unchanged()
            local after=assert(settings:get_book(id))
            return after.pending_upload_reason==book.pending_upload_reason
                and after.pending_upload_account==book.pending_upload_account
                and Readback.same_intent(after.pending_upload_position,pending)
                and Resume.same_position(after.pending_upload_position.source_position,pending.source_position)
        end
        local requests=state().requests
        expect(os.rename(original,original..'.paused-original'))
        save_checkpoint(raw:gsub('73。','73 修改。',1))
        local other=home..'/paused-origin-'..kind..'.html'
        local file=assert(io.open(other,'wb'))
        assert(file:write('<html><body>'..string.rep('<p>另一本本地书</p>',120)..'</body></html>'))
        assert(file:close())
        connected=false
        plugin:openFile(other)
        wait(function() return Reader.instance and Reader.instance.document.file==other end)
        local reader=assert(Reader.instance)
        local active=assert(reader.weread)
        local page=reader:getCurrentPage()
        local _,note=pending_prompt(id,active,uid)
        note.ok_callback()
        wait(function() return not active._cached_chapter_open end)
        expect(Reader.instance==reader and reader:getCurrentPage()==page
            and pending_unchanged() and settings:get_book(id).cached_chapters[uid]==original,
            'changed paused source displaced the reader or registered another copy')
        close_notice()
        save_checkpoint(raw)
        local _,obsolete=pending_prompt(id,active,uid)
        local Open=require('weread.ui.cached_chapter_open')
        local start=Open.start
        local replaced=false
        Open.start=function(target,owner,current,task,done,options)
            if target~=active or not options or not options.cleanup then
                return start(target,owner,current,task,done,options)
            end
            return start(target,owner,current,task,function(result)
                if result and result.copy and not replaced then
                    local newer=assert(settings:get_book(id).pending_upload_position)
                    if format=='web_txt' and pending.is_full_book then newer.chapter_uid='97'
                    else newer.chapter_offset=newer.chapter_offset+1 end
                    expect(settings:patch_reading_state(id,{pending_upload_position=newer}))
                    replaced=true
                end
                return done(result)
            end,options)
        end
        obsolete.ok_callback()
        wait(function() return not active._cached_chapter_open end)
        Open.start=start
        expect(replaced and Reader.instance==reader and reader:getCurrentPage()==page
            and settings:get_book(id).cached_chapters[uid]==original and not pending_unchanged(),
            'obsolete paused resume published a chapter or overwrote the newer pending point')
        expect(settings:patch_reading_state(id,{pending_upload_position=pending}))
        close_notice()
        local _,ready=pending_prompt(id,active,uid)
        ready.ok_callback()
        wait(function() return not active._cached_chapter_open end)
        expect(Reader.instance and Reader.instance~=reader and Reader.instance.document.file~=original,
            'exact paused source was not opened')
        local reopened=assert(Reader.instance)
        local opened=assert(reopened.weread)
        wait(function()
            local point=opened.progress_sync:current_source_target()
            return point and point.book_id==id and point.chapter_uid==uid
                and point.chapter_offset==pending.source_position.chapter_offset
                and point.raw_sha256==pending.source_position.raw_sha256
        end)
        expect(reopened:getCurrentPage()>1 and require('weread.lib.local_export').in_local_resume(opened)
            and not opened.read_report.task and not opened.progress_sync.pull_job)
        local restored=assert(settings:get_book(id).cached_chapters[uid])
        expect(reopened.document.file==restored and pending_unchanged())
        reopened:onClose()
        wait(function() return not Reader.instance end)
        local retained=assert(store:read(id,live,plan.slot))
        expect(retained.revision==plan.revision and not retained.completed and pending_unchanged())
        no_requests(requests)
        expect(os.rename(original..'.paused-original',original) and os.remove(other))
        local books=settings:get('books',{})
        books[id].cached_chapters[uid]=original
        settings:set('books',books);expect(settings:flush())
        report[report_field]=true
    end
    local function verify_native_resume()
        report.phase='resuming_native_reminder'
        local Reader=require('apps/reader/readerui')
        local Store=require('weread.lib.native_direct_pending')
        local Cache=require('weread.lib.native_direct_cache')
        local Popup=require('weread.ui.shelf_popup')
        local settings=plugin.settings
        local scope=settings:get_auth_scope()
        local live=function() return settings:auth_scope_matches(scope) end
        local requests=state().requests
        local intent_store=require('weread.lib.native_position_store'):new(plugin.library_db,plugin.client)
        local intent=assert(intent_store:read())
        local function inventory(host,id)
            expect(Changes.show(host))
            local changes=assert(host._offline_changes_menu)
            wait(function() return not changes._offline_worker end)
            changes:onLeftButtonHold()
            wait(function() return not changes._offline_worker end)
            local list=assert(changes._shelf_popup)
            submit_search(search_key(list),id)
            return list,changes
        end
        local function prompt(host)
            local list=inventory(host,'４２')
            local item=assert(list.item_table[1])
            expect(#list.item_table==1 and item.position.book_id=='42' and item.position.kind=='reminder'
                and not item.position.xpointer and not item.position.file_id)
            list:onMenuSelect(item)
            local dialog=assert(list._shelf_popup)
            expect(dialog.ok_text==tr('Continue on this device'))
            return dialog,item.position,list
        end
        local dialog,projected=prompt(plugin)
        local record=assert(Store.resume_position(plugin.library_db,settings,scope,projected,live))
        local entry,file=Cache.open_reminder(settings,scope.vid,record,live)
        expect(entry and file)
        local path=file.path
        expect(os.rename(path,path..'.missing'))
        dialog.ok_callback()
        wait(function() return not plugin._cached_chapter_open end)
        expect(not Reader.instance and notices[#notices]==tr('The saved offline position changed. Please open it again.'))
        close_notice()
        expect(os.rename(path..'.missing',path))
        expect(Store.save(plugin.library_db,settings,scope,entry,'/body/not_a_valid_pointer.0',live,record,23.5))
        local invalid=assert(Store.read(plugin.library_db,settings,scope,entry,live))
        dialog=prompt(plugin);dialog.ok_callback()
        wait(function() return not plugin._cached_chapter_open end)
        expect(not Reader.instance and notices[#notices]==tr('The saved offline position changed. Please open it again.'))
        close_notice()
        dialog=prompt(plugin)
        expect(Store.save(plugin.library_db,settings,scope,entry,record.xpointer,live,invalid,23.5))
        dialog.ok_callback()
        wait(function() return not plugin._cached_chapter_open end)
        expect(not Reader.instance and notices[#notices]==tr('The saved offline position changed. Please open it again.'))
        close_notice()
        dialog=prompt(plugin)
        local old_menu=assert(plugin._offline_changes_menu._shelf_popup)
        Popup.close(old_menu)
        dialog.ok_callback()
        expect(not Reader.instance and not plugin._cached_chapter_open)
        local original_path=home..'/synthetic-other-document.html'
        local other_file=assert(io.open(original_path,'wb'))
        assert(other_file:write('<html><body>'..string.rep('<p>独立阅读文档</p>',160)..'</body></html>'))
        assert(other_file:close())
        plugin:openFile(original_path)
        wait(function() return Reader.instance and Reader.instance.document.file==original_path end)
        local original_reader=assert(Reader.instance)
        expect(not require('weread.lib.local_export').in_local_resume(original_reader.weread))
        local prepare=original_reader.weread.progress_sync.prepare_close
        local protected_departure=false
        original_reader.weread.progress_sync.prepare_close=function(self,source_position,local_only)
            protected_departure=local_only
            return prepare(self,source_position,local_only)
        end
        original_reader.rolling:onGotoPage(2);tick()
        local original_page=original_reader:getCurrentPage()
        expect(Store.save(plugin.library_db,settings,scope,entry,'/body/not_a_valid_pointer.0',live,record,23.5))
        invalid=assert(Store.read(plugin.library_db,settings,scope,entry,live))
        dialog=prompt(original_reader.weread);dialog.ok_callback()
        wait(function() return not original_reader.weread._cached_chapter_open end)
        expect(Reader.instance==original_reader and original_reader:getCurrentPage()==original_page)
        close_notice()
        expect(Store.save(plugin.library_db,settings,scope,entry,record.xpointer,live,invalid,23.5))
        local departing=original_reader.weread.progress_sync
        local generation=departing.navigation_generation
        dialog=prompt(original_reader.weread)
        during_position_dispatch(original_reader.weread,dialog,function() replace_archive(path) end)
        expect(Reader.instance==original_reader and original_reader:getCurrentPage()==original_page
            and not protected_departure and departing.navigation_generation==generation
            and notices[#notices]==tr('The saved offline position changed. Please open it again.'))
        close_notice()
        restore_archive(path)
        local saved_reminder=assert(Store.read(plugin.library_db,settings,scope,entry,live))
        expect(saved_reminder.xpointer==record.xpointer)
        no_requests(requests)
        report.refused_native_pending_archive_at_dispatch=true

        generation=departing.navigation_generation
        dialog=prompt(original_reader.weread)
        during_position_dispatch(original_reader.weread,dialog,function()
            expect(Store.save(plugin.library_db,settings,scope,entry,'/body/a_new_pending_pointer.0',live,saved_reminder,23.5))
        end)
        expect(Reader.instance==original_reader and original_reader:getCurrentPage()==original_page
            and not protected_departure and departing.navigation_generation==generation
            and notices[#notices]==tr('The saved offline position changed. Please open it again.'))
        close_notice()
        local newer_reminder=assert(Store.read(plugin.library_db,settings,scope,entry,live))
        expect(newer_reminder.xpointer=='/body/a_new_pending_pointer.0'
            and Store.save(plugin.library_db,settings,scope,entry,record.xpointer,live,newer_reminder,23.5))
        report.refused_newer_native_pending_at_dispatch=true
        dialog=prompt(original_reader.weread)
        connected=true
        local index=file.path:match('^(.*)/[^/]+$')..'/entry.txt'
        expect(os.remove(index))
        dialog.ok_callback();dialog.ok_callback()
        local function at_reminder()
            local current=Reader.instance
            return current and current.document.file==path and current.document:isXPointerInCurrentPage(record.xpointer)
        end
        wait(at_reminder)
        expect(require('libs/libkoreader-lfs').attributes(index,'mode')=='file')
        report.resumed_native_reminder_after_index_recovery=true
        local opened=assert(Reader.instance)
        local active=assert(opened.weread)
        expect(opened:getCurrentPage()>1 and state().requests==requests and protected_departure)
        expect(require('weread.lib.local_export').in_local_resume(active))
        local reconnect=assert(active._native_direct_reconnect)
        expect(reconnect.offline and not reconnect.dialog and not active._native_auto_time and not active.read_report.task)
        wait(function() return not active._native_home_resume end)
        local verified_archive=assert(Cache.open(settings,scope.vid,entry.book_id,entry,live,false,true))
        expect(reconnect.render_sha256==verified_archive.render_sha256 and type(reconnect.render_sha256)=='string')
        active:onNetworkDisconnected();active:onNetworkConnected();tick()
        expect(reconnect.offline and not reconnect.dialog and not reconnect.task and not active._native_auto_time
            and state().requests==requests)
        opened.rolling:onGotoPage(1);tick()
        expect(not at_reminder())
        local first_page=opened:getCurrentPage()
        expect(Store.save(plugin.library_db,settings,scope,entry,'/body/not_a_valid_pointer.0',live,record,23.5))
        invalid=assert(Store.read(plugin.library_db,settings,scope,entry,live))
        dialog=prompt(active);dialog.ok_callback()
        wait(function() return not active._cached_chapter_open end)
        expect(Reader.instance==opened and opened:getCurrentPage()==first_page)
        close_notice()
        expect(Store.save(plugin.library_db,settings,scope,entry,record.xpointer,live,invalid,23.5))
        dialog=prompt(active)
        dialog.ok_callback();wait(at_reminder)
        expect(Reader.instance==opened and state().requests==requests)
        local reconnect_ui=require('weread.ui.native_direct_reconnect')
        expect(reconnect_ui.open_manual(active,entry,assert(Store.read(active.library_db,active.settings,scope,entry,live))))
        wait(function() return reconnect.dialog end)
        expect(reconnect.dialog and state().requests==requests)
        opened:onClose();wait(function() return not Reader.instance end)
        expect(assert(Store.read(plugin.library_db,settings,scope,entry,live)).xpointer==record.xpointer)
        local after=assert(intent_store:read())
        expect(after.revision==intent.revision and after.phase==intent.phase and state().requests==requests)
        report.resumed_native_offline_reminder=true

        report.phase='resuming_equivalent_native_reminder'
        local digest=verified_archive.render_sha256
        local old_reminder=assert(Store.read(plugin.library_db,settings,scope,entry,live))
        expect(Store.save(plugin.library_db,settings,scope,entry,record.xpointer,live,old_reminder,23.5,nil,digest))
        expect(os.rename(path,path..'.missing'))

        -- Same raw source, book and file identity can produce different
        -- rendered XHTML after a formatter change.
        local Content=require('weread.lib.content')
        local original_render=Content.single_chapter_xhtml
        Content.single_chapter_xhtml=function(...)
            local rendered=original_render(...)
            return (rendered:gsub('</body>','<p>不同的本机排版</p></body>',1))
        end
        local different=publish_native_reminder(settings,scope,live)
        Content.single_chapter_xhtml=original_render
        local changed_copy=assert(Cache.open(settings,scope.vid,entry.book_id,different.saved_entry,live,false,true))
        expect(different.saved_entry.key==entry.key and changed_copy.file_id==entry.file_id and changed_copy.render_sha256~=digest)
        plugin:openFile(original_path)
        wait(function() return Reader.instance and Reader.instance.document.file==original_path end)
        local previous=Reader.instance
        previous.rolling:onGotoPage(2);tick()
        local previous_page=previous:getCurrentPage()
        dialog=prompt(previous.weread);dialog.ok_callback()
        wait(function() return not previous.weread._cached_chapter_open end)
        expect(Reader.instance==previous and previous:getCurrentPage()==previous_page)
        close_notice()

        local equivalent=publish_native_reminder(settings,scope,live)
        expect(equivalent.path~=path and equivalent.path~=different.path and equivalent.saved_entry.key==entry.key)
        dialog=prompt(previous.weread);dialog.ok_callback()
        wait(function() return not previous.weread._cached_chapter_open end)
        expect(Reader.instance and Reader.instance.document.file==equivalent.path)
        local alternative=Reader.instance
        wait(function() return alternative.document:isXPointerInCurrentPage(record.xpointer) end)
        expect(require('weread.lib.local_export').in_local_resume(alternative.weread) and alternative:getCurrentPage()>1
            and not alternative.weread._native_direct_reconnect.dialog and state().requests==requests)
        alternative:onClose();wait(function() return not Reader.instance end)
        local still_saved=assert(Store.read(plugin.library_db,settings,scope,entry,live))
        expect(still_saved.copy==record.copy and still_saved.xpointer==record.xpointer and still_saved.render_sha256==digest
            and not Store.read(plugin.library_db,settings,scope,equivalent.saved_entry,live)
            and assert(intent_store:read()).revision==intent.revision and state().requests==requests)
        connected=false
        dialog=prompt(plugin);dialog.ok_callback()
        wait(function() return Reader.instance and Reader.instance.document.file==equivalent.path
            and Reader.instance.document:isXPointerInCurrentPage(record.xpointer) end)
        alternative=Reader.instance
        local alternative_host=alternative.weread
        wait(function() return not alternative_host._native_home_resume end)
        alternative.rolling:onGotoPage(alternative:getCurrentPage()+2);tick()
        local advanced_pointer=alternative.document:getXPointer()
        expect(not alternative.document:isXPointerInCurrentPage(record.xpointer) and advanced_pointer~=record.xpointer)
        local advanced_reconnect=assert(alternative_host._native_direct_reconnect)
        expect(advanced_reconnect.dirty and advanced_reconnect.autosave_task)
        local old_copy=equivalent.path..'.replaced'
        expect(os.rename(equivalent.path,old_copy))
        local swapped=assert(io.open(equivalent.path,'wb'))
        assert(swapped:write('replaced EPUB'));assert(swapped:close())
        advanced_reconnect.autosave_task()
        expect(assert(Store.read(plugin.library_db,settings,scope,entry,live)).xpointer==record.xpointer
            and not Store.read(plugin.library_db,settings,scope,equivalent.saved_entry,live))
        -- Returning the old inode changes ctime. The active reader still lacks
        -- a current archive receipt, so use a fresh verified open to save again.
        local second=os.time()
        while os.time()==second do socket.sleep(.01) end
        expect(os.rename(old_copy,equivalent.path))
        expect(not require('weread.ui.cached_chapter_open').exact_active_file(alternative_host,equivalent.path))
        alternative:onClose();wait(function() return not Reader.instance end)
        expect(assert(Store.read(plugin.library_db,settings,scope,entry,live)).xpointer==record.xpointer
            and not Store.read(plugin.library_db,settings,scope,equivalent.saved_entry,live))
        dialog=prompt(plugin);dialog.ok_callback()
        wait(function() return Reader.instance and Reader.instance.document.file==equivalent.path
            and Reader.instance.document:isXPointerInCurrentPage(record.xpointer) end)
        alternative=Reader.instance
        alternative_host=alternative.weread
        wait(function() return not alternative_host._native_home_resume end)
        alternative.rolling:onGotoPage(alternative:getCurrentPage()+2);tick()
        expect(alternative.document:getXPointer()==advanced_pointer)
        advanced_reconnect=assert(alternative_host._native_direct_reconnect)
        assert(advanced_reconnect.autosave_task)()
        local advanced=Store.read(plugin.library_db,settings,scope,equivalent.saved_entry,live)
        expect(advanced and advanced.xpointer==advanced_pointer and advanced.render_sha256==digest)
        alternative:onClose();wait(function() return not Reader.instance end)
        dialog=prompt(plugin);dialog.ok_callback()
        wait(function() return Reader.instance and Reader.instance.document.file==equivalent.path
            and Reader.instance.document:isXPointerInCurrentPage(advanced_pointer) end)
        expect(state().requests==requests and assert(intent_store:read()).revision==intent.revision)
        Reader.instance:onClose();wait(function() return not Reader.instance end)
        expect(Store.remove(plugin.library_db,settings,scope,equivalent.saved_entry,advanced,live))
        expect(Store.save(plugin.library_db,settings,scope,entry,record.xpointer,live,nil,23.5,nil,digest))
        expect(os.rename(path..'.missing',path))
        report.resumed_equivalent_native_offline_reminder=true
        report.advanced_equivalent_native_offline_reminder=true

        report.phase='cancelling_unsent_native_position'
        connected=false
        plugin:openFile(original_path)
        wait(function() return Reader.instance and Reader.instance.document.file==original_path end)
        local independent=assert(Reader.instance)
        independent.weread.showInfo=plugin.showInfo
        independent.rolling:onGotoPage(2);tick()
        local page=independent:getCurrentPage()
        local function unsent_prompt()
            local list,changes=inventory(independent.weread,'４１')
            expect(#list.item_table==2)
            for _,item in ipairs(list.item_table) do
                local entry_position=item.position
                if entry_position and entry_position.kind=='unsent' then
                    expect(type(entry_position.cancel_stamp)=='string' and #entry_position.cancel_stamp==64
                        and not entry_position.id and not entry_position.metadata)
                    list:onMenuSelect(item)
                    local undo=assert(list._shelf_popup)
                    expect(undo.ok_text==tr('Cancel unsent change'))
                    return undo,list,changes
                end
            end
            error('missing prepared journal cancellation')
        end
        local keep=assert(Store.read(plugin.library_db,settings,scope,entry,live))
        local saved_pending=assert(settings:get_book('41').pending_upload_position)
        local undo,position_list,changes=unsent_prompt()
        Popup.close(position_list);undo.ok_callback()
        expect(not changes._offline_worker and intent_store:owns(intent,'prepared'))
        undo,position_list,changes=unsent_prompt()
        expect(intent_store:finish(intent,'prepared'))
        local replacement=assert(intent_store:begin(intent.metadata,scope,intent_store:read().revision))
        undo.ok_callback()
        wait(function() return not changes._offline_worker end)
        expect(intent_store:owns(replacement,'prepared') and #position_list.item_table==2
            and notices[#notices]==tr('The saved offline position changed. Please open it again.'))
        close_notice()
        undo,position_list,changes=unsent_prompt()
        undo.ok_callback();undo.ok_callback()
        expect(changes._offline_worker)
        wait(function() return not changes._offline_worker end)
        local cancelled=assert(intent_store:read())
        expect(cancelled.phase=='idle' and cancelled.revision==replacement.revision+1
            and not intent_store:advance(replacement,'prepared','pending'))
        expect(Reader.instance==independent and independent:getCurrentPage()==page and state().requests==requests)
        expect(#position_list.item_table==1 and position_list.item_table[1].position.kind=='pending')
        expect(require('weread.lib.progress_readback').same_intent(settings:get_book('41').pending_upload_position,saved_pending))
        expect(assert(Store.read(plugin.library_db,settings,scope,entry,live)).xpointer==keep.xpointer
            and notices[#notices]==tr('The saved offline change was removed.'))
        close_notice()
        expect(search_key(position_list):getInputText()=='４１')
        Popup.close(position_list)
        report.cancelled_native_unsent_position=true

        report.phase='removing_native_reminder'
        local function removal_prompt()
            local details,_,list=prompt(independent.weread)
            local action=assert(details.other_buttons[1][1])
            expect(action.text==tr('Remove offline reminder'))
            action.callback()
            local confirm=assert(list._shelf_popup)
            expect(confirm.ok_text==tr('Remove reminder') and confirm.cancel_text==tr('Keep reminder'))
            return confirm,list
        end
        local cancel,cancel_list=removal_prompt()
        Popup.close(cancel_list)
        cancel.ok_callback()
        expect(Store.read(plugin.library_db,settings,scope,entry,live))
        local stale=removal_prompt()
        local old=assert(Store.read(plugin.library_db,settings,scope,entry,live))
        expect(Store.save(plugin.library_db,settings,scope,entry,'/body/replaced',live,old,28))
        stale.ok_callback()
        expect(notices[#notices]==tr('Could not remove the offline reminder. It was kept.')
            and assert(Store.read(plugin.library_db,settings,scope,entry,live)).xpointer=='/body/replaced')
        close_notice()
        local confirm,list=removal_prompt()
        local missing=path..'.missing'
        expect(os.rename(path,missing))
        confirm.ok_callback()
        confirm.ok_callback()
        expect(notices[#notices]==tr('Offline reminder removed.') and not Store.read(plugin.library_db,settings,scope,entry,live))
        expect(Reader.instance==independent and independent:getCurrentPage()==page)
        close_notice()
        expect(#list.item_table==1 and list.item_table[1].text==tr('No matching books.'))
        submit_search(search_key(list),'')
        expect(#list.item_table==4 and list.page==1)
        local preserved={}
        for _,item in ipairs(list.item_table) do
            local preserved_position=assert(item.position)
            expect(preserved_position.kind~='reminder')
            preserved[preserved_position.kind]=(preserved[preserved_position.kind] or 0)+1
        end
        expect(preserved.pending==2 and preserved.review==2 and not preserved.unsent)
        local latest=assert(intent_store:read())
        expect(latest.revision==cancelled.revision and latest.phase==cancelled.phase and state().requests==requests)
        expect(os.rename(missing,path))
        Changes.cancel(independent.weread)
        independent:onClose();wait(function() return not Reader.instance end)
        report.removed_native_offline_reminder=true

        report.phase='reviewing_native_position'
        local prepared_record=assert(intent_store:begin(intent.metadata,scope,intent_store:read().revision))
        local claimed=assert(intent_store:advance(prepared_record,'prepared','pending'))
        local function review_prompt(review_menu)
            for _,item in ipairs(review_menu.item_table) do
                if item.position and item.position.review_stamp then
                    expect(item.position.kind=='review' and not item.position.metadata and not item.position.id)
                    review_menu:onMenuSelect(item)
                    return review_menu._shelf_popup
                end
            end
            error('missing pending native journal review')
        end
        local offline_list=inventory(plugin,'４１')
        expect(not review_prompt(offline_list) and not plugin._native_position_review_ui)
        no_requests(requests);close_notice()
        connected=true;position_review=true
        local check=assert(review_prompt(offline_list))
        expect(check.ok_text==tr('Check cloud position') and intent_store:owns(claimed,'pending'))
        local acknowledged=assert(intent_store:advance(claimed,'pending','acknowledged'))
        check.ok_callback()
        expect(not plugin._native_position_review_ui and intent_store:owns(acknowledged,'acknowledged'))
        no_requests(requests);close_notice()
        local review_list=inventory(plugin,'４１')
        check=assert(review_prompt(review_list));check.ok_callback()
        wait(function() return review_list._shelf_popup~=nil end)
        local archive=assert(review_list._shelf_popup)
        expect(archive.ok_text==tr('Archive previous sync') and state().requests==requests+6 and not Reader.instance)
        expect(intent_store:owns(acknowledged,'acknowledged') and #review_list.item_table==2)
        archive.ok_callback();archive.ok_callback()
        expect(intent_store:read().phase=='idle' and #review_list.item_table==1
            and review_list.item_table[1].position.kind=='pending' and not Reader.instance and not plugin._native_position_review_ui)
        expect(require('weread.lib.progress_readback').same_intent(settings:get_book('41').pending_upload_position,saved_pending))
        no_requests(requests+6)
        position_review=false;connected=false
        Changes.cancel(plugin)
        report.reviewed_native_position=true
    end
    if stage=='3' then
        report.phase='saving_offline'
        expect(flag:finish(assert(flag:read()),'pending'))
        for _,id in ipairs({'41','CB_abc'}) do
            connected=id=='41'
            if connected then read_failure('progress',408) end
            local reads=state().requests
            begin(id)
            if connected then
                expect(plugin._reading_state_change_ui)
                wait(function() return not plugin._reading_state_change_ui end)
                read_failure()
            end
            local dialog=assert(plugin._shelf_flag_offline_dialog)
            expect(dialog.ok_text==tr('Save offline change'))
            dialog.ok_callback()
            local entry=reading_queue:get(id)
            expect(entry and entry.phase=='queued' and entry.before==false and entry.desired==true)
            expect(state().requests==reads+(connected and 2 or 0) and state().posts==before.posts)
            close_notice()
        end
        seed_positions()
        report.connected_timeout_saved=true
        report.posts=before.posts;report.requests=state().requests;report.result='PASS';report.phase='requests_saved'
        return
    end
    if stage=='4' then
        report.phase='reviewing_saved'
        local changes=offline_menu()
        expect(#changes.item_table==2 and journal:read().phase=='idle')
        find_changes(changes)
        verify_positions(changes)
        local function select(id)
            for _,item in ipairs(changes.item_table) do
                if item.offline_record and item.offline_record.value.book_id==id then
                    expect(item.mandatory:find(tr('Awaiting confirmation'),1,true))
                    changes:onMenuSelect(item)
                    wait(function() return plugin._shelf_state_menu~=nil end)
                    return
                end
            end
            error('missing saved start request')
        end
        select('41');review_saved()
        expect(not plugin._reading_state_change_ui and state().requests==before.requests)
        close_notice()
        connected=true;plugin:onNetworkConnected();tick()
        local entry=assert(reading_queue:get('41'))
        expect(state().posts==before.posts and entry.phase=='queued')
        read_failure('shelf',503);review_saved()
        wait(function() return not plugin._reading_state_change_ui end)
        local retained=reading_queue:get('41')
        expect(retained and retained.id==entry.id and retained.phase=='queued'
            and not plugin._shelf_flag_offline_dialog and state().posts==before.posts)
        read_failure();close_notice()
        review_saved()
        local obsolete=prepared()
        connected=false;plugin:onNetworkDisconnected()
        obsolete.ok_callback()
        expect(not plugin._reading_state_change_ui and journal:read().phase=='idle' and state().posts==before.posts)
        expect(reading_queue:get('41').phase=='queued')
        close_notice()
        change(function(value) value.fault='normal' end)
        connected=true;plugin:onNetworkConnected()
        review_saved()
        local dialog=prepared()
        expect(dialog.ok_text==tr('Mark as started'));dialog.ok_callback()
        wait(function() return not plugin._reading_state_change_ui end)
        expect(state().posts==before.posts+1 and not reading_queue:get('41') and journal:read().phase=='idle')
        expect(state().books['41']==1)
        close_notice();require('weread.ui.shelf_state').cancel(plugin)
        changes=offline_menu();select('CB_abc')
        change(function(value) value.books.CB_abc=1 end)
        review_saved();dialog=prepared()
        expect(dialog.ok_text==tr('Remove saved change'));dialog.ok_callback()
        wait(function() return not plugin._reading_state_change_ui end)
        expect(not reading_queue:get('CB_abc') and journal:read().phase=='idle')
        plugin.settings:set('sync',{pull_on_open=true,upload_on_close=true,upload_interval_minutes=1})
        plugin.settings:set('read_report',{enabled=true,mode='manual',book_id='41',report_on_open=true,interval_seconds=5})
        plugin.settings:set('offline_time',{enabled=true,auto_native=true})
        local cache_options=plugin.settings:get('cache')
        cache_options.auto_prefetch_next_chapter=true
        cache_options.prefetch_annotations=true
        plugin.settings:set('cache',cache_options)
        plugin.settings:flush()
        verify_resume('41','7','resumed_pending_position')
        verify_resume('CB_resume','10','resumed_imported_pending_position')
        verify_alternate_resume('41','7',false,'resumed_pending_position_in_full_epub')
        verify_alternate_resume('CB_resume','10',true,'resumed_pending_position_in_single_epub')
        verify_paused_resume('41','7','standard','resumed_pending_position_from_paused_full_download')
        verify_paused_resume('CB_resume','10','selected','resumed_pending_position_from_paused_selected_download')
        verify_native_resume()
        expect(plugin.settings:remember_catalog_book('46',{book_id='46',title='合成整书 TXT'}))
        expect(plugin.settings:remember_catalog_book('CB_pausedTxt',{book_id='CB_pausedTxt',title='合成导入 TXT'}))
        seed_resume_book('46','17',7,36,'web_txt',true)
        seed_resume_book('CB_pausedTxt','18',0,37,'web_txt',true)
        local proved=assert(plugin.settings:get_book('46').pending_upload_position)
        local unproved={}
        for key,value in pairs(proved) do if key~='source_view' then unproved[key]=value end end
        expect(plugin.settings:patch_reading_state('46',{pending_upload_position=unproved}))
        local _,unavailable=pending_item('46')
        expect(unavailable.position.chapter_uid=='98' and not unavailable.position.resume_stamp,
            'an estimated chapter mismatch enabled exact resume without a viewport proof')
        expect(plugin.settings:patch_reading_state('46',{pending_upload_position=proved}))
        report.unproved_estimated_position_rejected=true
        verify_paused_resume('46','17','standard','resumed_exact_txt_from_paused_full_download')
        verify_paused_resume('CB_pausedTxt','18','selected','resumed_exact_txt_from_paused_selected_download')
        local saved=state()
        expect(saved.posts==before.posts+1 and saved.forbidden==0)
        report.outage_request_retained_and_confirmed=true
        report.posts=saved.posts;report.requests=saved.requests;report.result='PASS';report.phase='requests_reviewed'
        return
    end
    if stage=='2' then
        report.phase='cancel_unsent'
        local changes=offline_menu()
        local function prompt(kind)
            local selected
            for _,item in ipairs(changes.item_table) do
                local record=item.offline_record
                if record and record.kind==kind then expect(not selected);selected=item end
            end
            expect(selected and selected.mandatory:find(tr('Unsent'),1,true))
            changes:onMenuSelect(selected)
            local dialog=changes._shelf_popup
            expect(dialog and dialog.ok_text==tr('Cancel unsent change'))
            return dialog
        end
        expect(#changes.item_table==3 and journal:read().phase=='prepared' and queue:get('41').phase=='dispatching')
        choose_status(open_statuses(changes),'Unsent')
        expect(#changes.item_table==3 and not changes._offline_worker and state().requests==before.requests)
        local dialog=prompt('reading');require('weread.ui.shelf_popup').close(changes)
        dialog.ok_callback();expect(journal:read().phase=='prepared')
        dialog=prompt('reading');dialog.ok_callback();wait(function() return not changes._offline_worker end)
        expect(journal:read().phase=='idle' and not reading_queue:get('41') and #changes.item_table==2)
        close_notice()
        dialog=prompt('finish');dialog.ok_callback();wait(function() return not changes._offline_worker end)
        expect(finish:read().phase=='idle' and not queue:get('41') and #changes.item_table==1)
        close_notice()
        dialog=prompt('private');expect(flag:claim(assert(flag:read())))
        dialog.ok_callback();wait(function() return not changes._offline_worker end)
        expect(#changes.item_table==1 and changes.item_table[1].text==tr('No records match these filters.'))
        choose_status(open_statuses(changes),'Needs review')
        expect(flag:read().phase=='pending' and changes.item_table[1].mandatory:find(tr('Needs review'),1,true))
        report.filtered_prepared_and_review_status=true
        expect(state().requests==before.requests and state().posts==before.posts)
        report.posts=before.posts;report.requests=before.requests;report.result='PASS';report.phase='complete'
        return
    end

    report.phase='offline_reopen'
    local function open_offline_change()
        local changes=offline_menu()
        expect(#changes.item_table==1)
        local item=changes.item_table[1]
        expect(item.text=='合成普通书' and item.mandatory==require('ffi/util').template(tr('%1 · %2'),tr('Mark as started'),tr('Needs review')))
        changes:onMenuSelect(item)
        wait(function() return plugin._shelf_state_menu~=nil end)
        return assert(plugin._shelf_state_menu)
    end
    local menu=open_offline_change()
    expect(state().requests==before.requests and state().posts==before.posts)
    local old=assert(journal:read());expect(old.phase=='pending' and old.metadata.book_id=='41')
    expect(journal:finish(old,'pending'))
    expect(not reading_queue:get('41'))
    local replacement=assert(journal:begin(old.metadata,plugin.settings:get_auth_scope(),assert(journal:read()).revision))
    expect(journal:claim(replacement))
    connected=true
    menu:onMenuSelect(row(menu,'Check pending started-reading change'))
    expect(not plugin._reading_state_change_ui and state().requests==before.requests
        and notices[#notices]==tr('The saved offline change has changed. Reopen Shelf status and try again.'))
    close_notice();require('weread.ui.shelf_state').cancel(plugin)
    menu=open_offline_change()
    menu:onMenuSelect(row(menu,'Check pending started-reading change'))
    wait(function() return plugin._reading_state_change_ui and plugin._reading_state_change_ui.dialog end)
    local dialog=plugin._reading_state_change_ui.dialog
    expect(dialog.ok_text==tr('Keep current reading status'))
    dialog.ok_callback();expect(plugin._reading_state_change_ui.dialog~=dialog)
    plugin._reading_state_change_ui.dialog.ok_callback();expect(not plugin._reading_state_change_ui)
    expect(state().posts==before.posts and state().requests==before.requests+2
        and plugin._reading_state_change_service:pending()==nil)
    local cache=require('weread.lib.reading_state_cache'):new(plugin.library_db,plugin.library_db:accountKey())
    expect(cache:read('41').started==false)
    close_notice();require('weread.ui.shelf_state').cancel(plugin)
    local remote_state=state();expect(remote_state.forbidden==0 and remote_state.posts==7)
    local scope=assert(plugin.settings:get_auth_scope())
    local progress={book={bookId='41',chapterUid=2,chapterIdx=2,chapterOffset=100,progress=37.5}}
    local finish_plan=require('weread.lib.finish_change_contract').make(shelf(),progress,'41',true)
    local flag_plan=require('weread.lib.shelf_flag_change_contract').make(shelf(),progress,'41',true)
    local claim=assert(queue:transition(assert(queue:put('41',false,true)),'dispatching'))
    expect(finish:begin(finish_plan.metadata,scope,finish:read().revision,claim))
    local saved_start=assert(reading_queue:put('41',false,true))
    expect(journal:begin(old.metadata,scope,journal:read().revision,saved_start))
    expect(flag:begin(flag_plan.metadata,scope,flag:read().revision))
    report.posts=remote_state.posts;report.requests=remote_state.requests;report.result='PASS';report.phase='prepared_saved'
end)
if not ok then report.reason=tostring(reason):gsub('[\r\n]',' '):sub(1,150) end
print('\nWEREAD_READING_CHANGE_RESULT='..json.encode(report))
os.exit(ok and 0 or 1)
