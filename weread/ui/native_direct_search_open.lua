-- Resolve a local-only search hit in a verified chapter, including across readers.
local UI=require('ui/uimanager')
local Cache=require('weread.lib.native_direct_cache')
local Search=require('weread.lib.native_direct_search')
local Context=require('weread.lib.source_context')
local Identity=require('weread.lib.book_file_identity')
local Open=require('weread.ui.cached_chapter_open')
local _=require('weread.lib.plugin_util').tr
local M={}
local function location(reader,doc) return Context.location(doc,reader.view and reader.view.view_mode) end
function M.cancel(host)
    local incoming=host._native_direct_search_incoming;host._native_direct_search_incoming=nil
    if incoming and incoming.task then UI:unschedule(incoming.task) end
    local ctx=host._native_direct_search_open;host._native_direct_search_open=nil
    if not ctx then return end
    if ctx.task then UI:unschedule(ctx.task) end
    if ctx.worker then ctx.worker:cancel() end
    if ctx.busy and host.busy_message==ctx.busy then host:closeBusy() end
    ctx.thread=nil
    if ctx.callbacks then ctx.callbacks.on_finish() end
end
function M.on_view_changed(host)
    local incoming=host._native_direct_search_incoming
    if incoming and (host.ui~=incoming.reader or incoming.reader.document~=incoming.document
        or not Context.same_location(incoming.location,location(incoming.reader,incoming.document))) then M.cancel(host);return end
    local ctx=host._native_direct_search_open
    if ctx and not ctx.committing and ctx.current and not ctx.current() then M.cancel(host) end
