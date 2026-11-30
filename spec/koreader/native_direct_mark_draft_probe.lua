-- Two actual plugin hosts share one isolated profile, with transport blocked.
require('ffi').log=function() end;require('setupkoenv')
assert(os.getenv('WEREAD_SYNTHETIC')=='1')
local source,home=assert(arg[1]),assert(os.getenv('KO_HOME'))
local plugin=home..'/plugins/weread.koplugin';package.path=plugin..'/?.lua;'..package.path
assert(dofile(source..'/spec/koreader/offline_network_guard.lua')())
local json=require('json')
local input=json.decode(assert(io.stdin:read('*a')))
local highlight=input.highlight==true
local list_label=highlight and 'Local highlight drafts' or 'Local bookmark drafts'
G_reader_settings=require('luasettings'):open(home..'/settings.reader.lua');G_defaults=require('luadefaults'):open()
G_reader_settings:saveSetting('extra_plugin_paths',{home..'/plugins'})
require('document/canvascontext'):init(require('device'))
local settings=require('weread.lib.settings'):new()
if input.stage=='save' then
    settings:set('account',{user_vid='12345678',name='Synthetic',login_method='qr'})
    settings:set('cookies',{wr_vid='12345678',wr_skey='synthetic'})
    local report=settings:get('read_report');report.enabled=false;settings:set('read_report',report);settings:flush()
