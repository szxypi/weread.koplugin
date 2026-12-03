-- Inspect and resume a native download through packaged book detail and Downloads.
return function(home,scope,fixture,pump,input)
    local UI=require('ui/uimanager')
    local Common=require('weread.ui.common')
    local Plan=require('weread.lib.native_direct_batch_plan')
    local Reading=require('weread.ui.native_direct_reading')
    local Util=require('weread.lib.plugin_util')
    local T,tr=Util.T,Util.tr
    local mode=input.mode
    local online=mode=='queue_seed' or mode=='queue_drop' or mode=='queue_drop_unpersisted'
        or mode=='queue_stale' or mode=='queue_resume'
    if not online then assert(dofile(arg[1]..'/spec/koreader/offline_network_guard.lua')()) end
    Common.isNetworkConnected=function() return online end
    Common.isNetworkOnline=Common.isNetworkConnected
    Common.isNetworkLinkAvailable=Common.isNetworkConnected
    G_reader_settings:saveSetting('extra_plugin_paths',{home..'/plugins'})
    local Loader=require('pluginloader')
    Loader.enabled_plugins,Loader.disabled_plugins,Loader.loaded_plugins={},{},{}
    for _,entry in ipairs(Loader:_discover()) do if entry.name=='weread' then Loader:_load{entry} end end
    local FM=require('apps/filemanager/filemanager');FM:showFiles(home)
    local host=assert(FM.instance.weread)
    host.settings.data_dir=home
    host.settings.store:saveSetting('account',{user_vid=scope.vid})
    host.settings.get_auth_scope=fixture.get_auth_scope
    host.settings.auth_scope_matches=fixture.auth_scope_matches
    host.settings.mock_endpoint=input.mock_endpoint
    host.client=require('weread.lib.client'):new(host.settings)
    if not online then host.client.request=function() error('offline queue made an HTTP request') end end
    local store=Plan:new(host.library_db,scope)
    local message
    host.showInfo=function(_,notice) message=notice end
    host.showTransientInfo=host.showInfo
    local function pending() return store:read('42',function() return true end) end
    local function state() return host._native_direct_reading end
    local function confirmation()
        pump(function() return message or state() and state().confirm end)
        return assert(state() and state().confirm,message)
    end
    local function open_picker()
        message=nil
        host:closeWeReadUI()
        host:showBookMenu{book_id='42',title='Synthetic queue',author='Fixture'}
        local detail=assert(host._book_detail_view)
        for _,button in ipairs(detail._footer_actions) do
            if button.text==tr('⇩ E-Ink download') then
                UI:forceRePaint()
                button:onTapFooterAction()
                return
            end
        end
        error('missing the native download footer')
    end
    local function range(first,last)
        open_picker()
        local dialog=confirmation()
        assert(dialog.choice1_text==tr('Select range'))
        dialog.choice1_callback();UI:close(dialog)
        local function select(number)
            local menu=assert(state().menu)
            menu:onGotoPage(menu:getPageNumber(number));UI:forceRePaint()
            menu:onMenuSelect(menu.item_table[number])
        end
        select(first);select(last)
        return confirmation()
    end
    local saved=tr('Download task saved. Continue it from Unfinished downloads when connected.')
    local changed=tr('The saved E-Ink download catalog changed. Reopen the chapter list.')
    local function same()
        local record=assert(pending(),'the range was not saved')
        assert(record.first==1 and record.last==2 and record.count==3 and record.downloadable=='11')
        return record
    end
    if mode=='queue_empty' then
        open_picker()
        pump(function() return message end)
        assert(message==tr('Connect to load the E-Ink download catalog for this book.') and not pending(),message)
    elseif mode=='queue_seed' then
        open_picker()
        local dialog=confirmation()
        dialog.cancel_callback();UI:close(dialog)
        assert(not pending())
    elseif mode=='queue_cached' or mode=='queue_drop' or mode=='queue_drop_unpersisted' then
        if mode=='queue_drop_unpersisted' then
            require('weread.lib.native_direct_catalog_store').save_download_catalog=function() return nil end
        end
        local dialog=range(1,2)
        if online then
            assert(dialog.ok_text==tr('Download'))
            online=false
            host.client.request=function() error('the disconnected range made an HTTP request') end
            Reading.network_disconnected(host)
            dialog.ok_callback();UI:close(dialog)
            dialog=confirmation()
        else
            assert(dialog.ok_text==tr('Save download task'))
            dialog.cancel_callback();UI:close(dialog)
            assert(not pending())
            dialog=range(1,2)
            local db=assert(host.library_db:open())
            local stmt=db:prepare("SELECT payload_sha256 FROM native_direct_download_catalog WHERE book_id='42'")
            local digest=stmt:step()[1];stmt:close()
            db:exec("UPDATE native_direct_download_catalog SET payload_sha256='invalid' WHERE book_id='42'")
            dialog.ok_callback();UI:close(dialog)
            pump(function() return message end)
            assert(message==changed and not pending(),message)
            stmt=db:prepare("UPDATE native_direct_download_catalog SET payload_sha256=? WHERE book_id='42'")
            stmt:bind(digest):step();stmt:close();db:close()
            dialog=range(1,2)
            dialog.ok_callback();UI:close(dialog)
            host:closeWeReadUI()
            assert(not pending(),'closing the catalog saved its pending choice')
            dialog=range(1,2)
        end
        assert(dialog.ok_text==tr('Save download task'))
        dialog.ok_callback();UI:close(dialog)
        pump(function() return message end)
        assert(message==saved and not state(),message)
        local record=same()
        if mode=='queue_drop_unpersisted' then return end
        dialog=range(2,3)
        dialog.ok_callback();UI:close(dialog)
        pump(function() return message end)
        assert(message==tr('Another E-Ink download task exists. It was kept in Unfinished downloads.')
            and same().revision==record.revision,message)
    else
        local record=same()
        require('weread.ui.download_library').show(host)
        pump(function() return host.shelf_view and host.shelf_view._discovery_tab=='downloads' end)
        local view=host.shelf_view
        local label=T(tr('Unfinished downloads · %1'),1)
        local action
        for _,button in ipairs(view._action_buttons) do if button.text==label then action=button end end
        UI:forceRePaint();assert(action):onTapSelectButton()
        pump(function() return view._shelf_popup end)
        local tasks=view._shelf_popup
        assert(#tasks.item_table==1)
        tasks:onMenuSelect(tasks.item_table[1])
        local actions=assert(tasks._shelf_popup)
        local resume
        for _,row in ipairs(actions.buttons) do if row[1].text==tr('Continue download') then resume=row[1] end end
        assert(resume)
        if mode=='queue_reopen' then
            assert(record.revision==same().revision and not state())
            return
        end
        resume.callback()
        if mode=='queue_stale' then
            pump(function() return message end)
            assert(message==tr('The chapter list changed. Please open it again.')
                and record.revision==same().revision,message)
            return
        end
        local dialog=confirmation()
        assert(dialog.choice1_text==tr('Continue download'))
        dialog.choice1_callback();UI:close(dialog)
        pump(function() return message and not state() end)
        assert(message:find('2 downloaded',1,true) and not pending(),message)
    end
end
