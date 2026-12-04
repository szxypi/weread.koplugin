-- Account-owned marks and local drafts in separate reader layers. No native note
-- mutations, document rewriting, reader movement or progress uploads.
local UI=require('ui/uimanager')
local Marks=require('weread.lib.my_cloud_marks')
local LocalExport=require('weread.lib.local_export')
local Cache=require('weread.lib.my_cloud_marks_store')
local Source=require('weread.lib.position_source')
local Dom=require('weread.lib.source_dom')
local Task=require('weread.lib.personal_mark_task')
local Contract=require('weread.lib.mark_edit_contract')
local Overlay=require('weread.ui.xpointer_overlay')
local Chapters=require('weread.lib.personal_mark_chapters')
local M={KEY='weread_personal_marks',BOOKMARK_KEY='weread_cloud_bookmarks',DRAFT_KEY='weread_highlight_drafts'}
local NETWORK_RECHECK_SECONDS=30
local function current(host,s)
    return host._personal_marks==s and host.ui and host.ui.document==s.document and s.document.file==s.file
        and (s.direct or host:detectWeReadBook()==s.book)
        and host._reader_session_gen==s.session and host.library_db:accountKey()==s.account
        and host.settings:auth_scope_matches(s.scope) and (host._translation_mode==nil or host._translation_mode=='original')
end
local function dirty(host) UI:setDirty(host.dialog or host.ui,'ui') end
local function enabled(host,s)
    return current(host,s) and not s.suspended and host.settings:get('cache',{}).show_annotations~=false
end
local function cancel_note_open(host,s)
    if s.saved_note_open then require('weread.ui.my_cloud_marks').cancel_saved(host,s) end
end
local function cancel_worker(lane)
    -- Disconnects can invalidate a worker reply without invalidating note taps.
    lane.worker_generation=(lane.worker_generation or 0)+1
    if lane.worker then lane.worker:cancel() end
end
local function cancel_lane(lane)
    lane.generation=lane.generation+1;lane.job=nil;lane.loading=false;lane.loading_remote=nil
    if lane.task then UI:unschedule(lane.task);lane.task=nil end
    cancel_worker(lane)
end
local function cancel_work(host,s)
    cancel_note_open(host,s)
    cancel_lane(s)
    if s.probe_worker then s.probe_worker:cancel();s.probing=false end
end
local function close_picker(s)
    local picker=s.picker;s.picker=nil
    if picker then UI:close(picker) end
