-- Restore a local original-text point in a cached EPUB.
-- Only bound metadata is read here; the existing navigator verifies raw bytes
-- in its independent worker before touching the native document.
local Access=require('weread.lib.read_access')
local Context=require('weread.lib.source_context')
local Position=require('weread.lib.reader_position')
local Reading=require('weread.ui.book_reading')
local Source=require('weread.lib.position_source')
local _=require('weread.lib.plugin_util').tr
local M={}
local fields={'book_id','chapter_uid','chapter_offset','file_id','book_version','raw_sha256','render_path','basis','upload_verified'}
local function now() return os.time() end
local function account(host)
    if host.library_db and host.library_db.accountKey then return host.library_db:accountKey() end
    return host.progress_sync and host.progress_sync:_account_key()
end
local function hash(value) return type(value)=='string' and #value==64 and value:match('^[a-f0-9]+$')~=nil end
local function mode(host) return host.ui and host.ui.view and host.ui.view.view_mode or 'page' end
local function marker(host) return host.ui and host.ui.rolling and host.ui.rolling.xpointer end
function M.position(value,id)
    if type(id)~='string' or Access.display_book_id(id)~=id or type(value)~='table' or value.book_id~=id or not Source.is_coordinate_basis(value.basis) or value.upload_verified~=false
        or type(value.chapter_uid)~='string' or #value.chapter_uid==0 or #value.chapter_uid>256 or value.chapter_uid:find('[%z%c]')
        or type(value.chapter_offset)~='number' or value.chapter_offset<0 or value.chapter_offset%1~=0 or value.chapter_offset>Source.MAX_BYTES*8
        or not hash(value.file_id) or not hash(value.raw_sha256) or type(value.book_version)~='number'
        or value.book_version<0 or value.book_version%1~=0 or value.book_version>2147483647
        or type(value.render_path)~='string' or #value.render_path==0 or #value.render_path>1024 or value.render_path:find('[%z%c]') then return nil end
    local result={};for _i,key in ipairs(fields) do result[key]=value[key] end
    return result
end
function M.from_book(book,owner)
    local id=type(book)=='table' and Access.display_book_id(book.book_id or book.bookId)
    if not id then return nil end
    for _i,position in ipairs(Reading.local_positions(book,owner)) do
        if next(position) then
            local source=M.position(position.source_position,id)
            if source then
                local uid=Reading.local_chapter_hint(position,id,owner)
                if uid==nil or tostring(uid)==source.chapter_uid then return source,position.source_view end
            end
            return nil -- A newer local point without source data must not revive an older point.
        end
    end
end
function M.same_position(left,right)
    if not left or not right then return left==right end
    for _,key in ipairs(fields) do if left[key]~=right[key] then return false end end
    return true
end

function M.bind(document,position,view,owner,frame,restore_without_view)
    position=M.position(position,type(position)=='table' and position.book_id)
    if not position then return nil,'position_unavailable' end
    local snapshot=Source.document_metadata(document,position.book_id,position.chapter_uid)
    if not snapshot then return nil,'chapter_unavailable' end
    local record=snapshot.record
    if record.raw_sha256~=position.raw_sha256 or Source.coordinate_basis(record.format)~=position.basis then return nil,'source_changed' end
    if record.file_id==position.file_id then
        if record.book_version~=position.book_version or record.render_path~=position.render_path
            or not restore_without_view and not require('weread.lib.source_view').matches(view,frame,owner,position) then return nil,'same_file' end
    end
    local target={};for _i,key in ipairs(fields) do target[key]=position[key] end
    target.file_id,target.render_path,target.book_version=record.file_id,record.render_path,record.book_version
    return target
end
local function close_preparing_notice(token)
    local notice=token.preparing_notice
    if not notice then return end
    token.preparing_notice=nil
    local UI=require('ui/uimanager')
    if UI:isWidgetShown(notice) then UI:close(notice) end
end
function M.cancel(host)
    local token=host._read_resume_token
    host._read_resume_token=nil
    if not token then return end
    close_preparing_notice(token)
    if token.pending_shelf_redraw then require('weread.ui.shelf_popup').resumeMetadata(host,token) end
end
function M.on_close(host)
    local token=host._read_resume_token
    if token and not token.dispatched then M.cancel(host) end
