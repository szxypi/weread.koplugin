-- A native chapter becomes a home shortcut only after its account, receipt,
-- EPUB and the active document have all been checked. No cloud state is changed.
local UI=require('ui/uimanager')
local Cache=require('weread.lib.native_direct_cache')
local Path=require('weread.lib.native_direct_path')
local Identity=require('weread.lib.book_file_identity')
local Crypto=require('weread.lib.crypto')
local Context=require('weread.lib.source_context')
local Position=require('weread.lib.reader_position')
local Open=require('weread.ui.cached_chapter_open')
local _=require('weread.lib.plugin_util').tr
local M={}
local resume_openers=setmetatable({},{__mode='k'})

local function account(host,scope)
    local value=host.library_db and host.library_db:accountKey()
    if not scope or type(scope.vid)~='string' or not value
        or value~=Crypto.sha256_hex('weread-library:'..scope.vid):sub(1,20)
        or not host.settings:auth_scope_matches(scope) then return nil end
    return value
end
local function owned(book,id,owner)
    return type(book)=='table' and type(id)=='string' and id~=''
        and tostring(book.book_id or book.bookId or '')==id
        and (book.book_id==nil or tostring(book.book_id)==id)
        and (book.bookId==nil or tostring(book.bookId)==id)
        and (book._library_account_key==nil or book._library_account_key==owner)
end
local function same_content(a,b)
    return type(a)=='table' and type(b)=='table' and a.book_id==b.book_id and a.chapter_uid==b.chapter_uid
        and a.key==b.key and a.file_id==b.file_id and a.book_version==b.book_version and a.source_sha256==b.source_sha256
end
local function same(a,b)
    return type(a)=='table' and type(b)=='table' and a.at==b.at and same_content(a.entry,b.entry)
        and a.entry.copy==b.entry.copy and a.xpointer==b.xpointer and a.render_sha256==b.render_sha256
end
local function valid_pointer(value)
    return type(value)=='string' and #value>0 and #value<=4096 and not value:find('[%z%c]')
end
local function valid_digest(value)
    return type(value)=='string' and #value==64 and value:match('^[a-f0-9]+$')~=nil
end
local function matches_document(document,entry)
    local identity=Identity.read_document(document,entry.book_id)
    return type(entry.file_id)=='string' and #entry.file_id==64
        and identity.book_id==entry.book_id and identity.file_id==entry.file_id
        and identity.book_version==entry.book_version
end

local function save_recent(host,book,entry,owner,at,xpointer,render_sha256,durable,guard)
    if not owned(book,entry.book_id,owner) or type(book.home_recent_at)=='number' and book.home_recent_at>at then return false end
    local old=book.native_home_resume
    if not xpointer and book.home_recent_account==owner and type(old)=='table' and same_content(old.entry,entry)
        and valid_pointer(old.xpointer) and valid_digest(old.render_sha256)
        and (not render_sha256 or old.render_sha256==render_sha256) then
        xpointer,render_sha256=old.xpointer,old.render_sha256
    end
    local pointer={at=at,entry=entry,xpointer=xpointer,render_sha256=xpointer and render_sha256 or nil}
    if not durable and book.home_recent_account==owner and book.home_recent_at==at and same(book.native_home_resume,pointer) then return true end
    return host.settings:patch_reading_state(entry.book_id,{home_recent_at=at,home_recent_account=owner,
        native_home_resume=pointer},durable,guard)
end

-- The quick menu already verified the cached chapter. Keep its shortcut even
-- when the book is closed before the background open-time check has finished.
function M.remember(host,entry,scope)
    local document=host.ui and host.ui.document
    local owner=account(host,scope)
    if host._weread_suspended or not owner or not Path.contains(host.settings,document and document.file)
        or type(entry)~='table' or not Cache.valid_entry(entry,entry.book_id,scope.vid)
        or not matches_document(document,entry) then return false end
    local book=host.settings:get_book(entry.book_id)
    if M.can_resume(host,book,entry.book_id)
        and same(book.native_home_resume,{at=book.home_recent_at,entry=entry,xpointer=book.native_home_resume.xpointer,
            render_sha256=book.native_home_resume.render_sha256}) then return true end
    return save_recent(host,book,entry,owner,os.time())
end

