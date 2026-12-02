-- All colors through actual widgets, worker claims, SQLite and loopback HTTP.
return function(reader,plugin,pump,shot,clean_popups,tap,request,same,created)
    local UI=require('ui/uimanager');local Colors=require('weread.lib.mark_color')
    local Journal=require('weread.lib.mark_edit_service').new_journal(plugin.library_db,plugin.client)
    local before=request('/__state');local baseline=before.selection_marks[created];local owner
    local function select(id)
        assert(plugin:showMyCloudMarks(plugin:detectWeReadBook()))
        pump(function() return not plugin._my_marks_loading_source end)
        owner=assert(plugin._my_marks_owner)
        for _i,item in ipairs(owner.menu.item_table) do if item.my_note_id==id then item.callback();return end end
        error('missing color target')
    end
    local function preview()
        pump(function() return not owner.mark_editor or owner.mark_editor.service.preview end)
        assert(owner.mark_editor and owner.mark_editor.service.preview)
    end
    local function notice()
        pump(function() return not owner.mark_editor end)
        local top=UI:getTopmostVisibleWidget();if top~=owner.menu then UI:close(top) end
    end
    local palette={}
    for _,color in ipairs(Colors.values) do if color~=baseline.colorStyle then palette[#palette+1]=color end end
    palette[#palette+1]=baseline.colorStyle
    for index,color in ipairs(palette) do
        plugin:cancelMyCloudMarks();clean_popups(reader);select(created);tap(owner,'change_highlight_color')
        local chooser=assert(owner.menu._shelf_popup);UI:forceRePaint()
        if index==1 then shot('highlight-color-chooser') end
        chooser.buttontable:getButtonById('highlight_color_'..color):onTapSelectButton();preview()
        assert(owner.mark_editor.dialog.text:find(require('weread.lib.plugin_util').tr(Colors.labels[color]),1,true))
        assert(owner.mark_editor.service.preview_job.input.color==color)
        if index==3 then request('/__control',{selection_thought_mode='empty'}) end
        tap(owner,'confirm_highlight_change');notice();request('/__control',{selection_thought_mode='plain'})
        local state=request('/__state');local row=assert(state.selection_marks[created])
        local expected={};for k,v in pairs(baseline) do expected[k]=v end;expected.colorStyle=color
        assert(same(row,expected) and state.highlight_posts==before.highlight_posts+index and Journal:read().phase=='idle')
        assert(same(state.selection_thoughts,before.selection_thoughts))
    end
    plugin:cancelMyCloudMarks();clean_popups(reader);select('synthetic-existing-highlight');tap(owner,'change_highlight_color')
    owner.menu._shelf_popup.buttontable:getButtonById('highlight_color_3'):onTapSelectButton();preview()
    request('/__control',{selection_thought_mode='no_change'});tap(owner,'confirm_highlight_change');notice()
    assert(Journal:read().phase=='pending' and Journal:read().metadata.operation=='color')
    local posts=request('/__state').highlight_posts
    local checking=false
    for _i,item in ipairs(owner.menu.item_table) do
        if item.text==require('weread.lib.plugin_util').tr('Check last cloud mark change') then item.callback();checking=true;break end
    end
    assert(checking,'missing production color recovery action')
    preview();assert(not owner.mark_editor.service.preview.confirmed);tap(owner,'resolve_highlight_change');notice()
    assert(Journal:read().phase=='idle' and request('/__state').highlight_posts==posts,'color recovery replayed a write')
    plugin:cancelMyCloudMarks();clean_popups(reader);request('/__control',{selection_thought_mode='plain'})
    local state=request('/__state');assert(same(state.selection_marks,before.selection_marks) and same(state.selection_thoughts,before.selection_thoughts))
    local tr=require('weread.lib.plugin_util').tr
    local Draft=require('weread.lib.mark_draft')
    local drafts=require('weread.lib.mark_edit_service').new_journal(plugin.library_db,plugin.client,{highlights=true})
    local original=assert(state.selection_marks[created])
    local style=(original.style+1)%3
    local color=(original.colorStyle+1)%6
    local function choose(field,value)
        plugin:cancelMyCloudMarks();clean_popups(reader);select(created);tap(owner,'change_highlight_'..field)
        UI:forceRePaint()
        owner.menu._shelf_popup.buttontable:getButtonById('highlight_'..field..'_'..value):onTapSelectButton()
        pump(function() return not owner.mark_editor or owner.mark_editor.service.preview
            or owner.mark_editor.dialog and owner.mark_editor.dialog.ok_text end)
        local dialog=assert(owner.mark_editor and owner.mark_editor.dialog)
        assert(dialog.ok_text==tr('Save highlight appearance locally'),'could not stage appearance in the native picker')
        dialog.ok_callback();notice()
    end
    local function saved_appearance()
        local saved=assert(drafts:drafts())
        assert(#saved==1 and saved[1].operation=='appearance' and saved[1].reference_id==created)
        return assert(Draft.decode(plugin.client,saved[1],plugin:detectWeReadBook(),'appearance'))
    end
    request('/__control',{match='/book/bookmarklist',status=503,times=1})
    choose('style',style)
    request('/__control',{match='',times=0})
    local staged=saved_appearance()
    assert(staged.style==style and staged.color==original.colorStyle)
    local link=plugin.isNetworkLinkAvailable;plugin.isNetworkLinkAvailable=function() return false end
    choose('color',color)
    staged=saved_appearance();assert(staged.style==style and staged.color==color)
    choose('style',original.style)
    staged=saved_appearance();assert(staged.style==original.style and staged.color==color,'resetting style lost the color draft')
    choose('color',original.colorStyle)
    assert(#assert(drafts:drafts())==0,'restoring the original appearance left a no-op draft')
    choose('style',style);choose('color',color)
    assert(Journal:read().phase=='idle' and request('/__state').highlight_posts==posts,
        'saving style or color to the device sent a cloud write')
    plugin:cancelMyCloudMarks();clean_popups(reader)
    local rendered
    pump(function()
        for _,record in ipairs(plugin._personal_marks.records) do
            if record.bookmarkId==created and record.style==style then rendered=record;return true end
        end
    end)
    assert(rendered.note.style==original.style and rendered.note.colorStyle==original.colorStyle,
        'offline presentation replaced the cached cloud mark')
    shot('highlight-appearance-offline')
    select(created);tap(owner,'change_highlight_color');UI:forceRePaint()
    assert(owner.menu._shelf_popup.buttontable:getButtonById('highlight_color_'..color).enabled==false,
        'the picker did not show the pending color')
    require('weread.ui.shelf_popup').close(owner.menu)
    local function open_appearance()
        local listed
        for _,item in ipairs(owner.menu.item_table) do
            if item.text==tr('Local highlight drafts') then item.callback();listed=true;break end
        end
        assert(listed)
        pump(function() return owner.mark_editor and owner.mark_editor.dialog and owner.mark_editor.dialog.item_table end)
        local list=owner.mark_editor.dialog.item_table
        assert(#list==1 and list[1].text:find(tr('Highlight appearance draft'),1,true));list[1].callback()
    end
    open_appearance()
    owner.mark_editor.journal.save_draft=function() return nil,'storage' end
    tap(owner,'draft_highlight_style');UI:forceRePaint()
    owner.menu._shelf_popup.buttontable:getButtonById('draft_highlight_style_'..((style+1)%3)):onTapSelectButton()
    assert(UI:getTopmostVisibleWidget().text==tr('Could not update this highlight draft. Reopen it or check any pending cloud mark change first.'))
    notice()
    staged=saved_appearance();assert(staged.style==style and staged.color==color,'failed edit changed the saved draft')
    open_appearance()
    plugin.isNetworkLinkAvailable=link
    tap(owner,'submit_highlight_appearance');preview()
    assert(owner.mark_editor.service.preview.operation=='appearance')
    assert(owner.mark_editor.dialog.text:find(tr(Colors.labels[color]),1,true) and request('/__state').highlight_posts==posts)
    request('/__control',{selection_thought_mode='empty'});tap(owner,'confirm_highlight_change');notice()
    plugin:cancelMyCloudMarks();clean_popups(reader);request('/__control',{selection_thought_mode='plain'})
    local applied=request('/__state');state.selection_marks[created].style=style;state.selection_marks[created].colorStyle=color
    assert(applied.highlight_posts==posts+1 and same(applied.selection_marks,state.selection_marks)
        and same(applied.selection_thoughts,state.selection_thoughts) and Journal:read().phase=='idle' and #assert(drafts:drafts())==0)
    local f=assert(io.open(os.getenv('WEREAD_EVIDENCE')..'/mark-color-result.json','wb'))
    f:write(require('json').encode{result='PASS',synthetic_only=true,all_palette_values=true,style_source_and_time_preserved=true,
        linked_thought_color_pending=true,lost_receipt_readback=true,unknown_receipt_no_replay=true,readonly_recovery=true,
        offline_appearance_painted=true,merged_appearance_submitted_once=true,service_outage_staged=true,
        mock_data_posts=8,real_account_data_posts=0});f:close()
    return 8
end
