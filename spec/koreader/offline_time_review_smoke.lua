-- Actual native menus/dialogs/workers/SQLite, using a separate synthetic ledger.
return function(reader,request_count,flush_tasks)
    local plugin=reader.weread;local UI=require('ui/uimanager');local socket=require('socket')
    local C=require('weread.lib.readtime_transfer_contract');local Store=require('weread.lib.offline_time_store')
    local Coverage=require('weread.lib.readtime_coverage');local tr=require('weread.lib.i18n').tr
    local account=assert(plugin.library_db:accountKey());local home=assert(os.getenv('KO_HOME'))
    local root=plugin.settings.data_dir..'/review-fixture';assert(require('libs/libkoreader-lfs').mkdir(root))
    local original_store,original_coverage=plugin.offline_time.store,plugin.readtime_coverage
    assert(not plugin.offline_time.active,'review fixture requires a stopped collector')
    local original_summary=C.digest(assert(original_store:summary(account)))
    assert(plugin.library_db:putBook({bookId='904201',title='山谷中的离线阅读记录 · '..string.rep('这是一段很长的中文书名，用于检查原生排版与截断。',8)}))
    assert(plugin.settings:remember_catalog_book('904202',{bookId='904202',title='只保存在本机的书'}))
    assert(plugin.library_db:putBook({bookId='904203',title='游标末尾的记录 · '..string.rep('很长的标题',14)..'深处唯一词'}))
    assert(not plugin.library_db:getBook('904202'))
    local read_titles=plugin.library_db.getBookTitles
    local ffi=require('ffi');local parent=tonumber(ffi.C.getpid())
    plugin.library_db.getBookTitles=function(self,ids)
        assert(tonumber(ffi.C.getpid())~=parent,'offline time titles were read in the interface')
        return read_titles(self,ids)
    end
    local connected,online=plugin.isNetworkConnected,plugin.isNetworkOnline
    plugin.isNetworkConnected=function() return false end
    plugin.isNetworkOnline=plugin.isNetworkConnected
    local ledger=Store:new(root);local now=os.time();local start=require('weread.lib.readtime_accounting').day(now)-86400+3600
    for index=1,148 do
        local known=index>121 and index<=146;local duration=known and 60 or 1;local at=start+index*61
        local book=index==1 and '904202' or index==147 and '904203' or index==148 and '904204' or '904201'
        local window=assert(ledger:begin(account,{book_id=book,
            stats_book=index==1 and 2 or 1,start_time=at,time_zone=index==2 and '-03:30' or '+08:00',
            book_version=known and 7 or 0,file_id=known and string.rep('f',64) or '',version_source=known and 'epub_snapshot' or 'unavailable'}))
        assert(ledger:collect(account,window,{{page=tostring(index),start_time=at,duration=duration}},at+duration,true))
    end
    assert(ledger:_access(account,function(db)
        db:exec("UPDATE segments SET state='in_flight' WHERE id=144; UPDATE segments SET state='unknown' WHERE id=145; UPDATE segments SET state='covered' WHERE id=146;")
        db:exec("INSERT INTO totals VALUES('confirmed',120)")
        local at=start+122*61
        db:exec('UPDATE segments SET start_time='..at..' WHERE id=145')
        return true
    end))
    local coverage=Coverage:new(root,function() return start end);assert(coverage:initialize())
    plugin.offline_time.store,plugin.readtime_coverage=ledger,coverage
    local function snapshot()
        local pages={};local cursor,upper=0,nil
        repeat
            local page=assert(ledger:review_page(account,'all',cursor,upper,100));pages[#pages+1]=page.rows
            upper=page.upper_id;cursor=page.last_id
            if not page.has_more then return C.digest({rows=pages,summary=ledger:summary(account)}) end
        until false
    end
    local original=snapshot();local writes=request_count('/web/book/read')
    local function pump(predicate)
        local deadline=socket.gettime()+15
        while not predicate() do
            assert(socket.gettime()<deadline,'offline ledger native worker timed out')
            flush_tasks();socket.sleep(.02)
        end
    end
    local function choose(label)
        local menu=assert(plugin._offline_time_menu)
        for _i,item in ipairs(menu.item_table) do if item.text==tr(label) then menu:onMenuSelect(item);return end end
        error('offline ledger native menu missing: '..label)
    end
    local function show()
        plugin:showOfflineTimeStatus();pump(function() return plugin._offline_time_menu~=nil end)
    end
    local function shot(name)
        UI:forceRePaint();require('device').screen:shot(home..'/../evidence/offline-review-'..name..'.png')
    end
    local function wait_menu() pump(function() return plugin._offline_time_menu~=nil end) end
    local function wait_detail() pump(function() return plugin._offline_time_detail~=nil end) end
    local Event,Key=require('ui/event'),require('device/key')
    local function press(key) UI:sendEvent(Event:new('KeyPress',Key:new(key,{}))) end
    local function search_input(value,date,last_date)
        local menu=assert(plugin._offline_time_menu)
        menu:onLeftButtonTap()
        local dialog=assert(menu._shelf_popup)
        assert(dialog.title==tr('Search saved reading time'))
        dialog.input_fields[1]:setText(value or '')
        dialog.input_fields[2]:setText(date or '')
        dialog.input_fields[3]:setText(last_date or '')
        return menu,dialog
    end
    local function query(value,date,last_date)
        local menu,dialog=search_input(value,date,last_date)
        dialog.buttons[1][(value or date or last_date) and 2 or 1].callback()
        return menu,dialog
    end
    local function changed(old_menu)
        pump(function() return plugin._offline_time_menu and plugin._offline_time_menu~=old_menu end)
        return plugin._offline_time_menu
    end
    local active_write=assert(require('lua-ljsqlite3/init').open(ledger:path(account)))
    active_write:exec("BEGIN IMMEDIATE; UPDATE segments SET state='covered' WHERE id=1")
    show();shot('summary');choose('Pending local records');wait_menu();shot('pending')
    assert(#plugin._offline_time_menu.item_table==22,'native page did not bound pending rows')
    local long_title=plugin._offline_time_menu.item_table[2].text
    assert(long_title:match('^%d%d%d%d%-%d%d%-%d%d') and long_title:find('…',1,true),'capture time must precede a long title')
    assert(plugin._offline_time_menu.item_table[1].text:find('只保存在本机的书',1,true),'offline title was not recovered from local metadata')
    active_write:exec('ROLLBACK');active_write:close()
    local first=plugin._offline_time_menu.item_table[1].callback
    choose('Next batch');wait_menu();shot('next')
    local requests=request_count()
    local baseline=plugin._offline_time_menu
    baseline:onGotoPage(2);baseline.itemnumber=10;baseline:updateItems(2,true)
    local original_focus=baseline:getFocusItem()
    assert(original_focus==baseline.item_group[2],'could not set search fixture focus')
    local unfiltered_label=baseline.item_table[1].text
    changed(query('　904203 深处唯一词　'));shot('search')
    assert(#plugin._offline_time_menu.item_table==2
        and plugin._offline_time_menu.item_table[1].text:find('游标末尾的记录',1,true),
        'matched time was not found beyond the first candidate scan')
    plugin._offline_time_menu:onMenuSelect(plugin._offline_time_menu.item_table[1]);wait_detail()
    assert(plugin._offline_time_detail.title:find('游标末尾的记录',1,true),'filtered action did not open its record')
    plugin._offline_time_detail.buttons[1][1].callback();wait_menu()
    assert(plugin._offline_time_menu.subtitle=='904203 深处唯一词','detail return lost search query')
    changed(query('山谷中的离线阅读记录'))
    local search_first=plugin._offline_time_menu
    local search_label=search_first.item_table[1].text
    choose('Next batch');local search_second=changed(search_first)
    assert(search_second.item_table[1].text~=search_label,'next batch repeated search results')
    choose('Previous batch');assert(changed(search_second).item_table[1].text==search_label,'previous batch lost search ordering')
    changed(query('９０４２０４'))
    assert(plugin._offline_time_menu.item_table[1].text:find('904204',1,true),'untitled record could not be found by normalized ID')
    changed(query('只保存在本机的书'))
    assert(plugin._offline_time_menu.item_table[1].text:find('只保存在本机的书',1,true),'search missed the locally indexed title')
    local current_day=os.date('!%Y-%m-%d',start+8*3600)
    local previous_day=os.date('!%Y-%m-%d',start-3.5*3600)
    local old_dialog_owner,day_dialog=search_input(nil,previous_day)
    day_dialog:onSwitchFocus(day_dialog.input_fields[2]);assert(day_dialog.focused_field_idx==2)
    shot('search-date')
    press('Press')
    local previous=changed(old_dialog_owner)
    assert(#previous.item_table==2 and previous.subtitle==previous_day
        and previous.item_table[1].text:find('-03:30',1,true),'date did not follow the stored offset')
    local no_previous=changed(query('只保存在本机的书',previous_day))
    assert(no_previous.item_table[1].text==tr('No matching saved time records.'),'title and date were not combined')
    local range_owner,range_input=search_input(nil,previous_day,current_day)
    range_input:onSwitchFocus(range_input.input_fields[3]);assert(range_input.focused_field_idx==3)
    shot('search-range')
    press('Press')
    local range=changed(range_owner)
    assert(range.subtitle:find(previous_day,1,true) and range.subtitle:find(current_day,1,true))
    assert(range.item_table[1].text:find('+08:00',1,true) and range.item_table[2].text:find('-03:30',1,true),
        'range did not include both local dates')
    choose('Next batch');local next_range=changed(range)
    assert(next_range.subtitle==range.subtitle and next_range.item_table[1].text~=range.item_table[1].text,
        'next batch lost the date range')
    choose('Previous batch');assert(changed(next_range).item_table[1].text==range.item_table[1].text)
    local search_owner,title_dialog=search_input('只保存在本机的书',current_day)
    assert(title_dialog.focused_field_idx==1)
    press('Press')
    local combined=changed(search_owner)
    assert(#combined.item_table==2 and combined.subtitle:find(current_day,1,true)
        and combined.item_table[1].text:find('只保存在本机的书',1,true),'combined search missed the saved title')
    combined:onMenuSelect(combined.item_table[1]);wait_detail()
    plugin._offline_time_detail.buttons[1][1].callback();wait_menu()
    assert(plugin._offline_time_menu.subtitle==combined.subtitle,'detail return did not restore both filters')
    local invalid_menu,invalid_input=query(nil,'2023-02-29')
    assert(plugin._offline_time_menu==invalid_menu and not plugin.busy_message and invalid_menu._shelf_popup==invalid_input,
        'invalid leap date did not keep the date prompt available')
    press('Back') -- dismiss the invalid-date notice
    assert(invalid_menu._shelf_popup==invalid_input)
    press('Back') -- close the original prompt; leave the combined result untouched
    assert(not invalid_menu._shelf_popup and plugin._offline_time_menu==invalid_menu
        and invalid_menu.subtitle==combined.subtitle,'hardware Back applied or cleared an unsubmitted date')
    changed(query('未保存的测试词'))
    assert(plugin._offline_time_menu.item_table[1].text==tr('No matching saved time records.'))
    local unfiltered=changed(query(nil))
    assert(unfiltered.page==2 and unfiltered.item_table[1].text==unfiltered_label
        and unfiltered:getFocusItem()==unfiltered.item_group[2],'clear did not restore original batch, page, and focus')
    local before_cancel=query('山谷')
    assert(plugin.busy_message and plugin._offline_time_menu==before_cancel)
    plugin.busy_message:onTapClose()
    assert(not plugin.busy_message and plugin._offline_time_menu==before_cancel,'cancel did not preserve the source list')
    assert(request_count()==requests,'offline time search used the network')
    choose('Previous batch');wait_menu()
    plugin._offline_time_menu:onMenuSelect(plugin._offline_time_menu.item_table[1]);wait_detail();shot('source')
    assert(plugin._offline_time_detail.title:find(tr('Download source needs verification'),1,true),'legacy source was shown as verified')
    plugin._offline_time_detail.buttons[1][1].callback();wait_menu()
    choose('Local reading time');wait_menu();choose('Uncertain time records');wait_menu();shot('uncertain')
    assert(#changed(query('904201',current_day)).item_table==3,'uncertain search mixed record categories')
    plugin._offline_time_menu:onMenuSelect(plugin._offline_time_menu.item_table[2]);wait_detail();shot('unknown-detail')
    assert(plugin._offline_time_detail.title:find(tr('Uncertain records are kept and will not be sent again automatically.'),1,true))
    assert(plugin._offline_time_detail.title:find(tr('Overlapping local time is kept for review.'),1,true))
    plugin._offline_time_detail.buttons[1][1].callback();wait_menu();choose('Local reading time');wait_menu()
    choose('Covered time records');wait_menu();shot('covered')
    assert(#changed(query('904201',current_day)).item_table==2,'covered search mixed record categories')
    choose('Local reading time');wait_menu()
    choose('Check saved time');wait_detail();shot('selection')
    assert(plugin._offline_time_detail.title:find('600',1,true),'native scan did not reach valid rows after page one')
    local function button(label)
        for _i,row in ipairs(assert(plugin._offline_time_detail).buttons) do for _j,item in ipairs(row) do
            if item.text==tr(label) then item.callback();return end
        end end
        error('offline ledger action missing: '..label)
    end
    button('Why some time was not selected');wait_detail();shot('selection-reasons')
    assert(plugin._offline_time_detail.title:find(tr('Source or time needs verification: %1'):gsub('%%1','123 秒'),1,true),
        'native diagnostic missed source-ineligible time')
    assert(plugin._offline_time_detail.title:find(tr('Overlapping local records: %1'):gsub('%%1','60 秒'),1,true),
        'native diagnostic missed overlapping time')
    button('Back');wait_detail()
    button('Skip this book for now');wait_detail()
    assert(plugin._offline_time_detail.title:find(tr('No locally verified time is available in this check.'),1,true))
    button('Why some time was not selected');wait_detail()
    assert(plugin._offline_time_detail.title:find(tr('Books skipped in this session: %1'):gsub('%%1','1320 秒'),1,true),
        'native diagnostic missed skipped book')
    button('Close');show();choose('Check saved time');wait_detail()
    plugin._offline_time_detail.buttons[1][1].callback();wait_menu()
    local old_menu=plugin._offline_time_menu;first();assert(plugin._offline_time_menu==old_menu,'stale row reopened old page')
    choose('Check saved time');wait_detail()
    local dismissed=plugin._offline_time_detail;dismissed:onClose()
    assert(not plugin._offline_time_review and not plugin._offline_time_detail,'outside/back dismissal retained the record dialog')
    dismissed.buttons[1][1].callback();assert(not plugin.busy_message,'dismissed dialog returned to an old page')
    show()
    plugin:closeOfflineTimeUI();show()
    plugin:showOfflineTimeStatus();assert(plugin.busy_message);plugin.busy_message:onTapClose()
    assert(not plugin._offline_time_review and not plugin._offline_time_menu and not plugin.busy_message,'dismiss did not cancel ledger reading')
    local deadline=socket.gettime()+.5
    while socket.gettime()<deadline do flush_tasks();socket.sleep(.02) end
    assert(not plugin._offline_time_menu and not plugin._offline_time_detail,'late ledger result reopened UI')
    show();plugin:onSuspend()
    assert(not plugin._offline_time_review and not plugin._offline_time_menu and not plugin._offline_time_detail,'suspend retained ledger views')
    plugin:onResume()

    -- Coverage and transfer intents share a separate database. A writer
    -- holding it must not hide the account's still-readable time ledger.
    local before_locked=request_count()
    local journal_lock=assert(require('lua-ljsqlite3/init').open(coverage.path))
    journal_lock:exec('BEGIN IMMEDIATE')
    show()
    local unreadable=tr('Could not read transfer status. Saved time is still available.')
    local summary_rows={}
    for _,row in ipairs(plugin._offline_time_menu.item_table) do summary_rows[row.text]=row end
    assert(summary_rows[unreadable] and summary_rows[tr('Refresh local records')])
    for _,label in ipairs({'Check saved time','Check today’s E-Ink chapter time','Review unfinished transfer',
        'Retry automatic E-Ink time sync'}) do assert(not summary_rows[tr(label)]) end
    choose('Pending local records');wait_menu()
    local saved=changed(query('904203',current_day))
    assert(saved.item_table[1].text:find('游标末尾的记录',1,true))
    saved:onMenuSelect(saved.item_table[1]);wait_detail()
    local detail=plugin._offline_time_detail
    assert(detail.title:find(unreadable,1,true) and detail.title:find(tr('Duration: %1'):gsub('%%1','1 秒'),1,true))
    detail.buttons[1][1].callback();wait_menu()
    assert(plugin._offline_time_menu.subtitle==saved.subtitle)
    choose('Local reading time');wait_menu()
    journal_lock:exec('ROLLBACK');journal_lock:close()
    choose('Refresh local records');wait_menu()
    choose('Check saved time');wait_detail()
    assert(plugin._offline_time_detail.title:find('600',1,true) and request_count()==before_locked)

    assert(snapshot()==original,'native review changed source rows, states or totals')
    assert(request_count('/web/book/read')==writes,'native ledger review uploaded reading time')
    plugin:closeOfflineTimeUI();plugin.offline_time.store,plugin.readtime_coverage=original_store,original_coverage
    plugin.library_db.getBookTitles=read_titles
    plugin.isNetworkConnected,plugin.isNetworkOnline=connected,online
    assert(C.digest(original_store:summary(account))==original_summary,'fixture affected collected native seconds')
    local report={result='PASS',synthetic_only=true,source_rows=148,screen_width=require('device').screen:getWidth(),
        native_worker=true,sqlite=true,pending_cursor_pagination=true,capture_time_first=true,legacy_source_explained=true,unknown_no_replay_explained=true,
        covered_separate=true,scan_past_first_100=true,selected_seconds=600,original_rows_and_states_exact=true,
        stale_callback_rejected=true,busy_dismiss_cancelled=true,suspend_closed_views=true,late_result_no_reopen=true,detail_dismiss_guard=true,
        native_title_reads_in_child=true,local_only_title_restored=true,production_collected_ledger_preserved=true,reading_writes=0,
        search_all_batches=true,search_in_each_category=true,search_clear_restores_focus=true,search_cancel_keeps_list=true,
        search_network_requests=0,review_read_committed_during_capture=true,date_search_saved_offset=true,
        date_search_validated=true,combined_date_title_search=true,date_search_keyboard=true,date_range_search=true,
        locked_transfer_browse_search_detail=true,locked_transfer_refresh_recovers_actions=true}
    local file=assert(io.open(home..'/../evidence/offline-time-review.json','w'));file:write(plugin.client:json_encode(report));file:close()
    print('PASS: native offline ledger summary/pagination/detail/overlap/source/selection -> real workers/SQLite; cancel/suspend/stale guards, no writes, collected source unchanged')
end
