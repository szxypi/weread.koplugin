-- Installed plugin + ReaderUI position check against a local synthetic service.
require('jit').off();require('ffi').log=function() end;require('setupkoenv')
assert(os.getenv('WEREAD_SYNTHETIC')=='1')
local home=assert(os.getenv('KO_HOME'));local plugin=home..'/plugins/weread.koplugin'
package.path=plugin..'/?.lua;'..package.path
G_reader_settings=require('luasettings'):open(home..'/settings.reader.lua');G_defaults=require('luadefaults'):open()
G_reader_settings:saveSetting('extra_plugin_paths',{home..'/plugins'})
local Device=require('device');require('document/canvascontext'):init(Device)
local json=require('json');local input=json.decode(assert(io.stdin:read('*a')))
local credential_state=type(input.credential_state)=='string' and input.credential_state or nil
local settings=require('weread.lib.settings'):new();assert(settings.data_dir==home..'/weread')
settings:set('account',{user_vid=input.credentials.vid,name='Synthetic',login_method='qr'})
settings:set('cookies',credential_state=='missing_web' and {} or {
    wr_vid = input.credentials.vid,
    wr_skey = 'synthetic-web-access',
})
settings:flush()
if input.mode:find('^interval') then
    local sync=settings:get('sync',{});sync.upload_interval_minutes=1
    sync.upload_on_close=input.mode:find('^interval_close')~=nil;settings:set('sync',sync);settings:flush()
end
local scope=assert(settings:get_auth_scope());assert(settings:auth_scope_matches(scope))
local credential_store=require('weread.lib.native_credentials'):new(settings)
local existing,revision,_,renewal_pending=credential_store:read()
if existing then assert(existing.vid==input.credentials.vid and existing.accessToken==input.credentials.accessToken)
else assert(credential_store:save(input.credentials,scope,revision,1)) end
if renewal_pending and credential_state~='pending_renewal' then
    assert(credential_store:release_renewal(scope,revision))
end
if credential_state=='missing_native' then
    local _,latest=credential_store:read();assert(credential_store:clear(scope,latest))
elseif credential_state=='pending_renewal' then
    local _,latest=credential_store:read();assert(credential_store:begin_renewal(scope,latest))
