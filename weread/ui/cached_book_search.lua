-- Reader-owned search over downloaded source snapshots. All archive work is
-- cancellable and outside the UI process; results never authorize sync.
local Access=require('weread.lib.read_access')
local Catalog=require('weread.lib.chapter_catalog')
local Search=require('weread.lib.cached_book_search')
local Target=require('weread.lib.cached_search_target')
local Transfer=require('weread.lib.search_catalog_transfer')
local Navigation=require('weread.ui.my_mark_navigation')
local stamp=require('weread.ui.cached_chapter_open').stamp
local Popup=require('weread.ui.shelf_popup')
local Reading=require('weread.ui.book_reading')
local NetworkLink=require('weread.lib.network_link')
local UI=require('ui/uimanager')
local Time=require('ui/time')
local _=require('weread.lib.plugin_util').tr
local T=require('ffi/util').template
local M={MAX_RESULTS=1000,MAX_SCANS_PER_WORKER=4}
local BATCH_TIME=Time.ms(350)

local function current(host,owner)
    local document=host.ui and host.ui.document
    local scope_ok=owner.scope and host.settings:auth_scope_matches(owner.scope)
        or not owner.scope and not host.settings:get_auth_scope() and host.settings:get('auth_epoch',0)==owner.auth_epoch
    return host._cached_book_search_owner==owner and not owner.closed and document==owner.document
        and document and document.file==owner.file and (host._reader_session_gen or 0)==owner.session
        and host.library_db and host.library_db:accountKey()==owner.account and scope_ok
        and (not owner.menu or not owner.menu._shelf_closed)
end
local function stop(host,owner)
    local job=owner.job;owner.job=nil
    if owner.task then UI:unschedule(owner.task);owner.task=nil end
    if owner.worker then owner.worker:cancel() end
    if owner.catalog_worker then owner.catalog_worker:cancel() end
    if job and job.busy and host.busy_message==job.busy then host:closeBusy() end
end
local function stop_download(host,owner)
    local download=owner.download;owner.download=nil
    if not download then return end
    if download.confirm and owner.menu then Popup.close(owner.menu) end
    if download.complete and host.downloader then
        pcall(host.downloader.cancelRequest,host.downloader,download.complete,'search_closed')
    end
end
function M.cancel(host)
    local owner=host._cached_book_search_owner
    if not owner then return end
    host._cached_book_search_owner=nil;owner.closed=true
    stop(host,owner);stop_download(host,owner)
    if owner.navigation and owner.navigation.cancel_native then owner.navigation.cancel_native()
    else Navigation.cancel(host,owner) end
    local input,menu=owner.input,owner.menu;owner.input=nil;owner.menu=nil
    if input then UI:close(input) end
    if menu then menu._shelf_closed=true;Popup.close(menu);UI:close(menu) end
    if owner.online_owner then require('weread.ui.book_search').downloaded_closed(host,owner.online_owner) end
end

function M.on_view_changed(host)
    local owner=host._cached_book_search_owner
    if not owner or not owner.native_location then return end
    local Context=require('weread.lib.source_context')
    if not current(host,owner) or not Context.same_location(owner.native_location,
        Context.location(owner.document,host.ui.view and host.ui.view.view_mode)) then M.cancel(host) end
end

function M.network_disconnected(host)
    local owner=host._cached_book_search_owner
    local job=owner and owner.job
    local download=owner and owner.download
    local fetching=job and job.fetching_catalog
    if not fetching and not (download and download.confirm) then return end
    if not current(host,owner) then M.cancel(host);return end
    -- The result menu is still underneath the busy dialog or confirmation.
    -- Leave its items and focus in place when the online action is interrupted.
    if fetching then stop(host,owner) else stop_download(host,owner) end
    host:showTransientInfo(_('Connection interrupted. You can still use downloaded search results.'),2)
end

local function nonempty_path(value)
    return Search.valid_path(value) and value or nil
end

local function native_pending(owner)
    return owner.native and not owner.native.finished
end

local function reset_native(owner)
    if owner.native then owner.native={index=1,copy=1,from=1,checked=0,unavailable=0} end
end

local function locate_native(host,owner,hit,visible)
    local Open=require('weread.ui.native_direct_search_open')
    local navigation={}
    owner.navigation=navigation
    local function release()
        if owner.navigation==navigation then owner.navigation=nil end
    end
    local function cancel()
        release()
        Open.cancel(host)
    end
    navigation.cancel_native=cancel
    if not Open.start(host,hit.entry,hit.match,owner.keyword,owner.ignore_ascii_case,{
        is_current=function()
            return current(host,owner) and owner.navigation==navigation
                and (owner.show_previous and owner.previous or owner.value)==visible
        end,
        on_commit=function()
            release()
            if owner.online_owner and host._book_search_owner==owner.online_owner then
                require('weread.ui.book_search').cancel(host)
            else M.cancel(host) end
        end,
        on_finish=release,
    }) then release() end
end

local function catalog_covers_downloads(chapters,book,checkpoints)
    if not chapters then return false end
    local known={}
    for _,chapter in ipairs(chapters) do known[chapter.chapterUid]=true end
    for _,source in ipairs({checkpoints,type(book.cached_chapters)=='table' and book.cached_chapters or {}}) do
        for key in pairs(source) do
            local uid=Access.book_id(key)
            if uid and not known[uid] then return false end
        end
    end
    return true
end

