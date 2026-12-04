-- Actual native selection menu/editor, workers, SQLite and loopback HTTP.
-- No real account, gesture claim, or public Internet access.
return function(reader,plugin,pump,shot,clean_popups,reopen)
    local Json,HTTP,LTN=require('json'),require('socket.http'),require('ltn12')
    local TextSmoke=assert(loadfile('/source/spec/koreader/thought_text_smoke.lua'))()
    local UI=require('ui/uimanager');local tr=require('weread.lib.plugin_util').tr
    local Selection=require('weread.ui.selection_thought');local id=assert(plugin:detectWeReadBook())
    local function saved_notes(open)
        assert(open(plugin,id))
        pump(function() return not plugin._my_marks_loading_source end)
        return assert(plugin._my_marks_owner)
    end
    assert(plugin.settings.mock_endpoint:match('^http://127%.0%.0%.1:%d+$'))
    local Reference=require('weread.lib.selection_reference');local capture_native=Reference.capture_native
    function Reference.capture_native(input,...)
        local file=assert(io.open(os.getenv('WEREAD_EVIDENCE')..'/selection-synthetic-context.json','wb'))
        file:write(Json.encode(input));file:close();return capture_native(input,...)
    end
    local function request(path,value)
        local pieces,body={},value and Json.encode(value)
        local _,code=HTTP.request{url=plugin.settings.mock_endpoint..path,proxy=plugin.settings.mock_endpoint,
            method=body and 'POST' or 'GET',source=body and LTN.source.string(body),sink=LTN.sink.table(pieces),
            headers=body and {['Content-Type']='application/json',['Content-Length']=tostring(#body)} or {}}
        assert(code==200);return Json.decode(table.concat(pieces))
    end
    local function copy(value) return Json.decode(Json.encode(value)) end
    local function counter(path)
        local count=0;for _i,row in ipairs(request('/__state').totals) do if row.path==path then count=count+row.count end end;return count
    end
    local function same(a,b)
        if type(a)~=type(b) then return false end
        if type(a)~='table' then return a==b end
        for key,value in pairs(a) do if not same(value,b[key]) then return false end end
        for key in pairs(b) do if a[key]==nil then return false end end;return true
    end
    if reopen then
        assert(require('weread.lib.mark_style').default(plugin.settings)==2,'fresh process lost the chosen default style')
        assert(require('weread.lib.mark_color').default(plugin.settings)==3,'fresh process lost the chosen default color')
        pump(function() return plugin._personal_marks and plugin._personal_marks.complete and plugin._personal_marks.local_marks.loaded end)
        local own_display=plugin._personal_marks
        local saved_marks=assert(require('weread.lib.my_cloud_marks_store'):new(plugin.library_db,plugin.client):read(id))
        local saved_color=false
        for _i,mark in ipairs(saved_marks.updated) do if mark.bookmarkId=='synthetic-display-offline' then saved_color=mark.colorStyle==5 end end
        assert(saved_color,'fresh process lost the saved mark color')
        local color_owner=saved_notes(plugin.showMyCloudMarks);local color_row=false
        for _i,item in ipairs(color_owner.menu.item_table) do
            if item.my_note_id=='synthetic-display-offline' then item.callback();color_row=true;break end
        end
        assert(color_row);local color_action=false
        for _i,buttons in ipairs(color_owner.menu._shelf_popup.buttons_table) do
            for _j,button in ipairs(buttons) do if button.id=='change_highlight_color' then button.callback();color_action=true;break end end
            if color_action then break end
        end
        assert(color_action);UI:forceRePaint()
        assert(color_owner.menu._shelf_popup.buttontable:getButtonById('highlight_color_3').enabled==false
            and color_owner.menu._shelf_popup.buttontable:getButtonById('highlight_color_5').enabled==true)
        shot('highlight-color-offline-reopen');plugin:cancelMyCloudMarks();clean_popups(reader)
        assert(#own_display.records==1 and own_display.records[1].bookmarkId=='synthetic-display-offline'
            and own_display.records[1].style==0 and own_display.records[1].note.style==2,
            'fresh offline process lost the local appearance or the cached cloud mark')
        local origin=reader.document:getXPointer()
        reader.rolling:onGotoXPointer(own_display.records[1].pos0)
        UI:forceRePaint();assert(#own_display.overlay.visible>0,'fresh offline underline has no native screen boxes')
        shot('personal-highlight-offline-reopen')
        reader.rolling:onGotoXPointer(origin);UI:forceRePaint()
        local point
        for _i,entry in ipairs(own_display.bookmarks) do if entry.bookmarkId=='synthetic-bookmark-offline' then point=entry end end
        assert(point,'fresh offline process lost cached bookmark point')
        reader.rolling:onGotoXPointer(point.pos0);UI:forceRePaint()
        assert(own_display.indicator.rect,'fresh offline native corner missing');shot('bookmark-indicator-offline')
        reader.rolling:onGotoXPointer(origin);UI:forceRePaint()
        local bookmarks=saved_notes(plugin.showMyCloudBookmarks);local opened=false
        for _i,item in ipairs(bookmarks.menu.item_table) do
            if item.my_note_id=='synthetic-bookmark-offline' then item.callback();opened=true;break end
        end
        assert(opened and bookmarks.menu._shelf_popup,'offline bookmark cache lost')
        UI:forceRePaint();shot('bookmark-offline-reopen')
        bookmarks.menu._shelf_popup.button_table:getButtonById('open_bookmark'):onTapSelectButton()
        pump(function() return not plugin._my_marks_owner and not plugin._read_resume_active and not bookmarks.navigation end)
        clean_popups(reader)
        assert(require('weread.lib.mark_edit_service').new_journal(plugin.library_db,plugin.client):read().phase=='pending','fresh process lost pending highlight')
        assert(require('weread.lib.mark_edit_service').new_journal(plugin.library_db,plugin.client):read().metadata.operation=='style','fresh process lost pending style operation')
        local journal=require('weread.lib.thought_edit_store'):new(plugin.library_db,plugin.client)
        assert(journal:read().phase=='pending' and #journal:drafts()==1,'fresh process lost selection draft or pending operation')
        assert(require('weread.ui.notebook_catalog').show(plugin))
        local notebook=assert(plugin._notebook_owner)
        pump(function() return not notebook.context end)
        for _i,item in ipairs(notebook.menu.item_table) do if item.text==tr('Local thought drafts') then item.callback();break end end
        pump(function() return not (notebook.editor and notebook.editor.draft_job) end)
        notebook.editor.dialog.item_table[1].callback()
        pump(function() return not (notebook.editor and notebook.editor.draft_job) end)
        UI:forceRePaint()
        notebook.menu._shelf_popup.button_table:getButtonById('resume_other_book_draft'):onTapSelectButton()
        pump(function() return not plugin._my_marks_loading_source end)
        local own=assert(plugin._my_marks_owner)
        pump(function() return own.editor and own.editor.input end)
        assert(own.id==id and notebook.child==own,'notebook lost its resumed selection owner')
        assert(own.editor.input:getInputText()=='等待独立核对的选区想法 😀🙂','offline resume lost pending draft text')
        assert(journal:read().phase=='pending','offline resume replayed or cleared pending operation')
        assert(TextSmoke.input(own.editor.input,{['😀']=true,['🙂']=true})==2)
        shot('selection-thought-offline-reopen');plugin:cancelMyCloudMarks();clean_popups(reader)
        local function discard_draft(label,button,expected_count,screenshot)
            assert(require('weread.ui.notebook_catalog').show(plugin))
            local drafts_notebook=assert(plugin._notebook_owner)
            pump(function() return not drafts_notebook.context end)
            local list_opened
            for _,item in ipairs(drafts_notebook.menu.item_table) do
                if item.text==tr('Local bookmark and highlight drafts') then item.callback();list_opened=true;break end
            end
            assert(list_opened)
            pump(function() return drafts_notebook.mark_editor and drafts_notebook.mark_editor.dialog
                and drafts_notebook.mark_editor.dialog.item_table end)
            local saved=drafts_notebook.mark_editor.dialog.item_table
            assert(#saved==expected_count)
            local selected=false
            for _,item in ipairs(saved) do
                if item.text:find(tr(label),1,true) then item.callback();selected=true;break end
            end
            assert(selected,'fresh process lost '..label)
            pump(function() return plugin._my_marks_owner and plugin._my_marks_owner.mark_editor end)
            local draft_owner=assert(plugin._my_marks_owner);assert(drafts_notebook.child==draft_owner)
            UI:forceRePaint();shot(screenshot)
            draft_owner.menu._shelf_popup.button_table:getButtonById(button):onTapSelectButton()
            plugin:cancelMyCloudMarks();clean_popups(reader)
        end
        discard_draft('Highlight deletion request','discard_mark_deletion',2,'highlight-deletion-offline-reopen')
        discard_draft('Highlight appearance draft','discard_highlight_appearance',1,'highlight-appearance-offline-reopen')
        local marks=require('weread.lib.mark_edit_service').new_journal(plugin.library_db,plugin.client,{highlights=true})
        assert(#assert(marks:drafts())==0 and marks:read().metadata.operation=='style',
            'offline discard changed the submitted intent or kept a draft')
        pump(function() return own_display.complete and #own_display.records==1 and own_display.records[1].style==2 end)
        local cached=require('weread.lib.my_cloud_marks_store'):new(plugin.library_db,plugin.client):read(id)
        assert(same(cached,saved_marks),'offline discard changed the saved mark')
        plugin:cancelMyCloudMarks();clean_popups(reader)
        local file=assert(io.open(os.getenv('WEREAD_EVIDENCE')..'/selection-thought-reopen-result.json','wb'))
        file:write(Json.encode{result='PASS',synthetic_only=true,fresh_process=true,offline_source_restore=true,
            local_draft_and_pending_kept=true,pending_style_kept=true,cached_personal_highlight_displayed=true,offline_bookmark_located=true,
            offline_deletion_discarded=true,offline_appearance_restored_and_discarded=true,
            offline_http_requests=0,automatic_replay=false});file:close();return
    end
    local original=copy(request('/__state').selection_thoughts)
    local auth_posts=counter('/login')+counter('/web/login/renewal')
    local original_online=plugin.isNetworkOnline
    local scope=plugin.settings:get_auth_scope();local credentials=require('weread.lib.native_credentials'):new(plugin.settings)
    local _,revision=credentials:read()
    assert(credentials:save({vid=scope.vid,accessToken='mock-native-access',refreshToken='mock-native-refresh',
        deviceId='eink334691225'..string.rep('1',19)},scope,revision,26))
    local config=copy(plugin.settings:get('sync'));local quiet=copy(config);quiet.upload_on_close=false;quiet.upload_interval_minutes=0
    plugin.settings:set('sync',quiet);plugin.settings:flush();plugin.progress_sync.interval:halt()
    clean_popups(reader)
    local text='选区专用开始😀&标记跨标签文字结尾🙂\n第二段选区验证。'
    local firsts=reader.document:findAllText('选区专用开始',false,0,10,false,0)
    local lasts=reader.document:findAllText('第二段选区验证。',false,0,10,false,0)
    assert(firsts and #firsts==1 and lasts and #lasts==1)
    local first,last=firsts[1].start,lasts[1]['end']
    reader.rolling:onGotoXPointer(first)
    UI:setInputTimeout(0);UI:handleInput();UI:forceRePaint()
    local selected={pos0=first,pos1=last,text=reader.document:getTextFromXPointers(first,last)}
    assert(require('weread.lib.source_dom').normalize(selected.text)==require('weread.lib.source_dom').normalize(text))
    local origin=reader.document:getXPointer();local notes=copy(reader.annotation.annotations)
    local journal=require('weread.lib.thought_edit_store'):new(plugin.library_db,plugin.client)
    local client_request=plugin.client.request;local parent=tonumber(require('ffi').C.getpid())
    local hold_create
    local function delayed_receipt(...)
        require('socket').sleep(15)
        return ...
    end
    function plugin.client:request(options)
        local operation=({['https://i.weread.qq.com/review/add']='create',['https://i.weread.qq.com/review/useredit']='edit',
            ['https://i.weread.qq.com/review/delete']='delete'})[options.url]
        if operation or options.url:find('https://i.weread.qq.com/review/list?',1,true) or options.diagnostic_api=='source_currentness' then
            assert(tonumber(require('ffi').C.getpid())~=parent,'selection verification blocked native UI')
        end
        if operation then
            local intent=assert(journal:read());local body=Json.decode(options.body)
            assert(intent.phase=='pending' and intent.metadata.operation==operation and intent.metadata.book_id==id)
            assert(intent.metadata.request_hash==require('weread.lib.thought_edit_contract').body_hash(body))
            assert(operation=='create' and body.chapterIdx==nil and body.isPrivate==1 or operation~='create' and body.reviewId~='synthetic-existing-thought')
            assert(options.skip_cookie and options.persist_response_cookies==false and options.sensitive and not options.headers.Cookie)
        end
        if operation=='create' and hold_create then return delayed_receipt(client_request(self,options)) end
        return client_request(self,options)
    end
    local function row(owner,label)
        for _i,item in ipairs(owner.menu.item_table) do
            if item.text==tr(label) then
                item.callback()
                if label=='Write private thought' then pump(function() return not owner.editor or owner.editor.input end) end
                return
            end
        end
        error('missing native selection row: '..label)
    end
    local function tap(owner,key)
        UI:forceRePaint();assert(owner.menu._shelf_popup.button_table:getButtonById(key),'missing editor button '..key):onTapSelectButton()
        if key=='thought_edit' then pump(function() return not owner.editor or owner.editor.input end) end
    end
    local function open(highlight_only)
        clean_popups(reader);reader.highlight.selected_text=copy(selected);reader.highlight:onShowHighlightMenu()
        UI:forceRePaint()
        assert(reader.highlight.highlight_dialog.buttontable:getButtonById('weread_selection_thought')):onTapSelectButton()
        local started_owner
        pump(function()
            started_owner=plugin._selection_thought_owner or started_owner
            return started_owner and (started_owner.reference or started_owner.error)
        end)
        assert(started_owner.reference,'native selection capture failed: '..tostring(started_owner.error))
        assert(not reader.highlight.selected_text,'consumed selection still blocks native source capture')
        local owner=plugin._selection_thought_owner
        assert(owner.reference.selection and owner.reference.markText==text)
        if not highlight_only then row(owner,'Write private thought');assert(owner.editor.input) end
        return owner
    end
    dofile('/source/spec/koreader/bookmark_editor_smoke.lua')(reader,plugin,pump,shot,clean_popups,row,tap,request,same)
    dofile('/source/spec/koreader/mark_editor_smoke.lua')(reader,plugin,pump,shot,clean_popups,open,row,tap,request,same)
    local content='来自原生选区的私密想法 😀\n第二行内容'
    plugin.isNetworkOnline=function() return false end
    local owner=open();owner.editor.input:setInputText(content)
    local offline_input=owner.editor.input
    plugin:onNetworkDisconnected()
    assert(owner.editor.input==offline_input and offline_input:getInputText()==content,'disconnect closed the local editor')
    tap(owner,'save_thought_draft')
    assert(request('/__state').selection_posts==0 and #journal:drafts()==1)
    shot('selection-thought-offline-draft');Selection.cancel(plugin);clean_popups(reader)
    local display=assert(plugin._personal_marks)
    local lane=display.local_marks
    pump(function() return lane.complete and #lane.overlay.records==1 end)
    local local_mark=lane.overlay.records[1];assert(local_mark.draft.thought and local_mark.style==4)
    reader.rolling:onGotoXPointer(local_mark.pos0);UI:forceRePaint()
    local box=assert(lane.overlay.visible[1]).rect
    shot('selection-thought-local-underline')
    assert(plugin:_onXPointerOverlayTap{pos={x=box.x+box.w/2,y=box.y+box.h/2}})
    if display.picker then
        local found
        for _,item in ipairs(display.picker.item_table) do
            if item.my_note_kind=='thought_draft' then found=true;item.callback();break end
        end
        assert(found,'overlap picker did not distinguish the local thought')
    end
    pump(function() return plugin._my_marks_owner and plugin._my_marks_owner.editor and plugin._my_marks_owner.editor.input end)
    assert(plugin._my_marks_owner.editor.input:getInputText()==content)
    plugin:cancelMyCloudMarks();clean_popups(reader)
    reader.rolling:onGotoXPointer(origin);UI:forceRePaint()
    owner=open(true);row(owner,'Local thought drafts')
    pump(function() return owner.editor and owner.editor.dialog and owner.editor.dialog.item_table end)
    owner.editor.dialog.item_table[1].callback()
    pump(function() return not (owner.editor and owner.editor.draft_job) end)
    tap(owner,'delete_thought_draft')
    pump(function() return lane.complete end)
    assert(#journal:drafts()==0 and #lane.overlay.records==0,'deleted thought draft remained on its paragraph')
    Selection.cancel(plugin);clean_popups(reader)
    owner=open();owner.editor.input:setInputText(content);tap(owner,'save_thought_draft')
    Selection.cancel(plugin);clean_popups(reader)
    owner=open();require('weread.ui.thought_editor').cancel(plugin,owner);row(owner,'Local thought drafts')
    pump(function() return not (owner.editor and owner.editor.draft_job) end)
    owner.editor.dialog.item_table[1].callback()
    pump(function() return not (owner.editor and owner.editor.draft_job) end)
    assert(TextSmoke.emoji(owner.editor.dialog.box_widget,{['😀']=true})==1)
    tap(owner,'resume_thought_draft')
    pump(function() return owner.editor and owner.editor.input end)
    assert(owner.editor.input:getInputText()==content,'selection draft lost text or source')
    plugin.isNetworkOnline=original_online
    local link=plugin.isNetworkLinkAvailable
    local function editable_after_check()
        assert(owner.editor and owner.editor.input and owner.editor.input:getInputText()==content
            and not plugin._cloud_note_requests,'interrupted check did not return to the saved draft editor')
        local drafts=journal:drafts()
        assert(#drafts==1 and drafts[1].content==content and journal:read().phase=='idle'
            and request('/__state').selection_posts==0,'read-only interruption lost the draft or dispatched it')
    end
    for _,path in ipairs({'/review/list','/web/book/chapter/e_0'}) do
        request('/__control',{match=path,times=1,status=503})
        tap(owner,'submit_thought');pump(function() return not owner.editor or owner.editor.input end)
        editable_after_check()
    end
    request('/__control',{match='/review/list',times=0,delay=2})
    tap(owner,'submit_thought')
    local read_pid=assert(owner.editor.service.worker.job).pid
    pump(function()
        for target,count in pairs(request('/__state').active_requests) do
            if count>0 and target:find('/review/list',1,true) then return true end
        end
        return false
    end)
    plugin.isNetworkLinkAvailable=function() return false end
    plugin:onNetworkDisconnected()
    editable_after_check()
    pump(function() return require('ffi/util').isSubProcessDone(read_pid) end)
    local offline_edit=owner.editor.input
    content=content..'\n断网后继续编辑。'
    offline_edit:setInputText(content);tap(owner,'submit_thought')
    assert(owner.editor.input==offline_edit,'editing the draft offline closed the input')
    editable_after_check()
    plugin.isNetworkLinkAvailable=link;plugin:onNetworkConnected()
    request('/__control',{match='',times=0,delay=0})
    tap(owner,'submit_thought')
    pump(function() return owner.editor and owner.editor.service.preview end)
    local stale=assert(owner.editor.dialog.button_table:getButtonById('confirm_thought_change'))
    plugin.isNetworkLinkAvailable=function() return false end
    plugin:onNetworkDisconnected()
    stale:onTapSelectButton()
    editable_after_check()
    plugin.isNetworkLinkAvailable=link;plugin:onNetworkConnected()
    assert(not owner.editor.service.preview,'reconnect reused the interrupted preview')
    tap(owner,'submit_thought');pump(function() return not owner.editor or owner.editor.service.preview end)
    assert(owner.editor and owner.editor.service.preview,'selection source preflight failed')
    assert(TextSmoke.emoji(owner.editor.dialog.box_widget,{['😀']=true,['🙂']=true})>=2)
    shot('selection-thought-native-confirmation')
    hold_create=true;tap(owner,'confirm_thought_change')
    local in_flight=assert(owner.editor.service.worker.job).pid
    pump(function() return request('/__state').selection_posts==1 end)
    plugin.isNetworkLinkAvailable=function() return false end
    plugin:onNetworkDisconnected()
    assert(plugin._selection_thought_owner==owner and not owner.editor and not plugin._cloud_note_requests)
    assert(journal:read().phase=='pending' and journal:drafts()[1].content==content)
    pump(function() return require('ffi/util').isSubProcessDone(in_flight) end)
    hold_create=false
    Selection.cancel(plugin);clean_popups(reader)
    local offline_changes=require('weread.ui.offline_changes')
    assert(offline_changes.show(plugin))
    local changes=assert(plugin._offline_changes_menu)
    local function pending_thought()
        pump(function() return not changes._offline_worker end)
        for _,item in ipairs(changes.item_table) do
            local record=item.offline_record
            if record and record.kind=='thought' then
                item.callback()
                assert(changes._shelf_popup).ok_callback()
                return
            end
        end
        error('pending thought was lost from Offline changes')
    end
    plugin.isNetworkLinkAvailable=link
    request('/__control',{match='/review/list',times=0,delay=2})
    pending_thought()
    pump(function()
        for target,count in pairs(request('/__state').active_requests) do
            if count>0 and target:find('/review/list',1,true) then return true end
        end
        return false
    end)
    plugin.isNetworkLinkAvailable=function() return false end
    plugin:onNetworkDisconnected()
    assert(plugin._offline_changes_menu==changes and not plugin._cloud_note_requests)
    assert(journal:read().phase=='pending' and journal:drafts()[1].content==content and request('/__state').selection_posts==1)
    UI:close(UI:getTopmostVisibleWidget());plugin.isNetworkLinkAvailable=link
    request('/__control',{match='',times=0,delay=0})
    pending_thought()
    pump(function() return journal:read().phase=='idle' and not changes._offline_worker end)
    local state=request('/__state');assert(state.selection_posts==1 and #journal:drafts()==0)
    offline_changes.cancel(plugin);clean_popups(reader)
    pump(function() return lane.complete end)
    assert(#lane.overlay.records==0,'submitted thought still appeared as a local draft')
    local created
    for key,value in pairs(state.selection_thoughts) do
        if key~='synthetic-existing-thought' then assert(not created and value.isPrivate==1 and value.content==content and value.abstract==text);created=key end
    end
    assert(created and same(state.selection_thoughts['synthetic-existing-thought'],original['synthetic-existing-thought']))
    Selection.cancel(plugin);clean_popups(reader)
    local function operate(operation,new_text)
        local own=saved_notes(plugin.showMyCloudThoughts)
        local item
        for _i,value in ipairs(own.menu.item_table) do if value.my_note_id==created then item=value end end
        assert(item);item.callback()
        assert(TextSmoke.emoji(own.menu._shelf_popup.box_widget,{['😀']=true,['🙂']=true})>=2)
        tap(own,'thought_'..operation)
        if new_text then own.editor.input:setInputText(new_text);tap(own,'submit_thought') end
        pump(function() return own.editor and own.editor.service.preview end)
        tap(own,'confirm_thought_change');pump(function() return not own.editor end)
        plugin:cancelMyCloudMarks();clean_popups(reader)
    end
    operate('edit','已修改的新选区想法');assert(request('/__state').selection_thoughts[created].content=='已修改的新选区想法')
    operate('delete');assert(request('/__state').selection_posts==3 and same(request('/__state').selection_thoughts,original))
    owner=open();owner.editor.input:setInputText('来源变化时保留草稿');tap(owner,'submit_thought')
    pump(function() return owner.editor and owner.editor.service.preview end)
    request('/__control',{selection_source_revision=2});tap(owner,'confirm_thought_change');pump(function() return not owner.editor end)
    assert(request('/__state').selection_posts==3 and journal:read().phase=='idle' and #journal:drafts()==1,'changed source dispatched or lost draft')
    request('/__control',{selection_source_revision=1})
    Selection.cancel(plugin);clean_popups(reader)
    owner=open();owner.editor.input:setInputText('取消检查时保留的草稿');tap(owner,'submit_thought')
    local worker=owner.editor.service.worker;local pid=worker.job and worker.job.pid
    Selection.cancel(plugin);clean_popups(reader)
    if pid then pump(function() return worker.runner.done(pid) end) end
    assert(request('/__state').selection_posts==3 and journal:read().phase=='idle' and #journal:drafts()==1)
    owner=open();owner.editor.input:setInputText('原文授权失效时保留的草稿')
    request('/__control',{match='/web/book/chapter/e_0',status=401,times=1});tap(owner,'submit_thought')
    pump(function() return not owner.editor end)
    assert(request('/__state').selection_posts==3 and journal:read().phase=='idle' and #journal:drafts()==1)
    assert(UI:getTopmostVisibleWidget().text==tr('Log in again to verify the selected text. Your local draft is kept.'))
    request('/__control',{match='',times=0,status=503});Selection.cancel(plugin);clean_popups(reader)
    owner=open();owner.editor.input:setInputText('派发前取消时保留的草稿');tap(owner,'submit_thought')
    pump(function() return owner.editor and owner.editor.service.preview end)
    request('/__control',{match='/web/book/chapter/e_0',status=503,times=1,delay=2})
    tap(owner,'confirm_thought_change')
    pump(function()
        for target,count in pairs(request('/__state').active_requests) do if count>0 and target:find('/web/book/chapter/e_0',1,true) then return true end end
        return false
    end)
    assert(journal:read().phase=='prepared','source preflight claimed a write too early')
    plugin.isNetworkLinkAvailable=function() return false end
    plugin:onNetworkDisconnected()
    assert(plugin._selection_thought_owner==owner and not owner.editor and not plugin._cloud_note_requests)
    assert(journal:read().phase=='idle' and request('/__state').selection_posts==3 and #journal:drafts()==1)
    plugin.isNetworkLinkAvailable=link
    Selection.cancel(plugin);clean_popups(reader)
    request('/__control',{match='',times=0,delay=0})
    request('/__control',{selection_thought_mode='empty'})
    owner=open();owner.editor.input:setInputText('丢失回执仍独立核对的私密选区想法');tap(owner,'submit_thought')
    pump(function() return owner.editor and owner.editor.service.preview end)
    tap(owner,'confirm_thought_change');pump(function() return not owner.editor end)
    state=request('/__state');assert(state.selection_posts==4 and journal:read().phase=='idle' and #journal:drafts()==0)
    created=nil;for key in pairs(state.selection_thoughts) do if key~='synthetic-existing-thought' then assert(not created);created=key end end
    assert(created);Selection.cancel(plugin);clean_popups(reader);operate('delete')
    assert(request('/__state').selection_posts==5 and same(request('/__state').selection_thoughts,original))
    request('/__control',{selection_thought_mode='no_change'})
    owner=open();owner.editor.input:setInputText('等待独立核对的选区想法 😀🙂');tap(owner,'submit_thought')
    pump(function() return owner.editor and owner.editor.service.preview end)
    tap(owner,'confirm_thought_change');pump(function() return not owner.editor end)
    assert(request('/__state').selection_posts==6 and journal:read().phase=='pending' and #journal:drafts()==1)
    row(owner,'Write private thought');tap(owner,'submit_thought');assert(not owner.editor)
    assert(request('/__state').selection_posts==6 and journal:read().phase=='pending','unknown result resent')
    Selection.cancel(plugin);clean_popups(reader)
    request('/__control',{selection_thought_mode='plain'})
    assert(reader.document:getXPointer()==origin and same(reader.annotation.annotations,notes),'selection workflow moved reader or changed notes')
    assert(counter('/login')+counter('/web/login/renewal')==auth_posts,'selection workflow renewed authentication automatically')
    plugin.client.request=client_request
    plugin.settings:set('sync',config);plugin.settings:flush();plugin.progress_sync.interval:halt()
    local file=assert(io.open(os.getenv('WEREAD_EVIDENCE')..'/selection-thought-result.json','wb'))
    file:write(Json.encode{result='PASS',synthetic_only=true,actual_selection_menu=true,cooperative_native_capture=true,
        background_source_verification=true,offline_draft_restore=true,private_create_edit_delete=true,
        changed_source_refuses_post=true,original_thought_preserved=true,reader_position_and_notes_preserved=true,
        lost_receipt_independent_readback=true,unknown_result_pending_no_resend=true,unicode_entities_and_cross_paragraph=true,
        cancelled_preparation_keeps_draft=true,cancelled_source_preflight_prevents_dispatch=true,web_401_keeps_draft_without_renewal=true,
        durable_pending_before_post=true,optional_native_index_omitted=true,offline_input_survives_disconnect=true,
        interrupted_readonly_check_returns_to_input=true,expired_preview_cannot_submit_after_disconnect=true,
        disconnected_before_send_keeps_draft=true,disconnected_after_send_readonly_recovery=true,
        offline_changes_recheck_survives_disconnect=true,mock_data_posts=6,real_account_data_posts=0});file:close()
end
