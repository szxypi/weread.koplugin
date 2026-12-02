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
local Upload=require('weread.lib.personal_upload')
local tr=require('weread.lib.i18n').tr
local socket=require('socket')
local path=home..'/HomeOriginal.txt'
local id='CB_HomeOriginal'
local title='离线首页原文件'
local host
local function file_manager()
    FM:showFiles(home)
    host=assert(FM.instance.weread)
    host.isNetworkConnected=function() return false end
    host.isNetworkOnline=host.isNetworkConnected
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
local function open_home()
    local previous=host.shelf_view
    host:openCachedHome()
    pump(function()
        return host.shelf_view and host.shelf_view~=previous and host.shelf_view._discovery_tab=='home'
    end,'saved home did not open')
    local view=host.shelf_view
    for _,book in ipairs(view.books) do
        if book.book_id==id or book.bookId==id then return view,book end
    end
    return view
end
local function loaded_original()
    pump(function() return Reader.instance and Reader.instance.weread and Reader.instance.document.file==path end,
        'the native reader did not open the linked original')
    local reader=Reader.instance
    assert(reader.weread._personal_original_local_only==path and not reader.weread:detectWeReadBook(),
        'the original acquired a cloud book identity')
    return reader
end

file_manager()
local before=requests()
local reopen=os.getenv('WEREAD_REOPEN_LINKED_HOME')=='1'
if not reopen then
    local file=assert(io.open(path,'wb'))
    assert(file:write(('Native home original continuation on another offline page.\n\n'):rep(180)))
    assert(file:close())
    assert(Original.remember(host,id,assert(Upload.capture(path))))
    local book={book_id=id,title=title,chapters={}}
    assert(host.library_db:putBook(book))
    host:showBookMenu(book)
    local detail=assert(host._book_detail_view)
    local open
    for _,action in ipairs(detail.data.actions) do
        if action.text==tr('Read original file (local only, no cloud sync)') then open=action.callback;break end
    end
    assert(open,'the detail view did not offer the linked original')
    open()
    local reader=loaded_original()
    reader.rolling:onGotoViewRel(1)
    reader.rolling:onGotoViewRel(1)
    assert(reader.document:getCurrentPage()==3)
    reader:onClose()
    file_manager()
end
local view,book=open_home()
assert(book and book.title==title,'the linked original did not appear in recent reading')
assert(not host.library_db:getShelfEntry(id),'the off-shelf original became a bookshelf member')
view.on_select(book)
local reader=loaded_original()
assert(reader.document:getCurrentPage()==3,'home did not restore the independent local page')
reader:onClose()
if reopen then
    file_manager()
    view,book=open_home()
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
    local _,restored=open_home()
    assert(restored and restored._personal_original_record)
    assert(Original.forget(host,id,assert(Original.snapshot(host,id))))
    local _,unlinked=open_home()
    assert(not unlinked,'the unlinked original was still shown in recent reading')
end
assert(requests()==before,'local original Home reading contacted the mock server')
print('PASS: offline Home recent reading opens the linked original at its saved page')
