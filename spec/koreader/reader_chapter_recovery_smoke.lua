-- Keep the open page and offer local chapters when an actual reader switch fails.
return function(reader,host,id,saved_path,format,scenario,pump,clean,set_offline,accept_download)
    local UI=require('ui/uimanager')
    local Reader=require('apps/reader/readerui')
    local HTTP,LTN,json=require('socket.http'),require('ltn12'),require('json')
    local endpoint=assert(host.settings.mock_endpoint)
    local tr=require('weread.lib.plugin_util').tr
    local function mock(path,data)
        local chunks,raw={},data and json.encode(data)
        local _,code=HTTP.request{url=endpoint..path,proxy=endpoint,method=raw and 'POST' or 'GET',
            source=raw and LTN.source.string(raw),sink=LTN.sink.table(chunks),
            headers=raw and {['Content-Type']='application/json',['Content-Length']=tostring(#raw)} or {}}
        assert(code==200)
        return json.decode(table.concat(chunks))
    end
    local function count(state,path)
        for _,record in ipairs(state.totals) do
            if record.path==path and record.api=='' then return record.count end
        end
        return 0
    end
    local function requests(state)
        local total=0
        for _,record in ipairs(state.totals) do
            if record.path:sub(1,3)~='/__' then total=total+record.count end
        end
        return total
    end
    local shard=format=='web_txt' and '/web/book/chapter/t_0' or '/web/book/chapter/e_0'
    local catalog,renewal='/web/book/chapterInfos','/web/login/renewal'
    local function active(route)
        for target in pairs(mock('/__state').active_requests) do
            if target:find(route,1,true) then return true end
        end
        return false
    end
    pump(function() return host.progress_sync.current_book_id==id and host.source_position:current() end)
    local next_page=reader:getCurrentPage()==1 and 2 or 1
    reader.rolling:onGotoPage(next_page)
    pump(function() return reader:getCurrentPage()==next_page and host.source_position:current() end)
    local source_position=assert(host.source_position:current())
    assert(host.progress_sync:checkpoint_local('chapter_switch_fixture',source_position))
    local page,point=reader:getCurrentPage(),reader.document:getXPointer()
    local record=assert(host.settings:get_book(id))
    local pending=assert(record.pending_upload_position)
    assert(tostring(pending.chapter_uid)=='4')
    local before=mock('/__state')
    if scenario=='cache-check' then
        local Event=require('ui/event')
        local Open=require('weread.ui.cached_chapter_open')
        local start=Open.start
        local disconnect,connect=host.onNetworkDisconnected,host.onNetworkConnected
        local drop_events,join_events=0,0
        function host:onNetworkDisconnected()
            drop_events=drop_events+1
            return disconnect(self)
        end
        function host:onNetworkConnected()
            join_events=join_events+1
            return connect(self)
        end
        local function quick_previous()
            assert(host:onShowWeReadQuickMenu())
            pump(function() return not host._cached_chapter_open end)
            UI:forceRePaint()
            assert(UI:getTopmostVisibleWidget():getButtonById('previous_chapter')):onTapSelectButton()
        end
        local function chapter_end()
            local action=G_reader_settings:readSetting('end_document_action')
            G_reader_settings:saveSetting('end_document_action','next_file')
            reader.rolling:onGotoPage(reader.document:getPageCount())
            reader.rolling:onGotoViewRel(1)
            if action then G_reader_settings:saveSetting('end_document_action',action)
            else G_reader_settings:delSetting('end_document_action') end
        end
        local function interrupt(phase,action)
            clean(reader)
            local intent=host._chapter_open_intent
            local anchor,at_page
            Open.start=function(owner,parent,current,task,done,options)
                local message=options and options.message
                local order_check=message==tr('Checking chapter order…\nTap or press a key to cancel.')
                local chapter_check=not message and intent~=host._chapter_open_intent
                if owner~=host or not (phase=='order' and order_check or phase=='chapter' and chapter_check) then
                    return start(owner,parent,current,task,done,options)
                end
                Open.start=start
                local started=start(owner,parent,current,task,done,options)
                assert(started and owner._cached_chapter_open,'fixture did not start the intended local worker')
                anchor,at_page=reader.document:getXPointer(),reader:getCurrentPage()
                set_offline(true);reader:handleEvent(Event:new('NetworkDisconnected'))
                set_offline(false);reader:handleEvent(Event:new('NetworkConnected'))
                return started
            end
            action()
            pump(function() return at_page and (host._saved_chapter_menu or host._reading_download_confirmation) end)
            assert(not host._reading_download_confirmation and host._saved_chapter_menu,
                'a reconnect revived the online action after the '..phase..' check')
            assert(Reader.instance==reader and reader:getCurrentPage()==at_page and reader.document:getXPointer()==anchor,
                'fallback moved the reader before explicit selection')
            assert(not host.downloader._active_job and requests(mock('/__state'))==requests(before),
                'local fallback started a network request')
        end
        accept_download(false)
        interrupt('order',chapter_end)
        interrupt('chapter',quick_previous)
        assert(drop_events==2 and join_events==2,'the reader did not receive the KOReader connectivity events')
        clean(reader)
        quick_previous()
        pump(function() return host._reading_download_confirmation end)
        UI:close(host._reading_download_confirmation.dialog)
        assert(not host.downloader._active_job and requests(mock('/__state'))==requests(before),
            'a new online action downloaded without explicit confirmation')
        host.onNetworkDisconnected,host.onNetworkConnected=disconnect,connect
        assert(host:showEndOfBookDialog(id,nil,{subtitle=tr('Chapter unavailable offline')}))
        pump(function() return host._saved_chapter_menu end)
        local picker=host._saved_chapter_menu
        local saved
        for _,item in ipairs(picker.item_table) do if item.chapter_id=='2' then saved=item;break end end
        set_offline(true)
        picker:onMenuSelect(assert(saved,'the saved list omitted the available chapter'))
        pump(function() return Reader.instance and Reader.instance.document.file==saved_path end)
        assert(requests(mock('/__state'))==requests(before),'reading the saved chapter attempted HTTP')
        set_offline(false)
        accept_download(true)
        print('PASS: standard chapter check and chapter-end order check keep the local fallback after reconnect')
        return
    end
    if scenario=='catalog-selection' then
        clean(reader)
        local scope=assert(host.settings:get_auth_scope())
        assert(not require('weread.lib.native_direct_cache').book_directory(host.settings,scope.vid,id)
            and not require('weread.ui.checkpoint_reading').has_plan(host,record),
            'fixture must exercise a standard catalog without an E-Ink copy or paused download')
        assert(host:onShowWeReadQuickMenu());pump(function() return not host._cached_chapter_open end)
        UI:forceRePaint()
        assert(UI:getTopmostVisibleWidget():getButtonById('chapter_list')):onTapSelectButton()
        pump(function() return host._chapter_list_view and not host._catalog_download_status end)
        local view=assert(host._chapter_list_view)
        local position=view:browsingPosition()
        local function still_in_catalog()
            assert(host._chapter_list_view==view and reader:getCurrentPage()==page and reader.document:getXPointer()==point,
                'network disconnect closed the catalog or moved the reader')
            local current=view:browsingPosition()
            assert(current.offset.y==position.offset.y and current.focused==position.focused,
                'disconnect changed the catalog position')
        end
        local function dismiss_notice()
            local widget=UI:getTopmostVisibleWidget()
            if widget and widget~=view then UI:close(widget) end
        end
        local function select_row(index,uid)
            assert(tostring(view.chapters[index].source.chapterUid)==uid)
            view._chapter_rows[index].callback()
        end

        set_offline(true);view.on_refresh()
        still_in_catalog()
        assert(not host._catalog_request and requests(mock('/__state'))==requests(before),
            'offline refresh attempted a network request')
        set_offline(false);dismiss_notice()

        accept_download(false)
        select_row(3,'3')
        pump(function() return host._reading_download_confirmation end)
        local dialog=assert(host._reading_download_confirmation.dialog)
        set_offline(true);host:onNetworkDisconnected()
        pump(function() return not host._native_direct_reading end)
        still_in_catalog()
        set_offline(false);dialog.ok_callback()
        assert(not host._reading_download_confirmation and not host._full_download_recovery
            and not host.downloader._active_job and requests(mock('/__state'))==requests(before),
            'an obsolete catalog confirmation started a download')
        dismiss_notice()

        mock('/__control',{match=catalog,times=1,status=503,delay=3})
        view.on_refresh()
        pump(function() return active(catalog) end)
        set_offline(true);host:onNetworkDisconnected()
        assert(not host._catalog_request and active(catalog),'catalog refresh did not stop before the delayed response')
        still_in_catalog()
        pump(function() return not active(catalog) end)
        set_offline(false);dismiss_notice()

        accept_download(true)
        mock('/__control',{match=shard,times=1,status=503,delay=6})
        select_row(3,'3');pump(function() return active(shard) end)
        set_offline(true);host:onNetworkDisconnected()
        pump(function() return not host.downloader._active_job and not host._full_download_recovery and not host._native_direct_reading end)
        still_in_catalog()
        assert(active(shard) and not host.settings:get_book(id).cached_chapters['3'],
            'the catalog waited for the abandoned request or published an incomplete chapter')
        local saved_pending=assert(host.settings:get_book(id).pending_upload_position)
        assert(saved_pending.chapter_uid==pending.chapter_uid and saved_pending.percent==pending.percent)
        dismiss_notice()
        local in_flight=requests(mock('/__state'))
        select_row(2,'2')
        pump(function() return Reader.instance and Reader.instance.document.file==saved_path end)
        local after=mock('/__state')
        assert(requests(after)==in_flight and active(shard),'opening a saved chapter waited for or used the network')
        pump(function() return not active(shard) end)
        assert(count(mock('/__state'),shard)==count(before,shard)+1,'the interrupted chapter was fetched twice')
        mock('/__control',{match='',times=0,delay=0})
        set_offline(false)
        print('PASS: standard catalog cancels refresh and chapter requests on disconnect, keeps its view and opens a cached chapter')
        return
    end
    local show_busy=host.showBusy
    if scenario=='disconnect' then
        mock('/__control',{match=shard,times=1,status=503,delay=8})
    elseif scenario~='confirmation' then
        mock('/__control',{match=shard,times=1,status=401,web_renewal_mode=scenario=='renewal' and 'reject' or 'rotate'})
        if scenario=='catalog-timeout' then
            host.showBusy=function(self,message,...)
                if self._full_download_recovery
                    and message==tr('Renewing WeRead login…\nTap or press a key to cancel.') then
                    mock('/__control',{match=catalog,times=1,status=503,delay=6})
                end
                return show_busy(self,message,...)
            end
        end
    end
    local function start_switch()
        clean(reader)
        assert(host:onShowWeReadQuickMenu())
        pump(function() return not host._cached_chapter_open end)
        UI:forceRePaint()
        local previous=assert(UI:getTopmostVisibleWidget():getButtonById('previous_chapter'))
        assert(previous.enabled~=false)
        previous:onTapSelectButton()
    end
    local worker,deadline
    if scenario=='confirmation' then
        clean(reader)
        local Open=require('weread.ui.cached_chapter_open')
        local start=Open.start
        local delivered=false
        local function move_after_verifying(drop_link)
            delivered=false
            Open.start=function(value,owner,current,task,done,options)
                Open.start=start
                return start(value,owner,current,task,function(result)
                    assert(result.path==saved_path,'the worker did not verify the requested EPUB')
                    local parked=saved_path..'.disconnect-fixture'
                    assert(os.rename(saved_path,parked))
                    if drop_link then set_offline(true);host:onNetworkDisconnected() end
                    local ok,answer=pcall(done,result)
                    assert(os.rename(parked,saved_path))
                    assert(ok,answer)
                    delivered=true
                    return answer
                end,options)
            end
        end
        move_after_verifying(true)
        assert(host:openReaderChapter(record,{chapterUid='2',title='Synthetic saved chapter'}))
        pump(function() return delivered and not host._cached_chapter_open and not host._native_direct_reading
            and not host._saved_chapter_load end)
        assert(host._saved_chapter_menu and Reader.instance==reader and reader:getCurrentPage()==page
            and reader.document:getXPointer()==point and requests(mock('/__state'))==requests(before),
            'verifying a changed cache over a disconnect did not offer saved chapters on the current page')
        clean(reader)
        assert(host:showEndOfBookDialog(id,nil,{subtitle=tr('Chapter unavailable offline')}))
        pump(function() return host._saved_chapter_menu end)
        local picker=host._saved_chapter_menu
        local entry
        for _,row in ipairs(picker.item_table) do if row.chapter_id=='2' then entry=row;break end end
        move_after_verifying(false)
        picker:onMenuSelect(assert(entry,'the verified saved chapter was not listed'))
        pump(function() return delivered end)
        assert(not entry.select_enabled and host._saved_chapter_menu==picker and reader:getCurrentPage()==page,
            'an invalidated saved result stayed selectable or displaced the picker')
        assert(requests(mock('/__state'))==requests(before),'the saved chapter was not checked entirely offline')
        clean(reader)
        set_offline(false)
        accept_download(false)
        for _,method in ipairs({'event','confirmation'}) do
            start_switch()
            pump(function() return host._reading_download_confirmation end)
            local dialog=host._reading_download_confirmation.dialog
            assert(dialog==UI:getTopmostVisibleWidget() and dialog.ok_text==tr('Download'))
            set_offline(true)
            if method=='event' then host:onNetworkDisconnected()
            else dialog.ok_callback() end
            pump(function() return host._saved_chapter_menu end)
            local menu=host._saved_chapter_menu
            assert(not host._reading_download_confirmation and UI:getTopmostVisibleWidget()==menu
                and reader:getCurrentPage()==page and reader.document:getXPointer()==point)
            set_offline(false)
            dialog.ok_callback()
            assert(host._saved_chapter_menu==menu and not host._full_download_recovery and not host.downloader._active_job,
                'the old confirmation started a network job after reconnect')
        end
        accept_download(true)
    else
        start_switch()
    end
    if scenario=='disconnect' then
        pump(function() return active(shard) end)
        set_offline(true)
        host:onNetworkDisconnected()
    elseif scenario=='catalog-timeout' then
        pump(function()
            worker=host._full_download_recovery_worker
            return worker and worker.job and active(catalog)
        end)
        deadline,worker.timeout=worker.timeout,1
    end
    pump(function() return host._saved_chapter_menu~=nil end)
    if worker then worker.timeout=deadline end
    host.showBusy=show_busy
    local picker=assert(host._saved_chapter_menu)
    assert(picker.subtitle==tr('Chapter unavailable offline'))
    assert(not host._full_download_recovery and not host.downloader._active_job and not host._web_renewal_request)
    assert(Reader.instance==reader and page==reader:getCurrentPage() and point==reader.document:getXPointer(),
        'failed chapter switch moved the reader before selection')
    local state=assert(host.settings:get_book(id))
    assert(state.pending_upload_position and state.pending_upload_position.chapter_uid==pending.chapter_uid
        and state.pending_upload_position.percent==pending.percent and not state.cached_chapters['3'],
        'failed chapter switch altered the pending position or published an incomplete chapter')
    if scenario=='disconnect' or scenario=='catalog-timeout' then
        local route=scenario=='disconnect' and shard or catalog
        assert(active(route),'the failed reader switch waited for the abandoned request')
        pump(function() return not active(route) end)
    end
    local after=mock('/__state')
    assert(count(after,shard)==count(before,shard)+(scenario=='confirmation' and 0 or 1) and
        count(after,renewal)==count(before,renewal)+((scenario=='renewal' or scenario=='catalog-timeout') and 1 or 0),
        'failed chapter switch retried the chapter or renewed login more than once')
    if scenario=='confirmation' then
        assert(requests(after)==requests(before),
            'an offline confirmation started preparing the download')
    end
    mock('/__control',{match='',times=0,delay=0,web_renewal_mode='plain'})
    local saved
    for _,item in ipairs(picker.item_table) do if item.chapter_id=='2' then saved=item;break end end
    set_offline(true)
    picker:onMenuSelect(assert(saved,'the choice omitted a saved previous chapter'))
    pump(function() return Reader.instance and Reader.instance.document.file==saved_path end)
    assert(Reader.instance.weread:detectWeReadBook()==id)
    if scenario=='confirmation' then
        assert(requests(mock('/__state'))==requests(before),'opening a saved chapter contacted WeRead')
    end
    set_offline(false)
    print('PASS: reader chapter '..scenario..' kept its page and opened a downloaded chapter on selection')
end
