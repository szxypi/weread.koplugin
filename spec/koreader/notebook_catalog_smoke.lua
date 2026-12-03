-- Synthetic, offline native Menu + file-backed SQLite smoke test.
require('ffi').log=function() end
require('setupkoenv')
local home=assert(os.getenv('KO_HOME'))
assert(home:match('^/dev/shm/weread%-notebooks%-[%w_]+$'))
local source=assert(os.getenv('WEREAD_SOURCE'))
package.path=source..'/?.lua;'..package.path
G_defaults=require('luadefaults'):open();G_reader_settings=require('luasettings'):open(home..'/settings.reader.lua')
G_reader_settings:saveSetting('language','zh_CN');require('gettext').changeLang('zh_CN')
local Device=require('device');require('document/canvascontext'):init(Device)
local json=require('json')
local Store=require('weread.lib.notebook_catalog_store');local Catalog=require('weread.ui.notebook_catalog')
local Library=require('weread.lib.library_db');local Common=require('weread.ui.common')
local account='900000';local scope={vid=account,epoch=1}
local settings={data_dir=home,get=function(_self,key) if key=='account' then return {user_vid=account} end end,
    get_auth_scope=function() return scope end,auth_scope_matches=function(_self,value) return value==scope end}
local library=Library:new(settings)
local codec={json_encode=function(_self,v) return json.encode(v) end,json_decode=function(_self,v) return json.decode(v) end}
local store=Store:new(library,codec,library:accountKey())
local input={schema=1,fetched_at=1000,books={
    {bookId='900001',title='合成书籍',author='合成作者',noteCount=2,reviewCount=1,bookmarkCount=3},
    {bookId='900003',title='旧书签',author='另一作者',bookmarkCount=1},
    {bookId='900004',title='无数量',author='合成作者'},
}}
assert(arg[1]=='live' or arg[1]=='reopen')
if arg[1]=='live' then assert(store:write(input)) end
local loaded=assert(store:read());assert(loaded.books[1].title=='合成书籍')
account='900002';assert(not store:read() and not store:write(input),'stale account accessed cache')
local other=Store:new(library,codec,library:accountKey());assert(not other:read(),'accounts shared cache')
account='900000';assert(store:read().books[1].noteCount==2,'original cache lost')
local host={settings=settings,library_db=library,client=codec,ui={},showList=Common.showList}
host.closeWeReadUI=function(self) Catalog.cancel(self);self.discovery_epoch=(self.discovery_epoch or 0)+1 end
host.isNetworkOnline=function() return false end
host.showInfo=function(_self,message) error(message) end
host.cancelMyCloudMarks=function(self) self._my_marks_owner=nil end
host.showMyCloudThoughts=function(self,id,options)
    assert(id=='900001' and options.current())
    self._my_marks_owner={};options.on_open(self._my_marks_owner)
end
assert(Catalog.show(host));local menu=assert(host._notebook_menu)
local UI,socket=require('ui/uimanager'),require('socket')
host.showInputDialog=function(_self,widget) UI:show(widget) end
local deadline=socket.gettime()+15
while host._notebook_owner.context do
    assert(socket.gettime()<deadline,'local notebook read timed out')
    UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
end
local function row(label)
    for _,item in ipairs(menu.item_table) do if item.text==label then return item end end
    error('missing notebook menu row: '..label)
end
local function select_filter(label)
    menu:onMenuSelect(row('按笔记类型筛选'))
    local popup=assert(menu._shelf_popup)
    for _,buttons in ipairs(popup.buttons) do
        if buttons[1].text==label then buttons[1].callback();return end
    end
    error('missing notebook category: '..label)
end
local function ids()
    local result={}
    for _,item in ipairs(menu.item_table) do if item.notebook_id then result[#result+1]=item.notebook_id end end
    return table.concat(result,',')
end
select_filter('有书签')
assert(ids()=='900001,900003','missing counts or bookmark results changed')
menu:onMenuSelect(row('搜索笔记本'))
local input_dialog=assert(menu._shelf_popup)
input_dialog:setInputText('另一作者');input_dialog.buttons[1][2].callback()
assert(ids()=='900003','category and offline search did not intersect')
select_filter('有划线')
assert(ids()=='' and row('没有匹配的笔记本。'))
menu:onMenuSelect(row('搜索笔记本'));assert(menu._shelf_popup).buttons[1][1].callback()
select_filter('有想法或点评')
assert(ids()=='900001')
select_filter('全部')
assert(ids()=='900001,900003,900004')
menu:onMenuSelect(row('合成书籍'))
local dialog=assert(menu._shelf_popup);assert(#dialog.buttons==3);dialog.buttons[2][1].callback()
assert(host._my_marks_owner and not menu._shelf_popup);Catalog.cancel(host)
assert(not host._notebook_menu and not host._my_marks_owner)
local reopened=Store:new(library,codec,library:accountKey()):read();assert(reopened.books[1].bookId=='900001')
print('PASS: real KOReader native menu and SQLite account isolation: '..arg[1])
