-- Explicitly reopen a pending point using only the exact downloaded source.
local Access=require('weread.lib.read_access')
local Open=require('weread.ui.cached_chapter_open')
local Pending=require('weread.lib.pending_reading_positions')
local LocalExport=require('weread.lib.local_export')
local Context=require('weread.lib.source_context')
local Resume=require('weread.ui.read_resume')
local _=require('weread.lib.plugin_util').tr
local M={}

local function exact_pointer(document,xpointer)
    local ok,value=pcall(function()
        return document:isXPointerInDocument(xpointer) and document:getNormalizedXPointer(xpointer)==xpointer
    end)
    return ok and value==true
end

local function preflight_pointer(path,xpointer)
    -- The reader might still have another book open. Parse the saved EPUB in
    -- a worker-owned CRE document without displaying it or opening its sidecar.
    local cre=require('document/credocument'):engineInit()
    local probe=cre.newDocView(600,800,0)
    return probe:loadDocument(path,false) and exact_pointer(probe,xpointer)
end

local function keep_current_reader_local(host)
    host._local_resume_document=host.ui.document
    host:cancelOfflineShelfChecks()
    host:cancelCloudSourcePosition()
    host.downloader:cancelPrefetch('saved_position_local_only')
    host:cancelAnnotationPrefetch()
    local personal=package.loaded['weread.ui.personal_marks']
    if personal then personal.network_disconnected(host) end
    if host.read_report then host.read_report:stop('saved_position_local_only') end
    local auto_time=package.loaded['weread.lib.native_direct_time_auto']
    if auto_time then auto_time.cancel(host) end
    local interval=package.loaded['weread.lib.native_direct_interval']
    if interval then interval.cancel(host) end
    local reconnect=package.loaded['weread.ui.native_direct_reconnect']
    if reconnect then reconnect.disconnected(host) end
    host:closeWeReadUI()
    if host.offline_time then host.offline_time:resume() end
end

local function reopen(host,path,landed,book_id)
    local sync=host.progress_sync
    if sync and host.ui.document then
        if tostring(host:detectWeReadBook() or '')==book_id then
            -- Do not save this copy over the pending point being reopened.
            local frame=sync:begin_file_resume({preserve_pending=true})
            if frame then sync:finish_file_resume(frame,false) end
        else
            local position=host.source_position and host.source_position:current()
            sync:checkpoint_for_lifecycle('saved_position_departure',position)
            sync:begin_file_resume_departure()
        end
    elseif host.read_report then host.read_report:stop('saved_position_local_only') end
    LocalExport.open_resume(host,path,landed)
    return true
end

local function open_reminder(host,owner,row,scope,active,scope_current,changed)
    local Store=require('weread.lib.native_direct_pending')
    local Cache=require('weread.lib.native_direct_cache')
    local Position=require('weread.lib.reader_position')
    local Identity=require('weread.lib.book_file_identity')
    local reader=host.ui
    local document=reader and reader.document
    local old_path=document and document.file
    local function reminder(next_host)
        return Store.resume_position(next_host.library_db,next_host.settings,scope,row,function() return scope_current(next_host) end)
    end
    return Open.start(host,owner,active,function()
        local record=reminder(host)
        if not record then return end
        local entry,file=Cache.open_reminder(host.settings,scope.vid,record,function() return scope_current(host) end)
        if not entry or file.path~=old_path and not preflight_pointer(file.path,record.xpointer)
            or not Cache.open_current(host.settings,scope.vid,entry,file) then return end
        return {entry=entry,file=file,stamp=Open.stamp(file.path),xpointer=record.xpointer}
    end,function(value)
        local record=reminder(host)
        if type(value)~='table' or not record or record.xpointer~=value.xpointer or not value.stamp
            or not Cache.open_current(host.settings,scope.vid,value.entry,value.file) then return changed() end
        local path=value.file.path
        local function valid_document(document_now)
            local identity=Identity.read_document(document_now,record.book_id)
            return document_now.file==path and identity.file_id==record.file_id and identity.book_version==record.version
                and exact_pointer(document_now,record.xpointer)
        end
        local function landed(next_reader)
            local next_host=next_reader and next_reader.weread
            local doc=next_reader and next_reader.document
            if not next_host or next_host.ui~=next_reader or not doc or not scope_current(next_host) then return end
            local latest=reminder(next_host)
            local ctx=next_host._native_direct_reconnect
            if not latest or not valid_document(doc) or not Open.matches_opened_file(path,value.stamp)
                or ctx and ctx.pending_dirty then
                next_host:showInfo(_('The saved offline position changed. Please open it again.'));return
            end
            if next_host==host then keep_current_reader_local(host) end
            local mode=next_reader.view and next_reader.view.view_mode
            local height=next_host.progress_sync and next_host.progress_sync.get_viewport_height
            local previous=Context.location(doc,mode)
            if Position.goto_xpointer(next_reader,record.xpointer) and scope_current(next_host)
                and Position.contains_anchor(doc,Position.snapshot(doc,mode,height and height()),record.xpointer) then
                if ctx then require('weread.ui.native_direct_reconnect').restored_copy(next_host,ctx.entry) end
                return true
            end
            if previous then Position.goto_xpointer(next_reader,previous.xpointer) end
            next_host:showInfo(_('Could not confirm the saved offline position. Please check the current page.'))
        end
        if document and document.file==path then
            return landed(reader)
        end
        return reopen(host,path,require('weread.ui.native_home_resume').for_verified_open(path,value.entry,scope,landed),
            record.book_id)
    end,{max_bytes=65536})
