-- Two actual plugin hosts share one isolated profile, with transport blocked.
require('ffi').log=function() end;require('setupkoenv')
assert(os.getenv('WEREAD_SYNTHETIC')=='1')
local source,home=assert(arg[1]),assert(os.getenv('KO_HOME'))
local plugin=home..'/plugins/weread.koplugin';package.path=plugin..'/?.lua;'..package.path
assert(dofile(source..'/spec/koreader/offline_network_guard.lua')())
local json=require('json')
local input=json.decode(assert(io.stdin:read('*a')))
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
local tr=require('weread.lib.plugin_util').tr
local function wait(predicate)
    local deadline=socket.gettime()+45
    while not predicate() do
        assert(socket.gettime()<deadline,'local bookmark runtime deadline')
        UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
    end
end
local function selection(host)
    assert(Selection.open_bookmark(host))
    local owner=assert(host._selection_thought_owner)
    wait(function() return owner.reference or owner.error end);assert(owner.reference,tostring(owner.error))
    assert(owner.direct_entry.chapter_idx==nil and owner.reference.chapterIdx==nil)
    return owner
end
local function action(owner,label)
    for _,item in ipairs(owner.menu.item_table) do if item.text==tr(label) then return item.callback() end end
    error('local bookmark action missing: '..label)
end
local function draft_view(owner)
    action(owner,'Local bookmark drafts')
    wait(function() local menu=owner.menu._shelf_popup;return menu and menu.item_table end)
    local menu=owner.menu._shelf_popup
    UI:forceRePaint()
    assert(#menu.item_table==1)
    menu.item_table[1].callback()
end
local function tap(owner,id)
    UI:forceRePaint()
    assert(owner.menu._shelf_popup.button_table:getButtonById(id)):onTapSelectButton()
end
Reader:showReader(input.stage=='save' and input.first or input.second)
wait(function() return Reader.instance and Reader.instance.weread end)
local reader=assert(Reader.instance);local host=assert(reader.weread)
if input.stage=='save' then
    assert(reader.document:getPageCount()>1)
    reader.rolling:onGotoPage(2)
    local owner=selection(host)
    local anchor=reader.document:getXPointer()
    action(owner,'Save bookmark locally')
    assert(#assert(Marks.new_journal(host.library_db,host.client):drafts())==1)
    Selection.cancel(host);reader:onClose(false)
    print('WEREAD_BOOKMARK_DRAFT='..json.encode{ok=true,anchor=anchor})
elseif input.stage=='reopen' then
    local owner=selection(host)
    draft_view(owner);tap(owner,'open_local_bookmark')
    wait(function()
        local current=Reader.instance
        return current and current.document.file==input.first and not current.weread._native_direct_note_incoming
    end)
    local current=Reader.instance
    assert(current.document:isXPointerInCurrentPage(input.anchor),'saved bookmark moved to the wrong page')
    host=current.weread;owner=selection(host)
    draft_view(owner);tap(owner,'delete_bookmark_draft')
    assert(#assert(Marks.new_journal(host.library_db,host.client):drafts())==0)
    Selection.cancel(host);current:onClose(false)
    print('WEREAD_BOOKMARK_DRAFT='..json.encode{ok=true,network_blocked=true,cross_chapter=true})
else error('unexpected bookmark stage') end
