-- Actual native input/menu/dialog, independent worker, HTTP, SQLite and accounts.
return function(plugin,count,flush_tasks,home,pump,active)
    local UIManager=require('ui/uimanager')
    local Screen=require('device').screen
    local Store=require('weread.lib.reader_link_store')
    local Protocol=require('weread.lib.protocol')
    local Settings=require('weread.lib.settings')
    local Library=require('weread.lib.library_db')
    local socket=require('socket')
    local settings,client=plugin.settings,plugin.client
    local http,ltn12=require('socket.http'),require('ltn12')
    local id='900024'
    local url=Protocol.reader_url(id)
    local route='/web/reader/'..Protocol.e(id)
    local kept_path=home..'/weread-mock/reader-link-kept/kept.epub'
    local original_reader_url='https://example.invalid/legacy'
    local store=Store:new(plugin.library_db,client)
    local tr=require('weread.lib.i18n').tr
    local function control(options)
        local body=client:json_encode(options)
        local _,code=http.request{url=settings.mock_endpoint..'/__control',proxy=settings.mock_endpoint,method='POST',
            headers={['content-type']='application/json',['content-length']=#body},source=ltn12.source.string(body),sink=ltn12.sink.null()}
        assert(code==200)
    end
    local function row(widget,label)
        for _,item in ipairs(widget.item_table) do if item.text==tr(label) then return item end end
        error('native menu item missing: '..label)
    end
    local function choose(widget,label) widget:onMenuSelect(row(widget,label)) end
    local function await_list()
        pump(function() return not plugin._reader_link_list_job end)
        return assert(plugin._reader_link_menu)
    end
    local function close_info()
        local widget=UIManager:getTopmostVisibleWidget()
        if widget and widget~=plugin._book_detail_view and widget~=plugin.ui
            and widget~=plugin._reader_link_actions and widget~=plugin._reader_link_input then UIManager:close(widget) end
    end
    local before_books=settings:get('books',{})
    local old_book=before_books[id]
    before_books[id]={book_id=id,title='Synthetic local state',reader_url=original_reader_url,progress=83,chapter_uid=99,chapter_offset=123,bookVersion=47,
        pending_upload_position={book_id=id,percent=83},pending_upload_account=plugin.library_db:accountKey(),
        cached_chapters={['1']=kept_path}}
    settings:set('books',before_books);settings:flush()
    local writes=count('/web/book/read')
    local shelf_before=#plugin.library_db:getShelf()
    local online,link=plugin.isNetworkOnline,plugin.isNetworkLinkAvailable
    local connected=true
    plugin.isNetworkOnline=function() return connected end
    plugin.isNetworkLinkAvailable=function() return connected end
    plugin:closeWeReadUI()
    local entry
    for _,item in ipairs(plugin:getMainMenuItems()) do if item.text==tr('Imported books') then entry=item end end
    assert(entry and not entry.keep_menu_open,'imported-book menu entry missing')
    entry.callback()
    choose(await_list(),'Import reader link')
    local input=assert(plugin._reader_link_input)
    local pasted=Protocol.reader_url(id,'2')..'?wvid=discarded#discarded'
    input:setInputText(pasted)
    control{match=route,times=0,delay=1.2}
    input.buttons[1][2].callback()
    pump(function() return active(route) end)
    local pid=assert(plugin.reader_link_worker.job).pid
    connected=false;plugin:onNetworkDisconnected()
    input=assert(plugin._reader_link_input,'disconnect lost the input form')
    assert(input:getInputText()==pasted and not plugin.reader_link_context and not plugin.busy_message and not store:get(id),
        'disconnect changed the pasted address or accepted an unfinished import')
    pump(function() return require('ffi/util').isSubProcessDone(pid) and not active(route) end)
    close_info()
    local offline_before=count(route)
    input.buttons[1][2].callback()
    input=assert(plugin._reader_link_input)
    assert(input:getInputText()==pasted and count(route)==offline_before and not plugin.reader_link_context,
        'offline submission lost the pasted address or launched another request')
    close_info();connected=true

    local renewals=count('/web/login/renewal')
    control{match=route,times=1,status=401,delay=0.3,web_renewal_mode='rotate'}
    local before=count(route)
    input.buttons[1][2].callback()
    assert(not plugin._reader_link_input and plugin.reader_link_context and plugin.reader_link_worker.job,'native input did not hand off to worker')
    local heartbeat=false
    UIManager:scheduleIn(0.1,function() heartbeat=true end)
    pump(function() return heartbeat end)
    assert(plugin.reader_link_context,'reader-link request blocked UI heartbeat')
    local changed=settings:get('books',{});changed[id].progress=84;changed[id].pending_upload_position.percent=84
    settings:set('books',changed);settings:flush()
    pump(function() return not plugin.reader_link_context end);flush_tasks()
    local saved=assert(store:get(id))
    assert(saved.reader_url==url and saved.metadata.token==nil and saved.metadata.psvts==nil
        and saved.metadata.progress==nil and saved.metadata.bookVersion==nil,'import stored reader session or positions')
    assert(plugin._book_detail_view and count(route)==before+2 and count('/web/login/renewal')==renewals+1,
        'import did not open native detail after one Web renewal and one retry of the original link')
    assert(require('weread.lib.web_authorization').capture(settings).cookies.wr_skey=='XXXrenewed-native',
        'reader-link recovery did not save verified authorization before retrying')
    local live=settings:get_book(id)
    -- The imported list owns its canonical URL; metadata never replaces the
    -- reading session URL in the latest per-book checkpoint.
    assert(live.reader_url==original_reader_url and live.progress==84 and live.chapter_uid==99 and live.chapter_offset==123 and live.bookVersion==47
        and live.pending_upload_position.percent==84 and live.cached_chapters['1']==kept_path,
        'import replaced current local reading or download state')
    close_info();UIManager:forceRePaint();Screen:shot(home..'/../evidence/reader-link-imported-detail.png')
    control{match='',times=0,delay=0,web_renewal_mode='plain'}

    -- Reopen with a new Settings/SQLite instance; cached import works offline.
    local reopened=Store:new(Library:new(Settings:new()),client)
    assert(reopened:find(url).metadata.bookId==id,'import did not survive a fresh settings/database instance')
    connected=false
    plugin:showImportedBooks();choose(await_list(),saved.metadata.title)
    choose(plugin._reader_link_actions,'Open book')
    assert(plugin._book_detail_view and count(route)==before+2,'offline reopen fetched the reader')
    plugin:closeWeReadUI();connected=true

    -- Disconnecting during refresh restores the original actions and the saved entry.
    local imported_at=store:get(id).imported_at
    plugin:showImportedBooks();choose(await_list(),saved.metadata.title)
    control{match=route,times=0,delay=1.2}
    choose(plugin._reader_link_actions,'Refresh imported book')
    pump(function() return active(route) end)
    pid=assert(plugin.reader_link_worker.job).pid
    connected=false;plugin:onNetworkDisconnected()
    local actions=assert(plugin._reader_link_actions,'disconnect lost the saved book actions')
    assert(not plugin.reader_link_context and not plugin.busy_message and store:get(id).imported_at==imported_at,
        'disconnect accepted an unfinished refresh')
    pump(function() return require('ffi/util').isSubProcessDone(pid) and not active(route) end)
    close_info();offline_before=count(route)
    choose(actions,'Open book')
    assert(plugin._book_detail_view and count(route)==offline_before,'opening an imported book after disconnect requested HTTP')
    plugin:closeWeReadUI();connected=true

    -- HTTP 401 retries once. Other failures and dismissal preserve the saved entry.
    for _,status in ipairs({401,403,429}) do
        local reads=count(route);renewals=count('/web/login/renewal')
        control{match=route,times=status==401 and -1 or 1,status=status,delay=0}
        assert(require('weread.ui.reader_link').start(plugin,url,true))
        pump(function() return not plugin.reader_link_context end)
        assert(count(route)==reads+(status==401 and 2 or 1) and count('/web/login/renewal')==renewals+(status==401 and 1 or 0)
            and store:get(id).imported_at==imported_at and plugin._reader_link_actions and not plugin._book_detail_view,
            'failed refresh misclassified HTTP status or lost the saved entry or actions')
        close_info()
    end
    close_info();control{match='/web/reader/',times=0,delay=0.5}
    assert(require('weread.ui.reader_link').start(plugin,url,true))
    plugin.busy_message:onTapClose()
    assert(not plugin.reader_link_context and not plugin.reader_link_worker.job and not plugin.busy_message,'dismiss retained import worker')
    local deadline=socket.gettime()+0.6
    while socket.gettime()<deadline do flush_tasks();socket.sleep(0.01) end
    assert(store:get(id).imported_at==imported_at and not plugin._book_detail_view,'cancelled import reopened UI')
    control{match='',times=0,delay=0}

    -- Same-account auth revision and suspend must drop late results.
    control{match='/web/reader/',times=0,delay=0.4}
    assert(require('weread.ui.reader_link').start(plugin,url,true))
    local cookies=settings:get('cookies');cookies.wr_skey='synthetic-link-replacement'
    settings:set('cookies',cookies);settings:flush()
    pump(function() return not plugin.reader_link_context end)
    assert(store:get(id).imported_at==imported_at and not plugin._book_detail_view,'changed cookie accepted import result')
    local suspend_reads=count(route)
    assert(require('weread.ui.reader_link').start(plugin,url,true))
    pump(function() return active(route) end)
    pid=assert(plugin.reader_link_worker.job).pid
    plugin:onSuspend()
    assert(not plugin.reader_link_context and not plugin.reader_link_worker.job,'suspend retained import')
    pump(function() return require('ffi/util').isSubProcessDone(pid) and count(route)==suspend_reads+1 end)
    plugin:onResume();control{match='',times=0,delay=0}

    -- Import list is account-local, bounded and independent of cloud shelf state.
    local account=settings:get('account')
    control{match='/web/reader/',times=0,delay=0.4}
    local account_reads=count(route)
    assert(require('weread.ui.reader_link').start(plugin,url,true))
    pump(function() return active(route) end)
    pid=assert(plugin.reader_link_worker.job).pid
    settings:set('account',{user_vid='90009999'});settings:flush();plugin:onWeReadAccountChanged()
    assert(not plugin.reader_link_context and not plugin.reader_link_worker.job,'account switch retained import worker')
    pump(function() return require('ffi/util').isSubProcessDone(pid) and count(route)==account_reads+1 end)
    control{match='',times=0,delay=0}
    assert(store:get(id)==nil and #store:list(0,20).books==0,'another account saw imported book')
    assert(store:put({reader_url=url,metadata={bookId=id,title='Other account synthetic'}}))
    settings:set('account',account);settings:flush();plugin:onWeReadAccountChanged()
    assert(store:get(id).metadata.title==saved.metadata.title,'account switch replaced original import')
    for i=1,22 do
        local book_id=tostring(901000+i)
        assert(store:put({reader_url=Protocol.reader_url(book_id),metadata={bookId=book_id,title='Ｃａｆé 合成导入书籍 '..i,author='合成作者'}},1000))
    end
    local database=assert(plugin.library_db:open())
    local statement=database:prepare('INSERT INTO reader_links (book_id,reader_url,payload,imported_at) VALUES (?,?,?,?)')
    statement:bind('999999',Protocol.reader_url('999999'),'{broken',2000):step();statement:reset()
    local wrong={reader_url=Protocol.reader_url('999997'),metadata={bookId='999997',title='Different synthetic source'}}
    statement:bind('999998',Protocol.reader_url('999998'),client:json_encode(wrong),2001):step();statement:reset()
    local invalid_id='901023'
    local bad_time={reader_url=Protocol.reader_url(invalid_id),metadata={bookId=invalid_id,title='Ｃａｆé 合成导入书籍 23',author='合成作者'}}
    statement:bind(invalid_id,bad_time.reader_url,client:json_encode(bad_time),-1):step();statement:close()
    assert(not store:get('999998') and not store:find(Protocol.reader_url('999998')),'mismatched row identity accepted cached link')
    local page=assert(store:list(0,20));assert(#page.books==18 and page.has_more,'corrupt row blocked bounded pagination')
    database:exec('BEGIN IMMEDIATE')
    database:exec([[UPDATE reader_links SET payload='uncommitted' WHERE book_id='901001']])
    local matches=assert(store:search('合成作者 CAFÉ',nil,20))
    assert(#matches.books==20 and matches.has_more and matches.books[1].book_id=='901001'
        and matches.after.book_id=='901020','search did not preserve committed, validated order')
    local tail=assert(store:search('合成作者 CAFÉ',matches.after,2))
    assert(#tail.books==2 and not tail.has_more and tail.books[1].book_id=='901021' and tail.books[2].book_id=='901022',
        'equal timestamps dropped a match or a damaged row created a spurious next batch')
    database:exec('ROLLBACK');database:close()

    connected=false
    local function counts()
        local chunks={}
        local _,code=http.request{url=settings.mock_endpoint..'/__state',proxy=settings.mock_endpoint,sink=ltn12.sink.table(chunks)}
        assert(code==200)
        local totals={}
        for _,request in ipairs(client:json_decode(table.concat(chunks)).totals) do
            if request.path~='/__state' then totals[request.path..'\0'..request.api]=request.count end
        end
        return totals
    end
    local before_search=assert(counts())
    plugin:showImportedBooks();local menu=await_list();UIManager:forceRePaint();Screen:shot(home..'/../evidence/reader-link-imported-list.png')
    choose(menu,'Next batch')
    assert(await_list()==menu and row(menu,'Previous batch'),'next import batch lost return action')
    local original_items=menu.item_table
    local selected=row(menu,'Ｃａｆé 合成导入书籍 22')
    menu.itemnumber=selected.idx
    menu:switchItemTable(nil,nil,selected.idx)
    local first=menu:getFirstVisibleItemIndex()
    local function prompt(query,hardware)
        if hardware then
            local Event,Key=require('ui/event'),require('device/key')
            UIManager:sendEvent(Event:new('KeyPress',Key:new('Menu',{})))
        else menu:onLeftButtonTap() end
        local form=assert(menu._shelf_popup,'search did not open native input')
        form:setInputText(query)
        return form
    end

    local original_search,parent=Store.search,tonumber(require('ffi').C.getpid())
    function Store:search(...)
        assert(tonumber(require('ffi').C.getpid())~=parent,'import list searched in the interface')
        socket.sleep(.65)
        return original_search(self,...)
    end
    prompt('合成作者 CAFÉ',true).buttons[1][2].callback()
    assert(menu.item_table==original_items and plugin._reader_link_list_job,'search hid the current list before its worker finished')
    pump(function() return plugin.busy_message end)
    pid=assert(plugin._cached_chapter_open.worker.job).pid
    plugin.busy_message:onTapClose()
    pump(function() return require('ffi/util').isSubProcessDone(pid) end)
    assert(menu.item_table==original_items and not plugin._reader_link_list_job and not plugin.busy_message,
        'cancelled search changed the current batch')
    Store.search=original_search

    prompt('　合成作者   CAFÉ　').buttons[1][2].callback()
    assert(await_list()==menu and row(menu,'Ｃａｆé 合成导入书籍 1') and row(menu,'Next batch'),
        'search omitted a result outside the originating batch or did not normalize Unicode')
    local stale=row(menu,'Ｃａｆé 合成导入书籍 1')
    choose(menu,'Next batch');assert(await_list()==menu and row(menu,'Ｃａｆé 合成导入书籍 22'))
    stale.callback();assert(not plugin._reader_link_actions,'stale filtered row opened actions')
    choose(menu,'Ｃａｆé 合成导入书籍 22');choose(plugin._reader_link_actions,'Open book')
    assert(plugin._book_detail_view and plugin._book_detail_view.data.title=='Ｃａｆé 合成导入书籍 22',
        'filtered result did not open the correct saved book detail')
    plugin._book_detail_view:onClose();menu=await_list()
    assert(row(menu,'Ｃａｆé 合成导入书籍 22') and row(menu,'Previous batch'),
        'back from details lost the filtered batch')
    local form=prompt('');form.buttons[1][1].callback();menu=await_list()
    assert(row(menu,'Previous batch') and row(menu,'Ｃａｆé 合成导入书籍 22') and menu:getFirstVisibleItemIndex()==first,
        'clear did not restore the original batch and its visible selection')
    assert(menu:getFocusItem().entry.book_id=='901022','clear did not restore the focused book')
    prompt('９０１０２２  合成作者').buttons[1][2].callback();menu=await_list()
    assert(#menu.item_table==2 and row(menu,'Ｃａｆé 合成导入书籍 22'),'search did not match a Unicode book number')
    choose(menu,'Ｃａｆé 合成导入书籍 22');choose(plugin._reader_link_actions,'Remove imported book')
    plugin._reader_link_confirm.ok_callback();menu=await_list()
    assert(not store:get('901022') and row(menu,'No matching books.'),'remove lost the filter or kept the removed link')
    local after_search=assert(counts())
    local function compare_counts(a,b)
        for key,value in pairs(a) do
            assert(b[key]==value,'offline link search made requests to '..key:match('^[^%z]+'))
        end
    end
    compare_counts(before_search,after_search);compare_counts(after_search,before_search)

    require('weread.ui.reader_link').actions(plugin,id,0)
    choose(plugin._reader_link_actions,'Remove imported book')
    plugin._reader_link_confirm:onClose()
    assert(store:get(id),'declining local removal deleted entry')
    require('weread.ui.reader_link').actions(plugin,id,0)
    choose(plugin._reader_link_actions,'Remove imported book')
    local old_confirm=plugin._reader_link_confirm
    settings:set('account',{user_vid='90009999'});settings:flush();plugin:onWeReadAccountChanged()
    old_confirm.ok_callback()
    assert(store:get(id).metadata.title=='Other account synthetic','stale confirmation removed other account entry')
    settings:set('account',account);settings:flush();plugin:onWeReadAccountChanged()
    require('weread.ui.reader_link').actions(plugin,id,0)
    choose(plugin._reader_link_actions,'Remove imported book')
    plugin._reader_link_confirm.ok_callback()
    assert(not store:get(id) and await_list(),'local removal did not refresh list')
    assert(settings:get_book(id).cached_chapters['1']==kept_path and #plugin.library_db:getShelf()==shelf_before,
        'local removal deleted download state or changed shelf membership')
    assert(count('/web/book/read')==writes,'reader-link import wrote reading state')
    plugin:closeWeReadUI();plugin.isNetworkOnline=online;plugin.isNetworkLinkAvailable=link
    local current=settings:get('books',{});current[id]=old_book;settings:set('books',current);settings:flush()
    local report={result='PASS',synthetic_only=true,native_input=true,background_http=true,same_link_identity=true,
        web_expiry_one_renewal=true,retry_same_canonical_get=true,repeat_401_no_replay=true,other_http_no_renewal=true,
        filtered_metadata=true,offline_reopen=true,disconnect_input_restored=true,disconnect_refresh_restored=true,
        sqlite_reopen=true,account_isolated=true,pagination=true,offline_search=true,search_offline_requests=0,
        existing_local_state_preserved=true,rate_no_retry=true,dismiss_cancelled=true,cookie_change_rejected=true,
        suspend_cancelled=true,account_cancelled=true,corrupt_row_skipped=true,cache_row_identity_checked=true,stale_remove_confirmation_rejected=true,local_remove_only=true,reading_writes=0}
    local file=assert(io.open(home..'/../evidence/reader-link.json','w'));file:write(client:json_encode(report));file:close()
    print('PASS: Reader-link native input -> background HTTP -> identity/metadata -> per-account SQLite -> offline details/list/pagination/local remove; cancel/auth/suspend/stale prompt guards')
    print('PASS: Reader-link Web 401 -> verified renewal -> same canonical GET once; repeat 401, 403 and 429 preserve the saved entry')
end