end
function M.start(host,entry,hit,keyword,ignore_case,callbacks,same_copy,departure)
    local reader,settings,library=host.ui,host.settings,host.library_db
    local doc=reader and reader.document;local scope=settings:get_auth_scope()
    local at=doc and location(reader,doc);local account=library and library:accountKey()
    if not at or not scope or not account or not settings:auth_scope_matches(scope)
        or not Cache.valid_entry(entry,entry and entry.book_id,scope.vid)
        or type(hit)~='table' or hit.chapter_uid~=entry.chapter_uid or type(hit.byte)~='number'
        or hit.byte%1~=0 or hit.byte<1 or type(hit.file_id)~='string' or #hit.file_id~=64
        or not hit.file_id:match('^[a-f0-9]+$') or type(hit.anchor)~='table'
        or type(keyword)~='string' or #keyword<1 or #keyword>160 or type(ignore_case)~='boolean' then return false end
    M.cancel(host)
    local ctx={reader=reader,document=doc,file=doc.file,scope=scope,session=host._reader_session_gen or 0,
        account=account,location=at,started=os.time(),callbacks=callbacks}
    host._native_direct_search_open=ctx
    local source_stamp=Open.active_file_stamp(host,ctx.file)
    local function active()
        return host.settings==settings and host.library_db==library
            and settings:auth_scope_matches(scope) and library:accountKey()==account
    end
    local function reader_current()
        return not host._weread_suspended and host.ui==reader and reader.document==doc and doc.file==ctx.file
            and (host._reader_session_gen or 0)==ctx.session and active()
            and Context.same_location(at,location(reader,doc))
    end
    local function current()
        local age=os.time()-ctx.started
        return host._native_direct_search_open==ctx and age>=0 and age<=180 and reader_current()
            and (not callbacks or callbacks.is_current())
    end
    ctx.current=current
    local function notice()
        host:showInfo(_('Could not locate this downloaded search result. The cached chapter may have changed.'))
    end
    local function fail()
        if host._native_direct_search_open~=ctx then return end
        local visible=current();M.cancel(host)
        if visible then notice() end
    end
    host:showBusy(_('Locating search result…'),function() M.cancel(host) end);ctx.busy=host.busy_message
    local ok,worker=pcall(function() return require('weread.lib.memory_worker'):new{
        scheduler=UI,codec=host.client,max_bytes=1024*1024,timeout=180} end)
    if not ok then fail();return false end
    ctx.worker=worker
    local file_id=hit.file_id
    local function run(task,done)
        local called,started=pcall(worker.start,worker,task,function(result)
            if host._native_direct_search_open~=ctx then return end
            if not current() then M.cancel(host);return end
            local file=type(result)=='table' and result.file
            local target=type(result)=='table' and result.entry
            if type(file)~='table' or file.file_id~=file_id or not Cache.valid_entry(target,entry.book_id,scope.vid)
                or not Search.same_hit_copy(entry,target) or not Cache.open_current(host.settings,scope.vid,target,file) then
                fail();return
            end
            -- A verified archive can be a replacement for the file CRE already rendered.
            if file.path==ctx.file and Open.active_file_stamp(host,file.path)~=file.open_snapshot.archive then
                fail();return
            end
            done(result,target)
        end)
        if not called or not started then fail();return false end
        return true
    end
    local function locate(result,target)
        local path,anchor=result.file.path,result.hit.anchor
        if path~=doc.file then
            local used=false;local started=os.time()
            local epoch=host.discovery_epoch or 0
            local committed=false
            local origin
            local archive=result.file.open_snapshot.archive
            local function copies_current()
                return source_stamp and Open.active_file_stamp(host,ctx.file)==source_stamp
                    and Cache.open_current(settings,scope.vid,target,result.file)
            end
            local function dispatch_guard(closed)
                local expected_epoch=closed and epoch+1 or epoch
                if not current() or (host.discovery_epoch or 0)~=expected_epoch or not copies_current() then return false end
                if not closed then return true end
                if callbacks then callbacks.on_commit() end
                M.cancel(host)
                -- Closing the results can also run a native widget callback.
                committed=reader_current() and host.discovery_epoch==expected_epoch and copies_current()
                if not committed and reader_current() then notice() end
                if committed then origin=require('weread.ui.mark_navigation_return').capture(host,account,scope,'search') end
                return committed
            end
            local function handoff(next_reader)
                if used then return false end;used=true
                local age=os.time()-started;local next_host=next_reader and next_reader.weread
                local next_doc=next_host and next_host.ui and next_host.ui.document
                if not committed or age<0 or age>180 or (host._reader_session_gen or 0)~=ctx.session+1
                    or not active() or not next_host or next_host==host
                    or not next_doc or next_doc~=next_reader.document or next_doc.file~=path
                    or not next_host.settings:auth_scope_matches(scope) or not next_host.library_db
                    or next_host.library_db:accountKey()~=account
                    or not Open.active_file_stamp(next_host,path,archive) then return false end
                local identity=Identity.read_document(next_doc,target.book_id)
                if identity.book_id~=target.book_id or identity.book_version~=target.book_version or identity.file_id~=file_id then return false end
                return M.receive(next_host,target,result.hit,keyword,ignore_case,scope,account,origin)
            end
            local pinned={}
            for key,value in pairs(target) do pinned[key]=value end
            pinned.file_id=file_id
            local after_open=require('weread.ui.native_home_resume').for_verified_open(path,pinned,scope,handoff,archive)
            host:openFile(path,after_open,nil,nil,{keep_book_search=true,dispatch_guard=dispatch_guard})
            if not committed then fail() end
            return
        end
        local identity=Identity.read_document(doc,target.book_id)
        if identity.book_id~=target.book_id or identity.book_version~=target.book_version or identity.file_id~=file_id then fail();return end
        ctx.thread=coroutine.create(function()
            local first,last=true,os.clock()
            local index=require('weread.lib.source_dom').open_direct_prepared(doc,target.book_id,target.chapter_uid,identity,{
                is_current=current,yield=function()
                    if first or os.clock()-last>=.02 then first=false;coroutine.yield();last=os.clock() end
                end})
            return index and index:locate_anchor(anchor) or nil
        end)
        local step
        step=function()
            ctx.task=nil
            if not current() then M.cancel(host);return end
            local resumed,point=coroutine.resume(ctx.thread)
            if not resumed then fail();return end
            if coroutine.status(ctx.thread)~='dead' then ctx.task=step;UI:scheduleIn(.1,step);return end
            ctx.thread=nil
            if type(point)~='table' or point.co~=anchor.co or point.book_id~=target.book_id
                or point.chapter_uid~=target.chapter_uid or point.file_id~=file_id
                or point.render_path~='OEBPS/text/chapter.xhtml' or type(point.xpointer)~='string'
                or #point.xpointer>4096 then fail();return end
            run(function()
                if Cache.recheck_search(host.settings,scope.vid,target,result.file,active) then return {file=result.file,entry=target} end
            end,function()
                ctx.committing=true
                if callbacks then callbacks.on_commit() end
                local geometry=require('weread.lib.reader_position')
                local applied=geometry.goto_xpointer(reader,point.xpointer);ctx.committing=false
                local frame=geometry.snapshot(doc,reader.view and reader.view.view_mode,
                    host.progress_sync and host.progress_sync.get_viewport_height and host.progress_sync.get_viewport_height())
                local verified=applied and geometry.contains_anchor(doc,frame,point.xpointer)
                if host._native_direct_search_open~=ctx then return end
                M.cancel(host)
                if not verified then notice() end
                if verified and departure then
                    require('weread.ui.mark_navigation_return').attach(host,departure,result.file.open_snapshot.archive)
                end
            end)
        end
        ctx.task=step;UI:scheduleIn(.1,step)
    end
    return run(function()
        return Search.resolve_hit(host.settings,scope.vid,entry,keyword,hit,ignore_case,active,same_copy)
    end,locate)
end
function M.receive(host,entry,hit,keyword,ignore_case,scope,account,departure)
    M.cancel(host)
    local reader=host.ui;local doc=reader and reader.document;local at=doc and location(reader,doc)
    if not at or not scope or not host.settings:auth_scope_matches(scope) or not host.library_db
        or host.library_db:accountKey()~=account then return false end
    local incoming={reader=reader,document=doc,location=at,session=host._reader_session_gen or 0,started=os.time()}
    incoming.task=function()
        if host._native_direct_search_incoming~=incoming then return end
        host._native_direct_search_incoming=nil
        local age=os.time()-incoming.started
        if age<0 or age>120 or host.ui~=reader or reader.document~=doc or (host._reader_session_gen or 0)~=incoming.session
            or not Context.same_location(at,location(reader,doc)) or not host.settings:auth_scope_matches(scope)
            or not host.library_db or host.library_db:accountKey()~=account then return end
        M.start(host,entry,hit,keyword,ignore_case,nil,true,departure)
    end
    host._native_direct_search_incoming=incoming;UI:scheduleIn(.1,incoming.task);return true
end
return M
