-- Packaged KOReader widget, synthetic source, real SQLite and fresh processes.
require('setupkoenv')
local home=assert(os.getenv('KO_HOME'));local mode=assert(os.getenv('WEREAD_REVIEW_CACHE_MODE'))
package.path=home..'/plugins/weread.koplugin/?.lua;'..package.path
G_defaults=require('luadefaults'):open();G_reader_settings=require('luasettings'):open(home..'/settings.reader.lua')
G_reader_settings:saveSetting('language','zh_CN');require('gettext').changeLang('zh_CN')
local Device=require('device');require('document/canvascontext'):init(Device)
local UI=require('ui/uimanager');local socket=require('socket');local json=require('json');local ffi=require('ffi')
local public=os.getenv('WEREAD_PUBLIC_REVIEW_IMAGE')=='1'
local skill_failure=mode=='skill_failure'
local disconnect=mode=='disconnect'
local cancelling=mode=='cancel_pagination'
local live=mode=='online' or cancelling
local continuing=mode=='continuation' or disconnect
local link_up=mode~='offline'
local input=public and assert(json.decode(io.read('*a'))) or nil
pcall(ffi.cdef,'void *mmap(void *, unsigned long, int, int, int, long);')
local memory=ffi.C.mmap(nil,4096,3,0x21,-1,0);assert(memory~=ffi.cast('void *',-1))
local calls=ffi.cast('int *',memory);calls[0]=0;calls[1]=0
local account='900000'
local settings={data_dir=home,get=function(_self,key,default)
    if key=='account' then return {user_vid=account} end
    return default
end,is_api_configured=function() return skill_failure end}
local client={json_encode=function(_self,v) return json.encode(v) end,json_decode=function(_self,v) return json.decode(v) end}
local image_url=public and input.url or 'https://weread-picture-1258476243.file.myqcloud.com/synthetic-review.png'
client.request=function(_self,options)
    assert(live and options.url==image_url and options.skip_cookie and options.sensitive
        and not options.persist_response_cookies and not options.headers.Cookie and not options.headers.Authorization)
    calls[2]=calls[2]+1
    if public then return require('weread.lib.client'):new(settings):request(options) end
    assert(options.sink(require('weread.lib.native_missing_image')));options.sink(nil);return nil,200
end
local library=require('weread.lib.library_db'):new(settings)
local Source=require('weread.lib.native_book_reviews_source')
local selected={native={scope={vid=account}}}
Source.capture=function() if mode=='offline' then return nil end;return selected end
Source.matches=function(_settings,value) return value==selected end
Source.fetch=function(c,id,limit,previous)
    calls[0]=calls[0]+1;assert(mode~='offline' and id=='42')
    if disconnect and previous then socket.sleep(5);error('synthetic_timeout') end
    if cancelling and previous and calls[0]==2 then socket.sleep(20);error('synthetic_timeout') end
    if mode=='failure' or continuing and previous then error('synthetic_unavailable') end
    local raw={reviews=c:json_decode('[]')}
    for i=1,limit+1 do
        local key='synthetic-'..i
        raw.reviews[i]={reviewId=key,review={reviewId=key,bookId=id,type=4,createTime=1700001000-i,
            author={name='合成读者'},content='合成书评 '..i,star=i%2==1 and 100 or 80}}
        if i==1 then raw.reviews[i].review.pictures={{url=image_url,width=32,height=32}} end
        if i==2 then raw.reviews[i].review.pictures={{url='https://untrusted.invalid/image'}} end
    end
    return require('weread.lib.native_book_reviews').project(c,raw,id,limit,previous)
