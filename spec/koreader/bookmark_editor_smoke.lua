-- Synthetic native current-page bookmark, list navigation and deletion.
return function(reader,plugin,pump,shot,clean_popups,row,tap,request,same)
    local UI=require('ui/uimanager');local Selection=require('weread.ui.selection_thought');local Json=require('json')
    local tr=require('weread.lib.plugin_util').tr
    local C=require('weread.lib.mark_edit_contract');local Journal=require('weread.lib.mark_edit_service').new_journal(plugin.library_db,plugin.client)
    local before=request('/__state');local origin=reader.document:getXPointer();local notes=Json.decode(Json.encode(reader.annotation.annotations))
    local file=assert(io.open(reader.document.file,'rb'));local original_bytes=file:read('*a');file:close()
    local owner,saved_range;local parent=tonumber(require('ffi').C.getpid());local transport=plugin.client.request
    function plugin.client:request(options)
        if options.url=='https://i.weread.qq.com/book/addBookmark' or options.url=='https://i.weread.qq.com/book/removeBookmark' then
            assert(tonumber(require('ffi').C.getpid())~=parent,'bookmark POST blocked native UI')
            local intent=assert(Journal:read());local body=Json.decode(options.body)
            assert(intent.phase=='pending' and intent.metadata.request_hash==C.body_hash(body))
            assert(intent.metadata.operation==(options.url:find('addBookmark',1,true) and 'bookmark_create' or 'bookmark_delete'))
            if intent.metadata.operation=='bookmark_create' then
                assert(body.type==0 and body.style==0 and not body.colorStyle and not body.chapterIdx and body.range==saved_range)
            end
            assert(not options.headers.Cookie and options.sensitive and options.skip_cookie and not options.persist_response_cookies)
        end
        return transport(self,options)
    end
    local function open()
        assert(Selection.open_bookmark(plugin));owner=assert(plugin._selection_thought_owner)
        pump(function() return owner.reference or owner.error end)
        assert(owner.reference and owner.reference.bookmark and owner.reference.type==0 and owner.reference.range:match('^%d+$'),tostring(owner.error))
        return owner
    end
    local function wait_preview()
        pump(function() return not owner.mark_editor or owner.mark_editor.service.preview end)
        assert(owner.mark_editor and owner.mark_editor.service.preview,'bookmark preview failed')
    end
    local function notice()
        pump(function() return not owner.mark_editor end)
        local top=UI:getTopmostVisibleWidget();if top~=owner.menu then UI:close(top) end
    end
    clean_popups(reader)
    local connectivity,network=plugin.isNetworkConnected,plugin.isNetworkOnline
    open();assert(not owner.offline_source)
    request('/__control',{match='/book/bookmarklist',status=503,times=1})
    row(owner,'Save cloud bookmark')
    pump(function()
        local editor=owner.mark_editor
        return not editor or editor.service.preview or (editor.dialog and editor.dialog.ok_text)
    end)
    local offline=owner.mark_editor and owner.mark_editor.dialog
    assert(offline and offline.ok_text==tr('Save bookmark locally'),'bookmark preview failure did not offer local storage')
    assert(#Journal:drafts()==0 and Journal:read().phase=='idle' and not plugin._cloud_note_requests)
    offline.ok_callback()
    request('/__control',{match='',times=0})
    saved_range=owner.reference.range
    assert(#assert(Journal:drafts())==1 and request('/__state').bookmark_posts==before.bookmark_posts)
    Selection.cancel(plugin);clean_popups(reader)
    local display=assert(plugin._personal_marks)
    pump(function() return display.local_marks.complete and #display.indicator.drafts==1 end)
    UI:forceRePaint()
    local corner=assert(display.indicator.rect)
    shot('bookmark-offline-draft-corner')
    assert(plugin:_onXPointerOverlayTap{pos={x=corner.x+corner.w/2,y=corner.y+corner.h/2}})
    if display.picker then
        local found
        for _,item in ipairs(display.picker.item_table) do
            if item.my_note_kind=='bookmark_draft' then
                found=true;item.callback();break
            end
        end
        assert(found,'bookmarks on the same page hid the local draft')
    end
    pump(function() return plugin._my_marks_owner and plugin._my_marks_owner.mark_editor end)
    owner=assert(plugin._my_marks_owner);assert(owner.bookmarks)
    plugin.isNetworkConnected,plugin.isNetworkOnline=connectivity,network
    tap(owner,'submit_bookmark_draft');wait_preview();shot('bookmark-native-confirmation')
    assert(owner.mark_editor.service.preview.operation=='bookmark_create')
    request('/__control',{selection_thought_mode='empty'});tap(owner,'confirm_highlight_change');notice()
    request('/__control',{selection_thought_mode='plain'})
    local state=request('/__state');local id
    for key,value in pairs(state.selection_marks) do if not before.selection_marks[key] then assert(not id and value.type==0);id=key end end
    assert(id and state.bookmark_posts==1 and Journal:read().phase=='idle')
    assert(#assert(Journal:drafts())==0,'confirmed bookmark left its submitted draft')
    pump(function() return display.local_marks.complete and #display.indicator.drafts==0 end)
    plugin._bookmark_offline_fixture=Json.decode(Json.encode(state.selection_marks[id]))
    plugin._bookmark_offline_fixture.bookmarkId='synthetic-bookmark-offline'
    plugin:cancelMyCloudMarks();clean_popups(reader)
    dofile('/source/spec/koreader/bookmark_indicator_smoke.lua')(reader,plugin,pump,shot,clean_popups,id)
    -- Duplicate point refusal happens before any second creation dispatch.
    Selection.cancel(plugin);clean_popups(reader);open();row(owner,'Save cloud bookmark');notice()
    assert(request('/__state').bookmark_posts==1 and Journal:read().phase=='idle')
    Selection.cancel(plugin);clean_popups(reader)
    local function open_saved_bookmarks()
        assert(plugin:showMyCloudBookmarks(plugin:detectWeReadBook()))
        pump(function() return not plugin._my_marks_loading_source end)
        return assert(plugin._my_marks_owner)
    end
    owner=open_saved_bookmarks()
    assert(owner.bookmarks and owner.filter==0)
    local function select()
        for _i,item in ipairs(owner.menu.item_table) do if item.my_note_id==id then item.callback();return end end
        error('missing native bookmark row')
    end
    select();shot('bookmark-native-list')
    local navigation=require('weread.ui.my_mark_navigation');local start=navigation.start;local jumped
    navigation.start=function(actual_host,actual_owner,mark,current)
        assert(mark.bookmarkId==id and current(plugin,owner));jumped=true;return start(actual_host,actual_owner,mark,current)
    end
    tap(owner,'open_bookmark')
    pump(function() return plugin._read_resume_active==nil and owner.navigation==nil and not plugin._my_marks_owner end)
    navigation.start=start;assert(jumped,'bookmark list did not route original position')
    assert(reader.document:getXPointer()==origin,'bookmark did not return to current page')
    owner=open_saved_bookmarks()
    plugin.isNetworkConnected=function() return false end;plugin.isNetworkOnline=plugin.isNetworkConnected
    select();tap(owner,'delete_bookmark')
    local queued=assert(owner.mark_editor and owner.mark_editor.dialog)
    assert(queued.ok_text==tr('Save deletion request'))
    queued.ok_callback()
    notice()
    local drafts=assert(Journal:drafts())
    assert(#drafts==1 and drafts[1].operation=='bookmark_delete' and drafts[1].reference_id==id)
    assert(request('/__state').bookmark_posts==1 and Journal:read().phase=='idle','offline removal changed the cloud bookmark')
    plugin:cancelMyCloudMarks();clean_popups(reader)
    assert(require('weread.ui.notebook_catalog').show(plugin))
    local deletion_notebook=assert(plugin._notebook_owner);pump(function() return not deletion_notebook.context end)
    row(deletion_notebook,'Local bookmark and highlight drafts')
    pump(function() return deletion_notebook.mark_editor and deletion_notebook.mark_editor.dialog and deletion_notebook.mark_editor.dialog.item_table end)
    local deletion=deletion_notebook.mark_editor.dialog.item_table
    assert(#deletion==1 and deletion[1].text:find(tr('Bookmark deletion request'),1,true))
    deletion[1].callback()
    pump(function() return plugin._my_marks_owner and plugin._my_marks_owner.mark_editor end)
    owner=assert(plugin._my_marks_owner);assert(deletion_notebook.child==owner and owner.bookmarks)
    plugin.isNetworkConnected,plugin.isNetworkOnline=connectivity,network
    tap(owner,'submit_mark_deletion');wait_preview();shot('bookmark-native-delete')
    assert(owner.mark_editor.service.preview.operation=='bookmark_delete' and request('/__state').bookmark_posts==1)
    request('/__control',{selection_thought_mode='empty'});tap(owner,'confirm_highlight_change');notice()
    request('/__control',{selection_thought_mode='plain'});plugin:cancelMyCloudMarks();clean_popups(reader)
    state=request('/__state')
    assert(state.bookmark_posts==2 and state.highlight_posts==before.highlight_posts and Journal:read().phase=='idle')
    assert(#assert(Journal:drafts())==0,'confirmed bookmark deletion left the request')
    assert(same(state.selection_marks,before.selection_marks) and same(state.selection_thoughts,before.selection_thoughts))
    pump(function() return plugin._personal_marks and plugin._personal_marks.complete end);UI:forceRePaint()
    for _i,point in ipairs(plugin._personal_marks.bookmarks) do assert(point.bookmarkId~=id,'deleted point retained corner record') end
    assert(reader.document:getXPointer()==origin and same(reader.annotation.annotations,notes))
    plugin.isNetworkConnected=function() return false end;plugin.isNetworkOnline=plugin.isNetworkConnected
    open();row(owner,'Save bookmark locally');Selection.cancel(plugin);clean_popups(reader)
    local original_page=reader.document:getCurrentPage()
    reader.rolling:onGotoPage(original_page>1 and original_page-1 or 2);UI:forceRePaint()
    assert(reader.document:getCurrentPage()~=original_page)
    assert(require('weread.ui.notebook_catalog').show(plugin))
    local notebook=assert(plugin._notebook_owner);pump(function() return not notebook.context end)
    row(notebook,'Local bookmark and highlight drafts')
    pump(function() return notebook.mark_editor and notebook.mark_editor.dialog and notebook.mark_editor.dialog.item_table end)
    local saved_drafts=notebook.mark_editor.dialog.item_table
    assert(#saved_drafts==1);saved_drafts[1].callback()
    pump(function() return plugin._my_marks_owner and plugin._my_marks_owner.mark_editor end)
    owner=assert(plugin._my_marks_owner);assert(notebook.child==owner)
    tap(owner,'open_local_bookmark')
    pump(function() return not plugin._notebook_owner and not plugin._read_resume_active end)
    assert(reader.document:isXPointerInCurrentPage(origin),'notebook did not return to the downloaded bookmark')
    assert(Journal:delete_draft(assert(Journal:drafts())[1]))
    require('weread.ui.personal_marks').drafts_changed(plugin,plugin:detectWeReadBook())
    plugin.isNetworkConnected,plugin.isNetworkOnline=connectivity,network
    reader.rolling:onGotoXPointer(origin);clean_popups(reader);UI:forceRePaint()
    file=assert(io.open(reader.document.file,'rb'));assert(file:read('*a')==original_bytes);file:close()
    plugin.client.request=transport
    local receipt=assert(io.open(os.getenv('WEREAD_EVIDENCE')..'/bookmark-edit-result.json','wb'))
    receipt:write(Json.encode{result='PASS',synthetic_only=true,current_page_source_bound=true,native_list_locate=true,native_delete=true,
        duplicate_no_dispatch=true,missing_preview_supported=true,lost_receipt_independent_readback=true,
        original_records_restored=true,reader_position_and_notes_preserved=true,downloaded_file_unchanged=true,
        background_workers=true,durable_intent_before_post=true,preview_outage_draft_saved=true,offline_deletion_from_notebook=true,
        mock_data_posts=2,real_account_data_posts=0});receipt:close()
end
