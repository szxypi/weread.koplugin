-- Real offline search-history menu and per-account SQLite, synthetic data only.
return function(host,mode,pump,evidence)
    local Cache=require('weread.lib.discovery_cache')
    local cache=Cache:new(host.library_db,host.client)
    local UI=require('ui/uimanager')
    local Util=require('weread.lib.plugin_util')
    local public_label=Util.T(Util.tr('Public search: %1'),'合成搜索乙')
    local accented_keyword='合成查询 8 Café'
    local function filter(menu,value,button)
        menu:onLeftButtonTap()
        local input=assert(menu._shelf_popup,'saved-search filter did not open')
        if value then input:setInputText(value) end
        input.buttons[1][button or 2].callback()
        assert(not menu._shelf_popup and UI:getTopmostVisibleWidget()==menu,'filter did not return to its list')
    end
    local function state(keyword,id)
        return {kind='search',keyword=keyword,cursor=0,next_cursor=0,has_more=false,loaded_at=os.time(),
            source_kind='native',books={{bookId=id,title='合成书籍',author='',category='',cover=''}}}
    end
    if mode=='live' then
        local previous
        for cursor=0,11 do
            local batch=state('合成查询 1','SYN-1')
            batch.cursor,batch.next_cursor,batch.has_more=cursor,cursor+1,cursor<11
            if cursor>0 then
                for index=1,100 do
                    batch.books[index]={bookId='SYN-BATCH-'..cursor..'-'..index,
                        title=string.rep('合成书目 ',50)..index,author='',category='',cover=''}
                end
            end
            batch._cache_generation=assert(cache:write(batch,previous,previous~=nil))
            previous=batch
        end
        for index=2,10 do
            assert(cache:write(state(index==8 and accented_keyword or '合成查询 '..index,'SYN-'..index)))
        end
        assert(cache:write(state('合成搜索甲','SYN-ALPHA')))
        assert(cache:write(state('合成搜索乙','SYN-BETA')))
    end
    local per_page=G_reader_settings:readSetting('items_per_page')
    G_reader_settings:saveSetting('items_per_page',5)
    host:closeWeReadUI();host.discovery_state=nil;host:showHome()
    local view=assert(host.shelf_view);view.on_search()
    local dialog=assert(view._shelf_popup)
    view.on_page_changed(view.page);assert(view._shelf_redraw,'fixture did not defer background redraw')
    dialog.buttons[1][3].callback()
    pump(function() return host._discovery_menu~=nil or host.saved_searches_job==nil end)
    local menu=assert(host._discovery_menu,'saved searches menu failed to open')
    assert(host.shelf_view==view and view._shelf_popup==menu and view._shelf_redraw,
        'background redraw replaced the saved-search menu')
    assert(#menu.item_table==12 and menu.item_table[1].text==(mode=='live' and '合成搜索乙' or public_label)
        and menu.item_table[2].text==(mode=='live' and '合成搜索甲' or '合成搜索乙'),
        'saved searches are not in most recently saved order')
    assert(menu.page_num>1,'saved search pagination fixture did not paginate')
    UI:forceRePaint()
    require('device').screen:shot(evidence..'/saved-searches.png')
    menu:onGotoPage(menu.page_num);assert(menu.page==menu.page_num)
    local old_row=menu.item_table[#menu.item_table]
    filter(menu,'　ＣＡＦÉ　合成查询　')
    assert(#menu.item_table==1 and menu.item_table[1].saved_entry.keyword==accented_keyword,
        'fullwidth, Unicode case and all filter terms did not match the saved keyword')
    old_row.callback();menu:onMenuHold(old_row)
    assert(not host.saved_searches_job and UI:getTopmostVisibleWidget()==menu,'obsolete row still allowed a cache action')
    filter(menu,'匹配不到的搜索词')
    assert(#menu.item_table==1 and menu.item_table[1].select_enabled==false,'empty filter had no status')
    filter(menu,nil,1)
    assert(#menu.item_table==12 and menu.page==menu.page_num,'clearing the filter lost the previous page')
    local CacheUI=require('weread.ui.discovery_cache')
    local read=CacheUI.read
    local ffi=require('ffi')
    local parent=tonumber(ffi.C.getpid())
    CacheUI.read=function(plugin,query,cursor,...)
        if query and query.keyword=='合成查询 1' then
            assert(tonumber(ffi.C.getpid())~=parent,'saved result read on the interface')
            require('socket').sleep(.9)
        end
        return read(plugin,query,cursor,...)
    end
    menu:onMenuSelect(menu.item_table[#menu.item_table])
    assert(host.saved_searches_job and host._discovery_menu==menu and not host.busy_message)
    local heartbeat=false
    UI:scheduleIn(.1,function() heartbeat=true end)
    pump(function() return heartbeat end)
    assert(host.saved_searches_job and host._discovery_menu==menu and menu.page==menu.page_num)
    pump(function() return host.busy_message~=nil or not host.saved_searches_job end)
    assert(host.busy_message):onTapClose()
    assert(host._discovery_menu==menu and not host.saved_searches_job and view._shelf_popup==menu)
    CacheUI.read=read
    filter(menu,'　１　合成查询　')
    assert(#menu.item_table==2 and menu.item_table[1].saved_entry.keyword=='合成查询 10'
        and menu.item_table[2].saved_entry.keyword=='合成查询 1','filter lost saved ordering')
    menu:onMenuSelect(menu.item_table[2])
    pump(function() return not host.saved_searches_job end)
    assert(host.discovery_state.cached and host.discovery_state.keyword=='合成查询 1'
        and host.discovery_state.has_more and host.shelf_view.books[1].bookId=='SYN-1','older saved search did not reopen')
    local first=host.discovery_state
    host:loadDiscoveryBatch(first.kind,first.keyword,first.next_cursor,false,false,first,1)
    pump(function() return host.discovery_state~=first and not host.discovery_loading end)
    assert(host.discovery_state.cursor==1,'fixture failed to open the next saved result batch')
    host.shelf_view:onClose()
    pump(function() return host._discovery_menu and host._discovery_menu~=menu end)
    menu=assert(host._discovery_menu)
    local focus=menu:getFocusItem()
    assert(host.shelf_view._discovery_tab=='home' and #menu.item_table==2 and focus and focus.idx==2
        and menu.item_table[2].saved_entry.keyword=='合成查询 1','Back from a later result batch lost the filter or selection')
    UI:forceRePaint()
    require('device').screen:shot(evidence..'/saved-searches-filtered-return.png')
    menu:onClose()
    view=assert(host.shelf_view);view.on_search();dialog=assert(view._shelf_popup);dialog.buttons[1][3].callback()
    pump(function() return host._discovery_menu~=nil or host.saved_searches_job==nil end)
    menu=assert(host._discovery_menu)
    menu:onMenuSelect(menu.item_table[mode=='live' and 1 or 2])
    pump(function() return host.discovery_state and host.discovery_state.keyword=='合成搜索乙' end)
    assert(host.discovery_state.cached and host.discovery_state.keyword=='合成搜索乙'
        and #host.shelf_view.books==1 and host.shelf_view.books[1].bookId=='SYN-BETA',
        'saved search did not reopen the offline result')
    view=assert(host.shelf_view);view.on_search();dialog=assert(view._shelf_popup)
    assert(dialog:getInputText()=='合成搜索乙','offline saved search did not restore its query')
    if mode=='live' then
        dialog.buttons[1][3].callback()
        pump(function() return host._discovery_menu~=nil or host.saved_searches_job==nil end)
        menu=assert(host._discovery_menu)
        filter(menu,'查询 3')
        local target=assert(menu.item_table[1]);assert(#menu.item_table==1 and target.text=='合成查询 3')
        menu:onMenuHold(target)
        local confirm=assert(require('ui/uimanager'):getTopmostVisibleWidget())
        assert(confirm.ok_callback and confirm.cancel_callback)
        confirm.cancel_callback();assert(cache:read{kind='search',keyword='合成查询 3'})
        menu:onMenuHold(target);confirm=assert(require('ui/uimanager'):getTopmostVisibleWidget());confirm.ok_callback()
        pump(function() return host._discovery_menu and host._discovery_menu~=menu and not host.saved_searches_job end)
        menu=host._discovery_menu
        assert(#menu.item_table==1 and menu.item_table[1].select_enabled==false and not cache:read{kind='search',keyword='合成查询 3'},
            'removing the only filtered result did not preserve the filter')
        filter(menu,nil,1)
        assert(#menu.item_table==11)
        assert(cache:read{kind='search',keyword='合成搜索乙'} and cache:read{kind='search',keyword='合成查询 1'})
        require('ui/uimanager'):forceRePaint();require('device').screen:shot(evidence..'/saved-searches-removed.png')
        local public=state('合成搜索乙','SYN-PUBLIC-BETA');public.source_kind='public'
        assert(cache:write(public))
    else
        dialog.buttons[2][2].callback()
        pump(function() return host.discovery_state.source_kind=='public' end)
        assert(host.discovery_state.cached and host.shelf_view.books[1].bookId=='SYN-PUBLIC-BETA',
            'explicit public search restored the ordinary snapshot')
        view=assert(host.shelf_view);view.on_search();dialog=assert(view._shelf_popup);dialog.buttons[1][3].callback()
        pump(function() return host._discovery_menu~=nil or host.saved_searches_job==nil end)
        menu=assert(host._discovery_menu)
        filter(menu,'合成搜索乙')
        assert(#menu.item_table==2 and menu.item_table[1].text==public_label and menu.item_table[2].text=='合成搜索乙')
        local live_view,public_state=host.shelf_view,host.discovery_state
        menu:onMenuSelect(menu.item_table[1])
        pump(function() return not host.saved_searches_job end)
        assert(host.shelf_view~=live_view and host.discovery_state.source_kind=='public'
            and host.shelf_view.books[1].bookId=='SYN-PUBLIC-BETA',
            'saved public row opened the ordinary snapshot')
        host.shelf_view:onClose()
        pump(function() return host._discovery_menu and host._discovery_menu~=menu end)
        menu=assert(host._discovery_menu)
        assert(host.discovery_state==public_state and #menu.item_table==2 and menu.item_table[1].text==public_label,
            'Back from a public result switched providers or lost the filter')
        menu:onMenuHold(menu.item_table[1])
        assert(require('ui/uimanager'):getTopmostVisibleWidget().ok_callback)()
        pump(function() return host._discovery_menu and host._discovery_menu~=menu and not host.saved_searches_job end)
        assert(cache:read({kind='search',keyword='合成搜索乙'},0).books[1].bookId=='SYN-BETA'
            and not cache:read({kind='search',keyword='合成搜索乙',public_only=true},0),'deletion crossed saved sources')
        assert(not cache:read{kind='search',keyword='合成查询 3'},'removed search returned after restart')
        local Recent=require('weread.lib.recent_searches')
        local recent,err,account,original=Recent.list(host)
        assert(not err and recent.entries[1].keyword=='合成搜索乙' and recent.entries[1].public)
        assert(Recent.remove(host,recent,account,original,1))
    end
    host:closeWeReadUI();host.discovery_state=nil
    host:showDiscoveryPage('store',{}, {title=Util.tr('Bookstore')})
    view=assert(host.shelf_view);view.on_search();assert(view._shelf_popup).buttons[1][3].callback()
    pump(function() return host._discovery_menu~=nil or host.saved_searches_job==nil end)
    menu=assert(host._discovery_menu)
    filter(menu,'合成搜索甲')
    assert(#menu.item_table==1 and menu.item_table[1].saved_entry.keyword=='合成搜索甲')
    menu:onMenuSelect(menu.item_table[1]);pump(function() return not host.saved_searches_job end)
    local kept_results=host.shelf_view
    assert(kept_results~=view and kept_results.books[1].bookId=='SYN-ALPHA')
    kept_results:onClose()
    pump(function() return host._discovery_menu and host._discovery_menu~=menu end)
    menu=assert(host._discovery_menu)
    assert(host.shelf_view==kept_results and #menu.item_table==1 and menu.item_table[1].text=='合成搜索甲',
        'opening from an empty bookstore could not return to the same filtered saved-search menu')
    host:closeWeReadUI();host.discovery_state=nil
    if per_page==nil then G_reader_settings:delSetting('items_per_page') else G_reader_settings:saveSetting('items_per_page',per_page) end
    return true
end
