-- Packaged reader, synthetic account and HTTP service: paginate and navigate.
require('setupkoenv')
local home,evidence=assert(os.getenv('KO_HOME')),assert(os.getenv('WEREAD_EVIDENCE'))
local missing=os.getenv('WEREAD_TEST_SEARCH_MISSING')=='1'
local checkpoint_kind=os.getenv('WEREAD_TEST_SEARCH_CHECKPOINT')
if checkpoint_kind=='' then checkpoint_kind=nil end
local catalog_missing=os.getenv('WEREAD_TEST_SEARCH_CATALOG_MISSING')=='1'
local renewal_test=os.getenv('WEREAD_TEST_SEARCH_RENEWAL')=='1'
local imported=os.getenv('WEREAD_TEST_SEARCH_CB')=='1'
local long_catalog=tonumber(os.getenv('WEREAD_TEST_SEARCH_LONG_CATALOG'))
local second_uid=long_catalog and tostring(long_catalog)
    or os.getenv('WEREAD_TEST_SEARCH_LARGE_UID')=='1' and '9007199254740993' or '2'
local current_fallback=os.getenv('WEREAD_TEST_SEARCH_CURRENT_FALLBACK')=='1'
local fallback_merge=os.getenv('WEREAD_TEST_SEARCH_FALLBACK_MERGE')=='1'
local fallback_early=os.getenv('WEREAD_TEST_SEARCH_FALLBACK_EARLY')=='1'
local select_chapter=os.getenv('WEREAD_TEST_SEARCH_SELECT_CHAPTER')=='1'
local select_resume=os.getenv('WEREAD_TEST_SEARCH_SELECT_RESUME')=='1'
local many_results=os.getenv('WEREAD_TEST_SEARCH_MANY')=='1'
local offline_fallback=os.getenv('WEREAD_TEST_SEARCH_OFFLINE_FALLBACK')=='1'
local saved_copies=os.getenv('WEREAD_TEST_SEARCH_SAVED_COPIES')=='1'
local no_login_fallback=os.getenv('WEREAD_TEST_SEARCH_NO_LOGIN_FALLBACK')=='1'
local empty_local=os.getenv('WEREAD_TEST_SEARCH_EMPTY_LOCAL')=='1'
local cancel_only=os.getenv('WEREAD_TEST_SEARCH_CANCEL_ONLY')=='1'
local cancel_resume=os.getenv('WEREAD_TEST_SEARCH_CANCEL_RESUME')=='1'
local local_download=os.getenv('WEREAD_TEST_SEARCH_LOCAL_DOWNLOAD')=='1'
local local_interrupt=os.getenv('WEREAD_TEST_SEARCH_LOCAL_INTERRUPT')=='1'
local local_restart=os.getenv('WEREAD_TEST_SEARCH_LOCAL_RESTART')=='1'
local reopened=os.getenv('WEREAD_TEST_SEARCH_REOPEN')=='1'
local test_return=os.getenv('WEREAD_TEST_SEARCH_RETURN')=='1'
local book_id=imported and 'CB_SyntheticResume' or '900001'
G_defaults=require('luadefaults'):open()
G_reader_settings=require('luasettings'):open(home..'/settings.reader.lua')
G_reader_settings:saveSetting('language','zh_CN')
G_reader_settings:saveSetting('extra_plugin_paths',{home..'/plugins'})
require('gettext').changeLang('zh_CN')
local Device=require('device');require('document/canvascontext'):init(Device)
local Loader=require('pluginloader')
Loader.enabled_plugins,Loader.disabled_plugins,Loader.loaded_plugins={},{},{}
for _i,entry in ipairs(Loader:_discover()) do if entry.name=='weread' then Loader:_load{entry} end end
assert(#Loader.enabled_plugins==1)
package.path=home..'/plugins/weread.koplugin/?.lua;'..package.path
local Content=require('weread.lib.content')
local Source=require('weread.lib.position_source')
local Identity=require('weread.lib.book_file_identity')
local settings=require('weread.lib.settings'):new()
assert(settings.mock_endpoint and settings.data_dir:match('/weread%-mock$'))
if not no_login_fallback then
    settings:update_auth({account={user_vid='900000',name='Synthetic'},
        cookies={wr_vid='900000',wr_skey='synthetic-search-session'}},{replace_cookies=true})
end
local chapters={{chapterUid='1',chapterIdx=1,title='合成第一章',wordCount=1000},
    {chapterUid=second_uid,chapterIdx=long_catalog or 2,title='合成第二章',wordCount=1000}}
local book={book_id=book_id,bookId=book_id,bookVersion=7,title='合成书内搜索',chapters=chapters,cached_chapters={}}
if local_interrupt or test_return then
    local account=require('weread.lib.crypto').sha256_hex('weread-library:900000'):sub(1,20)
    if reopened then
        local prior=assert(settings:get_book(book_id))
        assert(prior.pending_upload_reason=='synthetic_pending' and prior.pending_upload_position.chapter_offset==19,
            'pending position was not retained across restart')
    end
    book.pending_upload_position={book_id=book_id,chapter_uid='1',chapter_offset=19,percent=12}
    book.pending_upload_reason='synthetic_pending';book.pending_upload_account=account
end
local bodies,sources={},{ }
for _i,chapter in ipairs(chapters) do
    local uid=chapter.chapterUid
    bodies[uid]='<html><body><p>chapter '..uid..' '..string.rep('ordinary synthetic text ',80)..'amberneedle</p></body></html>'
    if many_results and uid=='2' then
        bodies[uid]=bodies[uid]:gsub('amberneedle</p>',string.rep('amberneedle ',59)..'amberneedle</p>')
    elseif (fallback_merge or select_chapter) and uid=='2' then
        local suffix='amberneedle more synthetic words amberneedle'
        if fallback_early or select_chapter then suffix=suffix..' more synthetic words amberneedle' end
        bodies[uid]=bodies[uid]:gsub('amberneedle</p>',suffix..'</p>')
    end
    sources[uid]=assert(Source.capture(book,chapter,bodies[uid],'web_xhtml'))
    if not missing or uid=='1' then
        book.cached_chapters[uid]=Content.save_book_epub(settings,book,{chapter},bodies,'search-'..uid,{},nil,nil,Identity.capture(book),sources)
    end
end
if long_catalog then
    local last=chapters[2]
    for i=2,long_catalog-1 do
        chapters[i]={chapterUid=tostring(i),chapterIdx=i,title='未下载章节 '..i,wordCount=1000}
    end
    chapters[long_catalog]=last
end
book.cached_file=book.cached_chapters[current_fallback and second_uid or '1']
if catalog_missing then book.chapters=nil end
settings:set('books',{[book_id]=book})
settings:set('sync',{pull_on_open=false,upload_on_close=false})
local cache=settings:get('cache',{});cache.auto_prefetch_next_chapter=false;settings:set('cache',cache)
local report=settings:get('read_report',{});report.enabled=false;settings:set('read_report',report);settings:flush()
if not catalog_missing then assert(Content.save_catalog_cache(require('weread.lib.client'):new(settings),settings,book,chapters)) end
local ffi=require('ffi')
pcall(ffi.cdef,'void *mmap(void *, unsigned long, int, int, int, long);')
local memory=ffi.C.mmap(nil,4096,3,0x21,-1,0);assert(memory~=ffi.cast('void *',-1))
local network=ffi.cast('int *',memory);network[0]=0
local Client=require('weread.lib.client');local request=Client.request
function Client:request(options) network[0]=network[0]+1;return request(self,options) end
local UI=require('ui/uimanager');UI:setRunForeverMode();UI:setInputTimeout(0)
local socket=require('socket')
local reader=require('apps/reader/readerui'):new{dimen=Device.screen:getSize(),
    document=require('document/documentregistry'):openDocument(book.cached_file)}
UI:show(reader)
UI:shiftScheduledTasksBy(-1e9);UI:handleInput()
local function wait(predicate)
    local deadline=socket.gettime()+30
    while not predicate() do
        UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
        assert(socket.gettime()<deadline,'book search UI timed out')
    end
end
local return_fixture,departure
if test_return then
    local directory=assert(debug.getinfo(1,'S').source:match('^@(.*/)'))
    return_fixture=dofile(directory..'online_search_return_fixture.lua')
end
local function hit_item(menu,wanted)
    local count=0
    for _i,item in ipairs(menu.item_table) do
        if item.text:find(' · ',1,true) then
            count=count+1;if count==wanted then return item end
        end
    end
    error('search result not found')
end
local plugin=assert(reader.weread)
plugin.isNetworkOnline=function() return true end;plugin.isNetworkConnected=plugin.isNetworkOnline
if no_login_fallback then
    plugin.settings:reset_account()
    assert(not plugin.settings:get_auth_scope() and not plugin.library_db:accountKey())
    local before=tonumber(network[0])
    assert(plugin:showEndOfBookDialog(book_id))
    wait(function() return not plugin._cached_chapter_open end)
    local dialog=assert(UI:getTopmostVisibleWidget());local selected
    for _i,row in ipairs(dialog.buttons) do for _j,item in ipairs(row) do
        if item.text==require('weread.lib.i18n').tr('Search entire book') then selected=item end
    end end
    assert(selected);selected.callback()
    wait(function() return plugin._cached_book_search_owner and plugin._cached_book_search_owner.input end)
    local cached=assert(plugin._cached_book_search_owner)
    assert(not plugin._book_search_owner)
    cached.input:setInputText('amberneedle');cached.input.buttons[1][2].callback()
    wait(function() return cached.finished and not cached.job end)
    assert(#cached.value==2 and tonumber(network[0])==before,'signed-out fallback missed cached results or used network')
    plugin:cancelBookSearch()
    print('\nWEREAD_BOOK_SEARCH_UI='..require('json').encode({result='PASS',signed_out_entry=true,
        offline_results=2,network_requests=0}))
    os.exit(0)
end
if empty_local then
    assert(require('weread.ui.book_search').open(plugin,book_id,chapters))
    local owner=assert(plugin._book_search_owner)
    owner.input:setInputText('amberneedle');owner.input.buttons[1][2].callback()
    wait(function() return owner.state and owner.state.finished and not owner.job end)
    assert(#owner.value==0)
    local action
    for _i,item in ipairs(owner.menu.item_table) do
        if item.text==require('weread.lib.i18n').tr('Search downloaded chapters') then action=item end
    end
    assert(action,'empty online results have no local search action')
    local before=tonumber(network[0]);owner.menu:onMenuSelect(action)
    wait(function() return plugin._cached_book_search_owner and plugin._cached_book_search_owner.input end)
    local cached=assert(plugin._cached_book_search_owner)
    assert(plugin._book_search_owner==owner and cached.input:getInputText()=='amberneedle')
    cached.input.buttons[1][2].callback();wait(function() return cached.finished and not cached.job end)
    assert(#cached.value==2 and tonumber(network[0])==before,'local search missed results or used network')
    plugin:cancelBookSearch()
    print('\nWEREAD_BOOK_SEARCH_UI='..require('json').encode({result='PASS',empty_online=true,
        local_results=2,local_network_requests=0}))
    os.exit(0)
end
local control,count
if renewal_test or offline_fallback or many_results then
    local http,ltn12=require('socket.http'),require('ltn12')
    local endpoint=settings.mock_endpoint
    control=function(value)
        local bytes=plugin.client:json_encode(value)
        local _,code=http.request{url=endpoint..'/__control',proxy=endpoint,method='POST',
            headers={['content-type']='application/json',['content-length']=#bytes},source=ltn12.source.string(bytes),sink=ltn12.sink.null()}
        assert(code==200)
    end
    count=function(path)
        local chunks={};local _,code=http.request{url=endpoint..'/__state',proxy=endpoint,sink=ltn12.sink.table(chunks)}
        assert(code==200);local total=0
        for _i,value in ipairs(plugin.client:json_decode(table.concat(chunks)).totals) do
            if value.path==path then total=total+value.count end
        end
        return total
    end
end
if offline_fallback then
    local _=require('weread.lib.i18n').tr
    wait(function() return plugin.progress_sync.current_book_id==book_id end)
    local startup_notice=UI:getTopmostVisibleWidget()
    if startup_notice and startup_notice~=reader then UI:close(startup_notice) end
    local network_before=tonumber(network[0])
    plugin.isNetworkOnline=function() return false end;plugin.isNetworkConnected=plugin.isNetworkOnline
    assert(plugin:showEndOfBookDialog(book_id))
    wait(function() return not plugin._cached_chapter_open end)
    local dialog=assert(UI:getTopmostVisibleWidget());local selected
    for _i,row in ipairs(dialog.buttons) do for _j,item in ipairs(row) do
        if item.text==_('Search entire book') then selected=item end
    end end
    assert(selected);selected.callback()
    wait(function() return plugin._cached_book_search_owner and plugin._cached_book_search_owner.input end)
    local cached=assert(plugin._cached_book_search_owner)
    assert(not plugin._book_search_owner)
    cached.input:setInputText('amberneedle');cached.input.buttons[1][2].callback()
    wait(function() return cached.finished and not cached.job end)
    assert(#cached.value==2 and tonumber(network[0])==network_before,'offline entry missed cached matches or used network')
    plugin:cancelBookSearch()

    plugin.isNetworkOnline=function() return true end;plugin.isNetworkConnected=plugin.isNetworkOnline
    local Search=require('weread.ui.book_search')
    local original_searches=count('/web/book/search_v2')
    control{match='/web/book/search_v2',times=2,status=401,web_renewal_mode='rotate'}
    assert(Search.open(plugin,book_id,chapters))
    local expired=assert(plugin._book_search_owner)
    expired.input:setInputText('amberneedle');expired.input.buttons[1][2].callback()
    wait(function() return plugin._cached_book_search_owner and plugin._cached_book_search_owner.input end)
    cached=assert(plugin._cached_book_search_owner)
    assert(cached.online_owner==expired and cached.input:getInputText()=='amberneedle'
        and count('/web/book/search_v2')==original_searches+2 and count('/web/login/renewal')==1,
        'failed initial search did not offer its query locally after one renewal')
    local before_local=tonumber(network[0])
    cached.input.buttons[1][2].callback();wait(function() return cached.finished and not cached.job end)
    assert(#cached.value==2 and tonumber(network[0])==before_local,'login fallback missed results or used network')
    cached.menu:onClose()
    assert(plugin._book_search_owner==expired and expired.state.pages==0 and UI:getTopmostVisibleWidget()==expired.menu,
        'closing downloaded results did not return to the original online query')
    plugin:cancelBookSearch()

    local owner
    for _i,status in ipairs({408,503}) do
        local before_search=count('/web/book/search_v2')
        control{match='/web/book/search_v2',times=1,status=status}
        assert(Search.open(plugin,book_id,chapters))
        owner=assert(plugin._book_search_owner)
        owner.input:setInputText('amberneedle');owner.input.buttons[1][2].callback()
        wait(function() return plugin._cached_book_search_owner and plugin._cached_book_search_owner.input end)
        cached=assert(plugin._cached_book_search_owner)
        assert(cached.online_owner==owner and cached.input:getInputText()=='amberneedle' and owner.state.pages==0
            and count('/web/book/search_v2')==before_search+1 and count('/web/login/renewal')==1,
            'first-page service failure lost its query or tried another online operation')
        local before_service_fallback=tonumber(network[0])
        cached.input.buttons[1][2].callback();wait(function() return cached.finished and not cached.job end)
        assert(#cached.value==2 and tonumber(network[0])==before_service_fallback,
            'service failure fallback missed downloaded results or used the network')
        cached.menu:onClose()
        assert(plugin._book_search_owner==owner and owner.state.pages==0 and UI:getTopmostVisibleWidget()==owner.menu
            and owner.menu.item_table[1].text==_('Retry search'),
            'returning from the service failure fallback lost the first-page retry')
    end
    owner.menu:onMenuSelect(owner.menu.item_table[1])
    wait(function() return owner.state and owner.state.pages==1 and not owner.job end)
    assert(#owner.value==1 and not owner.state.finished)
    local before_disconnect=tonumber(network[0]);local warned=false
    local show_offline=plugin.showOffline
    function plugin:showOffline(...) warned=true;return show_offline(self,...) end
    plugin.isNetworkOnline=function() return false end;plugin.isNetworkConnected=plugin.isNetworkOnline
    owner.menu:onMenuSelect(owner.menu.item_table[1])
    assert(warned and owner.state.pages==1 and #owner.value==1 and not owner.job,
        'disconnect discarded the online page')
    local warning=UI:getTopmostVisibleWidget();if warning and warning~=owner.menu then UI:close(warning) end
    assert(tonumber(network[0])==before_disconnect)
    plugin.isNetworkOnline=function() return true end;plugin.isNetworkConnected=plugin.isNetworkOnline
    control{match='/web/book/search_v2',times=1,status=401,web_renewal_mode='rotate'}
    local auth=require('weread.lib.web_authorization')
    local original_run=auth.run
    network[1]=0
    auth.run=function(...)
        local result=original_run(...)
        network[1]=1
        socket.sleep(8)
        return result
    end
    local items,state=owner.menu.item_table,owner.state
    local anchor=assert(reader.document:getXPointer())
    owner.menu:onMenuSelect(items[1])
    wait(function() return owner.recovery and network[1]==1 end)
    assert(count('/web/login/renewal')==2 and plugin.web_renewal.store:read().phase=='pending')
    local pid=assert(plugin.web_renewal.worker.job).pid
    before_disconnect=tonumber(network[0]);warned=false
    plugin.isNetworkOnline=function() return false end;plugin.isNetworkConnected=plugin.isNetworkOnline
    plugin:onNetworkDisconnected()
    assert(warned and not owner.job and not owner.recovery and not plugin._web_renewal_request
        and plugin._book_search_owner==owner and owner.state==state and owner.menu.item_table==items
        and #owner.value==1 and reader.document:getXPointer()==anchor,
        'disconnect during renewal discarded the result or changed the reading page')
    wait(function() return require('ffi/util').isSubProcessDone(pid) end)
    auth.run=original_run
    assert(plugin.web_renewal.store:read().phase=='pending' and count('/web/login/renewal')==2,
        'disconnect replayed or erased the unconfirmed renewal')
    warning=UI:getTopmostVisibleWidget();if warning and warning~=owner.menu then UI:close(warning) end
    local fallback
    for _i,item in ipairs(owner.menu.item_table) do if item.text==_('Search downloaded chapters') then fallback=item end end
    assert(fallback,'disconnect did not offer cached search');owner.menu:onMenuSelect(fallback)
    wait(function() return plugin._cached_book_search_owner and plugin._cached_book_search_owner.input end)
    cached=assert(plugin._cached_book_search_owner)
    assert(plugin._book_search_owner==owner and cached.input:getInputText()=='amberneedle')
    cached.input.buttons[1][2].callback();wait(function() return cached.finished and not cached.job end)
    assert(#cached.value==2 and tonumber(network[0])==before_disconnect,'disconnect fallback made a request or missed results')
    cached.menu:onClose()
    assert(plugin._book_search_owner==owner and owner.state==state and owner.menu.item_table==items
        and UI:getTopmostVisibleWidget()==owner.menu,'closing downloaded results did not restore the original disconnected list')
    plugin:cancelBookSearch()
    print('\nWEREAD_BOOK_SEARCH_UI='..require('json').encode({result='PASS',offline_entry=true,disconnect_fallback=true,
        cloud_results_preserved=true,offline_results=2,offline_network_requests=0,renewal_pending_preserved=true,
        expired_login_fallback=true,service_failure_fallback=true}))
    os.exit(0)
end
local last_info
if renewal_test or checkpoint_kind or many_results or saved_copies then
    local show_info=plugin.showInfo
    function plugin:showInfo(message,...) last_info=message;return show_info(self,message,...) end
end
if local_download or checkpoint_kind or test_return then
    wait(function() return plugin.progress_sync.current_book_id==book_id end)
    local startup_notice=UI:getTopmostVisibleWidget()
    if startup_notice and startup_notice~=reader then UI:close(startup_notice) end
end
assert(plugin:showEndOfBookDialog(book_id))
wait(function() return not plugin._cached_chapter_open end)
local quick=assert(UI:getTopmostVisibleWidget())
local button
for _i,row in ipairs(quick.buttons) do for _j,item in ipairs(row) do
    if item.text==require('weread.lib.i18n').tr('Search entire book') then button=item end
end end
assert(button and button.enabled~=false);button.callback()
wait(function() return plugin._book_search_owner and plugin._book_search_owner.input end)
assert(type(plugin._book_search_owner.chapters)=='function' and not plugin._book_search_owner.job,
    'online search loaded the local catalog before accepting a query')
local Search=require('weread.lib.book_search')
-- A cancelled first request must not dispatch after the busy indicator closes.
local original_fetch=Search.fetch
Search.fetch=function(...) socket.sleep(.8);return original_fetch(...) end
local original_reader=Content.ensure_reader_state
if catalog_missing then Content.ensure_reader_state=function(...) socket.sleep(.8);return original_reader(...) end end
local before_cancel=tonumber(network[0])
local owner=plugin._book_search_owner;owner.input:setInputText('amberneedle');owner.input.buttons[1][2].callback()
wait(function() return owner.worker and owner.worker.job end)
local cancelled_pid=owner.worker.job.pid;assert(plugin.busy_message)
plugin.busy_message:onTapClose()
wait(function() return require('ffi/util').isSubProcessDone(cancelled_pid) end)
assert(not owner.job and tonumber(network[0])==before_cancel,'cancelled search dispatched a request')
Search.fetch=original_fetch
Content.ensure_reader_state=original_reader
local cancelled_local
for _i,item in ipairs(owner.menu.item_table) do
    if item.text==require('weread.lib.i18n').tr('Search downloaded chapters') then cancelled_local=item end
end
assert(cancelled_local,'cancelled search did not offer downloaded chapters')
if cancel_only or cancel_resume then
    owner.menu:onMenuSelect(cancelled_local)
    wait(function() return plugin._cached_book_search_owner and plugin._cached_book_search_owner.input end)
    local cancelled_cached=assert(plugin._cached_book_search_owner)
    assert(plugin._book_search_owner==owner and cancelled_cached.input:getInputText()=='amberneedle')
    cancelled_cached.input.buttons[1][2].callback()
    wait(function() return cancelled_cached.finished and not cancelled_cached.job end)
    assert(#cancelled_cached.value==2 and tonumber(network[0])==before_cancel,
        'cancelled search fallback lost downloaded results or made a request')
    cancelled_cached.menu:onClose()
    assert(plugin._book_search_owner==owner and UI:getTopmostVisibleWidget()==owner.menu
        and tonumber(network[0])==before_cancel,'cancelled query was lost when closing the downloaded results')
    if cancel_only then
        plugin:cancelBookSearch()
        print('\nWEREAD_BOOK_SEARCH_UI='..require('json').encode({result='PASS',cancelled_search=true,
            catalog_missing=catalog_missing,local_results=2,network_requests=0}))
        os.exit(0)
    end
end
if renewal_test then
    control{match='/web/book/search_v2',times=1,status=401,web_renewal_mode='rotate'}
end
do
    local retry
    for _i,item in ipairs(owner.menu.item_table) do
        if item.text==require('weread.lib.i18n').tr('Retry search') then retry=item end
    end
    assert(retry,'cancelled search could not be retried');owner.menu:onMenuSelect(retry)
end
if current_fallback then
    if fallback_early then
        wait(function() return owner.state and owner.state.pages==1 and not owner.job end)
        local action
        for _i,item in ipairs(owner.menu.item_table) do
            if item.text==require('weread.lib.i18n').tr('Search from current chapter') then action=item end
        end
        assert(action and #owner.value==1);owner.menu:onMenuSelect(action)
        wait(function() return owner.fallback_attempted and owner.state.pages==2 and not owner.job end)
        assert(#owner.value==2 and not owner.state.finished and owner.state.hit_count==2)
        local next_page
        for _i,item in ipairs(owner.menu.item_table) do
            if item.text==require('weread.lib.i18n').tr('Load more results') then next_page=item end
        end
        assert(next_page);owner.menu:onMenuSelect(next_page)
        wait(function() return owner.state.pages==3 and not owner.job end)
    else wait(function() return owner.fallback_attempted and owner.state.pages==2 and not owner.job end) end
    assert(#owner.value==(fallback_early and 3 or fallback_merge and 2 or 1)
        and owner.value[1].chapter_uid==second_uid and owner.state.finished)
    if fallback_merge then assert(owner.value[1].start<owner.value[2].start and owner.state.hit_count==(fallback_early and 3 or 2)) end
    local expected=assert(require('weread.lib.book_search_target').project(bodies[second_uid],book_id,owner.value[1]))
    owner.menu:onMenuSelect(hit_item(owner.menu,1))
    wait(function()
        local held=plugin.progress_sync and plugin.progress_sync:current_source_target()
        return not owner.navigation and plugin.source_navigation and plugin.source_navigation.state=='ready'
            and held and held.chapter_uid==second_uid and held.chapter_offset==expected.chapter_offset
    end)
    assert(reader.document:isXPointerInCurrentPage(assert(plugin.progress_sync.source_anchor).xpointer))
    assert(not plugin.progress_sync.verified and not plugin.read_report.job)
    local result={result='PASS',pages=fallback_early and 3 or 2,results=fallback_early and 3 or fallback_merge and 2 or 1,
        verified_navigation=true,network_worker=true,downloaded=false,catalog_downloaded=catalog_missing,
        imported_search=true,current_fallback=true}
    if fallback_merge then result.merged=true end
    if fallback_early then result.early=true end
    print('\nWEREAD_BOOK_SEARCH_UI='..require('json').encode(result))
    os.exit(0)
end
if select_chapter then
    local tr=require('weread.lib.i18n').tr
    local function item(label)
        for _i,row in ipairs(owner.menu.item_table) do if row.text==tr(label) then return row end end
        error('missing search action: '..label)
    end
    wait(function() return owner.state and owner.state.pages==1 and not owner.job end)
    assert(#owner.value==(many_results and 50 or 1) and not owner.state.finished)
    local function first_page(label)
        for index,row in ipairs(owner.menu.item_table) do
            if row.text==tr(label) then return owner.menu.page==1 and index<=owner.menu.perpage end
        end
        return false
    end
    if many_results then
        assert(first_page('Search from another chapter') and first_page('Search results may be incomplete for this book.'),
            'long results hid the chapter action or warning beyond the first page')
        UI:forceRePaint();Device.screen:shot(evidence..'/search-actions-first-page.png')
        local menu,state=owner.menu,owner.state
        local items=menu.item_table
        assert(menu.page_num>1)
        menu:onGotoPage(2)
        local x,y,layout=menu.selected.x,menu.selected.y,menu.layout
        for _,status in ipairs({503,429}) do
            local before=count('/web/book/search_v2')
            control{match='/web/book/search_v2',times=1,status=status}
            last_info=nil
            menu:onMenuSelect(item('Load more results'))
            wait(function() return not owner.job and not owner.recovery and last_info end)
            assert(menu.item_table==items and menu.layout==layout and menu.page==2
                and menu.selected.x==x and menu.selected.y==y and owner.state==state and #owner.value==50,
                'failed pagination rebuilt the result screen or changed the cursor')
            assert(count('/web/book/search_v2')==before+1,'failed pagination sent an extra search request')
            local warning=UI:getTopmostVisibleWidget()
            if warning and warning~=menu then UI:close(warning) end
        end
        local before=tonumber(network[0])
        menu:onMenuSelect(item('Search downloaded chapters'))
        local cached=assert(plugin._cached_book_search_owner)
        assert(cached.input:getInputText()=='amberneedle')
        cached.input.buttons[1][1].callback()
        assert(UI:getTopmostVisibleWidget()==menu and menu.item_table==items and menu.layout==layout and menu.page==2
            and menu.selected.x==x and menu.selected.y==y and owner.state==state and tonumber(network[0])==before,
            'closing downloaded search changed the online result page or retried a request')
        menu:onGotoPage(1)
    end
    local original=owner.state;owner.menu:onMenuSelect(item('Search from another chapter'))
    local picker=assert(owner.menu._shelf_popup)
    assert(picker.title==tr('Choose a chapter to search') and #picker.item_table==2)
    UI:forceRePaint();Device.screen:shot(evidence..'/search-chapter-picker.png')
    require('weread.ui.shelf_popup').close(owner.menu)
    assert(owner.state==original and not owner.job,'cancelling the chapter picker changed the search')
    owner.menu:onMenuSelect(item('Search from another chapter'));picker=assert(owner.menu._shelf_popup)
    picker:onMenuSelect(picker.item_table[2])
    if select_resume then
        wait(function() return owner.manual_origin and owner.state.pages==2 and not owner.job end)
        local cursor=owner.state.cursor.start
        assert(cursor>0 and #owner.value==(many_results and 50 or 2),'selected chapter did not retain its first page')
        if many_results then
            assert(first_page('Return to previous search') and first_page('Search results may be incomplete for this book.'),
                'long selected-chapter results hid the return action or warning')
            UI:forceRePaint();Device.screen:shot(evidence..'/search-return-first-page.png')
        end
        owner.menu:onMenuSelect(item('Return to previous search'))
        assert(owner.state==original and owner.manual_cursors[second_uid].state.cursor.start==cursor)
        owner.menu:onMenuSelect(item('Search from another chapter'));picker=assert(owner.menu._shelf_popup)
        assert(picker.item_table[2].mandatory==tr('Continue'),'unfinished chapter was not marked for continuation')
        UI:forceRePaint();Device.screen:shot(evidence..'/search-chapter-resume.png')
        picker:onMenuSelect(picker.item_table[2])
        assert(owner.state.cursor.start==cursor,'selected chapter restarted from its beginning')
        wait(function() return owner.state==original and owner.state.pages==3 and not owner.job end)
        assert(not owner.manual_cursors[second_uid] and #owner.value==(many_results and 60 or 3),'completed chapter cursor was retained')
    else wait(function() return owner.state==original and owner.state.pages==2 and not owner.job end) end
    local combined=many_results and 60 or select_resume and 3 or 2
    assert(#owner.value==combined and owner.value[1].start<owner.value[2].start and owner.state.hit_count==combined,
        'selected chapter was not merged or original cursor was lost')
    owner.menu:onMenuSelect(item('Load more results'))
    wait(function() return owner.state.pages==(select_resume and 4 or 3) and owner.state.finished and not owner.job end)
    assert(#owner.value==(many_results and 60 or 3) and owner.value[3].start>owner.value[2].start,'original cursor could not continue')
    local expected=assert(require('weread.lib.book_search_target').project(bodies[second_uid],book_id,owner.value[1]))
    owner.menu:onMenuSelect(hit_item(owner.menu,1))
    wait(function()
        local instance=require('apps/reader/readerui').instance
        if instance and instance.weread then reader=instance;plugin=instance.weread end
        local held=plugin.progress_sync and plugin.progress_sync:current_source_target()
        return not owner.navigation and plugin.source_navigation and plugin.source_navigation.state=='ready'
            and held and held.chapter_uid==second_uid and held.chapter_offset==expected.chapter_offset
    end)
    assert(reader.document:isXPointerInCurrentPage(assert(plugin.progress_sync.source_anchor).xpointer))
    assert(not plugin.progress_sync.verified and not plugin.read_report.job)
    local summary={result='PASS',pages=select_resume and 4 or 3,results=many_results and 60 or 3,
        selected_chapter=true,previous_cursor_preserved=true,verified_navigation=true,imported_search=true}
    if select_resume then summary.selected_cursor_resumed=true end
    if many_results then summary.first_page_actions_visible=true;summary.failed_page_focus_preserved=true end
    print('\nWEREAD_BOOK_SEARCH_UI='..require('json').encode(summary))
    os.exit(0)
end
wait(function() return owner.state and owner.state.pages==1 and not owner.job end)
assert(#owner.value==1 and owner.value[1].source_verified==false)
if imported then
    local warned=false
    for _i,row in ipairs(owner.menu.item_table) do
        if row.text==require('weread.lib.i18n').tr('Search results may be incomplete for this book.') then warned=true;break end
    end
    assert(warned)
    if local_download then
        local function action(menu,label)
            for _i,item in ipairs(menu.item_table) do
                if item.text==require('weread.lib.i18n').tr(label) then return item end
            end
            error('search action missing: '..label)
        end
        local before=tonumber(network[0]);owner.menu:onMenuSelect(action(owner.menu,'Search downloaded chapters'))
        wait(function() return plugin._cached_book_search_owner and plugin._cached_book_search_owner.input end)
        local cached=plugin._cached_book_search_owner
        assert(cached.input:getInputText()=='amberneedle');cached.input.buttons[1][2].callback()
        wait(function() return cached.finished and not cached.job end)
        assert(#cached.value==1 and cached.missing==1 and tonumber(network[0])==before)
        local download_action=action(cached.menu,'Download full book and search again')
        assert(download_action.text=='下载全书并重新搜索','download action was not translated')
        cached.menu:onMenuSelect(download_action)
        local confirm=assert(cached.download.confirm)
        assert(confirm.text=='下载全部 2 章后，重新搜索已下载内容吗？','download confirmation was not translated')
        confirm.cancel_callback()
        assert(not cached.download and tonumber(network[0])==before,'cancelled full download started network activity')
        cached.menu:onMenuSelect(action(cached.menu,'Download full book and search again'))
        confirm=assert(cached.download.confirm);confirm.ok_callback()
        if local_interrupt and not reopened then
            wait(function() return plugin.downloader._active_job and plugin.downloader._active_job.completed_count>=1 end)
            local first_job=assert(plugin.downloader._active_job)
            plugin:cancelBookSearch()
            wait(function() return not plugin.downloader._active_job end)
            assert(first_job.cancelled and not plugin._cached_book_search_owner and reader.document.file==book.cached_file,
                'closing search did not stop its download')
            local saved=assert(plugin.settings:get_book(book_id))
            assert(saved.pending_upload_reason=='synthetic_pending' and saved.pending_upload_position.chapter_offset==19,
                'cancelling the download changed the pending position')
            if local_restart then
                print('\nWEREAD_SEARCH_DOWNLOAD_PAUSED='..require('json').encode({result='PASS',checkpoint=true}))
                os.exit(0)
            end
            assert(require('weread.ui.cached_book_search').open(plugin,book_id,chapters,'amberneedle'))
            cached=assert(plugin._cached_book_search_owner);cached.input.buttons[1][2].callback()
            wait(function() return cached.finished and not cached.job end)
            assert(cached.missing==1 and #cached.value==1)
            cached.menu:onMenuSelect(action(cached.menu,'Download full book and search again'))
            confirm=assert(cached.download.confirm);confirm.ok_callback()
            wait(function()
                local job=plugin.downloader._active_job
                return job and job~=first_job and job.completed_count>=1 and job.index>=2
            end)
            assert(plugin.downloader._active_job~=first_job and plugin.downloader._active_job.index>=2,
                'resumed download did not restore completed chapters')
        elseif local_restart and reopened then
            wait(function()
                local job=plugin.downloader._active_job
                return job and job.completed_count>=1 and job.index>=2
            end)
        end
        wait(function() return cached.finished and not cached.job and not cached.download and cached.checked==2 end)
        assert(#cached.value==2 and cached.missing==0 and tonumber(network[0])>before,'full download did not fill search coverage')
        if local_interrupt then
            local saved=assert(plugin.settings:get_book(book_id))
            assert(saved.pending_upload_reason=='synthetic_pending' and saved.pending_upload_position.chapter_offset==19,
                'resuming the download changed the pending position')
        end
        assert(reader.document.file==book.cached_file,'download replaced the current reader document')
        local expected=cached.value[2].offset;cached.menu:onMenuSelect(cached.menu.item_table[2])
        wait(function()
            local instance=require('apps/reader/readerui').instance
            if instance and instance.weread then reader=instance;plugin=instance.weread end
            local held=plugin.progress_sync and plugin.progress_sync:current_source_target()
            return plugin.source_navigation and plugin.source_navigation.state=='ready'
                and held and held.chapter_uid==second_uid and held.chapter_offset==expected
        end)
        assert(reader.document:isXPointerInCurrentPage(assert(plugin.progress_sync.source_anchor).xpointer))
        assert(not plugin.progress_sync.verified and not plugin.read_report.job)
        local result={result='PASS',local_download_search=true,unavailable_before=1,results=2,
            cancel_safe=true,current_file_preserved=true,navigation_verified=true}
        if local_interrupt then result.interrupted_resume_verified=true end
        print('\nWEREAD_BOOK_SEARCH_UI='..require('json').encode(result))
        os.exit(0)
    end
end
if not missing and not renewal_test then
        local local_action
        for _i,item in ipairs(owner.menu.item_table) do
            if item.text==require('weread.lib.i18n').tr('Search downloaded chapters') then local_action=item end
        end
        assert(local_action,'online results have no local search action')
        local network_before=tonumber(network[0])
        local state,menu=owner.state,owner.menu
        local items,page,x,y=menu.item_table,menu.page,menu.selected.x,menu.selected.y
        owner.menu:onMenuSelect(local_action)
        wait(function() return plugin._cached_book_search_owner and plugin._cached_book_search_owner.input end)
        local cached=plugin._cached_book_search_owner
        assert(plugin._book_search_owner==owner and cached.input:getInputText()=='amberneedle','local search lost the query')
        cached.input.buttons[1][1].callback()
        assert(UI:getTopmostVisibleWidget()==menu and not plugin._cached_book_search_owner)
        menu:onMenuSelect(local_action)
        cached=assert(plugin._cached_book_search_owner)
        cached.input.buttons[1][2].callback()
        wait(function() return cached.finished and not cached.job end)
        assert(#cached.value==2 and tonumber(network[0])==network_before,'downloaded search missed results or used network')
        cached.menu:onClose()
        assert(plugin._book_search_owner==owner and not plugin._cached_book_search_owner and owner.state==state
            and owner.menu==menu and menu.item_table==items and menu.page==page and menu.selected.x==x and menu.selected.y==y
            and UI:getTopmostVisibleWidget()==menu and tonumber(network[0])==network_before,
            'returning from downloaded search lost the online results, focus or cursor')
end
if renewal_test then
    assert(not owner.recovery and count('/web/login/renewal')==1 and count('/web/book/search_v2')==2)
    assert(plugin.settings:get('cookies').wr_skey=='XXXrenewed-native' and plugin.web_renewal.store:read().phase=='done')
    control{match='/web/book/search_v2',times=-1,status=401,web_renewal_mode='rotate'}
    owner.menu:onMenuSelect(owner.menu.item_table[1])
    wait(function() return not owner.job and not owner.recovery end)
    assert(owner.state.pages==1 and #owner.value==1 and count('/web/login/renewal')==2
        and count('/web/book/search_v2')==4,'repeated 401 lost the page or retried renewal')
    assert(last_info==require('weread.lib.i18n').tr('The search login is unavailable. Check your login and try again. Existing results are kept.'))
    owner.menu:onMenuSelect(owner.menu.item_table[1])
    wait(function() return not owner.job and not owner.recovery end)
    assert(owner.state.pages==1 and #owner.value==1 and count('/web/login/renewal')==2
        and count('/web/book/search_v2')==5,'manual retry renewed an unchanged failed page')
    control{match='/web/book/search_v2',times=1,status=429}
    owner.menu:onMenuSelect(owner.menu.item_table[1])
    wait(function() return not owner.job and not owner.recovery end)
    assert(owner.state.pages==1 and #owner.value==1 and count('/web/login/renewal')==2
        and count('/web/book/search_v2')==6,'429 retried login or lost the page')
    assert(last_info==require('weread.lib.i18n').tr('Search requests are temporarily limited. Wait and try again. Existing results are kept.'))
    control{match='',times=0,delay=0}
end
local worker_used=owner.worker~=nil
assert(owner.menu.item_table[1].text==require('weread.lib.i18n').tr('Load more results'))
owner.menu:onMenuSelect(owner.menu.item_table[1])
wait(function() return owner.state.pages==2 and not owner.job end)
assert(owner.state.finished and #owner.value==2 and owner.value[2].chapter_uid==second_uid)
if long_catalog then assert(#owner.chapters==long_catalog and owner.state.order[second_uid]==long_catalog) end
UI:forceRePaint();Device.screen:shot(evidence..'/book-search-results.png')
local expected=assert(require('weread.lib.book_search_target').project(bodies[second_uid],book_id,owner.value[2]))
local before_navigation=tonumber(network[0])
if saved_copies then
    local good=assert(book.cached_chapters[second_uid])
    local archive=assert(require('weread.lib.cached_book_search').snapshot(good,book_id,second_uid))
    local damaged=good..'.damaged.epub'
    local fixture=assert(debug.getinfo(1,'S').source:match('^@(.*/)'))..'epub_member_damage.lua'
    dofile(fixture)(good,damaged,archive.record.render_path,false)
    local raw=bodies[second_uid]:gsub('amberneedle','cobalttext')
    local book_copy={book_id=book_id,title=book.title,bookVersion=book.bookVersion,cache_dir=book.cache_dir}
    local alternate=assert(Content.save_book_epub(settings,book_copy,{chapters[2]},{[second_uid]=raw},
        'search-other-edition',{},nil,nil,Identity.capture(book_copy),
        {[second_uid]=assert(Source.capture(book_copy,chapters[2],raw,'web_xhtml'))}))
    local records=plugin.settings:get('books',{})
    local saved=assert(records[book_id])
    saved.chapters=nil
    saved.pending_upload_position={book_id=book_id,chapter_uid='1',chapter_offset=19,percent=12}
    saved.pending_upload_reason='synthetic_pending'
    saved.pending_upload_account=assert(plugin.library_db:accountKey())
    plugin.settings:set('books',records);plugin.settings:flush()
    assert(plugin.library_db:putChapters(book_id,{}))
    assert(os.remove(Content.catalog_cache_path(plugin.settings,saved)))
    local load=plugin.settings.get_book
    function plugin.settings:get_book(id,...)
        local value,reason=load(self,id,...)
        if value and tostring(id)==book_id then
            -- Legacy numeric keys survive in memory until metadata is saved.
            value.cached_chapters={['1']=book.cached_chapters['1'],[second_uid]=damaged,[tonumber(second_uid)]=alternate}
        end
        return value,reason
    end
    local origin,point,results=reader.document.file,reader.document:getXPointer(),owner.value
    plugin.isNetworkLinkAvailable=function() return false end
    plugin.isNetworkOnline=function() error('saved search lookup attempted to probe the Internet',0) end
    plugin:onNetworkDisconnected()
    owner.menu:onMenuSelect(hit_item(owner.menu,2))
    wait(function() return not owner.navigation end)
    assert(last_info==require('weread.lib.i18n').tr(
        'No matching source is saved for this result. Search downloaded chapters or reconnect.'))
    assert(reader.document.file==origin and reader.document:getXPointer()==point
        and plugin._book_search_owner==owner and owner.value==results and tonumber(network[0])==before_navigation,
        'an unrelated cached quote changed the page or discarded the online results')
    local notice=UI:getTopmostVisibleWidget()
    if notice and notice~=owner.menu then UI:close(notice) end
    alternate=good
end
local plan,receipt_path,receipt
if checkpoint_kind then
    local Plan=require('weread.lib.native_direct_batch_plan')
    local store=Plan:new(plugin.library_db,assert(plugin.settings:get_auth_scope()),checkpoint_kind)
    local all=assert(require('weread.ui.book_reading').catalog(chapters))
    local selected=checkpoint_kind=='selected'
    local candidate=assert(Plan.standard_catalog(book_id,book.bookVersion,selected and {all[2]} or all))
    local function live() return true end
    plan=assert(store:begin(candidate,nil,nil,live))
    local lease=assert(require('weread.lib.book_operation').prepare(Content.book_resolved_dir(settings,book_id,book)))
    local selection=selected and require('weread.lib.crypto').sha256_hex(store.account..':'..candidate.reading_digest)
    local workspace=assert(Content.open_full_download_workspace(settings,book,selection))
    workspace.checkpoint_scope=assert(store:checkpointScope(plan))
    assert(Content.save_full_download_css(workspace,''))
    local function save(raw,source)
        local position=assert(Content.store_position_source(workspace,book,all[2],source))
        assert(Content.save_full_download_chapter(workspace,all[2],selected and 1 or 2,raw,book.bookVersion,position))
    end
    local changed=bodies[second_uid]:gsub('amberneedle','cobalttext')
    save(changed,assert(Source.capture(book,all[2],changed,'web_xhtml')))
    lease:release()
    local origin,location=reader.document.file,reader.document:getXPointer()
    plugin.isNetworkConnected=function() return false end
    plugin.isNetworkLinkAvailable=plugin.isNetworkConnected
    plugin.isNetworkOnline=function() error('saved search lookup attempted to probe the Internet',0) end
    plugin:onNetworkDisconnected()
    owner.menu:onMenuSelect(hit_item(owner.menu,2))
    wait(function() return not owner.navigation end)
    assert(last_info==require('weread.lib.i18n').tr(
        'No matching source is saved for this result. Search downloaded chapters or reconnect.'))
    local notice=UI:getTopmostVisibleWidget()
    if notice and notice~=owner.menu then UI:close(notice) end
    assert(reader.document.file==origin and reader.document:getXPointer()==location and #owner.value==2
        and not plugin.settings:get_book(book_id).cached_chapters[second_uid] and tonumber(network[0])==before_navigation)
    lease=assert(require('weread.lib.book_operation').prepare(Content.book_resolved_dir(settings,book_id,book)))
    save(bodies[second_uid],sources[second_uid])
    lease:release()
    receipt_path=assert(Content.full_download_checkpoint_path(workspace,all[2],selected and 1 or 2))
    local file=assert(io.open(receipt_path,'rb'))
    receipt=file:read('*a');assert(file:close())
end
if return_fixture then
    departure=return_fixture.departure(reader,false,true)
    departure.pending_book=book_id
end
owner.menu:onMenuSelect(hit_item(owner.menu,2))
if missing and not checkpoint_kind then
    wait(function() return owner.navigation and owner.navigation.confirm end)
    assert(tonumber(network[0])==before_navigation,'lookup requested network before download confirmation')
    local confirmation=owner.navigation.confirm
    assert(confirmation.text==require('weread.lib.i18n').tr('No matching downloaded chapter. Download it and locate this search result?'))
    confirmation.cancel_callback();assert(not owner.navigation and tonumber(network[0])==before_navigation)
    if return_fixture then assert(not return_fixture.action(plugin),'a cancelled download created a search return') end
    owner.menu:onMenuSelect(hit_item(owner.menu,2))
    wait(function() return owner.navigation and owner.navigation.confirm end)
    assert(tonumber(network[0])==before_navigation,'cancelled confirmation started a download')
    owner.navigation.confirm.ok_callback()
end
wait(function()
    local instance=require('apps/reader/readerui').instance
    if instance and instance.weread then reader=instance;plugin=instance.weread end
    local held=reader and plugin.progress_sync and plugin.progress_sync:current_source_target()
    return reader and reader.document and (missing or reader.document.file==book.cached_chapters[second_uid])
        and plugin.source_navigation and plugin.source_navigation.state=='ready'
        and held and held.chapter_uid==second_uid and held.chapter_offset==expected.chapter_offset
end)
assert(reader.document:isXPointerInCurrentPage(assert(plugin.progress_sync.source_anchor).xpointer))
assert(not plugin.progress_sync.verified and not plugin.read_report.job)
assert(not missing or checkpoint_kind or tonumber(network[0])>before_navigation)
local result={result='PASS',pages=2,results=2,
    verified_navigation=true,network_worker=worker_used,downloaded=missing,catalog_downloaded=catalog_missing}
if saved_copies then
    local saved=assert(plugin.settings:get_book(book_id))
    assert(plugin.progress_sync.file_resume and plugin.progress_sync.file_resume.local_only
        and saved.unindexed_resume and saved.unindexed_resume.chapter_uid==second_uid
        and saved.pending_upload_position.chapter_uid=='1' and saved.pending_upload_position.chapter_offset==19
        and saved.pending_upload_reason=='synthetic_pending' and tonumber(network[0])==before_navigation,
        'offline navigation without the catalog did not preserve the previous pending position')
    result.alternate_offline,result.unmatched_kept,result.pending_preserved=true,true,true
    result.offline_network_requests=0
end
if checkpoint_kind then
    local saved=assert(plugin.settings:get_book(book_id))
    local Plan=require('weread.lib.native_direct_batch_plan')
    local active=Plan:new(plugin.library_db,assert(plugin.settings:get_auth_scope()),checkpoint_kind)
    local file=assert(io.open(receipt_path,'rb'))
    assert(file:read('*a')==receipt and file:close())
    assert(active:read(book_id,function() return true end).revision==plan.revision
        and saved.cached_chapters[second_uid]==reader.document.file and tonumber(network[0])==before_navigation)
    result.checkpoint,result.unmatched_kept,result.checkpoint_kept=checkpoint_kind,true,true
    result.downloaded,result.offline_network_requests=false,tonumber(network[0])-before_navigation
end
if renewal_test then result.renewal_scenarios=true end
if imported then result.imported_search=true end
if cancel_resume then result.cancel_resume=true end
if return_fixture then
    return_fixture.arrived(reader,departure,wait)
    print('\nWEREAD_ONLINE_SEARCH_DEPARTURE='..require('json').encode(departure))
end
print('\nWEREAD_BOOK_SEARCH_UI='..require('json').encode(result))
os.exit(0)
