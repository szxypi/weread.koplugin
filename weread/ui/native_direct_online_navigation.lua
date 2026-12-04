-- Navigate untrusted online search results in native chapters. All source
-- verification runs in workers, and each reader handoff is one-use.
local UI=require('ui/uimanager')
local Cache=require('weread.lib.native_direct_cache')
local Resolver=require('weread.lib.native_direct_online_search_target')
local NativeAccess=require('weread.lib.native_read_access')
local WebAccess=require('weread.lib.source_currentness')
local Context=require('weread.lib.source_context')
local Identity=require('weread.lib.book_file_identity')
local Path=require('weread.lib.native_direct_path')
local NetworkLink=require('weread.lib.network_link')
local Navigation=require('weread.ui.my_mark_navigation')
local Open=require('weread.ui.cached_chapter_open')
local _=require('weread.lib.plugin_util').tr
local M={}
local function location(reader,doc) return Context.location(doc,reader.view and reader.view.view_mode) end
local function account(host) return host.library_db and host.library_db:accountKey() end
local function same_anchor(a,b)
    if type(a)~='table' or type(b)~='table' then return false end
    for _,key in ipairs({'co','text','point_offset','point_unit','basis'}) do if a[key]~=b[key] then return false end end
    return true
end
local function message(reason)
    if reason=='auth_expired' then return 'E-Ink authorization expired. Please authorize again.' end
    if reason=='web_expired' then return 'WeRead login expired. Please sign in again and retry.' end
    if reason=='rate_limited' then return 'WeRead is limiting requests. Please try again later.' end
    if reason=='not_entitled' then return 'The cloud chapter is not available to this account.' end
    if reason=='catalog_changed' then return 'The chapter list changed. Please open it again.' end
    return 'Could not locate this search result in the original text. Try downloading the chapter again.'
end
local function accesses(host,native,web,scope,owner,saved_only)
    return host.settings:auth_scope_matches(scope) and account(host)==owner
        and (saved_only or NativeAccess.matches(host.settings,native) and WebAccess.matches(host.settings,web))
end
local function current_file(host,scope,target)
    local file=target.file
    return type(file)=='table' and file.path==target.path and file.file_id==target.entry.file_id
        and Cache.open_current(host.settings,scope.vid,target.entry,file)
end
function M.cancel(host)
    local incoming=host._native_online_search_incoming;host._native_online_search_incoming=nil
    if incoming and incoming.task then UI:unschedule(incoming.task) end
    local ctx=host._native_online_search_open;host._native_online_search_open=nil
    if not ctx then return end
    if ctx.task then UI:unschedule(ctx.task) end
    if ctx.worker then ctx.worker:cancel() end
    if ctx.busy and host.busy_message==ctx.busy then host:closeBusy() end
    ctx.thread=nil
end
function M.network_disconnected(host)
    local incoming=host._native_online_search_incoming
    if incoming then incoming.saved_only=true end
    local ctx=host._native_online_search_open
    if not ctx or ctx.saved_only then return end
    ctx.saved_only=true
    if ctx.retry_saved then ctx.retry_saved() end
end
function M.on_view_changed(host)
    local incoming=host._native_online_search_incoming
    if incoming and (host.ui~=incoming.reader or incoming.reader.document~=incoming.document
        or not Context.same_location(incoming.location,location(incoming.reader,incoming.document))) then M.cancel(host);return end
    local ctx=host._native_online_search_open
    if ctx and not ctx.committing and ctx.current and not ctx.current() then M.cancel(host) end
    local owner=host._book_search_owner
    if owner and owner.native_entry and owner.navigation and owner.navigation.current
        and not owner.navigation.current() then Navigation.cancel(host,owner) end
