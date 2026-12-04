-- A large signed-in download inventory with synthetic offline file records.
return function(host,path,evidence)
    local Downloads=require('weread.ui.download_library')
    local Browse=require('weread.lib.download_browse')
    local UI=require('ui/uimanager')
    local tr=require('weread.lib.plugin_util').tr
    local ffi,socket=require('ffi'),require('socket')
    local parent=tonumber(ffi.C.getpid())
    local function pump(predicate)
        local deadline=socket.gettime()+18
        while not predicate() do
            assert(socket.gettime()<deadline,'offline downloads search deadline')
            UI:shiftScheduledTasksBy(-1e9);UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
        end
    end
    host:closeWeReadUI()
    local function request_bytes()
        local log=assert(io.open(evidence..'/requests.jsonl','rb'))
        local size=assert(log:seek('end'));log:close()
        return size
    end
    local original_requests=request_bytes()
    local db=host.library_db
    local original_browse=db:getProfileState(Browse.KEY) or Browse.new()
    local account=db:accountKey()
    assert(db:putProfileState(Browse.KEY,Browse.new()))
    Downloads.clearBrowsePosition()
    local settings=host.settings
    local files,native,connected,request=settings.download_books,host.nativeChapterCachePresent,host.isNetworkConnected,host.client.request
    local Cache=require('weread.lib.native_direct_cache')
    local list_books=Cache.list_books
    host.isNetworkConnected=function() return false end
    host.client.request=function() error('offline download searches made a network request') end
    settings.download_books=function(self)
        local rows=files(self)
        for index=1,512 do
            local id=tostring(961000+index)
            rows[id]={book_id=id,title=('00 离线压测书 %04d'):format(index),author='Synthetic Author',
                cached_full_book=path,_library_account_key=account}
        end
        rows['961002'].author='ＣＡＭＥＲＯＮ'
        rows['961003'].author=' cameron　'
        rows['961004'].author='Zed'
        rows['961005'].author='　'
        rows['961005'].authors='Aaron'
        rows['961006'].author=''
        return rows
    end
    Cache.list_books=function(book_settings,vid,known,current)
        assert(known==nil and tonumber(ffi.C.getpid())~=parent,'native inventory did not run once in the worker')
        local rows,complete=list_books(book_settings,vid,known,current)
        assert(complete)
        for index=2,512,2 do rows[#rows+1]={book_id=tostring(961000+index)} end
        return rows,complete
    end
    host.nativeChapterCachePresent=function() error('bulk inventory repeated a book directory lookup') end
    local match,slow,fail=Browse.match,true,false
    Browse.match=function(rows,query,normalize)
        if query~='' then
            assert(tonumber(ffi.C.getpid())~=parent,'large download matching ran in the interface')
            if slow then socket.sleep(.8) end
            if fail then error('synthetic matching failure') end
        end
        return match(rows,query,normalize)
    end
    local function ready()
        pump(function() return not host._download_library_job end)
        assert(host.shelf_view and host.shelf_view._discovery_tab=='downloads')
        return host.shelf_view
    end
    local function submit(view,query)
        view.on_search()
        local dialog=assert(view._shelf_popup)
        dialog:setInputText(query);dialog.buttons[1][2].callback()
    end
    local function filter(view,label)
        view.on_settings()
        local dialog=assert(view._shelf_popup)
        for _,buttons in ipairs(dialog.buttons) do
            if buttons[1].text==tr(label) then buttons[1].callback();break end
        end
        pump(function() return host.shelf_view~=view end)
        assert(not host._download_library_job,'copy filter rescanned files or rematched text')
        return host.shelf_view
    end
    Downloads.show(host)
    local initial=ready()
    assert(#initial.books>=512 and initial.page_count>2)
    submit(initial,'离线压测书')
    local job=assert(host._download_library_job)
    assert(job.search and job.worker.job.pid~=parent and not host.busy_message and host.shelf_view==initial)
    initial.on_page_changed(2)
    pump(function() return host.shelf_view~=initial end)
    local page_two=host.shelf_view
    local heartbeat=false;UI:nextTick(function() heartbeat=true end)
    pump(function() return heartbeat and host.busy_message~=nil end)
    assert(host._download_library_job==job and page_two.page==2,'pending search blocked paging')
    host.busy_message:onTapClose()
    assert(not host._download_library_job and host.shelf_view==page_two and not job.worker.job)

    slow=false
    submit(page_two,'离线压测书')
    local hits=ready()
    assert(#hits.books==512 and hits.books[1].bookId=='961001' and hits.books[512].bookId=='961512')
    local both=filter(hits,'Both download types')
    assert(#both.books==256 and both.books[1].bookId=='961002' and both.books[256].bookId=='961512')
    fail=true
    local info,message=host.showInfo
    host.showInfo=function(_,value) message=value end
    submit(both,'author 0512')
    assert(ready()==both and #both.books==256 and message==tr('Could not search downloaded books.'))
    host.showInfo=info
    fail=false
    submit(both,'author 0512')
    local exact=ready()
    assert(#exact.books==1 and exact.books[1].bookId=='961512')
    local capture=assert(exact._capture_download_return(exact))
    capture()
    local restored=host.shelf_view
    assert(restored~=exact and restored.title==exact.title and restored.books[1].bookId=='961512'
        and not host._download_library_job,'return rematched or dropped a saved download search')
    host:checkpointShelfBrowse()
    Downloads.clearBrowsePosition()
    Downloads.show(host)
    restored=ready()
    assert(restored.title==exact.title and #restored.books==1 and restored.books[1].bookId=='961512')

    slow=true
    submit(restored,'another search')
    local closing_job=assert(host._download_library_job)
    host:closeWeReadUI()
    assert(not host._download_library_job and not closing_job.worker.job and not host.shelf_view)
    Browse.match=match
    Cache.list_books=list_books

    local indexes=settings.get_book_indexes
    local progress_dir=evidence..'/download-progress-book'
    assert(require('weread.lib.book_store').save(settings,'961002',{
        book_id='961002',cache_dir=progress_dir,pending_upload_account=account,
        pending_upload_position={book_id='961002',percent=.8},
    }))
    settings.get_book_indexes=function(self)
        local current={}
        for id,index in pairs(indexes(self)) do current[id]=index end
        current['961002']={cache_dir=progress_dir}
        return current
    end
    assert(db:putShelfProgress({
        {book_id='961002',percent=51,fetched_at=1000},
        {book_id='961003',percent=0,exact_percent=0,fetched_at=1000},
        {book_id='961004',percent=70,exact_percent=70.7,fetched_at=1000},
        {book_id='961005',percent=70,exact_percent=70.7,fetched_at=1000},
        {book_id='961006',percent=0,fetched_at=1000},
        {book_id='961512',percent=95,fetched_at=1000},
    }))
    assert(db:putProfileState(Browse.KEY,Browse.new()));Downloads.clearBrowsePosition()
    Downloads.show(host)
    local progress_view=ready()
    submit(progress_view,'离线压测书')
    progress_view=ready()
    local local_progress=progress_view.books[2]
    assert(local_progress.bookId=='961002' and local_progress._shelf_progress_local and local_progress._shelf_progress_exact==.8,
        'the download list omitted the saved local progress')
    assert(progress_view:itemStatus(local_progress):find('<1%',1,true),'fractional progress did not appear in the download list')
    local function sort(view,label)
        view.on_settings()
        local settings_menu=assert(view._shelf_popup)
        local prefix=tr('Sort: %1'):gsub('%%1','')
        for _,buttons in ipairs(settings_menu.buttons) do
            if buttons[1].text:find(prefix,1,true)==1 then buttons[1].callback();break end
        end
        local menu=assert(view._shelf_popup)
        for _,buttons in ipairs(menu.buttons) do
            if buttons[1].text==tr(label) then
                buttons[1].callback()
                pump(function() return host.shelf_view~=view and not host._download_library_job end)
                return ready()
            end
        end
        error('download list is missing the requested sort: '..label)
    end
    local function expect_order(view,expected)
        for index,id in ipairs(expected) do assert(view.books[index].bookId==id,'unexpected cached progress order') end
    end
    Cache.list_books=function() error('sorting by author rescanned the download inventory') end
    progress_view=sort(progress_view,'Author A-Z')
    expect_order(progress_view,{'961005','961002','961003','961001'})
    assert(progress_view.books[511].bookId=='961004' and progress_view.books[512].bookId=='961006')
    progress_view=sort(progress_view,'Author Z-A')
    expect_order(progress_view,{'961004','961001'})
    assert(progress_view.books[509].bookId=='961002' and progress_view.books[510].bookId=='961003'
        and progress_view.books[511].bookId=='961005' and progress_view.books[512].bookId=='961006')
    Cache.list_books=list_books
    host:checkpointShelfBrowse();Downloads.clearBrowsePosition();Downloads.show(host)
    progress_view=ready()
    expect_order(progress_view,{'961004','961001'})
    assert(progress_view.title:find('离线压测书',1,true) and #progress_view.books==512)
    Cache.list_books=function() error('sorting by progress rescanned the download inventory') end
    progress_view=sort(progress_view,'Cached progress (highest first)')
    expect_order(progress_view,{'961512','961004','961005','961002','961003','961001','961006'})
    assert(progress_view.title:find('离线压测书',1,true) and #progress_view.books==512)
    assert(db:putShelfProgress({{book_id='961512',percent=3,fetched_at=1001}}))
    progress_view.on_page_changed(2)
    pump(function() return host.shelf_view~=progress_view end)
    progress_view=ready()
    expect_order(progress_view,{'961512','961004','961005','961002','961003'})
    progress_view=sort(progress_view,'Cached progress (lowest first)')
    expect_order(progress_view,{'961003','961002','961004','961005','961512','961001','961006'})
    Cache.list_books=list_books
    host:checkpointShelfBrowse();Downloads.clearBrowsePosition();Downloads.show(host)
    progress_view=ready()
    expect_order(progress_view,{'961003','961002','961512','961004','961005','961001','961006'})
    assert(progress_view.title:find('离线压测书',1,true))
    host:closeWeReadUI()
    settings.get_book_indexes=indexes

    local small_inventory=settings.download_books
    local large_count,padding=3200,('合成分类'):rep(130)
    assert(large_count * #padding > 4*1024*1024)
    settings.download_books=function()
        local rows={}
        for index=1,large_count do
            local id=tostring(970000+index)
            rows[id]={book_id=id,title=('ZZ 下载大书库 %04d'):format(index),author='Large library fixture',
                category=padding,cached_full_book=path,_library_account_key=account}
        end
        return rows
    end
    assert(db:putProfileState(Browse.KEY,Browse.new()));Downloads.clearBrowsePosition()
    message=nil
    host.showInfo=function(_,value) message=value end
    Downloads.show(host)
    pump(function() return not host._download_library_job end)
    assert(not message,message)
    host.showInfo=info
    local large=ready()
    assert(#large.books==large_count and large.books[large_count].bookId=='973200')
    local transfer=require('weread.lib.shelf_snapshot_transfer')
    local write=transfer.write
    local partial=evidence..'/large-downloads-partial'
    transfer.write=function(codec,snapshot,send,compression,native_decode,kind)
        assert(kind=='downloads' and tonumber(ffi.C.getpid())~=parent)
        local blocks=0
        return write(codec,snapshot,function(bytes)
            local sent=send(bytes)
            blocks=blocks+1
            if sent and blocks==3 then
                assert(assert(io.open(partial,'wb')):close())
                while true do socket.sleep(.1) end
            end
            return sent
        end,compression,native_decode,kind)
    end
    large.on_refresh(large:getBrowsePosition())
    local loading=assert(host._download_library_job)
    local refresh_heartbeat=false;UI:nextTick(function() refresh_heartbeat=true end)
    pump(function()
        local marker=io.open(partial,'rb')
        if marker then marker:close();return refresh_heartbeat and host.busy_message~=nil end
    end)
    assert(host.shelf_view==large and loading.worker.job,'partial transfer replaced the download list')
    host.busy_message:onTapClose()
    assert(host.shelf_view==large and not host._download_library_job and not loading.worker.job)
    transfer.write=write;assert(os.remove(partial))
    large.on_page_changed(large.page_count)
    pump(function() return host.shelf_view~=large end)
    local last=host.shelf_view
    local visible=last:getVisibleBooks()
    assert(last.page==large.page_count and visible[#visible].bookId=='973200')
    submit(last,'下载大书库 3200')
    local tail=ready()
    assert(#tail.books==1 and tail.books[1].bookId=='973200' and tail.books[1].category==padding)
    host:checkpointShelfBrowse();Downloads.clearBrowsePosition();Downloads.show(host)
    local reopened=ready()
    assert(#reopened.books==1 and reopened.books[1].bookId=='973200' and reopened.title==tail.title)
    host:closeWeReadUI()
    settings.download_books=small_inventory

    local scope=assert(settings:get_auth_scope())
    local digest=require('weread.lib.crypto').sha256_hex
    local function current() return settings:auth_scope_matches(scope) end
    local html='<p>Verified local download inventory.</p>'
    local paths={}
    local function publish(id,title)
        local chapter_path=assert(Cache.publish(settings,scope.vid,{book_id=id,title=title,author='Local author'},
            {chapterUid='1',chapterIdx=1,title='Chapter 1'},{book_id=id,chapter_uid='1',book_version=1,
                catalog_sha256=digest('downloaded catalog'),reading_catalog_sha256=digest('downloaded catalog'),
                source_sha256=digest(html),source_channel='eink',coordinate_source_authoritative=false,
                missing_images=0,xhtml=html,css='',assets={}},current)).path
        paths[#paths+1]=chapter_path
        return chapter_path
    end
    local off_shelf={'962001','962002','962003','962004'}
    local native_ids={'961002',unpack(off_shelf)}
    for _,id in ipairs(native_ids) do
        publish(id,'Local book '..id)
    end
    local book_dir=assert(Cache.book_directory(settings,scope.vid,'961002'))
    local account_dir,book_hash=book_dir:match('^(.*)/([^/]+)$')
    assert(os.remove(account_dir..'/.native-presence-'..book_hash))
    assert(not Cache.present(settings,scope.vid,'961002'))
    assert(db:putProfileState(Browse.KEY,Browse.new()));Downloads.clearBrowsePosition()
    local book_metadata=Cache.book_metadata
    local missing_title=off_shelf[#off_shelf]
    Cache.book_metadata=function(book_settings,vid,entry,current_check)
        if entry.book_id~=missing_title then return book_metadata(book_settings,vid,entry,current_check) end
    end
    local function check_inventory()
        Downloads.show(host)
        local view=ready()
        local by_id={}
        for _,row in ipairs(view.books) do assert(not by_id[row.bookId]);by_id[row.bookId]=row end
        assert(by_id['961002']._download_eink and by_id['961002']._download_standard)
        for _,id in ipairs(off_shelf) do
            local title=id==missing_title and require('weread.lib.plugin_util').T(tr('Book ID: %1'),id) or 'Local book '..id
            assert(by_id[id]._download_eink and not by_id[id]._download_standard and by_id[id].title==title)
        end
    end
    check_inventory()
    assert(Cache.present(settings,scope.vid,'961002'),'inventory did not repair the missing presence marker')
    host.nativeChapterCachePresent=native
    local max_books=Cache.MAX_BOOKS
    Cache.MAX_BOOKS=#off_shelf
    local rows,complete=list_books(settings,scope.vid,nil,current)
    assert(not complete and #rows==0,'excess account directories produced a partial inventory')
    check_inventory()
    Cache.MAX_BOOKS=max_books
    Cache.book_metadata=book_metadata
    local foreign,foreign_complete=list_books(settings,'12345678',nil,function() return true end)
    assert(foreign_complete and #foreign==0,'native inventory crossed account directories')
    local cancelled,cancelled_complete=list_books(settings,scope.vid,nil,function() return false end)
    assert(not cancelled_complete and #cancelled==0,'stale native inventory returned cached books')
    for index=1,34 do
        local id=tostring(962100+index)
        local chapter_path=publish(id,'Inventory recovery '..id)
        assert(os.remove(chapter_path:gsub('/[^/]+$','/entry.txt')))
        if index==34 then assert(os.remove(chapter_path:gsub('/[^/]+$','/receipt.txt'))) end
    end
    Downloads.show(host)
    local limited=ready()
    submit(limited,'Inventory recovery')
    limited=ready()
    assert(#limited.books==32,'first scan did not stop at the recovery budget')
    local label=tr('Check more downloads')
    local function continuation(view)
        for _,item in ipairs(view.actions or {}) do
            if item.text==label then return item.callback end
        end
    end
    assert(continuation(limited),'download list silently omitted recoverable books')
    limited.on_page_changed(2)
    pump(function() return host.shelf_view~=limited end)
    limited=host.shelf_view
    local anchor=assert(limited:getVisibleBooks()[1]).bookId
    local check_more=assert(continuation(limited))
    check_more()
    pump(function() return host.shelf_view~=limited and not host._download_library_job end)
    local completed=ready()
    assert(#completed.books==33 and completed.title:find('Inventory recovery',1,true)
        and not continuation(completed),'continued inspection did not preserve search or finish inventory')
    local on_page=false
    for _,book in ipairs(completed:getVisibleBooks()) do if book.bookId==anchor then on_page=true end end
    assert(on_page,'continued inspection lost the previously visible book')
    for _,book in ipairs(completed.books) do assert(book.bookId~='962134','unproven download became visible') end
    check_more()
    assert(host.shelf_view==completed and not host._download_library_job,'an old view restarted the inventory')
    for _,file in ipairs(paths) do assert(os.remove(file)) end
    host:closeWeReadUI()
    assert(request_bytes()==original_requests,'offline download search reached the mock service')
    settings.download_books=files
    host.isNetworkConnected,host.client.request=connected,request
    assert(db:putProfileState(Browse.KEY,original_browse))
    Downloads.clearBrowsePosition()
    local report=assert(io.open(evidence..'/download-search.json','wb'))
    report:write(host.client:json_encode{result='PASS',synthetic_only=true,matches=512,both=256,
        worker=true,heartbeat=true,cancel_preserved_page=true,failed_search_preserved_results=true,
        return_reused_results=true,offline_reopen=true,close_stopped_search=true,network_requests=0,
        offline_author_sort_both_directions=true,reopened_author_sort=true,
        bulk_inventory=true,over_limit_fallback=true,presence_repaired=true,foreign_account_empty=true,
        large_inventory=large_count,reopened_large_search=true,partial_inventory_cancelled=true})
    report:close()
    print('PASS: cancellable download search in child, paging, copy filters, return and offline reopen')
end
