-- Actual native widgets, child HTTP and session-bound bookstore pagination.
return function(plugin,count,flush_tasks,home,pump_until)
    local UIManager=require("ui/uimanager")
    local Screen=require("device").screen
    local http,ltn12=require("socket.http"),require("ltn12")
    local client,settings=plugin.client,plugin.settings
    local saved_key=settings:get("api_key")
    local covers=plugin.fetchVisibleShelfCovers
    plugin.fetchVisibleShelfCovers=function() end
    settings:set("api_key","");settings:flush()
    local function mock(path,options)
        local bytes=options and client:json_encode(options)
        local body={}
        local _,code=http.request{url=settings.mock_endpoint..path,proxy=settings.mock_endpoint,
            method=bytes and "POST" or "GET",source=bytes and ltn12.source.string(bytes),sink=ltn12.sink.table(body),
            headers=bytes and {["content-type"]="application/json",["content-length"]=#bytes} or nil}
        assert(code==200)
        return client:json_decode(table.concat(body))
    end
    local function control(options) mock('/__control',options) end
    local function press(view,label)
        for _,button in ipairs(view._action_buttons) do
            if button.text==require("weread.lib.i18n").tr(label) then button.callback();return end
        end
        error("missing native bookstore button: "..label)
    end
    local function wait() flush_tasks();pump_until(function() return not plugin.discovery_loading end) end
    local function paint(name)
        UIManager:forceRePaint();Screen:shot(home.."/../evidence/"..name..".png")
    end
    local function focus_book(view)
        local chosen=assert(view._item_rows[2])
        for y,row in ipairs(view.layout) do for x,item in ipairs(row) do
            if item==chosen then view:moveFocusTo(x,y,require('ui/widget/focusmanager').FORCED_FOCUS) end
        end end
        assert(view:getFocusItem()==chosen)
        return chosen
    end
    local writes=count("/web/book/read")
    local gateway=count("/api/agent/gateway","/store/search")
    plugin:showBookstore()
    press(plugin.shelf_view,"Search WeRead");flush_tasks()
    local input=UIManager:getTopmostVisibleWidget()
    assert(input.setInputText,"native search input missing")
    input:setInputText("测试")
    control{match='/store/suggest',delay=0.6,times=0}
    input.buttons[2][1].callback()
    pump_until(function() return plugin.search_suggestions_worker and plugin.search_suggestions_worker.job end)
    plugin.busy_message:onTapClose()
    assert(not plugin.search_suggestions_job and not plugin.search_suggestions_worker.job,
        'cancelling suggestions retained its worker')
    input.buttons[2][1].callback()
    pump_until(function() return plugin.search_suggestions_worker.job~=nil end)
    input:setInputText('已更改')
    pump_until(function() return not plugin.search_suggestions_job end)
    assert(not plugin._discovery_menu and plugin.shelf_view._shelf_popup==input,
        'changed query opened stale suggestions')
    control{match='',delay=0,times=0}
    input:setInputText('测试')
    local before_suggest=count('/store/suggest')
    input.buttons[2][1].callback()
    pump_until(function() return plugin._discovery_menu~=nil or not plugin.search_suggestions_job end)
    local suggestions=assert(plugin._discovery_menu,'native suggestions menu missing')
    assert(#suggestions.item_table==4 and suggestions.item_table[3].text=='测试作者'
        and count('/store/suggest')==before_suggest+1,'native suggestion projection failed')
    suggestions:onMenuSelect(suggestions.item_table[2])
    input=assert(plugin.shelf_view._shelf_popup)
    assert(input:getInputText()=='测试','editing suggestions lost the query')
    input.buttons[2][1].callback()
    pump_until(function() return plugin._discovery_menu~=nil or not plugin.search_suggestions_job end)
    suggestions=assert(plugin._discovery_menu)
    suggestions:onMenuSelect(suggestions.item_table[3])
    wait()
    local state=assert(plugin.discovery_state)
    assert(state.kind=="search" and state.source_kind=="native" and #state.books==20 and state.has_more)
    assert(count("/api/agent/gateway","/store/search")==gateway,"keyless native search used gateway")
    assert(state.keyword=='测试作者','selected suggestion was not searched')
    do
        plugin.shelf_view.on_search()
        input=assert(plugin.shelf_view._shelf_popup)
        local query=input:getInputText()
        assert(query==state.keyword)
        control{match='/store/suggest',delay=0.8,times=0}
        local function active()
            for target in pairs(mock('/__state').active_requests) do
                if target:find('/store/suggest?',1,true) then return true end
            end
        end
        input.buttons[2][1].callback()
        pump_until(function() return plugin.search_suggestions_worker.job and active() end)
        local connected=plugin.isNetworkConnected
        plugin.isNetworkConnected=function() return false end
        plugin:onNetworkDisconnected()
        assert(not plugin.search_suggestions_job and not plugin.search_suggestions_worker.job
            and not plugin.busy_message and plugin.shelf_view._shelf_popup==input and input:getInputText()==query,
            'interrupting suggestions lost the search input')
        local before=count('/store/search')
        input.buttons[1][2].callback();wait()
        assert(plugin.discovery_state.cached and plugin.discovery_state.keyword==query
            and count('/store/search')==before,'retained query did not open the saved search')
        pump_until(function() return not active() end)
        assert(not plugin._discovery_menu,'late suggestions replaced saved results')
        plugin.isNetworkConnected=connected
        control{match='',delay=0,times=0}
        plugin.shelf_view.on_refresh();wait()
        state=assert(plugin.discovery_state)
        assert(not state.cached and state.keyword==query)
        print('PASS: disconnect stops native search suggestions and the retained input opens the saved search')
    end
    plugin.shelf_view.on_page_changed(2)
    local list=plugin.shelf_view
    local chosen=focus_book(list)
    assert(list.page==2)
    chosen.callback()
    pump_until(function() return plugin._book_detail_view and not plugin.book_metadata_context end)
    assert(plugin._book_detail_view._excerpt_book.book_id==chosen.book.bookId)
    plugin._book_detail_view:onClose()
    local returned=plugin.shelf_view
    assert(returned~=list and returned.page==2 and plugin.discovery_state==state
        and returned:getFocusItem().book==chosen.book,'bookstore return lost the selected cover or result page')
    list.on_select(chosen.book)
    assert(not plugin._book_detail_view and not plugin.book_metadata_context,'closed result page could still open details')
    plugin.shelf_view.on_search();input=assert(plugin.shelf_view._shelf_popup)
    assert(input:getInputText()=='测试作者','search result did not restore its query')
    input.buttons[2][1].callback()
    pump_until(function() return plugin._discovery_menu~=nil or not plugin.search_suggestions_job end)
    suggestions=assert(plugin._discovery_menu);suggestions:onMenuSelect(suggestions.item_table[1]);wait()
    assert(plugin.discovery_state.keyword=='测试作者','searching entered text changed the query')
    paint("native-store-search")
    press(plugin.shelf_view,"Next batch");wait()
    assert(#plugin.discovery_state.books==6 and plugin.discovery_state.cursor==20 and not plugin.discovery_state.has_more)
    paint("native-store-search-last")
    press(plugin.shelf_view,"Previous batch");wait()
    assert(plugin.discovery_state.cursor==0 and #plugin.discovery_state.history==0)
    local seed=plugin.discovery_state.books[1]
    plugin:showBookMenu(seed);press(plugin._book_detail_view,"Similar books");wait()
    state=plugin.discovery_state
    assert(state.source_kind=="native" and state.kind=="similar" and #state.books==20 and state.session_id~="")
    local session=state.session_id
    paint("native-store-similar")
    press(plugin.shelf_view,"Next batch");wait()
    assert(#plugin.discovery_state.books==5 and plugin.discovery_state.session_id==session)
    press(plugin.shelf_view,"Previous batch");wait()
    assert(plugin.discovery_state.session_id==session and #plugin.discovery_state.history==0)
    press(plugin.shelf_view,"For you");wait()
    assert(plugin.discovery_state.kind=="recommend" and plugin.discovery_state.source_kind=="native" and #plugin.discovery_state.books==20)
    paint("native-store-recommend")
    press(plugin.shelf_view,"Next batch");wait()
    assert(#plugin.discovery_state.books==6 and not plugin.discovery_state.has_more)
    local later_view,later_state=plugin.shelf_view,plugin.discovery_state
    local later_focus,later_page=focus_book(later_view),later_view.page
    control{match='/book/recommend',delay=0,times=1,status=503}
    local before_failed_refresh=count('/book/recommend')
    later_view.on_refresh();wait()
    assert(count('/book/recommend')==before_failed_refresh+1 and plugin.shelf_view==later_view
        and plugin.discovery_state==later_state and later_view.page==later_page
        and later_view:getFocusItem()==later_focus,'failed store refresh discarded the active batch or its focus')
    UIManager:close(UIManager:getTopmostVisibleWidget())
    control{match='',delay=0,times=0}
    later_view.on_refresh();wait()
    assert(plugin.discovery_state~=later_state and plugin.discovery_state.cursor==0,'successful retry did not start a new first batch')
    local native_recommend=plugin.discovery_state
    press(plugin.shelf_view,'Next batch');wait()

    -- The parent event loop remains responsive while the real HTTP child waits.
    control{match="/book/recommend",delay=0.6,times=0}
    local heartbeat=false
    plugin:loadDiscoveryBatch("recommend",nil,0)
    UIManager:scheduleIn(0.1,function() heartbeat=true end)
    pump_until(function() return heartbeat end)
    assert(plugin.discovery_loading and plugin.discovery_worker.job,"bookstore HTTP blocked UI heartbeat")
    local saved=plugin.discovery_state
    plugin:closeWeReadUI()
    assert(not plugin.discovery_loading and not plugin.discovery_worker.job,"closing UI did not cancel bookstore child")
    flush_tasks()
    assert(plugin.discovery_state==saved and not plugin.shelf_view,"cancelled child reopened bookstore")
    control{match="",delay=0,times=0}
    plugin:showBookstore()

    -- Closing a seed's details also kills an already running similar request.
    control{match="/book/detailinfo",delay=0.6,times=0}
    plugin:showBookMenu(seed)
    local detail=plugin._book_detail_view
    press(detail,"Similar books")
    pump_until(function() return plugin.discovery_worker.job~=nil end)
    detail:onClose()
    assert(not plugin.discovery_loading and not plugin.discovery_worker.job and not plugin._book_detail_view
        and not plugin.busy_message,"closing seed details retained similar child, view or busy dialog")
    UIManager:forceRePaint()
    assert(UIManager:getTopmostVisibleWidget()~=detail,"closed details stayed on the widget stack")
    flush_tasks()
    assert(plugin.discovery_state==saved,"closed seed applied similar result")
    control{match="",delay=0,times=0}

    -- First-page fallback binds later pages to Skill. A 429 can use the saved query.
    settings:set("api_key",saved_key);settings:flush()
    control{match="/store/search",delay=0,times=1,status=503}
    plugin:loadDiscoveryBatch("search","测试作者",0);wait()
    assert(plugin.discovery_state.source_kind=="gateway" and #plugin.discovery_state.books==20)
    press(plugin.shelf_view,"Next batch");wait()
    assert(plugin.discovery_state.source_kind=="gateway" and #plugin.discovery_state.books==6)
    local gateway_before=count("/api/agent/gateway","/book/recommend")
    control{match="/book/recommend",delay=0,times=1,status=429}
    plugin:loadDiscoveryBatch("recommend",nil,0);wait()
    local cached_recommend=plugin.discovery_state
    assert(cached_recommend.kind=='recommend' and cached_recommend.cached and cached_recommend.source_kind=='native'
        and cached_recommend._cache_view.generation==native_recommend._cache_generation
        and count("/api/agent/gateway","/book/recommend")==gateway_before,
        'rate failure did not restore the saved recommendations or issued another online request')
    local notice=UIManager:getTopmostVisibleWidget()
    if notice and notice~=plugin.shelf_view then UIManager:close(notice) end
    control{match="",delay=0,times=0}
    control{empty_native_recommend=true}
    local native_before=count('/book/recommend')
    press(plugin.shelf_view,'For you');wait()
    assert(plugin.discovery_state.kind=='recommend' and plugin.discovery_state.source_kind=='gateway'
        and #plugin.discovery_state.books==20 and count('/book/recommend')==native_before+1
        and count('/api/agent/gateway','/book/recommend')==gateway_before+1,'empty native first page did not show Skill recommendations')
    press(plugin.shelf_view,'Next batch');wait()
    assert(plugin.discovery_state.source_kind=='gateway' and #plugin.discovery_state.books==6
        and count('/book/recommend')==native_before+1 and count('/api/agent/gateway','/book/recommend')==gateway_before+2,
        'recommendation continuation mixed sources')
    control{empty_native_recommend=false}
    plugin:loadDiscoveryBatch('search','测试作者',0,false,false,{public_search=true});wait()
    assert(plugin.discovery_state.source_kind=='public' and #plugin.discovery_state.books==20)
    press(plugin.shelf_view,'Next batch');wait()
    assert(plugin.discovery_state.source_kind=='public' and plugin.discovery_state.cursor==20 and #plugin.discovery_state.books==6)
    plugin:closeWeReadUI()
    local online,connected=plugin.isNetworkOnline,plugin.isNetworkConnected
    plugin.isNetworkOnline,plugin.isNetworkConnected=function() return false end,function() return false end
    -- A cancelled online request may still finish in the mock server during
    -- the offline phase. Observe attempts by the offline client itself,
    -- including inside any subprocess mistakenly started by this phase.
    local prior_request=client.request
    local offline_attempt=home..'/../evidence/discovery-offline-network-attempt'
    client.request=function()
        assert(io.open(offline_attempt,'wb')):close()
        error('offline discovery attempted HTTP',0)
    end
    plugin.discovery_state=nil;plugin:showBookstore();wait()
    assert(plugin.discovery_state.cached and plugin.discovery_state.kind=='search' and plugin.discovery_state.source_kind=='public'
        and plugin.discovery_state.cursor==20)
    local offline_view,offline_state=plugin.shelf_view,plugin.discovery_state
    local offline_focus,offline_page=focus_book(offline_view),offline_view.page
    offline_view.on_refresh();wait()
    assert(plugin.shelf_view==offline_view and plugin.discovery_state==offline_state and offline_view.page==offline_page
        and offline_view:getFocusItem()==offline_focus and not plugin.discovery_worker.job,
        'offline store refresh discarded the active batch or its focus')
    notice=UIManager:getTopmostVisibleWidget()
    if notice and notice~=offline_view then UIManager:close(notice) end
    press(plugin.shelf_view,'Previous batch');wait()
    assert(plugin.discovery_state.cursor==0 and plugin.discovery_state.cached and plugin.discovery_state.source_kind=='public')
    plugin:loadDiscoveryBatch('search','测试作者',0);wait()
    assert(plugin.discovery_state.cached and plugin.discovery_state.source_kind=='gateway' and plugin.discovery_state.cursor==0)
    press(plugin.shelf_view,'Next batch');wait()
    assert(plugin.discovery_state.cached and plugin.discovery_state.source_kind=='gateway' and plugin.discovery_state.cursor==20
        and #plugin.discovery_state.books==6,'public result replaced the same-keyword ordinary batch')
    plugin:loadDiscoveryBatch('recommend',nil,0);wait()
    assert(plugin.discovery_state.cached and plugin.discovery_state.source_kind=='gateway' and #plugin.discovery_state.books==20,
        'Skill fallback recommendations did not reopen offline')
    press(plugin.shelf_view,'Next batch');wait()
    assert(plugin.discovery_state.cached and #plugin.discovery_state.books==6 and plugin.discovery_state.cursor==20,
        'Skill fallback recommendations lost their saved second batch')
    paint('native-store-offline-search')
    plugin:showBookMenu(seed);local offline_detail=assert(plugin._book_detail_view)
    press(offline_detail,'Similar books');wait()
    assert(plugin.discovery_state.cached and plugin.discovery_state.kind=='similar' and not plugin._book_detail_view)
    assert(UIManager:getTopmostVisibleWidget()~=offline_detail)
    paint('native-store-offline-similar')
    local attempt=io.open(offline_attempt,'rb')
    if attempt then attempt:close() end
    assert(not attempt,'offline batch attempted HTTP')
    client.request=prior_request
    plugin:closeWeReadUI();plugin.isNetworkOnline,plugin.isNetworkConnected=online,connected
    plugin.discovery_state=nil
    plugin.fetchVisibleShelfCovers=covers
    assert(count("/web/book/read")==writes,"bookstore wrote reading state")
    print("PASS: keyless native bookstore search/input 20+6 -> similar 20+5/session/back -> recommendations 20+6 -> heartbeat/cancel -> safe first-page fallback/bound continuation/429 cache; native widgets only")
end
