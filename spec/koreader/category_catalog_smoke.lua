-- Packaged native menus, actual HTTP/worker/SQLite; synthetic public data.
return function(plugin,evidence)
    local UIManager=require('ui/uimanager')
    local Screen=require('device').screen
    local Catalog=require('weread.lib.category_catalog')
    local Settings=require('weread.lib.settings')
    local socket,ffi=require('socket'),require('ffi')
    local pid=tonumber(ffi.C.getpid())
    local client,settings=plugin.client,plugin.settings
    local http,ltn12=require('socket.http'),require('ltn12')
    local function request(path,data)
        local body=data and client:json_encode(data);local chunks={}
        local _,code=http.request{url=settings.mock_endpoint..path,proxy=settings.mock_endpoint,method=data and 'POST' or 'GET',
            source=body and ltn12.source.string(body),sink=ltn12.sink.table(chunks),
            headers=body and {['content-type']='application/json',['content-length']=#body} or {}}
        assert(code==200);return client:json_decode(table.concat(chunks))
    end
    local function count()
        local n=0;for _,row in ipairs(request('/__state').totals) do if row.path=='/web/categories' then n=n+row.count end end;return n
    end
    local function control(value) request('/__control',value) end
    local function pump(predicate)
        local deadline=socket.gettime()+20
        repeat
            UIManager:shiftScheduledTasksBy(-1e9);UIManager:setInputTimeout(0);UIManager:handleInput()
            if predicate() then return end
            assert(socket.gettime()<deadline,'category runtime deadline')
            socket.sleep(0.01)
        until false
    end
    local function close_notice()
        local widget=UIManager:getTopmostVisibleWidget()
        if widget and widget~=plugin._discovery_menu and widget~=plugin.shelf_view then UIManager:close(widget) end
    end
    plugin:closeWeReadUI()
    local online,connected=plugin.isNetworkOnline,plugin.isNetworkConnected
    plugin.isNetworkOnline=function() error('category directory performed a synchronous Internet check') end
    local native_request=client.request
    client.request=function(self,options)
        if options.url=='https://weread.qq.com/web/categories?rank=1&synckey=0' then
            assert(tonumber(ffi.C.getpid())~=pid,'category HTTP ran on UI event loop')
            assert(options.method=='GET' and options.skip_cookie==true and options.persist_response_cookies==false
                and not options.body and not options.headers.Authorization and not options.headers.Cookie,'public request attached credentials')
        end
        return native_request(self,options)
    end
    control{match='/web/categories',times=0,delay=0.45}
    local before=count()
    assert(plugin:showDiscoveryCategories(true))
    pump(function()
        local operation=plugin.category_catalog_request
        return operation and not operation.notice and plugin.category_catalog_worker and plugin.category_catalog_worker.job~=nil
    end)
    assert(plugin.category_catalog_worker.job.pid~=pid,'category worker is not independent')
    local heartbeat=false;UIManager:scheduleIn(0.1,function() heartbeat=true end)
    pump(function() return heartbeat end)
    assert(plugin.category_catalog_request,'category HTTP blocked heartbeat')
    pump(function() return not plugin.category_catalog_request end)
    assert(count()==before+1 and plugin._discovery_menu and not plugin.busy_message,'category result missing or repeated HTTP')
    UIManager:forceRePaint();Screen:shot(evidence..'/category-catalog-loaded.png')
    local saved=assert(Catalog:new(Settings:new(),client):read(),'new cache instance could not reopen SQLite')
    assert(saved.ranks[1].id=='rising' and saved.categories[1].children[1].id=='100001','stored hierarchy lost child/rank identity')
    -- This database contains only public labels, so signed-out browsing can use
    -- it too. No personal library/account database is opened for this cache.
    plugin:closeWeReadUI();plugin.discovery_categories=nil
    local account=settings:get('account');settings:set('account',{});settings:flush()
    plugin.isNetworkConnected=function() return false end
    plugin.category_catalog_store=Catalog:new(Settings:new(),client)
    local large=Catalog.validate(saved)
    local parent={id='200000',title='合成大目录',rank=false,children={}}
    large.categories[#large.categories+1]=parent
    for index=1,24 do
        local child={id=tostring(200000+index),title='合成分支 '..index,rank=false,children={}}
        parent.children[index]=child
        for leaf=1,200 do
            child.children[leaf]={id=tostring(300000+index*1000+leaf),title='合成叶节点 '..leaf,rank=false,children={}}
        end
    end
    assert(plugin.category_catalog_store:write(large))
    local read=plugin.category_catalog_store.read
    plugin.category_catalog_store.read=function(self)
        assert(tonumber(ffi.C.getpid())~=pid,'category SQLite read ran on the interface')
        socket.sleep(.7)
        return read(self)
    end
    plugin:showBookstore()
    local owner=assert(plugin.shelf_view)
    assert(plugin:showDiscoveryCategories() and not plugin._discovery_menu and not plugin.busy_message)
    heartbeat=false
    UIManager:scheduleIn(.1,function() heartbeat=true end)
    pump(function() return heartbeat end)
    assert(plugin.category_catalog_request and plugin.shelf_view==owner,'category SQLite read blocked the interface')
    pump(function() return plugin.busy_message~=nil end)
    plugin.busy_message:onTapClose()
    assert(not plugin.category_catalog_request and not plugin._discovery_menu and plugin.shelf_view==owner)
    assert(plugin:showDiscoveryCategories())
    pump(function() return not plugin.category_catalog_request end)
    plugin.category_catalog_store.read=read
    local directory=assert(plugin._discovery_menu)
    assert(count()==before+1 and not directory.item_table[2].sub_item_table,'opening the cold category menu fetched HTTP or expanded all categories')
    directory:onMenuSelect(directory.item_table[2])
    local branch=assert(directory.item_table[#directory.item_table])
    assert(branch.text=='合成大目录' and not branch.sub_item_table)
    directory:onMenuSelect(branch)
    assert(#directory.item_table==25 and not directory.item_table[25].sub_item_table)
    directory:onMenuSelect(directory.item_table[25])
    assert(#directory.item_table==201 and directory.item_table[201].text=='合成叶节点 200')
    directory:onGotoPage(directory.page_num)
    local page=directory.page
    local function submit(source,query)
        source:onLeftButtonTap()
        local prompt=assert(source._shelf_popup)
        prompt:setInputText(query)
        prompt.buttons[1][2].callback()
    end
    local Search=require('weread.lib.category_search')
    local match,slow=Search.match,true
    Search.match=function(...)
        assert(tonumber(ffi.C.getpid())~=pid,'large category search matched text on the interface')
        if slow then socket.sleep(.7) end
        return match(...)
    end
    local target='合成分支 24 合成叶节点 200'
    submit(directory,target)
    assert(plugin.category_search_cancel and not plugin.busy_message and not directory._shelf_popup)
    heartbeat=false
    UIManager:scheduleIn(.1,function() heartbeat=true end)
    pump(function() return heartbeat end)
    assert(plugin.category_search_cancel and directory.page==page,'large category search blocked the interface')
    pump(function() return plugin.busy_message~=nil end)
    plugin.busy_message:onTapClose()
    assert(not plugin.category_search_cancel and not directory._shelf_popup and directory.page==page)
    slow=false
    submit(directory,target)
    pump(function() return not plugin.category_search_cancel end)
    local results=assert(directory._shelf_popup)
    local hit=assert(results.item_table[1])
    assert(#results.item_table==1 and hit.entry.id=='324200'
        and hit.text_func():find('合成叶节点 200  ·  ',1,true)
        and hit.text_func():find('合成分支 24',1,true),'parent-qualified search selected the wrong leaf')
    slow=true
    submit(results,'合成大目录')
    pump(function() return plugin.busy_message~=nil end)
    plugin.busy_message:onTapClose()
    assert(directory._shelf_popup==results and not results._shelf_popup,'cancelling a new search lost the old results')
    slow=false
    submit(results,'合成大目录')
    pump(function() return not plugin.category_search_cancel end)
    results=assert(directory._shelf_popup)
    assert(#results.item_table==4825)
    results:onGotoPage(results.page_num)
    assert(results.item_table[4825].entry.id=='324200','large search lost the last result')
    slow=true
    submit(results,target)
    assert(plugin.category_search_cancel)
    UIManager:close(directory)
    assert(not plugin.category_search_cancel and not plugin._discovery_menu,'closing the directory kept a search running')
    Search.match=match
    assert(plugin:showDiscoveryCategories() and plugin._discovery_menu~=directory and not plugin.category_catalog_request)
    local stale=plugin._discovery_menu
    settings:set('account',account);settings:flush()
    stale.item_table[3].callback()
    assert(not plugin.category_catalog_request and count()==before+1,'old guest menu refreshed after account switch')
    plugin:closeWeReadUI();plugin.discovery_categories=nil
    saved.loaded_at=os.time()-3600;assert(plugin.category_catalog_store:write(saved))
    assert(plugin:showDiscoveryCategories())
    pump(function() return not plugin.category_catalog_request end)
    assert(plugin._discovery_menu.title:find(require('weread.lib.plugin_util').tr('Cached'),1,true),'stale saved hierarchy not marked cached')
    local old_picker=plugin._discovery_menu
    assert(plugin:showDiscoveryCategories())
    local replacement=assert(plugin._discovery_menu);assert(replacement~=old_picker)
    replacement:onMenuSelect(replacement.item_table[3])
    assert(plugin._discovery_menu and plugin._discovery_menu~=replacement,'replacement picker retained an expired epoch')
    close_notice()
    UIManager:forceRePaint();Screen:shot(evidence..'/category-catalog-offline.png')
    assert(not plugin:showDiscoveryCategories(true) and not plugin.category_catalog_request,'offline refresh launched worker')
    close_notice();plugin.discovery_categories.loaded_at=os.time()+3600
    assert(plugin:showDiscoveryCategories() and plugin._discovery_menu.title:find(require('weread.lib.plugin_util').tr('Cached'),1,true),
        'clock rollback discarded public labels or marked them fresh')
    close_notice();plugin.isNetworkOnline,plugin.isNetworkConnected=online,connected
    plugin:closeWeReadUI()
    control{match='/web/categories',times=1,status=429,delay=0}
    assert(plugin:showDiscoveryCategories(true));pump(function() return not plugin.category_catalog_request end)
    assert(plugin._discovery_menu and plugin.category_catalog_store:read().loaded_at==saved.loaded_at,'429 replaced persisted hierarchy or lost picker')
    close_notice();local after_failure=count()
    assert(after_failure==before+2,'category 429 retried automatically')

    -- Native busy dismiss, view close, sleep and account changes terminate the
    -- active process; late callbacks do not write caches or reopen menus.
    control{match='/web/categories',times=0,delay=0.6}
    for _,change in ipairs({'dismiss','view','suspend','account','disconnect'}) do
        plugin:closeWeReadUI();assert(plugin:showDiscoveryCategories(true))
        pump(function() return plugin.category_catalog_worker.job~=nil end)
        if change=='dismiss' then plugin.busy_message:onTapClose()
        elseif change=='view' then plugin:closeWeReadUI()
        elseif change=='suspend' then plugin:onSuspend();plugin:onResume()
        elseif change=='disconnect' then
            pump(function()
                return request('/__state').active_requests['https://weread.qq.com/web/categories?rank=1&synckey=0']
            end)
            plugin.isNetworkConnected=function() return false end
            plugin:onNetworkDisconnected()
            plugin.isNetworkConnected=connected
        else settings:set('account',{user_vid='90009999'});settings:flush();plugin:onWeReadAccountChanged() end
        assert(not plugin.category_catalog_request and not plugin.category_catalog_worker.job and not plugin.busy_message,'lifecycle retained category worker')
        if change=='disconnect' then
            assert(plugin._discovery_menu and plugin.discovery_categories.loaded_at==saved.loaded_at,
                'disconnect did not restore the saved category picker')
            close_notice();plugin:closeWeReadUI()
        else assert(not plugin._discovery_menu,'lifecycle reopened category picker') end
        assert(plugin.category_catalog_store:read().loaded_at==saved.loaded_at,'cancel replaced saved hierarchy')
        if change=='account' then settings:set('account',account);settings:flush();plugin:onWeReadAccountChanged() end
    end
    control{match='',times=0,delay=0}
    local until_time=socket.gettime()+0.7;pump(function() return socket.gettime()>until_time end)
    assert(not plugin._discovery_menu,'late result reopened picker')

    -- Corrupt/oversized persisted rows fail closed. The test modifies only its
    -- isolated public cache, then restores the known synthetic hierarchy.
    local SQ3=require('lua-ljsqlite3/init')
    local function seed(payload,stamp)
        local db=SQ3.open(settings.data_dir..'/bookstore-public.db')
        local stmt=db:prepare('UPDATE category_catalog SET payload=?,updated_at=? WHERE id=1')
        stmt:bind(payload,stamp):step();stmt:close();db:close()
    end
    seed('broken',saved.loaded_at);assert(not plugin.category_catalog_store:read(),'corrupt persisted JSON accepted')
    seed(string.rep('文',Catalog.MAX_PAYLOAD),saved.loaded_at);assert(not plugin.category_catalog_store:read(),'oversized UTF-8 cache accepted')
    assert(plugin.category_catalog_store:write(saved))
    local write=plugin.category_catalog_store.write
    plugin.category_catalog_store.write=function() return false end
    assert(plugin:showDiscoveryCategories(true));pump(function() return not plugin.category_catalog_request end)
    assert(plugin._discovery_menu and plugin.category_catalog_store:read().loaded_at==saved.loaded_at,'cache failure discarded new menu or replaced old cache')
    close_notice();plugin.category_catalog_store.write=write
    client.request=native_request;plugin:closeWeReadUI()
    local report={result='PASS',synthetic_only=true,public_get_in_child=true,ui_heartbeat=true,sqlite_reopened=true,
        offline_catalog_read_in_child=true,offline_catalog_heartbeat=true,lazy_subcategories=true,
        offline_category_search_in_child=true,category_search_cancelled=true,all_category_matches_preserved=true,
        guest_offline_reopen=true,rank_and_subcategory_preserved=true,stale_menu_rejected=true,cached_age_label=true,
        replacement_menu_callbacks_current=true,
        clock_rollback_kept_cached_labels=true,
        rate_limit_not_retried=true,failed_refresh_kept_cache=true,cache_failure_kept_current_menu=true,
        dismiss_close_suspend_account_cancelled=true,late_results_discarded=true,corrupt_and_oversized_cache_rejected=true,
        credentials_attached=false,account_data_writes=0}
    local fd=assert(io.open(evidence..'/category-catalog.json','w'));fd:write(client:json_encode(report));fd:close()
    print('PASS: public category HTTP in child, native menu heartbeat, guest SQLite/offline reopen, stale callbacks, 429, cancellation, corruption and save failure')
end