function M.cancel(host)
    host._native_home_resume_after_wake=nil
    local ctx=host._native_home_resume
    if not ctx then return end
    host._native_home_resume=nil
    if host._native_home_resume_worker then host._native_home_resume_worker:cancel() end
    if ctx.busy and host.busy_message==ctx.busy then host:closeBusy() end
    if ctx.pending_shelf_redraw then require('weread.ui.shelf_popup').resumeMetadata(host,ctx) end
end

local function worker(host)
    if not host._native_home_resume_worker then
        local ok,value=pcall(function() return require('weread.lib.memory_worker'):new{
            scheduler=UI,codec=host.client,max_bytes=65536,timeout=180} end)
        if not ok then return nil end
        host._native_home_resume_worker=value
    end
    return host._native_home_resume_worker
end

local function can_resume(book,id,owner)
    local pointer=type(book)=='table' and book.native_home_resume
    return owner~=nil and owned(book,id,owner) and book.home_recent_account==owner
        and type(pointer)=='table' and type(pointer.at)=='number' and pointer.at==book.home_recent_at
        and type(pointer.entry)=='table'
end

function M.can_resume(host,book,id)
    return can_resume(book,id,account(host,host.settings:get_auth_scope()))
end

local function same_reader(host,ctx)
    return not host._weread_suspended and host.ui==ctx.reader and ctx.reader.document==ctx.document
        and ctx.document.file==ctx.path and (host._reader_session_gen or 0)==ctx.session
        and account(host,ctx.scope)==ctx.owner
end

local function matches_resume_open(host,expected)
    return not host._weread_suspended and account(host,expected.scope)~=nil
        and Open.active_file_stamp(host,expected.path,expected.stamp)~=nil
end

-- ReaderReady runs before the handoff callback. Do not start saving or
-- restoring progress for a different file opened by an explicit resume.
function M.resume_open_current(host)
    local reader=host.ui
    local expected=reader and resume_openers[reader.after_open_callback]
    return not expected or matches_resume_open(host,expected)
end

-- Retain the exact saved-copy proof until routine recording succeeds. The
-- normal KOReader close action can then save the shortcut without rereading
-- the whole EPUB if the background verification has not finished yet.
function M.for_verified_open(path,entry,scope,after_open,archive_stamp)
    if type(scope)~='table' or type(entry)~='table' or not Cache.valid_entry(entry,entry.book_id,scope.vid) then return after_open end
    local used=false
    local expected=archive_stamp and {path=path,scope=scope,stamp=archive_stamp}
    local function opened(reader)
        if used then return end
        used=true
        local host=reader and reader.weread
        local document=reader and reader.document
        if expected and (not host or host.ui~=reader or not matches_resume_open(host,expected)) then
            if host and host.ui==reader then
                host:showInfo(_('The saved E-Ink chapter changed or could not be verified. Choose a saved chapter instead.'))
            end
            return
        end
        if host and host.ui==reader and document and document.file==path then
            local owner=account(host,scope)
            if owner and Path.contains(host.settings,path) and matches_document(document,entry) then
                local recording=host._native_home_resume
                local previous=host._native_home_verified_open
                if not previous or not same_reader(host,previous) or not same_content(previous.entry,entry)
                    or previous.entry.copy~=entry.copy then
                    host._native_home_verified_open={reader=reader,document=document,path=path,scope=scope,owner=owner,
                        session=host._reader_session_gen or 0,entry=entry,
                        at=recording and recording.recording and recording.at or os.time()}
                end
                require('weread.ui.chapter_links').attach(host,entry)
                -- The copy is verified, but the prior reminder is only loaded
                -- by the background job. A checkpoint must preserve any row
                -- that the session has not read yet.
                local reconnect=package.loaded['weread.ui.native_direct_reconnect']
                if reconnect then reconnect.bind(host,entry) end
            end
        end
        if after_open then return after_open(reader) end
    end
    if expected then resume_openers[opened]=expected end
    return opened
end

function M.record_closed(host)
    local opened=host._native_home_verified_open
    host._native_home_verified_open=nil
    if not opened then return false end
    local function guard() return same_reader(host,opened) and Open.exact_active_file(host,opened.path) end
    if not guard() then return false end
    local point=valid_digest(opened.render_sha256) and Context.location(opened.document,opened.reader.view and opened.reader.view.view_mode)
    local xpointer=point and valid_pointer(point.xpointer) and point.xpointer or nil
    if not xpointer and opened.recorded then return false end
    local entry=opened.transfer and opened.transfer.from or opened.entry
    return save_recent(host,host.settings:get_book(entry.book_id),entry,opened.owner,opened.at,
        xpointer,opened.render_sha256,nil,guard)
