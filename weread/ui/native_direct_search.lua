-- Reader-owned, offline search over verified native chapter copies.
local UI=require('ui/uimanager')
local Time=require('ui/time')
local Popup=require('weread.ui.shelf_popup')
local Cache=require('weread.lib.native_direct_cache')
local Plan=require('weread.lib.native_cached_search_plan')
local Context=require('weread.lib.source_context')
local _=require('weread.lib.plugin_util').tr
local T=require('ffi/util').template
-- Group short chapter scans to amortize subprocess startup and pipe polling.
-- The worker still checks the time budget between chapters.
local M={MAX_RESULTS=300,MAX_SCANS_PER_WORKER=16}
local BATCH_TIME=Time.ms(350)
local function location(reader,doc) return Context.location(doc,reader.view and reader.view.view_mode) end
local function current(host,owner)
    local reader=host.ui
    return host._native_direct_search==owner and not owner.closed and reader==owner.reader
        and reader.document==owner.document and owner.document.file==owner.file
        and (host._reader_session_gen or 0)==owner.session and host.settings:auth_scope_matches(owner.scope)
        and host.library_db and host.library_db:accountKey()==owner.account
        and Context.same_location(owner.location,location(reader,owner.document))
        and (not owner.menu or not owner.menu._shelf_closed)
end
local function stop(host,owner)
    local job=owner.job;owner.job=nil
    if owner.task then UI:unschedule(owner.task);owner.task=nil end
    if owner.worker then owner.worker:cancel() end
    if job and job.busy and host.busy_message==job.busy then host:closeBusy() end
end
function M.cancel(host)
    local owner=host._native_direct_search
    if not owner then return end
    host._native_direct_search=nil;owner.closed=true;stop(host,owner)
    local navigation=owner.navigation;owner.navigation=nil
    if navigation then navigation.cancel(host) end
    local input,menu=owner.input,owner.menu;owner.input=nil;owner.menu=nil
    if input then UI:close(input) end
    if menu then menu._shelf_closed=true;Popup.close(menu);UI:close(menu) end
    if owner.online_owner then require('weread.ui.book_search').downloaded_closed(host,owner.online_owner) end
end
function M.on_view_changed(host)
    local owner=host._native_direct_search
    if owner and not current(host,owner) then M.cancel(host) end
