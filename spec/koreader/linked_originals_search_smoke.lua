-- Search account-local original files with a packaged KOReader plugin offline.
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
FM:showFiles(home)
local host=assert(FM.instance.weread)
local settings,library=host.settings,host.library_db
local Original=require('weread.lib.personal_original')
local Upload=require('weread.lib.personal_upload')
local tr=require('weread.lib.i18n').tr
local socket=require('socket')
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

host.isNetworkConnected=function() return false end
host.isNetworkOnline=host.isNetworkConnected
local baseline=requests()
local function switch_account(vid)
    settings:set('account',{user_vid=vid,login_method='qr'})
    settings:set('cookies',{})
    assert(settings:flush())
end
switch_account('901710')
local owner=library:accountKey()
local book_id='CB_SearchSpecial'
local function fixture(filename)
    local path=home..'/'..filename
    local file=assert(io.open(path,'wb'))
    assert(file:write(('Original search fixture in the native reader.\n\n'):rep(160)))
    assert(file:close())
    return path
end
local function link(id,title,path)
    assert(Original.remember(host,id,assert(Upload.capture(path))))
    assert(library:putBook{book_id=id,title=title})
end
local shared=fixture('SharedSearchFixture.txt')
for index=1,25 do link(('CB_SearchPage%02d'):format(index),('Batch example %02d'):format(index),shared) end
local path=fixture('本机Ｆｉｌｅ.txt')
link(book_id,'ＫＯＲＥＡＤＥＲ 测试原书 Alpha',path)
local missing=fixture('MissingSearchFixture.txt')
link('CB_SearchUnavailable','Missing search title',missing)
assert(os.remove(missing))

local view,menu
local function browse()
    require('weread.ui.download_library').show(host)
    pump(function() return host.shelf_view and host.shelf_view._discovery_tab=='downloads'
        and not host._download_library_job end,'download inventory did not open')
    view=host.shelf_view
    view.on_settings()
    local preferences=assert(view._shelf_popup)
    for _,row in ipairs(preferences.buttons) do
        if row[1].text==tr('Linked local originals') then row[1].callback();break end
    end
    pump(function() return view._shelf_popup and view._shelf_popup~=preferences and not host._cached_chapter_open end,
        'linked local originals did not open')
    menu=view._shelf_popup
end
local function select(accept)
    for index,row in ipairs(menu.item_table) do
        if accept(row) then
            local page=menu:getPageNumber(index)
            if menu.page~=page then menu:onGotoPage(page) end
            menu:onMenuSelect(row)
            pump(function() return not host._cached_chapter_open end,'local original action did not finish')
            return row
        end
    end
    error('local original row not found')
end
local function prompt(before)
    UI:forceRePaint()
    assert(menu:onLeftButtonTap())
    local dialog=assert(menu._shelf_popup)
    assert(dialog.title==tr('Find linked local originals') and dialog:getInputText()==before,
        'search prompt did not restore its query')
    return dialog
end
local function submit(previous,value,button)
    local dialog=prompt(previous)
    if value then dialog:setInputText(value) end
    dialog.buttons[1][button or 2].callback()
    pump(function() return not menu._shelf_popup and not host._cached_chapter_open end,'local original search did not finish')