end

function M.save_checkpoint(host,entry,point,checkpoint_current)
    local opened=host._native_home_verified_open
    if not opened or not same_content(opened.entry,entry) or opened.entry.copy~=entry.copy
        or not valid_digest(opened.render_sha256) or not valid_pointer(point and point.xpointer) then return nil end
    local function guard()
        return same_reader(host,opened) and Open.exact_active_file(host,opened.path)
            and Context.same_location(point,Context.location(opened.document,opened.reader.view and opened.reader.view.view_mode))
            and (not checkpoint_current or checkpoint_current())
    end
    if not guard() then return false end
    local target=opened.transfer and opened.transfer.from or opened.entry
    return save_recent(host,host.settings:get_book(target.book_id),target,opened.owner,opened.at,
        point.xpointer,opened.render_sha256,true,guard)
end

local function record(host,opened_at)
    local reader=host.ui;local document=reader and reader.document
    local path=document and document.file
    local scope=host.settings:get_auth_scope()
    local owner=account(host,scope)
    if host._weread_suspended or not owner or not Path.contains(host.settings,path) then return false end
    local opening
    if host._weread_opened_epub then
        local stamp=Open.active_file_stamp(host,path)
        if not stamp then return false end
        local ok,raw=pcall(document.getDocumentFileContent,document,Identity.PATH)
        opening=ok and Identity.decode(raw)
        if not opening or opening.chapter_count~=1 then return false end
        opening.stamp=stamp
    end
    M.cancel(host)
    local ctx={reader=reader,document=document,path=path,scope=scope,owner=owner,
        session=host._reader_session_gen or 0,at=opened_at,recording=true}
    host._native_home_resume=ctx
    local function current()
        return host._native_home_resume==ctx and same_reader(host,ctx)
            and (not opening or Open.active_file_stamp(host,path)~=nil)
    end
    local w=worker(host)
    if not w then M.cancel(host);return false end
    local ok,started=pcall(w.start,w,function()
        local entry,file,render_sha256=Cache.identify(host.settings,scope.vid,path,current,true,true,opening)
        local pending,weights,reminder_digest
        if entry and host._native_direct_reconnect then
            pending=require('weread.lib.native_direct_pending').read(host.library_db,host.settings,scope,entry,current)
            local catalog=require('weread.lib.native_direct_catalog_store')
            weights=catalog.read_weights(host.library_db,host.settings,host.client,scope,entry,current)
            if render_sha256 and Cache.document_render_matches(document,render_sha256) then reminder_digest=render_sha256 end
        end
        return {entry=entry,file=file,pending=pending,weights=weights,render_sha256=render_sha256,reminder_digest=reminder_digest}
    end,function(value)
        if not current() then if host._native_home_resume==ctx then M.cancel(host) end;return end
        local entry=type(value)=='table' and value.entry
        if type(entry)~='table' or not Cache.valid_entry(entry,entry.book_id,scope.vid) then M.cancel(host);return end
        if not matches_document(document,entry) or opening and not Cache.open_current(host.settings,scope.vid,entry,value.file) then
            M.cancel(host);return
        end
        local previous=host._native_home_verified_open
        local transfer=previous and same_reader(host,previous) and same_content(previous.entry,entry)
            and previous.entry.copy==entry.copy and previous.transfer or nil
        if transfer and value.render_sha256~=transfer.render_sha256 then
            host._native_home_verified_open=nil;M.cancel(host);return
        end
        local rebound_record
        if transfer and not value.pending then
            local lease=Cache.acquire(host.settings,scope.vid,entry.book_id)
            if lease then
                rebound_record=require('weread.lib.native_direct_pending').rebind_copy(host.library_db,host.settings,
                    scope,transfer.from,entry,transfer.expected,function()
                        return lease:owns() and current() and Cache.open_current(host.settings,scope.vid,entry,value.file)
                    end)
                lease:release()
            end
        end
        local pending=value.pending or rebound_record
        if pending then transfer=nil end
        require('weread.ui.chapter_links').attach(host,entry)
        local recent=transfer and transfer.from or entry
        if save_recent(host,host.settings:get_book(entry.book_id),recent,owner,ctx.at,nil,value.render_sha256) then
            host._native_home_verified_open={reader=reader,document=document,path=path,scope=scope,owner=owner,
                session=ctx.session,entry=entry,at=ctx.at,recorded=true,render_sha256=value.render_sha256,transfer=transfer}
        end
        local reconnect=package.loaded['weread.ui.native_direct_reconnect']
        if reconnect and host._native_direct_reconnect then
            reconnect.bind(host,entry,pending,value.weights,true,value.reminder_digest,rebound_record)
        end
        M.cancel(host)
    end)
    if not ok or not started then M.cancel(host);return false end
    return true
