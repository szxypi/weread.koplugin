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
    local selected,disconnect=interruption=='selection',interruption=='disconnect'
    local verify_images=interruption=='service' and os.getenv('WEREAD_TEST_CONTENT_FORMAT')~='txt'
    if verify_images then
        local cache=host.settings:get('cache',{})
        cache.download_book_images=true
        host.settings:set('cache',cache)
        host.settings:flush()
    end
    request('/__control',{match=path,times=disconnect and 0 or -1,skip=1,
        status=interruption and 503 or expired and 401 or 429,delay=disconnect and 1.25 or 0})
    local notice, old_info = nil, host.downloader.show_info
    host.downloader.show_info=function(text) notice=text;return old_info(text) end
    local recovery=require('weread.ui.download_recovery')
    local old_start=recovery.start
    if expired then recovery.start=function(target,...)
        recovery.start=old_start
        return target.downloader:start(...)
    end end
    if selected then
        local saved=book(host)
        saved.bookVersion=7
        request('/__control',{catalog_source_version=7,match=path,times=-1,skip=1,status=503})
        host:showChapterDownloadSelection(saved,assert(host:ensureChaptersLoaded(saved,true)))
        local selection=assert(UI:getTopmostVisibleWidget())
        for _,item in ipairs(selection.item_table) do
            if item.chapter_index==1 or item.chapter_index==5 or item.chapter_index==6 then selection:onMenuSelect(item) end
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
    end
    pump(function() return not host.downloader._active_job end)
    host.downloader.show_info=old_info
    local expected=interruption and 'Connection interrupted. Download paused. Reconnect and continue from Unfinished downloads.'
        or expired and 'WeRead login expired. Download paused; completed chapters are kept. Sign in again and choose Download full book to resume.'
        or 'WeRead is limiting requests. Download paused; completed chapters are kept. Try Download full book again later.'
    assert(notice==require('weread.lib.i18n').tr(expected))
    assert(count(path)-before==2, 'paused download retried or read another chapter')
    assert(job.workspace and not host.downloader._standby_token)
    local saved=Content.full_download_completed_chapters(job.workspace,job.chapters,job.source_identity.book_version)
    assert(saved[1] and not saved[2], 'completed chapter was not retained')
    assert(not book(host).cached_full_book, 'partial book was published')
    assert(count('/web/login/renewal')==renewal_before,'request interruption triggered an authorization renewal')
    request('/__control',{match='',times=0,skip=0,delay=0,catalog_source_version=selected and 7 or 0})
    local store=require('weread.lib.native_direct_batch_plan'):new(host.library_db,host.settings:get_auth_scope(),
        selected and 'selected' or 'standard')
    local id=tostring(job.book.book_id or job.book.bookId)
    local function current() return true end
    local opened_copy,copy_bytes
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
        local plan=assert(store:read(id,current),'paused full EPUB did not leave a resume record')
        assert(plan.count==#job.chapters,'resume scope did not cover the paused selection')
        if selected then
            assert(job.separate_chapters and #job.chapters==3 and tostring(job.chapters[2].chapterUid)=='5'
                and tostring(job.chapters[3].chapterUid)=='6','fixture did not select nonconsecutive chapters')
        else
            assert(plan.first==1 and plan.last==plan.count,'resume scope did not cover the full book')
        end
        local function actions()
            host:closeWeReadUI()
            require('weread.ui.download_library').show(host)
            pump(function() return host.shelf_view and host.shelf_view._discovery_tab=='downloads' end)
            local downloads=host.shelf_view
            local queue=assert(downloads._action_buttons and downloads._action_buttons[1],'missing unfinished downloads entry')
            UI:forceRePaint();queue:onTapSelectButton()
            pump(function() return downloads._shelf_popup and downloads._shelf_popup.item_table end)
            local menu=downloads._shelf_popup
            local row=assert(menu.item_table[1]);assert(#menu.item_table==1 and row.text:find('EPUB',1,true))
            menu:onMenuSelect(row)
            return assert(menu._shelf_popup),menu
        end
        if interruption then
            local function server_requests()
                local total=0
                for _,row in ipairs(request('/__state').totals) do
                    if row.path:sub(1,3)~='/__' then total=total+row.count end
                end
                return total
            end
            local original_requests=server_requests()
            set_offline(true)
            local Reader=require('apps/reader/readerui')
            local uid=tostring(job.chapters[1].chapterUid)
            local receipt_path=Content.full_download_checkpoint_path(job.workspace,job.chapters[1],1)
            local receipt=read(receipt_path)
            local function open_picker()
                local dialog,menu=actions()
                for _,row in ipairs(dialog.buttons) do
                    if row[1].text==require('weread.lib.i18n').tr('Read saved chapters') then
                        row[1].callback()
                        tick()
                        return menu
                    end
                end
                error('missing saved chapter action')
            end
            local body_path=Content.full_download_chapter_path(job.workspace,job.chapters[1],1)
            local body=read(body_path)
            local stale_parent=open_picker()
            pump(function() return stale_parent._shelf_popup and stale_parent._shelf_popup.item_table end)
            local stale=stale_parent._shelf_popup
            write(body_path,body..'<!-- broken checkpoint -->')
            local info
            local show=host.showInfo
            host.showInfo=function(_,message) info=message end
            stale:onMenuSelect(stale.item_table[1])
            pump(function() return info~=nil end)
            assert(info==require('weread.lib.i18n').tr(
                'This saved chapter could not be opened. Check storage or reconnect to continue the download.'))
            assert(not Reader.instance and not book(host).cached_chapters[uid],'corrupt chapter was published')
            host.showInfo=show
            write(body_path,body)
            local stray=job.workspace.asset_dir..'/unreferenced-image.part'
            if verify_images then write(stray,'This temporary file does not belong in the EPUB.') end
            for pass=1,2 do
                local menu=open_picker()
                pump(function() return menu._shelf_popup and menu._shelf_popup.item_table end)
                local picker=menu._shelf_popup
                assert(#picker.item_table==1 and picker.item_table[1].uid==uid,
                    'picker included incomplete chapters or missed the committed chapter')
                picker:onMenuSelect(picker.item_table[1])
                pump(function() return Reader.instance~=nil end)
                local document=Reader.instance.document
                local source=assert(require('weread.lib.position_source').read_document(document,id,uid))
                local format=os.getenv('WEREAD_TEST_CONTENT_FORMAT')=='txt' and 'web_txt' or 'web_xhtml'
                assert(source.format==format and source.book_version==plan.version and document:getPageCount()>0)
                local local_copy=assert(book(Reader.instance.weread).cached_chapters[uid])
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
                assert(read(receipt_path)==receipt,'reading changed the resume workspace')
                close_reader()
                host=assert(require('apps/filemanager/filemanager').instance.weread)
                store=require('weread.lib.native_direct_batch_plan'):new(host.library_db,host.settings:get_auth_scope(),
                    selected and 'selected' or 'standard')
                assert(assert(store:read(id,current)).revision==plan.revision,'reading changed the saved plan')
            end
            assert(server_requests()==original_requests,'offline reading contacted the server')
            set_offline(false)
            if disconnect then host:onNetworkConnected() end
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
        assert(files['1'] and files['5'] and files['6'] and count(path)-before==4,
            'selected resume did not publish exactly the chosen chapters or reused the wrong checkpoints')
        assert(not store:read(id,current),'completed selection remained in unfinished downloads')
        assert(files['1']~=opened_copy and read(opened_copy)==copy_bytes,'selected resume replaced the offline reading copy')
        assert(book(Reader.instance.weread).annotation_documents[opened_copy],'offline reading copy lost its notes registration')
        close_reader()
        local next_host,next_view=detail()
        press(next_view,'⇩ Download full book')
        return function()
            return {reason='service_unavailable',selected=true,checkpoint_reused=true,read_saved_offline=true,requests=4}
        end,next_host
    end
    return function()
        assert(count(path)-before==7, 'resume redownloaded a completed chapter or skipped a remaining chapter')
        assert(not store:read(id,current),'completed full EPUB remained in unfinished downloads')
        if opened_copy then
            assert(read(opened_copy)==copy_bytes,'full resume replaced the offline reading copy')
            assert(book(host).annotation_documents[opened_copy],'offline reading copy lost its notes registration')
        end
        return {reason=interruption=='disconnect' and 'link_disconnected' or interruption and 'service_unavailable'
            or expired and 'login_expired' or 'rate_limited',
            limited_after_one=true,no_automatic_retry=true,checkpoint_reused=true,complete_book_only=true,
            read_saved_offline=opened_copy~=nil,verified_local_images=verify_images}
    end,host
end
