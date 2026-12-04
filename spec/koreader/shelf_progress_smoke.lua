-- Actual async worker, HTTP, SQLite and native home/shelf rendering.
-- Invoked only by the isolated synthetic discovery fixture.
return function(plugin, flush_tasks, evidence, paint, wait_progress)
    local UIManager=require("ui/uimanager")
    local Screen=require("device").screen
    local http,ltn12=require("socket.http"),require("ltn12")
    local settings,client=plugin.settings,plugin.client
    local endpoint=settings.mock_endpoint
    local old_key,old_cookies=settings:get("api_key"),settings:get("cookies")
    local old_shelf=client:json_encode(settings:get("shelf"))
    local account=plugin.library_db:accountKey()
    local function mock_state()
        local chunks={}
        local _,code=http.request{url=endpoint.."/__state",proxy=endpoint,sink=ltn12.sink.table(chunks)}
        assert(code==200)
        return client:json_decode(table.concat(chunks))
    end
    local function count(path,api)
        local total=0
        for _,request in ipairs(mock_state().totals) do
            if request.path==path and (not api or request.api==api) then total=total+request.count end
        end
        return total
    end
    local function active(path)
        for url in pairs(mock_state().active_requests) do if url:find(path,1,true) then return true end end
        return false
    end
    local function control(value)
        local body=client:json_encode(value)
        local _,code=http.request{url=endpoint.."/__control",proxy=endpoint,method="POST",
            headers={["content-type"]="application/json",["content-length"]=#body},
            source=ltn12.source.string(body),sink=ltn12.sink.null()}
        assert(code==200)
    end
    local function expires(books)
        local values={}
        for _,book in ipairs(books) do values[#values+1]={book_id=book.bookId,percent=9,fetched_at=0} end
        assert(plugin.library_db:putShelfProgress(values))
    end
    local function refresh(books)
        local snapshots=plugin:prepareShelfProgress(books)
        plugin:refreshVisibleShelfProgress(plugin.shelf_view,books,snapshots,{force=true})
        wait_progress()
    end
    local function progress(id) return plugin.library_db:getShelfProgress({id})[id] end
    plugin:closeWeReadUI()
    settings:update_auth({api_key="",cookies={wr_vid="900000",wr_skey="synthetic-web-progress"}},{replace_cookies=true})
    local shelf=settings:get("shelf")
    shelf.view_mode="cover";shelf.paginated=true;shelf.sort_order="default"
    settings:set("shelf",shelf);settings:flush()
    local books=plugin.library_db:getShelf()
    local seed=books[1].bookId
    expires(books)
    local gateway=count("/api/agent/gateway","/book/getprogress")
    local writes=count("/web/book/read")
    local before=count("/web/book/getProgress")
    plugin:showBookshelf(false)
    wait_progress()
    local visible=plugin.shelf_view:getVisibleBooks()
    assert(count("/api/agent/gateway","/book/getprogress")==gateway,"keyless display contacted gateway")
    assert(count("/web/book/getProgress")-before==#visible,"display fetched invisible shelf books")
    for _,book in ipairs(visible) do
        local snapshot=assert(progress(book.bookId))
        assert(snapshot.source=="web" and snapshot.fetched_at>0,"visible Web progress missing from SQLite")
    end
    assert(progress(seed).percent==37 and plugin.shelf_view.books[1]._shelf_progress==83
        and plugin.shelf_view.books[1]._shelf_progress_local,"cloud display replaced pending local progress")
    local local_label=require('weread.lib.shelf_progress').label(83,true)
    local function assert_local_badge(cell)
        assert(cell._progress_badge_text==local_label,'local progress was shown as a cloud percentage')
        local labels=assert(cell._progress_badge_labels)
        if #labels==1 then assert(labels[1].text==local_label and not labels[1].max_width,'local progress was truncated')
        else
            assert(#labels==2 and labels[1].text==require('weread.lib.i18n').tr('Local') and labels[2].text=='83%',
                'compact local badge lost its source or percentage')
            assert(not labels[1].max_width and not labels[2].max_width,'compact local badge was truncated')
        end
        assert(cell._progress_badge:getSize().w<=cell.width,'local progress badge exceeds the cover')
    end
    assert_local_badge(plugin.shelf_view._item_rows[1])
    paint("web-shelf-progress-cover")
    do
        local connected,dns=plugin.isNetworkConnected,plugin.isNetworkOnline
        local view=plugin.shelf_view
        local saved=assert(progress(seed))
        control{match='/web/book/getProgress',times=0,delay=1.0}
        plugin.isNetworkOnline=function() error('visible progress used a synchronous Internet check') end
        plugin:refreshVisibleShelfProgress(view,visible,plugin:prepareShelfProgress(visible),{force=true,
            on_redraw=function() error('disconnected progress redrew the page') end})
        local socket=require('socket')
        local until_time=socket.gettime()+5
        while not active('/web/book/getProgress') do
            assert(socket.gettime()<until_time);flush_tasks();socket.sleep(.01)
        end
        plugin.isNetworkConnected=function() return false end
        plugin:onNetworkDisconnected()
        assert(not plugin.shelf_progress_context and plugin.shelf_view==view and view.books[1]._shelf_progress==83,
            'disconnect lost the visible shelf or the pending progress badge')
        wait_progress()
        while active('/web/book/getProgress') do
            assert(socket.gettime()<until_time);socket.sleep(.01)
        end
        assert(progress(seed).fetched_at==saved.fetched_at and progress(seed).percent==saved.percent)
        plugin.isNetworkConnected,plugin.isNetworkOnline=connected,dns
        control{match='',times=0,delay=0}
    end
    before=count("/web/book/getProgress")
    plugin.shelf_view.on_page_changed(2)
    wait_progress()
    assert(count("/web/book/getProgress")>before,"second keyless page did not refresh")
    plugin.shelf_view.on_page_changed(1)
    plugin.isNetworkOnline=function() return false end
    plugin.shelf_view.on_display_change("view_mode","list")
    assert(plugin.shelf_view:itemStatus(plugin.shelf_view.books[1]):find(local_label,1,true),"offline list did not identify local progress")
    paint("web-shelf-progress-list")
    plugin.isNetworkOnline=function() return true end
    plugin:closeWeReadUI()
    shelf = settings:get("shelf")
    shelf.sort_order = "progress_desc"
    settings:set("shelf", shelf)
    before = count("/web/book/getProgress")
    plugin:showShelfView("books", seed)
    wait_progress()
    assert(#plugin.shelf_view.books == 1 and plugin.shelf_view.books[1].bookId == seed
        and count("/web/book/getProgress") == before, "progress search refetched a fresh visible snapshot")
    expires({books[1]})
    plugin:showShelfView("books", seed)
    wait_progress()
    assert(count("/web/book/getProgress") == before + 1 and progress(seed).percent == 37
        and plugin.shelf_view.books[1]._shelf_progress == 83, "progress search fetched other books or lost local progress")
    local unchanged=assert(progress(seed));unchanged.fetched_at=0
    assert(plugin.library_db:putShelfProgress({unchanged}))
    before=count("/web/book/getProgress")
    plugin:showShelfView("books",seed)
    local opened_shelf=plugin.shelf_view
    wait_progress()
    assert(count("/web/book/getProgress")==before+1 and progress(seed).fetched_at>0,
        'unchanged progress did not refresh its cached timestamp')
    assert(plugin.shelf_view==opened_shelf,'unchanged progress rebuilt the bookshelf')
    shelf.sort_order = "default"
    settings:set("shelf", shelf)
    plugin:closeWeReadUI()
    shelf.paginated = false
    settings:set("shelf", shelf)
    expires(books)
    before = count("/web/book/getProgress")
    plugin:showBookshelf(false)
    wait_progress()
    local list = assert(plugin.shelf_view)
    local first_screen = {}
    local visible_books = list:getVisibleBooks()
    for _, book in ipairs(visible_books) do first_screen[book.bookId] = true end
    assert(not list.paged and count("/web/book/getProgress") == before + #visible_books,
        "continuous shelf fetched more than the first viewport")
    local snapshots=list:prepareVisibleStatus(visible_books)
    local visible_id=visible_books[2].bookId
    snapshots[visible_id].fetched_at=0
    before=count("/web/book/getProgress")
    plugin:refreshVisibleShelfProgress(list,visible_books,snapshots,{
        on_redraw=function() error('unchanged progress rebuilt the continuous shelf') end,
    })
    wait_progress()
    assert(count("/web/book/getProgress")==before+1 and list:prepareVisibleStatus()[visible_id].fetched_at>0,
        'unchanged progress did not renew the visible list expiry')
    list.scroll:_scrollBy(0, list._item_rows[1]:getSize().h + 1)
    UIManager:forceRePaint()
    local entered = 0
    for _, book in ipairs(list:getVisibleBooks()) do
        if not first_screen[book.bookId] then entered = entered + 1 end
    end
    require("socket").sleep(0.35)
    wait_progress()
    assert(entered > 0 and count("/web/book/getProgress") == before + 1 + entered,
        "scrolling repeated a fresh visible progress request or missed a new row")
    shelf.paginated = true
    settings:set("shelf", shelf)
    plugin:closeWeReadUI()
    expires({books[1]})
    plugin:showHome()
    -- These checks target the first recent book. The home page may have
    -- restored a different viewport from the earlier navigation fixture.
    if plugin.shelf_view.page~=1 then plugin.shelf_view.on_page_changed(1) end
    wait_progress()
    assert(progress(seed).source=="web" and progress(seed).percent==37,"keyless home did not refresh")
    assert(plugin.shelf_view.books[1]._shelf_progress==83,"keyless home lost pending location")
    assert_local_badge(plugin.shelf_view._item_rows[1])
    unchanged=assert(progress(seed));unchanged.fetched_at=0
    assert(plugin.library_db:putShelfProgress({unchanged}))
    before=count("/web/book/getProgress")
    plugin:showHome()
    local opened_home=plugin.shelf_view
    wait_progress()
    assert(count("/web/book/getProgress")==before+1 and progress(seed).fetched_at>0,
        'unchanged home progress did not refresh its cached timestamp')
    assert(plugin.shelf_view==opened_home,'unchanged progress rebuilt the home page')
    UIManager:forceRePaint();Screen:shot(evidence.."/web-home-progress.png")
    local selected={{bookId=seed},{bookId=books[2].bookId}}
    settings:set("api_key","synthetic-invalid-key");settings:flush()
    control{match="/book/getprogress",times=1,status=503,delay=0}
    before=count("/web/book/getProgress")
    refresh(selected)
    assert(count("/api/agent/gateway","/book/getprogress")==gateway+1
        and count("/web/book/getProgress")==before+#selected and progress(seed).source=="web",
        "gateway failure repeated or did not fall back to Web")
    settings:set("api_key","");settings:flush()
    control{match="/web/book/getProgress",times=1,status=429,delay=0}
    local cached=client:json_encode(progress(seed))
    before=count("/web/book/getProgress")
    refresh(selected)
    assert(count("/web/book/getProgress")==before+1 and client:json_encode(progress(seed))==cached,
        "rate failure flooded remaining books or replaced cache")
    refresh(selected)
    assert(count("/web/book/getProgress")==before+1,"backoff repeated a failed session immediately")
    settings:update_auth({cookies={wr_vid="900000",wr_skey="synthetic-fresh-progress"}},{replace_cookies=true})
    refresh(selected)
    assert(count("/web/book/getProgress")==before+1+#selected,"new access inherited an old failure backoff")
    control{match="/web/book/getProgress",times=0,delay=0.5}
    cached=client:json_encode(progress(seed))
    plugin:refreshVisibleShelfProgress(plugin.shelf_view,{books[1]},plugin:prepareShelfProgress({books[1]}),{force=true})
    require("socket").sleep(0.1)
    settings:update_auth({cookies={wr_vid="900000",wr_skey="synthetic-raced-progress"}},{replace_cookies=true})
    wait_progress()
    assert(client:json_encode(progress(seed))==cached,"old child wrote progress after Cookie replacement")
    local saved=settings:get("books",{})[seed]
    assert(saved.pending_upload_position.percent==83 and saved.chapter_uid==99
        and plugin.library_db:accountKey()==account and count("/web/book/read")==writes,
        "display refresh changed reading state, owner or server progress")
    control{match="",times=0,delay=0}
    plugin:closeWeReadUI()
    -- Exercise the display-only CB_ route with the actual worker and SQLite.
    local cb={bookId='CB_SyntheticDisplay',title='CB 编号合成书籍',author='合成作者'}
    shelf=settings:get('shelf');shelf.view_mode='cover';settings:set('shelf',shelf)
    settings:set('api_key','synthetic-valid-key');settings:flush()
    local cb_before,gateway_before=count('/web/book/getProgress'),count('/api/agent/gateway','/book/getprogress')
    plugin:showShelfView('books',nil,nil,{page=1,refresh_progress=true,
        prepared_shelf={books={cb,books[1]},accounts={}}})
    wait_progress()
    assert(count('/web/book/getProgress')==cb_before+1
        and count('/api/agent/gateway','/book/getprogress')==gateway_before+1,'mixed CB/numeric batch used the wrong channels')
    assert(progress(cb.bookId).percent==0 and progress(cb.bookId).source=='web'
        and cb._shelf_progress==0,'CB display was not persisted or rendered')
    assert(progress(seed).source=='gateway','CB read changed the ordinary-book route')
    paint('cb-shelf-progress-web')
    cb_before,gateway_before=count('/web/book/getProgress'),count('/api/agent/gateway','/book/getprogress')
    plugin.isNetworkOnline=function() return false end
    plugin.shelf_view.on_display_change('view_mode','list')
    assert(plugin.shelf_view:itemStatus(cb):find('0%%') and count('/web/book/getProgress')==cb_before
        and count('/api/agent/gateway','/book/getprogress')==gateway_before,'offline CB list lost its cache or contacted HTTP')
    paint('cb-shelf-progress-offline')
    plugin.isNetworkOnline=function() return true end
    plugin:closeWeReadUI()
    settings:update_auth({cookies={},api_key='synthetic-valid-key'},{replace_cookies=true})
    local unknown={bookId='CB_SyntheticUnknown',title='未授权的 CB 合成书籍',author='合成作者'}
    plugin:showShelfView('books',nil,nil,{page=1,refresh_progress=true,
        prepared_shelf={books={unknown,books[1]},accounts={}}})
    wait_progress()
    assert(count('/web/book/getProgress')==cb_before
        and count('/api/agent/gateway','/book/getprogress')==gateway_before+1,
        'gateway-only visible batch sent CB or blocked its ordinary book')
    assert(unknown._shelf_progress==nil and not progress(unknown.bookId),'missing CB Web access invented a cloud percentage')
    assert(count('/web/book/read')==writes,'CB display changed reading state')
    paint('cb-shelf-progress-gateway-only')
    local report=assert(io.open(evidence..'/cb-shelf-progress.json','wb'))
    assert(report:write(client:json_encode({mixed_channels_verified=true,cb_snapshot_source_web=true,
        sqlite_display_verified=true,offline_cached_list_zero_requests=true,gateway_only_cb_skipped=true,
        ordinary_gateway_continued=true,unavailable_progress_not_invented=true,reading_writes_unchanged=true})))
    assert(report:close())
    local bulk_smoke=dofile(assert(debug.getinfo(1,'S').source:match('^@(.*/)'))..'shelf_progress_all_smoke.lua')
    bulk_smoke(plugin,books,count,control,wait_progress,evidence,cb,active)
    settings:update_auth({api_key="",cookies={wr_vid="900000",wr_skey="synthetic-web-progress"}},{replace_cookies=true})

    local a={bookId='990701',title='合成进度回填',finishReading=0,secret=1}
    local b={bookId='990702',title='合成稳定进度',finishReading=0}
    local grid_books={a,b}
    local BB=require('ffi/blitbuffer')
    local cover_cache=plugin:getShelfCoverCache()
    a.cover='https://cover.example.invalid/region-progress.png'
    assert(cover_cache:_ensureDir())
    local cover=BB.new(96,144,BB.TYPE_BB8)
    cover:fill(BB.COLOR_GRAY)
    cover:paintRect(48,24,40,120,BB.COLOR_BLACK)
    cover:writePNG(cover_cache.dir..'/'..cover_cache:key(a)..'.thumb.png')
    cover:free()
    local function reset_grid_progress()
        assert(plugin.library_db:putShelfProgress({
            {book_id=a.bookId,percent=91,exact_percent=91,fetched_at=0},
            {book_id=b.bookId,percent=55,exact_percent=55,fetched_at=os.time()},
        }))
    end
    local function same_region(actual,expected)
        return actual and expected and actual.x==expected.x and actual.y==expected.y
            and actual.w==expected.w and actual.h==expected.h
    end
    local function assert_pixels(view,initial,dirty)
        assert(Screen.bb:getBpp()==8,'expected the grayscale emulator framebuffer')
        UIManager:forceRePaint()
        local partial=BB.tostring(Screen.bb)
        local stride=tonumber(Screen.bb.stride)
        local first,last=dirty.y*stride,(dirty.y+dirty.h)*stride+1
        assert(initial:sub(1,first)==partial:sub(1,first) and initial:sub(last)==partial:sub(last),
            'progress repaint changed pixels above or below the requested region')
        for y=dirty.y,dirty.y+dirty.h-1 do
            local start=y*stride
            local left,right=start+dirty.x,start+dirty.x+dirty.w+1
            assert(initial:sub(start+1,left)==partial:sub(start+1,left)
                and initial:sub(right,start+stride)==partial:sub(right,start+stride),
                'progress repaint changed pixels beside the requested region')
        end
        UIManager:setDirty(view,'ui',view.dimen);UIManager:forceRePaint()
        assert(partial==BB.tostring(Screen.bb),'progress repaint pixels differed from a full repaint')
    end
    local function watch_grid_repaint(view,update)
        UIManager:forceRePaint()
        local initial=BB.tostring(Screen.bb)
        local first,second=view._item_rows[1],view._item_rows[2]
        local old_region=first._progress_badge and first._progress_badge.dimen:copy()
        local other_badge=second._progress_badge
        local repaint,set_dirty=UIManager.widgetRepaint,UIManager.setDirty
        local cells,regions=0,{}
        UIManager.widgetRepaint=function(ui,widget,...)
            if widget==first.frame or widget==second.frame then cells=cells+1 end
            return repaint(ui,widget,...)
        end
        UIManager.setDirty=function(ui,widget,mode,region,...)
            if not widget and mode=='ui' and region then regions[#regions+1]=region end
            return set_dirty(ui,widget,mode,region,...)
        end
        local ok,changed_focus=pcall(update,first)
        UIManager.widgetRepaint,UIManager.setDirty=repaint,set_dirty
        assert(ok,changed_focus)
        assert(plugin.shelf_view==view and cells==1 and #regions==1 and second._progress_badge==other_badge,
            'progress completion rebuilt the grid or repainted another card')
        local after=first._progress_badge and first._progress_badge.dimen
        local expected=changed_focus and first.frame.dimen
            or old_region and after and old_region:combine(after) or old_region or after
        assert(same_region(regions[1],expected),'progress dirty region missed part of the old or new badge')
        assert_pixels(view,initial,regions[1])
        return regions[1]
    end
    local function check_badge_repaint(view, gets)
        local first,second=view._item_rows[1],view._item_rows[2]
        assert(first._progress_badge_text=='91%' and first._has_private_badge and first._has_cover
            and second._progress_badge_text=='55%')
        local old_badge=first._progress_badge
        local region=watch_grid_repaint(view,function() wait_progress() end)
        assert(count('/web/book/getProgress')==gets+1 and first._progress_badge~=old_badge
            and first._progress_badge_text=='0%' and first._has_private_badge,'progress update lost a badge or repeated a request')
        local dimen=first.frame.dimen
        assert(region.w*region.h<dimen.w*dimen.h,'a badge-only update refreshed its entire card')
        return {w=region.w,h=region.h,card_w=dimen.w,card_h=dimen.h}
    end
    local function check_badge_transitions(view)
        for _,transition in ipairs({
            {},                         -- remove the badge and reveal its cover
            {progress=91},              -- add it on the restored backing pixels
            {estimate=77.5},            -- replace cloud progress with a local estimate
            {progress=10,focus=true},   -- pending focus change requires the full card
            {progress=55},              -- unchanged focus still uses the badge region
            {focus=false},              -- remove the badge and clear cell inversion
        }) do
            watch_grid_repaint(view,function(cell)
                local changed_focus=transition.focus~=nil and (not not cell.frame.invert)~=transition.focus
                if transition.focus~=nil then
                    if transition.focus then cell:onFocus() else cell:onUnfocus() end
                end
                assert(view:refreshVisibleProgress(function()
                    cell.book._shelf_progress=transition.progress
                    cell.book._shelf_progress_exact=transition.progress
                    cell.book._shelf_progress_local=false
                    cell.book._shelf_native_estimate=transition.estimate
                    return {}
                end))
                return changed_focus
            end)
        end
    end
    shelf=settings:get('shelf');shelf.view_mode='cover';shelf.paginated=true;shelf.sort_order='default'
    settings:set('shelf',shelf)
    plugin:applyShelfSnapshot(grid_books,{})
    local old_filters=plugin.shelf_filters;plugin.shelf_filters={}
    reset_grid_progress()
    local gets=count('/web/book/getProgress')
    plugin:showShelfView('books')
    local shelf_region=check_badge_repaint(plugin.shelf_view,gets)
    check_badge_transitions(plugin.shelf_view)
    plugin:closeWeReadUI()
    reset_grid_progress()
    local home=plugin:homePreferences();home.view_mode='cover'
    gets=count('/web/book/getProgress')
    plugin:showDiscoveryPage('home',grid_books,{title='合成进度验证',home=home})
    plugin:stopHomeStatusTimer()
    local home_region=check_badge_repaint(plugin.shelf_view,gets)
    plugin:closeWeReadUI()

    reset_grid_progress()
    shelf.sort_order='progress_desc';settings:set('shelf',shelf)
    gets=count('/web/book/getProgress')
    plugin:showShelfView('books')
    local sorted=plugin.shelf_view
    assert(sorted.books[1]==a)
    check_badge_repaint(sorted,gets)
    assert(sorted.books[1]==a and sorted.books[2]==b,'background progress reordered the open shelf')
    plugin:showShelfView('books',nil,sorted)
    assert(plugin.shelf_view.books[1]==b and plugin.shelf_view.books[2]==a,
        'reopened shelf did not sort by the saved percentage')
    local previous=plugin.shelf_view
    reset_grid_progress()
    shelf.sort_order='default';settings:set('shelf',shelf)
    plugin.shelf_filters={reading='progress_active'}
    plugin:showShelfView('books',nil,previous)
    local filtered=plugin.shelf_view
    assert(#filtered.books==2)
    wait_progress()
    assert(plugin.shelf_view~=filtered and #plugin.shelf_view.books==1 and plugin.shelf_view.books[1]==b,
        'shelf progress filter retained a book at zero')
    assert(count('/web/book/read')==writes,'visible progress sent a reading write')
    local grid_report=assert(io.open(evidence..'/shelf-progress-repaint.json','wb'))
    assert(grid_report:write(client:json_encode({shelf=shelf_region,home=home_region,pixels_equal=true,
        stable_order=true,sorted_on_reopen=true,filtered_again=true,reading_writes=0})))
    assert(grid_report:close())

    local function check_list_repaint(view, requests_before, clipped, without_buffer)
        UIManager:forceRePaint()
        local initial_pixels=BB.tostring(Screen.bb)
        local row,other=view._item_rows[1],view._item_rows[2]
        assert(row.status:find(without_buffer and '0%%' or '91%%') and other.status:find('55%%'))
        local old_frame,other_frame=row.frame,other.frame
        local offset,focus=view:getScrollOffset(),view:getFocusItem()
        local expected=old_frame.dimen:copy()
        if clipped then
            local viewport=view.scroll.dimen
            assert(view.scroll._is_scrollable and expected.y<viewport.y and offset.y>0,'expected a clipped top row')
            expected=expected:intersect(require('ui/geometry'):new{
                x=viewport.x,y=viewport.y,w=view.scroll._crop_w,h=view.scroll._crop_h,
            })
        end
        local repaint,set_dirty=UIManager.widgetRepaint,UIManager.setDirty
        local refresh_visible,paint_other=view.refreshVisibleProgress,other_frame.paintTo
        local repainting=false
        local cell_paints,scroll_paints,other_paints,regions=0,0,0,{}
        view.refreshVisibleProgress=function(self,...)
            repainting=true
            local result=refresh_visible(self,...)
            repainting=false
            return result
        end
        other_frame.paintTo=function(frame,...)
            if repainting then other_paints=other_paints+1 end
            return paint_other(frame,...)
        end
        UIManager.widgetRepaint=function(ui,widget,...)
            if repainting then
                if widget==view.scroll then scroll_paints=scroll_paints+1 end
                if widget==row.frame then cell_paints=cell_paints+1 end
            end
            return repaint(ui,widget,...)
        end
        UIManager.setDirty=function(ui,widget,mode,region,...)
            if repainting and not widget and mode=='ui' and region then regions[#regions+1]=region end
            return set_dirty(ui,widget,mode,region,...)
        end
        local ok,failure=pcall(function()
            if not without_buffer then wait_progress();return end
            view.scroll._bb:free()
            view.scroll._bb=nil
            assert(plugin.library_db:putShelfProgress({
                {book_id=row.book.bookId,percent=91,exact_percent=91,fetched_at=os.time()},
            }))
            assert(view:refreshVisibleProgress())
        end)
        UIManager.widgetRepaint,UIManager.setDirty=repaint,set_dirty
        view.refreshVisibleProgress,other_frame.paintTo=refresh_visible,paint_other
        assert(ok,failure)
        assert(plugin.shelf_view==view and row==view._item_rows[1] and row.frame~=old_frame
            and row.status:find(without_buffer and '91%%' or '0%%') and other.frame==other_frame and #regions==1,
            'list progress replaced the page or repainted the wrong content')
        assert(view:getScrollOffset().y==offset.y and view:getFocusItem()==focus and row.frame.invert,
            'list progress lost the scroll offset or focus')
        assert(cell_paints==(clipped and 0 or 1) and scroll_paints==(without_buffer and 1 or 0)
            and (without_buffer and other_paints>0 or not without_buffer and other_paints==0),
            ('unexpected progress paint counts (row=%d, viewport=%d, neighbor=%d)'):format(
                cell_paints,scroll_paints,other_paints))
        local dirty=regions[1]
        assert(same_region(dirty,expected) and count('/web/book/getProgress')==requests_before+(without_buffer and 0 or 1),
            'list progress escaped the visible row or repeated a request')
        assert_pixels(view,initial_pixels,dirty)
        return {w=dirty.w,h=dirty.h,scroll_y=offset.y,viewport_paints=scroll_paints,unaffected_row_paints=other_paints}
    end

    local Device=require('device')
    local Focus=require('ui/widget/focusmanager')
    local has_dpad=Device.hasDPad
    Device.hasDPad=function() return true end
    local function focus_first(view)
        view:moveFocusTo(1, view._first_item_focus_row, Focus.FORCED_FOCUS)
        assert(view:getFocusItem()==view._item_rows[1],'list did not focus the first row')
    end
    plugin:closeWeReadUI()
    plugin.shelf_filters={}
    shelf.view_mode='list';shelf.paginated=true;settings:set('shelf',shelf)
    reset_grid_progress()
    gets=count('/web/book/getProgress')
    plugin:showShelfView('books')
    focus_first(plugin.shelf_view)
    local list_page=check_list_repaint(plugin.shelf_view,gets,false)
    plugin:closeWeReadUI()
    reset_grid_progress()
    home.view_mode='list'
    gets=count('/web/book/getProgress')
    plugin:showDiscoveryPage('home',grid_books,{title='合成文字进度',home=home})
    plugin:stopHomeStatusTimer()
    focus_first(plugin.shelf_view)
    local home_list=check_list_repaint(plugin.shelf_view,gets,false)
    plugin:closeWeReadUI()

    local scroll_books={a,b}
    local recent={{book_id=a.bookId,percent=91,exact_percent=91,fetched_at=os.time()},
        {book_id=b.bookId,percent=55,exact_percent=55,fetched_at=os.time()}}
    for i=3,64 do
        local id=tostring(991000+i)
        scroll_books[i]={bookId=id,title='连续书架合成测试'..i}
        recent[i]={book_id=id,percent=42,exact_percent=42,fetched_at=os.time()}
    end
    assert(plugin.library_db:putShelfProgress(recent))
    plugin:applyShelfSnapshot(scroll_books,{})
    shelf.paginated=false;settings:set('shelf',shelf)
    plugin:showShelfView('books')
    local scrolling=plugin.shelf_view
    focus_first(scrolling);UIManager:forceRePaint()
    recent[1].fetched_at=0
    assert(plugin.library_db:putShelfProgress({recent[1]}))
    scrolling:prepareVisibleStatus()[a.bookId].fetched_at=0
    gets=count('/web/book/getProgress')
    scrolling.scroll:_scrollBy(0,math.floor(scrolling._item_rows[1]:getSize().h/2))
    local scroll_list=check_list_repaint(scrolling,gets,true)
    local scroll_fallback=check_list_repaint(scrolling,gets+1,true,true)
    Device.hasDPad=has_dpad
    assert(count('/web/book/read')==writes,'list progress sent a reading write')
    local list_report=assert(io.open(evidence..'/shelf-list-progress-repaint.json','wb'))
    assert(list_report:write(client:json_encode({shelf=list_page,home=home_list,scroll=scroll_list,fallback=scroll_fallback,
        pixels_equal=true,focus_preserved=true,reading_writes=0})))
    assert(list_report:close())
    plugin:closeWeReadUI()
    plugin.shelf_filters=old_filters
    settings:update_auth({api_key=old_key,cookies=old_cookies},{replace_cookies=true})
    settings:set("shelf",client:json_decode(old_shelf));settings:flush()
    plugin:applyShelfSnapshot(plugin.library_db:getShelf(),plugin.library_db:getShelfArchives())
    print("PASS: keyless visible Web progress -> worker/HTTP/SQLite -> cover/list/home; pending-local priority, offline cache, one gateway fallback, rate backoff and Cookie race; no reading writes")
end
