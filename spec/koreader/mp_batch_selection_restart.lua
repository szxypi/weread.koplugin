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
if phase=='queue' then
    local vid='900000'
    assert(settings:update_auth({account={user_vid=vid,name='Synthetic offline fixture',login_method='qr'},
        cookies={wr_vid = vid,wr_skey = 'mock-web-access',wr_fp = '1234567890'}},{replace_cookies=true}))
    host:onWeReadAccountChanged()
end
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
local function filter_action(menu,label)
    menu:onLeftButtonTap()
    local filter=assert(menu._shelf_popup)
    for _,row in ipairs(filter.buttons) do
        if row[1].text==label then
            assert(row[1].enabled~=false,'article filter action disabled: '..label)
            return row[1].callback()
        end
    end
    error('article filter action unavailable: '..label)
end
local function find_titles(menu,value)
    filter_action(menu,tr('Find article titles'))
    local dialog=assert(menu._shelf_popup)
    dialog:setInputText(value);dialog.buttons[1][3].callback()
end
local function choose(book,rows,query)
    host:closeWeReadUI()
    local source=assert(host:showMPArticleList(book,rows))
    if query then find_titles(source,query) end
    filter_action(source,tr('Save articles for offline reading'))
    return assert(source._shelf_popup),source
end
local function confirmation(menu)
    filter_action(menu,menu.item_table[1].text)
    return assert(menu._shelf_popup)
end
local function confirm(menu)
    return confirmation(menu).ok_callback()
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
local Popup=require('weread.ui.shelf_popup')
local function saved_catalog(rows)
    host:rememberMPAccount(channel)
    host:cacheMPArticles(channel.book_id,rows)
end
local function from_saved_catalog()
    host:closeWeReadUI()
    assert(not enabled and host:fetchMPArticles(channel)==false)
    local source=assert(host._mp_article_list_view)
    dismiss()
    filter_action(source,tr('Save articles for offline reading'))
    return assert(source._shelf_popup),source
end
local function select_articles(menu,selected_articles)
    local remaining={}
    for _,article in ipairs(selected_articles) do remaining[Identity.key(channel,article)]=true end
    for _,row in ipairs(menu.item_table) do
        if row.key and remaining[row.key] then menu:onMenuSelect(row);remaining[row.key]=nil end
    end
    assert(next(remaining)==nil)
end
if phase=='queue' then
    assert(before==0 and plan:read()==nil)
    saved_catalog(articles)
    local picker=from_saved_catalog()
    select_articles(picker,{first})
    local cancelled=confirmation(picker)
    Popup.close(picker)
    cancelled.ok_callback()
    assert(plan:read()==nil and selected(picker)==1)
    confirm(picker)
    local first_plan=assert(plan:read(),'saving a selection while offline did not create a task')
    assert(#first_plan.keys==1 and first_plan.keys[1]==Identity.key(channel,first)
        and not host._mp_batch_download and not path(first) and count(route)==before)
    dismiss()
    select_articles(picker,{third})
    local queued=confirmation(picker)
    assert(queued.text==T(tr('Replace the previous selection and save %1 articles for later?'),2))
    enabled=true
    queued.ok_callback()
    enabled=false
    local pending=assert(plan:read(),'offline confirmation did not save an article selection')
    assert(pending.keys[1]==Identity.key(channel,first) and pending.keys[2]==Identity.key(channel,third) and #pending.keys==2
        and not host._mp_batch_download and not path(first) and not path(third) and count(route)==before,
        'reconnection while confirming the offline action started a download')
    dismiss()
    assert(selected(picker)==2 and picker.item_table[2].text==tr('Discard previous article selection'))
    confirm(picker)
    dismiss()
    assert(plan:read().revision==pending.revision)
    select_articles(picker,{first,second})
    local replacement=confirmation(picker)
    assert(replacement.text==T(tr('Replace the previous selection and save %1 articles for later?'),2))
    Popup.close(picker)
    replacement.ok_callback()
    assert(plan:read().revision==pending.revision and plan:read().keys[1]==pending.keys[1])
    local stale=confirmation(picker)
    host:cacheMPArticles(channel.book_id,{first,second})
    stale.ok_callback()
    assert(not host._mp_batch_download and plan:read().revision==pending.revision and not picker._shelf_popup
        and dismiss()==tr('Could not update the saved article selection. Reopen the list and try again.'))
    saved_catalog(articles)
    print('PASS: selected cached catalog articles queued without requests, including after reconnecting while confirming')
    os.exit(0)