end
function M.view_changed(host)
    local token=host._read_resume_token
    if not token or token.dispatched then return end
    local document=host.ui and host.ui.document
    if document~=token.document or marker(host)~=token.marker
        or not Context.same_location(token.location,Context.location(document,mode(host))) then M.cancel(host) end
end
function M.navigation_cancelled(host,job)
    local active=host._read_resume_active
    if active and active.job==job then
        host._read_resume_active=nil
        pcall(host.progress_sync.finish_file_resume,host.progress_sync,active.frame,false)
    end
end
local function notify(host)
    if host.showTransientInfo then host:showTransientInfo(_('Could not restore the previous text position. This file’s local position is kept.'),4) end
end
local function finish(host,frame,applied,point)
    local ok,saved=pcall(host.progress_sync.finish_file_resume,host.progress_sync,frame,applied,point)
    if not ok and host.showInfo then
        host:showInfo(_('Reading position opened, but it could not be saved. Check storage before continuing.'))
    end
    return ok and saved
end

function M.jump(host,target,frame)
    local active={frame=frame};host._read_resume_active=active
    local called,opened=pcall(host.openSourcePosition,host,target,function(applied)
        if host._read_resume_active~=active then return end
        host._read_resume_active=nil
        if finish(host,frame,applied~=nil,applied) and not applied then notify(host) end
    end)
    if not called or not opened then
        if host._read_resume_active==active then host._read_resume_active=nil end
        finish(host,frame,false);notify(host);return false
    end
    if host._read_resume_active==active then active.job=host.source_navigation.job end
    return true
end

local function remember_chapter(host,document,id,uid)
    local sync=host.progress_sync
    local position,reason=sync:capture_local(true)
    if position or (reason~='catalog_unavailable' and reason~='catalog_empty' and reason~='current_chapter_not_found') then
        return false
    end
    local snapshot=Source.document_metadata(document,id,uid)
    if not snapshot or snapshot.identity.chapter_count~=1 then return false end
    local started,frame=pcall(sync.begin_file_resume,sync,{allow_missing_catalog=true,allow_missing_weights=true})
    if not started or not frame or not frame.local_only then return false end
    -- This is a chapter selection. The native sidecar holds the actual page.
    return finish(host,frame,true,{book_id=id,chapter_uid=uid,file_id=snapshot.identity.file_id,
        raw_sha256=snapshot.record.raw_sha256,basis=Source.coordinate_basis(snapshot.record.format),upload_verified=false})
end

