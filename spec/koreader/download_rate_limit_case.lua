-- Interrupt a real batch worker and resume verified chapters through the UI.
return function(host, view, book, pump, tick, press, set_offline, close_reader, detail)
    local UI = require('ui/uimanager')
    local Json, HTTP, LTN = require('json'), require('socket.http'), require('ltn12')
    local Content = require('weread.lib.content')
    local function request(path, data)
        local chunks, raw = {}, data and Json.encode(data)
        local _, code = HTTP.request{url=host.settings.mock_endpoint..path,proxy=host.settings.mock_endpoint,
            method=raw and 'POST' or 'GET',source=raw and LTN.source.string(raw),
            headers=raw and {['Content-Type']='application/json',['Content-Length']=tostring(#raw)} or {},sink=LTN.sink.table(chunks)}
        assert(code==200);return Json.decode(table.concat(chunks))
    end
    local function count(path)
        local total=0
        for _,row in ipairs(request('/__state').totals) do if row.path==path then total=total+row.count end end
        return total
    end
    local path='/web/book/chapter/'..(os.getenv('WEREAD_TEST_CONTENT_FORMAT')=='txt' and 't_0' or 'e_0')
    local before=count(path)
    local renewal_before=count('/web/login/renewal')
    local expired=os.getenv('WEREAD_TEST_DOWNLOAD_AUTH_EXPIRY')=='1'
    local interruption=os.getenv('WEREAD_TEST_DOWNLOAD_INTERRUPTION')
    local renewed_selection=interruption=='renewed-selection-disconnect'
    local renewal_target=interruption=='renewal-disconnect' and '/web/login/renewal'
        or renewed_selection and '/web/book/chapterInfos'
    local search_test=interruption=='search' or interruption=='search-selection'
    local discard=interruption=='discard-selection' or interruption=='discard-archived-selection'
    local isolation=interruption=='selection-isolation' or discard
    local historical=interruption=='previous-version' or interruption=='previous-version-selection'
    local build_selection=interruption=='offline-build-selection'
    local build_storage_failure=interruption=='offline-build-storage'
    local build_crash=interruption=='offline-build-crash'
    local offline_build=interruption=='offline-build' or build_selection or build_storage_failure or build_crash
    local failed_resume=interruption=='resume-no-chapters'
    local failed_resume_requests=0
    local restart=interruption=='restart' or interruption=='restart-selection' or isolation
    local selected=interruption=='selection' or interruption=='search-selection' or interruption=='restart-selection'
        or interruption=='previous-version-selection' or isolation or build_selection or renewed_selection
    local disconnect=interruption=='disconnect'
    local committed=offline_build and (build_selection and 4 or 6)
        or (selected or interruption=='service' or search_test or restart or historical) and 3 or 1
    local verify_images=interruption=='service' and os.getenv('WEREAD_TEST_CONTENT_FORMAT')~='txt'
    if verify_images then
        local cache=host.settings:get('cache',{})
        cache.download_book_images=true
        host.settings:set('cache',cache)
        host.settings:flush()
    end
    local failure_count=disconnect and 0 or renewal_target and 1 or -1
    local status=(expired or renewal_target) and 401 or interruption and 503 or 429
    request('/__control',{match=path,times=failure_count,skip=committed,status=status,delay=disconnect and 1.25 or 0})
    local notice, old_info = nil, host.downloader.show_info
    host.downloader.show_info=function(text) notice=text;return old_info(text) end
    local old_notice=host.showInfo
    if renewal_target then
        host.showInfo=function(self,text,...) notice=text;return old_notice(self,text,...) end
    end
    local recovery=require('weread.ui.download_recovery')
    local old_start=recovery.start
    if expired then recovery.start=function(target,...)
        recovery.start=old_start
        return target.downloader:start(...)
    end end
    if offline_build then
        -- Stop after committing every chapter but before packaging the EPUB.
        local step=host.downloader._step
        host.downloader._step=function(downloader,job)
            if job.index>job.total and not job.cancelled then
                downloader._step=step
                job.cancelled,job.cancel_reason=true,'network_unavailable'
            end
            return step(downloader,job)
        end
    end
    if selected then
        local saved=book(host)
        saved.bookVersion=7
        request('/__control',{catalog_source_version=7,match=path,times=failure_count,skip=committed,status=status})
        host:showChapterDownloadSelection(saved,assert(host:ensureChaptersLoaded(saved,true)))
        local selection=assert(UI:getTopmostVisibleWidget())
        for _,item in ipairs(selection.item_table) do
            if item.chapter_index==1 or item.chapter_index==2 or item.chapter_index==5 or item.chapter_index==6 then selection:onMenuSelect(item) end
        end
        assert(selection.item_table[1].select_enabled);selection:onMenuSelect(selection.item_table[1])
    else
        press(view,'⇩ Download full book')
    end
    local job
    pump(function() job=host.downloader._active_job;return job~=nil end)
    if disconnect then
        pump(function() return job.completed_count==1 and count(path)-before==2 end)
        set_offline(true);host:onNetworkDisconnected()
    elseif renewal_target then
        pump(function()
            local recovery_context=host._full_download_recovery
            return recovery_context and recovery_context.schedule
        end)
        request('/__control',{match=renewal_target,times=1,skip=0,status=503,delay=4,web_renewal_mode='rotate'})
        local function request_pending()
            for target,total in pairs(request('/__state').active_requests) do
                if total>0 and target:find(renewal_target,1,true) then return true end
            end
            return false
        end
        pump(request_pending)
        local recovery_context=assert(host._full_download_recovery)
        local worker=host._full_download_recovery_worker
        assert(renewed_selection and recovery_context.paused_selection==job and worker.job or recovery_context.request)
        set_offline(true);host:onNetworkDisconnected()
        assert(not host._full_download_recovery and not host._web_renewal_request
            and (not worker or not worker.job) and not host.busy_message and not host.downloader._active_job,
            'disconnect left download recovery waiting for the held request')
        pump(function() return not request_pending() end)
    end
    pump(function() return not host.downloader._active_job end)
    host.downloader.show_info=old_info
    if renewal_target then host.showInfo=old_notice end
    local expected=interruption and 'Connection interrupted. Download paused. Reconnect and continue from Unfinished downloads.'
        or expired and 'WeRead login expired. Download paused; completed chapters are kept. Sign in again and choose Download full book to resume.'
        or 'WeRead is limiting requests. Download paused; completed chapters are kept. Try Download full book again later.'
    assert(notice==require('weread.lib.i18n').tr(expected))
    assert(count(path)-before==committed+(offline_build and 0 or 1), 'paused download retried or read another chapter')
    assert(job.workspace and not host.downloader._standby_token)
    local saved=Content.full_download_completed_chapters(job.workspace,job.chapters,job.source_identity.book_version)
    for index=1,committed do assert(saved[index],'completed chapter was not retained') end
    assert(not saved[committed+1],'failed chapter has a completion checkpoint')
    assert(not book(host).cached_full_book, 'partial book was published')
    local expected_renewals=renewal_before+(renewal_target and 1 or 0)
    assert(count('/web/login/renewal')==expected_renewals,'interruption caused an unexpected renewal')
    request('/__control',{match='',times=0,skip=0,delay=0,catalog_source_version=selected and 7 or 0})
    local store=require('weread.lib.native_direct_batch_plan'):new(host.library_db,host.settings:get_auth_scope(),
        selected and 'selected' or 'standard')
    local id=tostring(job.book.book_id or job.book.bookId)
    local slot=job.workspace.slot
    local function current() return true end
    local opened_copy,copy_bytes,offline_adjacent,adjacent_cancelled,list_jump,checkpoint_search
    local function write(filename,bytes)
        local file=assert(io.open(filename,'wb'))
        assert(file:write(bytes));assert(file:close())
    end
    local function read(filename)
        local file=assert(io.open(filename,'rb'))
        local data=assert(file:read('*a'));assert(file:close());return data
    end
    if expired then
        while UI:getTopmostVisibleWidget() and UI:getTopmostVisibleWidget()~=view do UI:close(UI:getTopmostVisibleWidget()) end
        tick();press(view,'⇩ Download full book')
    else
        local plan=assert(store:read(id,current,slot),'paused EPUB did not leave a resume record')
        assert(plan.count==#job.chapters,'resume scope did not cover the paused selection')
        if selected then
            assert(job.separate_chapters and #job.chapters==4 and tostring(job.chapters[1].chapterUid)=='1'
                and tostring(job.chapters[2].chapterUid)=='2' and tostring(job.chapters[3].chapterUid)=='5'
                and tostring(job.chapters[4].chapterUid)=='6','fixture did not select nonconsecutive chapters')
        else
            assert(plan.first==1 and plan.last==plan.count,'resume scope did not cover the full book')
        end
        local tr=require('weread.lib.i18n').tr
        local function actions(saved_only,count_expected,description,viewer)
            viewer=viewer or host
            count_expected=count_expected or 1
            viewer:closeWeReadUI()
            require('weread.ui.download_library').show(viewer)
            pump(function() return viewer.shelf_view and viewer.shelf_view._discovery_tab=='downloads' end)
            local downloads=viewer.shelf_view
            local label=tr(saved_only and 'Saved partial downloads · %1' or 'Unfinished downloads · %1'):gsub('%%1',tostring(count_expected))
            local queue
            for _,button in ipairs(downloads._action_buttons or {}) do
                if button.text==label then queue=button;break end
            end
            assert(queue,'missing download task entry')
            UI:forceRePaint();queue:onTapSelectButton()
            pump(function() return downloads._shelf_popup and downloads._shelf_popup.item_table end)
            local menu=downloads._shelf_popup
            assert(menu.title==tr(saved_only and 'Saved partial downloads' or 'Unfinished downloads'))
            assert(#menu.item_table==count_expected)
            local row
            for _,item in ipairs(menu.item_table) do
                if item.text:find('EPUB',1,true) and (not description or item.text:find(description,1,true)) then row=item;break end
            end
            menu:onMenuSelect(assert(row))
            return assert(menu._shelf_popup),menu,row
        end
        if interruption then
            local function server_requests()
                local total=0
                for _,row in ipairs(request('/__state').totals) do
                    if row.path:sub(1,3)~='/__' then total=total+row.count end
                end
                return total
            end
            if interruption=='service' or interruption=='selection' then
                local original_info,original_online,original_transient=host.showInfo,host.isNetworkOnline,host.showTransientInfo
                local resume_notice,disconnect_notice
                host.showInfo=function(_,text) resume_notice=text end
                host.showTransientInfo=function(_,text) disconnect_notice=text end
                host.isNetworkOnline=function() error('resuming a saved task did an online probe in the interface') end
                local catalog_path='/web/book/chapterInfos'
                local function catalog_pending()
                    for target,n in pairs(request('/__state').active_requests) do
                        if n>0 and target:find(catalog_path,1,true) then return true end
                    end
                    return false
                end
                local catalogs,renewals,bodies=count(catalog_path),count('/web/login/renewal'),count(path)
                request('/__control',{match=catalog_path,times=1,status=selected and 429 or 503})
                local options,queue,task=actions()
                local owner=host.shelf_view
                assert(options.buttons[1][1].text==tr('Continue download'))
                options.buttons[1][1].callback()
                pump(function() return resume_notice or owner._shelf_popup~=queue end)
                assert(resume_notice and host.shelf_view==owner and owner._shelf_popup==queue
                    and not queue._shelf_popup and not host._catalog_request and not host.downloader._active_job)
                assert(count(catalog_path)==catalogs+1 and count('/web/login/renewal')==renewals
                    and count(path)==bodies and store:read(id,current,slot).revision==plan.revision)
                local before_read=server_requests()
                queue:onMenuSelect(task)
                assert(queue._shelf_popup.buttons[2][1].text==tr('Read saved chapters'))
                queue._shelf_popup.buttons[2][1].callback()
                pump(function() return queue._shelf_popup and queue._shelf_popup.item_table end)
                assert(#queue._shelf_popup.item_table==committed and server_requests()==before_read)
                local Popup=require('weread.ui.shelf_popup')
                Popup.close(queue)

                local catalogs_before_disconnect=count(catalog_path)
                request('/__control',{match=catalog_path,times=0,delay=1})
                queue:onMenuSelect(task)
                queue._shelf_popup.buttons[1][1].callback()
                pump(catalog_pending)
                local worker=assert(host._catalog_request_worker)
                local pid=assert(worker.job).pid
                local page=queue.page
                set_offline(true)
                host:onNetworkDisconnected()
                local resumed_actions=assert(queue._shelf_popup)
                assert(disconnect_notice==tr('Connect to continue the download. You can still read saved chapters.')
                    and host.shelf_view==owner and owner._shelf_popup==queue and queue.page==page
                    and not host._catalog_request and not host.busy_message and not worker.job
                    and not host.downloader._active_job)
                assert(count(path)==bodies and store:read(id,current,slot).revision==plan.revision)
                pump(function()
                    return require('ffi/util').isSubProcessDone(pid) and count(catalog_path)==catalogs_before_disconnect+1
                end)
                assert(resumed_actions.buttons[2][1].text==tr('Read saved chapters'))
                local after_disconnect=server_requests()
                resumed_actions.buttons[2][1].callback()
                pump(function() return queue._shelf_popup and queue._shelf_popup.item_table end)
                assert(#queue._shelf_popup.item_table==committed and server_requests()==after_disconnect)
                Popup.close(queue);set_offline(false)
                host.isNetworkOnline=function() error('resuming a saved task did an online probe in the interface') end

                local catalogs_before_close=count(catalog_path)
                request('/__control',{match=catalog_path,times=0,delay=.5})
                queue:onMenuSelect(task)
                queue._shelf_popup.buttons[1][1].callback()
                pump(catalog_pending)
                Popup.close(owner)
                pump(function() return not host._catalog_request and count(catalog_path)==catalogs_before_close+1 end)
                assert(not host.downloader._active_job and count(path)==bodies
                    and store:read(id,current,slot).revision==plan.revision,'closed download queue accepted a later resume')
                request('/__control',{match='',times=0,delay=0})
                host.showInfo,host.isNetworkOnline,host.showTransientInfo=original_info,original_online,original_transient
            end
            if failed_resume then
                local first_chapter=job.chapters[1]
                local receipt_path=Content.full_download_checkpoint_path(job.workspace,first_chapter,1)
                local receipt=read(receipt_path)
                local cache=host.settings:get('cache',{})
                assert(not cache.download_book_images)
                cache.download_book_images=true
                host.settings:set('cache',cache);host.settings:flush()
                request('/__control',{match=path,times=-1,skip=0,status=404})
                local requests_before=count(path)
                local resume_actions,queue=actions()
                local owner=host.shelf_view
                resume_actions.buttons[1][1].callback()
                local attempt
                pump(function() attempt=host.downloader._active_job;return attempt~=nil end)
                pump(function() return not host.downloader._active_job end)
                failed_resume_requests=count(path)-requests_before
                assert(failed_resume_requests>0 and #attempt.failed==attempt.total and #attempt.selected==0,
                    'the failed resume did not exercise the zero-chapter completion path')
                assert(host.shelf_view==owner and owner._shelf_popup==queue and store:read(id,current,slot).revision==plan.revision,
                    'an unsuccessful resume hid or removed the unfinished task')
                assert(read(receipt_path)==receipt and Content.full_download_chapter_exists(job.workspace,first_chapter,1),
                    'an unsuccessful resume removed or modified a readable checkpoint')
                cache.download_book_images=false
                host.settings:set('cache',cache);host.settings:flush()
                request('/__control',{match='',times=0,skip=0})
            end
            local original_requests=server_requests()
            set_offline(true)
            if historical then
                if selected then assert(store:setSavedOnly(id,plan,true,current)) end
                local fixtures=assert(debug.getinfo(1,'S').source:match('^@(.*/)'))
                dofile(fixtures..'checkpoint_previous_version_case.lua')(host,book,pump,tick,close_reader,
                    assert(os.getenv('WEREAD_EVIDENCE')),{
                        id=id,uid=tostring(job.chapters[2].chapterUid),slot=slot,kind=selected and 'selected' or 'standard',
                        catalog_backup=job.workspace.path..'/catalog.json',
                        check_offline=function() assert(server_requests()==original_requests,'earlier EPUB contacted WeRead') end,
                        reconnect=function() set_offline(false) end,
                        disconnect=function() set_offline(true) end,
                    })
                os.exit(0)
            end
            local function task_action(dialog,title)
                for _,row in ipairs(dialog.buttons) do
                    if row[1].text==tr(title) then return row[1].callback end
                end
                error('missing download task action '..title)
            end
            local task_actions,task_menu=actions()
            local task_view=host.shelf_view
            local original_transient,original_info=host.showTransientInfo,host.showInfo
            local offline_notice
            host.showTransientInfo=function(_,text) offline_notice=text end
            task_action(task_actions,'Continue download')()
            pump(function() return offline_notice or task_view._shelf_popup~=task_menu end)
            assert(offline_notice==tr('Connect to continue the download. You can still read saved chapters.')
                and task_view._shelf_popup==task_menu and task_menu._shelf_popup==task_actions,
                'trying to resume offline closed the task actions')
            host.showTransientInfo=original_transient
            if offline_build then
                local function confirm_build(actions_dialog)
                    task_action(actions_dialog,'Build EPUB offline')()
                    local confirm
                    pump(function()
                        confirm=UI:getTopmostVisibleWidget()
                        return confirm and confirm.ok_text==tr('Build EPUB')
                    end)
                    assert(host.shelf_view==task_view and task_view._shelf_popup==task_menu
                        and not host.downloader._active_job)
                    return confirm
                end
                UI:close(confirm_build(task_actions))
                assert(store:read(id,current,slot).revision==plan.revision)
                local function begin_build()
                    task_menu:onMenuSelect(task_menu.item_table[1])
                    local confirm=confirm_build(assert(task_menu._shelf_popup))
                    confirm.ok_callback()
                    UI:close(confirm)
                end
                if build_storage_failure then
                    local util=require('ffi/util')
                    local open,sync=io.open,util.fsyncOpenedFile
                    local handle,failures,message
                    failures=0
                    rawset(io,'open',function(filename,mode)
                        local opened,err,errno=open(filename,mode)
                        if opened and mode=='wb' and filename:sub(-#'/metadata.json.tmp')=='/metadata.json.tmp' then
                            handle=opened
                        end
                        return opened,err,errno
                    end)
                    util.fsyncOpenedFile=function(opened,...)
                        if opened==handle then failures=failures+1;return false end
                        return sync(opened,...)
                    end
                    host.downloader.show_info=function(text) message=text end
                    begin_build()
                    pump(function() return message and not host.downloader._active_job end)
                    rawset(io,'open',open)
                    util.fsyncOpenedFile,host.downloader.show_info=sync,old_info
                    assert(failures==1 and message==tr('Could not save book information. Check storage and try again.'))
                    assert(store:read(id,current,slot).revision==plan.revision and not book(host).cached_full_book
                        and task_view._shelf_popup==task_menu and server_requests()==original_requests,
                        'a storage failure published the book, lost its task, or made a request')
                    local retained=Content.full_download_completed_chapters(job.workspace,job.chapters,job.source_identity.book_version)
                    for index=1,committed do assert(retained[index],'storage failure cleared a saved chapter') end
                end
                if build_crash then
                    local cleanup=Content.cleanup_download_workspace
                    Content.cleanup_download_workspace=function(workspace,durable)
                        if not durable or workspace.path~=job.workspace.path then return cleanup(workspace,durable) end
                        local row=assert(store:read(id,current,slot))
                        local epub=assert(book(host).cached_full_book)
                        assert(row.completed and require('weread.lib.source_archive').epub_container_readable(epub)
                            and server_requests()==original_requests)
                        local marker=assert(os.getenv('WEREAD_EVIDENCE'))..'/download-cleanup-crash.json'
                        local ffi=require('ffi')
                        write(marker..'.part',Json.encode({pid=tonumber(ffi.C.getpid()),slot=slot,workspace=workspace.path,epub=epub}))
                        assert(os.rename(marker..'.part',marker))
                        while true do require('socket').sleep(1) end
                    end
                end
                begin_build()
                pump(function()
                    if host.downloader._active_job then return false end
                    local downloaded=book(host)
                    if not build_selection then return downloaded.cached_full_book end
                    local files=downloaded.cached_chapters
                    return files['1'] and files['2'] and files['5'] and files['6']
                end)
                local reader=require('apps/reader/readerui')
                local downloaded=book(host)
                local path_to_open=build_selection and downloaded.cached_chapters['1'] or downloaded.cached_full_book
                pump(function() return reader.instance and reader.instance.document.file==path_to_open end)
                assert(not store:read(id,current,slot) and task_view._shelf_popup~=task_menu
                    and server_requests()==original_requests,'offline EPUB build contacted the server or did not finish the task')
                if build_selection then
                    close_reader()
                    set_offline(false)
                    local next_host,next_view=detail()
                    press(next_view,'⇩ Download full book')
                    host=next_host
                else set_offline(false) end
                return function()
                    return {offline_build=true,kept_queue_on_cancel=true,offline_http_requests=0,selected=build_selection,
                        retried_storage_failure=build_storage_failure}
                end,host
            end
            local build_notice
            host.showInfo=function(_,text) build_notice=text end
            task_action(task_actions,'Build EPUB offline')()
            pump(function() return build_notice or task_view._shelf_popup~=task_menu end)
            assert(build_notice==tr('Some chapters are missing or unusable. Read saved chapters or reconnect to finish the download.')
                and task_view._shelf_popup==task_menu and not task_menu._shelf_popup
                and not host.downloader._active_job and server_requests()==original_requests,
                'checking an incomplete offline build started a download or lost the task list')
            assert(store:read(id,current,slot).revision==plan.revision)
            host.showInfo=original_info
            local Reader=require('apps/reader/readerui')
            local kept_download
            local lfs=require('libs/libkoreader-lfs')
            local uid=tostring(job.chapters[1].chapterUid)
            local receipt_path=Content.full_download_checkpoint_path(job.workspace,job.chapters[1],1)
            local receipt=read(receipt_path)
            local function open_picker(before_listing)
                local dialog,menu=actions(restart)
                for _,row in ipairs(dialog.buttons) do
                    if row[1].text==require('weread.lib.i18n').tr('Read saved chapters') then
                        if before_listing then before_listing() end
                        row[1].callback()
                        tick()
                        return menu
                    end
                end
                error('missing saved chapter action')
            end
            local body_path=Content.full_download_chapter_path(job.workspace,job.chapters[1],1)
            local body=read(body_path)
            local function move_plan(save_only)
                local dialog,menu=actions(not save_only)
                local button=dialog.buttons[save_only and 4 or 2][1]
                assert(button.text==tr(save_only and 'Move out of the download queue' or 'Return to the download queue'))
                button.callback()
                tick()
                local confirm=assert(menu._shelf_popup)
                assert(confirm.ok_text==button.text)
                local previous_view=host.shelf_view
                local revision=plan.revision
                confirm.ok_callback()
                pump(function() return host.shelf_view~=previous_view and host.shelf_view._discovery_tab=='downloads' end)
                plan=assert(store:read(id,current,slot))
                assert(plan.revision~=revision and (plan.saved_only==true)==save_only)
            end
            if restart then
                local saved_book=book(host)
                local catalog_path=assert(Content.catalog_cache_path(host.settings,saved_book))
                local catalog=read(catalog_path)
                local scratch=Content.book_resolved_dir(host.settings,id,saved_book)..'/synthetic-cache-to-clear.bin'
                write(scratch,'Removable test cache')
                assert(host.library_db:putChapters(id,{}) and not host.library_db:getChapters(id))
                host:closeWeReadUI()
                local cleared=false
                host:confirmClearBookCache(id,saved_book.title,function() cleared=true end)
                pump(function() return host.book_cache_cleanup_job and host.book_cache_cleanup_job.dialog end)
                local cleanup=assert(host.book_cache_cleanup_job)
                assert(cleanup.items[1].preview.resume_downloads and cleanup.dialog.text:find(
                    require('weread.lib.i18n').tr('Unfinished EPUB downloads keep their saved chapters and catalog.'),1,true))
                cleanup.dialog.ok_callback()
                pump(function() return not host.book_cache_cleanup_job end)
                assert(cleared and not lfs.symlinkattributes(scratch) and read(catalog_path)==catalog
                    and read(body_path)==body and read(receipt_path)==receipt
                    and assert(store:read(id,current,slot)).revision==plan.revision,
                    'clearing offline cache removed or changed a paused download')
                assert(server_requests()==original_requests,'offline cache cleanup contacted the server')
                move_plan(true)
                move_plan(false)
                move_plan(true)
                assert(read(body_path)==body and read(receipt_path)==receipt and read(catalog_path)==catalog)
                assert(server_requests()==original_requests,'moving the paused download contacted the server')
                if isolation then
                    assert(slot and read(job.workspace.path..'/catalog.json')~='')
                    local old_catalog=read(job.workspace.path..'/catalog.json')
                    host:closeWeReadUI()
                    set_offline(false)
                    host=detail()
                    request('/__control',{catalog_source_version=7,match=path,times=-1,skip=1,status=503})
                    local range,show_list=nil,host.showList
                    host.showList=function(self,title,...)
                        local menu=show_list(self,title,...)
                        if title==tr('Select chapters to download') then range=menu end
                        return menu
                    end
                    local chapters=assert(Content.load_catalog_cache(host.client,host.settings,saved_book))
                    host:showChapterDownloadSelection(saved_book,chapters)
                    host.showList=show_list
                    assert(range and range.item_table[1].download)
                    for _,item in ipairs(range.item_table) do
                        if item.chapter_index==3 or item.chapter_index==4 then range:onMenuSelect(item) end
                    end
                    assert(range.item_table[1].select_enabled)
                    range:onMenuSelect(range.item_table[1])
                    local second
                    pump(function() second=host.downloader._active_job;return second~=nil end)
                    pump(function() return not host.downloader._active_job end)
                    assert(second.workspace and second.workspace.slot and second.workspace.slot~=slot and second.completed_count==1)
                    local second_plan=assert(store:read(id,current,second.workspace.slot))
                    assert(second_plan.selection=='3,4' and not second_plan.saved_only)
                    assert(read(body_path)==body and read(receipt_path)==receipt
                        and read(job.workspace.path..'/catalog.json')==old_catalog
                        and assert(store:read(id,current,slot)).revision==plan.revision)
                    assert(#assert(store:list(current,id))==2)
                    set_offline(true)
                    host:closeWeReadUI()
                    if discard then
                        local archived=interruption=='discard-archived-selection'
                        if archived then
                            assert(store:setSavedOnly(id,second_plan,true,current))
                            second_plan=assert(store:read(id,current,second.workspace.slot))
                        end
                        local before_discard=server_requests()
                        local fixtures=assert(debug.getinfo(1,'S').source:match('^@(.*/)'))
                        host,kept_download=dofile(fixtures..'checkpoint_discard_case.lua')(
                            host,book,pump,tick,close_reader,actions,second,second_plan,store,archived)
                        assert(server_requests()==before_discard,'deletion or offline reading used the network')
                        assert(read(body_path)==body and read(receipt_path)==receipt
                            and read(job.workspace.path..'/catalog.json')==old_catalog
                            and assert(store:read(id,current,slot)).revision==plan.revision)
                    end
                    assert(host.library_db:putChapters(id,{}) and not host.library_db:getChapters(id))
                    assert(os.remove(catalog_path))
                    original_requests=server_requests()
                end
            elseif interruption=='selection' then
                move_plan(true)
                move_plan(false)
                assert(read(body_path)==body and read(receipt_path)==receipt)
            end
            local original_open=io.open
            local stale_parent=open_picker(function()
                -- In-place damage of the same size remains a candidate. The
                -- reader must reject it before publishing an EPUB.
                local last=body:sub(-1)=='x' and 'y' or 'x'
                write(body_path,body:sub(1,-2)..last)
                rawset(io,'open',function(pathname,mode)
                    assert(mode~='rb' or not pathname:match('/text/chapter%-%d+%.xhtml$'),
                        'the paused-task picker opened a chapter body before selection')
                    return original_open(pathname,mode)
                end)
            end)
            pump(function() return stale_parent._shelf_popup and stale_parent._shelf_popup.item_table end)
            rawset(io,'open',original_open)
            local stale=stale_parent._shelf_popup
            assert(#stale.item_table==committed and stale.item_table[1].uid==uid)
            local info
            local show=host.showInfo
            host.showInfo=function(_,message) info=message end
            stale:onMenuSelect(stale.item_table[1])
            pump(function() return info~=nil end)
            assert(info==require('weread.lib.i18n').tr(
                'This saved chapter could not be opened. Check storage or reconnect to continue the download.'))
            assert(not Reader.instance and not (book(host).cached_chapters or {})[uid],'corrupt chapter was published')
            host.showInfo=show
            write(body_path,body)
            if committed>1 then
                local reduced=open_picker(function() write(body_path,body:sub(1,-2)) end)
                pump(function() return reduced._shelf_popup and reduced._shelf_popup.item_table end)
                local rows=reduced._shelf_popup.item_table
                assert(#rows==committed-1 and rows[1].uid==tostring(job.chapters[2].chapterUid),
                    'a truncated body hid other chapters or stayed in the picker')
                write(body_path,body)
            end
            local stray=job.workspace.asset_dir..'/unreferenced-image.part'
            if verify_images then write(stray,'This temporary file does not belong in the EPUB.') end
            local function saved_picker(chapter_index)
                local menu=open_picker()
                pump(function() return menu._shelf_popup and menu._shelf_popup.item_table end)
                local picker=menu._shelf_popup
                local item=assert(picker.item_table[chapter_index])
                assert(#picker.item_table==committed and item.uid==tostring(job.chapters[chapter_index].chapterUid),
                    'picker included incomplete chapters or missed the committed chapter')
                return picker,item
            end
            local function read_saved(chapter_index)
                local picker,item=saved_picker(chapter_index)
                picker:onMenuSelect(item)
                pump(function() return Reader.instance~=nil end)
                return Reader.instance
            end
            local function close_saved()
                close_reader()
                host=assert(require('apps/filemanager/filemanager').instance.weread)
                store=require('weread.lib.native_direct_batch_plan'):new(host.library_db,host.settings:get_auth_scope(),
                    selected and 'selected' or 'standard')
                assert(read(receipt_path)==receipt,'reading changed the resume workspace')
                assert(assert(store:read(id,current,slot)).revision==plan.revision,'reading changed the saved plan')
            end
            if restart then
                local interrupted_publish
                if not isolation then
                    local util=require('ffi/util')
                    local ffi=require('ffi')
                    local Crypto=require('weread.lib.crypto')
                    local Operation=require('weread.lib.book_operation')
                    local directory=Content.book_resolved_dir(host.settings,id,job.book)
                    local function interrupt_publish(commit_path,save)
                        assert(not lfs.symlinkattributes(commit_path..'.part'))
                        local original_receipt=read(commit_path)
                        local child=assert(util.runInSubProcess(function()
                            local lease=assert(Operation.open(directory,false))
                            assert(lease:owns())
                            local rename=os.rename
                            -- luacheck: push ignore 122
                            os.rename=function(from,to)
                                if to==commit_path then ffi.C._exit(86) end
                                return rename(from,to)
                            end
                            -- luacheck: pop
                            save()
                        end))
                        pump(function() return util.isSubProcessDone(child) end)
                        assert(lfs.symlinkattributes(commit_path..'.part','mode')=='file',
                            'the writer did not reach receipt publication')
                        assert(read(commit_path)==original_receipt,'the interrupted writer published a receipt')
                    end
                    local chapter=job.chapters[3]
                    local old_body=assert(Content.load_full_download_chapter(job.workspace,chapter,3))
                    local old_css=assert(Content.load_full_download_css(job.workspace))
                    interrupt_publish(job.workspace.path..'/style.sha256',function()
                        Content.save_full_download_css(job.workspace,old_css..'\np{color:gray}')
                    end)
                    interrupt_publish(Content.full_download_checkpoint_path(job.workspace,chapter,3),function()
                        Content.save_full_download_chapter(job.workspace,chapter,3,
                            '<p>Uncommitted replacement body.</p>',plan.version)
                    end)
                    assert(Content.load_full_download_css(job.workspace)==old_css
                        and Content.load_full_download_chapter(job.workspace,chapter,3)==old_body
                        and Content.full_download_chapter_exists(job.workspace,chapter,3,plan.version),
                        'the interrupted writer hid previously saved chapter content')
                    interrupted_publish={workspace=job.workspace.path,style_hash=Crypto.sha256_hex(old_css),
                        chapter_hash=Crypto.sha256_hex(old_body)}
                end
                if selected then
                    local first=read_saved(1)
                    assert(require('weread.lib.position_source').read_document(first.document,id,job.chapters[1].chapterUid))
                    close_saved()
                end
                local reader=read_saved(3)
                local target_uid=tostring(job.chapters[3].chapterUid)
                local checked_path=reader.document.file
                local Source=require('weread.lib.position_source')
                local snapshot=assert(Source.read_document(reader.document,id,target_uid))
                local original=read(checked_path)
                close_saved()
                local picker,item=saved_picker(3)
                local Worker=require('weread.lib.memory_worker')
                local start=Worker.start
                local backup=checked_path..'.fixture-verified'
                local replaced,opened,rejected
                local open_file,show_info=host.openFile,host.showInfo
                host.openFile=function() opened=true end
                host.showInfo=function(_,message) rejected=message end
                Worker.start=function(worker,task,done,...)
                    return start(worker,task,function(result)
                        assert(result and result.path==checked_path,'an intact saved chapter was repacked')
                        assert(os.rename(checked_path,backup))
                        write(checked_path,original)
                        replaced=true
                        return done(result)
                    end,...)
                end
                picker:onMenuSelect(item)
                pump(function() return (replaced or rejected) and not host._cached_chapter_open end)
                Worker.start,host.openFile,host.showInfo=start,open_file,show_info
                assert(replaced and not opened and not Reader.instance and rejected==tr(
                    'This saved chapter could not be opened. Check storage or reconnect to continue the download.'))
                assert(read(checked_path)==original and read(backup)==original)
                assert(os.rename(backup,checked_path))

                local fixtures=assert(debug.getinfo(1,'S').source:match('^@(.*/)'))
                local damaged=checked_path..'.fixture-damaged'
                dofile(fixtures..'epub_member_damage.lua')(checked_path,damaged,Source.raw_path(snapshot.raw_sha256),false)
                local damaged_bytes=read(damaged)
                assert(os.rename(checked_path,backup) and os.rename(damaged,checked_path))
                reader=read_saved(3)
                assert(reader.document.file~=checked_path and read(checked_path)==damaged_bytes,
                    'a saved copy with corrupt source bytes was reused or overwritten')
                assert(assert(Source.read_document(reader.document,id,target_uid)).raw_sha256==snapshot.raw_sha256)
                assert(os.rename(backup,checked_path))
                local filename=reader.document.file
                local source=reader.weread.source_position
                local sync=reader.weread.progress_sync
                pump(function() return sync.local_position and not sync.offline_open end)
                assert(reader.document:getPageCount()>2)
                reader.rolling:onGotoPage(3)
                source:on_view_changed(true)
                pump(function()
                    local position=source:current()
                    return position and position.chapter_uid==target_uid and position.chapter_offset>0
                end)
                local position=assert(source:current())
                assert(position.chapter_offset>0)
                close_saved()
                local Resume=require('weread.ui.read_resume')
                local saved_book=book(host)
                local saved_position=assert(Resume.from_book(saved_book,host.library_db:accountKey()))
                assert(Resume.same_position(position,saved_position),'reading did not persist the original text point')
                assert(saved_book.cached_chapters[target_uid]==filename)
                local withheld={}
                for _,cached_path in pairs(saved_book.cached_chapters) do
                    if cached_path==filename or not selected then
                        if not withheld[cached_path] then
                            assert(os.rename(cached_path,cached_path..'.fixture-unavailable'))
                            withheld[cached_path]=true
                        end
                    end
                end
                local catalog_positions
                if isolation or not selected then
                    local restored=assert(Content.load_catalog_cache(host.client,host.settings,saved_book))
                    assert(#restored==6,'the partial download replaced the whole-book catalog')
                    catalog_positions={}
                    for index,chapter in ipairs(restored) do catalog_positions[tostring(chapter.chapterUid)]=index end
                    assert(host.library_db:putChapters(id,{}))
                    assert(os.remove(Content.catalog_cache_path(host.settings,saved_book)))
                end
                assert(server_requests()==original_requests,'preparing offline restart contacted the server')
                local bodies={}
                for index=1,committed do
                    bodies[index]=Content.full_download_chapter_path(job.workspace,job.chapters[index],index)
                end
                write(assert(os.getenv('WEREAD_EVIDENCE'))..'/checkpoint-restart-input.json',
                    Json.encode({position=saved_position,path=filename,book_id=id,selected=selected,revision=plan.revision,slot=slot,
                        kept_download=kept_download,bodies=bodies,catalog_positions=catalog_positions,
                        interrupted_publish=interrupted_publish,
                        target_receipt=Content.full_download_checkpoint_path(job.workspace,job.chapters[3],3),
                        body=Content.full_download_chapter_path(job.workspace,job.chapters[3],3)}))
                os.exit(0)
            end
            local function choose(direction)
                local reader=assert(Reader.instance)
                local reader_host=reader.weread
                pump(function() return reader_host.progress_sync.current_book_id==id
                    and not reader_host._read_resume_token and not reader_host._read_resume_active end)
                while UI:getTopmostVisibleWidget() and UI:getTopmostVisibleWidget()~=reader do
                    UI:close(UI:getTopmostVisibleWidget())
                end
                tick()
                assert(reader_host:onShowWeReadQuickMenu())
                local button
                pump(function()
                    local dialog=UI:getTopmostVisibleWidget()
                    button=dialog and dialog.getButtonById and dialog:getButtonById(direction)
                    return button~=nil
                end)
                assert(button.enabled~=false)
                UI:forceRePaint();button:onTapSelectButton()
            end
            if search_test then
                local origin=read_saved(2)
                local from_path=origin.document.file
                local reader_host=origin.weread
                local cached=book(reader_host)
                local shared_catalog=assert(Content.catalog_cache_path(reader_host.settings,cached))
                assert(reader_host.library_db:putChapters(id,{}) and not reader_host.library_db:getChapters(id))
                assert(os.remove(shared_catalog) and not reader_host:ensureChaptersLoaded(cached,true))
                local target_uid=tostring(job.chapters[3].chapterUid)
                local keyword='这是第'..target_uid..'章的第12段'
                choose('search_cached')
                pump(function()
                    local owner=reader_host._cached_book_search_owner
                    return owner and owner.input
                end)
                local search=reader_host._cached_book_search_owner
                search.input:setInputText(keyword)
                search.input.buttons[1][2].callback()
                pump(function() return search.finished and not search.job end)
                -- The initial reader fixture also downloaded chapter 4.
                assert(search.catalog_from_download and not search.catalog_missing
                    and search.total==6 and search.missing==2 and search.checked==4,
                    ('saved catalog: %s, missing catalog: %s, total: %s, unavailable: %s, scanned: %s, full EPUB: %s')
                        :format(tostring(search.catalog_from_download),tostring(search.catalog_missing),
                            tostring(search.total),tostring(search.missing),tostring(search.checked),tostring(search.full~=nil)))
                assert(not reader_host.library_db:getChapters(id) and not lfs.symlinkattributes(shared_catalog),
                    'browsing search results changed the shared catalog')
                local hit=assert(search.value[1],'no match in saved chapter')
                assert(#search.value==1 and hit.chapter_uid==target_uid and hit.checkpoint
                    and hit.checkpoint.revision==plan.revision,'search did not bind the saved source')
                assert(not book(reader_host).cached_chapters[target_uid],'search generated an EPUB before selection')
                local item
                local label=search.titles[target_uid]..' · '..hit.context
                local fetch,source_note
                for _,row in ipairs(search.menu.item_table) do
                    assert(row.text~=tr('Download full book and search again'),'search could download from a saved catalog')
                    if row.text==label then item=row end
                    if row.text==tr('Fetch chapter list for this search') then fetch=row end
                    if row.text==tr('Chapter list from saved download') then source_note=row end
                end
                assert(item and item.select_enabled~=false and fetch and source_note)
                local target_path=Content.full_download_chapter_path(job.workspace,job.chapters[3],3)
                local original=read(target_path)
                write(target_path,original..'<!-- changed after search -->')
                local search_notice
                local show_info=reader_host.showInfo
                reader_host.showInfo=function(_,message) search_notice=message end
                search.menu:onMenuSelect(item)
                pump(function() return search_notice~=nil and not search.navigation end)
                assert(search_notice==require('weread.lib.i18n').tr(
                    'Could not locate this downloaded search result. The cached chapter may have changed.'))
                assert(Reader.instance==origin and origin.document.file==from_path
                    and not book(reader_host).cached_chapters[target_uid],'changed match navigated or published a file')
                reader_host.showInfo=show_info
                write(target_path,original)
                search.menu:onMenuSelect(item)
                pump(function()
                    local here=Reader.instance
                    local sync=here and here.weread and here.weread.progress_sync
                    local position=sync and sync:current_source_target()
                    return position and here.document.file~=from_path
                        and position.chapter_uid==target_uid and position.chapter_offset==hit.offset
                end)
                local opened=Reader.instance
                local sync=opened.weread.progress_sync
                assert(opened.document:isXPointerInCurrentPage(assert(sync.source_anchor).xpointer))
                assert(not sync.verified and book(opened.weread).cached_chapters[target_uid]==opened.document.file)
                checkpoint_search=true
                close_saved()
            elseif committed>1 then
                local Source=require('weread.lib.position_source')
                local origin=read_saved(2)
                local from_path=origin.document.file
                local origin_host=origin.weread
                local catalog_path=Content.catalog_cache_path(origin_host.settings,book(origin_host))
                assert(origin_host.library_db:putChapters(id,{}) and os.remove(catalog_path))
                local neighbor=selected and '1' or '3'
                assert(not book(origin.weread).cached_chapters[neighbor],'neighbor already had a published EPUB')
                local direction=selected and 'previous_chapter' or 'next_chapter'
                if not selected then
                    local save=Content.save_chapter_epub
                    Content.save_chapter_epub=function(...)
                        local filename,stage=save(...)
                        if stage then require('socket').sleep(4) end
                        return filename,stage
                    end
                    choose(direction)
                    local pending
                    pump(function()
                        for filename in lfs.dir(job.book.cache_dir) do
                            if filename:match('%-saved%-[0-9a-f]+%.epub%.pending$') then
                                pending=job.book.cache_dir..'/'..filename
                                return true
                            end
                        end
                    end)
                    local pid=assert(origin_host._cached_chapter_open.worker.job).pid
                    origin_host:onSuspend()
                    origin_host:onResume()
                    pump(function() return require('ffi/util').isSubProcessDone(pid) end)
                    assert(Reader.instance==origin and origin.document.file==from_path
                        and not book(origin_host).cached_chapters[neighbor] and not lfs.symlinkattributes(pending),
                        'suspending during EPUB generation published or retained a partial output')
                    Content.save_chapter_epub=save
                    adjacent_cancelled=true
                    request('/__control',{match=path,times=-1,skip=0,status=503})
                    set_offline(false)
                end
                if selected then
                    choose(direction)
                else
                    local old_action=G_reader_settings:readSetting('end_document_action')
                    G_reader_settings:saveSetting('end_document_action','next_file')
                    origin.rolling:onGotoPage(origin.document:getPageCount())
                    origin.rolling:onGotoViewRel(1)
                    if old_action then G_reader_settings:saveSetting('end_document_action',old_action)
                    else G_reader_settings:delSetting('end_document_action') end
                end
                pump(function() return Reader.instance and Reader.instance.document.file~=from_path end)
                if not selected then
                    set_offline(true)
                    request('/__control',{match='',times=0,skip=0})
                end
                local target=Reader.instance
                assert(Source.read_document(target.document,id,neighbor),'adjacent control opened the wrong chapter')
                assert(book(target.weread).cached_chapters[neighbor]==target.document.file)
                assert(not lfs.symlinkattributes(catalog_path) and not target.weread.library_db:getChapters(id),
                    'reading from the saved order changed the regular chapter catalog')
                choose(selected and 'next_chapter' or 'previous_chapter')
                pump(function() return Reader.instance and Reader.instance.document.file==from_path end)
                if selected then
                    local returned=Reader.instance
                    local reader_host=returned.weread
                    local later='5'
                    local later_body=Content.full_download_chapter_path(job.workspace,job.chapters[3],3)
                    local original_body=read(later_body)
                    local function saved_entries(menu)
                        local order,found={},nil
                        for _,item in ipairs(menu.item_table) do
                            order[#order+1]=item.chapter_id
                            if item.chapter_id==later then found=item end
                        end
                        return table.concat(order,','),found
                    end
                    write(later_body,original_body..'<!-- corrupt later chapter -->')
                    choose('saved_chapters')
                    pump(function() return reader_host._saved_chapter_menu~=nil end)
                    local corrupt_list=reader_host._saved_chapter_menu
                    assert(saved_entries(corrupt_list)=='1,2,4','the offline list included a corrupt or duplicate chapter')
                    UI:close(corrupt_list)
                    write(later_body,original_body)
                    local original_dialog=reader_host.showEndOfBookDialog
                    local unavailable
                    reader_host.showEndOfBookDialog=function(self,book_id,at_end,downloads,...)
                        if downloads then unavailable=downloads.unavailable_chapter end
                        return original_dialog(self,book_id,at_end,downloads,...)
                    end
                    choose('next_chapter')
                    pump(function() return reader_host._saved_chapter_menu~=nil end)
                    assert(unavailable=='3' and Reader.instance==returned and returned.document.file==from_path,
                        'next chapter skipped the missing catalog entry')
                    reader_host.showEndOfBookDialog=original_dialog
                    local menu=reader_host._saved_chapter_menu
                    local order,item=saved_entries(menu)
                    assert(order=='1,2,4,5' and item and item.chapter.position==5 and item.chapter.checkpoint and item.select_enabled,
                        'staged text was not available at its original catalog position')
                    assert(item.mandatory==require('weread.lib.i18n').tr('Saved text'))
                    assert(not book(reader_host).cached_chapters[later],'later chapter already had a published EPUB')
                    menu:onMenuSelect(item)
                    pump(function() return Reader.instance and Reader.instance.document.file~=from_path end)
                    local later_reader=Reader.instance
                    assert(Source.read_document(later_reader.document,id,later),'offline list did not open the selected chapter')
                    assert(book(later_reader.weread).cached_chapters[later]==later_reader.document.file)
                    list_jump=true
                end
                close_saved()
                offline_adjacent=true
            end
            for pass=1,2 do
                local reader=read_saved(1)
                local document=reader.document
                local source=assert(require('weread.lib.position_source').read_document(document,id,uid))
                local format=os.getenv('WEREAD_TEST_CONTENT_FORMAT')=='txt' and 'web_txt' or 'web_xhtml'
                assert(source.format==format and source.book_version==plan.version and document:getPageCount()>0)
                local local_copy=assert(book(reader.weread).cached_chapters[uid])
                assert(document.file==local_copy)
                if pass==1 and verify_images then
                    local href=assert(body:match('src="%.%./(images/[^"]+)"'),'test chapter did not stage an image')
                    local image=document:getDocumentFileContent('OEBPS/'..href)
                    assert(type(image)=='string' and image:sub(1,8)=='\137PNG\r\n\26\n',
                        'chapter image is missing or invalid')
                    local found,contents=pcall(document.getDocumentFileContent,document,'OEBPS/images/unreferenced-image.part')
                    assert(not found or not contents or contents=='','EPUB bundled unreferenced workspace files')
                    assert(read(stray)=='This temporary file does not belong in the EPUB.')
                    assert(os.remove(stray))
                end
                if pass==1 then
                    opened_copy,copy_bytes=local_copy,read(local_copy)
                else
                    assert(local_copy==opened_copy,'reopening generated a second EPUB')
                end
                close_saved()
            end
            assert(server_requests()==original_requests,'offline reading contacted the server')
            set_offline(false)
            if disconnect or renewal_target then host:onNetworkConnected() end
            assert(not host.downloader._active_job,'reconnect automatically resumed the paused download')
        end
        local action=actions()
        assert(action.buttons[1][1].text==require('weread.lib.i18n').tr('Continue download'))
        action.buttons[1][1].callback()
        local before_catalog=count('/web/book/chapterInfos')
        pump(function() return host.downloader._active_job~=nil end)
        assert(count('/web/book/chapterInfos')>before_catalog,'resume used the stale local catalog')
    end
    if selected then
        local Reader=require('apps/reader/readerui')
        pump(function() return not host.downloader._active_job and Reader.instance end)
        local files=book(Reader.instance.weread).cached_chapters
        assert(files['1'] and files['2'] and files['5'] and files['6'] and count(path)-before==5,
            'selected resume did not publish exactly the chosen chapters or reused the wrong checkpoints')
        assert(not store:read(id,current,slot),'completed selection remained in unfinished downloads')
        assert(files['1']~=opened_copy and read(opened_copy)==copy_bytes,'selected resume replaced the offline reading copy')
        assert(book(Reader.instance.weread).annotation_documents[opened_copy],'offline reading copy lost its notes registration')
        close_reader()
        local next_host,next_view=detail()
        press(next_view,'⇩ Download full book')
        return function()
            assert(not renewal_target or count('/web/login/renewal')==expected_renewals,'resume repeated the renewal')
            return {reason=renewal_target and 'recovery_disconnected' or 'service_unavailable',selected=true,
                checkpoint_reused=true,read_saved_offline=true,offline_adjacent=offline_adjacent,list_jump=list_jump,
                checkpoint_search=checkpoint_search,requests=5}
        end,next_host
    end
    return function()
        assert(count(path)-before-failed_resume_requests==7, 'resume redownloaded a completed chapter or skipped a remaining chapter')
        assert(not store:read(id,current,slot),'completed full EPUB remained in unfinished downloads')
        if opened_copy then
            assert(read(opened_copy)==copy_bytes,'full resume replaced the offline reading copy')
            assert(book(host).annotation_documents[opened_copy],'offline reading copy lost its notes registration')
        end
        assert(not renewal_target or count('/web/login/renewal')==expected_renewals,'resume repeated the renewal')
        return {reason=renewal_target and 'recovery_disconnected' or disconnect and 'link_disconnected' or interruption and 'service_unavailable'
            or expired and 'login_expired' or 'rate_limited',
            limited_after_one=true,no_automatic_retry=true,checkpoint_reused=true,complete_book_only=true,
            read_saved_offline=opened_copy~=nil,offline_adjacent=offline_adjacent,adjacent_cancelled=adjacent_cancelled,checkpoint_search=checkpoint_search,
            verified_local_images=verify_images,failed_resume_preserved=failed_resume or nil}
    end,host
end