end
local loader=require('pluginloader');loader.enabled_plugins,loader.disabled_plugins,loader.loaded_plugins={},{},{}
for _,item in ipairs(loader:_discover()) do if item.name=='weread' then loader:_load{item} end end
assert(#loader.enabled_plugins==1)
package.path=plugin..'/?.lua;'..package.path
local UI=require('ui/uimanager');local socket=require('socket');local Reader=require('apps/reader/readerui')
if input.mode:find('^interval_close') then UI:show(require('ui/widget/widget'):new{}) end
local function wait(predicate)
    local deadline=socket.gettime()+90
    while not predicate() do
        assert(socket.gettime()<deadline,'native position UI timeout')
        UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
    end
end
local function configure(active)
active.settings.mock_endpoint=input.mock_endpoint
active.isNetworkConnected=function() return not input.offline end
active.isNetworkLinkAvailable=function() return not input.offline or input.link_up==true end
local ffi=require('ffi');local interface_pid=ffi.C.getpid()
active.isNetworkOnline=function()
    assert(not credential_state,'saving a local draft without usable authorization probed reachability')
    if input.link_up then
        assert(ffi.C.getpid()~=interface_pid,'offline selection probed Internet reachability on the interface thread')
    end
    return not input.offline
end
local requests=active.client.request
active.client.request=function(self,options)
    assert(not input.offline,'offline selection attempted a network request')
    local url=options.url;assert(options.sensitive and options.skip_cookie and options.persist_response_cookies==false)
    assert(url=='https://i.weread.qq.com/book/info?bookId=42'
        or url=='https://i.weread.qq.com/book/getProgress?bookId=42'
        or (input.mode:find('^preview') or input.mode:find('^upload') or input.mode:find('^interval')) and url=='https://i.weread.qq.com/shelf/sync'
        or (input.mode:find('^upload') or input.mode:find('^interval')) and (url=='https://i.weread.qq.com/feature?synckey=0'
            or url=='https://i.weread.qq.com/book/read')
        or url=='https://i.weread.qq.com/book/chapterInfos'
        or input.mode:find('^selection_direct_') and (url:find('https://i.weread.qq.com/book/bookmarklist?',1,true)==1
            or url:find('https://i.weread.qq.com/review/list?',1,true)==1
            or url=='https://i.weread.qq.com/book/addBookmark' or url=='https://i.weread.qq.com/book/removeBookmark'
            or url=='https://i.weread.qq.com/review/add')
        or url:find('https://i.weread.qq.com/book/chapterdownload?',1,true)==1
        or url=='https://weread.qq.com/api/userInfo?userVid=12345678'
        or url=='https://weread.qq.com/web/book/chapterInfos'
        or (input.mode:find('^preview') or input.mode:find('^upload') or input.mode:find('^interval'))
            and url:find('https://weread.qq.com/web/book/getProgress?',1,true)==1
        or url:find('https://weread.qq.com/web/reader/',1,true)==1
        or input.plain_text and (url=='https://weread.qq.com/web/book/chapter/t_0' or url=='https://weread.qq.com/web/book/chapter/t_1')
        or url:find('https://weread.qq.com/web/book/chapter/e_',1,true)==1)
    if url:find('https://weread.qq.com/web/',1,true)==1 then
        assert(options.headers.Cookie:find('synthetic-refreshed-cookie',1,true),'account cookie rotation was not used')
    end
    return requests(self,options)
end
active.showInfo=function(self,message) self.checked_message=message end
active.showTransientInfo=function(self,message) self.transient_message=message end
end
local function restart_draft_text()
    return 'Synthetic offline text through restart 😀\n'..string.rep('Draft paragraph.\n',4300)..'Last line.'
end
if input.mode=='selection_direct_recover_after_restart' then
    assert(input.offline and not Reader.instance)
    local FM=require('apps/filemanager/filemanager')
    FM:showFiles(home);wait(function() return FM.instance and FM.instance.weread end)
    local host=FM.instance.weread;configure(host)
    local journal=require('weread.lib.thought_edit_store'):new(host.library_db,host.client)
    local Recovery=require('weread.lib.thought_recovery_store')
    local backup=Recovery:new(host.settings.data_dir,host.library_db:accountKey())
    local previews=assert(backup:previews());assert(#previews==1)
    local checkpoint=assert(backup:read(previews[1]))
    assert(checkpoint.content==restart_draft_text() and #assert(journal:drafts())==0)
    local catalog=require('weread.ui.notebook_catalog')
    assert(catalog.show(host));local notebook=assert(host._notebook_owner)
    wait(function() return not notebook.context end)
    local tr=require('weread.lib.plugin_util').tr
    local open
    for _,item in ipairs(notebook.menu.item_table) do if item.text==tr('Local thought drafts') then open=item.callback;break end end
    assert(open);open()
    wait(function() return notebook.editor and notebook.editor.dialog and notebook.editor.dialog.item_table end)
    local entry=notebook.editor.dialog.item_table[1]
    assert(entry.mandatory==tr('Unsaved thought'));entry.callback()
    wait(function() return notebook.editor and notebook.editor.input end)
    local recovery=notebook.editor.input
    assert(recovery:getInputText()==checkpoint.content)
    recovery:setInputText(checkpoint.content..'\nEdited after restart')
    local remove=Recovery.remove;Recovery.remove=function() return false end
    UI:forceRePaint();assert(recovery.button_table:getButtonById('save_thought_draft')):onTapSelectButton()
    Recovery.remove=remove
    local values=assert(journal:drafts())
    assert(#values==1 and values[1].content==checkpoint.content..'\nEdited after restart'
        and values[1].reference_id==checkpoint.reference_id and #assert(backup:previews())==1)
    open();wait(function() return notebook.editor and notebook.editor.dialog and notebook.editor.dialog.item_table end)
    assert(#notebook.editor.dialog.item_table==1 and notebook.editor.dialog.item_table[1].mandatory~=tr('Unsaved thought')
        and #assert(backup:previews())==0,'an interrupted cleanup showed a saved thought as unsaved')
    assert(journal:delete_draft(values[1]))
    print('WEREAD_POSITION_READER='..json.encode{ok=true,mode=input.mode})
    return
end
if input.mode:find('^selection_direct_notebook_draft') then
    local submit=input.mode=='selection_direct_notebook_draft_submit'
    assert(input.offline~=submit)
    local FM=require('apps/filemanager/filemanager')
    FM:showFiles(home);wait(function() return FM.instance and FM.instance.weread end)
    local host=FM.instance.weread;configure(host)
    local network,link=host.isNetworkOnline,host.isNetworkLinkAvailable
    host.isNetworkLinkAvailable=function() return false end
    host.isNetworkOnline=function() error('opening a saved notebook draft checked the network') end
    assert(not host.ui.document and not Reader.instance)
    local journal=require('weread.lib.thought_edit_store'):new(host.library_db,host.client)
    local drafts=assert(journal:drafts())
    assert(#drafts==1 and drafts[1].book_id=='42')
    local original=drafts[1]
    local catalog=require('weread.ui.notebook_catalog')
    assert(catalog.show(host));local notebook=assert(host._notebook_owner)
    wait(function() return not notebook.context end)
    local tr=require('weread.lib.plugin_util').tr
    local open
    for _,item in ipairs(notebook.menu.item_table) do if item.text==tr('Local thought drafts') then open=item.callback end end
    assert(open);open()
    wait(function() return notebook.editor and notebook.editor.dialog and notebook.editor.dialog.item_table end)
    notebook.editor.dialog.item_table[1].callback()
    wait(function() return not (notebook.editor and notebook.editor.draft_job) end)
    UI:forceRePaint()
    assert(notebook.menu._shelf_popup.button_table:getButtonById('resume_other_book_draft')):onTapSelectButton()
    wait(function()
        local owner=host._my_marks_owner
        return owner and owner.editor and owner.editor.input or host.checked_message
    end)
    local owner=assert(host._my_marks_owner);assert(owner.id=='42' and notebook.child==owner and not host.ui.document)
    if input.mode~='selection_direct_notebook_draft_missing' then
        local editor=assert(owner.editor)
        assert(editor.input:getInputText()==original.content and editor.source_file==input.path)
        if input.unindexed then assert(editor.reference.chapterIdx==nil and editor.reference.source.chapter_idx==nil) end
        assert(editor.source_lease and editor.source_lease:owns())
        assert(not require('weread.lib.native_direct_cache').acquire(host.settings,scope.vid,owner.id))
    else
        assert(not owner.editor and host.checked_message==tr('The selected source is unavailable or changed. Your local draft is kept.'))
        assert(assert(journal:draft(original.draft_key)).token==original.token)
    end
    if submit then
        host.isNetworkOnline,host.isNetworkLinkAvailable=network,link
        local function tap(id)
            UI:forceRePaint()
            assert(owner.menu._shelf_popup.button_table:getButtonById(id)):onTapSelectButton()
        end
        tap('submit_thought')
        wait(function() return owner.editor and owner.editor.service.preview or host.checked_message end)
        assert(owner.editor and owner.editor.service.preview,'notebook draft did not verify its selected source')
        tap('confirm_thought_change')
        wait(function() return not owner.editor end)
        assert(not journal:draft(original.draft_key) and journal:read().phase=='idle')
    end
    catalog.cancel(host)
    assert(not host._my_marks_owner and not host._notebook_owner and not host.ui.document)
    if not submit then
        local retained=assert(journal:draft(original.draft_key))
        assert(retained.content==original.content and retained.token==original.token and retained.serial==original.serial,
            'viewing and closing a notebook draft rewrote it')
    end
    local lease=assert(require('weread.lib.native_direct_cache').acquire(host.settings,scope.vid,owner.id));lease:release()
    print('WEREAD_POSITION_READER='..json.encode{ok=true,mode=input.mode})
    return
end
Reader:showReader(input.path)
wait(function() return Reader.instance and Reader.instance.document and Reader.instance.weread end)
local reader=Reader.instance;local host=reader.weread;local destination_host
local disconnect_restore=input.mode=='selection_direct_thought_disconnect_restore'
if disconnect_restore then input.offline=true end
configure(host)
local open_file=host.openFile
host.openFile=function(self,path,callback,...)
    return open_file(self,path,function(next_reader)
        destination_host=assert(next_reader.weread);configure(destination_host)
        return callback(next_reader)
    end,...)
end
local native_worker=require('weread.lib.memory_worker'):new{scheduler=UI,codec=host.client,max_bytes=65536,timeout=180}
local captured,point,point_error
host._native_direct_position_worker={cancel=function() native_worker:cancel() end,start=function(_,task,callback)
    local ctx=assert(host._native_direct_position);captured={text=ctx.input.text,offset=ctx.input.point_offset}
    if input.mode:find('^preview') then
        task=function()
            local value,why=require('weread.lib.native_direct_upload_preview').prepare(host.client,host.settings,ctx.entry,
                ctx.file,ctx.input,ctx.native,ctx.web,function() return true end)
            if value then
                assert(value.dispatch_authorized==false and value.desired.summary and value.desired.raw_percent==50)
                return {position=value.position}
            end
            return {error=why}
        end
    end
    return native_worker:start(task,function(value)
        point=value.position or value.comparison and value.comparison.position or value.preview and value.preview.position;point_error=value.error
        callback(value)
    end)
end}
local function open_menu()
    local id=(input.mode:find('^upload') or input.mode:find('^interval')) and 'native_upload_position'
        or (input.mode:find('^cloud') or input.mode:find('^cross_')) and 'native_cloud_position' or 'native_position_check'
    assert(host:onShowWeReadQuickMenu())
    wait(function()
        local top=UI:getTopmostVisibleWidget()
        return top and type(top.getButtonById)=='function' and top:getButtonById(id)~=nil
    end)
    UI:forceRePaint();assert(UI:getTopmostVisibleWidget():getButtonById(id)):onTapSelectButton()
end
local function local_overlay()
    local lane=assert(host._personal_marks).local_marks
    wait(function() return lane.loaded and not lane.loading and not lane.job and not lane.task end)
    return lane.overlay
end
if input.mode:find('^selection_direct_inline_draft') then
    local overlay=local_overlay()
    if input.mode=='selection_direct_inline_draft_missing' then
        assert(#overlay.records==0,'damaged source displayed a draft')
    else
        local journal=require('weread.lib.thought_edit_store'):new(host.library_db,host.client)
        local draft=assert(assert(journal:drafts())[1])
        assert(#overlay.records==1 and overlay.records[1].draft.thought and overlay.records[1].style==4)
        local mark=overlay.records[1]
        assert(reader.document:getTextFromXPointers(mark.pos0,mark.pos1):find('Unique paragraph',1,true))
        reader.rolling:onGotoXPointer(mark.pos0);UI:forceRePaint()
        local box=assert(overlay.visible[1]).rect
        local position=reader.document:getXPointer()
        local function tap_draft()
            host.checked_message=nil
            assert(host:_onXPointerOverlayTap{pos={x=box.x+box.w/2,y=box.y+box.h/2}},'local thought was not tappable')
            wait(function()
                local owner=host._my_marks_owner
                return owner and owner.editor and owner.editor.input or host.checked_message
            end)
            assert(Reader.instance==reader and reader.document:getXPointer()==position,'the draft moved the reading page')
            return assert(host._my_marks_owner)
        end
        local function damage(path)
            local file=assert(io.open(path,'rb'));local original=assert(file:read('*a'));assert(file:close())
            file=assert(io.open(path,'ab'));assert(file:write('corrupt'));assert(file:close())
            return function()
                local restored=assert(io.open(path,'wb'));assert(restored:write(original));assert(restored:close())
            end
        end
        local alternate=input.mode=='selection_direct_inline_draft_archive_lost' and assert(input.alternate_path)
        local restore
        if alternate then
            restore=damage(input.path)
            local restore_alternate=damage(alternate)
            local missing=tap_draft()
            assert(not missing.editor and host.checked_message==require('weread.lib.plugin_util').tr(
                'The selected source is unavailable or changed. Your local draft is kept.')
                and assert(journal:draft(draft.draft_key)).token==draft.token,'a missing substitute changed the draft')
            require('weread.ui.my_cloud_marks').cancel(host)
            restore_alternate()
        end
        local owner=tap_draft()
        local editor=assert(owner.editor,host.checked_message)
        assert(editor.input:getInputText()==draft.content and editor.source_file==(alternate or input.path)
            and editor.source_lease and editor.source_lease:owns())
        if input.unindexed then assert(editor.reference.chapterIdx==nil) end
        local before=editor.input:getInputText()
        editor.input:setInputText(before..' revised')
        UI:forceRePaint()
        assert(owner.menu._shelf_popup.button_table:getButtonById('save_thought_draft')):onTapSelectButton()
        wait(function() return not owner.editor end)
        require('weread.ui.my_cloud_marks').cancel(host)
        local updated=assert(journal:draft(draft.draft_key))
        assert(updated.content==before..' revised' and updated.token~=draft.token)
        if restore then
            restore()
            require('weread.ui.personal_marks').drafts_changed(host,'42')
        end
        assert(local_overlay().records[1].draft.token==updated.token,'inline draft retained the old revision')
    end
    print('WEREAD_POSITION_READER='..json.encode{ok=true,mode=input.mode})
    return
end
if input.mode:find('^selection_direct') then
    require('weread.ui.selection_thought')
    assert(host._selection_thought_hook,'native chapter selection action was not attached')
    local quote=input.plain_text and 'Unique paragraph 0002' or 'Unique paragraph 0001'
    local matches=assert(reader.document:findAllText(quote,false,0,3,false,0))
    assert(#matches==1 and matches[1].start and matches[1]['end'])
    local weak_draft=input.mode=='selection_direct_weak_highlight' or input.mode=='selection_direct_weak_bookmark'
    local bookmark=input.mode:find('^selection_direct_bookmark')~=nil or input.mode=='selection_direct_weak_bookmark'
    local cloud_error=({
        selection_direct_auth_expired='Authorize or renew E-Ink login in settings, then try again.',
        selection_direct_web_expired='Log in again to verify the selected text.',
        selection_direct_limited='WeRead is limiting requests. Please try again later.',
        selection_direct_service_unavailable='This selection could not be matched to the original source. Try another passage or download this chapter again.',
    })[input.mode]
    local save_draft=input.mode=='selection_direct_thought_draft'
        or input.mode=='selection_direct_thought_offline_draft' or input.mode=='selection_direct_thought_offline_locked'
        or input.mode=='selection_direct_thought_offline_slow_check' or disconnect_restore
    if bookmark then
        reader.rolling:onGotoXPointer(matches[1].start);reader.document:clearSelection();UI:forceRePaint()
        if input.mode=='selection_direct_bookmark_quick' then
            assert(host:onShowWeReadQuickMenu())
            wait(function() local top=UI:getTopmostVisibleWidget()
                return top and type(top.getButtonById)=='function' and top:getButtonById('native_save_bookmark')~=nil end)
            UI:forceRePaint();assert(UI:getTopmostVisibleWidget():getButtonById('native_save_bookmark')):onTapSelectButton()
        else
            local action;local tr=require('weread.lib.plugin_util').tr
            for _,item in ipairs(host:getMainMenuItems()) do if item.text==tr('Save cloud bookmark') then action=item.callback end end
            assert(action,'native direct bookmark menu missing');action()
        end
    else
        reader.highlight.selected_text={text=quote,pos0=matches[1].start,pos1=matches[1]['end']}
        reader.highlight:onShowHighlightMenu();UI:forceRePaint()
        assert(reader.highlight.highlight_dialog.buttontable:getButtonById('weread_selection_thought')):onTapSelectButton()
    end
    wait(function() return host._selection_thought_owner~=nil or host.checked_message~=nil end)
    local owner=assert(host._selection_thought_owner,host.checked_message)
    if input.mode=='selection_direct_disconnect_prepare' then
        wait(function() return require('libs/libkoreader-lfs').attributes(input.disconnect_signal) end)
        local online_worker=assert(owner.worker)
        assert(online_worker.job and not owner.reference and not owner.offline_source)
        input.offline=true
        host:onNetworkDisconnected()
        assert(not online_worker.job and owner.worker~=online_worker and owner.offline_source)
        wait(function() return owner.reference or host.checked_message end)
        assert(host._selection_thought_owner==owner and owner.reference and owner.reference.markText==quote,
            host.checked_message or 'the original selection was lost after disconnect')
        local tr=require('weread.lib.plugin_util').tr
        local local_action
        for _,item in ipairs(owner.menu.item_table) do
            assert(item.text~=tr('Save highlight'))
            if item.text==tr('Save highlight locally') then local_action=item.callback end
        end
        assert(local_action)()
        local journal=require('weread.lib.mark_edit_service').new_journal(host.library_db,host.client,{highlights=true})
        local drafts=assert(journal:drafts())
        assert(#drafts==1 and journal:read().phase=='idle')
        assert(journal:delete_draft(drafts[1]))
    elseif input.mode=='selection_direct_move' then
        wait(function() return owner.direct_entry and owner.worker and owner.worker.job end)
        reader.rolling:onGotoPage(2);UI:forceRePaint()
        wait(function() return not host._selection_thought_owner end)
        assert(not owner.reference and not host.checked_message,'changed page accepted a selection')
    else
        wait(function() return owner.reference or host.checked_message end)
        if input.mode=='selection_direct_mismatch' or input.mode=='selection_direct_offline_missing'
            or cloud_error and input.expect_source_missing then
            assert(not owner.reference and host.checked_message,'unavailable source exposed a selection')
            local message=cloud_error
                or input.mode=='selection_direct_offline_missing' and 'The offline chapter source is unavailable. Reconnect and select this text again.'
            if message then assert(host.checked_message==require('weread.lib.plugin_util').tr(message),'wrong source error') end
        else
            assert(owner.reference and require(bookmark and 'weread.lib.bookmark_reference' or 'weread.lib.selection_reference')
                .valid(owner.reference,'42',input.unindexed==true))
            if input.unindexed then assert(owner.reference.chapterIdx==nil and owner.reference.source.chapter_idx==nil) end
            if input.offline and not input.link_up then
                assert(owner.offline_source)
                for _,item in ipairs(owner.menu.item_table) do
                    assert(item.text~=require('weread.lib.plugin_util').tr('Save highlight'),'offline menu exposed cloud highlight')
                end
            end
            local thought=input.mode:find('^selection_direct_thought')~=nil
            if weak_draft then
                local tr=require('weread.lib.plugin_util').tr
                local cloud_label=tr(bookmark and 'Save cloud bookmark' or 'Save highlight')
                local local_label=tr(bookmark and 'Save bookmark locally' or 'Save highlight locally')
                assert(not owner.offline_source,'a linked reader waited for reachability before showing the source')
                local action,cloud
                for _,item in ipairs(owner.menu.item_table) do
                    if item.text==local_label then action=item.callback end
                    if item.text==cloud_label then cloud=item.callback end
                end
                assert(cloud and action);action()
                local journal=require('weread.lib.mark_edit_service').new_journal(host.library_db,host.client,{highlights=not bookmark})
                local drafts=assert(journal:drafts())
                assert(#drafts==1 and journal:read().phase=='idle')
                assert(journal:delete_draft(drafts[1]))
            elseif bookmark or input.mode:find('^selection_direct_mark') or thought then
                local tr=require('weread.lib.plugin_util').tr
                local label=tr(bookmark and 'Save cloud bookmark' or thought and 'Write private thought' or 'Save highlight');local action
                for _,item in ipairs(owner.menu.item_table) do if item.text==label then action=item.callback;break end end
                assert(action,'selection action missing')
                if input.mode=='selection_direct_thought_offline_locked' then
                    local cache=require('weread.lib.native_direct_cache')
                    local lease=assert(cache.acquire(host.settings,owner.scope.vid,owner.id))
                    action();assert(not owner.editor and host.checked_message==tr('This chapter is being updated or cleaned. Try opening the thought again.'))
                    lease:release();host.checked_message=nil
                end
                if input.mode=='selection_direct_thought_offline_slow_check' then
                    local cache=require('weread.lib.native_direct_cache');local identify=cache.identify
                    cache.identify=function(...) socket.sleep(4);return identify(...) end
                    local started=socket.gettime();action();cache.identify=identify
                    assert(socket.gettime()-started<2 and owner.editor and not owner.editor.input,'source check blocked UI')
                    local pulse=false;UI:scheduleIn(.1,function() pulse=true end)
                    wait(function() return pulse end)
                    assert(socket.gettime()-started<3 and not owner.editor.input,'UI stalled while checking source')
                else action() end
                if thought then wait(function() return owner.editor and owner.editor.input or host.checked_message end) end
                local function tap(id)
                    UI:forceRePaint();local popup=assert(owner.menu._shelf_popup)
                    assert(popup.button_table:getButtonById(id),'missing '..id):onTapSelectButton()
                end
                if thought then
                    assert(owner.editor and owner.editor.input)
                    if input.mode=='selection_direct_thought_offline_submit' then
                        assert(owner.editor.input:getInputText()==('Synthetic private thought'..(input.unindexed and ' revised' or '')),
                            'offline draft was not retained after restart')
                    elseif input.mode~='selection_direct_thought_web_index_changed' then
                        owner.editor.input:setInputText('Synthetic private thought')
                    end
                    if input.mode=='selection_direct_thought_autosave_crash' then
                        local backup=require('weread.lib.thought_recovery_store'):new(host.settings.data_dir,host.library_db:accountKey())
                        local journal=require('weread.lib.thought_edit_store'):new(host.library_db,host.client)
                        local editor=owner.editor.input
                        assert(not backup:exists() and #assert(journal:drafts())==0)
                        editor:setInputText(restart_draft_text())
                        local limit=socket.gettime()+3
                        wait(function() return socket.gettime()>=limit end)
                        local previews=assert(backup:previews());assert(#previews==1)
                        local slot=assert(backup:read(previews[1]))
                        assert(slot.reference_id==owner.reference.bookmarkId and slot.base_hash==owner.editor.base_hash
                            and slot.content==editor:getInputText() and #assert(journal:drafts())==0)
                        assert(Reader.instance==reader and owner.editor.input==editor)
                        print('WEREAD_POSITION_READER='..json.encode{ok=true,mode=input.mode});io.flush()
                        require('ffi/posix_h')
                        local ffi=require('ffi');ffi.C.kill(ffi.C.getpid(),9)
                        error('forced stop failed')
                    end
                    if input.mode=='selection_direct_thought_checkpoint_exit' then
                        local Recovery=require('weread.lib.thought_recovery_store')
                        local backup=Recovery:new(host.settings.data_dir,host.library_db:accountKey())
                        local locked=assert(host.library_db:open());locked:exec('BEGIN IMMEDIATE')
                        local journal=require('weread.lib.thought_edit_store'):new(host.library_db,host.client)
                        local body=restart_draft_text()
                        local editor=owner.editor.input
                        local manual='Standalone manual checkpoint 😀\nSecond line.'
                        editor:setInputText(manual)
                        tap('save_thought_draft')
                        local initial=assert(backup:previews());assert(#initial==1)
                        assert(backup:read(initial[1]).content==manual and owner.editor.input==editor
                            and host.checked_message==tr('Recovery copy saved. Open Local thought drafts to recover the text.'))
                        tap('submit_thought')
                        local after_continue=assert(backup:previews());assert(#after_continue==1)
                        assert(backup:matches(initial[1]) and owner.editor.input==editor
                            and host.checked_message==tr('Recovery copy saved. Save the local draft before submitting.'))
                        editor:setInputText('');tap('save_thought_draft')
                        assert(backup:matches(initial[1]) and backup:read(initial[1]).content==manual)
                        editor:setInputText(body)
                        host:onSuspend()
                        local previews=assert(backup:previews());assert(#previews==1)
                        assert(previews[1].id==initial[1].id and previews[1].revision==initial[1].revision+1
                            and backup:read(previews[1]).content==body and owner.editor.input==editor)
                        host:onResume()
                        assert(backup:matches(previews[1]) and #assert(backup:previews())==1 and owner.editor.input==editor)
                        assert(Reader.instance==reader and #assert(journal:drafts())==0)
                        locked:exec('ROLLBACK');locked:close()
                        -- The process exits with the editor open. A separate
                        -- KOReader process uses the file manager to restore it.
                        print('WEREAD_POSITION_READER='..json.encode{ok=true,mode=input.mode})
                        return
                    end
                    if input.mode=='selection_direct_thought_forced_close' then
                        local Store=require('weread.lib.thought_edit_store')
                        local journal=Store:new(host.library_db,host.client)
                        local key=Store.draft_key(owner.id,'create',owner.reference.bookmarkId)
                        assert(not journal:draft(key))
                        local base_hash=owner.editor.base_hash
                        local body='Synthesized multiline offline thought 😀\nReopen from the file manager.'
                        owner.editor.input:setInputText(body)
                        local write_draft=Store.save_draft
                        Store.save_draft=function() return nil,'storage' end
                        reader:onClose(false)
                        assert(not owner.editor and not Reader.instance and not journal:draft(key))
                        local cache=require('weread.lib.native_direct_cache')
                        assert(cache.acquire(host.settings,scope.vid,owner.id)):release()
                        local FM=require('apps/filemanager/filemanager')
                        FM:showFiles(home);wait(function() return FM.instance and FM.instance.weread end)
                        local next_host=FM.instance.weread;assert(next_host~=host and not next_host.ui.document)
                        configure(next_host)
                        local catalog=require('weread.ui.notebook_catalog')
                        assert(catalog.show(next_host));local notebook=assert(next_host._notebook_owner)
                        wait(function() return not notebook.context end)
                        local drafts_action
                        for _i,item in ipairs(notebook.menu.item_table) do
                            if item.text==tr('Local thought drafts') then drafts_action=item.callback;break end
                        end
                        assert(drafts_action);drafts_action()
                        wait(function() return notebook.editor and notebook.editor.dialog and notebook.editor.dialog.item_table end)
                        local list=assert(notebook.editor and notebook.editor.dialog,
                            'the file manager could not find the unsaved text')
                        assert(list.item_table[1].mandatory==tr('Unsaved thought'))
                        list.item_table[1].callback()
                        wait(function() return notebook.editor and notebook.editor.input end)
                        local recovery=assert(notebook.editor.input)
                        UI:forceRePaint()
                        assert(recovery:getInputText()==body and not recovery.button_table:getButtonById('submit_thought'))
                        assert(recovery.button_table:getButtonById('save_thought_draft')):onTapSelectButton()
                        assert(notebook.editor.input==recovery and not journal:draft(key),'a failed retry lost the recovery text')
                        assert(recovery.button_table:getButtonById('close')):onTapSelectButton()
                        local keep=assert(notebook.editor.close_prompt)
                        assert(keep.text==tr('Discard the recovery copy and the unsaved text?'))
                        keep:onClose()
                        assert(notebook.editor.input==recovery and recovery:getInputText()==body)
                        Store.save_draft=write_draft
                        local newer=assert(journal:save_draft(owner.id,'create',owner.reference.bookmarkId,
                            base_hash,'Newer draft in SQLite',false))
                        assert(recovery.button_table:getButtonById('save_thought_draft')):onTapSelectButton()
                        assert(notebook.editor.input==recovery and recovery:getInputText()==body
                            and journal:draft(key).token==newer.token,'recovery overwrote a newly saved draft')
                        assert(journal:delete_draft(newer))
                        assert(recovery.button_table:getButtonById('save_thought_draft')):onTapSelectButton()
                        local draft=assert(journal:draft(key))
                        assert(not notebook.editor and draft.content==body and draft.book_id==owner.id
                            and draft.reference_id==owner.reference.bookmarkId and journal:read().phase=='idle')
                        assert(journal:delete_draft(draft))
                        print('WEREAD_POSITION_READER='..json.encode{ok=true,mode=input.mode})
                        return
                    end
                    if input.mode=='selection_direct_thought_suspend' then
                        local Store=require('weread.lib.thought_edit_store')
                        local journal=Store:new(host.library_db,host.client)
                        local key=Store.draft_key(owner.id,'create',owner.reference.bookmarkId)
                        assert(not journal:draft(key))
                        local page=reader:getCurrentPage()
                        local write_draft=Store.save_draft
                        local editor=owner.editor.input
                        Store.save_draft=function() return nil,'storage' end
                        host:onSuspend()
                        assert(host._selection_thought_owner==owner and owner.editor and owner.editor.input==editor,
                            'a failed suspend save closed the selected-text editor')
                        assert(editor:getInputText()=='Synthetic private thought' and not journal:draft(key))
                        Store.save_draft=write_draft
                        host:onResume()
                        assert(owner.editor and owner.editor.input==editor
                            and assert(journal:draft(key)).content=='Synthetic private thought')
                        host:onSuspend()
                        assert(not owner.editor and not host._selection_thought_owner)
                        local draft=assert(journal:draft(key))
                        assert(draft.content=='Synthetic private thought' and journal:read().phase=='idle')
                        local lease=assert(require('weread.lib.native_direct_cache').acquire(host.settings,scope.vid,owner.id))
                        lease:release()
                        host:onResume()
                        local mark=assert(local_overlay().records[1])
                        local text=reader.document:getTextFromXPointers(mark.pos0,mark.pos1)
                        assert(reader:getCurrentPage()==page and text:find(quote,1,true) and mark.draft.token==draft.token,
                            'suspend lost the reading page or the draft quote')
                        print('WEREAD_POSITION_READER='..json.encode{ok=true,mode=input.mode})
                        return
                    end
                    if input.mode=='selection_direct_thought_offline_locked' then
                        local cache=require('weread.lib.native_direct_cache')
                        assert(not cache.acquire(host.settings,owner.scope.vid,owner.id),'open thought editor did not protect its chapter')
                    end
                    if save_draft then
                        tap('save_thought_draft');wait(function() return not owner.editor end)
                        assert(host.checked_message==tr('Thought draft saved on this device.'));host.checked_message=nil
                        local journal=require('weread.lib.thought_edit_store'):new(host.library_db,host.client)
                        local saved=assert(assert(journal:drafts())[1])
                        local drafts_action
                        for _,item in ipairs(owner.menu.item_table) do if item.text==tr('Local thought drafts') then drafts_action=item.callback;break end end
                        assert(drafts_action);drafts_action()
                        wait(function() return not (owner.editor and owner.editor.draft_job) end)
                        assert(owner.editor and owner.editor.dialog.item_table[1])
                        local network=host.isNetworkOnline
                        host.isNetworkOnline=function() error('resuming a cached selection checked the network') end
                        owner.editor.dialog.item_table[1].callback()
                        wait(function() return not (owner.editor and owner.editor.draft_job) end)
                        if disconnect_restore then
                            assert(os.remove(input.native_source))
                            input.offline=false;host.isNetworkOnline=network
                            tap('resume_thought_draft')
                            wait(function() return require('libs/libkoreader-lfs').attributes(input.disconnect_signal) end)
                            local check=assert(owner.editor)
                            local worker=assert(check.restore_worker)
                            assert(worker.job and host._cloud_note_requests[check] and not check.input)
                            input.offline=true;host:onNetworkDisconnected()
                            assert(not worker.job and not owner.editor and not owner.menu._shelf_popup and not host._cloud_note_requests)
                            assert(host.checked_message==tr('The selected source is unavailable or changed. Your local draft is kept.'))
                            drafts_action()
                            wait(function() return owner.editor and owner.editor.dialog and owner.editor.dialog.item_table end)
                            owner.editor.dialog.item_table[1].callback()
                            wait(function() return not (owner.editor and owner.editor.draft_job) end)
                            tap('edit_local_thought_text')
                            assert(owner.editor.draft_only and owner.editor.input:getInputText()==saved.content)
                            tap('close')
                            local same=assert(journal:draft(saved.draft_key))
                            assert(same.token==saved.token and same.serial==saved.serial and journal:read().phase=='idle')
                            print('WEREAD_POSITION_READER='..json.encode{ok=true,mode=input.mode})
                            return
                        end
                        tap('resume_thought_draft')
                        wait(function() return owner.editor and owner.editor.input or host.checked_message end)
                        host.isNetworkOnline=network
                        assert(owner.editor.input:getInputText()=='Synthetic private thought','direct draft did not restore')
                        require('weread.ui.thought_editor').cancel(host,owner)
                        local retained=assert(journal:draft(saved.draft_key))
                        assert(retained.token==saved.token and retained.serial==saved.serial,
                            'unchanged local draft was saved again when closing its editor')
                        if input.mode=='selection_direct_thought_offline_locked' then
                            local lease=assert(require('weread.lib.native_direct_cache').acquire(host.settings,owner.scope.vid,owner.id))
                            lease:release()
                        end
                    else
                        tap('submit_thought');wait(function() return not owner.editor or owner.editor.service.preview end)
                        assert(owner.editor and owner.editor.service.preview,'direct thought preflight failed')
                        tap('confirm_thought_change');wait(function() return not owner.editor end)
                    end
                else
                    wait(function() return not owner.mark_editor or owner.mark_editor.service.preview end)
                    assert(owner.mark_editor and owner.mark_editor.service.preview,'direct highlight preflight failed')
                    tap('confirm_highlight_change');wait(function() return not owner.mark_editor end)
                end
                local changed=input.mode:find('_changed$')~=nil
                local pending=input.mode:find('_no_effect$')~=nil
                assert(save_draft or host.checked_message==tr(pending and (thought
                    and 'A thought change needs checking. Use Check last thought change before submitting again.'
                    or 'A cloud mark change needs checking. Use Check last cloud mark change before submitting again.')
                    or changed and (thought
                    and 'The thought or quoted highlight changed, or could not be checked. Your local draft is kept. Refresh and try again.'
                    or 'The cloud mark or its source changed, overlaps a saved note, or could not be checked. Refresh and try again.')
                    or thought and 'Cloud thought change verified.' or bookmark and 'Cloud bookmark change verified.' or 'Cloud highlight change verified.'),
                    'unexpected direct annotation result')
                if input.mode=='selection_direct_bookmark_roundtrip' then
                    local raw,format=require('weread.lib.native_direct_mark_source_store'):new(host.library_db):read(owner.direct_entry)
                    assert(raw and format==(input.plain_text and 'web_txt' or 'web_xhtml'),
                        'the source verified before dispatch was not retained for offline display')
                    require('weread.ui.selection_thought').cancel(host);host.checked_message=nil
                    assert(host:showMyCloudBookmarks('42'),'could not open direct cloud bookmarks')
                    local notes=assert(host._my_marks_owner);local target
                    for _,item in ipairs(notes.menu.item_table) do if item.my_note_id=='synthetic-direct-mark' then target=item end end
                    assert(target,'new direct bookmark missing from list');target.callback()
                    UI:forceRePaint();local popup=assert(notes.menu._shelf_popup)
                    assert(popup.button_table:getButtonById('delete_bookmark')):onTapSelectButton()
                    wait(function() return not notes.mark_editor or notes.mark_editor.service.preview end)
                    assert(notes.mark_editor and notes.mark_editor.service.preview,'direct bookmark delete preflight failed')
                    UI:forceRePaint();popup=assert(notes.menu._shelf_popup)
                    assert(popup.button_table:getButtonById('confirm_highlight_change')):onTapSelectButton()
                    wait(function() return not notes.mark_editor end)
                    assert(host.checked_message==tr('Cloud bookmark change verified.'),'direct bookmark deletion not verified')
                    require('weread.ui.my_cloud_marks').cancel(host)
                end
                if thought and changed then
                    local drafts=require('weread.lib.thought_edit_store'):new(host.library_db,host.client):drafts()
                    assert(drafts and #drafts==1,'changed source did not retain the local draft')
                end
                if pending then
                    local journal=thought and require('weread.lib.thought_edit_store'):new(host.library_db,host.client)
                        or require('weread.lib.mark_edit_service').new_journal(host.library_db,host.client)
                    assert(journal:read().phase=='pending','uncertain annotation did not retain its pending record')
                    host.checked_message=nil;action()
                    if thought then
                        wait(function() return owner.editor and owner.editor.input or host.checked_message end)
                        assert(owner.editor and owner.editor.input);owner.editor.input:setInputText('Synthetic private thought')
                        tap('submit_thought');wait(function() return not owner.editor end)
                    else wait(function() return not owner.mark_editor end) end
                    assert(host.checked_message and journal:read().phase=='pending','pending annotation allowed a second attempt')
                end
            end
        end
    end
    if input.unindexed and input.mode=='selection_direct_thought_offline_draft' then
        require('weread.ui.selection_thought').cancel(host)
        local overlay=local_overlay()
        assert(#overlay.records==1 and overlay.records[1].draft.thought,'saving did not place the draft on its original text')
    end
    if input.mode=='selection_direct_thought_offline_submit' then
        assert(#local_overlay().records==0,'confirmed thought left its local mark in the reader')
    end
    print('WEREAD_POSITION_READER='..json.encode{ok=true,mode=input.mode,
        range=owner.reference and owner.reference.range or '',quote=owner.reference and owner.reference.markText or ''})
    return
end
open_menu()
if input.mode=='upload_initial_recorded' or input.mode=='upload_initial_tts' then
    wait(function() return host.checked_message~=nil end)
    assert(host.checked_message==require('weread.lib.plugin_util').tr('The cloud position could not be safely checked. Your current page is kept.'),
        'unverified audio or recorded time was accepted')
    print('WEREAD_POSITION_READER='..json.encode{ok=true,mode=input.mode})
    return
end
if input.mode:find('^upload') or input.mode:find('^interval') then
    wait(function() return host.checked_message~=nil or host._native_direct_position and host._native_direct_position.confirm end)
    assert(not host.checked_message and host._native_direct_position and host._native_direct_position.confirm,
        (host.checked_message or 'upload confirmation missing')..' ('..tostring(point_error)..')')
    local confirm=host._native_direct_position.confirm
    if input.mode:find('^upload_initial') then
        assert(confirm.text==require('weread.lib.plugin_util').tr('WeRead has no cloud position for this book. Set this page as its first position? Existing reading time will be kept.'),
            'first-position confirmation was not explicit')
    end
    if input.mode=='upload_cancel' then
        confirm.cancel_callback();assert(not host._native_direct_position)
    else
        confirm.ok_callback();wait(function() return host.checked_message~=nil end)
        local tr=require('weread.lib.plugin_util').tr
        local expected=input.mode=='upload_changed' and 'The cloud position changed during the check. Your current page is kept.'
            or (input.mode=='upload_lost_ack' or input.mode=='upload_missing_after'
                or input.mode=='upload_initial_noack' or input.mode=='upload_initial_changed')
                and 'The sync result could not be confirmed. Choose sync again to review it.'
            or 'Cloud reading position synced and checked.'
        assert(host.checked_message==tr(expected),'unexpected upload result')
        if input.mode:find('^interval') then
            local timer=assert(host._native_direct_interval,'manual sync did not establish interval baseline')
            local now=os.time();timer.now=function() return now end
            assert(reader.rolling and reader.document:getPageCount()>3)
            reader.rolling:onGotoPage(2);UI:forceRePaint()
            wait(function() return timer.task~=nil end)
            if input.mode:find('^interval_close') then
                local service=require('weread.lib.native_position_service');local original_start=service.start;local finished=false
                local close=require('weread.lib.native_direct_close');local original_freeze=close.freeze;local frozen=false
                close.freeze=function(...) local value=original_freeze(...);frozen=value~=nil;return value end
                service.start=function(self,metadata,guard,callback)
                    return original_start(self,metadata,guard,function(result,receipt)
                        callback(result,receipt);finished=true
                    end)
                end
                local document,closed=reader.document,false
                for _,name in ipairs({'getCurrentPage','getCurrentPos','getXPointer','getPageXPointer','getNormalizedXPointer',
                    'getDocumentFileContent','getNextVisibleChar','getPrevVisibleChar','getTextFromXPointers'}) do
                    local original=document[name]
                    if original then document[name]=function(self,...)
                        assert(not closed,'closed document accessed during background sync: '..name)
                        return original(self,...)
                    end end
                end
                if input.mode=='interval_close_offline' then host.isNetworkConnected=function() return false end end
                reader:onClose(false);closed=true
                close.freeze=original_freeze
                assert(frozen==(input.mode~='interval_close_offline'),'close did not capture the expected viewport')
                if input.mode=='interval_close_reopen' then
                    Reader:showReader(input.path);wait(function() return Reader.instance and Reader.instance~=reader end)
                    for _i=1,30 do UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01) end
                    assert(not finished and not host.transient_message,'reopening allowed the old close upload')
                elseif input.mode=='interval_close_offline' then
                    for _i=1,30 do UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01) end
                    assert(not finished and not host.transient_message,'offline close started a sync')
                elseif input.mode=='interval_close_conflict' then
                    wait(function() return host.transient_message~=nil end);assert(not finished)
                elseif input.mode=='interval_close_noack' then
                    wait(function() return finished end);assert(host.transient_message,'unknown close result not reported')
                else
                    wait(function() return finished or host.transient_message end)
                    assert(finished and not host.transient_message,'closed chapter sync failed')
                end
                service.start=original_start
            else
              if input.mode=='interval_offline' then host.isNetworkConnected=function() return false end end
              now=timer.due;local fire=timer.task;UI:unschedule(fire);fire()
              if input.mode=='interval_move' then
                wait(function() return native_worker.job~=nil end)
                reader.rolling:onGotoPage(3);UI:forceRePaint()
                wait(function() return not host._native_direct_position and timer.task~=nil end)
                assert(host._native_direct_interval==timer,'page change lost the verified baseline')
              elseif input.mode=='interval' then
                wait(function() return not timer.attempt end)
                assert(host._native_direct_interval==timer and not timer.dirty and not host.transient_message,
                    'automatic upload did not confirm the new baseline')
              else
                wait(function() return not host._native_direct_interval end)
                if input.mode~='interval_offline' then assert(host.transient_message,'paused timer did not report the result') end
                reader.rolling:onGotoPage(3);UI:forceRePaint()
                assert(not host._native_direct_interval,'paused timer restarted without a manual check')
              end
            end
        end
        if input.mode=='interval_noack' or input.mode=='interval_close_noack' then
            local service=require('weread.lib.native_position_service'):new{
                settings=host.settings,client=host.client,library=host.library_db,scheduler=UI}
            assert(assert(service:pending()).phase=='pending','automatic sync lost a request with an unknown result')
        end
        if input.mode=='upload_lost_ack' or input.mode=='upload_missing_after' then
            host.checked_message=nil;open_menu()
            wait(function() return host._native_direct_position and host._native_direct_position.confirm end)
            local review=host._native_direct_position
            review.confirm.ok_callback()
            wait(function() return host.checked_message~=nil or host._native_direct_position and host._native_direct_position.confirm end)
            if input.plain_text and input.mode=='upload_missing_after' then
                assert(host.checked_message==tr('Could not check the previous position sync.')
                    and not host._native_direct_position,'review accepted a TXT response without its literal summary')
                assert(assert(review.service:pending()).phase=='acknowledged','incomplete TXT reply lost the acknowledged request')
            else
                assert(not host.checked_message and host._native_direct_position.confirm,'review failed')
                host._native_direct_position.confirm.ok_callback()
                wait(function() return host.checked_message~=nil end)
                assert(host.checked_message==tr('Previous result archived. Choose sync again to check the current page.'))
            end
        end
    end
elseif input.mode=='move' or input.mode=='cloud_move' then
    wait(function() return native_worker.job~=nil end)
    assert(reader.rolling and reader.document:getPageCount()>2);reader.rolling:onGotoPage(2);UI:forceRePaint()
    wait(function() return native_worker.job==nil end)
    assert(not host.checked_message and not host._native_direct_position,'changed page accepted a stale result')
elseif input.mode=='cloud' or input.mode=='cloud_cancel' or input.mode=='cloud_after' then
    wait(function() return host.checked_message~=nil or host._native_direct_position and host._native_direct_position.confirm end)
    assert(not host.checked_message and host._native_direct_position and host._native_direct_position.confirm)
    local before=reader.document:getCurrentPage();local confirm=host._native_direct_position.confirm
    if input.mode=='cloud_cancel' then
        confirm.cancel_callback();assert(not host._native_direct_position and reader.document:getCurrentPage()==before)
    elseif input.mode=='cloud_after' then
        confirm.ok_callback();wait(function() return host.checked_message~=nil end)
        assert(host.checked_message==require('weread.lib.plugin_util').tr('The cloud position changed during the check. Your current page is kept.'))
        assert(reader.document:getCurrentPage()==before and not host._native_direct_position)
    else
        confirm.ok_callback();wait(function() return host.checked_message~=nil end)
        assert(host.checked_message==require('weread.lib.plugin_util').tr('Opened the cloud reading position in this chapter.'))
        assert(reader.document:getCurrentPage()~=before and not host._native_direct_position)
    end
elseif input.mode=='cloud_other' or input.mode:find('^cross_') then
    wait(function() return host.checked_message~=nil or host._native_direct_position and host._native_direct_position.confirm end)
    assert(not host.checked_message and host._native_direct_position and host._native_direct_position.confirm)
    local confirm=host._native_direct_position.confirm
    if input.mode=='cloud_other' then
        confirm.cancel_callback();assert(not host._native_direct_position and Reader.instance==reader)
    elseif input.mode:find('^cross_dispatch_') then
        local doc=reader.document
        local page,anchor=doc:getCurrentPage(),doc:getXPointer()
        local ctx=assert(host._native_direct_position)
        local pending=require('weread.lib.native_direct_pending')
        local function active() return host.settings:auth_scope_matches(scope) end
        local entry=assert(ctx.entry)
        assert(pending.save(host.library_db,host.settings,scope,entry,anchor,active,
            pending.read(host.library_db,host.settings,scope,entry,active)))
        local path=assert(input.second)
        local changed_path=input.mode=='cross_dispatch_source' and doc.file
            or input.mode=='cross_dispatch_receipt' and path:gsub('[^/]+$','receipt.txt')
            or path
        local saved_path=changed_path..'.retained'
        local original_close=host.closeWeReadUI
        local changed=false
        host.closeWeReadUI=function(self,...)
            original_close(self,...)
            if changed then return end
            local f=assert(io.open(changed_path,'rb'))
            local bytes=assert(f:read('*a'));assert(f:close())
            assert(os.rename(changed_path,saved_path))
            f=assert(io.open(changed_path,'wb'));assert(f:write(bytes));assert(f:close())
            changed=true
        end
        confirm.ok_callback()
        wait(function() return host.checked_message~=nil or Reader.instance~=reader end)
        host.closeWeReadUI=original_close
        assert(changed and Reader.instance==reader and not destination_host and reader.document==doc,
            'late replacement reached the native reader')
        assert(doc:getCurrentPage()==page and doc:getXPointer()==anchor and not host._native_direct_position,
            'refusing a late replacement changed the previous reading page')
        assert(assert(pending.read(host.library_db,host.settings,scope,entry,active)).xpointer==anchor,
            'refusing a late replacement discarded the pending reading position')
        assert(os.rename(saved_path,changed_path))
    else
        confirm.ok_callback()
        if input.mode=='cross_changed' or input.mode=='cross_denied' or input.mode=='cross_unlocatable' then
            wait(function() return host.checked_message~=nil end)
            local expected=input.mode=='cross_changed' and 'The cloud position changed during the check. Your current page is kept.'
                or input.mode=='cross_denied' and 'The cloud chapter is not available to this account.'
                or 'The cloud position could not be located in the target chapter. Your current page is kept.'
            assert(host.checked_message==require('weread.lib.plugin_util').tr(expected) and Reader.instance==reader)
        elseif input.mode=='cross_after_switch' then
            wait(function() return destination_host and destination_host.checked_message~=nil end)
            assert(Reader.instance~=reader and Reader.instance.weread==destination_host
                and destination_host.checked_message==require('weread.lib.plugin_util').tr('The cloud position changed during the check. Your current page is kept.'))
            assert(Reader.instance.document:getCurrentPage()<=2)
        else
            wait(function() return destination_host and destination_host.checked_message~=nil end)
            assert(Reader.instance~=reader and Reader.instance.weread==destination_host
                and destination_host.checked_message==require('weread.lib.plugin_util').tr('Opened the cloud reading position in this chapter.'))
            assert(Reader.instance.document.file~=input.path and Reader.instance.document:getCurrentPage()>2)
            local matches=assert(Reader.instance.document:findAllText('Target paragraph 0100',false,0,3,false,0))
            assert(#matches==1 and matches[1].start and Reader.instance.document:isXPointerInCurrentPage(matches[1].start),
                'the independently identified cloud target is not on the opened page')
            if input.mode=='cross_cached' or input.mode=='cross_cached_no_catalog' then
                assert(Reader.instance.document.file==input.second,'cloud navigation did not use the verified download')
            end
        end
    end
else
    wait(function() return host.checked_message~=nil end)
    local tr=require('weread.lib.plugin_util').tr
    if input.mode=='mismatch' then
        assert(host.checked_message==tr('The chapter source changed, so the reading position could not be checked.') and not point)
    elseif input.mode=='cloud_changed' then
        assert(host.checked_message==tr('The cloud position changed during the check. Your current page is kept.') and not point)
    elseif input.mode=='cloud_empty' then
        assert(host.checked_message==tr('There is no cloud reading position yet. Your current page is kept.'))
    elseif input.mode=='preview_changed' or input.mode=='preview_web_changed' then
        assert(host.checked_message==tr('The cloud position changed during the check. Your current page is kept.') and not point)
    else
        assert(host.checked_message==tr('The local reading position was checked against the chapter source.'),tostring(point_error))
        local basis=input.plain_text and 'raw_txt_utf16' or 'filtered_xhtml_utf16'
        assert(point and point.upload_verified==false and point.source_current and point.basis==basis)
    end
end
print('WEREAD_POSITION_READER='..json.encode{ok=true,mode=input.mode,text=captured and captured.text or '',
    point_offset=captured and captured.offset or 0,offset=point and point.chapter_offset or -1})