function M.open(host,path,book,dispatch,is_target_current,options)
    M.cancel(host)
    if is_target_current and not is_target_current() then return false end
    -- CB_ uses the same archive-bound local receipts; this does not authorize
    -- cloud positions or change the separate upload identity checks.
    local id=type(book)=='table' and Access.display_book_id(book.book_id or book.bookId)
    local owner=account(host)
    local auth=host.settings and host.settings.get_auth_scope and host.settings:get_auth_scope()
    if not id or not owner or not auth or not host.settings:auth_scope_matches(auth) then dispatch();return true end
    local document=host.ui and host.ui.document
    if document and document.file==path then dispatch();return true end
    local selected_uid=options and Access.book_id(options.selected_chapter_uid)
    local archive_stamp=options and options.archive_stamp
    local parent_sync=host.progress_sync
    local token={document=document,location=document and Context.location(document,mode(host)),marker=marker(host),
        owner=owner,auth=auth,session=host._reader_session_gen or 0,started=now(),path=path,
        navigation=parent_sync and parent_sync.chapter_navigation_generation}
    host._read_resume_token=token
    local function valid_parent(closed)
        local elapsed=now()-token.started
        if host._read_resume_token~=token or elapsed<0 or elapsed>120 or account(host)~=owner
            or not host.settings:auth_scope_matches(auth)
            or host.progress_sync~=parent_sync
            or parent_sync and parent_sync.chapter_navigation_generation~=token.navigation then return false end
        if closed then return (host._reader_session_gen or 0)==token.session+(document and 1 or 0) end
        return (host.ui and host.ui.document)==document and (host._reader_session_gen or 0)==token.session
            and (not document or (marker(host)==token.marker and Context.same_location(token.location,Context.location(document,mode(host)))))
    end
    local file_current
    local function ready(check_origin)
        if token.dispatched then return false end
        if not valid_parent(false) then
            if host._read_resume_token==token then M.cancel(host) end
            return false
        end
        close_preparing_notice(token)
        if (not check_origin or not is_target_current or is_target_current())
            and (not file_current or file_current()) then return true end
        if host._read_resume_token==token then M.cancel(host) end
        return false
    end
    local function launch(position,view,depart)
        if not ready(true) then return end
        position=M.position(position,id)
        if position and depart then
            local sync=host.progress_sync
            local paused=pcall(sync.begin_file_resume_departure,sync)
            -- This transition advances navigation itself. Recheck the file
            -- independently of the caller's original navigation generation.
            token.navigation=sync.chapter_navigation_generation
            if not ready(false) then return end
            if not paused then position=nil end
        end
        if not position and not selected_uid then M.cancel(host);dispatch();return end
        token.dispatched=true
        local used=false
        local opened=dispatch(function(reader)
            if used then return false end
            used=true
            local valid=valid_parent(true)
            if host._read_resume_token==token then M.cancel(host) end
            local next_host=type(reader)=='table' and reader.weread
            local sync=next_host and next_host.progress_sync
            local doc=type(reader)=='table' and reader.document
            if not valid or not next_host or not sync or next_host==host or not doc or not next_host.ui
                or doc~=next_host.ui.document or doc.file~=path
                or account(next_host)~=owner or not next_host.settings:auth_scope_matches(auth)
                or tostring(next_host:detectWeReadBook() or '')~=id or sync.chapter_navigation_generation~=0
                or sync.pending_jump or sync.verified or next_host.cloud_source_request then return false end
            if archive_stamp and not require('weread.ui.cached_chapter_open').active_file_stamp(next_host,path,archive_stamp) then
                notify(next_host);return false
            end
            if not position then return remember_chapter(next_host,doc,id,selected_uid) end
            local recreated=options and (options.position~=nil or options.recreated_chapter_uid==position.chapter_uid)
            local restore_without_view=recreated or Position.has_saved_rolling_position(reader)==false
            local viewport=not restore_without_view and view and sync._viewport and sync:_viewport(doc)
            local target,reason=M.bind(doc,position,view,owner,viewport,restore_without_view)
            if selected_uid and not target then return remember_chapter(next_host,doc,id,selected_uid) end
            if not target and reason~='source_changed' then return false end
            local selection_matches=selected_uid~=nil and target and target.chapter_uid==selected_uid
            local started,frame=pcall(sync.begin_file_resume,sync,{
                preserve_unmapped_source=not selection_matches and target~=nil and restore_without_view,
                allow_missing_catalog=selection_matches,allow_missing_weights=selection_matches,
            })
            if not started or not frame then notify(next_host);return false end
            if not target then finish(next_host,frame,false);notify(next_host);return false end
            return M.jump(next_host,target,frame)
        end)
        if opened==false and host._read_resume_token==token then M.cancel(host) end
    end
    if options and options.position then
        launch(options.position)
        return true
    end
    local live=host.progress_sync and document and tostring(host:detectWeReadBook() or '')==id
    if live and host.source_position then
        if not host._book_detail_view then token.shelf_owner=host.shelf_view end
        local stamp=require('weread.ui.cached_chapter_open').stamp
        local expected=stamp(path)
        file_current=function()
            if expected and stamp(path)==expected then return true end
            if host.showInfo then host:showInfo(_('Reading position or cache changed. Please try again.')) end
            return false
        end
        if not expected then ready(false);return false end
        local function prepared(position)
            if not ready(true) then return end
            local saved=pcall(host.progress_sync.checkpoint_local,host.progress_sync,'file_resume_prepare',position)
            launch(saved and position or nil,nil,true)
        end
        local called=pcall(host.source_position.check,host.source_position,prepared)
        if not called then
            launch(nil)
        elseif host._read_resume_token==token and not token.dispatched and host.showTransientInfo then
            token.preparing_notice=host:showTransientInfo(_('Preparing book for reading...'),1)
        end
    else
        launch(M.from_book(host.settings:get_book(id) or book,owner))
    end
    return true
end
return M
