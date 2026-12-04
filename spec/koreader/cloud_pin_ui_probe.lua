-- Synthetic native menus, production worker and SQLite; no public network.
require('ffi').log=function()end
require('setupkoenv')
local ffi,json=require('ffi'),require('json');require('ffi/posix_h')
local mode=arg[1];local plugin,state_reader;local workers={}
local target=os.getenv('WEREAD_PIN_IMPORTED')=='1' and 'CB_synthetic' or '41'
local offline_case=os.getenv('WEREAD_PIN_OFFLINE')=='1'
local report={result='UNVERIFIED',mode=mode,phase='init',checks=0,requests=0,posts=0,forbidden=0,workers_reaped=false}
local function expect(value)
    report.checks=report.checks+1
    if not value then error('cloud_pin_ui_probe.lua:'..debug.getinfo(2,'l').currentline..': assertion',0) end
end
local ok,reason=pcall(function()
    local home=assert(os.getenv('KO_HOME'));assert(home:match('^/dev/shm/weread%-cloud%-pin%-[%w_]+/profile$'))
    local source=home..'/plugins/weread.koplugin';package.path=source..'/?.lua;'..package.path
    assert(mode=='live' or mode=='reopen')
    G_defaults=require('luadefaults'):open();G_reader_settings=require('luasettings'):open(home..'/settings.reader.lua')
    G_reader_settings:saveSetting('language','zh_CN');require('gettext').changeLang('zh_CN')
    G_reader_settings:saveSetting('extra_plugin_paths',{home..'/plugins'})
    local Device=require('device');require('document/canvascontext'):init(Device)
    local SQ3=require('lua-ljsqlite3/init');local path=home..'/synthetic-pin-remote.db'
    local function remote(task)
        local db=SQ3.open(path);db:exec('PRAGMA busy_timeout=3000');local good,value=pcall(task,db);db:close();assert(good);return value
    end
    local function load(db)return json.decode(db:rowexec('SELECT payload FROM remote WHERE id=1'))end
    local function save(db,value)local stmt=db:prepare('UPDATE remote SET payload=? WHERE id=1');stmt:bind(json.encode(value)):step();stmt:close()end
    local function shelf()return {books={{bookId=target,title='合成测试书籍',finishReading=0,secret=0},
        {bookId='42',title='合成其他书籍',finishReading=1,secret=0}},archive=json.decode('[]')}end
    local function progress()return {readingTime=10,recordReadingTime=2,ttsTime=0,
        book={bookId=target,chapterUid=2,chapterIdx=2,chapterOffset=100,progress=37.5,isStartReading=1}}end
    if mode=='live' then remote(function(db)
        db:exec('CREATE TABLE remote(id INTEGER PRIMARY KEY,payload TEXT NOT NULL)');db:exec([[INSERT INTO remote VALUES(1,'{}')]])
        save(db,{shelf=shelf(),progress=progress(),posts=0,requests=0,forbidden=0,fault='normal'})
    end) end
    local function state()return remote(load)end;state_reader=state
    local function change(task)remote(function(db)db:exec('BEGIN IMMEDIATE');local value=load(db);task(value);save(db,value);db:exec('COMMIT')end)end
    local function fault(value)change(function(v)v.fault=value end)end
    local function read_failure(kind,status)
        change(function(value) value.read_failure=kind and {kind=kind,status=status} or nil end)
    end
    local parent=tonumber(ffi.C.getpid());local base='https://i.weread.qq.com'
    local Client=require('weread.lib.client')
    function Client:request(options)
        local pin_write=options.url==base..'/shelf/top'
        local private_write=offline_case and target=='41' and options.url==base..'/book/secret'
        local writing=pin_write or private_write;local h=options.headers or {}
        local kind=options.url==base..'/shelf/sync' and 'shelf' or options.url==base..'/book/getProgress?bookId='..target and 'progress'
            or options.url==base..'/book/info?bookId='..target and 'metadata' or writing and 'write'
        local body=writing and json.decode(options.body)
        local allowed=kind and options.method==(writing and 'POST' or 'GET') and tonumber(ffi.C.getpid())~=parent
            and options.skip_cookie and options.persist_response_cookies==false and options.sensitive
            and h.vid=='900000' and h.accessToken=='synthetic-pin-access' and not h.Cookie and not h.Authorization
        if writing then
            local record=require('weread.lib.shelf_flag_change_store'):new(plugin.library_db,self):read()
            allowed=allowed and record and record.phase=='pending' and type(body.bookIds)=='table'
                and #body.bookIds==1 and body.bookIds[1]==target
            if pin_write then
                allowed=allowed and record.metadata.kind=='pinned' and body.isDel==(record.metadata.desired and 0 or 1)
                    and json.encode(body.albumIds)=='[]' and json.encode(body.archiveIds)=='[]'
            else allowed=allowed and record.metadata.kind=='private' and body.private==(record.metadata.desired and 1 or 0) end
            local count=0;for _i in pairs(body) do count=count+1 end;allowed=allowed and count==(pin_write and 4 or 2)
        end
        local result=remote(function(db)
            db:exec('BEGIN IMMEDIATE');local value=load(db);value.requests=value.requests+1
            if not allowed then value.forbidden=value.forbidden+1;save(db,value);db:exec('COMMIT');return {reject=true} end
            if writing then
                value.posts=value.posts+1
                if value.fault~='no_change' then
                    if pin_write then value.shelf.books[1].isTop=body.isDel==0 and 1 or nil
                    else value.shelf.books[1].secret=body.private end
                end
                if value.fault=='unrelated' then value.shelf.books[2].secret=1 end
            end
            save(db,value);db:exec('COMMIT');return value
        end)
        assert(not result.reject);require('socket').sleep(.12)
        if writing and result.fault=='lost_ack' then error('synthetic timeout',0) end
        local failure=result.read_failure
        if failure and failure.kind==kind then return '{}',failure.status end
        return json.encode(kind=='shelf' and result.shelf or kind=='progress' and result.progress
            or kind=='metadata' and {bookId=target,title='合成测试书籍',version=77} or {succ=1}),200
    end
    local Settings=require('weread.lib.settings');local settings_new=Settings.new
    function Settings:new()
        local value=settings_new(self)
        if mode=='live' then
            value.store:saveSetting('auth_schema_version',1);value.store:saveSetting('auth_epoch',1)
            value.store:saveSetting('account',{user_vid='900000',name='合成用户'});value:flush()
            assert(require('weread.lib.native_credentials'):new(value):save({vid='900000',accessToken='synthetic-pin-access',
                refreshToken='synthetic-pin-refresh',deviceId=string.rep('1',32)},value:get_auth_scope(),0,2))
        end
        return value
    end
    local UI=require('ui/uimanager');local socket=require('socket')
    local Worker=require('weread.lib.memory_worker');local start=Worker.start
    function Worker:start(...)local value=start(self,...);if self.job then workers[#workers+1]={pid=self.job.pid,runner=self.runner} end;return value end
    local Loader=require('pluginloader');Loader.enabled_plugins,Loader.disabled_plugins,Loader.loaded_plugins={},{},{}
    for _i,entry in ipairs(Loader:_discover()) do if entry.name=='weread' then Loader:_load{entry} end end;expect(#Loader.enabled_plugins==1)
    local FM=require('apps/filemanager/filemanager');FM:showFiles(home);plugin=assert(FM.instance.weread)
    local online=true;plugin.isNetworkOnline=function()return online end;plugin.isNetworkConnected=plugin.isNetworkOnline
    if mode=='live' then expect(plugin.library_db:cacheShelf(shelf().books,{})) end
    local Journal=require('weread.lib.shelf_flag_change_store');local journal=Journal:new(plugin.library_db,plugin.client)
    local tr=require('weread.lib.plugin_util').tr
    local function tick()UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)end
    local function wait(test)local until_=socket.gettime()+65;while not test() do assert(socket.gettime()<until_);tick()end end
    local function open(resolving)
        plugin:showBookMenu{book_id=target,title='合成测试书籍',chapters={}}
        local detail=assert(plugin._book_detail_view)
        for _i,button in ipairs(detail._action_buttons) do if button.text==tr('Shelf status') then button.callback();break end end
        local menu=assert(plugin._shelf_state_menu)
        for _i,item in ipairs(menu.item_table) do if item.text==tr(resolving and 'Check pending cloud pin change' or 'Change cloud pin') then
            menu:onMenuSelect(item);wait(function()return plugin._shelf_flag_change_ui and plugin._shelf_flag_change_ui.dialog end)
            return plugin._shelf_flag_change_ui.dialog
        end end;error('missing cloud pin entry')
    end
    local function notice()
        wait(function()return not plugin._shelf_flag_change_ui end)
        local top=UI:getTopmostVisibleWidget();if top~=plugin._shelf_state_menu then UI:close(top) end
    end
    local function confirm(view)
        UI:forceRePaint();local beat=false;UI:scheduleIn(.1,function()beat=true end);view.ok_callback();notice();wait(function()return beat end);expect(beat)
    end
    local function saved(value)
        local book=plugin.library_db:getShelfStatus(target).book
        expect(require('weread.lib.shelf_flags').display(book,'pinned')==value)
    end
    local function status(value)
        for _,row in ipairs(assert(plugin._shelf_state_menu).item_table) do
            if row.text==tr('Pinned') then expect(row.mandatory==tr(value));return end
        end
        error('missing pin status')
    end
    if offline_case then
        local Offline=require('weread.ui.shelf_flag_offline')
        local Changes=require('weread.ui.offline_changes')
        local function choose(label)
            for _,item in ipairs(assert(plugin._shelf_state_menu).item_table) do
                if item.text==tr(label) then item.callback();return end
            end
            error('missing offline shelf flag action '..label)
        end
        local function entry(kind) return Offline.get(plugin,target,kind) end
        local function clear_notice()
            local top=UI:getTopmostVisibleWidget()
            if top~=plugin._shelf_state_menu and top~=plugin._shelf_flag_offline_dialog then UI:close(top) end
        end
        local function save_for_later(kind)
            expect(plugin:showShelfState(target))
            choose(kind=='private' and 'Save private-reading request for later' or 'Save cloud pin request for later')
            local dialog=assert(plugin._shelf_flag_offline_dialog);expect(dialog.ok_text==tr('Save offline change'))
            dialog.ok_callback();clear_notice();expect(entry(kind).phase=='queued')
        end
        local function change_action(kind)
            expect(plugin:showShelfState(target))
            choose(kind=='private' and 'Change private reading' or 'Change cloud pin')
            expect(plugin._shelf_flag_change_ui)
        end
        local function failed_preview(kind,endpoint,code)
            read_failure(endpoint,code);change_action(kind)
            wait(function() return not plugin._shelf_flag_change_ui end)
            read_failure()
        end
        local function save_after_failure(kind,endpoint,code)
            local reads=state().requests
            failed_preview(kind,endpoint,code)
            local dialog=plugin._shelf_flag_offline_dialog
            expect(dialog and dialog.ok_text==tr('Save offline change') and not entry(kind))
            expect(dialog.text:find(tr('WeRead is temporarily unavailable.'),1,true))
            dialog.ok_callback();clear_notice()
            local queued=entry(kind)
            expect(queued and queued.phase=='queued' and not queued.before and queued.desired)
            expect(state().requests==reads+(endpoint=='shelf' and 1 or 2) and state().posts==0
                and journal:read().phase=='idle')
        end
        local function review(kind,from_changes)
            if from_changes then
                plugin:closeWeReadUI();expect(Changes.show(plugin))
                local menu=assert(plugin._offline_changes_menu);wait(function() return not menu._offline_worker end)
                local chosen
                for _,item in ipairs(menu.item_table) do
                    local record=item.offline_record
                    if record and record.kind==kind and record.value.book_id==target then chosen=item;break end
                end
                expect(chosen and chosen.mandatory:find(tr('Awaiting confirmation'),1,true));chosen.callback()
                wait(function() return plugin._shelf_state_menu end)
            else expect(plugin:showShelfState(target)) end
            choose(kind=='pinned' and 'Saved cloud pin request' or 'Saved private-reading request')
            local dialog=assert(plugin._shelf_flag_offline_dialog);expect(dialog.ok_text==tr('Review saved change'))
            dialog.ok_callback()
        end
        local function confirm_prepared(kind)
            wait(function() return plugin._shelf_flag_change_ui and plugin._shelf_flag_change_ui.dialog end)
            local context=plugin._shelf_flag_change_ui
            expect(context.dialog.ok_text==Offline.action(kind,entry(kind).desired));confirm(context.dialog)
        end
        if mode=='live' then
            report.phase='save-offline'
            online=false
            expect(plugin:showShelfState(target));choose('Change cloud pin');expect(not plugin._shelf_flag_offline_dialog and not entry('pinned'));clear_notice()
            expect(state().requests==0 and state().posts==0)
            change(function(v) v.shelf.books[1].isTop=0 end);expect(plugin.library_db:cacheShelf(state().shelf.books,{}))
            online=true
            report.phase='save-after-outage'
            save_after_failure('pinned','shelf',503);saved(false);status('No')
            if target=='41' then
                for _,code in ipairs({401,403,429}) do
                    failed_preview('private','shelf',code)
                    expect(not plugin._shelf_flag_offline_dialog and not entry('private') and state().posts==0)
                    clear_notice()
                end
                change_action('private')
                online=false;plugin:onNetworkDisconnected()
                local dialog=plugin._shelf_flag_offline_dialog
                expect(dialog and dialog.ok_text==tr('Save offline change') and not plugin._shelf_flag_change_ui)
                UI:close(dialog);dialog.ok_callback()
                expect(not entry('private') and state().posts==0)
                online=true
                save_after_failure('private','progress',408)
            end
            report.outage_requests_saved=true
        else
            report.phase='reopen-offline'
            local reads=state().requests
            online=false;expect(entry('pinned').phase=='queued' and state().posts==0)
            review('pinned',true);clear_notice();expect(state().requests==reads and entry('pinned').phase=='queued')
            online=true
            local token=entry('pinned').id
            read_failure('shelf',503);review('pinned',true);notice()
            expect(state().posts==0 and entry('pinned').id==token and entry('pinned').phase=='queued'
                and not plugin._shelf_flag_offline_dialog and journal:read().phase=='idle')
            read_failure()
            report.phase='unknown-and-already-current'
            change(function(v) v.shelf.books[1].isTop=nil end);review('pinned',true);notice()
            expect(state().posts==0 and entry('pinned').phase=='queued')
            local pin_posts=0
            if target=='41' then
                change(function(v) v.shelf.books[1].isTop=0 end);review('pinned',true);confirm_prepared('pinned')
                pin_posts=1
            else
                change(function(v) v.shelf.books[1].isTop=1 end);review('pinned',true);notice()
            end
            expect(state().posts==pin_posts and not entry('pinned'));saved(true)
            report.phase='saved-unpin'
            save_for_later('pinned');review('pinned',true)
            wait(function() return plugin._shelf_flag_change_ui and plugin._shelf_flag_change_ui.dialog end)
            change(function(v) v.progress.book.chapterOffset=101 end);confirm_prepared('pinned')
            expect(state().posts==pin_posts and entry('pinned').phase=='queued')
            change(function(v) v.progress.book.chapterOffset=100 end);review('pinned',true);confirm_prepared('pinned')
            expect(state().posts==pin_posts+1 and not entry('pinned'));saved(nil)
            local queue=Offline.queue(plugin,'pinned')
            local unpin=assert(queue:transition(assert(queue:put(target,true,false)),'dispatching'))
            expect(plugin:showShelfState(target));choose('Check pending cloud pin change')
            wait(function() return not plugin._offline_shelf_check end)
            expect(state().posts==pin_posts+1 and entry('pinned').id==unpin.id and UI:getTopmostVisibleWidget().text
                ==tr('The cloud did not provide this status. The offline change is kept.'))
            clear_notice();expect(queue:remove(unpin))
            if target=='41' then
                report.phase='saved-privacy'
                expect(entry('private').phase=='queued');review('private',true);confirm_prepared('private')
                expect(state().posts==pin_posts+2 and not entry('private') and state().shelf.books[1].secret==1)
                save_for_later('private');review('private',true);confirm_prepared('private')
                expect(state().posts==pin_posts+3 and not entry('private') and state().shelf.books[1].secret==0)
            end
            report.phase='uncertain-dispatch'
            local before=state().posts
            change(function(v) v.shelf.books[1].isTop=0 end);expect(plugin.library_db:cacheShelf(state().shelf.books,{}))
            save_for_later('pinned');review('pinned',true);fault('lost_ack');confirm_prepared('pinned')
            expect(state().posts==before+1 and entry('pinned').phase=='dispatching' and journal:read().phase=='pending')
            read_failure('shelf',503)
            expect(plugin:showShelfState(target));choose('Check pending cloud pin change');notice()
            expect(state().posts==before+1 and entry('pinned').phase=='dispatching' and journal:read().phase=='pending'
                and not plugin._shelf_flag_offline_dialog)
            read_failure()
            fault('normal');local dialog=open(true);dialog.cancel_callback()
            expect(journal:read().phase=='pending' and entry('pinned').phase=='dispatching' and state().posts==before+1)
            plugin:closeWeReadUI();expect(Changes.show(plugin))
            local changes=assert(plugin._offline_changes_menu);wait(function() return not changes._offline_worker end)
            local chosen
            for _,item in ipairs(changes.item_table) do
                local record=item.offline_record
                if record and record.kind=='pinned' and record.value.book_id==target then
                    expect(not chosen and record.journal);chosen=item
                end
            end
            expect(chosen and chosen.mandatory:find(tr('Needs review'),1,true))
            changes:onMenuSelect(chosen);wait(function() return plugin._shelf_state_menu end)
            choose('Check pending cloud pin change')
            wait(function() return plugin._shelf_flag_change_ui and plugin._shelf_flag_change_ui.dialog end)
            plugin._shelf_flag_change_ui.dialog.ok_callback();confirm(plugin._shelf_flag_change_ui.dialog)
            expect(journal:read().phase=='idle' and not entry('pinned') and state().posts==before+1
                and state().progress.book.chapterOffset==100)
            report.outage_requests_reviewed=true
        end
    elseif mode=='live' then
        report.phase='cancel';local view=open();expect(view.ok_text==tr('Pin in WeRead') and state().posts==0)
        expect(view.text:find(tr('The cloud did not provide the previous pin state.'),1,true))
        expect(view:getSize().h<=Device.screen:getHeight())
        UI:forceRePaint();Device.screen:shot(assert(os.getenv('WEREAD_PIN_SHOTS'))..'/pin-confirmation.png');view.cancel_callback()
        expect(state().posts==0 and not plugin._shelf_flag_change_ui and journal:read().phase=='idle')
        report.phase='pin';view=open();confirm(view);expect(state().posts==1 and journal:read().phase=='idle');saved(true);status('Yes')
        report.phase='unpin';view=open();expect(view.ok_text==tr('Unpin in WeRead'));confirm(view)
        expect(state().posts==2 and journal:read().phase=='idle');saved(nil);status('Not provided')
        report.phase='changed-preflight';view=open();change(function(v)v.shelf.books[2].secret=1 end);confirm(view)
        expect(state().posts==2 and journal:read().phase=='idle');change(function(v)v.shelf=shelf()end)
        report.phase='lost-ack';view=open();fault('lost_ack');confirm(view)
        expect(state().posts==3 and journal:read().phase=='pending');fault('normal')
    else
        report.phase='read-only-reopen';expect(state().posts==3 and journal:read().phase=='pending')
        local view=open(true);expect(view.ok_text==tr('Keep current cloud pin state'))
        view.ok_callback();expect(plugin._shelf_flag_change_ui and plugin._shelf_flag_change_ui.dialog~=view)
        confirm(plugin._shelf_flag_change_ui.dialog);expect(journal:read().phase=='idle' and state().posts==3);saved(true)
        report.phase='restore';view=open();expect(view.ok_text==tr('Unpin in WeRead'));confirm(view)
        expect(state().posts==4 and journal:read().phase=='idle');saved(nil)
        expect(state().shelf.books[2].secret==0 and state().shelf.books[2].finishReading==1 and state().progress.book.chapterOffset==100)
    end
    plugin:closeWeReadUI();for _i,worker in ipairs(workers) do wait(function()return worker.runner.done(worker.pid)end)end
    report.workers_reaped=true;local value=state();report.requests,report.posts,report.forbidden=value.requests,value.posts,value.forbidden
    expect(value.forbidden==0);report.phase='complete';report.result='PASS'
end)
if plugin then pcall(plugin.closeWeReadUI,plugin) end
if state_reader then local read,value=pcall(state_reader);if read then report.requests,report.posts,report.forbidden=value.requests,value.posts,value.forbidden end end
local deadline=require('socket').gettime()+5;local reaped=true
for _i,worker in ipairs(workers) do
    while not worker.runner.done(worker.pid) and require('socket').gettime()<deadline do require('socket').sleep(.01) end
    if not worker.runner.done(worker.pid) then reaped=false end
end
report.workers_reaped=reaped
if not ok then report.failed_line=tonumber(type(reason)=='string' and reason:match('cloud_pin_ui_probe%.lua:(%d+):')) or 0 end
io.write('\nWEREAD_CLOUD_PIN_UI_RESULT='..json.encode(report)..'\n');os.exit(ok and 0 or 1)
