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
    host.isNetworkConnected=function() return false end
    host.client.request=function() error('offline download searches made a network request') end
    settings.download_books=function(self)
        local rows=files(self)
        for index=1,512 do
            local id=tostring(961000+index)
            rows[id]={book_id=id,title=('00 离线压测书 %04d'):format(index),author='Synthetic Author',
                cached_full_book=path,_library_account_key=account}
        end
        return rows
    end
    host.nativeChapterCachePresent=function(self,id,...)
        local number=tonumber(id)
        if number and number>961000 and number<=961512 then return number%2==0 end
        return native(self,id,...)
    end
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
    assert(request_bytes()==original_requests,'offline download search reached the mock service')
    Browse.match=match
    settings.download_books,host.nativeChapterCachePresent=files,native
    host.isNetworkConnected,host.client.request=connected,request
    assert(db:putProfileState(Browse.KEY,original_browse))
    Downloads.clearBrowsePosition()
    local report=assert(io.open(evidence..'/download-search.json','wb'))
    report:write(host.client:json_encode{result='PASS',synthetic_only=true,matches=512,both=256,
        worker=true,heartbeat=true,cancel_preserved_page=true,failed_search_preserved_results=true,
        return_reused_results=true,offline_reopen=true,close_stopped_search=true,network_requests=0})
    report:close()
    print('PASS: cancellable download search in child, paging, copy filters, return and offline reopen')
end
