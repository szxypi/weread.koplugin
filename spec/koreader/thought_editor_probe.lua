-- Synthetic native widgets, real worker processes/SQLite and fixed transport.
require('ffi').log=function() end
require('setupkoenv')
local ffi,json=require('ffi'),require('json');require('ffi/posix_h')
local mode=arg[1];local report={result='UNVERIFIED',mode=mode,phase='init',checks=0,screenshots=0,requests=0,posts=0,forbidden=0}
local plugin
local function expect(value) report.checks=report.checks+1;if not value then error('assertion failed',2) end end
local ok,reason=pcall(function()
    local home=assert(os.getenv('KO_HOME'));assert(home:match('^/dev/shm/weread%-thought%-[%w_]+/profile$'))
    local setting_up=mode=='live' or mode=='input_crash'
    assert(setting_up or mode=='reopen' or mode=='input_recover' or mode=='export_reopen')
    local source=home..'/plugins/weread.koplugin';package.path=source..'/?.lua;'..package.path
    G_defaults=require('luadefaults'):open();G_reader_settings=require('luasettings'):open(home..'/settings.reader.lua')
    G_reader_settings:saveSetting('language','zh_CN');require('gettext').changeLang('zh_CN')
    G_reader_settings:saveSetting('virtual_keyboard_enabled',true)
    G_reader_settings:saveSetting('extra_plugin_paths',{home..'/plugins'})
    local Device=require('device');require('document/canvascontext'):init(Device)
    local F=assert(loadfile('/source/spec/helpers/thought_edit_fixture.lua'))()
    local codec={json_encode=function(_self,v) return json.encode(v) end,json_decode=function(_self,v) return json.decode(v) end}
    local SQ3=require('lua-ljsqlite3/init');local remote_path=home..'/synthetic-remote.db'
    local function remote(task)
        local db=SQ3.open(remote_path);db:exec('PRAGMA busy_timeout=3000')
        local success,value=pcall(task,db);db:close();assert(success);return value
    end
    local function load(db)
        local raw=db:rowexec('SELECT payload FROM remote WHERE id=1');return json.decode(raw)
    end
    local function save(db,value)
        local stmt=db:prepare('UPDATE remote SET payload=? WHERE id=1');stmt:bind(json.encode(value)):step();stmt:close()
    end
    if setting_up then remote(function(db)
        db:exec('PRAGMA journal_mode=WAL')
        db:exec('CREATE TABLE remote(id INTEGER PRIMARY KEY,payload TEXT NOT NULL)')
        db:exec([[INSERT INTO remote(id,payload) VALUES(1,'{}')]])
        save(db,{snapshot=F.snapshot(codec),posts=0,requests=0,forbidden=0,mode='normal'})
    end) end
    local function state() return remote(load) end
    local function fault(value) remote(function(db) local v=load(db);v.mode=value;save(db,v) end) end
    local parent=tonumber(ffi.C.getpid());local base='https://i.weread.qq.com'
    local paths={
        [base..'/review/list?bookId=900001&listType=11&listMode=0&mine=1&synckey=0&count=20']='thoughts',
        [base..'/book/bookmarklist?bookId=900001&synckey=0']='marks',[base..'/book/info?bookId=900001']='metadata',
        [base..'/review/add']='create',[base..'/review/useredit']='edit',[base..'/review/delete']='delete'}
    local Client=require('weread.lib.client')
    function Client:request(options)
        local kind=paths[options.url];local writing=kind=='create' or kind=='edit' or kind=='delete'
        local h=options.headers or {};local body=writing and type(options.body)=='string' and json.decode(options.body)
        local allowed=kind and tonumber(ffi.C.getpid())~=parent and options.method==(writing and 'POST' or 'GET')
            and options.skip_cookie and options.persist_response_cookies==false and options.sensitive
            and h.vid=='900000' and h.accessToken=='synthetic-thought-access' and not h.Cookie and not h.Authorization
            and (writing and require('weread.lib.thought_edit_contract').validate_body(kind,body) or not writing and not options.body)
        local result=remote(function(db)
            db:exec('BEGIN IMMEDIATE');local v=load(db);v.requests=v.requests+1
            if not allowed then v.forbidden=v.forbidden+1;save(db,v);db:exec('COMMIT');return {reject=true} end
            if writing then
                v.posts=v.posts+1
                if v.mode~='no_change' then
                    if kind=='create' then
                        local row=F.row();row.reviewId='synthetic-created';row.content=body.content;row.isPrivate=body.isPrivate
                        v.snapshot.reviews[#v.snapshot.reviews+1]=row
                    else
                        local rows=json.decode('[]')
                        for _i,row in ipairs(v.snapshot.reviews) do
                            if row.reviewId~=body.reviewId then rows[#rows+1]=row
                            elseif kind=='edit' then row.content=body.content;rows[#rows+1]=row end
                        end
                        v.snapshot.reviews=rows
                    end
                end
            end
            save(db,v);db:exec('COMMIT');return v
        end)
        assert(not result.reject)
        local socket=require('socket');socket.sleep(.15)
        if writing and result.mode=='cancel_after_send' then socket.sleep(5) end
        if writing and result.mode=='lost_ack' then error('synthetic timeout',0) end
        if kind=='thoughts' and result.mode=='read_unavailable' then return '',503 end
        if kind=='thoughts' then
            local rows=json.decode('[]');for _i,row in ipairs(result.snapshot.reviews) do
                local copy=json.decode(json.encode(row));copy.bookId='900001';copy.userVid=900000;copy.chapterUid=tostring(copy.chapterUid)
                rows[#rows+1]={reviewId=copy.reviewId,review=copy}
            end
            return json.encode({reviews=rows,totalCount=#rows,hasMore=0}),200
        end
        return json.encode(kind=='marks' and F.marks(codec) or kind=='metadata' and {bookId='900001',version=77} or {succ=1}),200
    end
    local Settings=require('weread.lib.settings');local settings_new=Settings.new
    function Settings:new()
        local value=settings_new(self)
        if setting_up then
            value.store:saveSetting('auth_schema_version',1);value.store:saveSetting('auth_epoch',1)
            value.store:saveSetting('account',{user_vid='900000',name='合成用户'});value:flush()
            local saved=require('weread.lib.native_credentials'):new(value):save({vid='900000',accessToken='synthetic-thought-access',
                refreshToken='synthetic-thought-refresh',deviceId=string.rep('1',32)},value:get_auth_scope(),0,0);assert(saved)
        end
        return value
    end
    local UI=require('ui/uimanager');local socket=require('socket')
    local workers={};local Worker=require('weread.lib.memory_worker');local start=Worker.start
    function Worker:start(...)
        local started=start(self,...);if self.job then workers[#workers+1]={pid=self.job.pid,runner=self.runner} end;return started
    end
    local Loader=require('pluginloader');Loader.enabled_plugins,Loader.disabled_plugins,Loader.loaded_plugins={},{},{}
    for _i,entry in ipairs(Loader:_discover()) do if entry.name=='weread' then Loader:_load{entry} end end
    expect(#Loader.enabled_plugins==1)
    local FM=require('apps/filemanager/filemanager');FM:showFiles(home);plugin=assert(FM.instance.weread)
    local online=mode=='live' or mode=='reopen';plugin.isNetworkConnected=function() return online end
    plugin.isNetworkLinkAvailable=plugin.isNetworkConnected
    plugin.isNetworkOnline=function()
        assert(tonumber(ffi.C.getpid())~=parent,'thought editing probed Internet reachability on the interface thread')
        return online
    end
    local Cache=require('weread.lib.my_cloud_marks_store');local cache=Cache:new(plugin.library_db,plugin.client,'thoughts')
    local Journal=require('weread.lib.thought_edit_store');local journal=Journal:new(plugin.library_db,plugin.client)
    local mark_journal=require('weread.lib.mark_edit_service').new_journal(plugin.library_db,plugin.client)
    local edited_pending_text='合成离线正文修改 😀\n保留原引用。'
    if setting_up then
        expect(plugin.library_db:putBook{bookId='900001',title='合成测试书籍'})
        expect(cache:write(F.snapshot(codec)))
        expect(Cache:new(plugin.library_db,plugin.client):write(require('weread.lib.my_cloud_marks').project(codec,F.marks(codec),'900001','900000',1000)))
    end
    local tr=require('weread.lib.plugin_util').tr
    local function tick() UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01) end
    local function wait(test)
        local deadline=socket.gettime()+65;while not test() do assert(socket.gettime()<deadline);tick() end
    end
    local function shot(name)
        UI:forceRePaint();Device.screen:shot(assert(os.getenv('WEREAD_THOUGHT_SHOTS'))..'/'..mode..'-'..name..'.png');report.screenshots=report.screenshots+1
    end
    local TextSmoke=assert(loadfile('/source/spec/koreader/thought_text_smoke.lua'))()
    report.font=TextSmoke.run()
    local function open(thoughts)
        plugin:showBookMenu{book_id='900001',title='合成测试书籍',chapters={}}
        local detail=assert(plugin._book_detail_view)
        for _i,button in ipairs(detail._action_buttons) do
            if button.text==tr(thoughts and 'My cloud thoughts' or 'My cloud highlights') then
                button.callback();wait(function() return not plugin._my_marks_loading_source end)
                return assert(plugin._my_marks_owner)
            end
        end
        error('missing personal entry')
    end
    local function select(owner,id)
        for index,item in ipairs(owner.menu.item_table) do if item.my_note_id==id or item.text==tr(id) then
            owner.menu:onGotoPage(owner.menu:getPageNumber(index));owner.menu:onMenuSelect(item);return
        end end
        error('missing personal row')
    end
    local function tap(owner,id,measure)
        UI:forceRePaint()
        local dialog=assert(owner.menu._shelf_popup);local button=assert(dialog.button_table:getButtonById(id));button:onTapSelectButton()
        if not measure and (id=='thought_create' or id=='thought_edit') then
            wait(function() return not owner.editor or owner.editor.input end)
        end
    end
    local function notice(owner) wait(function() return not owner.editor end);local top=UI:getTopmostVisibleWidget();if top~=owner.menu then UI:close(top) end end
    local function draft_list(owner)
        select(owner,'Local thought drafts')
        wait(function() return not (owner.editor and owner.editor.draft_job) end)
        return assert(owner.menu._shelf_popup)
    end
    local function select_draft(owner,list)
        list:onMenuSelect(list.item_table[1])
        wait(function() return not (owner.editor and owner.editor.draft_job) end)
    end
    local function confirm(owner)
        wait(function() local ctx=owner.editor;return ctx and ctx.service.preview end)
        tap(owner,'confirm_thought_change')
    end
    local function save_deletion(owner,id)
        select(owner,id);tap(owner,'thought_delete')
        wait(function()
            local ctx=owner.editor
            return not ctx or ctx.service.preview or (ctx.dialog and ctx.dialog.ok_text)
        end)
        local dialog=assert(owner.editor and owner.editor.dialog)
        expect(dialog.ok_text==tr('Save deletion request'))
        dialog.ok_callback();notice(owner)
    end
    local function offline_changes()
        plugin:closeWeReadUI()
        expect(require('weread.ui.offline_changes').show(plugin))
        local menu=assert(plugin._offline_changes_menu)
        wait(function() return not menu._offline_worker end)
        return menu
    end
    local function review(menu,kind,phase)
        for _,item in ipairs(menu.item_table) do
            local record=item.offline_record
            if record and record.kind==kind and record.value.phase==phase then
                expect(item.text=='合成测试书籍' and record.value.metadata==nil)
                item.callback();expect(menu._shelf_popup~=nil);return
            end
        end
        error('missing offline note row')
    end
    local function refresh_done(menu)
        wait(function() return not menu._offline_worker end)
        local top=UI:getTopmostVisibleWidget()
        if top~=menu and top~=menu._shelf_popup then UI:close(top) end
    end
    local function confirm_offline_note(menu)
        local dialog=assert(menu._shelf_popup);assert(type(dialog.ok_callback)=='function');dialog.ok_callback()
    end
    local exports=dofile(assert(arg[0]:match('^(.*)/'))..'/thought_draft_export_case.lua')
    if mode=='export_reopen' then
        local drafts=assert(journal:drafts())
        assert(#drafts==1)
        exports.reopen(plugin,wait,drafts[1].content)
        expect(state().requests==0 and journal:draft(drafts[1].draft_key).token==drafts[1].token)
        report.export_reopened=true
    elseif mode=='input_crash' or mode=='input_recover' then
        local Recovery=require('weread.lib.thought_recovery_store')
        local backup=Recovery:new(plugin.settings.data_dir,plugin.library_db:accountKey())
        local text='合成输入强制退出 😀\n断网恢复后保留最后一行。'
        local owner=open(false)
        local function wait_for_editing(seconds)
            local until_time=socket.gettime()+seconds
            wait(function() return socket.gettime()>=until_time end)
        end
        if mode=='input_crash' then
            select(owner,'synthetic-mark');tap(owner,'thought_create')
            local editor=assert(owner.editor.input)
            wait_for_editing(2.5)
            expect(not backup:exists())
            editor:addTextToInput('合成输入');wait_for_editing(1.25)
            editor:addTextToInput(text:sub(#'合成输入'+1));wait_for_editing(1.25)
            expect(not backup:exists())
            wait_for_editing(1.25)
            expect(owner.editor.input==editor and editor:getInputText()==text and #journal:drafts()==0)
            local previews=backup:previews() or {}
            expect(#previews==1 and previews[1].revision==1 and backup:read(previews[1]).content==text)
            editor:setInputText(' ');wait_for_editing(2.3)
            expect(backup:matches(previews[1]) and backup:read(previews[1]).content==text)
            editor:setInputText(text);wait_for_editing(2.3)
            expect(backup:matches(previews[1]) and #assert(backup:previews())==1)
            editor:setInputText('');wait_for_editing(2.3)
            expect(#assert(backup:previews())==0 and #journal:drafts()==0)
            editor:addTextToInput(text);wait_for_editing(2.3)
            local final=assert(backup:previews())
            expect(#final==1 and final[1].id~=previews[1].id and backup:read(final[1]).content==text)
            report.checkpoint,report.reverted_input_cleared=true,true
            report.result,report.phase='PASS','editing'
            expect(state().requests==0)
            io.write('\nWEREAD_THOUGHT_EDITOR_RESULT='..json.encode(report)..'\n');io.flush()
            ffi.C.kill(ffi.C.getpid(),9)
            error('forced stop failed')
        end
        local previews=assert(backup:previews(),'No recovery file after forced termination')
        expect(#previews==1 and #journal:drafts()==0)
        local saved=assert(backup:read(previews[1]))
        expect(saved.content==text and saved.operation=='create' and saved.book_id=='900001'
            and saved.reference_id=='synthetic-mark')
        select_draft(owner,draft_list(owner))
        expect(owner.editor.input:getInputText()==text)
        exports.export(plugin,owner,tap,wait,text)
        expect(backup:read(previews[1]).content==text and #journal:drafts()==0)
        local newer=assert(journal:save_draft(saved.book_id,saved.operation,saved.reference_id,saved.base_hash,'Another editor',false))
        tap(owner,'save_thought_draft')
        expect(owner.editor.input:getInputText()==text and journal:drafts()[1].token==newer.token)
        local notice_widget=UI:getTopmostVisibleWidget()
        if notice_widget~=owner.editor.input then UI:close(notice_widget) end
        expect(journal:delete_draft(newer))
        tap(owner,'save_thought_draft');notice(owner)
        local draft=assert(journal:drafts()[1])
        expect(draft.content==text and draft.reference_id==saved.reference_id and draft.base_hash==saved.base_hash)
        expect(#assert(backup:previews())==0 and state().requests==0)
        select_draft(owner,draft_list(owner))
        exports.export(plugin,owner,tap,wait,text)
        expect(journal:draft(draft.draft_key).token==draft.token and state().requests==0)
        exports.check_cancellation_and_revision(plugin,owner,tap,wait,journal,draft)
        report.draft_and_recovery_exported,report.recovered_after_forced_stop=true,true
    elseif mode=='live' then
        report.phase='draft'
        local notes=open(true)
        for index,item in ipairs(notes.menu.item_table) do if item.my_note_id=='synthetic-note' then
            notes.menu:onGotoPage(notes.menu:getPageNumber(index));break
        end end
        TextSmoke.menu_emoji(notes.menu,'😀')
        plugin:cancelMyCloudMarks()
        local owner=open(false)
        local original_draft=Journal.draft
        Journal.draft=function() return nil,'storage' end
        select(owner,'synthetic-mark');tap(owner,'thought_create')
        expect(not owner.editor and #journal:drafts()==0 and state().posts==0)
        expect(UI:getTopmostVisibleWidget().text==tr('Could not load local thought drafts.'))
        notice(owner)
        Journal.draft=function(...)
            socket.sleep(.7)
            return original_draft(...)
        end
        local create_pulse=false
        UI:scheduleIn(.1,function() create_pulse=true end)
        select(owner,'synthetic-mark')
        local create_started=socket.gettime()
        tap(owner,'thought_create',true)
        report.thought_create_click_ms=math.floor((socket.gettime()-create_started)*1000)
        assert(owner.editor and owner.editor.draft_job and not owner.editor.input,
            'creating a thought read its draft in the click handler')
        wait(function() return create_pulse end)
        expect(owner.editor and owner.editor.draft_job and not owner.editor.input)
        wait(function() return owner.editor and owner.editor.input end)
        Journal.draft=original_draft
        report.thought_create_background=true
        local draft_text='合成本机草稿 😀\n可在离线后继续。'
        local draft_input=owner.editor.input
        draft_input:setInputText(draft_text);expect(TextSmoke.input(draft_input,{['😀']=true})==1);shot('draft')
        local original_save=Journal.save_draft
        local offline_requests=state().requests
        online=false
        Journal.save_draft=function() return nil,'storage' end
        assert(draft_input:onCloseDialog(),'Back did not reach a guarded close action')
        local prompt=UI:getTopmostVisibleWidget()
        expect(owner.editor.input==draft_input and prompt.cancel_text==tr('Keep editing')
            and draft_input:getInputText()==draft_text and #journal:drafts()==0)
        prompt:onClose()
        expect(owner.editor.input==draft_input and draft_input:getInputText()==draft_text)
        Journal.save_draft=original_save
        tap(owner,'close');expect(not owner.editor and state().requests==offline_requests and #journal:drafts()==1)
        expect(journal:drafts()[1].content==draft_text and state().posts==0)
        online=true
        report.close_save_retry_preserved_text=true
        local initial=assert(journal:drafts()[1])
        local list=draft_list(owner);select_draft(owner,list)
        Journal.draft=function(...)
            socket.sleep(.7)
            return original_draft(...)
        end
        local resume_pulse=false
        UI:scheduleIn(.1,function() resume_pulse=true end)
        local resume_started=socket.gettime()
        tap(owner,'resume_thought_draft')
        report.draft_resume_click_ms=math.floor((socket.gettime()-resume_started)*1000)
        assert(owner.editor and owner.editor.draft_job and not owner.editor.input,
            'restoring a draft read its body in the click handler')
        wait(function() return resume_pulse end)
        assert(owner.editor and owner.editor.draft_job and not owner.editor.input,
            'the interface did not handle events while the draft was loading')
        wait(function() return owner.editor and owner.editor.input end)
        Journal.draft=original_draft
        report.draft_resume_background=true
        expect(owner.editor.input:getInputText():find('合成本机草稿',1,true))
        -- Reopen the same saved draft through the account-wide notebook with
        -- no current book and no network. The exact cached mark must match.
        owner.editor.input:setInputText('不覆盖已保存的原稿')
        online=false
        Journal.save_draft=function() return nil,'storage' end
        tap(owner,'close')
        prompt=UI:getTopmostVisibleWidget()
        expect(prompt.ok_text==tr('Discard unsaved changes') and owner.editor.input:getInputText()=='不覆盖已保存的原稿')
        prompt.ok_callback();UI:close(prompt)
        Journal.save_draft=original_save
        expect(not owner.editor and #journal:drafts()==1 and journal:drafts()[1].content==draft_text)
        report.discard_keeps_saved_draft=true
        expect(journal:drafts()[1].token==initial.token and journal:drafts()[1].serial==initial.serial)
        list=draft_list(owner);select_draft(owner,list)
        tap(owner,'resume_thought_draft')
        wait(function() return owner.editor and owner.editor.input end)
        local sleeping_input=assert(owner.editor.input)
        local sleeping_text=draft_text..'\n休眠后保存。'
        sleeping_input:setInputText(sleeping_text)
        online=false;local sleep_requests=state().requests
        Journal.save_draft=function() return nil,'storage' end
        plugin:onSuspend()
        assert(plugin._my_marks_owner==owner and owner.editor and owner.editor.input==sleeping_input,
            'sleep discarded the thought editor after a local save failure')
        expect(sleeping_input:getInputText()==sleeping_text and journal:drafts()[1].token==initial.token)
        plugin:onResume()
        expect(owner.editor and owner.editor.input==sleeping_input and sleeping_input:getInputText()==sleeping_text
            and journal:drafts()[1].token==initial.token)
        plugin:onSuspend()
        Journal.save_draft=original_save
        plugin:onResume()
        expect(owner.editor and owner.editor.input==sleeping_input and journal:drafts()[1].content==sleeping_text
            and state().requests==sleep_requests)
        sleeping_input:setInputText(draft_text)
        tap(owner,'close')
        expect(not owner.editor and journal:drafts()[1].content==draft_text and state().requests==sleep_requests)
        report.sleep_save_retry_preserved_text=true
        online=false;local before=state().requests
        local Catalog=require('weread.ui.notebook_catalog')
        local function choose_draft(screenshot)
            expect(Catalog.show(plugin))
            local notebook=assert(plugin._notebook_owner)
            wait(function() return not notebook.context end)
            list=draft_list(notebook)
            expect(list.item_table[1].mandatory=='合成测试书籍')
            if screenshot then TextSmoke.menu_emoji(list,'😀');shot('notebook-drafts') end
            select_draft(notebook,list);tap(notebook,'resume_other_book_draft')
            expect(notebook.menu.saved_note_open and not plugin._my_marks_owner)
            return notebook
        end
        pcall(ffi.cdef,'void *mmap(void *, unsigned long, int, int, int, long); int munmap(void *, unsigned long);')
        local memory=ffi.C.mmap(nil,4096,3,0x21,-1,0);assert(memory~=ffi.cast('void *',-1))
        local gate=ffi.cast('int *',memory)
        local saved=journal:drafts()[1]
        local read_draft=Journal.draft
        Journal.draft=function(...)
            if tonumber(ffi.C.getpid())==parent then
                socket.sleep(.7)
                return read_draft(...)
            end
            gate[0]=1
            local deadline=socket.gettime()+10
            while gate[1]==0 do assert(socket.gettime()<deadline,'draft body read was not released');socket.sleep(.01) end
            return read_draft(...)
        end
        list=draft_list(owner)
        local started=socket.gettime()
        list:onMenuSelect(list.item_table[1])
        report.draft_body_click_ms=math.floor((socket.gettime()-started)*1000)
        local body_worker=owner.editor.draft_job and owner.editor.draft_job.worker
        assert(body_worker and body_worker.job,'opening a draft read its body on the interface thread')
        local body_pid=body_worker.job.pid
        local body_heartbeat=false;UI:scheduleIn(.1,function() body_heartbeat=true end)
        wait(function() return body_heartbeat and gate[0]==1 end)
        UI:close(owner.editor.dialog);gate[1]=1
        wait(function() return body_worker.runner.done(body_pid) end)
        expect(not owner.editor and not owner.menu._shelf_popup and journal:drafts()[1].token==saved.token)
        Journal.draft=read_draft;gate[0],gate[1]=0,0
        list=draft_list(owner);select_draft(owner,list)
        expect(owner.editor and owner.editor.dialog and owner.editor.dialog.text==saved.content)
        UI:close(owner.editor.dialog)
        report.draft_body_background_cancelled=true
        local previews=Journal.draft_previews
        Journal.draft_previews=function(...)
            assert(tonumber(ffi.C.getpid())~=parent,'draft list loaded on the interface thread')
            gate[0]=1
            local deadline=socket.gettime()+10
            while gate[1]==0 do assert(socket.gettime()<deadline,'preview read was not released');socket.sleep(.01) end
            return previews(...)
        end
        expect(Catalog.show(plugin));local stopped=assert(plugin._notebook_owner)
        wait(function() return not stopped.context end)
        select(stopped,'Local thought drafts')
        local preview_worker=assert(stopped.editor.draft_job).worker
        local preview_pid=preview_worker.job.pid
        local pulse=false;UI:scheduleIn(.1,function() pulse=true end)
        wait(function() return pulse and gate[0]==1 end)
        plugin:onSuspend();gate[1]=1
        wait(function() return preview_worker.runner.done(preview_pid) end)
        expect(plugin._notebook_owner==stopped and not stopped.editor and not stopped.menu._shelf_popup
            and journal:drafts()[1].token==saved.token)
        plugin:onResume()
        Catalog.cancel(plugin)
        Journal.draft_previews=previews;gate[0],gate[1]=0,0
        local read=Cache.read
        Cache.read=function(...)
            assert(tonumber(ffi.C.getpid())~=parent,'draft handoff read the target cache on the interface thread')
            gate[0]=1
            local deadline=socket.gettime()+10
            while gate[1]==0 do assert(socket.gettime()<deadline,'draft read was not released');socket.sleep(.01) end
            return read(...)
        end
        local notebook=choose_draft(true);local loading=notebook.menu.saved_note_open.worker
        local pid=loading.job.pid
        local beat=false;UI:scheduleIn(.1,function() beat=true end)
        wait(function() return beat and gate[0]==1 end)
        Catalog.cancel(plugin)
        gate[1]=1
        wait(function() return loading.runner.done(pid) end)
        expect(not notebook.menu.saved_note_open and not plugin._my_marks_owner and not plugin.busy_message)
        expect(journal:drafts()[1].token==saved.token and journal:drafts()[1].content==saved.content)
        Cache.read=read;ffi.C.munmap(memory,4096)
        notebook=choose_draft(false)
        wait(function() return not notebook.menu.saved_note_open end)
        owner=assert(plugin._my_marks_owner)
        wait(function() return owner.editor and owner.editor.input end)
        expect(owner.id=='900001' and notebook.child==owner and owner.editor and owner.editor.input)
        expect(owner.editor.input:getInputText():find('合成本机草稿',1,true) and state().requests==before)
        online=true
        owner.editor.input:setInputText('合成私密想法 😀\n原生编辑器第二行。')
        online=false;tap(owner,'submit_thought');expect(owner.editor~=nil and state().posts==0)
        expect(journal:drafts()[1].content==owner.editor.input:getInputText())
        UI:close(UI:getTopmostVisibleWidget());online=true
        tap(owner,'submit_thought');local heart=false;UI:scheduleIn(.1,function() heart=true end);wait(function() return heart end)
        expect(owner.editor~=nil)
        wait(function() return owner.editor.service.preview end)
        online=false;local request_count=state().requests;confirm(owner)
        expect(owner.editor and owner.editor.input and not owner.editor.service.preview
            and owner.editor.input:getInputText()==journal:drafts()[1].content
            and journal:read().phase=='idle' and state().requests==request_count)
        UI:close(UI:getTopmostVisibleWidget());online=true;tap(owner,'submit_thought')
        wait(function() return owner.editor.service.preview end);confirm(owner);notice(owner)
        expect(state().posts==1 and #state().snapshot.reviews==2 and journal:read().phase=='idle' and #journal:drafts()==0)
        report.phase='edit'
        owner=open(true);select(owner,'synthetic-created');tap(owner,'thought_edit')
        UI:close(owner.editor.input);expect(not owner.editor and #journal:drafts()==0 and state().posts==1)
        select(owner,'synthetic-created');tap(owner,'thought_edit');owner.editor.input:setInputText('合成编辑后想法 😀\n第二行仍完整。')
        tap(owner,'submit_thought');wait(function() return owner.editor.service.preview end);expect(TextSmoke.emoji(owner.editor.dialog.box_widget,{['😀']=true})==1);shot('confirm-edit');fault('lost_ack')
        confirm(owner);notice(owner)
        expect(state().posts==2 and state().snapshot.reviews[2].content=='合成编辑后想法 😀\n第二行仍完整。' and journal:read().phase=='idle')
        report.phase='delete'
        fault('read_unavailable');save_deletion(owner,'synthetic-created');fault('normal')
        local deletion=assert(journal:drafts()[1])
        local original_text=state().snapshot.reviews[2].content
        expect(deletion.operation=='delete' and deletion.reference_id=='synthetic-created'
            and state().posts==2 and journal:read().phase=='idle')
        remote(function(db) local v=load(db);v.snapshot.reviews[2].content='删除确认前从另一设备修改';save(db,v) end)
        select_draft(owner,draft_list(owner));tap(owner,'submit_thought_deletion');notice(owner)
        expect(state().posts==2 and journal:draft(deletion.draft_key).token==deletion.token
            and journal:read().phase=='idle')
        remote(function(db) local v=load(db);v.snapshot.reviews[2].content=original_text;save(db,v) end)
        online=false;expect(Catalog.show(plugin))
        local delete_notebook=assert(plugin._notebook_owner)
        wait(function() return not delete_notebook.context end)
        local saved_deletions=draft_list(delete_notebook)
        expect(saved_deletions.item_table[1].text:find(tr('Thought deletion request'),1,true))
        select_draft(delete_notebook,saved_deletions);shot('saved-deletion')
        online=true;tap(delete_notebook,'submit_thought_deletion')
        wait(function() return plugin._my_marks_owner and plugin._my_marks_owner.editor end)
        owner=assert(plugin._my_marks_owner);expect(owner.thoughts and delete_notebook.child==owner)
        wait(function() return owner.editor.service.preview end);expect(state().posts==2)
        fault('lost_ack');confirm(owner);notice(owner);fault('normal')
        expect(state().posts==3 and #state().snapshot.reviews==1 and journal:read().phase=='idle')
        expect(not journal:draft(deletion.draft_key))
        report.offline_deletion_submitted_from_notebook=true
        report.cloud_change_blocks_saved_deletion=true
        report.phase='stale-reference'
        select(owner,'synthetic-note');tap(owner,'thought_edit');owner.editor.input:setInputText('合成旧版本编辑草稿')
        remote(function(db) local v=load(db);v.snapshot.reviews[1].content='合成另一设备修改';save(db,v) end)
        tap(owner,'submit_thought');notice(owner)
        expect(state().posts==3 and journal:read().phase=='idle' and #journal:drafts()==1)
        remote(function(db) local v=load(db);v.snapshot=F.snapshot(codec);save(db,v) end)
        -- View and delete a stale draft without exposing a submit action.
        local drafts=draft_list(owner);select_draft(owner,drafts)
        tap(owner,'delete_thought_draft');notice(owner);expect(#journal:drafts()==0)
        report.phase='unknown-readback'
        owner=open(false);select(owner,'synthetic-mark');tap(owner,'thought_create');owner.editor.input:setInputText('合成未确认的想法')
        tap(owner,'submit_thought');wait(function() return owner.editor.service.preview end);fault('no_change');confirm(owner);notice(owner)
        expect(state().posts==4 and journal:read().phase=='pending' and #journal:drafts()==1)
        online=false;local pending_requests=state().requests
        select(owner,'Check last thought change');notice(owner)
        expect(journal:read().phase=='pending' and #journal:drafts()==1 and state().requests==pending_requests)
        online=true
        select(owner,'Check last thought change');wait(function() return owner.editor and owner.editor.service.preview end)
        expect(not owner.editor.service.preview.confirmed);tap(owner,'accept_thought_state')
        local accept=owner.menu._shelf_popup;expect(type(accept.ok_callback)=='function');accept.ok_callback();notice(owner)
        expect(state().posts==4 and journal:read().phase=='idle' and #journal:drafts()==1)
        fault('normal')
        report.phase='cancel-unsent'
        owner=open(false);select(owner,'synthetic-mark');tap(owner,'thought_create');owner.editor.input:setInputText('合成未提交草稿')
        tap(owner,'submit_thought');wait(function() return owner.editor.service.preview end);local stale=owner.menu._shelf_popup
        local unsent=owner.editor.service.preview_job
        UI:close(stale);expect(not owner.editor and journal:read().phase=='idle' and #journal:drafts()==1 and state().posts==4)
        local prepared=assert(journal:begin(unsent.metadata,unsent.access.scope,unsent.revision,unsent.input.draft))
        online=false;local unsent_requests=state().requests
        local sha=string.rep('a',64)
        local bookmark={bookmark=true,type=0,bookmarkId='bookmark:2:200:'..sha,range='200',markText='合成书签草稿',
            chapterUid=2,chapterIdx=3,source={book_id='900001',chapter_uid='2',chapter_idx=3,raw_sha256=sha,raw_bytes=1000}}
        local snapshot={book_id='900001',marks=Cache:new(plugin.library_db,plugin.client):read('900001'),thoughts=state().snapshot}
        local metadata=require('weread.lib.mark_edit_contract').make(codec,snapshot,'bookmark_create',bookmark,{bookId='900001',version=77}).metadata
        expect(require('weread.lib.mark_draft').save(mark_journal,plugin.client,'900001','bookmark_create',{reference=bookmark,direct=true}))
        local bookmark_draft=assert(mark_journal:drafts())[1]
        local pending_mark=assert(mark_journal:begin(metadata,unsent.access.scope,mark_journal:read().revision,bookmark_draft))
        local menu=offline_changes();review(menu,'thought','prepared');shot('offline-note-changes')
        confirm_offline_note(menu);refresh_done(menu)
        expect(journal:read().phase=='idle' and journal:drafts()[1].token==unsent.input.draft.token
            and state().requests==unsent_requests and not journal:claim(prepared))
        review(menu,'mark','prepared');confirm_offline_note(menu);refresh_done(menu)
        expect(mark_journal:read().phase=='idle' and not mark_journal:claim(pending_mark)
            and mark_journal:drafts()[1].token==bookmark_draft.token and state().requests==unsent_requests)
        pending_mark=assert(mark_journal:begin(metadata,unsent.access.scope,mark_journal:read().revision,bookmark_draft))
        menu=offline_changes();review(menu,'mark','prepared');expect(mark_journal:claim(pending_mark))
        confirm_offline_note(menu);refresh_done(menu)
        expect(mark_journal:read().phase=='pending' and mark_journal:drafts()[1].token==bookmark_draft.token
            and state().requests==unsent_requests)
        plugin:closeWeReadUI();owner=open(false)
        online=true
        report.phase='cancel-sent'
        select(owner,'synthetic-mark');tap(owner,'thought_create');owner.editor.input:setInputText('合成中断提交后的想法')
        tap(owner,'submit_thought');wait(function() return owner.editor.service.preview end);fault('cancel_after_send');confirm(owner)
        wait(function() return state().posts==5 end)
        UI:close(owner.menu._shelf_popup)
        expect(not owner.editor and journal:read().phase=='pending' and #journal:drafts()==1)
        shot('pending');fault('normal')
        local pending=journal:drafts()[1]
        local requests=state().requests
        online=false;plugin:closeWeReadUI()
        expect(Catalog.show(plugin))
        local local_notebook=assert(plugin._notebook_owner)
        wait(function() return not local_notebook.context end)
        local read_cache=Cache.read
        Cache.read=function() error('editing draft text consulted the quote cache',0) end
        local local_list=draft_list(local_notebook)
        select_draft(local_notebook,local_list)
        tap(local_notebook,'edit_local_thought_text')
        local input=assert(local_notebook.editor.input)
        expect(input:getInputText()==pending.content and not input.button_table:getButtonById('submit_thought'))
        input:setInputText(edited_pending_text)
        expect(TextSmoke.input(input,{['😀']=true})==1);shot('draft-text-offline')
        Journal.save_draft=function() return nil,'storage' end
        plugin:onSuspend()
        expect(local_notebook.editor and local_notebook.editor.input==input
            and input:getInputText()==edited_pending_text and journal:drafts()[1].token==pending.token)
        Journal.save_draft=original_save
        plugin:onResume()
        expect(local_notebook.editor and local_notebook.editor.input==input)
        tap(local_notebook,'close');expect(not local_notebook.editor)
        Cache.read=read_cache
        local edited=journal:drafts()[1]
        expect(edited.content==edited_pending_text and edited.token~=pending.token
            and edited.draft_key==pending.draft_key and edited.base_hash==pending.base_hash
            and edited.reference_id==pending.reference_id and journal:read().draft_token==pending.token
            and journal:read().phase=='pending' and state().requests==requests)
        report.offline_draft_text_saved=true
        plugin:closeWeReadUI();online=false;local reads=state().requests
        owner=open(true);save_deletion(owner,'synthetic-note')
        expect(#journal:drafts()==2 and journal:drafts()[1].operation=='delete'
            and journal:read().phase=='pending' and state().posts==5 and state().requests==reads)
        expect(state().forbidden==0)
    else
        report.phase='reconcile-restart'
        expect(journal:read().phase=='pending' and #journal:drafts()==2 and journal:drafts()[1].operation=='delete'
            and journal:drafts()[2].content==edited_pending_text and state().posts==5)
        online=false;local reads=state().requests
        report.phase='offline-draft-search'
        expect(plugin.library_db:putBook{bookId='900002',title=string.rep('长',22)..'书名尾段'})
        local long_content=string.rep('草稿正文',20)..'OfflineNeedle'
        local search_draft=assert(journal:save_draft('900002','edit','offline-search',string.rep('a',64),long_content,false))
        expect(require('weread.ui.notebook_catalog').show(plugin))
        local delete_notebook=assert(plugin._notebook_owner)
        wait(function() return not delete_notebook.context end)
        local deletions=draft_list(delete_notebook)
        expect(#deletions.item_table==3 and deletions.item_table[1].draft_key==search_draft.draft_key)
        local function search(query,clear)
            expect(deletions:onLeftButtonTap())
            local input=assert(deletions._shelf_popup)
            if query then input:setInputText(query) end
            tap({menu=deletions},clear and 'clear_draft_search' or 'submit_draft_search')
            expect(delete_notebook.editor and delete_notebook.editor.draft_job,'draft search ran inline')
            wait(function() return not (delete_notebook.editor and delete_notebook.editor.draft_job) end)
        end
        search('书名尾段 ＯＦＦＬＩＮＥＮＥＥＤＬＥ')
        expect(#deletions.item_table==1 and deletions.item_table[1].draft_key==search_draft.draft_key
            and not deletions.item_table[1].text:find('OfflineNeedle',1,true))
        search('找不到的草稿')
        expect(#deletions.item_table==1 and deletions.item_table[1].text==tr('No matching thought drafts.')
            and deletions.item_table[1].select_enabled==false)
        search(nil,true)
        expect(#deletions.item_table==3 and deletions.item_table[1].draft_key==search_draft.draft_key)
        search('OfflineNeedle')
        select_draft(delete_notebook,deletions);tap(delete_notebook,'edit_local_thought_text')
        expect(delete_notebook.editor.input:getInputText()==long_content)
        tap(delete_notebook,'close')
        expect(not delete_notebook.editor and journal:draft(search_draft.draft_key).token==search_draft.token
            and state().requests==reads)
        expect(journal:delete_draft(search_draft))
        report.offline_draft_search=true
        report.phase='reconcile-restart'
        deletions=draft_list(delete_notebook)
        expect(deletions.item_table[1].text:find(tr('Thought deletion request'),1,true))
        select_draft(delete_notebook,deletions);shot('deletion-reopen')
        expect(not delete_notebook.editor.dialog.button_table:getButtonById('export_thought_draft'))
        tap(delete_notebook,'discard_thought_deletion');notice(delete_notebook)
        expect(#journal:drafts()==1 and journal:drafts()[1].content==edited_pending_text
            and journal:read().phase=='pending' and state().posts==5 and state().requests==reads)
        report.offline_deletion_restored_and_discarded=true
        plugin:closeWeReadUI()
        local menu=offline_changes();review(menu,'mark','pending');confirm_offline_note(menu);refresh_done(menu)
        expect(state().requests==reads and mark_journal:read().phase=='pending')
        online=true
        review(menu,'mark','pending');confirm_offline_note(menu)
        wait(function()
            local dialog=menu._shelf_popup
            return dialog and dialog.button_table and dialog.button_table:getButtonById('resolve_highlight_change')
        end)
        tap({menu=menu},'resolve_highlight_change');refresh_done(menu)
        expect(mark_journal:read().phase=='idle' and #mark_journal:drafts()==1 and state().posts==5 and state().requests>reads)
        review(menu,'thought','pending');confirm_offline_note(menu)
        wait(function() return journal:read().phase=='idle' end);refresh_done(menu)
        expect(journal:read().phase=='idle' and #journal:drafts()==1
            and journal:drafts()[1].content==edited_pending_text and state().posts==5)
        expect(cache:read('900001').reviews[2].content=='合成中断提交后的想法')
        report.newer_draft_preserved=true
        -- Cleanup is synthetic only. The original thought remains exact.
        plugin:closeWeReadUI();local owner=open(true)
        local remaining=draft_list(owner)
        select_draft(owner,remaining);tap(owner,'delete_thought_draft');notice(owner)
        expect(#journal:drafts()==0 and state().posts==5)
        select(owner,'synthetic-created');tap(owner,'thought_delete');confirm(owner);notice(owner)
        expect(state().posts==6 and #state().snapshot.reviews==1 and state().snapshot.reviews[1].content==F.row().content)
        shot('restored')
    end
    plugin:closeWeReadUI()
    for _i,worker in ipairs(workers) do wait(function() return worker.runner.done(worker.pid) end) end
    local value=state();report.requests,report.posts,report.forbidden=value.requests,value.posts,value.forbidden
    expect(value.forbidden==0)
    local settings_file=assert(io.open(plugin.settings.settings_file));local bytes=settings_file:read('*a');settings_file:close()
    expect(not bytes:find('合成私密想法',1,true) and not bytes:find('合成本机草稿',1,true))
    report.phase,report.result='complete','PASS'
end)
if plugin then pcall(plugin.closeWeReadUI,plugin) end
if not ok then
    report.failed_line=tonumber(type(reason)=='string' and reason:match('thought_editor_probe%.lua:(%d+):')) or 0
    report.error_class=type(reason);report.synthetic_error=tostring(reason)
end
io.write('\nWEREAD_THOUGHT_EDITOR_RESULT='..json.encode(report)..'\n')
os.exit(ok and 0 or 1)