end

function M.record(host)
    return record(host,os.time())
end

function M.suspend(host)
    local ctx=host._native_home_resume
    M.cancel(host)
    -- Only passive recording can resume. A user's explicit open stays cancelled.
    if ctx and ctx.recording then host._native_home_resume_after_wake=ctx end
end

function M.resume(host)
    local ctx=host._native_home_resume_after_wake
    host._native_home_resume_after_wake=nil
    if not ctx or host._native_home_resume or not same_reader(host,ctx) then return false end
    return record(host,ctx.at)
end

local function open(host,book,id,view,view_current,detail)
    local settings,library,ui=host.settings,host.library_db,host.ui
    local scope=settings:get_auth_scope();local owner=account(host,scope)
    if not can_resume(book,id,owner) or type(view_current)~='function' then return false end
    local source_document=ui and ui.document
    local file=source_document and source_document.file
    local shelf=host.shelf_view
    local home=shelf and shelf._discovery_tab=='home'
    local pointer=book.native_home_resume
    local has_backup=valid_pointer(pointer.xpointer) and valid_digest(pointer.render_sha256)
    M.cancel(host)
    local ctx={scope=scope,owner=owner,view=view,shelf_owner=not detail and view or nil,
        session=host._reader_session_gen or 0,epoch=host.discovery_epoch or 0,pointer=pointer}
    host._native_home_resume=ctx
    local function session_current()
        return not host._weread_suspended and host.settings==settings and host.library_db==library
            and host.ui==ui and (ui and ui.document)==source_document and (not source_document or source_document.file==file)
            and (host._reader_session_gen or 0)==ctx.session and account(host,scope)==owner
    end
    local function origin_current()
        return (host.discovery_epoch or 0)==ctx.epoch
            and (detail and host._book_detail_view==view and host.shelf_view==shelf or not detail and host.shelf_view==view)
            and view_current() and session_current()
    end
    local function current()
        return host._native_home_resume==ctx and origin_current()
    end
    local function show_changed(from_detail)
        host:showInfo(from_detail and _('The saved E-Ink chapter changed or could not be verified. Choose a saved chapter instead.')
            or _('The saved E-Ink chapter changed or could not be verified. Open the book details to choose a chapter.'))
    end
    local function fail()
        local live=current();M.cancel(host)
        if live then show_changed(detail) end
    end
    local function current_book()
        local latest=settings:get_book(id)
        if can_resume(latest,id,owner) and same(pointer,latest.native_home_resume) then return latest end
    end
    local w=worker(host)
    if not w then fail();return false end
    host:showBusy(_('Checking saved E-Ink chapter...'),function() M.cancel(host) end);ctx.busy=host.busy_message
    local ok,started=pcall(w.start,w,function()
        local file_id=pointer.entry.file_id
        if not Cache.valid_entry(pointer.entry,id,scope.vid) or type(file_id)~='string' or #file_id~=64
            or not file_id:match('^[a-f0-9]+$') then return {error='invalid_pointer'} end
        local value=Cache.open(host.settings,scope.vid,id,pointer.entry,current,false,has_backup,true)
        if value and value.file_id==file_id then return value end
        if has_backup then
            local rows=Cache.list(host.settings,scope.vid,id,current,pointer.entry.chapter_uid,function(candidate)
                return candidate.key==pointer.entry.key and candidate.copy~=pointer.entry.copy
                    and candidate.book_version==pointer.entry.book_version and candidate.source_sha256==pointer.entry.source_sha256
            end)
            for _,candidate in ipairs(rows or {}) do
                if not current() then break end
                local alternate,entry=Cache.open(host.settings,scope.vid,id,candidate,current,true,true)
                if alternate and alternate.render_sha256==pointer.render_sha256 and same_content(pointer.entry,entry) then
                    alternate.resume_entry=entry
                    alternate.resume_pending=require('weread.lib.native_direct_pending').read(
                        host.library_db,host.settings,scope,pointer.entry,current)
                    return alternate
                end
            end
        end
        return {error='unavailable'}
    end,function(value)
        if not current() then if host._native_home_resume==ctx then M.cancel(host) end;return end
        local latest=current_book()
        if not latest then fail();return end
        local reason=type(value)=='table' and value.error
        local alternate=type(value)=='table' and value.resume_entry
        local entry=alternate or pointer.entry
        if type(value)=='table' and value.path and not Cache.open_current(host.settings,scope.vid,entry,value) then
            reason='unavailable'
        end
        if reason=='unavailable' or reason=='invalid_pointer' then
            M.cancel(host)
            if origin_current() then
                require('weread.ui.native_direct_reading').start(host,latest,view,{
                    cached=true,resume_fallback=true,shelf_current=not detail and origin_current or nil,
                    failed_copy=reason=='unavailable' and pointer.entry or nil,
                })
            end
            return
        end
        if type(value)~='table' or not Path.contains(host.settings,value.path)
            or value.file_id~=pointer.entry.file_id or value.book_version~=pointer.entry.book_version
            or value.source_sha256~=pointer.entry.source_sha256
            or alternate and (not Cache.valid_entry(entry,id,scope.vid) or not same_content(pointer.entry,entry)
                or entry.copy==pointer.entry.copy or not has_backup or value.render_sha256~=pointer.render_sha256) then fail();return end
        -- Keep the verified copy bound to this tap while closing the overlays.
        -- A different account, reader or view must not inherit the open.
        local function dispatch_guard(closed)
            if host._native_home_resume then return false end
            if closed then
                if (host.discovery_epoch or 0)~=ctx.epoch+1 or host.shelf_view or host._book_detail_view
                    or not session_current() then return false end
            elseif not origin_current() then return false end
            if current_book() and Cache.open_current(settings,scope.vid,entry,value) then return true end
            if closed and home then host:showHome(nil,nil,nil,true) end
            show_changed(detail and not (closed and home))
            return false
        end
        local path=value.path
        local function resume_position(reader)
            local active=reader and reader.weread
            local document=reader and reader.document
            if not active or active.ui~=reader or not document or document.file~=path or account(active,scope)~=owner
                or not matches_document(document,entry) then return end
            local proof=active._native_home_verified_open
            if not proof or not same_reader(active,proof) or not same_content(proof.entry,entry) or proof.entry.copy~=entry.copy then return end
            proof.render_sha256=value.render_sha256
            -- The same file can also be read outside this shortcut. Keep its
            -- current KOReader position whenever that position is usable.
            if not alternate and Position.has_saved_rolling_position(reader)~=false then return end
            local xpointer=pointer.xpointer
            local ok,found=pcall(document.isXPointerInDocument,document,xpointer)
            if ok and found and Position.goto_xpointer(reader,xpointer) then
                local reader_view=reader.view
                local get_height=active.progress_sync and active.progress_sync.get_viewport_height
                local frame=Position.snapshot(document,reader_view and reader_view.view_mode,get_height and get_height())
                if Position.contains_anchor(document,frame,xpointer) then
                    if value.resume_pending then
                        -- KOReader can update timestamps while opening a file.
                        -- Wait for the ordinary ReaderReady proof of the new copy.
                        proof.transfer={from=pointer.entry,expected=value.resume_pending,render_sha256=value.render_sha256}
                        if not active._native_home_resume then M.record(active) end
                    end
                    local reconnect=package.loaded['weread.ui.native_direct_reconnect']
                    if reconnect then reconnect.restored_copy(active,entry) end
                    return
                end
            end
            active:showInfo(_('Could not confirm the saved offline position. Please check the current page.'))
        end
        M.cancel(host)
        local restore=has_backup and value.render_sha256==pointer.render_sha256
        host:openFile(path,M.for_verified_open(path,entry,scope,restore and resume_position or nil,value.open_snapshot.archive),
            nil,nil,{dispatch_guard=dispatch_guard})
    end)
    if not ok or not started then fail();return false end
    return true
end

function M.open(host,book,id,view,view_current)
    return open(host,book,id,view,view_current,false)
end

function M.open_detail(host,book,id,view)
    return open(host,book,id,view,function() return host._book_detail_view==view end,true)
end
return M
