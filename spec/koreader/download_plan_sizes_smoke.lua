-- Drive the installed plugin's real queue, worker and native menu with slow synthetic sizes.
return function(host,evidence)
    local UI=require('ui/uimanager')
    local socket,ffi=require('socket'),require('ffi')
    local Util=require('weread.lib.plugin_util')
    local Popup=require('weread.ui.shelf_popup')
    local Downloads=require('weread.ui.download_library')
    local Plans=require('weread.lib.native_direct_batch_plan')
    local Recovery=require('weread.ui.download_recovery')
    local Reading=require('weread.ui.checkpoint_reading')
    local parent=tonumber(ffi.C.getpid())
    local tr=Util.tr
    local function pump(predicate)
        local deadline=socket.gettime()+15
        while not predicate() do
            assert(socket.gettime()<deadline,'download task menu deadline')
            UI:shiftScheduledTasksBy(-1e9);UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
        end
    end
    local count,base=64,986000
    local records={}
    for index=1,count do
        records[index]={book_id=tostring(base+index),count=3,first=1,last=3,slot=string.rep('a',64),revision=string.rep('b',32)}
    end
    local scans=evidence..'/download-plan-size-scans'
    local function read_scans()
        local rows={}
        local handle=io.open(scans,'rb')
        if handle then
            for row in handle:lines() do rows[#rows+1]=assert(tonumber(row)) end
            handle:close()
        end
        return rows
    end
    local connected,request=host.isNetworkConnected,host.client.request
    local list,bytes,has_text,read_saved=Plans.list,Recovery.workspace_bytes,Reading.has_saved_text,Reading.list
    host.isNetworkConnected=function() return false end
    host.client.request=function() error('offline task menu contacted WeRead') end
    Plans.list=function(store) return store.kind=='standard' and records or {} end
    Reading.has_saved_text=function() return false end
    Recovery.workspace_bytes=function(_,entry,current)
        assert(tonumber(ffi.C.getpid())~=parent and current())
        local index=tonumber(entry.record.book_id)-base
        local log=assert(io.open(scans,'ab'));assert(log:write(index,'\n'));assert(log:close())
        if index==1 then while true do socket.sleep(.1) end end
        return index*1024
    end
    Reading.list=function(_,entry,current)
        assert(tonumber(ffi.C.getpid())~=parent and current() and entry.record.book_id==records[1].book_id)
        return {rows={{text='Saved chapter',uid='1',index=1}}}
    end
    local original_info,message=host.showInfo
    host.showInfo=function(_,text) message=text end
    Downloads.show(host)
    assert(host._download_library_job,'could not start queue inventory')
    pump(function() return not host._download_library_job end)
    assert(not message,message)
    host.showInfo=original_info
    local view=host.shelf_view
    assert(view and view._discovery_tab=='downloads','queue inventory did not publish a view')
    local label=Util.T(tr('Unfinished downloads · %1'),count)
    local queue
    for _,button in ipairs(view._action_buttons) do if button.text==label then queue=button;break end end
    UI:forceRePaint();assert(queue):onTapSelectButton()
    pump(function() return view._shelf_popup~=nil or #read_scans()>0 end)
    local menu=assert(view._shelf_popup,'queue waited for size measurement')
    assert(menu.title==tr('Unfinished downloads') and #menu.item_table==count and menu.page_num>2)
    assert(menu.item_table[1].text:find(Util.T(tr('Book ID: %1'),records[1].book_id),1,true),
        'the queue lost a task without cached book metadata')
    local slow=assert(host._download_library_job)
    local heartbeat=false;UI:nextTick(function() heartbeat=true end)
    pump(function() return heartbeat and #read_scans()==1 end)
    assert(not host.busy_message and not menu.item_table[1].mandatory and read_scans()[1]==1)

    menu:onGotoPage(2)
    assert(not slow.worker.job and host._download_library_job~=slow)
    local visible={}
    for _,widget in ipairs(menu.item_group) do visible[#visible+1]=widget.entry.index end
    local focused=menu.item_group[2]
    local mode=require('ui/widget/focusmanager').FORCED_FOCUS
    for y,row in ipairs(menu.layout) do if row[1]==focused then menu:moveFocusTo(1,y,mode);break end end
    pump(function() return not host._download_library_job end)
    local measured=read_scans()
    assert(#measured==1+#visible and menu:getFocusItem().entry==focused.entry,'page sizing lost the focused task')
    for offset,index in ipairs(visible) do
        assert(measured[offset+1]==index and menu.item_table[index].mandatory==require('util').getFriendlySize(index*1024))
    end
    assert(not menu.item_table[visible[#visible]+1].mandatory,'the next page was scanned')

    local function action(index,title)
        menu:onMenuSelect(menu.item_table[index])
        local dialog=assert(menu._shelf_popup)
        for _,row in ipairs(dialog.buttons) do
            if row[1].text==tr(title) then row[1].callback();return dialog end
        end
        error('missing task action '..title,0)
    end
    menu:onGotoPage(1)
    pump(function() return #read_scans()==#measured+1 end)
    local first_scan=assert(host._download_library_job)
    local actions=action(2,'Delete unfinished download')
    pump(function() return menu._shelf_popup and menu._shelf_popup~=actions end)
    local estimate=require('util').getFriendlySize(2048)
    local confirm=menu._shelf_popup
    assert(confirm.ok_text==tr('Delete unfinished download') and confirm.text:find(estimate,1,true))
    assert(not first_scan.worker.job and menu.item_table[2].mandatory==estimate)
    local isolated=read_scans()
    assert(#isolated==#measured+2 and isolated[#isolated]==2,'deletion did not size only its selected task')
    Popup.close(menu)

    menu:onGotoPage(1)
    pump(function() return #read_scans()==#isolated+1 end)
    local pending=assert(host._download_library_job)
    actions=action(1,'Read saved chapters')
    pump(function() return menu._shelf_popup and menu._shelf_popup~=actions end)
    assert(not pending.worker.job and menu._shelf_popup.item_table[1].uid=='1')
    Popup.close(menu);menu:onGotoPage(2)
    assert(not host._download_library_job and #read_scans()==#isolated+1,'revisiting the same page repeated the measurement')
    menu:onGotoPage(1)
    local closing=assert(host._download_library_job)
    Popup.close(view)
    assert(not closing.worker.job and not host._download_library_job)

    host:closeWeReadUI()
    host.isNetworkConnected,host.client.request=connected,request
    Plans.list,Recovery.workspace_bytes,Reading.has_saved_text,Reading.list=list,bytes,has_text,read_saved
    assert(os.remove(scans))
    print(('PASS: offline task list opened during slow sizing; measured %d of %d tasks on page two and kept focus'):format(#visible,count))
end