end
Source.fetch_replies=function(c,id,review,limit,previous,_selected,_recover,kind)
    calls[1]=calls[1]+1;assert(mode~='offline' and id=='42' and review=='synthetic-1' and kind==4)
    if disconnect and previous then socket.sleep(5);error('synthetic_timeout') end
    if cancelling and previous and calls[1]==2 then socket.sleep(20);error('synthetic_timeout') end
    if mode=='failure' then error('synthetic_unavailable') end
    local comments=c:json_decode('[]')
    for i=1,limit+1 do
        comments[i]={reviewId=review,commentId='reply-'..i,
            author={name=(i==1 or i==21) and 'ＣＡＦÉ 读者' or '合成读者'},
            content='合成回复 '..i,createTime=1700000000+i}
    end
    return require('weread.lib.native_review_replies').project(c,
        {reviewId=review,review={reviewId=review,bookId=id,type=kind},comments=comments},id,review,limit,previous,kind)
end
if skill_failure then
    local gateway=require('weread.lib.gateway_book_reviews_source')
    local skill={api_key='synthetic-only'}
    gateway.capture=function() return skill end
    gateway.matches=function(_,access) return access==skill end
    gateway.fetch=function(_,id,tab)
        assert(id=='42' and tab=='recommended');calls[3]=calls[3]+1
        error('gateway_reviews/unavailable',0)
    end
end
local host={settings=settings,client=client,library_db=library,_book_detail_view={},discovery_epoch=1,
    _reader_session_gen=1,ui={document={}}}
local parent=tonumber(ffi.C.getpid())
function host:isNetworkConnected() return link_up end
function host:isNetworkOnline()
    assert(tonumber(ffi.C.getpid())~=parent,'book reviews used a synchronous Internet check')
    return live
end
function host:requireLogin() return skill_failure end
function host:showBusy(_text,cancel) self.busy_message={};self.cancel_busy=cancel end
function host:closeBusy() self.busy_message=nil end
if cancelling then
    local common=require('weread.ui.common')
    host.showBusy,host.closeBusy,host.refreshUI=common.showBusy,common.closeBusy,common.refreshUI
end
function host:showInfo() error('unexpected_info') end
function host:runOnlineTask(_label,fn,_delay,options)
    assert(link_up and options.link_only and options.silent_offline)
    UI:scheduleIn(.01,fn);return true
end
host.showBookReviewDetail=require('weread.ui.library').showBookReviewDetail
local function wait(test)
    local until_time=socket.gettime()+35
    while not test() do UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01);assert(socket.gettime()<until_time,'review_cache/timeout') end
end
local function cut_connection(owner,index)
    wait(function() return calls[index]==2 and owner.worker.job~=nil end)
    local old=owner.worker.job
    local started=socket.gettime()
    link_up=false
    require('weread.lib.reader_lifecycle').onNetworkDisconnected(host)
    assert(owner.worker.job~=old,'disconnect left the stopped request running')
    return started