end

local function resolve(host,account,row)
    local target=Pending.resume_position(host,account,row)
    local book=target and Access.load_cached_book(host.settings,target.book_id)
    if not book or book._library_account_key and book._library_account_key~=account then return end
    local lfs=require('libs/libkoreader-lfs')
    local Archive=require('weread.lib.source_archive')
    local Identity=require('weread.lib.book_file_identity')
    local Source=require('weread.lib.position_source')
    local Worker=require('weread.lib.source_position_worker')
    local path_metadata=Source.path_meta_path(target.render_path)
    local fields={[Identity.PATH]=Identity.MAX_BYTES,[path_metadata]=Source.MAX_META_BYTES}
    local primary,alternate=Access.cached_chapter_candidates(book.cached_chapters,target.chapter_uid)
    local seen={}
    for _,path in ipairs({primary or false,book.cached_full_book or false,book.cached_file or false,alternate or false}) do
        if type(path)=='string' and #path<=4096 and not path:find('[%z%c]')
            and path:lower():match('%.epub$') and not seen[path] then
            seen[path]=true
            local stamp=lfs.symlinkattributes(path,'mode')=='file' and Open.stamp(path)
            local members=stamp and Archive.read(path,fields)
            local identity=members and Identity.decode(members[Identity.PATH])
            if identity and identity.file_id==target.file_id and identity.book_version==target.book_version
                and identity.book_id==target.book_id and Archive.epub_container_readable(path) then
                local result=Worker.prepare_target({file=path,book_id=target.book_id,chapter_uid=target.chapter_uid,
                    render_path=target.render_path,identity=identity,metadata=members[path_metadata],target=target})
                if result.position and stamp==Open.stamp(path) then return {path=path,stamp=stamp,position=target} end
            end
        end
    end
end

function M.open(host,owner,account,row,current)
    local function changed()
        host:showInfo(_('The saved offline position changed. Please open it again.'))
        return false
    end
    if not current() then return false end
    local scope=host.settings:get_auth_scope()
    local function scope_current(next_host)
        return not next_host._weread_suspended and next_host.settings:auth_scope_matches(scope)
            and next_host.library_db and next_host.library_db:accountKey()==account
    end
    if not scope or not scope_current(host) then return changed() end
    local reader=host.ui
    local document=reader and reader.document
    local origin=document and Context.location(document,reader.view and reader.view.view_mode)
    local function active()
        return current() and scope_current(host) and host.ui==reader and reader.document==document
            and (not origin or Context.same_location(origin,Context.location(document,reader.view and reader.view.view_mode)))
    end
    if type(row)=='table' and row.kind=='reminder' then
        return open_reminder(host,owner,row,scope,active,scope_current,changed)
    end
    return Open.start(host,owner,active,function()
        return resolve(host,account,row)
    end,function(value)
        if type(value)~='table' or type(value.stamp)~='string' or Open.stamp(value.path)~=value.stamp
            or not Resume.same_position(Pending.resume_position(host,account,row),value.position) then return changed() end
        local function landed(next_reader)
            local next_host=next_reader and next_reader.weread
            local opened_document=next_reader and next_reader.document
            if not next_host or next_host.ui~=next_reader or not opened_document or opened_document.file~=value.path
                or not scope_current(next_host) then return end
            if not Open.matches_opened_file(value.path,value.stamp)
                or not Resume.same_position(Pending.resume_position(next_host,account,row),value.position) then
                next_host:showInfo(_('The saved offline position changed. Please open it again.'))
                return
            end
            local sync=next_host.progress_sync
            if not sync then return end
            if next_host==host then keep_current_reader_local(host) end
            local frame=sync:begin_file_resume({preserve_pending=true})
            if frame then Resume.jump(next_host,value.position,frame) end
        end
        if document and document.file==value.path then return landed(reader) end
        return reopen(host,value.path,landed,row.book_id)
    end,{max_bytes=65536})
end

return M