end
local render,start
render=function(host,owner)
    if not current(host,owner) or not owner.menu then return end
    Popup.redraw(owner.menu,function()
        if not current(host,owner) then return end
        local items={}
        if owner.limit then
            items[#items+1]={text=_('Downloaded search result limit reached; results may be incomplete.'),select_enabled=false}
        end
        if owner.limit and not owner.show_previous then
            local batch=owner.value
            items[#items+1]={text=_('Search next batch (keeps only the previous batch)'),callback=function()
                if current(host,owner) and owner.limit and owner.value==batch and not owner.show_previous
                    and not owner.job and not owner.navigation then
                    owner.limit=false;owner.next_batch=true
                    render(host,owner);start(host,owner)
                end
            end}
        end
        if owner.previous and not owner.job then
            items[#items+1]={text=_(owner.show_previous and 'Show current result batch' or 'Show previous result batch'),callback=function()
                if current(host,owner) and not owner.job and not owner.navigation then
                    owner.show_previous=not owner.show_previous;render(host,owner)
                end
            end}
        end
        if not owner.show_previous and not owner.finished and not owner.limit and not owner.job then
            items[#items+1]={text=_('Continue searching downloaded chapters'),callback=function() start(host,owner) end}
        end
        if owner.batch>1 then
            items[#items+1]={text=T(_('Downloaded search results: batch %1.'),owner.show_previous and owner.batch-1 or owner.batch),
                select_enabled=false}
        end
        items[#items+1]={text=T(_('E-Ink downloads: %1 of %2 sources checked; %3 unavailable.'),
            owner.checked,#owner.queue,owner.unavailable),select_enabled=false}
        if owner.coverage then
            local total,indexed=owner.coverage.total,owner.coverage.indexed
            items[#items+1]={text=T(_('Indexed downloads cover %1 of %2 chapters in the saved catalog, with %3 still unindexed.'),
                indexed,total,total-indexed),select_enabled=false}
        elseif owner.loaded then
            items[#items+1]={text=_('Chapter list unavailable; only indexed downloads were searched.'),select_enabled=false}
        end
        if owner.unresolved>0 then items[#items+1]={text=_('Some matches could not be located safely and were omitted.'),select_enabled=false} end
        local values=owner.show_previous and owner.previous or owner.value
        for _,value in ipairs(values) do
            local hit=value.hit;local visible=values
            items[#items+1]={text=value.title..' · '..hit.context,callback=function()
                if not current(host,owner) or owner.job or owner.navigation
                    or (owner.show_previous and owner.previous or owner.value)~=visible then return end
                local Open=require('weread.ui.native_direct_search_open')
                local navigation={cancel=Open.cancel};owner.navigation=navigation
                local function release()
                    if owner.navigation==navigation then owner.navigation=nil end
                end
                if not Open.start(host,value.entry,hit,owner.keyword,owner.ignore_case,{
                    is_current=function() return host._native_direct_search==owner and owner.navigation==navigation end,
                    on_commit=function()
                        release()
                        if owner.online_owner and host._book_search_owner==owner.online_owner then
                            require('weread.ui.book_search').cancel(host)
                        else M.cancel(host) end
                    end,
                    on_finish=release,
                }) then release() end
            end}
        end
        if owner.finished and #values==0 then items[#items+1]={text=_('No locatable matches in downloaded chapters.'),select_enabled=false} end
        owner.menu:switchItemTable(nil,items)
    end)
end
start=function(host,owner)
    if not current(host,owner) or owner.job or owner.navigation or owner.finished or owner.limit or owner.show_previous then return end
    local ok,worker=pcall(function() return owner.worker or require('weread.lib.memory_worker'):new{
        scheduler=UI,codec=host.client,max_bytes=8*1024*1024,timeout=180,fast_start=true} end)
    if not ok then host:showInfo(_('Could not search downloaded chapters.'));return end
    owner.worker=worker;local job={};owner.job=job
    host:showBusy(_('Searching downloaded chapters…\nTap or press a key to stop.'),function()
        if owner.job==job then stop(host,owner);render(host,owner) end
    end);job.busy=host.busy_message
    local function auth_current() return host.settings:auth_scope_matches(owner.scope) end
    local step
    local function later()
        local task;task=function() if owner.task==task then owner.task=nil;step() end end
        owner.task=task;UI:scheduleIn(.01,task)
    end
    step=function()
        if owner.job~=job then return end
        if not current(host,owner) then M.cancel(host);return end
        if not owner.loaded then
            local called,started=pcall(worker.start,worker,function()
                local rows=Cache.list(host.settings,owner.scope.vid,owner.entry.book_id,auth_current)
                return {rows=rows,catalog=Plan.saved_catalog(host.library_db,host.settings,host.client,
                    owner.scope,owner.entry,rows,auth_current)}
            end,function(result)
                if owner.job~=job then return end
                if not current(host,owner) then M.cancel(host);return end
                local queue,coverage
                if type(result)=='table' then
                    queue,coverage=Plan.group(result.rows,owner.entry.book_id,owner.scope.vid,owner.entry,result.catalog)
                end
                if not queue then stop(host,owner);render(host,owner);host:showInfo(_('Could not search downloaded chapters.'));return end
                owner.queue,owner.coverage,owner.loaded=queue,coverage,true;later()
            end)
            if not called or not started then stop(host,owner);render(host,owner);host:showInfo(_('Could not search downloaded chapters.')) end
            return
        end
        local chapter=owner.queue[owner.index]
        if not chapter then
            owner.finished=true;owner.next_batch=nil;stop(host,owner);render(host,owner);return
        end
        local requests=Plan.requests(owner,job.single_scan and 1 or M.MAX_SCANS_PER_WORKER)
        local used=owner.next_batch and 0 or #owner.value
        local room=M.MAX_RESULTS-used
        local called,started=pcall(worker.start,worker,function()
            local deadline=Time.now()+BATCH_TIME
            return Plan.scan_batch(host.settings,owner.scope.vid,owner.keyword,owner.ignore_case,auth_current,requests,room,
                function() return Time.now()>=deadline end)
        end,function(result)
            if owner.job~=job then return end
            if not current(host,owner) then M.cancel(host);return end
            local results=type(result)=='table' and result.results
            if type(results)~='table' or #results==0 or #results>#requests then
                if #requests>1 then job.single_scan=true;later();return end
                results={{error='unavailable'}}
            end
            for index,scan in ipairs(results) do
                local request=requests[index]
                local current_chapter=Plan.accept(owner,request,scan,room)
                if not current_chapter then break end
                owner.unresolved=owner.unresolved+scan.unresolved
                if owner.next_batch and #scan.hits>0 then
                    owner.previous,owner.value=owner.value,{}
                    owner.next_batch=nil;owner.batch=owner.batch+1
                end
                for _,hit in ipairs(scan.hits) do
                    owner.value[#owner.value+1]={entry=request.entry,hit=hit,title=current_chapter.title}
                end
                room=room-#scan.hits
                if not scan.complete then break end
                if room<=0 then break end
            end
            if not owner.next_batch and #owner.value>=M.MAX_RESULTS then
                owner.finished=not owner.queue[owner.index];owner.limit=not owner.finished
                stop(host,owner);render(host,owner);return
            end
            -- The modal stop dialog owns input until accepted results can be shown.
            later()
        end)
        if not called or not started then stop(host,owner);render(host,owner);host:showInfo(_('Could not search downloaded chapters.')) end
    end
    step()
end
function M.open(host,entry,initial_keyword,online_owner)
    if initial_keyword~=nil and (type(initial_keyword)~='string' or #initial_keyword>160
        or initial_keyword:find('[%z%c]')) then return false end
    local reader=host.ui;local doc=reader and reader.document;local scope=host.settings:get_auth_scope()
    local at=doc and location(reader,doc)
    if not at or not scope or not host.settings:auth_scope_matches(scope) or not host.library_db
        or not host.library_db:accountKey() or not Cache.valid_entry(entry,entry and entry.book_id,scope.vid) then return false end
    local book=host.settings.get_book and require('weread.lib.read_access').load_cached_book(host.settings,entry.book_id)
    if book and (not book._library_account_key or book._library_account_key==host.library_db:accountKey())
        and (book.cached_full_book or book.cached_file or type(book.cached_chapters)=='table' and next(book.cached_chapters)
            or require('weread.ui.checkpoint_reading').has_workspace(host,book)) then
        local function catalog(saved) return host:ensureChaptersLoaded(saved,true) end
        if require('weread.ui.cached_book_search').open(host,entry.book_id,catalog,initial_keyword,entry,online_owner) then return true end
    end
    if online_owner then
        if host._book_search_owner~=online_owner or host._cached_book_search_owner or host._native_direct_search then return false end
    elseif host.cancelBookSearch then host:cancelBookSearch() else M.cancel(host) end
    local owner={reader=reader,document=doc,file=doc.file,scope=scope,account=host.library_db:accountKey(),
        location=at,session=host._reader_session_gen or 0,entry=entry,online_owner=online_owner,queue={},index=1,copy=1,from=1,
        checked=0,unavailable=0,unresolved=0,value={},batch=1}
    host._native_direct_search=owner
    local input
    local function search(ignore_case)
        return function()
            if not current(host,owner) or owner.input~=input then return end
            local keyword=input:getInputText();local normalized=require('weread.lib.source_dom').normalize(keyword)
            if type(keyword)~='string' or #keyword>160 or keyword:find('[%z%c]') or not normalized or normalized=='' then return end
            owner.keyword=keyword;owner.ignore_case=ignore_case;owner.input=nil;UI:close(input)
            local menu=host:showList(_('Downloaded search results'),{{text=_('Searching downloaded chapters…'),select_enabled=false}})
            if not menu then M.cancel(host);return end
            owner.menu=menu;local closed=menu.onCloseWidget
            menu.onCloseWidget=function(instance,...)
                instance._shelf_closed=true;Popup.close(instance)
                if host._native_direct_search==owner then owner.menu=nil;M.cancel(host) end
                if closed then return closed(instance,...) end
            end
            render(host,owner);start(host,owner)
        end
    end
    input=require('ui/widget/inputdialog'):new{title=_('Search downloaded chapters (ignores spaces)'),input=initial_keyword or '',buttons={{
        {text=_('Cancel'),callback=function() if current(host,owner) then M.cancel(host) end end},
        {text=_('Search (match case)'),is_enter_default=true,callback=search(false)}},{
        {text=_(require('weread.lib.unicode_search').available() and 'Search (ignore case)' or 'Search (ignore English case)'),callback=search(true)}}}}
    owner.input=input;local closed=input.onCloseWidget
    input.onCloseWidget=function(instance,...)
        if owner.input==instance and host._native_direct_search==owner then owner.input=nil;M.cancel(host) end
        if closed then return closed(instance,...) end
    end
    UI:show(input);input:onShowKeyboard();return true
end
return M
