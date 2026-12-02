-- Synthetic source selection -> native confirmation -> cloud list deletion.
-- Real widgets/workers/SQLite/loopback HTTP; no public network or account data.
return function(reader,plugin,pump,shot,clean_popups,open,row,tap,request,same)
    local Selection=require('weread.ui.selection_thought');local Service=require('weread.lib.mark_edit_service')
    local Contract=require('weread.lib.mark_edit_contract')
    local Journal=Service.new_journal(plugin.library_db,plugin.client);local Json=require('json');local UI=require('ui/uimanager')
    local Drafts=Service.new_journal(plugin.library_db,plugin.client,{highlights=true})
    local tr=require('weread.lib.plugin_util').tr
    local Text=assert(loadfile('/source/spec/koreader/thought_text_smoke.lua'))()
    local before=request('/__state');local original=before.selection_marks;local thoughts=before.selection_thoughts
    local origin=reader.document:getXPointer();local annotations=Json.decode(Json.encode(reader.annotation.annotations))
    local function bytes() local f=assert(io.open(reader.document.file,'rb'));local b=f:read('*a');f:close();return b end
    local original_file=bytes()
    local link=plugin.isNetworkLinkAvailable;local owner
    local transport=plugin.client.request;local parent=tonumber(require('ffi').C.getpid())
    local hold_create
    local function delayed_receipt(...)
        require('socket').sleep(15)
        return ...
    end
    function plugin.client:request(options)
        local op=({['https://i.weread.qq.com/book/addBookmark']='create',['https://i.weread.qq.com/book/removeBookmark']='delete',['https://i.weread.qq.com/book/updateBookmark']='style'})[options.url]
        if op then
            assert(tonumber(require('ffi').C.getpid())~=parent,'highlight write blocked native UI')
            local intent=assert(Journal:read());local body=Json.decode(options.body)
            local expected=op=='style' and Contract.updates_appearance(intent.metadata.operation) or intent.metadata.operation==op
            assert(intent.phase=='pending' and expected and intent.metadata.request_hash==Contract.body_hash(body))
            assert(options.sensitive and options.skip_cookie and options.persist_response_cookies==false and not options.headers.Cookie)
        end
        if op=='create' and hold_create then return delayed_receipt(transport(self,options)) end
        return transport(self,options)
    end
    local function wait_preview()
        pump(function() return not owner.mark_editor or owner.mark_editor.service.preview end)
        assert(owner.mark_editor and owner.mark_editor.service.preview,'highlight preview failed')
    end
    local function notice()
        pump(function() return not owner.mark_editor end)
        local top=UI:getTopmostVisibleWidget();if top~=owner.menu then UI:close(top) end
    end
    local extra=dofile('/source/spec/koreader/default_highlight_style_smoke.lua')(reader,plugin,pump,shot,clean_popups,open,row,tap,request,same)
    owner=open(true)
    request('/__control',{match='/web/book/chapter/e_0',status=503,times=1})
    row(owner,'Save highlight')
    pump(function()
        local editor=owner.mark_editor
        return not editor or editor.service.preview or (editor.dialog and editor.dialog.ok_text)
    end)
    local canceled=owner.mark_editor and owner.mark_editor.dialog
    assert(canceled and canceled.ok_text==tr('Save highlight locally'),'source outage did not offer a local highlight')
    UI:close(canceled);canceled.ok_callback()
    assert(not owner.mark_editor and #Drafts:drafts()==0 and request('/__state').highlight_posts==extra)
    request('/__control',{match='',times=0})
    row(owner,'Save highlight');wait_preview()
    local stale=assert(owner.mark_editor.dialog.button_table:getButtonById('confirm_highlight_change'))
    plugin.isNetworkLinkAvailable=function() return false end
    plugin:onNetworkDisconnected()
    local offline=owner.mark_editor and owner.mark_editor.dialog
    stale:onTapSelectButton()
    assert(offline and offline.ok_text==tr('Save highlight locally') and #Drafts:drafts()==0
        and Journal:read().phase=='idle' and not plugin._cloud_note_requests)
    plugin.settings:set('cloud_highlight_style',2);plugin.settings:set('cloud_highlight_color',4)
    offline.ok_callback()
    local stored=assert(Drafts:drafts()[1])
    local saved_draft=require('weread.lib.mark_draft').decode(plugin.client,stored,owner.id,'create')
    assert(saved_draft and saved_draft.style==1 and saved_draft.color==0 and saved_draft.reference.range==owner.reference.range,
        'the draft lost the quoted range or the chosen appearance')
    plugin.settings:set('cloud_highlight_style',1);plugin.settings:set('cloud_highlight_color',0)
    row(owner,'Save highlight locally')
    assert(not owner.mark_editor and #Drafts:drafts()==1 and request('/__state').highlight_posts==extra)
    Selection.cancel(plugin);clean_popups(reader)
    local drafts=assert(plugin._personal_marks).local_marks
    pump(function() return drafts.complete and #drafts.overlay.records==1 end)
    reader.rolling:onGotoXPointer(drafts.overlay.records[1].pos0);UI:forceRePaint()
    assert(#drafts.overlay.visible>0 and drafts.overlay.records[1].style==1,'draft was not painted in its saved style')
    shot('personal-highlight-local-draft')
    reader.rolling:onGotoXPointer(origin);UI:forceRePaint()
    owner=open(true);row(owner,'Local highlight drafts')
    pump(function() local popup=owner.menu._shelf_popup;return popup and popup.item_table end)
    assert(#owner.menu._shelf_popup.item_table==1);owner.menu._shelf_popup.item_table[1].callback()
    local function set_draft_appearance(field,value)
        tap(owner,'draft_highlight_'..field)
        UI:forceRePaint()
        assert(owner.menu._shelf_popup.buttontable:getButtonById('draft_highlight_'..field..'_'..value)):onTapSelectButton()
    end
    set_draft_appearance('style',2);set_draft_appearance('color',4)
    assert(request('/__state').highlight_posts==extra)
    plugin.isNetworkLinkAvailable=link
    tap(owner,'submit_highlight_draft');wait_preview()
    local draft=assert(Drafts:drafts())[1]
    local change=owner.mark_editor.service.preview_job
    assert(change.input.style==2 and change.input.color==4 and change.input.draft.token==draft.token)
    local intent=assert(Journal:begin(change.metadata,plugin.settings:get_auth_scope(),Journal:read().revision,draft))
    local function check_locked()
        assert(not require('weread.lib.mark_draft').update_appearance(Drafts,plugin.client,draft,0,1))
        assert(Drafts:draft(draft.draft_key).token==draft.token)
    end
    check_locked();assert(Journal:claim(intent));check_locked()
    assert(Journal:finish(intent,'pending',true))
    require('weread.ui.mark_editor').cancel(plugin,owner)
    row(owner,'Local highlight drafts')
    pump(function() local popup=owner.menu._shelf_popup;return popup and popup.item_table end)
    owner.menu._shelf_popup.item_table[1].callback()
    tap(owner,'submit_highlight_draft');wait_preview()
    assert(Text.emoji(owner.mark_editor.dialog.box_widget,{['😀']=true,['🙂']=true})>=2)
    shot('highlight-native-confirmation')
    plugin.isNetworkLinkAvailable=function() return false end
    tap(owner,'confirm_highlight_change')
    assert(owner.mark_editor.service.preview and Journal:read().phase=='idle' and request('/__state').highlight_posts==extra)
    UI:close(UI:getTopmostVisibleWidget());plugin.isNetworkLinkAvailable=link
    hold_create=true
    tap(owner,'confirm_highlight_change')
    local in_flight=assert(owner.mark_editor.service.worker.job).pid
    pump(function() return request('/__state').highlight_posts==extra+1 end)
    plugin.isNetworkLinkAvailable=function() return false end
    plugin:onNetworkDisconnected()
    assert(plugin._selection_thought_owner==owner and not owner.mark_editor and not plugin._cloud_note_requests)
    assert(Journal:read().phase=='pending' and Drafts:draft(draft.draft_key).token==draft.token)
    pump(function() return require('ffi/util').isSubProcessDone(in_flight) end)
    hold_create=false
    UI:close(UI:getTopmostVisibleWidget());plugin.isNetworkLinkAvailable=link
    row(owner,'Check last cloud mark change');wait_preview()
    assert(owner.mark_editor.service.preview.confirmed)
    tap(owner,'resolve_highlight_change');notice()
    local state=request('/__state');local created,created_row
    for key,value in pairs(state.selection_marks) do if not original[key] then
        assert(not created and value.markText==owner.reference.markText and value.range==owner.reference.range);created=key;created_row=value
    end end
    assert(created and state.highlight_posts==extra+1 and Journal:read().phase=='idle' and #Drafts:drafts()==0)
    assert(created_row.style==2 and created_row.colorStyle==4,'submitted highlight lost the saved draft appearance')
    Selection.cancel(plugin);clean_popups(reader)
    local display=require('weread.ui.personal_marks')
    pump(function() return plugin._personal_marks and plugin._personal_marks.complete and drafts.complete end)
    assert(#drafts.overlay.records==0,'confirmed cloud highlight left a second draft layer')
    local shown=false
    for _i,item in ipairs(plugin._personal_marks.records) do if item.bookmarkId==created then shown=true end end
    assert(shown,'confirmed cloud mark not projected into reader')
    UI:forceRePaint();assert(#plugin._personal_marks.overlay.visible>0,'personal underline has no native screen boxes')
    shot('personal-highlight-saved')
    plugin:toggleAnnotationVisibility();UI:forceRePaint();assert(not plugin._personal_marks.overlay.enabled and #plugin._personal_marks.overlay.visible==0)
    plugin:toggleAnnotationVisibility();pump(function() return plugin._personal_marks.complete end);UI:forceRePaint()
    assert(plugin._personal_marks.overlay.enabled and #plugin._personal_marks.overlay.visible>0)
    local font_size=reader.font.configurable.font_size
    reader.font:onSetFontSize(font_size+2);clean_popups(reader);UI:forceRePaint()
    -- A preceding source-point navigation can leave this quote near the page
    -- bottom. Reflow may move it to the next page; locate the saved native
    -- span before checking its boxes rather than assuming pagination is fixed.
    for _i,item in ipairs(plugin._personal_marks.records) do
        if item.bookmarkId==created then reader.rolling:onGotoXPointer(item.pos0) end
    end
    UI:forceRePaint()
    assert(#plugin._personal_marks.overlay.visible>0,'font reflow lost personal underline')
    reader.font:onSetFontSize(font_size);clean_popups(reader);reader.rolling:onGotoXPointer(origin);UI:forceRePaint()
    local own_box=plugin._personal_marks.overlay.visible[1].rect
    assert(plugin:_onXPointerOverlayTap{pos={x=own_box.x+own_box.w/2,y=own_box.y+own_box.h/2}},'personal underline tap was not routed')
    pump(function() return not plugin._my_marks_loading_source end)
    owner=assert(plugin._my_marks_owner);assert(owner.menu._shelf_popup,'personal underline did not open its own quote')
    require('weread.ui.shelf_popup').close(owner.menu)
    local function select(id)
        for _i,item in ipairs(owner.menu.item_table) do if item.my_note_id==id then item.callback();return end end
        error('missing native highlight row')
    end
    local function open_saved_marks()
        assert(plugin:showMyCloudMarks(plugin:detectWeReadBook()))
        pump(function() return not plugin._my_marks_loading_source end)
        return assert(plugin._my_marks_owner)
    end
    owner=plugin._my_marks_owner or open_saved_marks()
    pump(function() return owner.value~=nil end)
    -- Deleting a mark linked to an original thought is blocked before POST.
    select('synthetic-existing-highlight');tap(owner,'delete_highlight');notice()
    assert(request('/__state').highlight_posts==extra+1 and Journal:read().phase=='idle')
    for _i,style in ipairs({0,2}) do
        select(created);tap(owner,'change_highlight_style')
        local chooser=assert(owner.menu._shelf_popup);UI:forceRePaint()
        assert(chooser.buttontable:getButtonById('highlight_style_'..style)):onTapSelectButton()
        wait_preview();shot('highlight-style-confirmation-'..style)
        if style==0 then request('/__control',{selection_thought_mode='empty'}) end
        tap(owner,'confirm_highlight_change');notice();request('/__control',{selection_thought_mode='plain'})
        local changed=request('/__state');local saved=assert(changed.selection_marks[created])
        assert(saved.style==style and saved.colorStyle==created_row.colorStyle and saved.range==created_row.range and saved.markText==created_row.markText)
        assert(changed.highlight_posts==extra+1+_i and Journal:read().phase=='idle')
        plugin:cancelMyCloudMarks();clean_popups(reader)
        pump(function() return plugin._personal_marks and plugin._personal_marks.complete end);UI:forceRePaint()
        local active=false
        for _j,record in ipairs(plugin._personal_marks.records) do if record.bookmarkId==created then active=record.style==style end end
        assert(active and #plugin._personal_marks.overlay.visible>0,'confirmed style did not update native reader')
        shot('personal-highlight-style-'..style)
        owner=open_saved_marks()
    end
    extra=extra+dofile('/source/spec/koreader/mark_color_smoke.lua')(reader,plugin,pump,shot,clean_popups,tap,request,same,created)
    owner=open_saved_marks()
    request('/__control',{match='/book/bookmarklist',status=503,times=1})
    select(created);tap(owner,'delete_highlight')
    pump(function() return not owner.mark_editor or owner.mark_editor.service.preview or (owner.mark_editor.dialog and owner.mark_editor.dialog.ok_text) end)
    local queued=assert(owner.mark_editor and owner.mark_editor.dialog)
    assert(queued.ok_text==tr('Save deletion request'),'service outage did not offer a local deletion request')
    queued.ok_callback();notice()
    request('/__control',{match='',times=0})
    local deletion=assert(Drafts:drafts())
    assert(#deletion==1 and deletion[1].operation=='delete' and deletion[1].reference_id==created
        and Journal:read().phase=='idle' and request('/__state').highlight_posts==extra+3)
    row(owner,'Local highlight drafts')
    pump(function() return owner.mark_editor and owner.mark_editor.dialog and owner.mark_editor.dialog.item_table end)
    local drafts_list=owner.mark_editor.dialog.item_table
    assert(#drafts_list==1 and drafts_list[1].text:find(tr('Highlight deletion request'),1,true))
    drafts_list[1].callback()
    tap(owner,'submit_mark_deletion');wait_preview()
    require('weread.ui.shelf_popup').close(owner.menu)
    assert(Drafts:draft(deletion[1].draft_key).token==deletion[1].token and request('/__state').highlight_posts==extra+3)
    select(created);tap(owner,'delete_highlight');wait_preview();shot('highlight-native-delete')
    assert(owner.mark_editor.service.preview_job.input.draft.token==deletion[1].token)
    request('/__control',{selection_thought_mode='empty'});tap(owner,'confirm_highlight_change');notice()
    state=request('/__state');assert(state.highlight_posts==extra+4 and same(state.selection_marks,original) and Journal:read().phase=='idle')
    assert(#assert(Drafts:drafts())==0,'confirmed highlight deletion left the request')
    plugin:cancelMyCloudMarks();clean_popups(reader);request('/__control',{selection_thought_mode='plain'})
    pump(function() return plugin._personal_marks and plugin._personal_marks.complete end);UI:forceRePaint()
    for _i,item in ipairs(plugin._personal_marks.records) do assert(item.bookmarkId~=created,'deleted cloud mark remains in personal layer') end
    assert(#plugin._personal_marks.overlay.visible==0);shot('personal-highlight-deleted')
    owner=open(true);row(owner,'Save highlight');wait_preview()
    request('/__control',{selection_source_revision=2});tap(owner,'confirm_highlight_change');notice()
    assert(request('/__state').highlight_posts==extra+4 and Journal:read().phase=='idle','changed source sent a highlight')
    request('/__control',{selection_source_revision=1});Selection.cancel(plugin);clean_popups(reader)
    owner=open(true);row(owner,'Save highlight');wait_preview()
    local service=owner.mark_editor.service;local preview=service.preview
    Selection.cancel(plugin);clean_popups(reader)
    assert(not service:commit(preview,function() error('stale commit escaped') end) and request('/__state').highlight_posts==extra+4)
    owner=open(true);row(owner,'Save highlight');wait_preview()
    request('/__control',{selection_thought_mode='no_change'});hold_create=true;tap(owner,'confirm_highlight_change')
    local direct_pid=assert(owner.mark_editor.service.worker.job).pid
    pump(function() return request('/__state').highlight_posts==extra+5 end)
    plugin.isNetworkLinkAvailable=function() return false end
    plugin:onNetworkDisconnected()
    assert(not owner.mark_editor and not plugin._cloud_note_requests and #Drafts:drafts()==0
        and Journal:read().phase=='pending','disconnect after dispatch offered a duplicate local highlight')
    pump(function() return require('ffi/util').isSubProcessDone(direct_pid) end)
    hold_create=false
    notice();plugin.isNetworkLinkAvailable=link;plugin:onNetworkConnected()
    row(owner,'Save highlight');assert(not owner.mark_editor and request('/__state').highlight_posts==extra+5,'unknown result resent')
    notice();row(owner,'Check last cloud mark change');wait_preview()
    assert(not owner.mark_editor.service.preview.confirmed);tap(owner,'resolve_highlight_change');notice()
    assert(request('/__state').highlight_posts==extra+5 and Journal:read().phase=='idle','GET recovery dispatched')
    -- A failed style receipt must persist without replay in a fresh process.
    -- The synthetic server leaves the original linked mark entirely unchanged.
    Selection.cancel(plugin);clean_popups(reader)
    owner=open_saved_marks()
    select('synthetic-existing-highlight');tap(owner,'change_highlight_style')
    owner.menu._shelf_popup.buttontable:getButtonById('highlight_style_0'):onTapSelectButton()
    wait_preview();request('/__control',{selection_thought_mode='no_change'});tap(owner,'confirm_highlight_change');notice()
    assert(request('/__state').highlight_posts==extra+6 and Journal:read().phase=='pending' and Journal:read().metadata.operation=='style')
    plugin:cancelMyCloudMarks();clean_popups(reader);request('/__control',{selection_thought_mode='plain'})
    state=request('/__state');assert(same(state.selection_marks,original) and same(state.selection_thoughts,thoughts))
    assert(reader.document:getXPointer()==origin and same(reader.annotation.annotations,annotations))
    assert(bytes()==original_file,'cloud display rewrote the downloaded document')
    pump(function() return plugin._personal_marks and plugin._personal_marks.complete end)
    assert(display.available(plugin)==false,'unsupported synthetic saved mark was displayed')
    plugin.settings:set('cloud_highlight_style',2);plugin.settings:flush()
    plugin.settings:set('cloud_highlight_color',3);plugin.settings:flush()
    -- Seed only the isolated local cache for a fresh offline display test.
    -- This record is never sent to the mock cloud or a real account.
    local cache=require('weread.lib.my_cloud_marks_store'):new(plugin.library_db,plugin.client)
    local cached=assert(cache:read(plugin:detectWeReadBook()))
    created_row.bookmarkId='synthetic-display-offline';created_row.style=2;created_row.colorStyle=5;cached.updated[#cached.updated+1]=created_row
    cached.updated[#cached.updated+1]=assert(plugin._bookmark_offline_fixture)
    assert(cache:write(cached));display.changed(plugin,cached)
    pump(function() return plugin._personal_marks and plugin._personal_marks.complete end)
    assert(#plugin._personal_marks.records==1,'offline cache fixture did not project')
    plugin.isNetworkLinkAvailable=function() return false end
    owner=open_saved_marks();select('synthetic-display-offline');tap(owner,'delete_highlight')
    local local_request=assert(owner.mark_editor and owner.mark_editor.dialog)
    assert(local_request.ok_text==tr('Save deletion request'))
    local_request.ok_callback();notice()
    assert(#assert(Drafts:drafts())==1 and Journal:read().metadata.operation=='style')
    for _i,choice in ipairs({{field='style',value=0},{field='color',value=3}}) do
        select('synthetic-display-offline');tap(owner,'change_highlight_'..choice.field)
        owner.menu._shelf_popup.buttontable:getButtonById('highlight_'..choice.field..'_'..choice.value):onTapSelectButton()
        local saving=assert(owner.mark_editor and owner.mark_editor.dialog)
        assert(saving.ok_text==tr('Save highlight appearance locally'))
        saving.ok_callback();notice()
    end
    assert(#assert(Drafts:drafts())==2 and Journal:read().metadata.operation=='style'
        and request('/__state').highlight_posts==extra+6)
    plugin:cancelMyCloudMarks();clean_popups(reader)
    plugin.isNetworkLinkAvailable=link
    plugin.client.request=transport
    local file=assert(io.open(os.getenv('WEREAD_EVIDENCE')..'/highlight-edit-result.json','wb'))
    file:write(Json.encode{result='PASS',synthetic_only=true,native_selection=true,native_list_delete=true,
        background_workers=true,durable_intent_before_post=true,offline_no_write=true,source_change_refuses_post=true,
        linked_thought_delete_refused=true,lost_receipt_independent_readback=true,pending_no_resend=true,
        readonly_recovery=true,cancel_refuses_commit=true,original_records_restored=true,reader_position_and_notes_preserved=true,
        personal_overlay_saved_and_deleted=true,personal_overlay_toggle_and_tap=true,downloaded_file_unchanged=true,
        personal_overlay_font_reflow=true,synthetic_offline_cache_seeded=true,
        native_styles_changed=true,style_color_and_quote_preserved=true,style_lost_receipt_confirmed=true,style_unknown_pending=true,
        mock_data_posts=6+extra,default_style_direct_create=true,default_style_snapshot_frozen=true,offline_default_saved=true,
        offline_draft_appearance=true,draft_appearance_locked_during_intent=true,
        interrupted_preview_preserves_range_and_appearance=true,service_outage_deletion_draft_saved=true,
        disconnected_after_send_readonly_recovery=true,real_account_data_posts=0});file:close()
end