end
local function publish_drafts(s)
    local lane=s.local_marks
    local old=lane.overlay.records
    if #old==0 and #lane.records==0 then return false end
    local records={}
    local changed=false
    for _,row in ipairs(lane.records) do
        if row.draft.thought or not (lane.metadata==s.metadata and s.painted_ranges[row.range]) then
            records[#records+1]=row
            if old[#records]~=row then changed=true end
        end
    end
    if not changed and #old==#records then return false end
    lane.overlay:setRecords(records,true)
    return true
end
local function mark_style(s,row,known_hash)
    local appearances=s.local_marks.appearances
    local draft=appearances and appearances[row.bookmarkId]
    local style=row.style
    if draft and draft.hash==(known_hash or Contract.row_hash(row)) then style=draft.style end
    return (style==1 or style==2) and style or 0
end
local function publish_appearances(host,s,appearances)
    local previous=s.local_marks.appearances
    s.local_marks.appearances=appearances
    if not previous and not appearances then return end
    local changed=false
    for _,record in ipairs(s.records) do
        local id=record.bookmarkId
        if not record.thoughtId and (previous and previous[id] or appearances and appearances[id]) then
            local style=mark_style(s,record.note)
            if style~=record.style then record.style=style;changed=true end
        end
    end
    if changed then s.overlay:invalidate();dirty(host) end
end
local function clear(host,s)
    close_picker(s)
    s.indicator.allow_page_index=false
    s.records={};s.bookmarks={};s.painted_ranges={}
    s.overlay:setRecords({},true);s.indicator:setRecords({});publish_drafts(s);dirty(host)
end
local function metadata(host,s,entry)
    local ok,value=pcall(function()
        if s.direct then
            local e=entry or s.entry;local identity=require('weread.lib.book_file_identity').read_document(s.document,s.book)
            if not e or identity.file_id~=e.file_id or identity.book_version~=e.book_version then return nil end
            return {metadata=e.file_id..e.source_sha256..e.key,chapter_uid=e.chapter_uid,record={format=s.source_format or 'web_xhtml'}}
        end
        local xp=s.document:getXPointer();local member=Dom.member(s.document,xp)
        return member and Source.document_metadata(s.document,s.book,nil,member.render_path)
    end)
    return ok and value or nil
end
local function selected(host)
    local h=host.ui and host.ui.highlight
    return h and (h.selected_text or h.hold_pos or h.select_mode==true)
end
local function schedule(host,s,callback,lane)
    lane=lane or s
    if lane.task then UI:unschedule(lane.task) end
    local task
    task=function()
        if lane.task~=task then return end;lane.task=nil
        if not current(host,s) or s.suspended then return end
        if selected(host) then schedule(host,s,callback,lane);return end
        callback()
    end
    lane.task=task;UI:scheduleIn(.1,task)
end
local function worker(host,s,task,callback,lane)
    lane=lane or s
    lane.worker=lane.worker or require('weread.lib.memory_worker'):new{scheduler=UI,codec=host.client,max_bytes=8*1024*1024}
    local generation=lane.worker_generation
    local ok,started=pcall(lane.worker.start,lane.worker,task,function(result)
        if current(host,s) and not s.suspended and generation==lane.worker_generation then callback(result) end
    end)
    return ok and started
end
local function insert(s,records,row)
    local low,high=1,#records+1
    while low<high do
        local mid=math.floor((low+high)/2);local other=records[mid]
        local order=s.document:compareXPointers(row.pos0,other.pos0)
        if order==1 or order==0 and row.bookmarkId<other.bookmarkId then high=mid else low=mid+1 end
    end
    table.insert(records,low,row)
    return low
end
local batch,load
local function same_job(host,s,job)
    if not enabled(host,s) or not job.drafts and s.editing or job.lane.job~=job then return false end
    local m=metadata(host,s,job.entry)
    return m and m.metadata==job.metadata
end
batch=function(host,s,job)
    if not same_job(host,s,job) then return end
    local lane=job.lane
    if job.cursor>#job.rows then
        lane.job=nil;lane.complete=true
        if not job.drafts then s.indicator.allow_page_index=true end
        return
    end
    local rows={};for i=job.cursor,math.min(#job.rows,job.cursor+Task.BATCH-1) do rows[#rows+1]=job.rows[i] end
    local fetch_source=s.direct and not job.drafts and not s.disconnected and not LocalExport.in_local_resume(host)
    if fetch_source then job.source_cursor=job.cursor end
    job.cursor=job.cursor+#rows
    local started=worker(host,s,function()
        if s.direct then
            local online
            if fetch_source then online=function() return host.isNetworkOnline and host:isNetworkOnline() or false end end
            return Task.prepare_direct(host.client,host.settings,host.library_db,s.file,job.entry,job.metadata,rows,online,
                job.drafts and job.entry.source_sha256 or nil)
        end
        return Task.prepare(s.file,s.book,job.metadata,rows)
    end,function(result)
        if not same_job(host,s,job) then return end
        job.source_cursor=nil
        if type(result)~='table' or result.metadata~=job.metadata or type(result.rows)~='table' then lane.job=nil;return end
        if s.direct then
            if result.format~='web_xhtml' and result.format~='web_txt' or lane.source_format and result.format~=lane.source_format then
                lane.job=nil;return
            end
            lane.source_format=result.format
        end
        local originals={}
        for _,row in ipairs(rows) do
            originals[row.bookmarkId]={row=row,hash=not row.draft_thought_hash and Contract.row_hash(row),
                bookmark=row.type==0 or nil,text=row.markText,note=job.thoughts[row.bookmarkId] or row}
        end
        local expected={}
        if #result.rows>Task.BATCH then lane.job=nil;return end
        for _i,row in ipairs(result.rows) do
            local original=type(row)=='table' and originals[row.bookmarkId]
            if original and original.row.draft_thought_hash then
                local quote,base=row.draft_quote,original.row
                if type(quote)~='string' or #quote==0 or #quote>4096 then lane.job=nil;return end
                local checked={bookmarkId=base.draft_reference,type=1,chapterUid=base.chapterUid,range=base.range,markText=quote}
                if require('weread.lib.thought_edit_contract').reference_hash('create',checked)~=base.draft_thought_hash then
                    lane.job=nil;return
                end
                checked.bookmarkId=row.bookmarkId
                original.hash=Contract.row_hash(checked);original.text=quote
            end
            if not original or expected[row.bookmarkId] or original.hash~=row.reference_hash or original.bookmark~=row.bookmark then lane.job=nil;return end
            expected[row.bookmarkId]=row
        end
        local pending,points,verify={},{},{}
        local last_yield=os.clock()
        local thread=coroutine.create(function()
            local options={is_current=function() return same_job(host,s,job) end,
                source_format=s.direct and result.format=='web_txt' and 'web_txt' or nil,
                yield=function() if os.clock()-last_yield>=.02 then coroutine.yield();last_yield=os.clock() end end}
            job.index=job.index or (s.direct and Dom.open_direct_prepared(s.document,s.book,job.uid,s.identity,options)
                or not s.direct and Dom.open_prepared(s.document,s.book,job.metadata,options))
            if not job.index then return false end
            for _i,row in ipairs(result.rows) do
                local original=originals[row.bookmarkId]
                if row.bookmark then
                    local point,reason
                    if not job.direct_search then point,reason=job.index:locate_anchor(row.anchor) end
                    if s.direct and (job.direct_search or reason=='source_dom/walk_diverged') then
                        job.direct_search=true
                        point=job.index:locate_point_search(row.anchor,original.text,Task.MAX_NATIVE_BYTES)
                    end
                    if point and point.co==row.anchor.co then
                        points[#points+1]={bookmarkId=row.bookmarkId,pos0=point.xpointer,chapter_uid=job.uid,
                            range=job.ranges[row.bookmarkId],note=original.note,draft=job.drafts and job.drafts[row.bookmarkId] or nil}
                    end
                else
                    local span,reason
                    if not job.direct_search then span,reason=job.index:locate_span(row.first_anchor,row.last_anchor,Task.MAX_NATIVE_BYTES) end
                    if s.direct and (job.direct_search or reason=='source_dom/walk_diverged') then
                        job.direct_search=true
                        span=job.index:locate_span_search(row.first_anchor,row.last_anchor,original.text,Task.MAX_NATIVE_BYTES)
                    end
                    if span then
                        pending[row.bookmarkId]={bookmarkId=row.bookmarkId,thoughtId=original.note.reviewId,note=original.note,
                            pos0=span.pos0,pos1=span.pos1,chapter_uid=job.uid,
                            range=job.ranges[row.bookmarkId],style=job.styles[row.bookmarkId],
                            draft=job.drafts and job.drafts[row.bookmarkId] or nil}
                        verify[#verify+1]={bookmarkId=row.bookmarkId,text=span.text,normalized_sha256=expected[row.bookmarkId].normalized_sha256}
                    end
                end
                if os.clock()-last_yield>=.02 then coroutine.yield();last_yield=os.clock() end
            end
            return true
        end)
        local advance
        advance=function()
            if not same_job(host,s,job) then return end
            local ok,value=coroutine.resume(thread)
            if not ok then lane.job=nil;return end
            if coroutine.status(thread)~='dead' then schedule(host,s,advance,lane);return end
            if not value then lane.job=nil;return end
            local function finish(ids)
                if not same_job(host,s,job) then return end
                if type(ids)~='table' then lane.job=nil;return end
                local seen,first_changed={}
                for _i,id in ipairs(ids) do if pending[id] and not seen[id] then
                    local record=pending[id]
                    if not job.drafts and not record.thoughtId then
                        record.style=mark_style(s,record.note,originals[id].hash)
                        s.painted_ranges[record.range]=true
                    end
                    local at=insert(s,lane.records,record);first_changed=math.min(first_changed or at,at);seen[id]=true
                end end
                for _,row in ipairs(points) do insert(s,lane.bookmarks,row) end
                if first_changed and not job.drafts then s.overlay:setRecords(s.records,true,first_changed) end
                if #points>0 then
                    if job.drafts then s.indicator:setDrafts(lane.bookmarks) else s.indicator:setRecords(s.bookmarks) end
                end
                local changed=first_changed and publish_drafts(s)
                if changed or first_changed and not job.drafts or #points>0 then dirty(host) end
                schedule(host,s,function() batch(host,s,job) end,lane)
            end
            if #verify==0 then finish({})
            elseif not worker(host,s,function() return Task.verify(verify) end,finish,lane) then lane.job=nil end
        end
        schedule(host,s,advance,lane)
    end,lane)
    if not started then lane.job=nil end
end
-- DNS resolution may block even when Wi-Fi is connected. Probe in a separate
-- worker, without cancelling the currently visible notes or their preparation.
local function probe_network(host,s)
    local now=os.time()
    if s.disconnected or s.probing or now<(s.next_network_probe or 0) or not host.isNetworkOnline
        or LocalExport.in_local_resume(host) then return end
    s.next_network_probe=now+NETWORK_RECHECK_SECONDS
    s.probe_worker=s.probe_worker or require('weread.lib.memory_worker'):new{scheduler=UI,codec=host.client}
    local generation=s.generation
    s.probing=true
    local ok,started=pcall(s.probe_worker.start,s.probe_worker,function()
        return {online=host:isNetworkOnline() and true or false}
    end,function(result)
        if generation==s.generation then s.probing=false end
        if not s.disconnected and current(host,s) and not s.suspended and not s.editing and not s.loading and enabled(host,s)
            and generation==s.generation and not s.remote_attempted and type(result)=='table' and result.online==true then
            cancel_work(host,s);s.loading=false;load(host,s,true)
        end
    end)
    if not ok or not started then s.probing=false end
end
local function retain_drafts(records,drafts,current_ids)
    local count=#records
    for index=count,1,-1 do
        local record=records[index]
        local draft=drafts[record.bookmarkId]
        if draft and draft.token==record.draft.token then current_ids[record.bookmarkId]=true
        else table.remove(records,index) end
    end
    return #records~=count
end
local function update_drafts(host,s)
    if not enabled(host,s) then return end
    local lane=s.local_marks
    if not lane.loaded then
        if lane.loading then return end
        lane.loading=true
        local started=worker(host,s,function()
            local rows,appearances=require('weread.lib.mark_draft').rows(host.library_db,host.client,s.book,s.direct)
            local journal=require('weread.lib.thought_edit_store'):new(host.library_db,host.client)
            local Selection=require('weread.lib.selection_reference')
            for _,draft in ipairs(journal:selection_previews(s.book) or {}) do
                local ref=Selection.parse(draft.reference_id)
                if ref then
                    local row={bookmarkId='\2'..draft.reference_id,type=1,chapterUid=tonumber(ref.chapter_uid),range=ref.range,
                        source=ref,draft_reference=draft.reference_id,draft_thought_hash=draft.base_hash,style=4}
                    rows[#rows+1]={row=row,draft_key=draft.draft_key,token=draft.token,preview=draft.preview,thought=true}
                end
            end
            local entry
            if s.direct and #rows>0 then
                entry=require('weread.lib.native_direct_cache').identify(host.settings,s.scope.vid,s.file,function()
                    return host.settings:auth_scope_matches(s.scope)
                end)
            end
            return {rows=rows,entry=entry,appearances=appearances}
        end,function(result)
            lane.loading=false;lane.loaded=true
            lane.rows=type(result)=='table' and result.rows or {}
            lane.entry=type(result)=='table' and result.entry or nil
            publish_appearances(host,s,type(result)=='table' and result.appearances or nil)
            update_drafts(host,s)
        end,lane)
        if not started then lane.loading=false end
        return
    end
    local m=#lane.rows>0 and (not s.direct or lane.entry) and metadata(host,s,lane.entry) or nil
    local next_metadata=m and m.metadata
    if lane.metadata==next_metadata and (lane.job or lane.complete) then return end
    cancel_lane(lane)
    local moved=lane.metadata~=next_metadata
    if moved then lane.records={};lane.bookmarks={};lane.metadata=next_metadata end
    local sha=m and (s.direct and lane.entry.source_sha256 or m.record.raw_sha256)
    local drafts,rows,ranges,styles,thoughts={},{},{},{},{}
    if sha then for _,draft in ipairs(lane.rows) do
        local row=draft.row
        if row.source.chapter_uid==m.chapter_uid and row.source.raw_sha256==sha then
            drafts[row.bookmarkId]={draft_key=draft.draft_key,token=draft.token,thought=draft.thought}
            if draft.thought then thoughts[row.bookmarkId]={content=draft.preview} end
        end
    end end
    local current_ids={}
    retain_drafts(lane.records,drafts,current_ids)
    local changed=publish_drafts(s)
    if retain_drafts(lane.bookmarks,drafts,current_ids) or moved and #s.indicator.drafts>0 then
        s.indicator:setDrafts(lane.bookmarks)
        changed=true
    end
    if changed then dirty(host) end
    for _,draft in ipairs(lane.rows) do
        local row=draft.row
        local id=row.bookmarkId
        if drafts[id] and not current_ids[id] then
            rows[#rows+1]=row;ranges[id]=row.range;styles[id]=row.style
        end
    end
    lane.complete=#rows==0
    if lane.complete then return end
    local job={lane=lane,entry=lane.entry,metadata=m.metadata,uid=m.chapter_uid,rows=rows,ranges=ranges,styles=styles,
        thoughts=thoughts,drafts=drafts,cursor=1}
    lane.job=job
    schedule(host,s,function() batch(host,s,job) end,lane)
end
function M.update(host)
    local s=host._personal_marks;if not s then return end
    local show=enabled(host,s)
    if s.overlay.enabled~=show then s.overlay:setEnabled(show);dirty(host) end
    if s.indicator.enabled~=show then s.indicator:setEnabled(show);dirty(host) end
    local lane=s.local_marks
    if lane.overlay.enabled~=show then lane.overlay:setEnabled(show);dirty(host) end
    if not show then
        close_picker(s)
        cancel_note_open(host,s)
        cancel_note_open(host,lane)
        if s.job or s.task or s.loading or s.probing then cancel_work(host,s);s.loading=false;s.metadata=nil;s.complete=false end
        if lane.job or lane.loading or lane.task then cancel_lane(lane);lane.complete=false end
        return
    end
    update_drafts(host,s)
    if s.editing or s.loading then return end
    if s.direct and s.loaded and not s.remote_attempted then probe_network(host,s) end
    if not s.snapshot and not s.loaded then
        load(host,s,not s.remote_attempted and 'detect' or false);return
    end
    local m=metadata(host,s)
    if not m or not m.record or m.record.format~='web_xhtml' and m.record.format~='web_txt' then
        cancel_work(host,s);s.metadata=nil;clear(host,s);return
    end
    if s.metadata==m.metadata and (s.job or s.complete) then return end
    cancel_work(host,s);s.metadata=m.metadata;s.complete=false;clear(host,s)
    if not s.snapshot and not s.thought_snapshot then return end
    local uid=m.chapter_uid;local rows,ranges,styles,thoughts={},{},{},{}
    for _i,row in ipairs(Chapters.rows(s,'snapshot',uid)) do
        if row.type==1 or row.type==0 then
            rows[#rows+1]=row;ranges[row.bookmarkId]=row.range
        end
    end
    -- Prefix with a control byte: validated bookmark IDs cannot contain one,
    -- so a thought and a mark can never alias in worker results.
    if s.direct then for _i,row in ipairs(Chapters.rows(s,'thought_snapshot',uid)) do
        if require('weread.lib.my_thought_target').can_locate(row) then
            local key='\1'..row.reviewId
            rows[#rows+1]={bookmarkId=key,type=1,chapterUid=row.chapterUid,markText=row.abstract,range=row.range}
            ranges[key]=row.range;styles[key]=3;thoughts[key]=row
        end
    end end
    table.sort(rows,function(a,b) return a.bookmarkId<b.bookmarkId end)
    local job={lane=s,entry=s.entry,metadata=m.metadata,uid=uid,rows=rows,ranges=ranges,styles=styles,thoughts=thoughts,cursor=1};s.job=job
    schedule(host,s,function() batch(host,s,job) end)
end
load=function(host,s,online)
    if s.disconnected or LocalExport.in_local_resume(host) then online=false end
    s.loading=true
    s.loading_remote=online and 'marks' or nil
    if online==true then s.remote_attempted=true end
    if online=='detect' then s.next_network_probe=os.time()+NETWORK_RECHECK_SECONDS end
    local started=worker(host,s,function()
        local checked_online=online==true or online=='detect' and host.isNetworkOnline and host:isNetworkOnline() or false
        local entry
        if s.direct then
            entry=require('weread.lib.native_direct_cache').identify(host.settings,s.scope.vid,s.file,function()
                return host.settings:auth_scope_matches(s.scope)
            end)
            if not entry or entry.book_id~=s.book or entry.file_id~=s.identity.file_id
                or entry.book_version~=s.identity.book_version then return {error='file_changed'} end
        end
        local access=checked_online and require('weread.lib.native_read_access').capture(host.settings)
        local value=Task.load(host.client,host.library_db,s.book,access,checked_online)
        value.entry=entry;value.checked_online=checked_online
        value.access_fingerprint=access and access.fingerprint or false
        return value
    end,function(result)
        s.loading=false;s.loading_remote=nil
        local checked_online=type(result)=='table' and result.checked_online==true
        local fingerprint=type(result)=='table' and result.access_fingerprint
        if checked_online then s.remote_attempted=true end
        if s.direct then
            local entry=type(result)=='table' and result.entry
            if not entry or not require('weread.lib.native_direct_cache').valid_entry(entry,s.book,s.scope.vid)
                or entry.file_id~=s.identity.file_id or entry.book_version~=s.identity.book_version then
                s.loaded=false;s.entry=nil;s.snapshot=nil;s.thought_snapshot=nil
                s._mark_chapters=nil;s._thought_chapters=nil;clear(host,s);return
            end
            s.entry=entry
        end
        s.loaded=true
        local value
        if type(result)=='table' and result.refreshed then
            local saved
            value,saved=Cache:new(host.library_db,host.client):writeProjected(result.snapshot,s.book)
            if value and not saved then load(host,s,false);return end
        else
            local ok;ok,value=pcall(Marks.validate,host.client,type(result)=='table' and result.snapshot,s.book)
            if not ok then value=nil end
        end
        local function accept(thoughts,valid)
            s.snapshot=value;s._mark_chapters=nil
            if valid then s.thought_snapshot=thoughts;s._thought_chapters=nil end
            s.metadata=nil;M.update(host)
        end
        if s.direct then
            -- Fetch separately so two independently bounded note sets cannot
            -- overflow the worker pipe when both contain many entries. Bind
            -- the second read to the first grant without copying credentials
            -- over the pipe or reading their file on the reader event loop.
            s.loading=true
            s.loading_remote=checked_online and 'thoughts' or nil
            local started_thoughts=worker(host,s,function()
                local access
                if checked_online and type(fingerprint)=='string' then
                    local candidate=require('weread.lib.native_read_access').capture(host.settings)
                    if candidate and candidate.fingerprint==fingerprint then access=candidate end
                end
                return Task.load_thoughts(host.client,host.library_db,s.book,access,checked_online)
            end,function(result_thoughts)
                s.loading=false;s.loading_remote=nil
                local valid,thoughts
                if type(result_thoughts)=='table' and result_thoughts.refreshed then
                    local saved
                    thoughts,saved=Cache:new(host.library_db,host.client,'thoughts'):writeProjected(result_thoughts.snapshot,s.book)
                    valid=thoughts~=nil and saved
                else
                    valid,thoughts=pcall(require('weread.lib.my_cloud_thoughts').validate,host.client,
                        type(result_thoughts)=='table' and result_thoughts.snapshot,s.book)
                end
                accept(thoughts,valid)
            end)
            if started_thoughts then return end
            s.loading=false;s.loading_remote=nil
        end
        accept()
    end)
    if not started then s.loading=false;s.loading_remote=nil end
    return started
end
function M.attach(host)
    M.detach(host)
    if not host.settings or not host.settings.get_auth_scope or not host.library_db or not host.detectWeReadBook then return false end
    local document=host.ui and host.ui.document;local book=Marks.display_id(host:detectWeReadBook())
    local direct,identity=false,nil
    if document and not book and require('weread.lib.native_direct_path').contains(host.settings,document.file) then
        local ok,raw=pcall(document.getDocumentFileContent,document,require('weread.lib.book_file_identity').PATH)
        local parsed=ok and require('weread.lib.book_file_identity').decode(raw)
        if parsed and parsed.chapter_count==1 and Marks.id(parsed.book_id) then
            book=parsed.book_id;identity=require('weread.lib.book_file_identity').read_document(document,book)
            direct=identity.file_id==parsed.file_id and identity.book_version==parsed.book_version
            if not direct then book=nil end
        end
    end
    local scope=host.settings:get_auth_scope();local account=host.library_db and host.library_db:accountKey()
    if not document or not book or not account or not scope or not host.settings:auth_scope_matches(scope)
        or not document.info or document.info.has_pages or not host.ui.view or not host.ui.view.registerViewModule then return false end
    local s={book=book,document=document,file=document.file,scope=scope,account=account,session=host._reader_session_gen,generation=0,
        records={},bookmarks={},painted_ranges={},loading=true,direct=direct,identity=identity}
    local screen=require('device').screen;local BB=require('ffi/blitbuffer')
    local painter=require('weread.ui.personal_mark_painter')
    local style={width=math.max(1,screen:scaleBySize(1)),wave_step=math.max(1,screen:scaleBySize(1)),color=BB.Color8(0)}
    local overlay=Overlay:new{records={},painter=painter.paint,prepare_painter=painter.prepare,style=style}
    local drafts=Overlay:new{records={},painter=painter.paint,prepare_painter=painter.prepare,style=style}
    local indicator=require('weread.ui.bookmark_indicator'):new{scale=function(n) return screen:scaleBySize(n) end,
        color=BB.Color8(0),allow_page_index=false}
    s.overlay=overlay;s.indicator=indicator;s.local_marks={overlay=drafts,records={},bookmarks={},generation=0};host._personal_marks=s
    for _i,layer in ipairs({overlay,indicator,drafts}) do
        local paint=layer.paintTo
        function layer:paintTo(...)
            local show=enabled(host,s);if self.enabled~=show then self:setEnabled(show) end;return paint(self,...)
        end
    end
    host.ui.view:registerViewModule(M.KEY,overlay)
    host.ui.view:registerViewModule(M.BOOKMARK_KEY,indicator)
    host.ui.view:registerViewModule(M.DRAFT_KEY,drafts)
    schedule(host,s,function()
        load(host,s,enabled(host,s) and 'detect' or false)
    end)
    schedule(host,s,function() update_drafts(host,s) end,s.local_marks)
    return true
end
function M.detach(host)
    local s=host._personal_marks;host._personal_marks=nil
    if not s then return end
    cancel_work(host,s);cancel_note_open(host,s.local_marks);cancel_lane(s.local_marks);close_picker(s)
    s.overlay:setEnabled(false);s.indicator:setEnabled(false)
    s.local_marks.overlay:setEnabled(false)
    if host.ui and host.ui.view and host.ui.view.view_modules then
        host.ui.view.view_modules[M.KEY]=nil;host.ui.view.view_modules[M.BOOKMARK_KEY]=nil
        host.ui.view.view_modules[M.DRAFT_KEY]=nil
    end
    dirty(host)
end
function M.pause(host)
    local s=host._personal_marks;if not s then return end
    s.editing=true;s.loading=false;cancel_work(host,s);close_picker(s)
end
function M.changed(host,snapshot)
    local s=host._personal_marks
    if not s or not current(host,s) or type(snapshot)~='table' or snapshot.book_id~=s.book then return end
    local ok,value=pcall(Marks.validate,host.client,snapshot,s.book);if not ok then return end
    cancel_work(host,s);s.loading=false;s.loaded=true;s.snapshot=value;s._mark_chapters=nil;s.metadata=nil;s.editing=false;s.complete=false;clear(host,s);M.update(host)
end
function M.drafts_changed(host,book)
    local s=host._personal_marks
    if not s or not current(host,s) or s.book~=book then return end
    local lane=s.local_marks
    cancel_lane(lane);cancel_note_open(host,lane);close_picker(s)
    lane.loaded=false;lane.complete=false
    if enabled(host,s) then update_drafts(host,s) end
end
function M.thoughts_changed(host,snapshot)
    local s=host._personal_marks
    if not s or not s.direct or not current(host,s) or type(snapshot)~='table' or snapshot.book_id~=s.book then return end
    local ok,value=pcall(require('weread.lib.my_cloud_thoughts').validate,host.client,snapshot,s.book);if not ok then return end
    cancel_work(host,s);s.loading=false;s.thought_snapshot=value;s._thought_chapters=nil;s.metadata=nil;s.complete=false;clear(host,s);M.update(host)
end
function M.resume(host)
    local s=host._personal_marks;if not s or not s.editing then return end
    s.editing=false;s.metadata=nil
    if s.suspended then return end
    if not s.snapshot then load(host,s,false) else M.update(host) end
end
function M.suspend(host)
    local s=host._personal_marks;if not s then return end
    s.suspended=true;s.loading=false;cancel_work(host,s);cancel_note_open(host,s.local_marks);cancel_lane(s.local_marks);close_picker(s)
    s.overlay:setEnabled(false);s.indicator:setEnabled(false);s.local_marks.overlay:setEnabled(false)
end
function M.wake(host)
    local s=host._personal_marks;if not s then return end
    s.suspended=false;s.metadata=nil;s.complete=false
    s.local_marks.loaded=false;s.local_marks.complete=false
    if enabled(host,s) and not s.snapshot then load(host,s,false) end
    M.update(host)
end
function M.network_connected(host)
    local s=host._personal_marks
    if not s or LocalExport.in_local_resume(host) then return end
    local retry=s.direct or s.disconnected and not s.remote_attempted
    s.disconnected=false
    if not retry or not enabled(host,s) or s.editing then return end
    cancel_work(host,s);s.loading=false;load(host,s,true)
end
function M.network_disconnected(host)
    local s=host._personal_marks
    if not s then return end
    s.disconnected=true
    if not current(host,s) then return end
    if s.probing then s.probe_worker:cancel();s.probing=false end
    if s.loading_remote then
        cancel_worker(s)
        s.loading=false;s.loading_remote=nil;s.remote_attempted=false
        if not s.complete and enabled(host,s) and not s.editing then load(host,s,false) end
        return
    end
    local job=s.job
    if job and job.source_cursor then
        -- Previously projected batches still match this document. Retry only
        -- the interrupted batch, now with access limited to local sources.
        cancel_worker(s)
        job.cursor,job.source_cursor=job.source_cursor,nil
        schedule(host,s,function() batch(host,s,job) end)
    end
end
function M.invalidate(host)
    local s=host._personal_marks;if not s then return end
    s.overlay:invalidate();s.indicator:invalidate();s.local_marks.overlay:invalidate();M.update(host)
end
function M.available(host)
    local s=host._personal_marks;if not s or not current(host,s) then return false end
    if #s.records>0 or #s.bookmarks>0 or #s.local_marks.records>0 or #s.local_marks.bookmarks>0 then return true end
    if s.complete then return false end
    local m=metadata(host,s);if not m or not m.record or m.record.format~='web_xhtml' and m.record.format~='web_txt' then return false end
    for _i,row in ipairs(Chapters.rows(s,'snapshot',m.chapter_uid)) do
        if require('weread.lib.my_mark_target').can_locate(row)
            or require('weread.lib.bookmark_point').can_locate(row,not Marks.id(s.book) or m.record.format=='web_txt') then return true end
    end
    if s.direct then for _i,row in ipairs(Chapters.rows(s,'thought_snapshot',m.chapter_uid)) do
        if require('weread.lib.my_thought_target').can_locate(row) then return true end
    end end
    return false
end
local function open_record(host,s,record,bookmark,view_current)
    if record.draft then
        if bookmark then
            return host:showMyCloudBookmarks(s.book,{source=s.local_marks,current=view_current,local_draft=record.draft})
        end
        if record.draft.thought then
            local request={book_id=s.book,key=record.draft.draft_key,token=record.draft.token,operation='create',selection=true,
                local_source={file=s.file,entry=s.local_marks.entry}}
            return host:showMyCloudMarks(s.book,{source=s.local_marks,current=view_current,resume_draft=request})
        end
        return host:showMyCloudMarks(s.book,{source=s.local_marks,current=view_current,local_draft=record.draft})
    end
    local method=bookmark and 'showMyCloudBookmarks' or record.thoughtId and 'showMyCloudThoughts' or 'showMyCloudMarks'
    return host[method](host,s.book,{source=s,current=view_current,on_open=function(owner)
        for _,item in ipairs(owner.menu.item_table) do
            if item.my_note_id==(record.thoughtId or record.bookmarkId) then item.callback();return end
        end
        if owner.value then
            if record.thoughtId then M.thoughts_changed(host,owner.value) else M.changed(host,owner.value) end
        end
    end})
end
local function note_preview(row,thought)
    if not row then return '' end
    local value=thought and row.content or row.markText
    if type(value)~='string' or value=='' then value=row.abstract end
    if type(value)~='string' or value=='' then return '' end
    value=value:gsub('[%z%c]',' '):gsub('%s+',' ')
    local shortened=require('weread.lib.protocol').utf8_substr(value,48)
    return #shortened<#value and shortened..'…' or shortened
end
local function choose_records(host,s,records,bookmarks,pos)
    local generation,position=s.generation,s.document:getXPointer()
    local draft_generation=s.local_marks.generation
    local function view_current(record)
        return enabled(host,s) and s.document:getXPointer()==position
            and (record.draft and s.local_marks.generation==draft_generation or not record.draft and s.generation==generation)
    end
    local function open(record)
        return open_record(host,s,record,bookmarks,function() return view_current(record) end)
    end
    if #records==1 then return open(records[1]) end
    if type(host.showList)~='function' then return false end
    cancel_note_open(host,s)
    cancel_note_open(host,s.local_marks)
    close_picker(s)
    local _=require('weread.lib.i18n').tr
    local items,menu={}
    for index,record in ipairs(records) do
        local local_thought=record.draft and record.draft.thought
        local preview=note_preview(record.note,record.thoughtId~=nil or local_thought)
        local label=_(bookmarks and (record.draft and 'Local bookmark draft' or 'Bookmark')
            or record.thoughtId and 'Thought' or local_thought and 'Local thought draft'
            or record.draft and 'Local highlight draft' or 'Highlight')..' '..index
        items[#items+1]={text=preview~='' and label..': '..preview or label,my_note_id=record.thoughtId or record.bookmarkId,
            my_note_kind=bookmarks and (record.draft and 'bookmark_draft' or 'bookmark')
                or record.thoughtId and 'thought' or local_thought and 'thought_draft' or 'mark',
            callback=function()
                if s.picker~=menu then return end
                close_picker(s)
                if not view_current(record) then return end
                if bookmarks then
                    local still_visible=false
                    for _,item in ipairs(s.indicator:hitTestAll(pos)) do if item==record then still_visible=true;break end end
                    if not still_visible then return end
                end
                open(record)
            end}
    end
    menu=host:showList(_('WeRead notes'),items,nil,{thought_text=true})
    s.picker=menu
    if menu then
        local on_close=menu.onCloseWidget
        menu.onCloseWidget=function(instance,...)
            if s.picker==instance then s.picker=nil end
            if on_close then return on_close(instance,...) end
        end
    end
    return menu~=nil
end
function M.tap(host,ges,bookmarks_only)
    local s=host._personal_marks;if not s or not enabled(host,s) or not ges or not ges.pos then return false end
    local bookmarks=s.indicator:hitTestAll(ges.pos)
    if #bookmarks>0 then return choose_records(host,s,bookmarks,true,ges.pos) end
    if bookmarks_only then return false end
    local records=s.overlay:hitTestAll(ges.pos)
    for _,record in ipairs(s.local_marks.overlay:hitTestAll(ges.pos)) do records[#records+1]=record end
    if #records==0 then return false end
    return choose_records(host,s,records,false,ges.pos)
end
return M
