-- Real search input, account-local SQLite and offline reopen, synthetic data.
return function(host,mode,pump,evidence)
    local UI=require('ui/uimanager')
    local H=require('weread.lib.recent_searches')
    local Popup=require('weread.ui.shelf_popup')
    local tr=require('weread.lib.plugin_util').tr
    local show_info=host.showInfo
    local keyboard_setting=G_reader_settings:readSetting('virtual_keyboard_enabled')
    G_reader_settings:saveSetting('virtual_keyboard_enabled',true)
    host.showInfo=function() end
    local function home()
        host:closeWeReadUI();host.discovery_state=nil;host:showHome()
        local view=assert(host.shelf_view);view.on_search()
        return view,assert(view._shelf_popup)
    end
    local function open_recent()
        local view,input=home()
        input.buttons[3][1].callback()
        return view,assert(host._discovery_menu,'recent search menu missing')
    end
    local function choose(menu,row,button)
        menu:onMenuHold(row)
        local dialog=assert(menu._shelf_popup,'recent search options did not open')
        local action=dialog.buttons[button or 2][1]
        assert(action.text==tr(button==1 and 'Open saved results' or 'Remove'))
        action.callback()
        return menu._shelf_popup
    end
    if mode=='live' then
        local snapshot,err,account,original=H.list(host);assert(not err and H.clear(host,snapshot,account,original))
        local _,input=home();input:setInputText('  合成搜索乙  ')
        UI:forceRePaint();require('device').screen:shot(evidence..'/recent-search-input.png')
        input.buttons[1][2].callback()
        pump(function() return not host.discovery_loading end)
        assert(host.discovery_state and host.discovery_state.keyword=='合成搜索乙')
        _,input=home();input:setInputText('未缓存查询')
        input.buttons[2][2].callback()
        pump(function() return not host.discovery_loading end)
        local items=assert(H.list(host)).entries
        assert(#items==2 and items[1].keyword=='未缓存查询' and items[1].public
            and items[2].keyword=='合成搜索乙' and not items[2].public,'search submission did not persist independent history')
        local _,menu=open_recent()
        assert(#menu.item_table==3 and menu.item_table[1].text=='未缓存查询')
        UI:forceRePaint();require('device').screen:shot(evidence..'/recent-search-list.png')
        Popup.close(host.shelf_view)
    else
        local _,menu=open_recent()
        assert(#menu.item_table==3 and menu.item_table[1].text=='未缓存查询'
            and menu.item_table[2].text=='合成搜索乙','history was not recovered in fresh process')
        menu:onMenuSelect(menu.item_table[2])
        pump(function() return not host.discovery_loading end)
        assert(host.discovery_state and host.discovery_state.cached and host.discovery_state.keyword=='合成搜索乙',
            'recent search did not use cached result offline')
        _,menu=open_recent()
        local account_key=host.library_db.accountKey
        host.library_db.accountKey=function() return string.rep('c',20) end
        assert(#assert(H.list(host)).entries==0,'recent search leaked across accounts')
        local stale=menu.item_table[1].callback;stale()
        host.library_db.accountKey=account_key
        assert(host._discovery_menu==menu,'stale account action changed the menu')
        local confirm=assert(choose(menu,menu.item_table[1]));confirm.cancel_callback()
        assert(#H.list(host).entries==2,'cancelled removal changed history')
        confirm=assert(choose(menu,menu.item_table[1]));confirm.ok_callback()
        menu=assert(host._discovery_menu);assert(#menu.item_table==2 and #H.list(host).entries==1,'removal failed')
        menu:onMenuSelect(menu.item_table[2]);confirm=assert(UI:getTopmostVisibleWidget());confirm.ok_callback()
        assert(#H.list(host).entries==0,'clear failed')

        local per_page=G_reader_settings:readSetting('items_per_page')
        G_reader_settings:saveSetting('items_per_page',7)
        for index=H.LIMIT,1,-1 do assert(H.record(host,'分页合成查询 '..index,false)) end
        _,menu=open_recent();menu:onGotoPage(2)
        local index=menu:getFirstVisibleItemIndex()+1
        local removed,successor=menu.item_table[index],menu.item_table[index+1]
        confirm=assert(choose(menu,removed));confirm.ok_callback()
        local focus=assert(menu:getFocusItem())
        assert(host._discovery_menu==menu and menu.page==2 and focus.idx==index
            and focus.entry.text==successor.text and #H.list(host).entries==H.LIMIT-1,
            'deep history deletion lost the current page or neighboring term')
        menu:onMenuSelect(removed);removed.callback();menu:onMenuHold(menu.item_table[1])
        menu:onMenuSelect(menu.item_table[#menu.item_table])
        assert(host._discovery_menu==menu and not menu._shelf_popup,
            'hidden or stale history action triggered a search or confirmation')
        confirm=assert(choose(menu,focus.entry))
        assert(H.record(host,successor.text,true),'could not seed a concurrent public search')
        confirm.ok_callback()
        focus=assert(menu:getFocusItem())
        assert(menu.page==2 and focus.idx==index+1 and focus.entry.text==successor.text
            and not H.list(host).entries[focus.idx].public and #H.list(host).entries==H.LIMIT,
            'concurrent refresh focused the wrong search mode or lost an entry')
        confirm=assert(choose(menu,focus.entry))
        Popup.close(host.shelf_view);confirm.ok_callback()
        assert(not host._discovery_menu and not menu._shelf_popup and #H.list(host).entries==H.LIMIT,
            'closed history confirmation changed stored terms')

        local cache=require('weread.lib.discovery_cache'):new(host.library_db,host.client)
        local keyword='同词的两种查询 ＡＬＰＨＡ'
        local function result(source,id,cursor,more)
            return {kind='search',keyword=keyword,cursor=cursor,next_cursor=cursor+1,has_more=more,
                source_kind=source,loaded_at=os.time(),books={{bookId=id,title='离线合成书目 '..id,author='',
                    category='',cover='https://cdn.weread.qq.com/fixture-history-cover.png'}}}
        end
        local public_first=result('public','SYN-RECENT-PUBLIC-1',0,true)
        public_first._cache_generation=assert(cache:write(public_first))
        assert(cache:write(result('public','SYN-RECENT-PUBLIC-2',1,false),public_first,true))
        assert(H.record(host,keyword,false) and H.record(host,keyword,true))
        for i=9,1,-1 do assert(H.record(host,'候选查询 '..i,false)) end
        local function find_result(list,public)
            local mode_text=tr(public and 'Public search' or 'WeRead search')
            for row_index,row in ipairs(list.item_table) do
                if row.text==keyword and row.mandatory==mode_text then return row_index,row end
            end
        end
        _,menu=open_recent()
        local original_menu=menu
        local normal_index,normal_row=find_result(menu,false)
        menu:onGotoPage(menu:getPageNumber(normal_index))
        local standby_page=menu.page
        assert(standby_page>1,'recent cache selection stayed on first page')
        local old_link,old_run,old_covers=host.isNetworkLinkAvailable,host.runOnlineTask,host.fetchVisibleShelfCovers
        local message,cover_prefetches=nil,0
        host.showInfo=function(_,text) message=text end
        host.isNetworkLinkAvailable=function() return true end
        host.runOnlineTask=function() error('opening a saved result started an online request') end
        host.fetchVisibleShelfCovers=function(plugin,view,...)
            if view._discovery_tab=='store' then cover_prefetches=cover_prefetches+1;return end
            return old_covers(plugin,view,...)
        end
        choose(menu,normal_row,1)
        pump(function() return not host.discovery_loading end)
        assert(host._discovery_menu==menu and menu.page==standby_page and not host.discovery_state
            and message==tr('No saved results for this search. Search online to save them.'),
            'ordinary history used the public batch or lost its position after a cache miss')
        local unfiltered_index=normal_index-2
        local unfiltered_term=menu.item_table[unfiltered_index].text
        menu.itemnumber=unfiltered_index
        menu:switchItemTable(nil,nil,unfiltered_index)
        local unfiltered_page=menu.page
        local function filter(value,button)
            menu:onLeftButtonTap()
            local prompt=assert(menu._shelf_popup,'recent search filter did not open')
            if value then prompt:setInputText(value) end
            prompt.buttons[1][button or 2].callback()
        end
        filter('取消筛选',3)
        focus=assert(menu:getFocusItem())
        assert(menu.page==unfiltered_page and focus.idx==unfiltered_index,'cancelling filter changed the reading point')
        filter('alpha　两种查询')
        assert(#menu.item_table==2 and find_result(menu,true) and find_result(menu,false),
            'Unicode and multiple terms did not find both search modes')
        UI:forceRePaint();require('device').screen:shot(evidence..'/recent-search-filtered.png')
        local public_index,public_row=find_result(menu,true)
        menu:onGotoPage(menu:getPageNumber(public_index))
        choose(menu,public_row,1)
        pump(function() return not host.discovery_loading end)
        local first=assert(host.discovery_state)
        assert(first.cached and first.source_kind=='public' and first.books[1].bookId=='SYN-RECENT-PUBLIC-1'
            and cover_prefetches==0,'public history opened the wrong batch or prefetched its cover')
        host:loadDiscoveryBatch(first.kind,first.keyword,first.next_cursor,false,false,first,1)
        pump(function() return not host.discovery_loading end)
        assert(host.discovery_state.cached and host.discovery_state.books[1].bookId=='SYN-RECENT-PUBLIC-2'
            and cover_prefetches==0,'second local batch changed source or prefetched its cover')
        host.isNetworkLinkAvailable=old_link
        host.shelf_view:onClose()
        pump(function() return host._discovery_menu and host._discovery_menu~=original_menu end)
        menu=host._discovery_menu
        focus=assert(menu:getFocusItem())
        assert(#menu.item_table==2 and menu.page==menu:getPageNumber(public_index) and focus.idx==public_index
            and focus.entry.mandatory==tr('Public search'),'Back lost the filter, selected history mode or page')
        assert(cache:write(result('native','SYN-RECENT-NATIVE',0,false)))
        normal_index,normal_row=find_result(menu,false)
        menu:onGotoPage(menu:getPageNumber(normal_index))
        choose(menu,normal_row,1)
        pump(function() return not host.discovery_loading end)
        assert(host.discovery_state.cached and host.discovery_state.source_kind=='native'
            and host.discovery_state.books[1].bookId=='SYN-RECENT-NATIVE' and cover_prefetches==0,
            'ordinary history did not open its own saved copy')
        host.shelf_view:onClose()
        pump(function() return host._discovery_menu and host._discovery_menu~=menu end)
        menu=host._discovery_menu
        assert(#menu.item_table==2,'returning from the ordinary result lost the filter')
        local _,ordinary=find_result(menu,false)
        confirm=assert(choose(menu,ordinary));confirm.ok_callback()
        assert(#menu.item_table==1 and find_result(menu,true),'filtered removal touched the wrong history entry')
        local count=0
        for _,entry in ipairs(H.list(host).entries) do
            if entry.keyword==keyword then assert(entry.public,'ordinary history survived filtered removal');count=count+1 end
        end
        assert(count==1 and #H.list(host).entries==H.LIMIT-1,'filtered removal changed an unrelated history entry')
        filter(nil,1)
        focus=assert(menu:getFocusItem())
        assert(menu.page==unfiltered_page and focus.idx==unfiltered_index and focus.entry.text==unfiltered_term,
            'clearing the filter did not restore the original page and focus')
        host.runOnlineTask,host.fetchVisibleShelfCovers=old_run,old_covers
        if per_page==nil then G_reader_settings:delSetting('items_per_page')
        else G_reader_settings:saveSetting('items_per_page',per_page) end
    end
    host:closeWeReadUI();host.discovery_state=nil;host.showInfo=show_info
    if keyboard_setting==nil then G_reader_settings:delSetting('virtual_keyboard_enabled')
    else G_reader_settings:saveSetting('virtual_keyboard_enabled',keyboard_setting) end
    return true
end
