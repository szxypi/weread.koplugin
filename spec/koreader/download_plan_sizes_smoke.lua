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
    local function open_queue(owner,total,saved_only)
        local label=Util.T(tr(saved_only and 'Saved partial downloads · %1' or 'Unfinished downloads · %1'),total)
        local queue
        for _,button in ipairs(owner._action_buttons) do if button.text==label then queue=button;break end end
        UI:forceRePaint();assert(queue):onTapSelectButton()
        pump(function() return owner._shelf_popup~=nil end)
        return owner._shelf_popup
    end
    local menu=assert(open_queue(view,count),'queue waited for size measurement')
    assert(menu.title==tr('Unfinished downloads') and #menu.item_table==count and menu.page_num>2)
    assert(menu.item_table[1].text:find(Util.T(tr('Book ID: %1'),records[1].book_id),1,true),
        'the queue lost a task without cached book metadata')
    local slow=assert(host._download_library_job)
    local heartbeat=false;UI:nextTick(function() heartbeat=true end)
    pump(function() return heartbeat and #read_scans()==1 end)
    assert(not host.busy_message and not menu.item_table[1].mandatory and read_scans()[1]==1)

    local previous_task=menu.item_table[1]
    menu:onGotoPage(2)
    menu:onMenuSelect(previous_task)
    assert(not menu._shelf_popup,'a task from the previous page opened its actions')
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
    menu:onGotoPage(2)
    assert(not menu._shelf_popup,'a previous-page deletion confirmation stayed open')
    menu:onGotoPage(1)
    local size_job=host._download_library_job
    confirm.ok_callback()
    assert(not menu._shelf_popup and host._download_library_job==size_job,
        'returning to a page revived its former deletion confirmation')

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

    local total,target=count+72,count+4
    for index=count+1,total+2 do
        records[index]={book_id=tostring(base+index),count=3,first=1,last=3,slot=string.rep('a',64),
            revision=string.rep('b',32),saved_only=index>total or nil}
    end
    local db=host.library_db
    local get_book,account_key=db.getBook,db.accountKey
    db.getBook=function(self,id)
        if id==records[target].book_id or id==records[total+2].book_id then
            return {bookId=id,title='全角ＡＲＣＨ',authors='杨 工程师'}
        end
        return get_book(self,id)
    end
    local Browse=require('weread.lib.download_browse')
    local match=Browse.match
    Browse.match=function(rows,query,...)
        if query=='取消测试' then while true do socket.sleep(.1) end end
        return match(rows,query,...)
    end
    Downloads.show(host)
    pump(function() return not host._download_library_job end)
    view=assert(host.shelf_view)
    menu=open_queue(view,total)
    menu:onGotoPage(2)
    pump(function() return not host._download_library_job end)
    focused=menu.item_group[2]
    for y,row in ipairs(menu.layout) do if row[1]==focused then menu:moveFocusTo(1,y,mode);break end end
    local original,original_focus=menu.item_table,focused.entry
    local function prompt()
        menu.title_bar.left_button.callback()
        return assert(menu._shelf_popup)
    end
    local function search(value)
        local dialog=prompt()
        dialog:setInputText(value)
        dialog.buttons[1][2].callback()
    end
    search('取消测试')
    local interrupted=assert(host._download_library_job)
    assert(interrupted.search and interrupted.plan_search_menu==menu)
    pump(function() return host.busy_message end)
    host.busy_message:onTapClose()
    assert(not interrupted.worker.job and not host._download_library_job and not host.busy_message
        and menu.item_table==original and menu.page==2 and menu:getFocusItem().entry==original_focus)

    local before=#read_scans()
    search('　ａｒｃｈ 杨 ９８６０６８　')
    pump(function() return #menu.item_table==1 and not host._download_library_job end)
    assert(menu.page==1 and menu.item_table[1]==original[target], 'filters changed download task identity')
    local matched_scans=read_scans()
    assert(#matched_scans==before+1 and matched_scans[#matched_scans]==target,
        'filter sized an unrelated download task')
    menu:onMenuSelect(original_focus)
    assert(not menu._shelf_popup,'a filtered-out task retained actionable rows')
    actions=action(1,'Delete unfinished download')
    pump(function() return menu._shelf_popup and menu._shelf_popup~=actions end)
    local filtered_confirm=assert(menu._shelf_popup)
    assert(filtered_confirm.ok_text==tr('Delete unfinished download')
        and filtered_confirm.text:find(require('util').getFriendlySize(target*1024),1,true))
    Popup.close(menu)
    search('不存在的下载')
    pump(function() return not host._download_library_job end)
    assert(#menu.item_table==1 and menu.item_table[1].select_enabled==false
        and menu.item_table[1].text==tr('No matching books.'))
    prompt().buttons[1][1].callback()
    assert(menu.item_table==original and menu.page==2 and menu:getFocusItem().entry==original_focus
        and #read_scans()==#matched_scans and not host._download_library_job,'clearing lost the saved focus or sizes')

    local read_list=Reading.list
    Reading.list=function()
        assert(tonumber(ffi.C.getpid())~=parent)
        while true do socket.sleep(.1) end
    end
    action(original_focus.idx,'Read saved chapters')
    pump(function() return host._download_library_job and host.busy_message end)
    local old_check=assert(host._download_library_job)
    menu:onGotoPage(3)
    menu:onGotoPage(2)
    pump(function() return not host._download_library_job end)
    assert(not old_check.worker.job and not menu._shelf_popup and not host.busy_message,
        'returning to a page revived its former saved chapter check')
    Reading.list=read_list
    print('PASS: changing the download task page invalidated former rows, confirmations and workers')

    local expired=prompt()
    expired:setInputText(records[target].book_id)
    db.accountKey=function() return 'other-account' end
    expired.buttons[1][2].callback()
    assert(menu._shelf_popup==expired and menu.item_table==original and not host._download_library_job)
    db.accountKey=account_key
    Popup.close(menu)
    search('取消测试')
    local exiting=assert(host._download_library_job)
    Popup.close(view)
    assert(not exiting.worker.job and not host._download_library_job and not host.busy_message)

    menu=open_queue(view,2,true)
    pump(function() return not host._download_library_job end)
    search('Ａｒｃｈ　工程师')
    assert(#menu.item_table==1 and menu.item_table[1].index==2
        and menu.item_table[1].text:find('全角ＡＲＣＨ',1,true))
    menu:onMenuSelect(menu.item_table[1])
    local saved_actions=assert(menu._shelf_popup)
    assert(saved_actions.buttons[1][1].text==tr('Read saved chapters'))
    Popup.close(view)
    db.getBook,Browse.match=get_book,match
    print('PASS: offline task search matched title, author and ID, restored focus, and cancelled safely')

    local Access=require('weread.lib.native_read_access')
    local Catalog=require('weread.lib.native_book_catalog')
    local scope=assert(host.settings:get_auth_scope())
    local batch_store=Plans:new(host.library_db,scope,'eink')
    local catalog={book_id='42',version=7,reading_digest=string.rep('b',64),
        reading_chapters={{chapterUid='1',title='First',downloadable=true},{chapterUid='2',title='Second',downloadable=true},
            {chapterUid='3',title='Third',downloadable=true}}}
    local function current() return true end
    assert(batch_store:begin(require('weread.ui.native_direct_reading').project(catalog,'42'),
        {first=1,last=2},nil,current))
    Plans.list=function(store)
        return store.kind=='eink' and {store:read('42',current)} or {}
    end
    local credentials={vid=scope.vid,accessToken='synthetic-access'}
    local grant={read=function() return credentials,1 end}
    local capture,catalog_read=Access.capture,Catalog.read
    Access.capture=function(settings,store) return capture(settings,store or grant) end
    Catalog.read=function()
        assert(tonumber(ffi.C.getpid())~=parent)
        error('native_auth/native_catalog_read/http_503',0)
    end
    local Cache=require('weread.lib.native_direct_cache')
    local cache_list=Cache.list
    Cache.list=function(_,vid,id)
        assert(tonumber(ffi.C.getpid())~=parent and vid==scope.vid and id=='42')
        return {}
    end
    local original_detail,original_transient=host.showBookMenu,host.showTransientInfo
    local native_notice
    host.showBookMenu=function() error('queued E-Ink task opened an unrelated book detail') end
    host.showTransientInfo=function(_,text) native_notice=text end
    host.showInfo=function(_,text) native_notice=text end
    Downloads.show(host)
    pump(function() return not host._download_library_job end)
    view=assert(host.shelf_view)
    menu=open_queue(view,1)
    actions=action(1,'Continue download')
    pump(function() return native_notice or view._shelf_popup~=menu end)
    assert(native_notice==tr('Connect to continue the download. You can still read saved chapters.')
        and view._shelf_popup==menu and menu._shelf_popup==actions and not host._native_direct_reading)
    native_notice=nil
    host.isNetworkConnected=function() return true end
    actions.buttons[1][1].callback()
    pump(function() return host._native_direct_reading and host._native_direct_reading.confirm end)
    local service_dialog=host._native_direct_reading.confirm
    assert(service_dialog.text:find(tr('Could not load the E-Ink chapter list. Check the connection and try again.'),1,true)
        and service_dialog.choice1_text==tr('Saved E-Ink chapters'))
    UI:close(service_dialog)
    assert(view._shelf_popup==menu and menu._shelf_popup and not host._native_direct_reading and not native_notice)
    Popup.close(menu)
    Catalog.read=function() socket.sleep(5);return catalog end
    local expected=assert(batch_store:read('42',current))
    action(1,'Continue download')
    pump(function() return host._native_direct_reading and host._native_direct_worker.job end)
    local pid=host._native_direct_worker.job.pid
    host.isNetworkConnected=function() return false end
    host:onNetworkDisconnected()
    actions=assert(menu._shelf_popup)
    assert(native_notice==tr('Connect to continue the download. You can still read saved chapters.')
        and view._shelf_popup==menu and not host._native_direct_reading and not host.busy_message)
    assert(batch_store:read('42',current).revision==expected.revision)
    pump(function() return require('ffi/util').isSubProcessDone(pid) end)
    native_notice=nil
    assert(actions.buttons[2][1].text==tr('Saved E-Ink chapters'))
    actions.buttons[2][1].callback()
    pump(function() return native_notice end)
    assert(native_notice==tr('No saved E-Ink chapters are available in this download range.')
        and view._shelf_popup==menu and not menu._shelf_popup)

    host.isNetworkConnected=function() return true end
    Catalog.read=function() return catalog end
    local Reader=require('weread.lib.native_direct_reader')
    local build=Reader.build
    local attempts=evidence..'/native-batch-attempts'
    local function read_attempts()
        local file=io.open(attempts,'rb')
        if not file then return '' end
        local report=file:read('*a');file:close();return report
    end
    local holding,service_failed=true,false
    Reader.build=function(_,settings,book,chapter,access,options)
        local uid=chapter.chapterUid
        assert(tonumber(ffi.C.getpid())~=parent and book.book_id=='42' and options.is_current())
        local log=assert(io.open(attempts,'ab'));assert(log:write(uid));assert(log:close())
        if holding and uid=='2' then while true do socket.sleep(.1) end end
        if service_failed and uid=='2' then return nil,'rate_limited' end
        local raw='<html><body><p>Synthetic interruption chapter '..uid..'.</p></body></html>'
        local content={book_id=book.book_id,chapter_uid=uid,book_version=catalog.version,missing_images=0,
            catalog_sha256=access.reading_catalog_sha256,reading_catalog_sha256=access.reading_catalog_sha256,
            source_sha256=require('weread.lib.crypto').sha256_hex(raw),source_channel='eink',
            coordinate_source_authoritative=false,source_raw=raw,xhtml=raw,css='',assets={}}
        return Cache.publish(settings,scope.vid,book,chapter,content,options.is_current,options.capacity)
    end
    action(1,'Continue download')
    pump(function() return host._native_direct_reading and host._native_direct_reading.confirm end)
    local resume_dialog=host._native_direct_reading.confirm
    assert(view._shelf_popup==menu and resume_dialog.choice1_text==tr('Continue download'))
    host.isNetworkConnected=function() return false end
    host:onNetworkDisconnected()
    resume_dialog.choice1_callback()
    assert(not host._native_direct_reading and not host._native_direct_worker.job
        and menu._shelf_popup and batch_store:read('42',current).revision==expected.revision)
    Popup.close(menu);host.isNetworkConnected=function() return true end
    action(1,'Continue download')
    pump(function() return host._native_direct_reading and host._native_direct_reading.confirm end)
    resume_dialog=host._native_direct_reading.confirm
    resume_dialog.choice2_callback()
    UI:close(resume_dialog)
    local download_dialog=assert(host._native_direct_reading.confirm)
    assert(download_dialog.choice2_text==tr('Download all'))
    download_dialog.choice2_callback()
    UI:close(download_dialog)
    pump(function() return read_attempts()=='12' end)
    local running=assert(host._native_direct_worker.job)
    local active=assert(batch_store:read('42',current))
    assert(active.revision~=expected.revision and active.first==1 and active.last==3)
    local function no_network() return false end
    host.isNetworkConnected=no_network
    host:onNetworkDisconnected()
    assert(not host._native_direct_worker.job and not host._native_direct_reading and not host.busy_message)
    pump(function() return menu._shelf_popup end)
    assert(require('ffi/util').isSubProcessDone(running.pid) and view._shelf_popup==menu and menu.page==1
        and native_notice==tr('Connect to continue the download. You can still read saved chapters.')
        and menu.item_table[1].text:find(Util.T(tr('Chapters %1–%2'),1,3),1,true))

    Cache.list=cache_list
    local local_rows=assert(Cache.list(host.settings,scope.vid,'42',current))
    assert(#local_rows==1 and local_rows[1].chapter_uid=='1')
    local original_open,opened=host.openFile
    host.openFile=function(_,path) opened=path end
    menu._shelf_popup.buttons[2][1].callback()
    pump(function() return host._native_direct_reading and host._native_direct_reading.menu end)
    local saved=host._native_direct_reading.menu
    assert(saved.subtitle==Util.T(tr('Download range · %1–%2'),1,3) and #saved.item_table==1)
    saved:onMenuSelect(saved.item_table[1])
    pump(function() return opened end)
    assert(opened==assert(Cache.open(host.settings,scope.vid,'42',local_rows[1],current)).path
        and batch_store:read('42',current).revision==active.revision and read_attempts()=='12')
    local document=assert(require('document/documentregistry'):openDocument(opened))
    assert(document:loadDocument());document:setFontFace('Noto Sans');document:render()
    assert(assert(document:findAllText('Synthetic interruption chapter 1.',false,0,8,false,0))[1]);document:close()
    holding=false
    service_failed=true
    host.isNetworkConnected=function() return true end
    action(1,'Continue download')
    pump(function() return host._native_direct_reading and host._native_direct_reading.confirm end)
    resume_dialog=host._native_direct_reading.confirm
    resume_dialog.choice1_callback()
    UI:close(resume_dialog)
    pump(function() return host._native_direct_reading and host._native_direct_reading.confirm end)
    service_dialog=host._native_direct_reading.confirm
    local limited=assert(batch_store:read('42',current))
    assert(limited.revision~=active.revision and host.isNetworkConnected()
        and service_dialog.text:find(tr('WeRead is limiting requests. Completed chapters were kept; try again later.'),1,true)
        and service_dialog.choice1_text==tr('Saved E-Ink chapters'))
    service_dialog.choice1_callback()
    UI:close(service_dialog)
    pump(function() return host._native_direct_reading and host._native_direct_reading.menu end)
    saved=host._native_direct_reading.menu
    assert(view._shelf_popup==menu and saved.subtitle==Util.T(tr('Download range · %1–%2'),1,3) and #saved.item_table==1)
    opened=nil
    saved:onMenuSelect(saved.item_table[1])
    pump(function() return opened end)
    assert(batch_store:read('42',current).revision==limited.revision and read_attempts()=='122')
    host.openFile=original_open

    service_failed=false
    action(1,'Continue download')
    pump(function() return host._native_direct_reading and host._native_direct_reading.confirm end)
    resume_dialog=host._native_direct_reading.confirm
    resume_dialog.choice1_callback()
    UI:close(resume_dialog)
    pump(function() return host.shelf_view~=view and not host._download_library_job end)
    local resumed_attempts='12223'
    assert(host.shelf_view and host.shelf_view._discovery_tab=='downloads'
        and not host._native_direct_reading and not batch_store:read('42',current) and read_attempts()==resumed_attempts)
    for _,button in ipairs(host.shelf_view._action_buttons or {}) do
        assert(button.text~=Util.T(tr('Unfinished downloads · %1'),1))
    end

    host.showBookMenu=original_detail
    host:closeWeReadUI()
    host:showBookMenu({book_id='42',title='Synthetic interruption fixture',author='Fixture',chapters={}})
    local detail=assert(host._book_detail_view)
    local download
    for _,button in ipairs(detail._action_buttons) do
        if button.text==tr('Download E-Ink chapters') then download=button;break end
    end
    holding=true
    catalog.version=8
    UI:forceRePaint();assert(download):onTapSelectButton()
    pump(function() return host._native_direct_reading and host._native_direct_reading.confirm end)
    download_dialog=host._native_direct_reading.confirm
    download_dialog.choice2_callback()
    UI:close(download_dialog)
    pump(function() return read_attempts()==resumed_attempts..'12' end)
    host.isNetworkConnected=no_network
    host:onNetworkDisconnected()
    local pause
    pump(function()
        local widget=UI:getTopmostVisibleWidget()
        if widget and widget.ok_text==tr('Saved E-Ink chapters') then pause=widget;return true end
    end)
    assert(host._book_detail_view==detail and not host._native_direct_reading and not host.busy_message)
    pause.ok_callback();UI:close(pause)
    pump(function() return host._native_direct_reading and host._native_direct_reading.menu end)
    assert(host._native_direct_reading.menu.title==tr('Saved E-Ink chapters') and read_attempts()==resumed_attempts..'12')
    local incomplete=assert(batch_store:read('42',current))
    assert(incomplete.version==8 and batch_store:remove('42',incomplete,current))
    host:closeWeReadUI()

    Reader.build=build
    local directory=assert(Cache.book_directory(host.settings,scope.vid,'42'))
    require('ffi/util').purgeDir(directory)
    assert(os.remove(attempts))
    print('PASS: disconnect during E-Ink transfer kept the changed download range and readable EPUB; resume reused it')
    Access.capture,Catalog.read,Cache.list=capture,catalog_read,cache_list
    host.showBookMenu,host.showTransientInfo,host.showInfo=original_detail,original_transient,original_info

    host:closeWeReadUI()
    host.isNetworkConnected,host.client.request=connected,request
    Plans.list,Recovery.workspace_bytes,Reading.has_saved_text,Reading.list=list,bytes,has_text,read_saved
    assert(os.remove(scans))
    print(('PASS: offline task list opened during slow sizing; measured %d of %d tasks on page two and kept focus'):format(#visible,count))
    local fixtures=assert(debug.getinfo(1,'S').source:match('^@(.*/)'))
    dofile(fixtures..'resumed_download_queue_case.lua')(host,pump,open_queue)
end