end
local function book(host,id)
    local saved=host.settings:get_book(id) or {}
    if type(saved)~='table' then saved={} end
    local function safe(value)
        return type(value)=='string' and #value<=2048 and not value:find('[%z%c]')
            and require('weread.lib.protocol').utf8_substr(value,#value)==value and value or ''
    end
    return {book_id=id,title=safe(saved.title),author=safe(saved.author)}
end
local function resolve(host,entry,file,hit,native,web,scope,download,saved_only)
    if saved_only then return Resolver.resolve_saved(host.settings,entry,file,hit,scope) end
    local function live() return host.settings:auth_scope_matches(scope) end
    return Resolver.resolve(host.client,host.settings,entry,file,hit,native,web,live,download,book(host,entry.book_id))
end
function M.receive(host,entry,hit,native,web,scope,owner,anchor,saved_only,departure)
    M.cancel(host)
    local reader=host.ui;local doc=reader and reader.document;local at=doc and location(reader,doc)
    saved_only=saved_only or not NetworkLink.available(host)
    if not at or not Cache.valid_entry(entry,entry and entry.book_id,scope.vid)
        or not accesses(host,native,web,scope,owner,saved_only) then return false end
    local incoming={reader=reader,document=doc,location=at,session=host._reader_session_gen or 0,started=os.time(),saved_only=saved_only}
    incoming.task=function()
        if host._native_online_search_incoming~=incoming then return end
        host._native_online_search_incoming=nil
        local age=os.time()-incoming.started
        if age<0 or age>120 or host.ui~=reader or reader.document~=doc or (host._reader_session_gen or 0)~=incoming.session
            or not Context.same_location(at,location(reader,doc)) then return end
        M.open(host,entry,hit,native,web,scope,owner,anchor,incoming.saved_only,departure)
    end
    host._native_online_search_incoming=incoming;UI:scheduleIn(.1,incoming.task);return true
end
function M.open(host,entry,hit,native,web,scope,owner,expected,saved_only,departure)
    local reader=host.ui;local doc=reader and reader.document;local at=doc and location(reader,doc)
    saved_only=saved_only or not NetworkLink.available(host)
    if not at or not Cache.valid_entry(entry,entry and entry.book_id,scope.vid)
        or not accesses(host,native,web,scope,owner,saved_only) then return false end
    local identity=Identity.read_document(doc,entry.book_id)
    if identity.book_id~=entry.book_id or identity.book_version~=entry.book_version or identity.file_id~=entry.file_id then return false end
    M.cancel(host)
    local ctx={reader=reader,document=doc,file=doc.file,scope=scope,session=host._reader_session_gen or 0,
        account=owner,location=at,started=os.time(),saved_only=saved_only};host._native_online_search_open=ctx
    local function current()
        local age=os.time()-ctx.started
        return host._native_online_search_open==ctx and age>=0 and age<=180 and host.ui==reader and reader.document==doc
            and doc.file==ctx.file and (host._reader_session_gen or 0)==ctx.session
            and accesses(host,native,web,scope,owner,ctx.saved_only) and Context.same_location(at,location(reader,doc))
    end
    ctx.current=current
    local function fail(reason)
        if host._native_online_search_open~=ctx then return end
        local live=current();M.cancel(host);if live then host:showInfo(_(message(reason))) end
    end
    host:showBusy(_('Locating search result…'),function() M.cancel(host) end);ctx.busy=host.busy_message
    local ok,worker=pcall(function() return require('weread.lib.memory_worker'):new{
        scheduler=UI,codec=host.client,max_bytes=1024*1024,timeout=180} end)
    if not ok then fail();return false end;ctx.worker=worker
    local function check(done)
        ctx.saved_only=ctx.saved_only or not NetworkLink.available(host)
        if not current() then M.cancel(host);return false end
        local verification={};ctx.verification=verification
        local local_check=ctx.saved_only
        ctx.retry_saved=not local_check and function()
            ctx.verification=nil;worker:cancel();check(done)
        end or nil
        local called,started=pcall(worker.start,worker,function()
            local target,why=resolve(host,entry,ctx.file,hit,native,web,scope,false,local_check)
            return target and {target=target} or {error=why}
        end,function(value)
            if host._native_online_search_open~=ctx or ctx.verification~=verification then return end
            ctx.retry_saved=nil;ctx.verification=nil
            if not current() then M.cancel(host);return end
            local target=type(value)=='table' and value.target
            local why=type(value)=='table' and value.error
            if not target and not local_check and Resolver.is_outage(why) then
                ctx.saved_only=true;check(done);return
            end
            if type(target)~='table' or target.path~=ctx.file or not Cache.valid_entry(target.entry,entry.book_id,scope.vid)
                or target.entry.file_id~=entry.file_id or target.local_only~=true or not same_anchor(target.anchor,expected)
                or not current_file(host,scope,target)
                or not Open.active_file_stamp(host,ctx.file,target.file.open_snapshot.archive) then
                fail(type(value)=='table' and value.error);return
            end
            done(target.anchor,target.file.open_snapshot.archive)
        end)
        if not called or not started then fail();return false end;return true
    end
    local function locate(anchor)
        ctx.thread=coroutine.create(function()
            local first,last=true,os.clock()
            local index=require('weread.lib.source_dom').open_direct_prepared(doc,entry.book_id,entry.chapter_uid,identity,{
                is_current=current,source_format=anchor.basis=='raw_txt_utf16' and 'web_txt' or nil,
                yield=function() if first or os.clock()-last>=.02 then first=false;coroutine.yield();last=os.clock() end end})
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
            if type(point)~='table' or point.co~=anchor.co or point.book_id~=entry.book_id
                or point.chapter_uid~=entry.chapter_uid or point.file_id~=entry.file_id
                or point.render_path~='OEBPS/text/chapter.xhtml' or type(point.xpointer)~='string' or #point.xpointer>4096 then fail();return end
            check(function(_checked_anchor,archive)
                if not current() then M.cancel(host);return end
                local geometry=require('weread.lib.reader_position');ctx.committing=true
                local applied=geometry.goto_xpointer(reader,point.xpointer);ctx.committing=false
                local frame=geometry.snapshot(doc,reader.view and reader.view.view_mode,
                    host.progress_sync and host.progress_sync.get_viewport_height and host.progress_sync.get_viewport_height())
                local verified=applied and geometry.contains_anchor(doc,frame,point.xpointer)
                if host._native_online_search_open~=ctx then return end
                M.cancel(host)
                if verified and departure then
                    require('weread.ui.mark_navigation_return').attach(host,departure,archive)
                elseif not verified then
                    host:showInfo(_(message()))
                end
            end)
        end
        ctx.task=step;UI:scheduleIn(.1,step)
    end
    return check(locate)
end
function M.start(host,owner,hit,is_current,saved_only)
    if not owner.native_entry or not owner.menu or type(is_current)~='function' or not is_current(host,owner) then return false end
    local Target=require('weread.lib.book_search_target')
    local row=Target.row(owner.id,hit)
    if not row then return false end
    saved_only=saved_only==true or not NetworkLink.available(host)
    local function open_standard()
        return Navigation.start(host,owner,row,is_current,nil,nil,true)
    end
    local reader,settings,library=host.ui,host.settings,host.library_db
    local doc=reader and reader.document;local at=doc and location(reader,doc)
    local scope=owner.scope
    local native,web
    if not at or not scope then host:showInfo(_(message()));return false end
    if not saved_only then
        native=NativeAccess.capture(host.settings);web=WebAccess.capture(host.settings)
        if not native or native.renewal_pending then
            host:showInfo(_('Authorize or renew E-Ink login in settings, then try again.'));return false
        end
        if not web or not web.web or not accesses(host,native,web,scope,owner.account) then
            host:showInfo(_('A verified WeRead web login is required for online book search.'));return false
        end
    end
    Navigation.cancel(host,owner)
    local source_path=doc.file
    local source_stamp=Open.active_file_stamp(host,source_path)
    local menu=owner.menu
    local page,displayed_items=menu.page,menu.item_table
    local frozen={};for _,key in ipairs({'chapter_uid','start','finish','text','source_verified'}) do frozen[key]=hit[key] end
    local job={started=os.time(),location=at};owner.navigation=job
    local function reader_current(local_proof)
        return not host._weread_suspended and host.ui==reader and reader.document==doc and doc.file==source_path
            and (host._reader_session_gen or 0)==owner.session and host.settings==settings and host.library_db==library
            and accesses(host,native,web,scope,owner.account,saved_only or local_proof)
            and Context.same_location(at,location(reader,doc))
    end
    local function current(local_proof)
        local age=os.time()-job.started
        for key,value in pairs(frozen) do if hit[key]~=value then return false end end
        return owner.navigation==job and age>=0 and age<=180 and is_current(host,owner)
            and owner.menu==menu and menu.page==page and menu.item_table==displayed_items and reader_current(local_proof)
    end
    job.current=current
    if not saved_only then
        job.on_disconnect=function()
            if job.dispatching then job.disconnected=true;return true end
            if not current(true) then Navigation.cancel(host,owner);return false end
            return M.start(host,owner,hit,is_current,true)
        end
    end
    local function fail(reason)
        if owner.navigation~=job then return end
        local live=current();Navigation.cancel(host,owner);if live then host:showInfo(_(message(reason))) end
    end
    local ok,worker=pcall(function() return require('weread.lib.memory_worker'):new{
        scheduler=UI,codec=host.client,max_bytes=1024*1024,timeout=180} end)
    if not ok then fail();return false end;job.worker=worker
    local function busy()
        host:showBusy(_('Locating search result…'),function() if owner.navigation==job then Navigation.cancel(host,owner) end end)
        job.busy=host.busy_message
    end
    local run
    run=function(download)
        if job.on_disconnect and not NetworkLink.available(host) then return job.on_disconnect() end
        if not current() then Navigation.cancel(host,owner);return end
        busy()
        local called,started=pcall(worker.start,worker,function()
            local resolved,why=resolve(host,owner.native_entry,doc.file,frozen,native,web,scope,download,saved_only)
            return resolved and {target=resolved} or {error=why}
        end,function(value)
            if owner.navigation~=job then return end
            if job.on_disconnect and not NetworkLink.available(host) then return job.on_disconnect() end
            if not current() then Navigation.cancel(host,owner);return end
            if job.busy and host.busy_message==job.busy then host:closeBusy() end;job.busy=nil
            local target=type(value)=='table' and value.target
            if type(target)~='table' then
                local why=type(value)=='table' and value.error
                if not saved_only and Resolver.is_outage(why) then return job.on_disconnect() end
                if saved_only and why=='not_saved' then return open_standard() end
                if why=='not_saved' and not download then
                    local confirm
                    confirm=require('ui/widget/confirmbox'):new{
                        text=_('No matching downloaded chapter. Download it and locate this search result?'),
                        ok_text=_('Download target chapter'),cancel_text=_('Cancel'),keep_dialog_open=true,
                        ok_callback=function()
                            if not current() or job.confirm~=confirm then return end
                            job.confirm=nil;UI:close(confirm);run(true)
                        end,
                        cancel_callback=function() if owner.navigation==job and job.confirm==confirm then job.confirm=nil;Navigation.cancel(host,owner) end end}
                    job.confirm=confirm;UI:show(confirm);return
                end
                fail(why);return
            end
            if target.local_only~=true or not Path.contains(host.settings,target.path)
                or not Cache.valid_entry(target.entry,owner.id,scope.vid) or target.entry.chapter_uid~=frozen.chapter_uid
                or type(target.entry.file_id)~='string' or type(target.anchor)~='table'
                or not current_file(host,scope,target) then fail();return end
            local destination=target.path;local archive=target.file.open_snapshot.archive
            local started_at=os.time();local epoch=host.discovery_epoch or 0
            local used,committed=false,false
            local departure
            local function copies_current()
                return source_stamp and Open.active_file_stamp(host,source_path)==source_stamp
                    and current_file(host,scope,target)
            end
            local function dispatch_guard(closed)
                if not saved_only and not NetworkLink.available(host) then job.disconnected=true end
                local expected_epoch=closed and epoch+1 or epoch
                if job.disconnected or not current() or (host.discovery_epoch or 0)~=expected_epoch
                    or not copies_current() then return false end
                if not closed then return true end
                host:cancelBookSearch()
                local local_proof=not NetworkLink.available(host)
                committed=reader_current(local_proof) and host.discovery_epoch==expected_epoch and copies_current()
                if not committed and reader_current(local_proof) then host:showInfo(_(message())) end
                if committed then
                    departure=require('weread.ui.mark_navigation_return').capture(host,owner.account,scope,'search')
                end
                return committed
            end
            local function receive(next_reader)
                if used then return false end;used=true
                local age=os.time()-started_at;local next_host=next_reader and next_reader.weread
                local next_doc=next_host and next_host.ui and next_host.ui.document
                local use_saved=saved_only or job.disconnected or next_host and not NetworkLink.available(next_host)
                if not committed or age<0 or age>180 or not next_host or not next_doc
                    or next_doc~=next_reader.document or next_doc.file~=destination
                    or not accesses(host,native,web,scope,owner.account,use_saved) or not accesses(next_host,native,web,scope,owner.account,use_saved)
                    or not Open.active_file_stamp(next_host,destination,archive)
                    or not (next_host==host and next_doc==doc and (host._reader_session_gen or 0)==owner.session
                        or next_host~=host and (host._reader_session_gen or 0)==owner.session+1) then return false end
                local identity=Identity.read_document(next_doc,owner.id)
                if identity.book_id~=owner.id or identity.file_id~=target.entry.file_id
                    or identity.book_version~=target.entry.book_version then return false end
                return M.receive(next_host,target.entry,frozen,native,web,scope,owner.account,target.anchor,use_saved,departure)
            end
            if destination==source_path then
                if source_stamp~=archive or not copies_current() then fail();return end
                host:cancelBookSearch()
                committed=true;receive(reader)
            else
                local handoff=require('weread.ui.native_home_resume').for_verified_open(destination,target.entry,scope,receive,archive)
                job.dispatching=true
                host:openFile(destination,handoff,nil,nil,{keep_book_search=true,dispatch_guard=dispatch_guard})
                job.dispatching=nil
                if not committed then
                    if job.disconnected and job.on_disconnect then job.on_disconnect()
                    else fail() end
                end
            end
        end)
        if not called or not started then fail() end
    end
    run(false);return true
end
return M
