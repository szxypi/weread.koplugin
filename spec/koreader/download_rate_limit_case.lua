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
    if disconnect then
        set_offline(false);host:onNetworkConnected()
        assert(not host.downloader._active_job,'reconnect automatically resumed the paused download')
    end
    local store=require('weread.lib.native_direct_batch_plan'):new(host.library_db,host.settings:get_auth_scope(),
        selected and 'selected' or 'standard')
    local id=tostring(job.book.book_id or job.book.bookId)
    local function current() return true end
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
        local action=assert(menu._shelf_popup)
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
        close_reader()
        local next_host,next_view=detail()
        press(next_view,'⇩ Download full book')
        return function()
            return {reason='service_unavailable',selected=true,checkpoint_reused=true,requests=4}
        end,next_host
    end
    return function()
        assert(count(path)-before==7, 'resume redownloaded a completed chapter or skipped a remaining chapter')
        assert(not store:read(id,current),'completed full EPUB remained in unfinished downloads')
        return {reason=interruption=='disconnect' and 'link_disconnected' or interruption and 'service_unavailable'
            or expired and 'login_expired' or 'rate_limited',
            limited_after_one=true,no_automatic_retry=true,checkpoint_reused=true,complete_book_only=true}
    end
end
