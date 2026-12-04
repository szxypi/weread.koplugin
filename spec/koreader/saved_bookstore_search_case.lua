return function(host,stage,switch_account,wait_until,flush_actions,protected)
    local Cache=require('weread.ui.discovery_cache')
    local UI=require('ui/uimanager')
    local Popup=require('weread.ui.shelf_popup')
    local tr=require('weread.lib.plugin_util').tr
    local function card(id,title,author)
        return {bookId=id,title=title,author=author or '合成编者',category='',cover='',searchIdx=20}
    end
    local first=card('965001','Ｃａｆｅ\204\129 书城私有读物')
    first._public_info={intro='合成书籍的本机简介'}
    local second=card('965002','Café 保存的后续批次')
    local public=card('965003','Café 公开排名')
    local foreign=card('965004','Café 其他账号')
    local function batch(kind,cursor,books,source)
        return {kind=kind,account=host.library_db:accountKey(),cursor=cursor,next_cursor=20,has_more=cursor==0,
            loaded_at=100,books=books,source_kind=source or 'native',source_revision='synthetic-revision'}
    end
    local function open_store(vid)
        host:closeWeReadUI()
        host.discovery_state=nil
        switch_account(vid)
        host:openBookstore()
        wait_until(function() return not host.discovery_loading end)
    end
    host:closeWeReadUI()
    if stage=='write' then
        switch_account(nil)
        local ranked=batch('category',0,{first,public},'public')
        ranked.category_id,ranked.category_title,ranked.rank='saved-bookstore-search','Fixture ranking',true
        -- The shared row uses a different spelling of a duplicate book.
        ranked.books[1]=card(first.bookId,'Café 公开重复条目')
        assert(Cache.save(host,ranked))
        switch_account('965220')
        assert(Cache.save(host,batch('recommend',0,{foreign})))
        switch_account('965210')
        local recommend=batch('recommend',0,{first,card('MP_WXS_965001','Café 公众号容器')})
        assert(Cache.save(host,recommend))
        assert(Cache.save(host,batch('recommend',20,{first,second}),recommend,true))
        local many={}
        for i=1,100 do many[i]=card(tostring(966000+i),('Overflow fixture %03d'):format(i)) end
        local overflow=batch('search',0,many)
        overflow.keyword='Another saved query'
        assert(Cache.save(host,overflow))
        local last=batch('search',20,{card('966101','Overflow fixture 101')})
        last.keyword=overflow.keyword
        assert(Cache.save(host,last,overflow,true))
        local historical=batch('search',0,{card('965020','Past result')})
        historical.keyword='Past remote query'
        assert(Cache.save(host,historical))
        local later=batch('search',20,{card('965021','Past result on another batch')})
        later.keyword=historical.keyword
        assert(Cache.save(host,later,historical,true))
        assert(Cache.remember(host,assert(Cache.read(host,historical,20)),{anchor=1,focus='965021'}))
    end

    local keyword='　CAFÉ　编者　'
    local function prepare(input)
        local view=assert(host.shelf_view)
        view.on_search()
        local dialog=assert(view._shelf_popup)
        dialog:setInputText(input)
        local button=assert(dialog.buttons[3][2])
        assert(button.text==tr('Search saved books') and dialog.buttons[1][2].is_enter_default)
        button.callback()
        return view,dialog
    end
    local function query(input)
        local view=prepare(input)
        wait_until(function() return not host.discovery_loading end)
        local menu=assert(host._discovery_menu,'saved bookstore search did not show results')
        assert(view._shelf_popup==menu and menu.title==tr('Saved bookstore books'))
        assert(menu.subtitle==tr('Results cover saved bookstore lists only.'))
        return menu
    end

    -- A fresh account has no saved landing page, but the shared local catalog is searchable.
    open_store('965230')
    do
        local landing=assert(host.shelf_view)
        assert(not host.discovery_state and #landing._focus_item_rows==2)
        local downloads,search=landing._focus_item_rows[1][1],landing._focus_item_rows[2][1]
        assert(downloads.text==tr('Downloaded books') and search.text==tr('Search saved books'))
        UI:forceRePaint()
        local area=landing.scroll.dimen
        assert(downloads.dimen.y>=area.y and downloads.dimen.y+downloads.dimen.h<=search.dimen.y
            and search.dimen.y+search.dimen.h<=area.y+area.h
            and downloads.dimen.w==landing.content_width and search.dimen.w==landing.content_width,
            'offline bookstore buttons overlapped or fell outside the touch viewport')
        landing:moveFocusTo(1,landing._first_item_focus_row,require('ui/widget/focusmanager').FORCED_FOCUS)
        landing:onFocusMove({0,1})
        assert(landing:getFocusItem()==search and landing:onPress(), 'directional selection did not activate local search')
        wait_until(function() return host._discovery_menu end)
        local menu=host._discovery_menu
        assert(landing._shelf_popup==menu and menu.title==tr('Saved bookstore books'))
        local included=false
        for _,row in ipairs(menu.item_table) do
            assert(row.text~=first.title and row.text~=foreign.title,'empty bookstore exposed another account’s private books')
            if row.text==public.title then included=true end
        end
        assert(included,'empty bookstore could not find books already saved on this device')
        menu:onClose()
        assert(host.shelf_view==landing and not landing._shelf_popup)
        downloads:onTapSelectButton()
        wait_until(function() return host.shelf_view and host.shelf_view._discovery_tab=='downloads' end)
        host.shelf_view:onClose()
        wait_until(function() return not host.discovery_loading end)
        assert(host.shelf_view and host.shelf_view._discovery_tab=='store' and not host.discovery_state
            and host.shelf_view._focus_item_rows[1][1].text==tr('Downloaded books'),
            'Back from downloads lost the empty bookstore')
    end
    open_store('965210')
    local state=assert(host.discovery_state)
    assert(state.keyword=='Past remote query' and state.cursor==20)
    assert(not host.shelf_view.empty_actions,'a restored bookstore batch retained empty-page actions')
    local recent=require('weread.lib.recent_searches')
    local recent_count=#recent.list(host).entries
    local history=host._bookstore_history
    -- Clear the prefilled query and browse all saved lists.
    host.shelf_view.on_search()
    local browse_input=assert(host.shelf_view._shelf_popup)
    assert(browse_input:getInputText()==state.keyword)
    browse_input:setInputText('　 ')
    local browse=assert(browse_input.buttons[3][2])
    assert(browse.text==tr('Search saved books'))
    browse.callback()
    wait_until(function() return not host.discovery_loading end)
    local catalog=assert(host._discovery_menu)
    local seen={}
    for _=1,10 do
        local more
        for _,row in ipairs(catalog.item_table) do
            if row.text==tr('More results') then more=row
            elseif row.text~=tr('Previous results') then seen[row.text]=(seen[row.text] or 0)+1 end
        end
        if not more then break end
        more.callback()
        wait_until(function() return not host.discovery_loading end)
        catalog=assert(host._discovery_menu)
    end
    assert(seen[first.title]==1 and seen[public.title]==1 and seen[second.title]==1 and seen['Overflow fixture 101']==1
        and not seen[foreign.title] and not seen['Café 公开重复条目'] and not seen['Café 公众号容器'],
        'browsing saved books reused the query, missed a batch, or mixed duplicate or private results')
    catalog:onClose()
    assert(host.discovery_state==state and host._bookstore_history==history and #recent.list(host).entries==recent_count)
    if stage=='write' then
        local search=Cache.search_books
        local ffi=require('ffi')
        local parent=tonumber(ffi.C.getpid())
        Cache.search_books=function(...)
            assert(tonumber(ffi.C.getpid())~=parent,'search ran on the user interface')
            require('socket').sleep(.9)
            return search(...)
        end
        local view,input=prepare(keyword)
        assert(host.discovery_loading and view._shelf_popup==input and not host.busy_message)
        local responsive=false
        UI:scheduleIn(.1,function() responsive=true end)
        wait_until(function() return responsive end)
        assert(host.discovery_loading and view._shelf_popup==input)
        wait_until(function() return host.busy_message~=nil end)
        host.busy_message:onTapClose()
        assert(not host.discovery_loading and view._shelf_popup==input and not host._discovery_menu)
        Popup.close(view)
        Cache.search_books=search
    end

    local view=host.shelf_view
    local focus=view:getFocusedBookId()
    local menu=query(keyword)
    assert(#menu.item_table==3 and menu.item_table[1].text==first.title and menu.item_table[2].text==second.title
        and menu.item_table[3].text==public.title,'saved results lost a batch, used the wrong duplicate or crossed accounts')
    UI:forceRePaint()
    menu:onMenuSelect(menu.item_table[1])
    local detail=assert(host._book_detail_view,'saved result did not open local details')
    assert(detail.data.title==first.title and detail.data.intro==first._public_info.intro and not host.book_metadata_context)
    detail:onClose()
    flush_actions()
    assert(host.discovery_state==state and host._bookstore_history==history and host.shelf_view:getFocusedBookId()==focus)
    local restored=assert(host._discovery_menu,'closing cached details lost the saved search results')
    assert(host.shelf_view._shelf_popup==restored and restored.item_table[1].text==first.title
        and restored:getFocusItem().idx==1)
    restored:onClose()
    assert(not host.shelf_view._shelf_popup and not host._discovery_menu,
        'Back from saved results did not close the search')
    assert(host.discovery_state==state and host._bookstore_history==history and host.shelf_view:getFocusedBookId()==focus)
    assert(#recent.list(host).entries==recent_count,'explicit saved-book lookup added recent searches')
    menu=query('９６５００２')
    assert(#menu.item_table==1 and menu.item_table[1].text==second.title,'full-width book number did not match')
    menu:onLeftButtonTap()
    local edited=assert(menu._shelf_popup)
    assert(edited:getInputText()=='９６５００２' and host.discovery_state==state and host._discovery_menu==menu)
    assert(#edited.buttons==1 and #edited.buttons[1]==2 and edited.buttons[1][2].text==tr('Search saved books'),
        'offline refinement offered an unrelated search action')
    edited:onCloseDialog()
    assert(not menu._shelf_popup and host.shelf_view._shelf_popup==menu)
    menu:onClose()

    local wide=query('Overflow fixture')
    local more=wide.item_table[101]
    assert(#wide.item_table==101 and wide.title_bar_left_icon=='appbar.search' and more.text==tr('More results'))
    wide:onGotoPage(2)
    local index=wide:getFirstVisibleItemIndex()+1
    wide:onMenuSelect(wide.item_table[index])
    assert(host._book_detail_view):onClose()
    flush_actions()
    local back=assert(host._discovery_menu)
    assert(back.page==2 and back:getFocusItem().idx==index,'the selected page and focus were lost')
    back.item_table[101].callback()
    wait_until(function() return not host.discovery_loading end)
    local next_batch=assert(host._discovery_menu)
    assert(#next_batch.item_table==2 and next_batch.item_table[1].text==tr('Previous results')
        and next_batch.item_table[2].text=='Overflow fixture 101','could not reach the first match after the batch limit')
    more.callback()
    assert(host._discovery_menu==next_batch and not host.discovery_loading,'stale result reopened a previous batch')
    next_batch.item_table[2].callback()
    local overflow_detail=assert(host._book_detail_view)
    assert(overflow_detail.data.title=='Overflow fixture 101')
    overflow_detail:onClose();flush_actions()
    next_batch=assert(host._discovery_menu)
    assert(next_batch:getFocusItem().idx==2,'closing details returned to a different result batch')
    next_batch.item_table[1].callback()
    wait_until(function() return not host.discovery_loading end)
    back=assert(host._discovery_menu)
    assert(back.page==2 and back:getFocusItem().idx==index,'previous result batch lost the browse position')
    if stage=='write' then
        local entry=batch('search',0,{card('966200','Overflow fixture inserted')})
        entry.keyword='Synthetic changed cache'
        entry.has_more=false
        assert(Cache.save(host,entry))
        local next_info,info=nil,host.showInfo
        host.showInfo=function(_,message) next_info=message end
        back.item_table[101].callback()
        wait_until(function() return not host.discovery_loading end)
        host.showInfo=info
        assert(next_info==tr('Saved bookstore lists changed. Search again.') and host._discovery_menu==back
            and back.page==2,'cache change lost the existing result list or silently skipped a book')
        assert(require('weread.lib.discovery_cache'):new(host.library_db,host.client)
            :remove_search(entry.keyword,entry._cache_generation,entry.source_kind)=='deleted')
    end
    local function assert_same_results()
        assert(not back._shelf_popup and host._discovery_menu==back and host.shelf_view._shelf_popup==back
            and back.page==2 and back:getFocusItem().idx==index and not host.discovery_loading,
            'refinement lost the previous result page or focus')
    end
    back:onLeftButtonTap()
    local refinement=assert(back._shelf_popup)
    refinement:setInputText('　 ')
    refinement:onCloseDialog()
    assert_same_results()
    if stage=='write' then
        back:onLeftButtonTap()
        local cancelled=assert(back._shelf_popup)
        cancelled:setInputText('Overflow fixture 101')
        cancelled.enter_callback()
        assert(host.discovery_loading)
        cancelled:onCloseDialog()
        assert_same_results()
        cancelled.enter_callback()
        assert_same_results()
    end
    back:onLeftButtonTap()
    refinement=assert(back._shelf_popup)
    local empty_message,info=nil,host.showInfo
    host.showInfo=function(_,message) empty_message=message end
    refinement:setInputText('No matching fixture')
    refinement.enter_callback()
    wait_until(function() return not host.discovery_loading end)
    host.showInfo=info
    assert(empty_message==tr('No matching books in saved bookstore lists.') and back._shelf_popup==refinement
        and host._discovery_menu==back and back.page==2 and back:getFocusItem().idx==index)
    refinement:onCloseDialog()
    assert_same_results()
    back:onLeftButtonTap()
    refinement=assert(back._shelf_popup)
    assert(refinement:getInputText()=='Overflow fixture')
    refinement:setInputText('Overflow fixture 101')
    refinement.enter_callback()
    wait_until(function() return not host.discovery_loading end)
    local narrowed=assert(host._discovery_menu)
    assert(#narrowed.item_table==1 and narrowed.item_table[1].text=='Overflow fixture 101')
    narrowed:onLeftButtonTap()
    local clear=assert(narrowed._shelf_popup)
    clear:setInputText('　 ')
    clear.enter_callback()
    wait_until(function() return not host.discovery_loading end)
    local all=assert(host._discovery_menu)
    assert(all~=narrowed and #all.item_table==101 and all.item_table[101].text==tr('More results'),
        'clearing a result filter did not return to the first batch of saved books')
    all:onLeftButtonTap()
    local again=assert(all._shelf_popup)
    again:setInputText('Overflow fixture 101')
    again.enter_callback()
    wait_until(function() return not host.discovery_loading end)
    narrowed=assert(host._discovery_menu)
    assert(#narrowed.item_table==1 and narrowed.item_table[1].text=='Overflow fixture 101')
    narrowed:onMenuSelect(narrowed.item_table[1])
    local stale_detail=assert(host._book_detail_view)
    open_store(nil)
    stale_detail:onClose()
    back:onLeftButtonTap()
    assert(not host._discovery_menu and not host.shelf_view._shelf_popup and not host._book_detail_view,
        'an old result or detail reopened the signed-in search after account change')
    local guest=query(keyword)
    assert(#guest.item_table==2 and guest.item_table[1].text=='Café 公开重复条目'
        and guest.item_table[2].text==public.title,'guest search saw account-only books')
    guest:onLeftButtonTap()
    local stale_refinement=assert(guest._shelf_popup)
    stale_refinement:setInputText('Previous account fixture')
    stale_refinement.enter_callback()
    assert(host.discovery_loading)
    open_store('965220')
    stale_refinement.enter_callback()
    assert(not host.discovery_loading and not host.shelf_view._shelf_popup and not guest._shelf_popup,
        'a refinement survived closure or restarted on the new account')
    local second_account=query(keyword)
    assert(#second_account.item_table==3 and second_account.item_table[1].text==foreign.title
        and second_account.item_table[2].text=='Café 公开重复条目'
        and second_account.item_table[3].text==public.title,'bookstore results leaked between accounts')

    open_store('965210')
    local before=assert(host.discovery_state)
    local store=host.shelf_view
    local function primary_search(text)
        store.on_search()
        local input=assert(store._shelf_popup)
        input:setInputText(text)
        input.enter_callback()
        return input
    end
    primary_search(keyword)
    wait_until(function() return not host.discovery_loading end)
    local local_results=host._discovery_menu
    assert(local_results and store._shelf_popup==local_results and local_results.title==tr('Saved bookstore books'),
        'the normal offline Search button did not try saved books after a cache miss')
    assert(#local_results.item_table==3 and local_results.item_table[1].text==first.title
        and local_results.item_table[2].text==second.title and local_results.item_table[3].text==public.title
        and host.discovery_state==before)
    local_results:onClose()
    local show_info=host.showInfo
    local message
    host.showInfo=function(_,text) message=text end
    local empty=primary_search('No cached fixture for this search')
    wait_until(function() return not host.discovery_loading end)
    host.showInfo=show_info
    assert(message==tr('No matching books in saved bookstore lists.') and host.discovery_state==before
        and store._shelf_popup==empty and empty:getInputText()=='No cached fixture for this search',
        'an offline search without matches did not preserve the editable query')
    empty:onCloseDialog()
    local abandoned=primary_search(keyword)
    assert(host.discovery_loading)
    abandoned:onCloseDialog()
    wait_until(function() return not host.discovery_loading end)
    assert(host.discovery_state==before and not store._shelf_popup and not host._discovery_menu,
        'closing the offline input revived its search')

    if protected then
        assert(require('weread.lib.network_link').protected(host))
        host:closeWeReadUI()
        if stage=='write' then assert(Cache.remember(host,before,{anchor=1,focus='965021'})) end
        return
    end

    local requests=require('weread.ui.discovery_request')
    local source=require('weread.lib.discovery_source')
    local original_fetch,original_link=source.fetch,host.isNetworkLinkAvailable
    local connected=true
    host.isNetworkLinkAvailable=function() return connected end
    source.fetch=function()
        require('socket').sleep(.8)
        error('discovery/gateway_unavailable',0)
    end
    local searching=primary_search(keyword)
    wait_until(function()
        local job=host.discovery_request_context
        return job and job.worker and job.worker.job~=nil
    end)
    assert(store._shelf_popup==searching and searching:getInputText()==keyword,
        'ordinary bookstore requests discarded their editable input before completing')
    connected=false
    requests.network_disconnected(host)
    connected=true
    wait_until(function() return not host.discovery_loading end)
    local fallback=host._discovery_menu
    assert(fallback and store._shelf_popup==fallback and fallback.title==tr('Saved bookstore books')
        and #fallback.item_table==3 and fallback.item_table[1].text==first.title and host.discovery_state==before,
        'a search interrupted by a disconnect did not reuse the original query in saved bookstore books')
    fallback:onClose()
    local cancelled=primary_search(keyword)
    wait_until(function()
        local job=host.discovery_request_context
        return job and job.worker and job.worker.job~=nil
    end)
    cancelled:onCloseDialog()
    assert(not host.discovery_loading and not store._shelf_popup and host.discovery_state==before,
        'closing the ordinary search prompt did not cancel its live worker')

    source.fetch=function() error('discovery/gateway_unavailable',0) end
    primary_search(keyword)
    wait_until(function() return not host.discovery_loading end)
    local failed_remote=host._discovery_menu
    assert(failed_remote and store._shelf_popup==failed_remote and failed_remote.title==tr('Saved bookstore books'),
        'a failed online search did not try the matching saved books while the link was still available')
    failed_remote:onClose()
    source.fetch=function() error('discovery/rate_limited',0) end
    host.showInfo=function(_,text) message=text end
    local limited=primary_search(keyword)
    wait_until(function() return not host.discovery_loading end)
    host.showInfo=show_info
    assert(message==tr('Bookstore requests are limited. Please try again later.') and store._shelf_popup==limited
        and limited:getInputText()==keyword and host.discovery_state==before and not host._discovery_menu,
        'a rate-limited search lost its original query or changed the current results')
    limited:onCloseDialog()
    source.fetch=function(_,request)
        assert(request.kind=='search' and request.cursor==0 and request.keyword=='Fresh online results')
        return batch('search',0,{card('965005','Fresh online result')},'gateway')
    end
    primary_search('Fresh online results')
    wait_until(function() return not host.discovery_loading end)
    assert(host.discovery_state.keyword=='Fresh online results' and host.discovery_state.books[1].bookId=='965005'
        and not host.discovery_state.cached and not store._shelf_popup and host.shelf_view~=store,
        'a successful ordinary search did not replace the prompt with fresh results')
    source.fetch,host.isNetworkLinkAvailable=original_fetch,original_link
    store=host.shelf_view

    primary_search('Past remote query')
    wait_until(function() return not host.discovery_loading end)
    assert(host.discovery_state.cached and host.discovery_state._cached_covers_only and host.discovery_state.kind=='search'
        and host.discovery_state.keyword=='Past remote query' and host.discovery_state.cursor==0
        and host.discovery_state.books[1].bookId=='965020',
        'normal offline Search no longer prefers the exact saved query')
    host:closeWeReadUI()
    -- The separate restart case begins on the previously saved second batch.
    if stage=='write' then assert(Cache.remember(host,before,{anchor=1,focus='965021'})) end
    print('WEREAD_SAVED_BOOKSTORE_SEARCH='..stage)
end
