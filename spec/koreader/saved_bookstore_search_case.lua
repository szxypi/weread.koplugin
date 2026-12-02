return function(host,stage,switch_account,wait_until,flush_actions)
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
        local historical=batch('search',0,{card('965020','Past result')})
        historical.keyword='Past remote query'
        assert(Cache.save(host,historical))
        assert(Cache.remember(host,assert(Cache.read(host,historical,0)),{anchor=1,focus='965020'}))
    end

    local keyword='　CAFÉ　编者　'
    local function prepare(input)
        local view=assert(host.shelf_view)
        view.on_search()
        local dialog=assert(view._shelf_popup)
        dialog:setInputText(input)
        local button=assert(dialog.buttons[3][2])
        assert(button.text==tr('Search saved books'))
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

    open_store('965210')
    local state=assert(host.discovery_state)
    assert(state.keyword=='Past remote query')
    local history=host._bookstore_history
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
    assert(#require('weread.lib.recent_searches').list(host).entries==0,'offline lookup polluted recent searches')
    menu=query('９６５００２')
    assert(#menu.item_table==1 and menu.item_table[1].text==second.title,'full-width book number did not match')

    open_store(nil)
    local guest=query(keyword)
    assert(#guest.item_table==2 and guest.item_table[1].text=='Café 公开重复条目'
        and guest.item_table[2].text==public.title,'guest search saw account-only books')
    open_store('965220')
    local second_account=query(keyword)
    assert(#second_account.item_table==3 and second_account.item_table[1].text==foreign.title
        and second_account.item_table[2].text=='Café 公开重复条目'
        and second_account.item_table[3].text==public.title,'bookstore results leaked between accounts')
    host:closeWeReadUI()
    print('WEREAD_SAVED_BOOKSTORE_SEARCH='..stage)
end
