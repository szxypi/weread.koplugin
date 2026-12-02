-- Browse, search, and switch verified article copies in offline native ReaderUI.
require('setupkoenv')
local home = assert(os.getenv('KO_HOME'))
G_defaults = require('luadefaults'):open()
G_reader_settings = require('luasettings'):open(home..'/settings.reader.lua')
G_reader_settings:saveSetting('extra_plugin_paths', {home..'/plugins'})
require('gettext').changeLang('zh_CN')
local Device = require('device')
require('document/canvascontext'):init(Device)
local Loader = require('pluginloader')
Loader.enabled_plugins, Loader.disabled_plugins, Loader.loaded_plugins = {}, {}, {}
for _, entry in ipairs(Loader:_discover()) do
    if entry.name == 'weread' then Loader:_load{entry} end
end
assert(#Loader.enabled_plugins == 1)
package.path = home..'/plugins/weread.koplugin/?.lua;'..package.path

local UI = require('ui/uimanager')
UI:setRunForeverMode()
local Reader = require('apps/reader/readerui')
assert(require('weread.lib.mock_environment').save{
    enabled=true,host='127.0.0.1',port=assert(tonumber(os.getenv('WEREAD_MOCK_PORT'))),
})
local Settings = require('weread.lib.settings')
local Content = require('weread.lib.content')
local Identity = require('weread.lib.mp_cache_identity')
local socket = require('socket')
local tr = require('weread.lib.i18n').tr
local Common = require('weread.ui.common')
Common.isNetworkOnline = function() return false end
Common.isNetworkConnected = Common.isNetworkOnline
Common.isNetworkLinkAvailable = Common.isNetworkOnline
local requests = 0
require('weread.lib.client').request = function()
    requests = requests + 1
    error('offline article chooser attempted HTTP')
end

local settings = Settings:new()
assert(settings.mock_endpoint, 'isolated profile required')
settings:set('account', {user_vid='900000',login_method='qr'})
settings:set('sync', {pull_on_open=false,upload_on_close=false,upload_interval_minutes=0})
settings:set('read_report', {enabled=false})
local cache = settings:get('cache')
cache.auto_prefetch_next_chapter = false
settings:set('cache', cache)

local book = {book_id='MP_WXS_990081',title='合成离线公众号'}
local a = {reviewId='offline-a',title='离线同名文章',createTime=1700000000}
local b = {reviewId='offline-b',title='离线同名文章',createTime=1800000000}
local missing = {reviewId='offline-missing',title='未下载合成文章'}
local legacy = {reviewId='offline-legacy',title='独立旧文章'}
local conflict = {reviewId='offline-conflict',title='冲突旧文章'}
local conflict_two = {reviewId='offline-conflict-2',title=conflict.title}
book.mp_articles = {a,b,missing,legacy,conflict,conflict_two}
book.cache_dir = Content.book_resolved_dir(settings,book.book_id,book)
local other = {book_id='MP_WXS_990082',title='其他合成公众号',mp_articles={a}}
other.cache_dir = Content.book_resolved_dir(settings,other.book_id,other)
settings:set('books', {[book.book_id]=book,[other.book_id]=other})
settings:flush()

local function save(owner, article, text)
    local key = assert(Identity.key(owner,article))
    local body = string.rep('<p>'..text..' visible on the native ReaderUI.</p>',100)
    local ok, path = Identity.write(owner.cache_dir,key,Content.render_mp_article_html(article,body,key,'0000000000000001'))
    assert(ok)
    return path
end
local function write(path, raw)
    local file = assert(io.open(path,'wb'))
    assert(file:write(raw))
    assert(file:close())
end
local path_a = save(book,a,'SYNTHETIC FIRST ARTICLE')
local path_b = save(book,b,'SYNTHETIC SECOND ARTICLE')
save(other,a,'SYNTHETIC OTHER PUBLIC ACCOUNT')
write(Content.mp_article_legacy_path(settings,book,legacy),'<html><body>Legacy article</body></html>')
write(Content.mp_article_legacy_path(settings,book,conflict),'<html><body>Ambiguous legacy copy</body></html>')

local function pump(predicate)
    local deadline = socket.gettime()+20
    while not predicate() do
        assert(socket.gettime()<deadline,'offline reader deadline')
        UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
    end
end
local reader = Reader:new{dimen=Device.screen:getSize(),document=require('document/documentregistry'):openDocument(path_a)}
UI:show(reader)
local host = assert(reader.weread)
assert(host:detectWeReadBook()==book.book_id and reader.document:getPageCount()>4)
while UI:getTopmostVisibleWidget() ~= reader do UI:close(assert(UI:getTopmostVisibleWidget())) end
reader.rolling:onGotoPage(4)
local page = reader:getCurrentPage()
local function same_document()
    assert(Reader.instance==reader and reader.document.file==path_a and reader:getCurrentPage()==page,
        'offline article choice lost the current page')
end
local function wait_list()
    pump(function() return host._mp_article_list_view end)
    local menu = assert(host._mp_article_list_view)
    local rows = menu.item_table
    assert(menu.subtitle==tr('Only downloaded articles') and #rows==3, 'unexpected offline rows or actions')
    assert(rows[1].text==a.title and rows[2].text==b.title and rows[3].mandatory==tr('Legacy cache'),
        'offline article identities or legacy label changed')
    return menu
end
local function quick_list()
    assert(host:onShowWeReadQuickMenu())
    local quick = assert(UI:getTopmostVisibleWidget())
    assert(not quick:getButtonById('next_chapter'))
    UI:forceRePaint()
    assert(quick:getButtonById('downloaded_articles')):onTapSelectButton()
    return wait_list()
end
local menu = quick_list()
UI:forceRePaint()
menu:onLeftButtonTap()
local filter = assert(menu._shelf_popup)
assert(#filter.buttons==3 and filter.buttons[1][1].text==tr('Find article titles'))
filter.buttons[1][1].callback()
local input = assert(menu._shelf_popup)
local stale = menu.item_table[2]
input:setInputText(legacy.title)
input.buttons[1][3].callback()
assert(#menu.item_table==1 and menu.item_table[1].text==legacy.title)
stale.callback()
same_document()
UI:close(menu)
same_document()

menu = quick_list()
local account_key = host.library_db.accountKey
host.library_db.accountKey = function() return 'different-offline-account' end
menu.item_table[2].callback()
host.library_db.accountKey = account_key
same_document()
menu:onMenuSelect(menu.item_table[1])
assert(not host._mp_article_list_view)
same_document()

menu = quick_list()
local list_page = menu.page
assert(os.rename(path_b,path_b..'.unavailable'))
menu:onMenuSelect(menu.item_table[2])
same_document()
assert(host._mp_article_list_view==menu and menu.page==list_page and UI:getTopmostVisibleWidget()~=menu)
UI:close(UI:getTopmostVisibleWidget())
assert(os.rename(path_b..'.unavailable',path_b))
UI:close(menu)

menu = quick_list()
local original = assert(io.open(path_b,'rb'))
write(path_b..'.replacement',original:read('*a'))
original:close()
assert(os.rename(path_b..'.replacement',path_b))
menu:onMenuSelect(menu.item_table[2])
same_document()
assert(host._mp_article_list_view==menu and UI:getTopmostVisibleWidget()~=menu)
UI:close(UI:getTopmostVisibleWidget())
UI:close(menu)

G_reader_settings:saveSetting('end_document_action','next_file')
host.startReaderAdjacent = function() error('article entered the ordinary chapter navigator') end
host.ensureChaptersLoaded = host.startReaderAdjacent
local catalog = host.getCachedMPArticles
host.getCachedMPArticles = function() return nil end
assert(reader.status:onEndOfBook())
assert(UI:getTopmostVisibleWidget().text==tr('No downloaded articles.') and not host._mp_article_list_view)
UI:close(UI:getTopmostVisibleWidget())
same_document()
host.getCachedMPArticles = catalog
assert(reader.status:onEndOfBook())
menu = wait_list()
menu:onMenuSelect(menu.item_table[2])
pump(function() return Reader.instance and Reader.instance~=reader and Reader.instance.document.file==path_b end)
local selected = Reader.instance
local text = selected.document:getTextFromXPointer('/html/body') or selected.document:getTextFromXPointer('/body')
assert(text and text:find('SYNTHETIC SECOND ARTICLE',1,true) and not text:find('SYNTHETIC FIRST ARTICLE',1,true))
assert(requests==0 and not selected.weread._mp_article_list_view)
selected:onClose(false)
print('PASS: native offline MP quick menu, title search, stale row and missing-cache guards, and end-of-article handoff')
os.exit(0)
