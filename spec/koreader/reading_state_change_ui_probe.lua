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
    local parent=tonumber(ffi.C.getpid());local base='https://i.weread.qq.com';local plugin
    local Client=require('weread.lib.client');local Contract=require('weread.lib.reading_state_change_contract')
    function Client:request(options)
        local headers=options.headers or {};local id=options.url:match('^https://i%.weread%.qq%.com/book/getProgress%?bookId=(.+)$')
        local writing=options.url==base..'/book/markstatus';local data=writing and json.decode(options.body)
        if writing then id=data.bookId end
        local kind=options.url==base..'/shelf/sync' and 'shelf' or id and not writing and 'progress' or writing and 'write'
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
            if not allowed then value.forbidden=value.forbidden+1;save(db,value);db:exec('COMMIT');return {reject=true} end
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
        report.connected_timeout_saved=true
        report.posts=before.posts;report.requests=state().requests;report.result='PASS';report.phase='requests_saved'
        return
    end
    if stage=='4' then
        report.phase='reviewing_saved'
        local changes=offline_menu()
        expect(#changes.item_table==2 and journal:read().phase=='idle')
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
        expect(flag:read().phase=='pending' and changes.item_table[1].mandatory:find(tr('Needs review'),1,true))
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
