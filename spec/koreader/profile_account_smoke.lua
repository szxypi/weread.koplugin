-- Native profile, worker, local HTTP, SQLite and an independent child read.
return function(host,request_count,flush)
    local socket=require('socket');local UI=require('ui/uimanager')
    local original_online,original_link=host.isNetworkOnline,host.isNetworkConnected
    local saved=host.library_db:getProfileState('account_name')
    local saved_statistics=host.library_db:getProfileState('statistics')
    local before=request_count('/api/userInfo')
    local function pump(predicate)
        local deadline=socket.gettime()+25
        while not predicate() do assert(socket.gettime()<deadline,'profile name timeout');flush();socket.sleep(.02) end
    end
    host.isNetworkOnline=function() error('profile nickname checked Internet on the UI thread') end
    host.isNetworkConnected=function() return true end
    host:showProfile();host:cancelProfileRefresh();flush()
    local view=assert(host._profile_view)
    view._profile_buttons[3].callback()
    pump(function() return request_count('/api/userInfo')>before and not host.profile_name_request and not host.profile_request end)
    assert(request_count('/api/userInfo')==before+1,'nickname was requested more than once')
    assert(host._profile_view.data.account_name=='Synthetic Web reader','refreshed name was not displayed')
    assert(host._profile_view.data.has_data and host.library_db:getProfileState('statistics'),
        'concurrent statistics refresh did not complete')
    local stored=assert(host.library_db:getProfileState('account_name'))
    assert(stored.name=='Synthetic Web reader' and stored.epoch==host.settings:get_auth_scope().epoch)
    local worker=require('weread.lib.memory_worker'):new{scheduler=UI,codec=host.client}
    local done,result
    assert(worker:start(function()
        return require('weread.lib.library_db'):new(host.settings):getProfileState('account_name')
    end,function(value) result=value;done=true end))
    pump(function() return done end)
    assert(result and result.name==stored.name and result.epoch==stored.epoch,'independent database read differed')
    host:cancelProfileRefresh();host.isNetworkConnected=function() return false end
    host:showProfile();flush()
    assert(host._profile_view.data.account_name=='Synthetic Web reader','offline profile did not retain nickname')
    assert(request_count('/api/userInfo')==before+1,'offline profile contacted server')
    do
        local tr=require('weread.lib.i18n').tr
        local Store=require('weread.lib.offline_time_store')
        local root=host.settings.data_dir..'/profile-ledger-fixture'
        assert(require('libs/libkoreader-lfs').mkdir(root))
        local prior_store=host.offline_time.store
        local ledger=Store:new(root)
        local account=assert(host.library_db:accountKey())
        local start=os.time()-3600
        local window=assert(ledger:begin(account,{book_id='900001',stats_book=1,start_time=start,
            time_zone='+08:00',book_version=0,file_id='',version_source='unavailable'}))
        assert(ledger:collect(account,window,{{page='1',start_time=start,duration=16}},start+16,true))
        host.offline_time.store=ledger
        local requests_before=request_count()
        local profile=host._profile_view
        local button
        for _,candidate in ipairs(profile._profile_buttons) do
            if candidate.text==tr('Local reading time') then button=candidate;break end
        end
        assert(button,'My WeRead cannot open local reading time')
        local open_ledger=button.callback
        open_ledger()
        pump(function() return host._offline_time_menu~=nil end)
        assert(host._profile_view==profile,'local time replaced My WeRead')
        local menu=host._offline_time_menu
        local pending,refresh
        for _,item in ipairs(menu.item_table) do
            if item.text==tr('Pending local records') then pending=item end
            if item.text==tr('Refresh local records') then refresh=item end
        end
        assert(pending and pending.mandatory:find('16',1,true),'local time did not show the saved reading session')
        assert(refresh).callback()
        pump(function() return host._offline_time_menu and host._offline_time_menu~=menu end)
        assert(host._profile_view==profile,'refreshing local time closed My WeRead')
        menu=host._offline_time_menu
        menu:onClose();flush()
        assert(host._profile_view==profile and not host._offline_time_review and not host._offline_time_menu,
            'closing local time did not return to the same profile')
        open_ledger()
        pump(function() return host._offline_time_menu~=nil end)
        host:showProfile();flush()
        assert(not host._offline_time_review and not host._offline_time_menu and host._profile_view~=profile,
            'a replacement profile retained the old local time view')
        open_ledger();flush()
        assert(not host._offline_time_review and not host._offline_time_menu,'a retired profile opened local time')
        assert(ledger:summary(account).pending==16 and request_count()==requests_before,
            'viewing local time changed the ledger or contacted the server')
        host.offline_time.store=prior_store
        print('PASS: My WeRead -> saved local reading time -> same profile, with no network requests')
    end
    host:closeWeReadUI();host.isNetworkOnline,host.isNetworkConnected=original_online,original_link
    if saved then assert(host.library_db:putProfileState('account_name',saved))
    else assert(host.library_db:deleteProfileStateIf('account_name',stored)) end
    local statistics=host.library_db:getProfileState('statistics')
    if saved_statistics then assert(host.library_db:putProfileState('statistics',saved_statistics))
    elseif statistics then assert(host.library_db:deleteProfileStateIf('statistics',statistics)) end
    print('PASS: profile nickname -> native refresh, owner-bound HTTP worker, SQLite child read and offline reopen')
end