local function queue(book,chapters,file,full,checkpoints,alternate_full,previous)
    checkpoints=checkpoints or {}
    previous=previous or {}
    local catalog=chapters or {}
    local cached=type(book.cached_chapters)=='table' and book.cached_chapters or {}
    local saved_keys,known={},{}
    for _,chapter in ipairs(catalog) do known[chapter.chapterUid]=true end
    local capacity=Catalog.MAX_CHAPTERS-#catalog
    local incomplete
    for _,source in ipairs({cached,checkpoints}) do
        for key in pairs(source) do
            local uid=Access.book_id(key)
            if uid and not known[uid] then
                if #saved_keys>=capacity then incomplete=true;break end
                saved_keys[#saved_keys+1]=uid;known[uid]=true
            end
        end
        if incomplete then break end
    end
    table.sort(saved_keys,function(a,b) return #a==#b and a<b or #a<#b end)
    local full_first=file==full
    for _,entry in ipairs(previous) do
        for _,path in ipairs(entry.paths) do
            if file==path then file=nil end
        end
    end
    full=nonempty_path(full)
    alternate_full=nonempty_path(alternate_full)
    if alternate_full==full then alternate_full=nil end
    local current_only=(chapters and #catalog==1 or not chapters and #saved_keys==1) and nonempty_path(file) or nil
    local book_paths=full and {full} or {}
    if alternate_full then book_paths[#book_paths+1]=alternate_full end
    local result,missing={},0
    local function add(uid,title,current_path,outside_catalog)
        local mapped,alternate=Access.cached_chapter_candidates(cached,uid)
        -- These lists are immutable. Most chapters only need the registered book copies.
        local paths=book_paths
        if mapped or alternate or current_path and current_path~=full and current_path~=alternate_full then
            local first,second=mapped,full
            if full_first then first,second=full,mapped end
            local seen={}
            paths={}
            for _,candidate in ipairs({first or false,second or false,current_path or false,alternate or false,alternate_full or false}) do
                if Search.valid_path(candidate) and not seen[candidate] then
                    paths[#paths+1]=candidate;seen[candidate]=true
                end
            end
            if #paths==#book_paths and paths[1]==book_paths[1] and paths[2]==book_paths[2] then paths=book_paths end
        end
        local saved=checkpoints[uid]
        if #paths>0 or saved then
            local checkpoint=saved and {kind=saved.kind,revision=saved.revision,index=saved.index,slot=saved.slot}
            result[#result+1]={uid=uid,title=title,paths=paths,checkpoint=checkpoint,outside_catalog=outside_catalog}
        else
            missing=missing+1
        end
    end
    for _,chapter in ipairs(catalog) do add(chapter.chapterUid,chapter.title,current_only) end
    local missing_catalog=missing
    for _i,uid in ipairs(saved_keys) do
        local checkpoint=checkpoints[uid]
        add(uid,checkpoint and type(checkpoint.title)=='string' and checkpoint.title or _('Chapter')..' '..uid,
            not chapters and current_only or nil,chapters and true or nil)
    end
    local total=#catalog+#saved_keys
    for _,entry in ipairs(previous) do
        if total==Catalog.MAX_CHAPTERS then incomplete=true;break end
        result[#result+1]=entry
        total=total+1
    end
    return {queue=result,missing=missing,missing_catalog=missing_catalog,total=total,
        shared_paths=full and book_paths,discovery_incomplete=incomplete or previous.incomplete}
end

local function plan_checkpoints(entries)
    local checkpoints,previous={},{}
    for _,entry in ipairs(entries or {}) do
        if entry.previous_version then previous[#previous+1]=entry
        elseif entry.checkpoint then checkpoints[entry.uid]=entry.checkpoint end
    end
    return checkpoints,previous
end

local render,start,download_missing,fetch_catalog

local function archive_entries(result)
    if type(result)~='table' or result.error or type(result.entries)~='table'
        or #result.entries>Catalog.MAX_CHAPTERS or type(result.incomplete)~='boolean' then return nil end
    local seen,last={},0
    for _,row in ipairs(result.entries) do
        if type(row)~='table' or type(row.uid)~='string' or not Access.book_id(row.uid)
            or type(row.index)~='number' or row.index%1~=0 or row.index<=last or row.index>100000 or seen[row.uid]
            or type(row.raw_sha256)~='string' or #row.raw_sha256~=64 or row.raw_sha256:find('[^a-f0-9]')
            or type(row.render_path)~='string' or #row.render_path>35
            or row.member_bytes~=nil and (type(row.member_bytes)~='number' or row.member_bytes%1~=0
                or row.member_bytes<1 or row.member_bytes>Search.ARCHIVE_PREFETCH_BYTES)
            or not (row.index==1 and row.render_path=='OEBPS/text/chapter.xhtml'
                or tonumber(row.render_path:match('^OEBPS/text/chapter%-(%d+)%.xhtml$'))==row.index) then return nil end
        seen[row.uid]=row;last=row.index
    end
    return result.entries,seen
end

local function discover_archive(id,file)
    if not file then return end
    local before=stamp(file)
    local result=Search.discover({book=id,file=file})
    if before and before~=stamp(file) then return end
    return result,before
end

local function discovered_plan(owner,primary,alternate,full_stamp,alternate_stamp)
    local first,indexed=archive_entries(primary)
    local second,alternate_index=archive_entries(alternate)
    if not first and not second then return nil end
    full_stamp=first and not primary.incomplete and full_stamp or nil
    alternate_stamp=second and not alternate.incomplete and alternate_stamp or nil
    local entries=first or {}
    indexed=indexed or {}
    for _,row in ipairs(second or {}) do
        if not indexed[row.uid] then
            row.copy=2
            indexed[row.uid]=row;entries[#entries+1]=row
        end
    end
    local archive_incomplete=not first or primary.incomplete
        or owner.alternate_full~=nil and (not second or alternate.incomplete)
    local plan,known,previous={},{},{}
    for _,entry in ipairs(owner.queue) do
        if entry.previous_version then previous[#previous+1]=entry
        else known[entry.uid]=entry end
    end
    local title=_('Downloaded chapter %1')
    local missing,missing_catalog=owner.missing,owner.missing_catalog
    local function append(entry,archive)
        local uid=entry and entry.uid or archive.uid
        local label=entry and entry.title
        if archive and (not owner.catalog or not entry) then label=T(title,archive.index) end
        local skip_full=full_stamp and (not archive or archive.copy==2) or nil
        local skip_alternate=alternate_stamp and not alternate_index[uid] or nil
        if entry and not entry.checkpoint and (skip_full or skip_alternate) then
            local available=false
            for _,path in ipairs(entry.paths) do
                if not (skip_full and path==owner.full or skip_alternate and path==owner.alternate_full) then
                    available=true;break
                end
            end
            if not available then
                missing=missing+1
                if not entry.outside_catalog and owner.catalog then missing_catalog=missing_catalog+1 end
                return
            end
        end
        plan[#plan+1]={uid=uid,title=label,archive=archive,skip_full=skip_full,skip_alternate=skip_alternate}
    end
    local discovered=false
    local incomplete=owner.discovery_incomplete==true or archive_incomplete==true
    if owner.catalog then
        for _,entry in ipairs(owner.queue) do
            if known[entry.uid]==entry then append(entry,indexed[entry.uid]) end
        end
        for _,row in ipairs(entries) do
            if not known[row.uid] then
                if #plan+missing+#previous==Catalog.MAX_CHAPTERS then incomplete=true;break end
                append(nil,row)
            end
        end
    else
        local capacity=Catalog.MAX_CHAPTERS-#owner.queue
        for _,row in ipairs(entries) do
            local entry=known[row.uid]
            if entry or capacity>0 then
                append(entry,row)
                if not entry then capacity=capacity-1 end
                discovered=true
            else incomplete=true end
        end
        for _,entry in ipairs(owner.queue) do
            if known[entry.uid]==entry and not indexed[entry.uid] then append(entry) end
        end
    end
    for _,entry in ipairs(previous) do plan[#plan+1]=entry end
    return {queue=plan,full=owner.full,alternate_full=owner.alternate_full,
        full_stamp=full_stamp,alternate_stamp=alternate_stamp,missing=missing,missing_catalog=missing_catalog,total=missing+#plan,
        discovered=discovered,discovery_incomplete=incomplete}
end

render=function(host,owner)
    if not current(host,owner) or not owner.menu then return end
    Popup.redraw(owner.menu,function()
        if not current(host,owner) then return end
        if not owner.queue then
            local item={text=_('Loading chapter list...'),select_enabled=false}
            if not owner.job then
                item={text=_('Continue searching downloaded chapters'),callback=function()
                    if current(host,owner) then start(host,owner) end
                end}
            end
            owner.menu:switchItemTable(nil,{item})
            return
        end
        local items={}
        if not owner.show_previous and not owner.finished and not owner.job and not owner.limit and not owner.download then
            items[#items+1]={text=_('Continue searching downloaded chapters'),callback=function()
                if current(host,owner) and not owner.job and not owner.navigation and not owner.download then start(host,owner) end
            end}
        end
        -- Keep incomplete coverage and recovery visible even when the result
        -- list spans many pages or the search reached its result limit.
        local incomplete=owner.missing>0 or owner.catalog_missing or owner.discovery_incomplete or owner.limit or owner.unresolved>0
        if owner.limit then items[#items+1]={text=_('Downloaded search result limit reached; results may be incomplete.'),select_enabled=false} end
        if owner.previous and not owner.job and not owner.download then
            if owner.show_previous then
                local previous=owner.previous
                items[#items+1]={text=_('Show current result batch'),callback=function()
                    if current(host,owner) and owner.show_previous and owner.previous==previous
                        and not owner.job and not owner.navigation and not owner.download then
                        owner.show_previous=false;render(host,owner)
                    end
                end}
            else
                local previous=owner.previous
                items[#items+1]={text=_('Show previous result batch'),callback=function()
                    if current(host,owner) and not owner.show_previous and owner.previous==previous
                        and not owner.job and not owner.navigation and not owner.download then
                        owner.show_previous=true;render(host,owner)
                    end
                end}
            end
        end
        if owner.limit and not owner.show_previous and not owner.job and not owner.download then
            local batch=owner.value
            items[#items+1]={text=_('Search next batch (keeps only the previous batch)'),callback=function()
                if current(host,owner) and owner.limit and not owner.show_previous and owner.value==batch
                    and not owner.job and not owner.navigation and not owner.download then
                    owner.limit=false;owner.next_batch=true
                    render(host,owner);start(host,owner)
                end
            end}
        end
        if owner.page>1 then
            items[#items+1]={text=T(_('Downloaded search results: batch %1.'),owner.show_previous and owner.page-1 or owner.page),select_enabled=false}
        end
        local native=owner.native
        local mixed=native and native.queue and #native.queue>0
        local coverage={text=T(_(mixed and 'Standard downloads: %1 of %2 chapters checked; %3 unavailable.'
            or 'Downloaded search: %1 of %2 chapters checked; %3 unavailable.'),
            owner.checked,owner.total,owner.missing),select_enabled=false}
        if incomplete then items[#items+1]=coverage end
        if owner.source_changed then
            items[#items+1]={text=_('Some chapter text changed during this search. Search again to include the updated text.'),
                select_enabled=false}
        end
        if owner.unresolved>0 then
            items[#items+1]={text=_('Some matches could not be located safely and were omitted.'),select_enabled=false}
        end
        if owner.earlier_version then
            items[#items+1]={text=_('Search covers saved chapters of this edition.'),select_enabled=false}
        elseif owner.catalog_missing then
            items[#items+1]={text=_(owner.discovered and 'Chapter list unavailable; only indexed downloads were searched.'
                or 'Chapter list unavailable; only mapped downloads were searched.'),select_enabled=false}
        elseif owner.catalog_from_download then
            items[#items+1]={text=_('Chapter list from saved download'),select_enabled=false}
        end
        if owner.discovery_incomplete then
            items[#items+1]={text=_('Some chapters in the downloaded book could not be indexed.'),select_enabled=false}
        end
        if owner.regular_unreadable then
            items[#items+1]={text=_('Could not check the standard downloads.'),select_enabled=false}
        end
        if mixed then
            items[#items+1]={text=T(_('E-Ink downloads: %1 of %2 sources checked; %3 unavailable.'),
                native.checked,#native.queue,native.unavailable),select_enabled=false}
        elseif native and native.unreadable then
            items[#items+1]={text=_('Could not check the saved E-Ink chapters.'),select_enabled=false}
        end
        if (owner.finished or owner.limit) and owner.missing_catalog>0 and owner.catalog
            and not owner.catalog_from_download and not owner.download then
            items[#items+1]={text=_('Download full book and search again'),callback=function()
                if current(host,owner) and not owner.job and not owner.navigation and not owner.download then
                    download_missing(host,owner)
                end
            end}
        end
        if (owner.finished or owner.limit) and (owner.catalog_missing or owner.catalog_from_download and owner.missing_catalog>0)
            and not owner.job and not owner.download then
            items[#items+1]={text=_('Fetch chapter list for this search'),callback=function()
                if current(host,owner) and not owner.job and not owner.navigation and not owner.download then
                    fetch_catalog(host,owner)
                end
            end}
        end
        local visible=owner.show_previous and owner.previous or owner.value
        for _i,hit in ipairs(visible) do
            local row=not hit.entry and Target.row(owner.id,owner.keyword,hit)
            local title=hit.title or owner.titles[hit.chapter_uid] or _('Chapter unavailable')
            if mixed then
                title=title..' · '.._(hit.entry and 'E-Ink download' or 'Standard download')
            end
            items[#items+1]={text=title..' · '..(hit.context or hit.match.context),
                select_enabled=hit.entry~=nil or row~=nil,callback=function()
                    if current(host,owner) and (owner.show_previous and owner.previous or owner.value)==visible
                        and not owner.job and not owner.navigation and not owner.download then
                        if hit.entry then locate_native(host,owner,hit,visible)
                        elseif row then Navigation.start(host,owner,row,current) end
                    end
                end}
        end
        if owner.finished and #visible==0 then
            items[#items+1]={text=_('No locatable matches in downloaded chapters.'),select_enabled=false}
        end
        if not incomplete then items[#items+1]=coverage end
        owner.menu:switchItemTable(nil,items)
    end)
end

local function scan_batch(requests,room,archive,read_checkpoint)
    local reader
    local outcome={results={}}
    local cursor=archive and requests[1].capture_id
    if archive then
        if cursor then
            -- Defer the rest of the archive batch until the pinned chapter clears.
            reader=Search.batch_reader(archive,{requests[1]})
            outcome.cursor_prefetch_failed=not reader or nil
        else
            reader=Search.batch_reader(archive,requests)
            if not reader then return {archive_unavailable=true} end
        end
    end
    local deadline=Time.now()+BATCH_TIME
    for index,request in ipairs(requests) do
        if cursor and index==2 then
            local remaining={}
            for i=2,#requests do remaining[#remaining+1]=requests[i] end
            reader=Search.batch_reader(archive,remaining)
            if not reader then
                outcome.remaining_prefetch_failed=true
                break
            end
        end
        local result=Search.scan(request,reader,read_checkpoint)
        outcome.results[index]=type(result)=='table' and result or {error='unavailable'}
        if type(result)~='table' or result.error or type(result.hits)~='table' then break end
        room=room-#result.hits
        if outcome.cursor_prefetch_failed or room<=0 or not (result.missing==true or result.complete==true) then break end
        if index<#requests and Time.now()>=deadline then
            outcome.time_limited=true
            break
        end
    end
    return outcome
end

local function append_hits(owner,hits)
    if owner.next_batch and #hits>0 then
        owner.previous,owner.value=owner.value,{}
        owner.next_batch=nil;owner.page=owner.page+1
    end
    local overflow={}
    for _i,hit in ipairs(hits) do
        if #owner.value<M.MAX_RESULTS then owner.value[#owner.value+1]=hit
        else overflow[#overflow+1]=hit end
    end
    owner.overflow=#overflow>0 and overflow or nil
end

local function scan_native(host,owner,job,worker,later)
    local native=owner.native
    local Plan=require('weread.lib.native_cached_search_plan')
    local function authorized()
        return host.settings:auth_scope_matches(owner.scope) and host.library_db:accountKey()==owner.account
    end
    local function run(task,done)
        local called,started=pcall(worker.start,worker,task,function(result)
            if owner.job~=job then return end
            if not current(host,owner) then M.cancel(host);return end
            done(result)
        end)
        if not called or not started then
            native.finished,native.unreadable=true,true
            later()
        end
    end
    if not native.queue then
        run(function()
            return {rows=require('weread.lib.native_direct_cache').list(host.settings,owner.scope.vid,owner.id,authorized)}
        end,function(result)
            native.queue=type(result)=='table' and Plan.group(result.rows,owner.id,owner.scope.vid,owner.native_entry)
            native.finished=not native.queue or #native.queue==0
            native.unreadable=not native.queue
            later()
        end)
        return
    end
    local requests=Plan.requests(native,native.single_scan and 1 or M.MAX_SCANS_PER_WORKER)
    local room=M.MAX_RESULTS-(owner.next_batch and 0 or #owner.value)
    run(function()
        local deadline=Time.now()+BATCH_TIME
        return Plan.scan_batch(host.settings,owner.scope.vid,owner.keyword,owner.ignore_ascii_case,authorized,
            requests,room,function() return Time.now()>=deadline end)
    end,function(result)
        local scans=type(result)=='table' and result.results
        if type(scans)~='table' or #scans==0 or #scans>#requests then
            if #requests>1 then native.single_scan=true;later();return end
            scans={{error='unavailable'}}
        end
        for index,scan in ipairs(scans) do
            local request=requests[index]
            local chapter=Plan.accept(native,request,scan,room)
            if not chapter then break end
            owner.unresolved=owner.unresolved+scan.unresolved
            local hits={}
            for i,hit in ipairs(scan.hits) do hits[i]={entry=request.entry,match=hit,title=chapter.title} end
            append_hits(owner,hits)
            room=room-#hits
            if room<=0 or not scan.complete then break end
        end
        native.finished=not native.queue[native.index]
        later()
    end)
end

local function accept_scan(owner,result,request)
    local chapter=owner.queue[owner.index]
    if not chapter or chapter.uid~=request.chapter or owner.from~=request.from or owner.capture_id~=request.capture_id
        or type(result)~='table' or type(result.hits)~='table' or #result.hits>Search.MAX_HITS
        or result.error or type(result.unresolved or 0)~='number' or (result.unresolved or 0)%1~=0
        or (result.unresolved or 0)<0 or (result.unresolved or 0)>Search.MAX_EXAMINED
        or result.complete~=nil and type(result.complete)~='boolean'
        or result.missing~=nil and type(result.missing)~='boolean'
        or result.complete==true and result.next_byte~=nil
        or result.source_changed~=nil and (result.source_changed~=true or not result.missing or not request.capture_id)
        or result.missing==true and (#result.hits~=0 or result.complete or result.next_byte or result.capture_id or (result.unresolved or 0)~=0)
        or result.missing~=true and result.complete~=true
            and (type(result.next_byte)~='number' or result.next_byte%1~=0 or result.next_byte<=request.from
                or result.next_byte>require('weread.lib.position_source').MAX_BYTES*4+1
                or not Search.valid_capture_id(result.capture_id))
        or not result.missing and request.capture_id and request.capture_id~=result.capture_id then return false end
    for _i,hit in ipairs(result.hits) do
        if type(hit)~='table' or hit.chapter_uid~=chapter.uid or type(hit.context)~='string'
            or #hit.context>1024 or not Target.row(owner.id,owner.keyword,hit) then return false end
        -- The scan can choose a different scoped plan. Opening the hit still
        -- rechecks that exact receipt, file identity and source digest.
        if hit.checkpoint and (not request.checkpoint or not Search.valid_checkpoint(hit.checkpoint)) then return false end
        local earlier=request.previous_version
        local retained=hit.retained
        if earlier~=(retained and retained.version or hit.checkpoint and hit.checkpoint.previous_version) then return false end
        if retained then
            local expected
            for _,path in ipairs(request.paths) do if path==retained.path then expected=true;break end end
            if not expected then return false end
        end
        if earlier then hit.title=chapter.title..' · '.._('Earlier version') end
    end
    owner.unresolved=owner.unresolved+(result.unresolved or 0)
    owner.source_changed=owner.source_changed or result.source_changed
    append_hits(owner,result.hits)
    if result.missing or result.complete then
        owner.checked=owner.checked+1
        if result.missing then
            owner.missing=owner.missing+1
            if owner.catalog and not chapter.outside_catalog then owner.missing_catalog=owner.missing_catalog+1 end
        end
        owner.index=owner.index+1;owner.from=1;owner.capture_id=nil
    else owner.from=result.next_byte;owner.capture_id=result.capture_id end
    return true
end

local function earlier_plan(host,owner,book)
    local version=owner.earlier_version
    if version>=require('weread.lib.book_file_identity').version(book.bookVersion) then return end
    local previous
    if owner.scope then
        local _,_,saved=require('weread.ui.checkpoint_reading').available(host,owner.id,book,
            function() return current(host,owner) end,nil,{probe_receipts=true,previous_version=version})
        previous=saved
    end
    local rows=Search.earlier_chapters(book,owner.id,previous,version)
    local catalog=require('weread.lib.cached_catalog_snapshot').navigation(host,book,stamp,version)
    if catalog then
        local positions={}
        for index,chapter in ipairs(catalog) do positions[chapter.chapterUid]=index end
        table.sort(rows,function(a,b)
            local left,right=positions[a.uid] or math.huge,positions[b.uid] or math.huge
            if left~=right then return left<right end
            return a.uid<b.uid
        end)
    end
    return {queue=rows,total=#rows,missing=0,discovery_incomplete=rows.incomplete}
end

local function prepare_plan(host,owner,job)
    local ok,worker=pcall(function()
        return owner.catalog_worker or require('weread.lib.memory_worker'):new{
            scheduler=UI,codec=host.client,max_bytes=8*1024*1024,fast_start=true}
    end)
    if not ok or not worker then
        stop(host,owner);render(host,owner);host:showInfo(_('Could not search downloaded chapters.'));return false
    end
    owner.catalog_worker=worker
    local receive,finish=Transfer.reader(host.client)
    local function complete(success)
        if owner.job~=job then return end
        if not current(host,owner) then M.cancel(host);return end
        local result=finish(success)
        if not result and owner.native then
            owner.queue,owner.catalog_missing,owner.regular_unreadable={},true,true
            owner.missing,owner.missing_catalog,owner.total=0,0,0
            start(host,owner,job)
            return
        elseif not result or not result.queue then
            stop(host,owner);render(host,owner);host:showInfo(_('Could not search downloaded chapters.'));return
        end
        owner.queue,owner.titles,owner.catalog=result.queue,result.titles,result.chapters
        owner.full,owner.alternate_full=result.full,result.alternate_full
        owner.missing,owner.missing_catalog,owner.total=result.missing,result.missing_catalog,result.total
        owner.catalog_missing=not owner.catalog and not owner.earlier_version
        owner.catalog_from_download=result.catalog_from_download
        owner.discovery_pending=owner.full~=nil
        owner.discovery_incomplete=result.discovery_incomplete
        owner.initial_catalog=nil
        start(host,owner,job)
    end
    local called,started=pcall(worker.start_stream,worker,function(send)
        local book=Access.load_cached_book(host.settings,owner.id)
        if not book or owner.native_entry and book._library_account_key and book._library_account_key~=owner.account then return end
        if owner.earlier_version then
            local plan=earlier_plan(host,owner,book)
            if plan then Transfer.write(host.client,plan,send) end
            return
        end
        local chapters=owner.initial_catalog
        if type(chapters)=='function' then chapters=chapters(book) end
        chapters=Reading.catalog(chapters)
        local full,alternate_full
        if type(host.getFullBookCachePath)=='function' then
            local checked,value=pcall(host.getFullBookCachePath,host,book)
            if checked then full=nonempty_path(value) end
        end
        local Claims=require('weread.lib.chapter_cache_claim')
        for _,path in ipairs({book.cached_full_book or false,book.cached_file or false}) do
            local proof=Search.valid_path(path) and path~=full and Claims.combined(book,path)
            local mapped=proof and path==book.cached_file and #proof.order==1 and Claims.mapped_chapter(book,path)
            if proof and (not mapped or proof.order[1]~='chapter_'..mapped) then
                if full then alternate_full=path;break end
                full=path
            end
        end
        -- The scan verifies the checkpoint and source bytes. Planning only
        -- needs to know if a completed chapter receipt is present.
        local checkpoints,saved_catalog,previous={},nil,nil
        if owner.scope then
            checkpoints,saved_catalog,previous=require('weread.ui.checkpoint_reading').available(host,owner.id,book,
                function() return current(host,owner) end,nil,{probe_receipts=true,include_catalog=not chapters,
                    include_previous_versions=true})
        end
        local from_download=not chapters and catalog_covers_downloads(saved_catalog,book,checkpoints)
        if from_download then chapters=saved_catalog end
        local file=owner.file
        if owner.native_entry then file=nil end
        if alternate_full and file==alternate_full then full,alternate_full=alternate_full,full end
        previous=Search.earlier_chapters(book,owner.id,previous)
        local plan=queue(book,chapters,file,full,checkpoints,alternate_full,previous)
        plan.chapters,plan.full,plan.alternate_full=chapters,full,alternate_full
        plan.catalog_from_download=from_download or nil
        Transfer.write(host.client,plan,send)
    end,receive,complete)
    if not called or not started then complete(false);return false end
    return true
end

start=function(host,owner,job)
    if not current(host,owner) or owner.job~=job or owner.navigation or owner.download or owner.finished or owner.limit or owner.show_previous then return false end
    if not job then
        job={archive_batch_limits={}};owner.job=job
        host:showBusy(_('Searching downloaded chapters…\nTap or press a key to stop.'),function()
            if owner.job==job then stop(host,owner);render(host,owner) end
        end)
        job.busy=host.busy_message
    end
    if not owner.queue then return prepare_plan(host,owner,job) end
    local ok,worker=pcall(function()
        return owner.worker or require('weread.lib.memory_worker'):new{scheduler=UI,codec=host.client,
            max_bytes=(owner.native and 8 or 4)*1024*1024,timeout=owner.native and 180 or nil,fast_start=true}
    end)
    if not ok or not worker then
        stop(host,owner);render(host,owner);host:showInfo(_('Could not search downloaded chapters.'));return false
    end
    owner.worker=worker
    local step
    step=function()
        owner.task=nil
        if owner.job~=job then return end
        if not current(host,owner) then M.cancel(host);return end
        local function later()
            local task;task=function() if owner.task==task then step() end end
            owner.task=task;UI:scheduleIn(.01,task)
        end
        local function failed_scan()
            if owner.native then
                owner.regular_unreadable=true;owner.index=#owner.queue+1
                later()
            else
                stop(host,owner);render(host,owner);host:showInfo(_('Could not search downloaded chapters.'))
            end
        end
        if not owner.next_batch and #owner.value>=M.MAX_RESULTS then
            owner.finished=not owner.overflow and not owner.queue[owner.index] and not native_pending(owner)
            owner.limit=not owner.finished;stop(host,owner);render(host,owner);return
        end
        if owner.native_entry and native_pending(owner) then
            scan_native(host,owner,job,worker,later);return
        end
        if owner.discovery_pending then
            local previous=owner.queue
            local receive,finish=Transfer.reader(host.client,previous)
            local called,started=pcall(worker.start_stream,worker,function(send)
                local primary,full_stamp=discover_archive(owner.id,owner.full)
                local alternate,alternate_stamp=discover_archive(owner.id,owner.alternate_full)
                local plan=discovered_plan(owner,primary,alternate,full_stamp,alternate_stamp)
                if plan then return Transfer.write(host.client,plan,send,previous) end
            end,receive,function(success)
                if owner.job~=job then return end
                if not current(host,owner) then M.cancel(host);return end
                local plan=finish(success)
                if plan and plan.full==owner.full and plan.alternate_full==owner.alternate_full
                    and plan.missing>=owner.missing and plan.missing<=owner.missing+#previous and plan.total>=owner.total
                    and plan.missing_catalog>=owner.missing_catalog then
                    if (not plan.full_stamp or stamp(plan.full)==plan.full_stamp)
                        and (not plan.alternate_stamp or stamp(plan.alternate_full)==plan.alternate_stamp) then
                        owner.queue,owner.titles,owner.total=plan.queue,plan.titles,plan.total
                        owner.missing,owner.missing_catalog=plan.missing,plan.missing_catalog
                        owner.discovered,owner.discovery_incomplete=plan.discovered,plan.discovery_incomplete
                    else owner.source_changed=true end
                else
                    owner.discovery_incomplete=true
                end
                owner.discovery_pending=false
                later()
            end)
            if not called or not started then stop(host,owner);render(host,owner);host:showInfo(_('Could not search downloaded chapters.')) end
            return
        end
        if owner.overflow then
            append_hits(owner,owner.overflow)
            if #owner.value>=M.MAX_RESULTS then
                owner.finished=not owner.overflow and not owner.queue[owner.index] and not native_pending(owner)
                owner.limit=not owner.finished;stop(host,owner);render(host,owner);return
            end
        end
        if not owner.queue[owner.index] then
            if native_pending(owner) then scan_native(host,owner,job,worker,later);return end
            owner.finished=true;owner.next_batch=nil;stop(host,owner);render(host,owner);return
        end
        local requests={}
        local batch_bytes=0
        local has_checkpoint
        local entry=owner.queue[owner.index].archive
        local copy=entry and (entry.copy or 1)
        local archive=copy==2 and owner.alternate_full or copy and owner.full
        local archive_limit=archive and (job.archive_batch_limits[archive] or Search.MAX_ARCHIVE_BATCH)
        local retry_cursor=archive and owner.capture_id and job.failed_cursor_prefetch==entry
        local cursor_prefetch=archive_limit and archive_limit>1 and owner.capture_id and not retry_cursor and not job.single_scan
        local limit=(job.single_scan or retry_cursor) and 1 or archive_limit or M.MAX_SCANS_PER_WORKER
        local last=math.min(#owner.queue,owner.index+limit-1)
        for index=owner.index,last do
            local chapter=owner.queue[index]
            if (chapter.archive and (chapter.archive.copy or 1))~=copy then break end
            if archive and chapter.archive.member_bytes then
                batch_bytes=batch_bytes+chapter.archive.member_bytes
                if batch_bytes>Search.ARCHIVE_PREFETCH_BYTES then break end
            end
            has_checkpoint=has_checkpoint or chapter.checkpoint~=nil
            requests[#requests+1]={book=owner.id,chapter=chapter.uid,paths=chapter.paths,keyword=owner.keyword,
                checkpoint=chapter.checkpoint,previous_version=chapter.previous_version,
                from=index==owner.index and owner.from or 1,capture_id=index==owner.index and owner.capture_id or nil,
                ignore_ascii_case=owner.ignore_ascii_case,archive=chapter.archive}
        end
        if #requests==1 and not cursor_prefetch then archive=nil end
        local used=owner.next_batch and 0 or #owner.value
        local room=M.MAX_RESULTS-used
        local called,started=pcall(worker.start,worker,function()
            if not has_checkpoint then return scan_batch(requests,room,archive) end
            local read_checkpoint,release=require('weread.ui.checkpoint_reading').search_reader(host,owner.id,
                function() return current(host,owner) end)
            local scanned,result=pcall(scan_batch,requests,room,archive,read_checkpoint)
            release()
            if not scanned then error(result,0) end
            return result
        end,function(result)
            if owner.job~=job then return end
            if not current(host,owner) then M.cancel(host);return end
            if archive and type(result)=='table' and result.archive_unavailable==true then
                job.archive_batch_limits[archive]=math.floor(#requests/2)
                later();return
            end
            local results=type(result)=='table' and result.results
            if type(results)~='table' or #results==0 or #results>#requests then
                if #requests>1 then job.single_scan=true;later();return end
                failed_scan();return
            end
            for index,scan in ipairs(results) do
                if (not owner.next_batch and #owner.value>=M.MAX_RESULTS) or not accept_scan(owner,scan,requests[index]) then
                    failed_scan();return
                end
            end
            if archive then
                if result.cursor_prefetch_failed==true then
                    job.failed_cursor_prefetch=entry
                elseif result.remaining_prefetch_failed==true then
                    job.archive_batch_limits[archive]=math.max(1,math.floor((#requests-1)/2))
                elseif result.time_limited==true and #results < #requests then
                    -- Avoid reading the same unused members on slow devices. Keep
                    -- the original 256-chapter window for short-lived slowdowns.
                    local smaller=math.max(256,#results)
                    if smaller<limit then job.archive_batch_limits[archive]=smaller end
                end
            end
            if not owner.next_batch and #owner.value>=M.MAX_RESULTS then
                owner.finished=not owner.overflow and not owner.queue[owner.index] and not native_pending(owner)
                owner.limit=not owner.finished;stop(host,owner);render(host,owner);return
            end
            -- The stop dialog owns input. Publish the accumulated results when
            -- it closes so each worker batch does not repaint the list below it.
            later()
        end)
        if not called or not started then failed_scan() end
    end
    step();return true
end

fetch_catalog=function(host,owner)
    if not current(host,owner) or not (owner.catalog_missing or owner.catalog_from_download)
        or owner.job or owner.navigation or owner.download then return end
    if not NetworkLink.available(host) then host:showOffline(_('Loading chapter list...'));return end
    if not host:requireLogin(true,false) or not current(host,owner) then return end
    local WorkerSettings=require('weread.lib.worker_settings')
    local Identity=require('weread.lib.book_file_identity')
    local fingerprint=WorkerSettings.fingerprint(host.settings)
    local failure="Could not load this book's chapter list."
    local made,worker=pcall(function()
        return owner.catalog_worker or require('weread.lib.memory_worker'):new{scheduler=UI,codec=host.client,max_bytes=8*1024*1024}
    end)
    if not made or not worker then host:showInfo(_(failure));return end
    owner.catalog_worker=worker
    local job={fetching_catalog=true};owner.job=job
    local function fail(message)
        -- The existing result rows still own their focus, cursor and actions.
        stop(host,owner);host:showInfo(_(message or failure))
    end
    host:showBusy(_('Loading chapter list...'),function()
        if owner.job==job then stop(host,owner) end
    end)
    job.busy=host.busy_message
    local called,started=pcall(worker.start,worker,function()
        local Content=require('weread.lib.content')
        local auth=WorkerSettings.capture(host.settings)
        local book=Access.load_cached_book(host.settings,owner.id)
        if not book then return end
        local copy={book_id=owner.id,title=book.title,author=book.author,reader_url=book.reader_url}
        Content.ensure_reader_state(host.client,copy)
        local chapters,version=Content.fetch_catalog(host.client,copy,{reading_fallback=true})
        return {book_id=owner.id,chapters=Reading.catalog(chapters),version=version,
            saved_version=Identity.version(book.bookVersion),auth=auth()}
    end,function(result)
        if owner.job~=job then return end
        if not current(host,owner) then M.cancel(host);return end
        if not NetworkLink.available(host) then M.network_disconnected(host);return end
        if WorkerSettings.fingerprint(host.settings)~=fingerprint then return fail() end
        local chapters=type(result)=='table' and result.book_id==owner.id and Reading.catalog(result.chapters)
        if not chapters then return fail() end
        local book=Access.load_cached_book(host.settings,owner.id)
        if not book then return fail() end
        local saved_version=Identity.version(book.bookVersion)
        local version=Identity.version(result.version)
        local reader_version=Identity.read_document(owner.document,owner.id).book_version
        if saved_version~=result.saved_version
            or version>0 and (saved_version>0 and version~=saved_version or reader_version>0 and version~=reader_version) then
            return fail('The chapter list changed. Please open it again.')
        end
        if result.auth and not WorkerSettings.merge(host.settings,fingerprint,result.auth) then return fail() end
        if not current(host,owner) then M.cancel(host);return end
        local checkpoints,previous=plan_checkpoints(owner.queue)
        local plan=queue(book,chapters,owner.file,owner.full,checkpoints,owner.alternate_full,previous)
        local saved=pcall(function()
            local Content=require('weread.lib.content')
            local encoded=assert(Content.encode_catalog_cache(host.client,chapters))
            assert(host.library_db:putChapters(owner.id,chapters,encoded))
            assert(Content.save_catalog_cache(host.client,host.settings,book,chapters,encoded))
        end)
        if not current(host,owner) then M.cancel(host);return end
        if not saved then return fail() end
        stop(host,owner)
        owner.catalog,owner.catalog_missing,owner.catalog_from_download=chapters,false,nil
        owner.discovery_pending=owner.full~=nil
        owner.discovery_incomplete,owner.discovered=plan.discovery_incomplete,false
        owner.queue,owner.missing,owner.missing_catalog,owner.total=plan.queue,plan.missing,plan.missing_catalog,plan.total
        owner.index,owner.from,owner.checked,owner.unresolved=1,1,0,0
        owner.capture_id,owner.source_changed=nil,nil
        owner.finished,owner.limit,owner.value,owner.titles=false,false,{},{}
        owner.previous,owner.overflow,owner.show_previous,owner.page=nil,nil,false,1
        owner.next_batch=nil
        owner.regular_unreadable=nil
        reset_native(owner)
        for _,entry in ipairs(plan.queue) do
            if not entry.previous_version then owner.titles[entry.uid]=entry.title end
        end
        render(host,owner);start(host,owner)
    end)
    if owner.job==job and (not called or not started) then fail() end
end

-- Do not replace an EPUB which KOReader currently has open, including aliases.
local function safe_destination(path,opened)
    if type(path)~='string' or type(opened)~='string' or path==opened then return false end
    local ok,result=pcall(function()
        local lfs=require('libs/libkoreader-lfs')
        local entry,_,entry_errno=lfs.symlinkattributes(path)
        if not entry and entry_errno~=2 then return false end
        if entry and entry.mode=='link' then return false end
        local target,_,errno=lfs.attributes(path)
        if not target then return errno==2 end
        local active=lfs.attributes(opened)
        if not active or target.dev==nil or target.ino==nil or active.dev==nil or active.ino==nil then return false end
        return target.dev~=active.dev or target.ino~=active.ino
    end)
    return ok and result==true
end

download_missing=function(host,owner)
    if not current(host,owner) or not owner.catalog or owner.catalog_from_download or owner.download
        or owner.missing_catalog==0 then return end
    if not NetworkLink.available(host) then host:showOffline(_('Download full book'));return end
    local download={};owner.download=download
    local confirm
    confirm=require('ui/widget/confirmbox'):new{
        text=T(_('Download all %1 chapters, then search the downloaded book again?'),tostring(#owner.catalog)),
        ok_text=_('Download'),cancel_text=_('Cancel'),keep_dialog_open=true,
        cancel_callback=function()
            if owner.download~=download then return end
            download.confirm=nil;owner.download=nil;Popup.close(owner.menu);render(host,owner)
        end,
        ok_callback=function()
            if owner.download~=download or not current(host,owner) or download.confirm~=confirm then return end
            download.confirm=nil;Popup.close(owner.menu)
            if not NetworkLink.available(host) then owner.download=nil;host:showOffline(_('Download full book'));return end
            local book=host.settings:get_book(owner.id)
            local ok,path=pcall(function() return require('weread.lib.content').book_epub_path(host.settings,book,'full') end)
            if type(book)~='table' or not ok or not safe_destination(path,owner.file) then
                owner.download=nil;host:showInfo(_('Cannot replace the book currently open in the reader.'));render(host,owner);return
            end
            download.complete=function(success,saved_path)
                if owner.download~=download then return end
                if not success or saved_path~=path or not current(host,owner) then
                    owner.download=nil
                    if success or saved_path~='network_unavailable' then render(host,owner) end
                    return
                end
                local task
                task=function()
                    if owner.task~=task then return end
                    owner.task=nil
                    if owner.download~=download or not current(host,owner) then return end
                    owner.download=nil
                    local latest=host.settings:get_book(owner.id)
                    local plan,alternate_full
                    if type(latest)=='table' then
                        local legacy=latest.cached_file
                        if legacy~=path and (legacy==owner.alternate_full or legacy==owner.full) then alternate_full=legacy end
                        local checkpoints,previous=plan_checkpoints(owner.queue)
                        plan=queue(latest,owner.catalog,path,path,checkpoints,alternate_full,previous)
                    end
                    if not plan then host:showInfo(_('Could not search downloaded chapters.'));return end
                    owner.queue,owner.missing,owner.missing_catalog,owner.total=plan.queue,plan.missing,plan.missing_catalog,plan.total
                    owner.discovery_pending=alternate_full~=nil or #plan.queue>M.MAX_SCANS_PER_WORKER
                    owner.discovery_incomplete,owner.discovered=plan.discovery_incomplete,false
                    owner.full,owner.alternate_full=path,alternate_full
                    owner.index,owner.from,owner.checked,owner.unresolved=1,1,0,0
                    owner.capture_id,owner.source_changed=nil,nil
                    owner.finished,owner.limit,owner.value,owner.titles=false,false,{},{}
                    owner.previous,owner.overflow,owner.show_previous,owner.page=nil,nil,false,1
                    owner.next_batch=nil
                    owner.regular_unreadable=nil
                    reset_native(owner)
                    for _,entry in ipairs(plan.queue) do
                        if not entry.previous_version then owner.titles[entry.uid]=entry.title end
                    end
                    render(host,owner);start(host,owner)
                end
                owner.task=task;UI:scheduleIn(.1,task)
            end
            if not host.downloader or type(host.downloader.start)~='function' then
                owner.download=nil;host:showInfo(_('Could not download this book.'));render(host,owner);return
            end
            local called,accepted=pcall(host.downloader.start,host.downloader,book,owner.catalog,'full',{
                offer_read=false,silent_completion=true,on_complete=download.complete})
            if owner.download==download and (not called or not accepted) then
                owner.download=nil;host:showInfo(_('Could not download this book.'));render(host,owner)
            end
        end,
    }
    confirm.onCloseWidget=function()
        if owner.download==download and download.confirm==confirm then
            download.confirm=nil;owner.download=nil;render(host,owner)
        end
    end
    download.confirm=confirm;Popup.show(owner.menu,confirm)
end

function M.open(host,id,chapters,initial_keyword,native_entry,online_owner,earlier_version)
    if type(id)~='string' or not Access.display_book_id(id) then return false end
    if initial_keyword~=nil and (type(initial_keyword)~='string' or #initial_keyword>160
        or initial_keyword:find('[%z%c]')) then return false end
    local document=host.ui and host.ui.document
    if not document or not document.file or not host.library_db then return false end
    local scope=host.settings:get_auth_scope()
    if scope and not host.settings:auth_scope_matches(scope) then return false end
    local account=host.library_db:accountKey()
    if native_entry and (not scope or not account
        or not require('weread.lib.native_direct_cache').valid_entry(native_entry,id,scope.vid)) then return false end
    local indexes=host.settings.get_book_indexes and host.settings:get_book_indexes()
    if indexes then
        if not Access.cached_book(indexes,id) then return false end
    elseif type(host.settings:get_book(id))~='table' then return false end
    if online_owner then
        if host._book_search_owner~=online_owner or host._cached_book_search_owner or host._native_direct_search then return false end
    elseif host.cancelBookSearch then host:cancelBookSearch() else M.cancel(host) end
    local owner={id=id,scope=scope,auth_epoch=host.settings:get('auth_epoch',0),account=account,native_entry=native_entry,
        document=document,file=document.file,session=host._reader_session_gen or 0,local_search=true,search_results=true,online_owner=online_owner,
        initial_catalog=chapters,earlier_version=earlier_version,
        checked=0,index=1,from=1,unresolved=0,value={},titles={},page=1}
    if native_entry then
        owner.native_location=require('weread.lib.source_context').location(document,host.ui.view and host.ui.view.view_mode)
    end
    if not earlier_version and scope and account and Access.book_id(id)
        and require('weread.lib.native_direct_cache').book_directory(host.settings,scope.vid,id) then
        owner.native=true;reset_native(owner)
    end
    host._cached_book_search_owner=owner
    local Input=require('ui/widget/inputdialog');local input
    local function search(ignore_ascii_case)
        return function()
            if not current(host,owner) or owner.input~=input then return end
            local keyword=input:getInputText();local normalized=require('weread.lib.source_dom').normalize(keyword)
            if type(keyword)~='string' or #keyword>160 or keyword:find('[%z%c]') or not normalized or normalized=='' then return end
            owner.keyword=keyword;owner.ignore_ascii_case=ignore_ascii_case;owner.input=nil;UI:close(input)
            local menu=host:showList(_('Downloaded search results'),{{text=_('Searching downloaded chapters…'),select_enabled=false}})
            if not menu then M.cancel(host);return end
            owner.menu=menu
            local closed=menu.onCloseWidget
            menu.onCloseWidget=function(instance,...)
                instance._shelf_closed=true;Popup.close(instance)
                if host._cached_book_search_owner==owner then owner.menu=nil;M.cancel(host) end
                if closed then return closed(instance,...) end
            end
            start(host,owner)
        end
    end
    input=Input:new{title=_('Search downloaded chapters (ignores spaces)'),input=initial_keyword or '',buttons={{
        {text=_('Cancel'),callback=function() if current(host,owner) then M.cancel(host) end end},
        {text=_('Search (match case)'),is_enter_default=true,callback=search(false)},
    },{
        {text=_(Search.unicode_casefold_available() and 'Search (ignore case)' or 'Search (ignore English case)'),callback=search(true)},
    }}}
    owner.input=input
    local closed=input.onCloseWidget
    input.onCloseWidget=function(instance,...)
        if owner.input==instance and host._cached_book_search_owner==owner then owner.input=nil;M.cancel(host) end
        if closed then return closed(instance,...) end
    end
    UI:show(input);input:onShowKeyboard();return true
end
return M