end
assert(settings:get_auth_scope().vid=='12345678')
local Common=require('weread.ui.common')
Common.isNetworkConnected=function() return false end;Common.isNetworkOnline=Common.isNetworkConnected
local loader=require('pluginloader');loader.enabled_plugins,loader.disabled_plugins,loader.loaded_plugins={},{},{}
for _,entry in ipairs(loader:_discover()) do if entry.name=='weread' then loader:_load{entry} end end
assert(#loader.enabled_plugins==1)
local UI,socket,Reader=require('ui/uimanager'),require('socket'),require('apps/reader/readerui')
local Selection=require('weread.ui.selection_thought')
local Marks=require('weread.lib.mark_edit_service')
local Display=require('weread.ui.personal_marks')
local tr=require('weread.lib.plugin_util').tr
local function wait(predicate)
    local deadline=socket.gettime()+45
    while not predicate() do
        assert(socket.gettime()<deadline,'local annotation draft runtime deadline')
        UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
    end
end
local function selection(host)
    if highlight then
        local reader=host.ui
        local query='Chapter 37 native marker, paragraph 60.'
        local matches=assert(reader.document:findAllText(query,false,0,3,false,0))
        assert(#matches==1)
        local first,last=matches[1].start,matches[1]['end']
        reader.rolling:onGotoXPointer(first);UI:forceRePaint()
        reader.highlight.selected_text={text=reader.document:getTextFromXPointers(first,last),pos0=first,pos1=last}
        reader.highlight:onShowHighlightMenu();UI:forceRePaint()
        assert(reader.highlight.highlight_dialog.buttontable:getButtonById('weread_selection_thought')):onTapSelectButton()
        wait(function() return host._selection_thought_owner end)
    else
        assert(Selection.open_bookmark(host))
    end
    local owner=assert(host._selection_thought_owner)
    wait(function() return owner.reference or owner.error end);assert(owner.reference,tostring(owner.error))
    assert(owner.direct_entry.chapter_idx==nil and owner.reference.chapterIdx==nil)
    return owner
end
local function action(owner,label)
    for _,item in ipairs(owner.menu.item_table) do if item.text==tr(label) then return item.callback() end end
    error('local annotation action missing: '..label)
end
local function draft_view(owner)
    action(owner,list_label)
    wait(function() local menu=owner.menu._shelf_popup;return menu and menu.item_table end)
    local menu=owner.menu._shelf_popup
    UI:forceRePaint()
    assert(#menu.item_table==1)
    menu.item_table[1].callback()
end
local function open_notes(host)
    if not highlight then return selection(host) end
    assert(host:showMyCloudMarks('42'))
    wait(function() return host._my_marks_owner end)
    return host._my_marks_owner
end
local function journal(host)
    return Marks.new_journal(host.library_db,host.client,{highlights=highlight})
end
local function tap(owner,id)
    UI:forceRePaint()
    local popup=owner.menu._shelf_popup
    assert((popup.button_table or popup.buttontable):getButtonById(id)):onTapSelectButton()
end
local function draft_overlay(host,count)
    local lane=assert(host._personal_marks).local_marks
    wait(function() return lane.complete and #lane.overlay.records==count end)
    UI:forceRePaint()
    assert((#lane.overlay.visible>0)==(count>0))
    return lane.overlay
end
local function bookmark_corner(host,count)
    local display=assert(host._personal_marks)
    wait(function() return display.local_marks.complete and #display.indicator.drafts==count end)
    UI:forceRePaint()
    assert(#display.indicator.visible==count and (display.indicator.rect~=nil)==(count>0))
    return display.indicator
end
if input.stage=='notebook' then
    local FM=require('apps/filemanager/filemanager')
    FM:showFiles(home);wait(function() return FM.instance and FM.instance.weread end)
    local host=assert(FM.instance.weread);assert(not Reader.instance and not host.ui.document)
    local editor=require('weread.lib.mark_draft')
    local saved=assert(journal(host):drafts())[1]
    local operation=highlight and 'create' or 'bookmark_create'
    local value=assert(editor.decode(host.client,saved,'42',operation))
    assert(not require('weread.lib.my_cloud_marks_store'):new(host.library_db,host.client):read('42'))
    local other_id='517'
    local row=value.reference;row.source.book_id=other_id
    local other=Marks.new_journal(host.library_db,host.client,{highlights=not highlight})
    local first=assert(row.range:match('^%d+'))
    if highlight then
        row.selection=nil;row.bookmark=true;row.type=0;row.range=first
        row.bookmarkId='bookmark:'..row.chapterUid..':'..row.range..':'..row.source.raw_sha256
    else
        row.bookmark=nil;row.selection=true;row.type=1;row.range=first..'-'..(tonumber(first)+2)
        row.bookmarkId='selection:'..row.chapterUid..':'..row.range..':'..row.source.raw_sha256
        value.style,value.color=1,0
    end
    local other_operation=highlight and 'bookmark_create' or 'create'
    assert(editor.save(other,host.client,other_id,other_operation,value))
    local catalog=require('weread.ui.notebook_catalog');assert(catalog.show(host))
    local notebook=assert(host._notebook_owner);wait(function() return not notebook.context end)
    assert(not notebook.value)
    local notice
    host.showInfo=function(_,msg) notice=msg end
    local function open_draft(id,replace)
        notice=nil
        action(notebook,'Local bookmark and highlight drafts')
        wait(function() return notice or notebook.mark_editor and notebook.mark_editor.dialog and notebook.mark_editor.dialog.item_table end)
        assert(not notice,notice)
        local menu=notebook.mark_editor.dialog
        assert(#menu.item_table==2)
        local index=id==other_id and (highlight and 1 or 2) or (highlight and 2 or 1)
        local item=menu.item_table[index];assert(type(item.mandatory)=='string' and item.mandatory~='')
        if replace then
            assert(other:delete_draft(assert(other:drafts())[1]))
            assert(editor.save(other,host.client,other_id,other_operation,value))
        end
        item.callback()
        wait(function() return notice or host._my_marks_owner and host._my_marks_owner.mark_editor end)
        if replace then
            assert(notice==tr('This annotation draft changed or is unavailable.') and not host._my_marks_owner and not notebook.child)
            return
        end
        assert(not notice,notice)
        local owner=host._my_marks_owner
        assert(owner.id==id and notebook.child==owner and not host.ui.document)
        return owner
    end
    open_draft(other_id,true)
    local missing=open_draft(other_id)
    tap(missing,highlight and 'open_local_bookmark' or 'open_local_highlight')
    wait(function() return notice end)
    assert(notice==tr('The selected source is unavailable or changed. Your local draft is kept.')
        and not Reader.instance and #assert(other:drafts())==1)
    host:cancelMyCloudMarks()
    local owner=open_draft('42')
    if highlight then
        tap(owner,'draft_highlight_color');tap(owner,'draft_highlight_color_3')
        local updated=assert(journal(host):draft(saved.draft_key))
        local appearance=assert(editor.decode(host.client,updated,'42','create'))
        assert(updated.token~=saved.token and appearance.style==2 and appearance.color==3)
        saved=updated
    end
    if input.alternate then
        local reference=assert(editor.decode(host.client,saved,'42',operation)).reference
        assert(editor.source_file(host.settings,host.settings:get_auth_scope(),reference)==input.unusable,
            'the fixture did not present an intact but unlocatable chapter first')
        local file=assert(io.open(input.alternate,'rb'));local bytes=assert(file:read('*a'));assert(file:close())
        file=assert(io.open(input.alternate,'ab'));assert(file:write('corrupt'));assert(file:close())
        tap(owner,highlight and 'open_local_highlight' or 'open_local_bookmark')
        wait(function() return notice end)
        local retained=assert(journal(host):draft(saved.draft_key))
        assert(notice==tr('The selected source is unavailable or changed. Your local draft is kept.')
            and not Reader.instance and retained.token==saved.token and retained.content==saved.content,
            'a draft without usable copies opened a reader or changed local data')
        host:cancelMyCloudMarks()
        file=assert(io.open(input.alternate,'wb'));assert(file:write(bytes));assert(file:close())
        owner=open_draft('42')
    end
    tap(owner,highlight and 'open_local_highlight' or 'open_local_bookmark')
    wait(function()
        local current=Reader.instance
        return current and current.document.file==(input.alternate or input.first)
            and not current.weread._native_direct_note_incoming
    end)
    local current=Reader.instance
    assert(current.document:isXPointerInCurrentPage(input.anchor) and not host._notebook_owner)
    assert(assert(journal(current.weread):drafts())[1].token==saved.token)
    assert(other:delete_draft(assert(other:drafts())[1]))
    current:onClose(false)
    print('WEREAD_BOOKMARK_DRAFT='..json.encode{ok=true,network_blocked=true,notebook=true,alternate=input.alternate and true})
    return
end
Reader:showReader(input.stage=='save' and input.first or input.second)
wait(function() return Reader.instance and Reader.instance.weread end)
local reader=assert(Reader.instance);local host=assert(reader.weread)
if input.stage=='save' then
    assert(reader.document:getPageCount()>1)
    reader.rolling:onGotoPage(2)
    local owner=selection(host)
    local anchor=reader.document:getXPointer()
    action(owner,highlight and 'Save highlight locally' or 'Save bookmark locally')
    assert(#assert(journal(host):drafts())==1)
    if highlight then
        local draft_store=journal(host)
        local before=assert(draft_store:drafts())[1]
        local editor=require('weread.lib.mark_draft')
        local original=assert(editor.decode(host.client,before,'42','create'))
        draft_view(owner);tap(owner,'draft_highlight_style');tap(owner,'draft_highlight_style_2')
        local updated=assert(draft_store:draft(before.draft_key))
        local appearance=assert(editor.decode(host.client,updated,'42','create'))
        local Contract=require('weread.lib.thought_edit_contract')
        assert(updated.token~=before.token and appearance.style==2 and appearance.color==original.color)
        assert(Contract.reference_hash('create',appearance.reference)==Contract.reference_hash('create',original.reference))
        assert(not editor.update_appearance(draft_store,host.client,before,0,5)
            and draft_store:draft(before.draft_key).token==updated.token)
    end
    Selection.cancel(host)
    if highlight then
        local overlay=draft_overlay(host,1)
        assert(overlay.records[1].draft and overlay.records[1].style==2 and #reader.annotation.annotations==0)
    else
        local indicator=bookmark_corner(host,1)
        assert(indicator.visible[1].draft and #reader.annotation.annotations==0)
    end
    reader:onClose(false)
    print('WEREAD_BOOKMARK_DRAFT='..json.encode{ok=true,anchor=anchor})
elseif input.stage=='reopen' then
    if not highlight then bookmark_corner(host,0) end
    local owner=open_notes(host)
    draft_view(owner);tap(owner,highlight and 'open_local_highlight' or 'open_local_bookmark')
    wait(function()
        local current=Reader.instance
        return current and current.document.file==input.first and not current.weread._native_direct_note_incoming
    end)
    local current=Reader.instance
    assert(current.document:isXPointerInCurrentPage(input.anchor),'saved annotation moved to the wrong page')
    host=current.weread
    if highlight then
        local saved=assert(journal(host):drafts())[1]
        local appearance=assert(require('weread.lib.mark_draft').decode(host.client,saved,'42','create'))
        assert(appearance.style==2 and appearance.color==3)
        local overlay=draft_overlay(host,1)
        assert(overlay.records[1].style==2)
        Display.suspend(host);assert(not overlay.enabled and #overlay.visible==0)
        Display.wake(host);draft_overlay(host,1)
        local box=overlay.visible[1].rect
        assert(host:_onXPointerOverlayTap{pos={x=box.x+box.w/2,y=box.y+box.h/2}})
        wait(function()
            local marks=host._my_marks_owner
            return marks and marks.mark_editor and marks.mark_editor.dialog
        end)
        owner=assert(host._my_marks_owner)
    else
        local indicator=bookmark_corner(host,1)
        Display.suspend(host);assert(not indicator.enabled and not indicator.rect)
        Display.wake(host);bookmark_corner(host,1)
        local box=assert(indicator.rect)
        assert(host:_onXPointerOverlayTap{pos={x=box.x+box.w/2,y=box.y+box.h/2}})
        wait(function()
            local notes=host._my_marks_owner
            return notes and notes.mark_editor and notes.mark_editor.dialog
        end)
        owner=assert(host._my_marks_owner);assert(owner.bookmarks)
    end
    tap(owner,highlight and 'delete_highlight_draft' or 'delete_bookmark_draft')
    assert(#assert(journal(host):drafts())==0)
    host:closeWeReadUI()
    if highlight then draft_overlay(host,0) else bookmark_corner(host,0) end
    assert(#current.annotation.annotations==0)
    current:onClose(false)
    print('WEREAD_BOOKMARK_DRAFT='..json.encode{ok=true,network_blocked=true,cross_chapter=true})
else error('unexpected bookmark stage') end
