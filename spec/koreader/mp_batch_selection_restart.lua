-- Start/continue the same confirmed selection in separate packaged processes.
require('setupkoenv')
local home=assert(os.getenv('KO_HOME'))
local phase=assert(arg[1])
G_defaults=require('luadefaults'):open()
G_reader_settings=require('luasettings'):open(home..'/settings.reader.lua')
G_reader_settings:saveSetting('extra_plugin_paths',{home..'/plugins'})
G_reader_settings:saveSetting('language','zh_CN')
package.path=home..'/plugins/weread.koplugin/?.lua;'..package.path
require('gettext').changeLang('zh_CN')
require('document/canvascontext'):init(require('device'))
local loader=require('pluginloader')
loader.enabled_plugins,loader.disabled_plugins,loader.loaded_plugins={},{},{}
for _,entry in ipairs(loader:_discover()) do if entry.name=='weread' then loader:_load{entry} end end
assert(#loader.enabled_plugins==1)
local UI=require('ui/uimanager')
UI:setRunForeverMode();UI:setInputTimeout(0)
local enabled=phase=='start'
local FM=require('apps/filemanager/filemanager')
FM:showFiles(home)
local host=assert(FM.instance.weread)
local function online() return enabled end
host.isNetworkConnected,host.isNetworkOnline=online,online
local settings,library=host.settings,host.library_db
assert(settings.mock_endpoint and settings.data_dir:match('/weread%-mock$'))
local function login(vid)
    local qr=require('weread.lib.qr_login'):new({},host.client,settings)
    qr.login_cookies={wr_fp='1234567890'}
    qr:_complete_protocol({succeed=true,webLoginVid=vid,accessToken='mock-web-access'},qr.generation)
    host:onWeReadAccountChanged()
end
if phase=='start' then login('900000') end
assert(settings:get_auth_scope().vid=='900000' and settings:is_cookie_configured())
local http,socket=require('socket.http'),require('socket')
local Util=require('weread.lib.plugin_util')
local tr,T=Util.tr,Util.T
local Identity=require('weread.lib.mp_cache_identity')
local Selection=require('weread.lib.mp_batch_selection')
local records=require('weread.lib.mp_saved_article_store')
local Stamp=require('weread.ui.cached_chapter_open').stamp
local channel={book_id='MP_WXS_9001209',title='合成续传公众号',cache_dir=settings.data_dir..'/mp-restart-selection'}
local first={reviewId='cache-fixture-a/b',title='原有正文'}
local second={reviewId='cache-fixture-a_b',title='先完成正文'}
local third={reviewId='cache-fixture-c',title='待继续正文'}
local articles={first,second,third}
local account=library:accountKey()
local plan=assert(Selection.new(library,account,channel.book_id,channel.cache_dir))
local function path(article)
    local key=assert(Identity.key(channel,article))
    if Identity.valid(channel.cache_dir,key) then return Identity.path(channel.cache_dir,key) end
end
local function pump(check)
    local deadline=socket.gettime()+30
    while not check() do
        UI:setInputTimeout(0);UI:handleInput()
        assert(socket.gettime()<deadline,'native article selection timed out');socket.sleep(.01)
    end
end
local function count(route)
    local body,status=http.request(settings.mock_endpoint..'/__state');assert(status==200)
    local total=0
    for _,row in ipairs(host.client:json_decode(body).totals) do if row.path==route then total=total+row.count end end
    return total
end
local function choose(book,rows)
    host:closeWeReadUI()
    local source=assert(host:showMPArticleList(book,rows))
    source:onLeftButtonTap()
    local filter=assert(source._shelf_popup)
    for _,row in ipairs(filter.buttons) do
        if row[1].text==tr('Save articles for offline reading') then
            row[1].callback();return assert(source._shelf_popup),source
        end
    end
    error('article batch menu unavailable')
end
local function confirm(menu)
    menu:onLeftButtonTap()
    local dialog=assert(menu._shelf_popup)
    dialog.ok_callback()
end
local function dismiss()
    local top=assert(UI:getTopmostVisibleWidget())
    local message=top.text
    UI:close(top)
    return message
end
local function selected(menu)
    local n=0
    for _,item in ipairs(menu.item_table) do if item.selected then n=n+1 end end
    return n
end
local route='/web/mp/content'
local before,writes=count(route),count('/web/book/read')
if phase=='start' then
    assert(plan:read()==nil and before==0)
    assert(require('weread.lib.content').save_mp_article_html(settings,channel,first,'<p>原有正文</p>'))
    local picker=choose(channel,articles)
    for index=2,4 do picker:onMenuSelect(picker.item_table[index]) end
    confirm(picker)
    pump(function() return path(second) and host._mp_batch_download and host._mp_batch_download.next end)
    assert(count(route)==1 and not path(third) and #assert(plan:read()).keys==3)
    print('PASS: app exits with three registered article identities after saving two articles')
    os.exit(0)
end
if phase=='continue' then
    assert(before==1 and path(first) and path(second) and not path(third))
    local first_stamp,second_stamp=Stamp(path(first)),Stamp(path(second))
    assert(first_stamp and second_stamp)
    local original_account,original_cookies=settings:get('account'),settings:get('cookies')
    settings:set('account',{user_vid='900111',name='Synthetic alternate account'})
    settings:set('cookies',{});assert(settings:flush());host:onWeReadAccountChanged()
    assert(not plan:lock() and selected(choose(channel,articles))==0)
    settings:set('account',original_account);settings:set('cookies',original_cookies)
    assert(settings:flush());host:onWeReadAccountChanged()
    local missing=choose(channel,{first,second})
    assert(selected(missing)==0)
    missing:onLeftButtonTap()
    assert(dismiss()==tr('Previous selection is unavailable in this list. Clear the title search or discard the selection.'))
    local moved={book_id=channel.book_id,title=channel.title,cache_dir=channel.cache_dir..'-moved'}
    local other=choose(moved,articles)
    assert(selected(other)==0 and other.item_table[2].text==tr('Discard previous article selection'))
    local picker=choose(channel,{third,first,second})
    assert(selected(picker)==3 and picker.item_table[1].text==T(tr('Continue saving selected articles (%1)'),3))
    confirm(picker)
    assert(not host._mp_batch_download and count(route)==before)
    dismiss()
    enabled=true
    assert(not host._mp_batch_download and count(route)==before)
    local held=assert(plan:lock())
    confirm(picker)
    assert(dismiss()==tr('Could not update the saved article selection. Reopen the list and try again.'))
    held:release()
    assert(not host._mp_batch_download and count(route)==before)
    held=assert(plan:lock())
    local prior=assert(plan:read());assert(plan:replace(held,prior,prior.keys));held:release()
    confirm(picker)
    assert(dismiss()==tr('Could not update the saved article selection. Reopen the list and try again.'))
    local source;picker,source=choose(channel,{third,first,second})
    confirm(picker)
    pump(function() return not host._mp_batch_download end)
    assert(dismiss():find('3/3',1,true) and source._shelf_popup==nil)
    assert(count(route)==before+1 and path(third) and Stamp(path(first))==first_stamp and Stamp(path(second))==second_stamp)
    local pending=assert(plan:read());assert(not pending.keys and not pending.target)
    assert(#assert(records.list(library,account,channel.book_id))[channel.book_id].articles==3)
elseif phase=='finished' then
    assert(before==2 and selected(choose(channel,articles))==0 and not assert(plan:read()).keys)
    host:closeWeReadUI()
    local lease=assert(plan:lock())
    assert(plan:replace(lease,assert(plan:read()),{Identity.key(channel,third)}));lease:release()
    local picker,source=choose(channel,{first})
    picker:onMenuSelect(picker.item_table[3]);picker:onLeftButtonTap()
    local confirmation=assert(picker._shelf_popup)
    assert(confirmation.text==T(tr('Replace the previous article selection and save %1 articles for offline reading?'),1))
    enabled=true;confirmation.ok_callback()
    pump(function() return not host._mp_batch_download end)
    assert(dismiss():find('1/1',1,true) and source._shelf_popup==nil and count(route)==before)
    -- A confirmed discard removes the old selection even when a member vanished.
    host:closeWeReadUI()
    lease=assert(plan:lock())
    local saved=assert(plan:replace(lease,assert(plan:read()),{Identity.key(channel,third)}));lease:release()
    picker=choose(channel,{first})
    assert(selected(picker)==0 and picker.item_table[2].text==tr('Discard previous article selection'))
    picker:onMenuSelect(picker.item_table[2]);assert(picker._shelf_popup).ok_callback()
    local cleared=assert(plan:read())
    assert(not cleared.keys and not cleared.target and cleared.revision==saved.revision+1 and #picker.item_table==2)
    assert(path(first) and path(second) and path(third) and count(route)==before)
else error('unknown article batch validation phase') end
assert(writes==count('/web/book/read'),'batch wrote cloud reading progress')
print('PASS: fresh app process verified article selection '..phase)