end
local function single_match()
    assert(#menu.item_table==1 and menu.item_table[1].entry.book_id==book_id,'search did not find the expected original')
end
local function close_recovery(title,saved_path)
    local details=assert(menu._shelf_popup,'no local original recovery details')
    assert(details.title==title and details.text:find(saved_path,1,true)
        and details.text:find(tr('Move the original file back to this location and select it again. If you replaced the file, link it again from the book details.'),1,true),
        'recovery details omitted the registered location or next action')
    UI:forceRePaint()
    UI:close(details)
    assert(not menu._shelf_popup and view._shelf_popup==menu and not host.ui.document,
        'recovery details did not return to the original list')
end

browse()
assert(#menu.item_table==21 and menu.item_table[1].entry.book_id=='CB_SearchPage01')
local initial_items=menu.item_table
local first_row=initial_items[1]
menu:onGotoPage(2)
local unfiltered=menu.page
assert(unfiltered==2,'fixture did not fill a second visible page')
menu:onMenuSelect(first_row)
assert(not host._cached_chapter_open and not host.ui.document,'a hidden row began opening a local original')

menu:onFirstPage()
menu:onMenuSelect(first_row)
assert(host._cached_chapter_open,'visible local original did not start verification')
menu:onNextPage()
assert(not host._cached_chapter_open,'turning the page did not cancel the old file verification')
menu:onPrevPage()
assert(menu.page==1 and not host._cached_chapter_open and not host.ui.document,
    'returning to the previous page revived the canceled file verification')
menu:onNextPage()

local pending_search=prompt('')
pending_search:setInputText('BATCH example')
pending_search.buttons[1][2].callback()
assert(host._cached_chapter_open,'search did not begin checking local originals')
menu:onFirstPage()
assert(not host._cached_chapter_open and menu.item_table==initial_items and menu.page==1,
    'a pending search survived navigation to another page')
menu:onGotoPage(unfiltered)

submit('',' ＫＯＲＥＡＤＥＲ file　')
single_match()
submit('ＫＯＲＥＡＤＥＲ file','discard this query',3)
single_match()
submit('ＫＯＲＥＡＤＥＲ file','cb_searchspecial')
single_match()
local stale_row=menu.item_table[1]
submit('cb_searchspecial','missing search title')
assert(#menu.item_table==1 and menu.item_table[1].entry and menu.item_table[1].entry.book_id=='CB_SearchUnavailable'
    and menu.item_table[1].mandatory==tr('Unavailable'),'search did not surface the missing original')
select(function(row) return row.entry and row.entry.book_id=='CB_SearchUnavailable' end)
close_recovery('Missing search title',missing)
assert(Original.snapshot(host,'CB_SearchUnavailable').path==missing and not Original.resolve(host,'CB_SearchUnavailable'),
    'unavailable original guidance modified the saved association')
menu:onMenuSelect(stale_row)
assert(not host._cached_chapter_open and not host.ui.document,'a retired search row opened the book')
submit('missing search title','BATCH example')
assert(#menu.item_table==21 and menu.item_table[1].entry.book_id=='CB_SearchPage01')
local first_batch=menu.item_table
local more=first_batch[#first_batch]
assert(more.text==tr('More results'))
local more_page=menu:getPageNumber(#first_batch)
assert(more_page>1,'the fixture did not put the batch control on a later page')
menu:onGotoPage(more_page)
menu:onMenuSelect(more)
assert(host._cached_chapter_open,'the next batch did not start loading')
menu:onFirstPage()
assert(not host._cached_chapter_open and menu.item_table==first_batch and menu.page==1,
    'a pending batch survived navigation to another page')
select(function(row) return row.text==tr('More results') end)
assert(#menu.item_table==6 and menu.item_table[2].entry.book_id=='CB_SearchPage21'
    and menu.item_table[6].entry.book_id=='CB_SearchPage25','result paging omitted or duplicated matches')
select(function(row) return row.text==tr('Previous results') end)
assert(#menu.item_table==21 and menu.item_table[1].entry.book_id=='CB_SearchPage01')
submit('BATCH example',nil,1)
assert(menu.page==unfiltered and menu.item_table[1].entry.book_id=='CB_SearchPage01','clear lost the original browse position')

local retired=prompt('')
retired:setInputText('file')
switch_account('901711')
assert(library:accountKey()~=owner and not Original.list(host,owner,nil,'file'))
retired.buttons[1][2].callback()
assert(menu._shelf_popup==retired and not host._cached_chapter_open,'a previous account could run a queued search')
switch_account('901710')
retired.buttons[1][2].callback()
assert(menu._shelf_popup==retired and not host._cached_chapter_open,'returning to an account revived its old search prompt')
UI:close(menu)
browse()
submit('','本机file')
single_match()
local parked=path..'.fixture'
assert(os.rename(path,parked))
select(function(row) return row.entry and row.entry.book_id==book_id end)
close_recovery('ＫＯＲＥＡＤＥＲ 测试原书 Alpha',path)
assert(os.rename(parked,path))
select(function(row) return row.entry and row.entry.book_id==book_id end)
local Reader=require('apps/reader/readerui')
pump(function() return Reader.instance and Reader.instance.weread and Reader.instance.document.file==path end,
    'matched local original did not open in the native reader')
local reader=Reader.instance
assert(reader.weread._personal_original_local_only==path and not reader.weread:detectWeReadBook(),
    'matched original acquired a cloud book identity')
assert(requests()==baseline,'local original search or reading made a network request')
reader:onClose()
print('PASS: offline linked original search, recovery, exact restore, paging and account guards in native KOReader')
