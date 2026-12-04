-- One-use transfer of a verified cloud target across ReaderUI:switchDocument.
local Access=require('weread.lib.native_read_access')
local Cache=require('weread.lib.native_direct_cache')
local Cloud=require('weread.lib.native_direct_cloud')
local Context=require('weread.lib.source_context')
local Currentness=require('weread.lib.source_currentness')
local Identity=require('weread.lib.book_file_identity')
local Open=require('weread.ui.cached_chapter_open')
local Path=require('weread.lib.native_direct_path')
local _=require('weread.lib.plugin_util').tr
local M={}
function M.prepare(host,ctx,resolved,on_open,now)
    if type(ctx)~='table' or host._native_direct_position~=ctx or type(ctx.is_current)~='function'
        or not ctx.is_current() or type(ctx.scope)~='table' or type(ctx.session)~='number'
        or type(resolved)~='table' or not Path.contains(host.settings,resolved.path)
        or not Cloud.valid_target(resolved.target) or not Cache.valid_entry(resolved.entry,resolved.target.book_id,ctx.scope.vid)
        or type(resolved.open_snapshot)~='table' or type(resolved.open_snapshot.archive)~='string'
        or type(resolved.source_proof)~='table' or type(resolved.source_proof.open_snapshot)~='table'
        or type(resolved.source_proof.open_snapshot.archive)~='string'
        or resolved.entry.chapter_uid~=resolved.target.chapter_uid or resolved.entry.chapter_idx~=resolved.target.chapter_idx
        or type(resolved.entry.file_id)~='string' or #resolved.entry.file_id~=64
        or not resolved.entry.file_id:match('^[a-f0-9]+$') or type(on_open)~='function' then return nil end
    local settings,library=host.settings,host.library_db
    local reader,doc,scope=ctx.reader,ctx.document,ctx.scope
    local epoch=host.discovery_epoch or 0
    local function account_current(active)
        return active.library_db and active.library_db:accountKey()==ctx.account
            and active.settings:auth_scope_matches(scope) and Access.matches(active.settings,ctx.native)
            and Currentness.matches(active.settings,ctx.web)
    end
    now=now or os.time
    local started,used,verified=now(),false,false
    local function dispatch_guard(closed)
        verified=false
        local age=now()-started
        if used or age<0 or age>180 or host._weread_suspended or host._native_direct_position
            or host.settings~=settings or host.library_db~=library or host.ui~=reader or reader.document~=doc
            or doc.file~=ctx.file or host._reader_session_gen~=ctx.session
            or (host.discovery_epoch or 0)~=epoch+(closed and 1 or 0) or not account_current(host)
            or not Context.same_location(ctx.location,Context.location(doc,reader.view and reader.view.view_mode or 'page')) then
            return false
        end
        if not Open.active_file_stamp(host,ctx.file,resolved.source_proof.open_snapshot.archive)
            or not Cache.open_current(settings,scope.vid,ctx.entry,resolved.source_proof)
            or not Cache.open_current(settings,scope.vid,resolved.entry,resolved) then
            host:showInfo(_('The cloud position could not be located in the target chapter. Your current page is kept.'))
            return false
        end
        verified=closed
        return true
    end
    local function opened(next_reader)
        if used or not verified then return false end
        used=true
        local age=now()-started;local next_host=next_reader and next_reader.weread
        local next_doc=next_host and next_host.ui and next_host.ui.document
        if age<0 or age>180 or host._reader_session_gen~=ctx.session+1
            or not account_current(host) or not next_host or next_host==host or not account_current(next_host)
            or not next_doc or next_doc~=next_reader.document or next_doc==doc or next_doc.file~=resolved.path then return false end
        local identity=Identity.read_document(next_doc,resolved.target.book_id)
        if identity.file_id~=resolved.entry.file_id or identity.book_id~=resolved.target.book_id
            or identity.book_version~=resolved.entry.book_version then return false end
        local ok,value=pcall(on_open,next_host,resolved.entry,resolved.target,ctx.native,ctx.web)
        return ok and value==true
    end
    return require('weread.ui.native_home_resume').for_verified_open(resolved.path,resolved.entry,scope,opened,
        resolved.open_snapshot.archive),dispatch_guard
end
return M
