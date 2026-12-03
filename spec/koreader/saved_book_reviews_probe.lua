-- Restart into a packaged FileManager with a real SQLite review inventory.
require('setupkoenv')
local home=assert(os.getenv('KO_HOME'))
local mode=assert(os.getenv('WEREAD_SAVED_REVIEW_MODE'))
local account,other='900000','900001'
G_defaults=require('luadefaults'):open()
G_reader_settings=require('luasettings'):open(home..'/settings.reader.lua')
G_reader_settings:saveSetting('extra_plugin_paths',{home..'/plugins'})
G_reader_settings:saveSetting('language','zh_CN')
require('gettext').changeLang('zh_CN')
local Device=require('device')
require('document/canvascontext'):init(Device)
local Loader=require('pluginloader')
Loader.enabled_plugins,Loader.disabled_plugins,Loader.loaded_plugins={},{},{}
for _,entry in ipairs(Loader:_discover()) do
    if entry.name=='weread' then Loader:_load{entry} end
end
assert(#Loader.enabled_plugins==1)
package.path=home..'/plugins/weread.koplugin/?.lua;'..package.path
assert(require('weread.lib.mock_environment').save{enabled=true,host='127.0.0.1',port=9})
local Settings=require('weread.lib.settings')
local Client=require('weread.lib.client')
local Common=require('weread.ui.common')
local UI=require('ui/uimanager')
local tr=require('weread.lib.i18n').tr
local ff=require('ffi')
pcall(ff.cdef,'void *mmap(void *, unsigned long, int, int, int, long);')
local memory=ff.C.mmap(nil,4096,3,0x21,-1,0)
assert(memory~=ff.cast('void *',-1))
local calls=ff.cast('int *',memory)
local function unexpected_network()
    calls[0]=calls[0]+1
    error('saved review requested network')
end
Client.request=unexpected_network
Common.isNetworkOnline=function() return false end
Common.isNetworkConnected=Common.isNetworkOnline
Common.isNetworkLinkAvailable=Common.isNetworkOnline
local Cache=require('weread.lib.native_book_reviews_cache')
local ImageCache=require('weread.lib.thought_image_store')
local Replies=require('weread.lib.native_review_replies_cache')
local url='https://weread-picture-1258476243.file.myqcloud.com/fixture-saved.png'
local uncached_url='https://weread-picture-1258476243.file.myqcloud.com/fixture-missing.png'
local function switch(settings,id)
    settings:set('account',id and {user_vid=id,login_method='qr'} or {})
    settings:set('cookies',{})
    settings:flush()
end
if mode=='seed' then
    local settings=Settings:new()
    local client=Client:new(settings)
    local library=require('weread.lib.library_db'):new(settings)
    local time=1700000000
    local function save(id,tab,label,saved_at)
        local row={review_id='review-'..label:gsub('%s+','-'),author='测试读者',content=label,rating=5,create_time=time,
            is_finish=false,idx=0}
        if label=='RECOMMENDED' then
            row.attachment_state='available'
            row.attachment_urls=table.concat({url,uncached_url},'\n')
        end
        local items={row}
        if id=='42' or id=='CB_TEST42' then
            items[2]={review_id='cross-book-reference',author='Ｃａｆｅ\204\129 访客',
                content='Synthetic cross-book review '..label,rating=3,create_time=time-1,is_finish=false,idx=1}
        elseif id=='43' then
            items[2]={author='无编号作者',content='Unique row without review ID',rating=0,create_time=time-1,is_finish=false}
        elseif id=='127' then
            for n=1,101 do
                items[#items+1]={review_id='bounded-'..n,author='',content='Bounded cache result '..n,
                    create_time=time-n,rating=0,is_finish=false,idx=n}
            end
        end
        assert(Cache:new(library,client,library:accountKey(),tab):write(id,{items=items,limit=#items,
            has_more=true,limited=false},saved_at))
    end
    switch(settings,other)
    assert(library:putBook{book_id='82',title='其他账号书目'})
    save('82',nil,'OTHER',time+6)
    switch(settings,account)
    assert(library:putBook{book_id='42',title='ＣＡＦÉ 合成书籍'})
    assert(library:putBook{book_id='CB_TEST42',title='合成 CB 书籍'})
    save('42',nil,'NATIVE COPY',time+1)
    save('42','latest','SKILL LATEST',time+2)
    save('42','recommended','RECOMMENDED',time+5)
    save('43','latest','LATEST WITHOUT METADATA',time+3)
    save('CB_TEST42',nil,'NATIVE CB',time+4)
    for i=1,27 do
        local id=tostring(100+i)
        assert(library:putBook{book_id=id,title='离线测试书目 '..id})
        save(id,nil,'CACHED REVIEW '..id,time-i)
    end
    local owner=library:accountKey()
    assert(Replies:new(library,client,owner):write('42','review-RECOMMENDED',4,{items={{
        review_id='saved-reply',author='本地回复者',content='SAVED REPLY',rating=0,
        create_time=time,is_finish=false,idx=0},{
        review_id='second-reply',author='ＣＡＦÉ',content='这章讲的缓存策略很实用。',rating=0,
        create_time=time+1,is_finish=false,idx=0}},limit=2,has_more=true,limited=false},time))
    assert(ImageCache:new(library):write(owner,assert(ImageCache.key('42','review-RECOMMENDED',url)),
        require('weread.lib.native_missing_image')))
    assert(Cache:new(library,client,owner,'recommended'):write('43',
        {items={},has_more=false,limited=false},time))
    local db=assert(library:open())
    db:exec([[INSERT INTO native_book_reviews(book_id,payload,serial) VALUES('44','invalid json',9999)]])
    db:exec([[INSERT INTO native_book_reviews(book_id,payload,serial) VALUES('43','invalid json',9998)]])
    db:close()
    assert(not library:getShelfEntry('42') and not library:getShelfEntry('CB_TEST42'))
    print('WEREAD_SAVED_REVIEWS=seed')
    os.exit(0)
end

local socket=require('socket')
local function wait(predicate)
    local deadline=socket.gettime()+15
    while not predicate() do
        assert(socket.gettime()<deadline,'saved review timeout')
        UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
    end
end
UI:setRunForeverMode()
local FM=require('apps/filemanager/filemanager')
FM:showFiles(home)
local host=assert(FM.instance.weread)
local choose
for _,item in ipairs(host:getMainMenuItems()) do
    if item.text==tr('Saved book reviews') then choose=item.callback end
end
assert(choose)
-- With both a live link and online callbacks armed, any fallback is a failure.
host.isNetworkConnected=function() return true end
host.isNetworkLinkAvailable=host.isNetworkConnected
host.isNetworkOnline=unexpected_network
host.runOnlineTask=unexpected_network
require('weread.lib.native_book_reviews_source').fetch=unexpected_network
require('weread.lib.native_book_reviews_source').fetch_replies=unexpected_network
require('weread.lib.gateway_book_reviews_source').fetch=unexpected_network
local function open()
    choose()
    local owner=assert(host._saved_reviews)
    wait(function() return owner.books or not host._cached_chapter_open end)
    assert(owner.books,'saved inventory failed')
    return owner.menu
end
local menu=open()
assert(#menu.item_table==30)
assert(menu.item_table[1].book.book_id=='42' and menu.item_table[1].text=='ＣＡＦÉ 合成书籍')
assert(menu.item_table[2].book.book_id=='CB_TEST42')
assert(menu.item_table[3].book.book_id=='43' and menu.item_table[3].text==tr('Book ID: %1'):gsub('%%1','43'))
local function source_picker(item)
    menu:onMenuSelect(item)
    local picker=assert(menu._shelf_popup,'both valid review sources should be selectable')
    assert(picker.title==tr('Saved review sources'))
    assert(picker.buttons[1][1].text==tr('E-Ink reviews'))
    assert(picker.buttons[2][1].text==tr('WeRead Skill reviews'))
    return picker
end
local function search_dialog()
    menu:onLeftButtonTap()
    return assert(menu._shelf_popup)
end
local function filter(query)
    local dialog=search_dialog()
    dialog:setInputText(query)
    dialog.buttons[1][2].callback()
end
assert(menu.page_num>=2)
menu:onGotoPage(2)
local first=menu:getFirstVisibleItemIndex()
menu.itemnumber=first+1
menu:updateItems(1,true)
local focused=assert(menu:getFocusItem())
assert(focused.idx==first+1)
local book_id=focused.entry.book.book_id
filter('café')
assert(menu.page==1 and #menu.item_table==1 and menu.item_table[1].book.book_id=='42')
local results=menu.item_table
filter('café')
assert(menu.item_table==results,'unchanged search refreshed the results')
local dialog=search_dialog()
dialog:setInputText('未提交的搜索')
dialog.buttons[1][3].callback()
assert(menu.item_table==results,'cancelled search changed the results')
local function dismiss_search_error(message)
    local notice=UI:getTopmostVisibleWidget()
    assert(notice.text==tr(message))
    UI:close(notice)
    assert(menu.item_table==results and menu.page==1)
    assert(menu._shelf_popup).buttons[1][3].callback()
end
filter(string.rep('x',1025))
dismiss_search_error('Search text is too long or invalid.')
local Search=require('weread.lib.shelf_search')
local matches=Search.matches
Search.matches=function() error('synthetic matching failure') end
filter('失败的搜索')
Search.matches=matches
dismiss_search_error('Could not load saved book reviews.')
local filtered=menu.item_table[1]
filter('不存在的离线书目')
assert(#menu.item_table==1 and menu.item_table[1].select_enabled==false)
search_dialog().buttons[1][1].callback()
assert(menu.page==2 and menu:getFirstVisibleItemIndex()==first,'clearing search lost the original page')
focused=assert(menu:getFocusItem())
assert(focused.entry.book.book_id==book_id,'clearing search lost the focused book')
local function search_reviews(query)
    local field=search_dialog()
    field:setInputText(query)
    local search_body=field.buttons[2][1]
    assert(search_body.text==tr('Search saved review text or author'))
    search_body.callback()
end
local function review_results(query)
    search_reviews(query)
    wait(function() return not host._cached_chapter_open end)
    local output=assert(menu._shelf_popup)
    assert(output.title==tr('Saved review search results'))
    return output
end
local function open_review(output,index)
    output:onMenuChoice(output.item_table[index])
    wait(function() return not host._cached_chapter_open end)
    return UI:getTopmostVisibleWidget()
end
local cross=review_results('café')
assert(#cross.item_table==3 and cross.item_table[1].text:find('NATIVE CB',1,true)
    and cross.item_table[2].text:find('NATIVE COPY',1,true)
    and cross.item_table[3].text:find('RECOMMENDED',1,true),
    'review search lost a book, crossed sources or repeated a Skill review')
local opened=open_review(cross,1)
assert(opened.text:find('Synthetic cross-book review NATIVE CB',1,true))
opened:onClose()
local db=assert(host.library_db:open())
db:exec([[UPDATE native_book_reviews SET payload=replace(payload,'Synthetic cross-book review NATIVE COPY','CHANGED REVIEW') WHERE book_id='42']])
db:close()
assert(open_review(cross,2).text==tr('This saved review changed. Search again.'))
UI:close(UI:getTopmostVisibleWidget())
assert(menu._shelf_popup==cross and #cross.item_table==3,'changed review retired search results')
cross:onClose()
assert(menu.page==2 and menu:getFocusItem().idx==focused.idx)
cross=review_results('without review ID')
opened=open_review(cross,1)
assert(opened.text:find('Unique row without review ID',1,true))
opened:onClose()
cross:onClose()
cross=review_results('Recommended')
opened=open_review(cross,1)
assert(opened.text:find('RECOMMENDED',1,true))
opened.buttons_table[2][1].callback()
wait(function() return UI:getTopmostVisibleWidget()~=opened end)
UI:close(UI:getTopmostVisibleWidget())
opened.buttons_table[1][1].callback()
wait(function() return host._native_review_replies_owner and host._native_review_replies_owner.view end)
assert(host._native_review_replies_owner.view.result.items[1].content=='SAVED REPLY')
host._native_review_replies_owner.view:onClose()
opened:onClose()
cross:onClose()
cross=review_results('Bounded cache result')
assert(#cross.item_table==100 and cross.subtitle==tr('Showing only the first 100 matching saved reviews.'))
cross:onClose()
search_reviews('OTHER')
wait(function() return not host._cached_chapter_open end)
assert(not menu._shelf_popup and UI:getTopmostVisibleWidget().text==tr('No matching saved reviews.'))
UI:close(UI:getTopmostVisibleWidget())
local real_search=Cache.search
Cache.search=function(...) socket.sleep(.8);return real_search(...) end
search_reviews('Bounded cache result')
wait(function() return host.busy_message end)
host.busy_message:onTapClose()
assert(not host._cached_chapter_open and not menu._shelf_popup and menu.page==2)
Cache.search=real_search
menu:onMenuChoice(filtered)
menu:onMenuChoice(menu.item_table[1])
assert(not host._native_reviews_owner and not host._gateway_reviews_owner,'stale or hidden row opened')
Cache.search=function(...) socket.sleep(.8);return real_search(...) end
search_reviews('Bounded cache result')
menu:onMenuSelect(focused.entry)
assert(not host._cached_chapter_open,'selecting a visible book did not retire the old review search')
Cache.search=real_search
local restored=assert(host._native_reviews_owner)
wait(function() return restored.view end)
assert(restored.view.result.items[1].content=='CACHED REVIEW '..book_id)
restored.view:onClose()
menu:onGotoPage(1)
local retired_picker=source_picker(menu.item_table[1])
menu:onGotoPage(2)
menu:onGotoPage(1)
retired_picker.buttons[1][1].callback()
retired_picker.buttons[2][1].callback()
assert(not menu._shelf_popup and not host._native_reviews_owner and not host._gateway_reviews_owner,
    'a source picker from an old page visit reopened reviews')
source_picker(menu.item_table[1]).buttons[3][1].callback()
assert(not menu._shelf_popup and not host._native_reviews_owner and not host._gateway_reviews_owner)
local stale=menu.item_table[2]
menu:onLeftButtonTap()
local input=assert(menu._shelf_popup)
input:setInputText('café')
input.buttons[1][2].callback()
assert(#menu.item_table==1 and menu.item_table[1].book.book_id=='42')
menu:onMenuChoice(stale)
assert(not host._native_reviews_owner and not host._gateway_reviews_owner)
source_picker(menu.item_table[1]).buttons[1][1].callback()
local dual_native=assert(host._native_reviews_owner)
wait(function() return dual_native.view end)
assert(dual_native.view.mode=='latest' and dual_native.view.result.items[1].content=='NATIVE COPY')
dual_native.view._tab_buttons[2].callback()
assert(dual_native.view.mode=='five_stars' and dual_native.view.result.items[1].content=='NATIVE COPY')
dual_native.view:onClose()
source_picker(menu.item_table[1]).buttons[2][1].callback()
local gateway=assert(host._gateway_reviews_owner)
wait(function() return gateway.view end)
local view=gateway.view
assert(view.mode=='recommended' and view.result.items[1].content=='RECOMMENDED' and not view.result.has_more)
UI:forceRePaint()
view._review_buttons[1].callback()
local detail=assert(gateway.detail)
assert(detail.text:find('RECOMMENDED',1,true))
detail.buttons_table[2][1].callback()
wait(function() return gateway.review_image_owner and gateway.review_image_owner.widget end)
UI:close(gateway.review_image_owner.widget)
detail.buttons_table[3][1].callback()
wait(function() return not gateway.review_image_owner end)
assert(UI:getTopmostVisibleWidget().text==tr('Not saved on this device'))
UI:close(UI:getTopmostVisibleWidget())
detail.buttons_table[1][1].callback()
wait(function() return host._native_review_replies_owner and host._native_review_replies_owner.view end)
local replies=host._native_review_replies_owner.view
assert(replies.result.items[1].content=='SAVED REPLY' and not replies.result.has_more)
local reply_owner=host._native_review_replies_owner
replies:moveFocusTo(1,3)
replies.title_bar.left_button.callback()
local reply_input=assert(replies._shelf_popup)
reply_input:setInputText('café')
reply_input.buttons[1][3].callback()
local matched=reply_owner.view
assert(matched~=replies and matched.loaded_count==2 and #matched.result.items==1
    and matched.result.items[1].content=='这章讲的缓存策略很实用。' and not matched.result.has_more)
local screenshot=os.getenv('WEREAD_SAVED_REPLY_SEARCH_SHOT')
if screenshot then
    UI:forceRePaint()
    Device.screen:shot(screenshot)
end
matched._review_buttons[1].callback()
local reply_viewer=assert(reply_owner.viewer)
assert(reply_viewer.text:find('这章讲的缓存策略很实用。',1,true))
reply_viewer:onClose()
matched.title_bar.left_button.callback()
assert(matched._shelf_popup).buttons[1][2].callback()
replies=reply_owner.view
assert(replies~=matched and #replies.result.items==2 and replies.selected.y==3)
replies.title_bar.left_button.callback()
local old_reply_search=assert(replies._shelf_popup)
replies:onClose()
old_reply_search.buttons[1][3].callback()
assert(not host._native_review_replies_owner)
detail:onClose()
view._tab_buttons[2].callback()
wait(function() return gateway.view~=view end)
assert(gateway.view.mode=='latest' and gateway.view.result.items[1].content=='SKILL LATEST')
gateway.view._review_buttons[1].callback()
detail=assert(gateway.detail)
detail.buttons_table[1][1].callback()
wait(function() return not host._native_review_replies_owner end)
assert(UI:getTopmostVisibleWidget().text==tr('Not saved on this device'))
UI:close(UI:getTopmostVisibleWidget())
detail:onClose()
gateway.view:onClose()
menu:onLeftButtonTap()
assert(menu._shelf_popup).buttons[1][1].callback()
menu:onMenuSelect(menu.item_table[2])
local native=assert(host._native_reviews_owner)
wait(function() return native.view end)
assert(native.view.result.items[1].content=='NATIVE CB' and not native.view.result.has_more)
native.view._tab_buttons[2].callback()
assert(native.view.mode=='five_stars' and native.view.result.items[1].content=='NATIVE CB')
native.view:onClose()
menu:onMenuSelect(menu.item_table[3])
gateway=assert(host._gateway_reviews_owner)
wait(function() return gateway.view end)
assert(gateway.view.mode=='latest' and gateway.view.result.items[1].content=='LATEST WITHOUT METADATA')
gateway.view:onClose()

db=assert(host.library_db:open())
db:exec([[DELETE FROM gateway_book_reviews WHERE book_id='latest:43']])
db:exec([[DELETE FROM gateway_book_reviews WHERE book_id='latest:42']])
db:close()
menu:onMenuSelect(menu.item_table[3])
wait(function() return not host._gateway_reviews_owner and not host._native_reviews_owner end)
assert(UI:getTopmostVisibleWidget().text==tr('Not saved on this device'))
UI:close(UI:getTopmostVisibleWidget())

source_picker(menu.item_table[1]).buttons[2][1].callback()
gateway=assert(host._gateway_reviews_owner)
wait(function() return gateway.view end)
view=gateway.view
assert(view.mode=='recommended' and view.result.items[1].content=='RECOMMENDED')
view._tab_buttons[2].callback()
wait(function() return not gateway.context end)
assert(gateway.view==view and not host._native_reviews_owner
    and UI:getTopmostVisibleWidget().text==tr('Not saved on this device'),
    'a missing Skill tab must keep the prior Skill tab without reading native reviews')
UI:close(UI:getTopmostVisibleWidget())
view:onClose()
db=assert(host.library_db:open())
db:exec([[DELETE FROM gateway_book_reviews WHERE book_id='recommended:42']])
db:close()
source_picker(menu.item_table[1]).buttons[2][1].callback()
wait(function() return not host._gateway_reviews_owner end)
assert(not host._native_reviews_owner and UI:getTopmostVisibleWidget().text==tr('Not saved on this device'),
    'a removed Skill cache must not open a review list from another source')
UI:close(UI:getTopmostVisibleWidget())
retired_picker=source_picker(menu.item_table[1])
UI:close(retired_picker)
local stale_results=review_results('NATIVE CB')
switch(host.settings,other)
retired_picker.buttons[1][1].callback()
retired_picker.buttons[2][1].callback()
menu:onMenuChoice(menu.item_table[1])
stale_results:onMenuChoice(stale_results.item_table[1])
assert(not host._cached_chapter_open and UI:getTopmostVisibleWidget()==stale_results)
assert(not host._native_reviews_owner and not host._gateway_reviews_owner)
host:onWeReadAccountChanged()
assert(not host._saved_reviews)
menu=open()
assert(#menu.item_table==1 and menu.item_table[1].text=='其他账号书目')
menu:onMenuSelect(menu.item_table[1])
native=assert(host._native_reviews_owner)
wait(function() return native.view end)
host:onSuspend()
assert(not host._saved_reviews and not host._native_reviews_owner)
host._weread_suspended=false
switch(host.settings,nil)
choose()
assert(not host._saved_reviews and UI:getTopmostVisibleWidget().text==tr('Sign in to view saved book reviews.'))
assert(calls[0]==0,'saved-review UI used the network')
print('WEREAD_SAVED_REVIEWS=reopen')
os.exit(0)
