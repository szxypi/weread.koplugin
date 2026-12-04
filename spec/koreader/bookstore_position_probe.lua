-- Test the actual portal and cache in separate, network-blocked processes.
require('ffi').log=function() end;require('setupkoenv')
assert(dofile(assert(arg[1])..'/spec/koreader/offline_network_guard.lua')())
local home=assert(os.getenv('KO_HOME'));assert(home:match('^/dev/shm/'))
local scope,stage=assert(arg[2]),assert(arg[3])
local personal=scope=='account' or scope=='protected'
local shared=scope=='shared'
package.path=home..'/plugins/weread.koplugin/?.lua;'..package.path
G_defaults=require('luadefaults'):open()
G_reader_settings=require('luasettings'):open(home..'/settings.reader.lua')
G_reader_settings:saveSetting('extra_plugin_paths',{home..'/plugins'})
-- The failure and reconnect cases use injected responses. Keep their
-- synthetic credentials in the separate fixture profile.
if scope~='protected' then assert(require('weread.lib.mock_environment').save{enabled=true,host='127.0.0.1',port=9}) end
local Device=require('device');require('document/canvascontext'):init(Device)
local PluginLoader=require('pluginloader')
PluginLoader.enabled_plugins,PluginLoader.disabled_plugins,PluginLoader.loaded_plugins={},{},{}
for _,entry in ipairs(PluginLoader:_discover()) do if entry.name=='weread' then PluginLoader:_load{entry} end end
assert(#PluginLoader.enabled_plugins==1)
local FM=require('apps/filemanager/filemanager');FM:showFiles(home)
local host=assert(FM.instance.weread)
host.isNetworkConnected=function() return false end
host.isNetworkLinkAvailable=host.isNetworkConnected
host.client.request=function() error('bookstore made an offline request') end
local redraw_covers
host.fetchVisibleShelfCovers=function(_,_,_,options) redraw_covers=options.on_redraw end
local UI=require('ui/uimanager')
local socket=require('socket')
local function flush_actions()
    UI:shiftScheduledTasksBy(-1e9);UI:setInputTimeout(0);UI:handleInput()
end
local function wait_until(predicate)
    local deadline=socket.gettime()+10
    while not predicate() do
        assert(socket.gettime()<deadline,'saved home or bookstore page did not finish loading')
        UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
    end
end
local function wait_for_store()
    wait_until(function() return not host.discovery_loading end)
end
local Cache=require('weread.ui.discovery_cache')
local HomeBrowse=require('weread.lib.home_browse')
local account
local function switch_account(vid)
    host.settings:set('account',vid and {name='Synthetic',user_vid=vid,login_method='qr'} or {})
    host.settings:set('cookies',{})
    assert(host.settings:flush())
    account=host.library_db:accountKey()
    assert((account~=nil)==(vid~=nil))
end
switch_account((personal or shared and stage~='write' and stage~='replace') and '900000' or nil)

local home_writes,put_profile=0,host.library_db.putProfileState
host.library_db.putProfileState=function(self,key,value)
    if key==HomeBrowse.KEY then home_writes=home_writes+1 end
    return put_profile(self,key,value)
end
local function seed_home(skip)
    local books={}
    for i=skip+1,24 do
        books[#books+1]={bookId=tostring(920000+i),title='Recent fixture '..i,readUpdateTime=1700000000-i}
    end
    assert(host.library_db:cacheShelf(books,{}))
end

local function batch(query,cursor)
    local state={account=account,source_kind=account and 'native' or 'public',source_revision='synthetic',
        cursor=cursor,next_cursor=cursor+20,has_more=cursor==0,loaded_at=os.time(),books={}}
    for key,value in pairs(query) do state[key]=value end
    for index=1,20 do
        state.books[index]={bookId=tostring(900000+cursor+index),title='Fixture book '..index,author='',cover='',category=''}
    end
    return state
end
local query=personal and {kind='search',keyword='Synthetic search'}
    or {kind='category',category_id='rising',category_title='Synthetic rank',rank=true}
local account_fallback={kind='search',keyword='Newer search'}
local function focus(index)
    local view=host.shelf_view
    local focused=assert(view._item_rows[index])
    for row,items in ipairs(view.layout) do for column,item in ipairs(items) do
        if item==focused then view:moveFocusTo(column,row,require('ui/widget/focusmanager').FORCED_FOCUS) end
    end end
end
local function assert_position(index)
    local view=assert(host.shelf_view)
    assert(host.discovery_state.cursor==0 and host.discovery_state.cached and view.page==2)
    assert(view:getFocusedBookId()==tostring(900000+view.page_size+index),'focused book did not survive reopening')
end
local function press(label)
    local translated=require('weread.lib.i18n').tr(label)
    for _,button in ipairs(host.shelf_view._action_buttons) do
        if button.text==translated then
            button.callback();flush_actions()
            wait_for_store()
            return
        end
    end
    error('offline batch unavailable: '..label)
end
if stage=='downloads' then
    dofile(arg[1]..'/spec/koreader/download_origin_case.lua')(host, wait_until, focus, batch, query)
elseif stage=='write' then
    if scope=='guest' then
        host:openBookstore();wait_for_store()
        local landing=assert(host.shelf_view)
        assert(not host.discovery_state and #landing._focus_item_rows==1)
        local open=landing._focus_item_rows[1][1]
        assert(open.text==require('weread.lib.plugin_util').tr('Open local EPUB'))
        UI:forceRePaint()
        open:onTapSelectButton()
        wait_until(function() return host._device_epub_picker end)
        assert(host._device_epub_picker.chooser and host.shelf_view==landing)
        require('weread.ui.device_epub').cancel(host)
        host:closeWeReadUI()
    end
    if personal then
        local preferences=host.settings:get('home')
        preferences.recent_limit=24;preferences.view_mode='cover'
        host.settings:set('home',preferences);assert(host.settings:flush())
        seed_home(0)
    end
    local first=batch(query,0);assert(Cache.save(host,first))
    assert(Cache.save(host,batch(query,20),first,true))
    local other=personal and account_fallback or {kind='category',category_id='different',category_title='Newer rank',rank=true}
    assert(Cache.save(host,batch(other,0)))
    if shared then
        assert(Cache.remember(host,assert(Cache.read(host,query,20)),{anchor=1,focus='900021'}))
        switch_account('900000')
        assert(Cache.save(host,batch(account_fallback,0)))
        assert(Cache.open(host,query,0) and host.discovery_state._shared_public_category)
        press('Next batch')
    else
        assert(Cache.open(host,query,20))
    end
    assert(host.discovery_state.cursor==20)
    press('Previous batch')
    assert(host.discovery_state.cursor==0)
    local writes,remember=0,Cache.remember
    Cache.remember=function(...) writes=writes+1;return remember(...) end
    local first_view=host.shelf_view
    local function page_dialog(view)
        local button=assert(view._page_buttons[2])
        assert(button.enabled,'page number could not be selected')
        UI:forceRePaint();button:onTapSelectButton();flush_actions()
        return assert(view._shelf_popup)
    end
    local jump=page_dialog(first_view)
    redraw_covers(first_view.page);flush_actions()
    assert(host.shelf_view==first_view and first_view._shelf_popup==jump,'cover redraw closed the page selector')
    local stale_submit=jump.buttons[2][2].callback
    for _,invalid in ipairs({'0','2.5','2e1',tostring(first_view.page_count+1)}) do
        jump:setInputText(invalid);stale_submit();flush_actions()
        assert(host.shelf_view==first_view and first_view._shelf_popup==jump,'invalid page moved the list or lost input')
    end
    jump:setInputText('2');stale_submit();flush_actions()
    assert(host.shelf_view~=first_view and host.shelf_view.page==2 and not first_view._shelf_popup
        and host.discovery_state.cursor==0,'page jump moved to the wrong batch or page')
    local second_view=host.shelf_view
    stale_submit();flush_actions()
    assert(host.shelf_view==second_view,'an old jump dialog changed the replacement page')
    focus(2)
    redraw_covers(2);flush_actions()
    assert_position(2)
    assert(writes==0,'changing pages or repainting wrote the position')
    local view=host.shelf_view
    view._navigation_buttons[1].callback();flush_actions()
    wait_until(function() return not host._saved_shelf_open end)
    assert(host.shelf_view._discovery_tab=='home' and writes==1,'leaving the bookstore did not save once')
    if personal then
        host.shelf_view:turnShelfPage(1);flush_actions()
        local second=host.shelf_view
        assert(second.page==2 and home_writes==0,'turning a home page wrote its position')
        focus(2)
        local focused=assert(second:getFocusedBookId())
        host:onSuspend()
        local position=assert(host.library_db:getProfileState(HomeBrowse.KEY))
        assert(home_writes==1 and position.focus==focused and position.book_id==second:getVisibleBooks()[1].bookId,
            'suspending home did not save its current page')
        host:onResume()
    end
    host.shelf_view._navigation_buttons[3].callback();flush_actions()
    wait_for_store()
    assert_position(2)
    if personal then assert(home_writes==1,'leaving home rewrote an unchanged position') end
    UI:flushSettings()
    assert(writes==1,'an unchanged position was written again')
    focus(3);UI:flushSettings()
    assert(writes==2,'flushing settings did not save the new focus')
    -- Another cache write must not change the position saved by the visible page.
    local latest={kind='category',category_id='background',category_title='Background rank',rank=true}
    assert(Cache.save(host,batch(latest,0)))
    local checkpoint=assert(Cache.read(host))
    assert(checkpoint.kind==query.kind and checkpoint.cursor==0 and checkpoint._browse_position
        and checkpoint._browse_position.anchor==host.shelf_view.page_size+1
        and checkpoint._browse_position.focus==host.shelf_view:getFocusedBookId(),
        'saving another query replaced the committed bookstore position')
    if personal or not shared then
        assert(Cache.save(host,batch(query,20),first,true))
        local updated=assert(Cache.read(host))
        assert(updated.cursor==0 and updated._browse_position
            and updated._browse_position.focus==checkpoint._browse_position.focus
            and updated._cache_view.serial~=checkpoint._cache_view.serial,
            'extending the same saved query lost the committed batch and focus')
        focus(2);UI:flushSettings()
        assert(writes==3 and Cache.read(host)._browse_position.focus==host.shelf_view:getFocusedBookId(),
            'the visible page could no longer save its focus after another batch was appended')
        focus(3);UI:flushSettings()
        assert(writes==4)
    else
        -- This account position refers to the public database, even if an
        -- account-local result with the same query identity is later cached.
        assert(Cache.save(host,batch(query,0)))
        local updated=assert(Cache.read(host))
        assert(updated._shared_public_category and updated._browse_position
            and updated._browse_position.focus==checkpoint._browse_position.focus,
            'saving the account-local category replaced its shared public position')
        assert(Cache.save(host,batch(account_fallback,0)))
    end
    if personal then seed_home(3) end
elseif stage=='reopen' then
    local ffi=require('ffi')
    local parent=tonumber(ffi.C.getpid())
    local read=Cache.read
    Cache.read=function(plugin,query_arg,...)
        if not query_arg then
            assert(tonumber(ffi.C.getpid())~=parent,'cold bookstore read cache on the interface')
            socket.sleep(.9)
        end
        return read(plugin,query_arg,...)
    end
    host:openBookstore()
    local shell=assert(host.shelf_view)
    assert(shell._discovery_tab=='store' and #shell.books==0 and host.discovery_loading
        and not host.discovery_state and not host.busy_message,'store shell was not shown before waiting')
    local responsive=false
    UI:scheduleIn(.1,function() responsive=true end)
    wait_until(function() return responsive end)
    assert(host.discovery_loading and host.shelf_view==shell and not host.busy_message)
    shell._rotation_redraw()
    assert(host.shelf_view~=shell and not host.discovery_state,'store shell could not redraw during restore')
    wait_for_store()
    Cache.read=read
    assert_position(3)
    assert(host.discovery_state.kind==query.kind and host.discovery_state.keyword==query.keyword
        and host.discovery_state.category_id==query.category_id and not host.discovery_state.source_revision)
    if personal then
        local position=assert(host.library_db:getProfileState(HomeBrowse.KEY))
        host.shelf_view._navigation_buttons[1].callback();flush_actions()
        wait_until(function() return not host._saved_shelf_open end)
        assert(host.shelf_view._discovery_tab=='home' and host.shelf_view.page==1
            and host.shelf_view:getFocusedBookId()==position.focus,
            'offline home did not restore the focused book after its page changed')
        local previous=host.shelf_view._shelf_checkpoint
        switch_account('900001')
        previous()
        assert(home_writes==0 and not host.library_db:getProfileState(HomeBrowse.KEY),'old home checkpoint crossed accounts')
        host:showHome()
        assert(host.shelf_view.page==1 and not host.shelf_view:getFocusedBookId(),'foreign account inherited home focus')
        switch_account('900000')
        assert(host.library_db:cacheShelf({{bookId='940000',title='Remaining fixture',readUpdateTime=1700000001}},{}))
        host:showHome()
        assert(host.shelf_view.page==1 and #host.shelf_view.books==1,'removed home anchor did not clamp the page')
    end
    if shared then
        assert(host.discovery_state._shared_public_category and host.discovery_state.account==account)
        press('Next batch');assert(host.discovery_state._shared_public_category and host.discovery_state.cursor==20)
        host:closeWeReadUI();host.discovery_state=nil
        switch_account('900001')
        host:openBookstore();wait_for_store();assert(not host.discovery_state,'shared position crossed accounts')
        host:closeWeReadUI()
        switch_account(nil)
        host:openBookstore();wait_for_store()
        assert(host.discovery_state.cursor==20 and host.shelf_view:getFocusedBookId()=='900021'
            and not host.discovery_state._shared_public_category,'account browsing changed the guest position')
    end
elseif stage=='replace' then
    assert(shared)
    switch_account(nil)
    local changed=batch(query,0);changed.books[1].title='Another guest result'
    assert(Cache.save(host,changed))
elseif stage=='stale-page' then
    assert(not shared)
    local first=batch(query,0);assert(Cache.save(host,first))
    assert(Cache.save(host,batch(query,20),first,true))
    assert(Cache.open(host,query,0))

    -- Another writer can extend the same saved list without invalidating
    -- the batches already on screen.
    local prior=host.discovery_state._cache_view
    assert(Cache.save(host,batch(query,20),first,true))
    press('Next batch')
    assert(host.discovery_state.cursor==20 and host.discovery_state._cache_view.generation==prior.generation
        and host.discovery_state._cache_view.serial~=prior.serial,'same-generation continuation stopped working')
    press('Previous batch')
    host.shelf_view.on_page_changed(2);flush_actions();focus(2)
    assert_position(2)
    local old_view,old_state=host.shelf_view,host.discovery_state

    local replacement=batch(query,0);replacement.books[1].title='Replacement first batch'
    local second=batch(query,20);second.books[1].title='Replacement second batch'
    assert(Cache.save(host,replacement) and replacement._cache_generation~=prior.generation)
    assert(Cache.save(host,second,replacement,true))
    press('Next batch')
    assert(host.shelf_view==old_view and host.discovery_state==old_state,
        'next batch moved from the visible list into a replacement cache')
    assert_position(2)

    assert(Cache.open(host,query,0))
    assert(host.discovery_state.books[1].title=='Replacement first batch','explicit reopen lost the updated list')
    press('Next batch')
    assert(host.discovery_state.books[1].title=='Replacement second batch','new list could not paginate')
elseif stage=='interrupted' then
    assert(not shared)
    host.isNetworkConnected=function() return true end
    host.isNetworkLinkAvailable=host.isNetworkConnected
    local tr=require('weread.lib.i18n').tr
    local revision='public'
    if personal then
        host.settings:set('api_key','synthetic-bookstore-key');assert(host.settings:flush())
        revision=assert(require('weread.lib.discovery_source').capture(host.settings)).revision
    end
    local status=429
    local attempts=home..'/bookstore-attempts'
    local expected=query
    host.client.request=function(self,options)
        assert(options.skip_cookie and options.persist_response_cookies==false)
        if personal then
            local data=self:json_decode(options.body)
            assert(options.diagnostic_api=='discovery' and data.api_name=='/store/search'
                and data.maxIdx==0 and data.keyword==expected.keyword)
        else
            local suffix='/'..expected.category_id..'?rank=1&maxIndex=0'
            assert(options.diagnostic_api=='public_category_books'
                and options.url:sub(-#suffix)==suffix)
        end
        local log=assert(io.open(attempts,'a'));assert(log:write(status,'\n'));assert(log:close())
        return nil,status
    end
    local message
    host.showInfo=function(_,text) message=text end
    host.showTransientInfo=host.showInfo
    local function seed_batches()
        local first,second=batch(query,0),batch(query,20)
        first.source_kind=personal and 'gateway' or 'public'
        second.source_kind=first.source_kind
        first.source_revision,second.source_revision=revision,revision
        second.history={0}
        assert(Cache.save(host,first) and Cache.save(host,second,first,true))
        return second
    end
    local live=seed_batches()
    local function open_live()
        host.discovery_state=live
        host:showBookstore()
    end
    for _,code in ipairs({429,503}) do
        status=code
        open_live()
        press('Previous batch')
        local saved=host.discovery_state
        assert(saved.cached and saved.cursor==0 and saved.books[1].bookId=='900001'
            and saved._cache_view.generation==live._cache_generation,
            'failed network pagination did not restore the saved batch')
        press('Next batch')
        assert(host.discovery_state.cached and host.discovery_state.cursor==20)
    end
    if personal then
        for _,key in ipairs({'rotated-synthetic-key',''}) do
            host.settings:set('api_key',key);assert(host.settings:flush())
            open_live()
            press('Previous batch')
            assert(host.discovery_state.cached and host.discovery_state.cursor==0
                and host.discovery_state._cache_view.generation==live._cache_generation,
                'changed or missing authorization prevented a local batch read')
        end
        host.settings:set('api_key','synthetic-bookstore-key');assert(host.settings:flush())
    end
    status=429
    open_live();host.shelf_view.on_page_changed(2);flush_actions();focus(2)
    local view=host.shelf_view
    local focused=assert(view:getFocusedBookId())
    assert(seed_batches()._cache_generation~=live._cache_generation)
    press('Previous batch')
    assert(host.discovery_state==live and host.shelf_view==view and view.page==2
        and view:getFocusedBookId()==focused and message==tr('Bookstore requests are limited. Please try again later.'),
        'limit response switched the visible list to a different generation')
    local other=personal and account_fallback or {kind='category',category_id='popular',category_title='Saved rank',rank=true}
    local other_first,other_second=batch(other,0),batch(other,20)
    other_first.source_kind,other_second.source_kind=live.source_kind,live.source_kind
    other_first.books[1].title='Saved first batch of another query'
    local saved_intro='Saved introduction for the selected book'
    other_first.books[1]._public_info={intro=saved_intro}
    other_second.books[1].title='Saved second batch of another query'
    other_second.history={0}
    assert(Cache.save(host,other_first) and Cache.save(host,other_second,other_first,true))
    if personal then
        local public=batch(other,0);public.source_kind='public';public.books[1].title='Public search with the same keyword'
        assert(Cache.save(host,public))
    end
    local function select(query_to_open)
        expected=query_to_open
        host:loadDiscoveryBatch(expected.kind,expected.keyword,0,false,false,expected)
        flush_actions();wait_for_store()
    end
    select(other)
    local result=host.discovery_state
    assert(result.cached and result.cursor==0 and result.books[1].title==other_first.books[1].title
        and result._cache_view.generation==other_first._cache_generation,
        'a rate-limited selection did not open its own saved list')
    host.shelf_view.on_select(result.books[1])
    local function check_cached_details()
        local details=assert(host._book_detail_view,'a saved bookstore card waited for a metadata request')
        assert(not host.book_metadata_context and details.data.intro==saved_intro
            and details.data.title==other_first.books[1].title,'cached details did not open from the selected saved result')
        details:onClose();flush_actions()
        assert(not host._book_detail_view and host.discovery_state==result)
    end
    check_cached_details()
    local list=host.shelf_view
    list.on_hold(result.books[1],list,list._discovery_current)
    local details_action
    for _,row in ipairs(assert(list._shelf_popup).buttons) do
        if row[1].text==tr('Book details') then details_action=row[1];break end
    end
    assert(details_action).callback();flush_actions()
    check_cached_details()
    press('Next batch')
    assert(host.discovery_state.cached and host.discovery_state.books[1].title==other_second.books[1].title)
    press('Previous batch')
    host.shelf_view.on_page_changed(2);flush_actions();focus(2)
    local current_view,current_state=host.shelf_view,host.discovery_state
    local current_focus=assert(current_view:getFocusedBookId())
    current_view.on_refresh();flush_actions();wait_for_store()
    local unsaved=personal and {kind='search',keyword='Uncached search'}
        or {kind='category',category_id='missing',category_title='Uncached rank',rank=true}
    select(unsaved)
    assert(host.discovery_state==current_state and host.shelf_view==current_view
        and current_view.page==2 and current_view:getFocusedBookId()==current_focus,
        'a failed refresh or an uncached selection changed the page or focus')
    host:showHome()
    assert(host.shelf_view._discovery_tab=='home' and host.discovery_state==current_state)
    select(other)
    assert(host.shelf_view._discovery_tab=='store' and host.discovery_state.cached
        and host.discovery_state.books[1].title==other_first.books[1].title,
        'the same saved query could not reopen from Home after a rate limit')
    local log=assert(io.open(attempts,'r'));local requests=log:read('*a');assert(log:close())
    assert(requests=='429\n503\n429\n429\n429\n429\n429\n','cached navigation issued an unexpected request')
else
    assert(shared and stage=='reopen-stale')
    host:openBookstore();wait_for_store()
    assert(host.discovery_state and host.discovery_state.kind=='search'
        and host.discovery_state.keyword==account_fallback.keyword and not host.discovery_state._shared_public_category,
        'obsolete public position opened a different generation')
end
if personal and (stage=='write' or stage=='reopen') then
    dofile(arg[1]..'/spec/koreader/saved_bookstore_search_case.lua')(host,stage,switch_account,wait_until,flush_actions,scope=='protected')
end
print('WEREAD_BOOKSTORE_POSITION='..scope..'/'..stage)
