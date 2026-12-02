-- Persist real plan revisions while controlling where the transfer stops.
return function(host,pump,open_queue)
    local UI=require('ui/uimanager')
    local Popup=require('weread.ui.shelf_popup')
    local Downloads=require('weread.ui.download_library')
    local Plans=require('weread.lib.native_direct_batch_plan')
    local Recovery=require('weread.ui.download_recovery')
    local Reading=require('weread.ui.checkpoint_reading')
    local Renewal=require('weread.ui.web_renewal')
    local tr=require('weread.lib.plugin_util').tr
    local scope=assert(host.settings:get_auth_scope())
    local db=host.library_db
    local id,version='986100',7
    local full={{chapterUid='1',chapterIdx=1,title='One'},{chapterUid='2',chapterIdx=2,title='Two'}}
    local function current() return host.settings:auth_scope_matches(scope) end
    assert(db:putChapters(id,full))
    local connected,load,start=host.isNetworkConnected,host.loadChapters,host.downloader.start
    local list,read_saved,build,bytes=Plans.list,Reading.list,Recovery.offlineBuildTargets,Recovery.workspace_bytes
    local renew,cancel_renewal=Renewal.run,Renewal.cancel
    local info=host.showInfo
    local transfer,notice,latest,request,online,size
    host.showInfo=function(_,message) notice=message end
    host.isNetworkConnected=function() return online end
    host.loadChapters=function(_,book,callback,force)
        assert(book.bookId==id and force and online)
        callback(full,version)
    end
    host.downloader.start=function(_,_,_,_,options)
        assert(options.on_start())
        transfer=options
        return true
    end
    Recovery.workspace_bytes=function(_,entry)
        return entry.record.book_id==id and size or 0
    end
    Reading.list=function(_,entry,live)
        local target=assert(Recovery.cachedTargets(host,entry,live))
        assert(target.plan.revision==latest.revision)
        return {rows={{text=target.chapters[1].title,uid=target.chapters[1].chapterUid,index=1}}}
    end
    Recovery.offlineBuildTargets=function(_,entry,live)
        local target=assert(Recovery.cachedTargets(host,entry,live))
        assert(target.plan.revision==latest.revision)
        return target
    end
    Renewal.run=function() request={};return true,request end
    Renewal.cancel=function(_,active) if active==request then request=nil end end

    for _,fixture in ipairs({{'standard','network_unavailable'}, {'selected','web_expired'}, {'standard','cancelled'}}) do
        local kind,reason=fixture[1],fixture[2]
        local store=Plans:new(db,scope,kind)
        local identity=Plans.standard_catalog(id,version,kind=='selected' and {full[2]} or full)
        local slot=reason=='cancelled' and store:catalogSlot(identity) or nil
        local previous=assert(store:begin(identity,nil,nil,current,slot))
        online,transfer,notice,size=true,nil,nil,1024
        Plans.list=function(instance)
            if instance.kind~=kind then return {} end
            local records={}
            for index=1,29 do
                records[index]={book_id=tostring(989000+index),count=2,first=1,last=2,revision=string.rep('a',32)}
            end
            records[30]=assert(instance:read(id,current,slot))
            return records
        end
        Downloads.show(host)
        pump(function() return not host._download_library_job end)
        local view=assert(host.shelf_view)
        local menu=open_queue(view,30)
        menu:onLeftButtonTap()
        local search=assert(menu._shelf_popup)
        search:setInputText('98')
        search.buttons[1][2].callback()
        pump(function() return menu.title:find('98',1,true) and not host._download_library_job end)
        local target=menu.item_table[30]
        menu:onGotoPage(menu.page_num)
        pump(function() return not host._download_library_job end)
        local title,page,items=menu.title,menu.page,menu.item_table
        local mode=require('ui/widget/focusmanager').FORCED_FOCUS
        for y,row in ipairs(menu.layout) do if row[1].entry==target then menu:moveFocusTo(1,y,mode);break end end
        assert(page>1 and menu:getFocusItem().entry==target)
        local function action(label)
            menu:onMenuSelect(target)
            local dialog=assert(menu._shelf_popup)
            for _,row in ipairs(dialog.buttons) do
                if row[1].text==tr(label) then row[1].callback();return dialog end
            end
            error('missing resumed task action '..label)
        end
        action('Continue download')
        pump(function() return UI:getTopmostVisibleWidget().ok_text==tr('Download') end)
        local dialog=UI:getTopmostVisibleWidget()
        dialog.ok_callback();UI:close(dialog)
        assert(transfer)
        latest=assert(store:read(id,current,slot))
        assert((latest.revision==previous.revision)==(slot~=nil))
        size=4096
        online=reason~='network_unavailable'
        transfer.on_complete(false,reason)
        if reason=='web_expired' then
            pump(function() return request~=nil end)
            assert(host.busy_message):onTapClose()
            assert(not request and not host._full_download_recovery)
        end
        pump(function() return not host._download_library_job end)
        assert(view._shelf_popup==menu and menu.title==title and menu.page==page and menu.item_table==items
            and menu:getFocusItem().entry==target and not notice)
        if slot then
            pump(function() return target.mandatory==require('util').getFriendlySize(size) and not host._download_library_job end)
        end

        online=false
        local actions=action('Read saved chapters')
        pump(function() return notice or not host._download_library_job and menu._shelf_popup and menu._shelf_popup~=actions end)
        assert(not notice,tostring(notice))
        assert(menu._shelf_popup.item_table[1].uid==identity.chapters[1].chapterUid)
        Popup.close(menu)
        action('Build EPUB offline')
        pump(function() return UI:getTopmostVisibleWidget().ok_text==tr('Build EPUB') or notice end)
        assert(not notice)
        UI:close(UI:getTopmostVisibleWidget())
        online=true
        action('Continue download')
        pump(function() return UI:getTopmostVisibleWidget().ok_text==tr('Download') or notice end)
        assert(not notice)
        UI:close(UI:getTopmostVisibleWidget())
        host:closeWeReadUI()
        assert(store:remove(id,latest,current))
    end

    host.isNetworkConnected,host.loadChapters,host.downloader.start=connected,load,start
    host.showInfo=info
    Plans.list,Reading.list,Recovery.offlineBuildTargets,Recovery.workspace_bytes=list,read_saved,build,bytes
    Renewal.run,Renewal.cancel=renew,cancel_renewal
    print('PASS: resumed standard downloads retained queue focus, current plan, and offline actions after interruption')
end
