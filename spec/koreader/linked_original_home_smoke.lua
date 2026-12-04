-- Continue a previously opened local original from the installed plugin's home.
require('setupkoenv')
local home=assert(os.getenv('KO_HOME'))
G_defaults=require('luadefaults'):open()
G_reader_settings=require('luasettings'):open(home..'/settings.reader.lua')
G_reader_settings:saveSetting('extra_plugin_paths',{home..'/plugins'})
G_reader_settings:saveSetting('language','zh_CN')
require('gettext').changeLang('zh_CN')
package.path=home..'/plugins/weread.koplugin/?.lua;'..package.path
require('document/canvascontext'):init(require('device'))
local Loader=require('pluginloader')
Loader.enabled_plugins,Loader.disabled_plugins,Loader.loaded_plugins={},{},{}
for _,entry in ipairs(Loader:_discover()) do if entry.name=='weread' then Loader:_load{entry} end end
assert(#Loader.enabled_plugins==1)

local UI=require('ui/uimanager')
UI:setRunForeverMode()
UI:setInputTimeout(0)
local FM=require('apps/filemanager/filemanager')
local Reader=require('apps/reader/readerui')
local Original=require('weread.lib.personal_original')
local tr=require('weread.lib.i18n').tr
local socket=require('socket')
local network=require('ui/network/manager')
network.isConnected=function() return false end
network.isOnline=network.isConnected
local use_epub=os.getenv('WEREAD_LINKED_HOME_FORMAT')=='epub'
local path=home..(use_epub and '/HomeOriginal.epub' or '/HomeOriginal.txt')
local id='CB_HomeOriginal'
local title='离线首页原文件'
local host
local function file_manager()
    FM:showFiles(home)
    host=assert(FM.instance.weread)
end
local function pump(test,message)
    local deadline=socket.gettime()+15
    repeat
        UI:shiftScheduledTasksBy(-1e9)
        UI:setInputTimeout(0)
        UI:handleInput()
        if test() then return end
        assert(socket.gettime()<deadline,message)
        socket.sleep(.01)
    until false
end
local function requests()
    local body,status=require('socket.http').request(host.settings.mock_endpoint..'/__state')
    assert(status==200)
    local total=0
    for _,row in ipairs(host.client:json_decode(body).totals) do
        if row.path~='/__state' then total=total+row.count end
    end
    return total
end
local function switch_account(vid)
    host.settings:set('account',{user_vid=vid,login_method='qr'})
    host.settings:set('cookies',{})
    assert(host.settings:flush())
end
local function recent_row()
    local view=assert(host.shelf_view)
    for _,book in ipairs(view.books) do
        if book.book_id==id or book.bookId==id then return view,book end
    end
    return view
end
local function open_home()
    local previous=host.shelf_view
    host:openCachedHome()
    pump(function()
        return host.shelf_view and host.shelf_view~=previous and host.shelf_view._discovery_tab=='home'
    end,'saved home did not open')
    return recent_row()
end
local function loaded_original()
    pump(function() return Reader.instance and Reader.instance.weread and Reader.instance.document.file==path end,
        'the native reader did not open the linked original')
    local reader=Reader.instance
    assert(reader.weread._personal_original_local_only==path and not reader.weread:detectWeReadBook(),
        'the original acquired a cloud book identity')
    return reader
end
local function close_button(reader,returns_home)
    assert(reader.weread:onShowWeReadQuickMenu())
    UI:forceRePaint()
    local dialog=assert(UI:getTopmostVisibleWidget())
    local button=assert(dialog:getButtonById('close_book'))
    assert(button.text==tr(returns_home and 'Close book and return home' or 'Close book'),
        'the original quick menu offered the wrong close action')
    return button,dialog
end
local function close_to_home(reader)
    close_button(reader,true):onTapSelectButton()
    pump(function()
        local browser=FM.instance and FM.instance.weread
        return not Reader.instance and browser and browser.shelf_view and browser.shelf_view._discovery_tab=='home'
    end,'the quick menu did not close the original and open Home')
    host=assert(FM.instance.weread)
    return recent_row()
end
local function refuse_changed_close(reader,button)
    local source=reader.weread
    local notice,show_info=nil,source.showTransientInfo
    source.showTransientInfo=function(_,value) notice=value end
    button:onTapSelectButton()
    pump(function() return notice or Reader.instance~=reader end,'obsolete close action did not finish')
    source.showTransientInfo=show_info
    assert(Reader.instance==reader and notice==tr('The local original file is unavailable or has changed.'),
        'the obsolete close action closed the reader')
    local _,dialog=close_button(reader,false)
    UI:close(dialog)
end

file_manager()
local before=requests()
local reopen=os.getenv('WEREAD_REOPEN_LINKED_HOME')=='1'
local view,book
local function detail_action(label)
    for _,action in ipairs(assert(host._book_detail_view).data.actions) do
        if action.text==tr(label) then return action.callback end
    end
    error('missing original file action: '..label)
end
if not reopen then
    if not use_epub then
        local file=assert(io.open(path,'wb'))
        assert(file:write(('Native home original continuation on another offline page.\n\n'):rep(180)))
        assert(file:close())
    end
    local original_book={book_id=id,title=title,chapters={}}
    assert(host.library_db:putBook(original_book))
    host:showBookMenu(original_book)
    detail_action('Choose or change local original')()
    local chooser=assert(host._personal_original_attach.chooser)
    chooser:onMenuHold({path=path});assert(chooser.button_dialog).buttons[1][2].callback()
    pump(function() return host._personal_original_attach and host._personal_original_attach.dialog end,
        'the chooser rejected a readable original')
    host._personal_original_attach.dialog.ok_callback()
    pump(function() return not host._personal_original_attach end,'the original verification did not finish')
    local notice=UI:getTopmostVisibleWidget()
    if notice and notice.text then UI:close(notice) end
    detail_action('Read original file (local only, no cloud sync)')()
    local reader=loaded_original()
    reader.rolling:onGotoViewRel(1)
    reader.rolling:onGotoViewRel(1)
    assert(reader.document:getCurrentPage()==3)
    view,book=close_to_home(reader)
else
    view,book=open_home()
end
assert(book and book.title==title,'the linked original did not appear in recent reading')
assert(not host.library_db:getShelfEntry(id),'the off-shelf original became a bookshelf member')
view.on_select(book)
local reader=loaded_original()
assert(reader.document:getCurrentPage()==3,'home did not restore the independent local page')
if reopen then
    local original_host=reader.weread
    local account=original_host.settings:get('account')
    local old_close=close_button(reader,true)
    original_host.settings:set('account',{user_vid='901718',login_method='qr'})
    assert(original_host.settings:flush())
    original_host.settings:set('account',account)
    assert(original_host.settings:flush())
    old_close:onTapSelectButton()
    local settled=false
    UI:scheduleIn(.2,function() settled=true end)
    pump(function() return settled end,'obsolete account callback did not finish')
    assert(Reader.instance==reader and reader.document:getCurrentPage()==3,'the old login closed the reader')

    local original_close=close_button(reader,true)
    assert(os.rename(path,path..'.fixture'))
    local wrong_file=assert(io.open(path,'wb'))
    assert(wrong_file:write('A synthetic replacement.'));assert(wrong_file:close())
    refuse_changed_close(reader,original_close)
    assert(os.remove(path) and os.rename(path..'.fixture',path))

    view,book=close_to_home(reader)
    assert(book and book._personal_original_record)
    local owner=host.library_db:accountKey()
    switch_account('901718')
    assert(host.library_db:accountKey()~=owner)
    view.on_select(book)
    assert(not Reader.instance and not host._cached_chapter_open,'an old account row started an open')
    local _,foreign=open_home()
    assert(not foreign,'another account inherited the original recent entry')
    switch_account('900000')
    view.on_select(book)
    assert(not Reader.instance and not host._cached_chapter_open,'switching back revived an old account row')
    view,book=open_home()
    assert(book and book._personal_original_record)
    assert(os.rename(path,path..'.fixture'))
    local replacement=assert(io.open(path,'wb'))
    assert(replacement:write('An unrelated locally replaced text file.'))
    assert(replacement:close())
    local notice
    local show_info=host.showInfo
    host.showInfo=function(_,value) notice=value end
    view.on_select(book)
    pump(function() return not host._cached_chapter_open end,'stale original verification hung')
    host.showInfo=show_info
    assert(not Reader.instance and not host._book_detail_view and host.shelf_view==view
        and notice==tr('The local original file is unavailable or has changed.'),
        'the old home entry opened a replacement or sent the user to the cloud edition')
    local _,replaced=open_home()
    assert(not replaced,'the replacement was accepted in recent reading')
    assert(os.remove(path) and os.rename(path..'.fixture',path))
    local restored_view,restored=open_home()
    assert(restored and restored._personal_original_record)
    restored_view.on_select(restored)
    reader=loaded_original()
    original_host=reader.weread
    original_close=close_button(reader,true)
    assert(Original.forget(original_host,id,assert(Original.snapshot(original_host,id))))
    refuse_changed_close(reader,original_close)
    close_button(reader,false):onTapSelectButton()
    pump(function() return not Reader.instance and FM.instance and FM.instance.weread end,
        'the unlinked original did not close to the file manager')
    host=assert(FM.instance.weread)
    assert(not host.shelf_view,'the unlinked original still closed to Home')
    local _,unlinked=open_home()
    assert(not unlinked,'the unlinked original was still shown in recent reading')
else
    reader:onClose()
end
assert(requests()==before,'local original Home reading contacted the mock server')
print('PASS: offline Home recent reading opens the linked original at its saved page')
print('PASS: original quick menu closes to Home and rejects changed associations')