end
if phase=='resume_queued' then
    local pending=assert(plan:read())
    assert(#pending.keys==2 and pending.keys[1]==Identity.key(channel,first) and pending.keys[2]==Identity.key(channel,third)
        and before==0 and not path(first) and not path(third))
    saved_catalog({first,second})
    local missing=from_saved_catalog()
    assert(selected(missing)==0)
    filter_action(missing,missing.item_table[1].text)
    assert(dismiss()==tr('Previous selection could not be restored. Refresh the article list or discard the selection.'))
    assert(plan:read().revision==pending.revision and count(route)==before)
    saved_catalog({first,second,third,first})
    local ambiguous=from_saved_catalog()
    assert(selected(ambiguous)==0 and ambiguous.item_table[3].select_enabled==false)
    ambiguous:onMenuSelect(ambiguous.item_table[3])
    assert(selected(ambiguous)==0 and plan:read().revision==pending.revision and count(route)==before)
    saved_catalog({third,second,first})
    local changed_account=from_saved_catalog()
    select_articles(changed_account,{first,second})
    local stale=confirmation(changed_account)
    local original_account,original_cookies=settings:get('account'),settings:get('cookies')
    settings:set('account',{user_vid='900111',name='Synthetic alternate account'})
    settings:set('cookies',{});assert(settings:flush());host:onWeReadAccountChanged()
    stale.ok_callback()
    assert(not plan:lock() and not host._mp_batch_download)
    settings:set('account',original_account);settings:set('cookies',original_cookies)
    assert(settings:flush());host:onWeReadAccountChanged()
    local picker=from_saved_catalog()
    assert(selected(picker)==2 and plan:read().revision==pending.revision)
    enabled=true
    host:onNetworkConnected()
    assert(not host._mp_batch_download and count(route)==before)
    confirm(picker)
    pump(function() return host.mp_download_job~=nil end)
    assert(host.mp_download_job.input.key==pending.keys[1],'a refreshed catalog changed the saved queue order')
    pump(function() return not host._mp_batch_download end)
    assert(dismiss():find('2/2',1,true) and count(route)==before+2 and path(first) and path(third) and not path(second))
    assert(not assert(plan:read()).keys and writes==count('/web/book/read'))
    print('PASS: reopened account-scoped queue required manual continuation and downloaded the original selection in order')
    os.exit(0)
end
if phase=='queued_finished' then
    assert(before==2 and path(first) and path(third) and not path(second)
        and selected(from_saved_catalog())==0 and not assert(plan:read()).keys)
    print('PASS: completed offline queue was cleared and its saved articles survived reopening')
    os.exit(0)
end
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
    filter_action(missing,missing.item_table[1].text)
    assert(dismiss()==tr('Previous selection could not be restored. Refresh the article list or discard the selection.'))
    local moved={book_id=channel.book_id,title=channel.title,cache_dir=channel.cache_dir..'-moved'}
    local other=choose(moved,articles)
    assert(selected(other)==0 and other.item_table[2].text==tr('Discard previous article selection'))
    local no_match=choose(channel,articles,'无匹配文章')
    assert(no_match.item_table[3].text==tr('No matching articles.')
        and no_match.item_table[1].text==T(tr('Continue saving selected articles (%1)'),3),
        'an empty filter should still make the saved selection available')
    local filtered=choose(channel,articles,'待继续')
    assert(selected(filtered)==1 and filtered.item_table[1].text==T(tr('Continue saving selected articles (%1)'),3),
        'parent title search hid members of the saved batch')
    find_titles(filtered,'先完成')
    assert(selected(filtered)==1 and filtered.item_table[3].article==second,'title search did not keep selection')
    filter_action(filtered,tr('Clear title search'))
    assert(selected(filtered)==3,'clearing title search lost saved selections')
    assert(count(route)==before,'opening saved selection with a title filter used the network')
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
    picker:onMenuSelect(picker.item_table[3]);filter_action(picker,picker.item_table[1].text)
    local replace=assert(picker._shelf_popup)
    assert(replace.text==T(tr('Replace the previous selection and save %1 articles for later?'),1))
    replace.ok_callback()
    assert(dismiss()==tr('Article selection saved. Reopen this list and continue when connected.'))
    enabled=true;confirm(picker)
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
