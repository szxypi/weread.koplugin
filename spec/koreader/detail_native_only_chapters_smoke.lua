-- A native-only login can still browse ordinary EPUBs downloaded earlier.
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
local FM=require('apps/filemanager/filemanager')
local Reader=require('apps/reader/readerui')
local Content=require('weread.lib.content')
local Identity=require('weread.lib.book_file_identity')
local Alternative=require('weread.lib.native_read_access')
local Source=require('weread.lib.shelf_source')
local tr=require('weread.lib.i18n').tr
local socket=require('socket')
UI:setRunForeverMode()
UI:setInputTimeout(0)
FM:showFiles(home)
local host=assert(FM.instance.weread)
assert(host.settings.mock_endpoint and host.settings.mock_endpoint:match('^http://127%.0%.0%.1:%d+$'))
host.isNetworkOnline=function() return false end
host.isNetworkConnected=host.isNetworkOnline
local marker=home..'/unexpected-http'
local Client=require('weread.lib.client')
function Client:request()
    local file=assert(io.open(marker,'wb'));file:close()
    error('offline test attempted HTTP',0)
end
local function pump(predicate)
    local deadline=socket.gettime()+12
    repeat
        UI:shiftScheduledTasksBy(-1e9)
        UI:setInputTimeout(0)
        UI:handleInput()
        if predicate() then return end
        assert(socket.gettime()<deadline,'native-only detail catalog deadline')
        socket.sleep(.01)
    until false
end

local settings,library=host.settings,host.library_db
settings:set('account',{user_vid='900000',name='Synthetic offline reader'})
settings:set('cookies',{})
settings:set('auth_epoch',1)
settings:set('read_report',{enabled=false})
settings:flush()
local scope=assert(settings:get_auth_scope())
local credentials=require('weread.lib.native_credentials'):new(settings)
local _,revision=credentials:read()
assert(credentials:save({vid=scope.vid,accessToken='synthetic-native-access',refreshToken='synthetic-native-refresh',
    deviceId='eink334691225'..string.rep('1',19)},scope,revision,1))
assert(Alternative.capture(settings) and not Source.web_access(settings))

local book={book_id='900001',bookVersion=7,title='合成离线章节',_library_account_key=library:accountKey()}
local chapter={chapterUid='4',title='合成离线正文',wordCount=4000}
local body='<html><body>'..string.rep('<p>只从本机读取已保存的合成正文。</p>',200)..'</body></html>'
local function download(target)
    local path=assert(Content.save_chapter_epub(settings,target,chapter,body,{},nil,Identity.capture(target)))
    assert(settings:record_download(target.book_id,target,{cached_file=path,cached_chapters={['4']=path}}))
    return path
end
local path=download(book)
assert(not library:getChapters(book.book_id) and not io.open(Content.catalog_cache_path(settings,book),'rb'))

local notice
host.showInfo=function(_,text) notice=text end
local function footer(target)
    notice=nil
    local detail=assert(host:showBookMenu(target or book))
    local select
    for _,button in ipairs(detail._footer_actions) do
        if button.text==tr('☷ Chapter list') then select=button.callback;break end
    end
    assert(select,'detail did not expose its chapter list')
    return detail,select
end
local function downloaded()
    pump(function() return host._saved_chapter_menu or notice end)
    local menu=assert(host._saved_chapter_menu,notice or 'ordinary EPUB fallback did not appear')
    assert(#menu.item_table==1 and menu.item_table[1].chapter_id=='4'
        and menu.item_table[1].text:find(chapter.title,1,true), 'fallback presented a wrong chapter')
    return menu
end
local detail,select=footer()
select()
local menu=downloaded()
UI:close(menu)
assert(host._book_detail_view==detail and not host._saved_chapter_menu)
UI:close(detail)

-- Without a cloud catalog, a combined archive supplies its own spine order.
local combined={book_id='900003',bookVersion=7,title='合成离线整书',_library_account_key=library:accountKey()}
local first={chapterUid='15',title='合成合并首章',wordCount=4000}
local full=assert(Content.save_book_epub(settings,combined,{first,chapter},
    {['15']=body,['4']=body},'full',{},nil,nil,Identity.capture(combined)))
assert(settings:record_download(combined.book_id,combined,{cached_full_book=full,cached_file=full}))
detail,select=footer(combined)
select()
pump(function() return host._saved_chapter_menu or notice end)
menu=assert(host._saved_chapter_menu,notice)
assert(#menu.item_table==2 and menu.item_table[1].chapter_id=='15' and menu.item_table[2].chapter_id=='4'
    and menu.item_table[1].text:find(first.title,1,true), 'combined EPUB did not supply its saved order and title')
UI:close(menu)
UI:close(detail)

-- Closing the owning detail also cancels a native scan before any fallback.
detail,select=footer()
select()
assert(host._native_direct_reading and host._native_direct_worker.job)
UI:close(detail)
assert(not host._native_direct_reading and not host._native_direct_worker.job and not host._saved_chapter_load)
select()
assert(not host._native_direct_reading and not host._saved_chapter_load and not notice)

local foreign={book_id='900002',title='另一个账号的合成书',_library_account_key='different-account'}
download(foreign)
detail,select=footer(foreign)
select()
pump(function() return notice or host._saved_chapter_menu end)
local native_unavailable=tr('No usable saved E-Ink chapters for this book and account. Existing files are kept.')
assert(not host._saved_chapter_menu and notice==native_unavailable,'a different account supplied the fallback')
UI:close(detail)

local saved_path=path..'.saved'
assert(os.rename(path,saved_path))
detail,select=footer()
select()
pump(function() return notice or host._saved_chapter_menu end)
assert(not host._saved_chapter_menu and notice==native_unavailable,'a missing EPUB suppressed the original notice')
assert(os.rename(saved_path,path))
UI:close(detail)

-- The Web-authorized detail uses the same local list when disconnected.
settings:set('cookies',{wr_vid='900000',wr_skey='XXXofflineCookie',wr_rt='XXXofflineRefresh'});settings:flush()
assert(Source.web_access(settings))
detail,select=footer()
select()
menu=downloaded()
UI:close(menu)
UI:close(detail)
settings:set('cookies',{});settings:flush()

local _,read_saved=footer()
read_saved()
menu=downloaded()
menu:onMenuSelect(menu.item_table[1])
pump(function() return Reader.instance and Reader.instance.document.file==path end)
assert(Reader.instance.document:getPageCount()>1)
assert(not io.open(marker,'rb'),'offline chapter browsing made an HTTP request')
print('PASS: native-only detail restored separate and combined EPUB chapters; ownership, cancellation and zero HTTP verified')