end
local function cancel_page(owner,index,read_cache)
    wait(function() return calls[index]==2 and owner.worker.job~=nil end)
    local page,focus=owner.view,owner.view.selected.y
    local offset=page._review_scroll:getScrolledOffset().y
    local saved=assert(read_cache())
    local dialog=assert(host.busy_message)
    dialog:onTapClose()
    assert(owner.view==page and not owner.worker.job and not owner.context and not host.busy_message
        and page.selected.y==focus and page._review_scroll:getScrolledOffset().y==offset
        and #page.result.items==20,'cancel changed the first page')
    local after=assert(read_cache())
    assert(after.saved_at==saved.saved_at and table.concat(after.ids)==table.concat(saved.ids),'cancel changed the saved page')
    page._review_buttons[#page._review_buttons].callback()
end
UI:setRunForeverMode();UI:setInputTimeout(0)
assert(require('weread.ui.library').showBookReviews(host,{book_id='42',title='合成书籍'}))
wait(function() return host._native_reviews_owner and host._native_reviews_owner.view end)
local view=host._native_reviews_owner.view
if live or continuing then
    assert(#view.result.items==20 and view.result.has_more)
else
    assert(view.tab_text=='Saved latest reviews' and view.incomplete_text:find('书评可能不完整',1,true))
    assert(#view.result.items==40 and not view.result.has_more and #view._review_buttons==40)
    assert(calls[0]==(mode=='failure' and 1 or 0))
end
assert(calls[3]==(skill_failure and 1 or 0) and not host._gateway_reviews_owner,
    'Skill fallback retried or retained an old review owner')
view._review_buttons[1].callback()
local detail=assert(host._native_reviews_owner.detail)
assert(detail.text:find('合成书评 1',1,true) and detail.buttons_table)
if mode=='online' and not public then
    detail.buttons_table[2][1].callback();assert(host.busy_message)
    detail:onClose();assert(not host.busy_message and not host._native_reviews_owner.review_image_owner)
    calls[2]=0;view._review_buttons[1].callback();detail=assert(host._native_reviews_owner.detail)
end
assert(detail.buttons_table[2][1].id=='review_image_1');detail.buttons_table[2][1].callback()
wait(function() local own=host._native_reviews_owner.review_image_owner;return own and own.widget end)
local image_owner=host._native_reviews_owner.review_image_owner
assert(image_owner.widget.title_text=='书评图片' and image_owner.widget.image)
assert(calls[2]==(mode=='online' and 1 or 0));UI:forceRePaint();UI:close(image_owner.widget)
if public then
    local Cache=require('weread.lib.thought_image_store');local key=assert(Cache.key('42','synthetic-1',image_url))
    local bytes=assert(Cache:new(library):read(library:accountKey(),key))
    assert(require('weread.lib.crypto').sha256_hex(bytes)==input.sha256)
end
assert(not host._native_reviews_owner.review_image_owner and host._native_reviews_owner.detail==detail)
detail.buttons_table[1][1].callback()
wait(function() return host._native_review_replies_owner and host._native_review_replies_owner.view end)
local reply_owner=host._native_review_replies_owner
local replies=reply_owner.view
local function find_replies(list)
    list.title_bar.left_button.callback()
    local dialog=assert(list._shelf_popup)
    assert(dialog.title==require('weread.lib.i18n').tr('Find in loaded replies'))
    return dialog
end
local function apply_reply_query(list,query)
    local dialog=find_replies(list)
    dialog:setInputText(query)
    dialog.buttons[1][3].callback()
    return reply_owner.view
end
if live or continuing then
    assert(#replies.result.items==20 and replies.result.has_more)
    if mode=='online' then
        replies=apply_reply_query(replies,'　café　')
        assert(replies.filter.query=='café' and #replies.result.items==1
            and replies.result.items[1].review_id=='reply-1' and replies.result.has_more and calls[1]==1)
    end
    if continuing then
        replies._review_scroll:setScrolledOffset({x=0,y=300})
        if not disconnect then link_up=false end
    end
    if cancelling then replies._review_scroll:setScrolledOffset({x=0,y=300}) end
    replies._review_buttons[#replies._review_buttons].callback()
    local cut=disconnect and cut_connection(host._native_review_replies_owner,1)
    if cancelling then
        local cache=require('weread.lib.native_review_replies_cache'):new(library,client,library:accountKey())
        cancel_page(host._native_review_replies_owner,1,function() return cache:read('42','synthetic-1',4) end)
        assert(host._native_reviews_owner.detail==detail)
    end
    wait(function() return host._native_review_replies_owner.view~=replies end)
    replies=host._native_review_replies_owner.view
    if mode=='online' then
        assert(replies.filter.query=='café' and replies.loaded_count==40 and #replies.result.items==2
            and replies.result.items[2].review_id=='reply-21' and calls[1]==2)
        find_replies(replies).buttons[1][2].callback()
        replies=reply_owner.view
    end
    assert(#replies.result.items==40 and calls[1]==(mode=='continuation' and 1 or cancelling and 3 or 2))
    if cut then assert(socket.gettime()-cut<4) end
    if continuing then
        assert(replies.tab_text=='Saved replies' and not replies.result.has_more and replies.focus_row==22
            and replies._review_scroll:getScrolledOffset().y==300)
        link_up=true
    end
else
    assert(#replies.result.items==40 and not replies.result.has_more and replies.tab_text=='Saved replies')
    assert(replies.incomplete_text:find('回复可能不完整',1,true) and calls[1]==(mode=='failure' and 1 or 0))
end
local ReplyCache=require('weread.lib.native_review_replies_cache'):new(library,client,library:accountKey())
local snapshot=assert(ReplyCache:read('42','synthetic-1',4))
local reply_calls=calls[1]
replies:moveFocusTo(1,7)
replies._review_scroll:setScrolledOffset({x=0,y=300})
local reply_focus=replies.selected.y
local found=apply_reply_query(replies,'合成回复 19')
assert(found~=replies and #found.result.items==1 and found.loaded_count==40
    and found.result.items[1].review_id=='reply-19')
local title_template=require('weread.lib.i18n').tr('%1 of %2 loaded replies match')
assert(found.title_bar.subtitle==require('ffi/util').template(title_template,1,40))
local draft=find_replies(found)
assert(draft:getInputText()=='合成回复 19')
draft:setInputText('未提交')
draft.buttons[1][1].callback()
assert(reply_owner.view==found and not found._shelf_popup)
draft.buttons[1][3].callback()
assert(reply_owner.view==found,'closed search input filtered a reply list')
local empty=apply_reply_query(found,'没有这条回复')
assert(empty~=found and #empty.result.items==0 and #empty._review_buttons==(empty.result.has_more and 1 or 0))
find_replies(empty).buttons[1][2].callback()
replies=reply_owner.view
assert(not replies.filter and #replies.result.items==40 and replies.selected.y==reply_focus
    and replies._review_scroll:getScrolledOffset().y==300)
local old_account_search=find_replies(replies)
old_account_search:setInputText('合成回复 2')
account='900001'
old_account_search.buttons[1][3].callback()
assert(reply_owner.view==replies,'search input altered another account’s replies')
account='900000'
old_account_search.buttons[1][1].callback()
local after=assert(ReplyCache:read('42','synthetic-1',4))
assert(after.saved_at==snapshot.saved_at and table.concat(after.ids)==table.concat(snapshot.ids)
    and calls[1]==reply_calls,'local search sent a request or changed the saved replies')
replies._review_buttons[1].callback()
local reply_viewer=assert(host._native_review_replies_owner.viewer)
assert(reply_viewer.text:find('合成回复 1',1,true));reply_viewer:onClose()
replies:onClose();detail:onClose()
view._review_buttons[2].callback();detail=assert(host._native_reviews_owner.detail)
assert(detail.text:find('部分书评附件暂无法显示',1,true));detail:onClose()
if live or continuing then
    if continuing or cancelling then view._review_scroll:setScrolledOffset({x=0,y=300}) end
    view._review_buttons[#view._review_buttons].callback()
    local cut=disconnect and cut_connection(host._native_reviews_owner,0)
    if cancelling then
        local cache=require('weread.lib.native_book_reviews_cache'):new(library,client,library:accountKey())
        cancel_page(host._native_reviews_owner,0,function() return cache:read('42') end)
    end
    wait(function() return host._native_reviews_owner.view~=view end)
    view=host._native_reviews_owner.view
    assert(#view.result.items==40 and calls[0]==(cancelling and 3 or 2))
    if cut then assert(socket.gettime()-cut<4);link_up=true end
    if continuing then
        assert(view.tab_text=='Saved latest reviews' and not view.result.has_more and view.focus_row==22
            and view._review_scroll:getScrolledOffset().y==300)
    end
end
-- Both tabs use the same fetched/cached snapshot and retain its pagination.
local prior_calls=calls[0];assert(#view._tab_buttons==2)
assert(view._tab_buttons[1]:getSize().w+view._tab_buttons[2]:getSize().w==Device.screen:getWidth())
view._tab_buttons[2].callback()
local filtered=host._native_reviews_owner.view
assert(filtered~=view and filtered.mode=='five_stars' and #filtered.result.items==20 and calls[0]==prior_calls)
assert(filtered.result.items[1].review_id=='synthetic-1' and filtered.result.items[20].review_id=='synthetic-39')
assert(filtered.incomplete_text:find('仅筛选已加载',1,true),'filtered scope notice missing')
UI:forceRePaint();filtered._review_buttons[1].callback();detail=assert(host._native_reviews_owner.detail)
assert(detail.text:find('合成书评 1',1,true));detail:onClose()
filtered:moveFocusTo(1,7)
filtered._review_scroll:setScrolledOffset({x=0,y=300})
local original_focus=filtered.selected.y
local function find_reviews(list)
    list.title_bar.left_button.callback()
    if list.on_save_images then
        local actions=assert(list._shelf_popup)
        assert(actions.buttons[1][1].text==require('weread.lib.i18n').tr('Find in loaded reviews'))
        actions.buttons[1][1].callback()
    end
    return assert(list._shelf_popup)
end
local find=find_reviews(filtered)
find:setInputText('　合成书评 19　');find.buttons[1][3].callback()
local match=host._native_reviews_owner.view
assert(match~=filtered and match.mode=='five_stars' and #match.result.items==1 and match.loaded_count==20
    and match.result.items[1].review_id=='synthetic-19','text search did not compose with the five-star filter')
assert(match.title_bar.subtitle:find('匹配 1 条',1,true))
UI:forceRePaint();match._review_buttons[1].callback();detail=assert(host._native_reviews_owner.detail)
assert(detail.text:find('合成书评 19',1,true));detail:onClose()
find=find_reviews(match)
find.buttons[1][2].callback()
filtered=host._native_reviews_owner.view
assert(filtered~=match and not filtered.filter and #filtered.result.items==20
    and filtered._review_scroll:getScrolledOffset().y==300 and filtered.selected.y==original_focus
    and calls[0]==prior_calls,'clear did not restore the review list and position locally')
filtered._tab_buttons[1].callback();view=host._native_reviews_owner.view
assert(view.mode=='latest' and #view.result.items==40 and calls[0]==prior_calls)
UI:forceRePaint();view:onClose();assert(not host._native_reviews_owner and not host.busy_message)
local Store=require('weread.lib.native_book_reviews_cache')
local original=Store:new(library,client,library:accountKey());assert(original:read('42'))
local imported='CB_SyntheticImport'
settings.is_api_configured=function() return true end
Source.fetch=function(c,id,limit,previous)
    assert(mode~='offline' and id==imported and limit==20 and not previous)
    calls[4]=calls[4]+1
    if not live then error('synthetic_unavailable',0) end
    return require('weread.lib.native_book_reviews').project(c,{reviews=c:json_decode('[]')},id,limit)
end
assert(require('weread.ui.library').showBookReviews(host,{bookId=imported,title='合成导入书'}))
wait(function() return host._native_reviews_owner and host._native_reviews_owner.view end)
local imported_view=host._native_reviews_owner.view
assert(#imported_view.result.items==0 and not imported_view.result.has_more and #imported_view._review_buttons==0
    and not host._gateway_reviews_owner and calls[4]==(mode=='offline' and 0 or 1),'imported empty review view or route is wrong')
assert((imported_view.tab_text=='Saved latest reviews')==not live)
local imported_cached=assert(original:read(imported))
assert(#imported_cached.items==0 and imported_cached.book_id==imported)
UI:forceRePaint();imported_view:onClose()
account='900001';local other=Store:new(library,client,library:accountKey())
assert(not original:read('42') and not other:read('42') and not other:read(imported))
print('\nWEREAD_REVIEW_CACHE_UI='..json.encode({result='PASS',mode=mode,items=40,
    requests=tonumber(calls[0]),reply_requests=tonumber(calls[1])}))
