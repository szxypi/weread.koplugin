-- Reopen a pending point only from a verified local copy of its source.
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

local function prepare_departure(host,book_id)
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
end

local function open_reminder(host,owner,row,scope,active,scope_current,reopen,changed)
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
        if not entry then return end
        if file.path==old_path then
            if record.render_sha256 and not Cache.document_render_matches(document,record.render_sha256) then return end
        elseif not preflight_pointer(file.path,record.xpointer) then return end
        if not Cache.open_current(host.settings,scope.vid,entry,file) then return end
        return {entry=entry,file=file,xpointer=record.xpointer}
    end,function(value)
        if type(value)~='table' or type(value.file)~='table' or type(value.file.open_snapshot)~='table'
            or type(value.file.open_snapshot.archive)~='string' then return changed() end
        local path,stamp=value.file.path,value.file.open_snapshot.archive
        local function current_reminder(next_host)
            local record=reminder(next_host)
            if record and record.xpointer==value.xpointer then return record end
        end
        local function verified()
            return current_reminder(host) and Cache.open_current(host.settings,scope.vid,value.entry,value.file)
        end
        local function valid_document(document_now,record)
            local identity=Identity.read_document(document_now,record.book_id)
            return document_now.file==path and identity.file_id==record.file_id and identity.book_version==record.version
                and exact_pointer(document_now,record.xpointer)
        end
        local function landed(next_reader)
            local next_host=next_reader and next_reader.weread
            local doc=next_reader and next_reader.document
            if not next_host or next_host.ui~=next_reader or not doc or not scope_current(next_host) then return end
            local record=current_reminder(next_host)
            local ctx=next_host._native_direct_reconnect
            if not record or not valid_document(doc,record) or not Open.matches_opened_file(path,stamp)
                or ctx and ctx.pending_dirty then
                next_host:showInfo(_('The saved offline position changed. Please open it again.'));return
            end
            if next_host==host then keep_current_reader_local(host) end
            local mode=next_reader.view and next_reader.view.view_mode
            local height=next_host.progress_sync and next_host.progress_sync.get_viewport_height
            local previous=Context.location(doc,mode)
            if Position.goto_xpointer(next_reader,record.xpointer) and scope_current(next_host)
                and Position.contains_anchor(doc,Position.snapshot(doc,mode,height and height()),record.xpointer) then
                if ctx then
                    local reconnect=require('weread.ui.native_direct_reconnect')
                    if not ctx.entry then reconnect.bind(next_host,value.entry) end
                    reconnect.restored_copy(next_host,ctx.entry,record,stamp)
                end
                return true
            end
            if previous then Position.goto_xpointer(next_reader,previous.xpointer) end
            next_host:showInfo(_('Could not confirm the saved offline position. Please check the current page.'))
        end
        if document and document.file==path then
            if not verified() then return changed() end
            return landed(reader)
        end
        return reopen(path,require('weread.ui.native_home_resume').for_verified_open(path,value.entry,scope,landed,stamp),
            row.book_id,verified)
    end,{max_bytes=65536})
end

local function saved_book(host,account,id,alternate)
    if alternate then return require('weread.ui.download_library').load_book(host,id) end
    local book=Access.load_cached_book(host.settings,id)
    if book and (not book._library_account_key or book._library_account_key==account) then return book end
end

local function saved_paths(book,uid)
    local primary,alternate=Access.cached_chapter_candidates(book.cached_chapters,uid)
    return {primary or false,book.cached_full_book or false,book.cached_file or false,alternate or false}
end

local function has_saved_path(book,uid,path)
    if not book then return false end
    for _,candidate in ipairs(saved_paths(book,uid)) do
        if candidate==path then return true end
    end
    return false
end

local function registered_path(host,account,value)
    local saved,target=value.saved,value.position
    local book=saved_book(host,account,saved.book_id,target.file_id~=saved.file_id)
    return has_saved_path(book,saved.chapter_uid,value.path)
        and require('libs/libkoreader-lfs').symlinkattributes(value.path,'mode')=='file'
end

local function source_copy(path,saved)
    if type(path)~='string' or #path>4096 or path:find('[%z%c]')
        or not path:lower():match('%.epub$') and not path:match('%.epub%.pending$') then return end
    local lfs=require('libs/libkoreader-lfs')
    local Archive=require('weread.lib.source_archive')
    local Identity=require('weread.lib.book_file_identity')
    local Source=require('weread.lib.position_source')
    local stamp=lfs.symlinkattributes(path,'mode')=='file' and Open.stamp(path)
    local member=Source.meta_path(saved.chapter_uid)
    local members=stamp and Archive.read(path,{[Identity.PATH]=Identity.MAX_BYTES,[member]=Source.MAX_META_BYTES})
    local identity=members and Identity.decode(members[Identity.PATH])
    local record=identity and Source.decode_metadata(members[member])
    if not record or identity.book_id~=saved.book_id or identity.book_version~=saved.book_version
        or record.file_id~=identity.file_id or record.book_version~=identity.book_version
        or record.book_id~=saved.book_id or record.chapter_uid~=saved.chapter_uid
        or record.raw_sha256~=saved.raw_sha256 or Source.coordinate_basis(record.format)~=saved.basis then return end
    if identity.file_id==saved.file_id then
        if record.render_path~=saved.render_path then return end
    elseif not Identity.has_text_digest(members[Identity.PATH]) then return end
    return {path=path,stamp=stamp,identity=identity,record=record,metadata=members[member]}
end

local function prepare_copy(copy,saved,locate)
    if not require('weread.lib.source_archive').epub_container_readable(copy.path) then return end
    local target={}
    for key,value in pairs(saved) do target[key]=value end
    target.file_id,target.render_path=copy.record.file_id,copy.record.render_path
    local result=require('weread.lib.source_position_worker').prepare_target({file=copy.path,
        book_id=target.book_id,chapter_uid=target.chapter_uid,render_path=target.render_path,
        identity=copy.identity,metadata=copy.metadata,target=target})
    if result.position and (not locate or locate(copy,target,result.anchor)) and copy.stamp==Open.stamp(copy.path) then
        return {path=copy.path,stamp=copy.stamp,saved=saved,position=target,metadata=copy.metadata}
    end
end

local function locate_staged(copy,target,anchor)
    -- Test the exact text against an independent CRE view before publishing the
    -- checkpoint. This does not load a KOReader sidecar or leave the reader.
    local cre=require('document/credocument')
    local probe=require('document/documentregistry'):openDocument(copy.path,cre)
    if not probe then return false end
    local ok,found=pcall(function()
        if not probe:loadDocument() then return false end
        probe:render()
        local dom=require('weread.lib.source_dom').open_prepared(probe,target.book_id,copy.metadata)
        local point=dom and dom:locate_anchor(anchor)
        return point and point.co==target.chapter_offset and point.file_id==target.file_id
            and exact_pointer(probe,point.xpointer)
    end)
    pcall(probe.close,probe)
    return ok and found==true
end

local function resolve(host,account,saved,book)
    local seen,alternates={},{}
    for _,path in ipairs(saved_paths(book,saved.chapter_uid)) do
        if type(path)=='string' and path:lower():match('%.epub$') and not seen[path] then
            seen[path]=true
            local copy=source_copy(path,saved)
            if copy then
                if copy.identity.file_id==saved.file_id then
                    local result=prepare_copy(copy,saved)
                    if result then return result end
                else
                    alternates[#alternates+1]=copy
                end
            end
        end
    end
    if #alternates==0 then return end
    local owned=saved_book(host,account,saved.book_id,true)
    if not owned then return end
    local Claims=require('weread.lib.chapter_cache_claim')
    for _,copy in ipairs(alternates) do
        if has_saved_path(owned,saved.chapter_uid,copy.path) then
            -- Match the rendered member to this chapter in the spine as well
            -- as the sealed source, including a selected set of chapters.
            local proof=Claims.inspect({book_id=saved.book_id,cached_chapters={[saved.chapter_uid]=copy.path}},copy.path,nil,true)
            local item=proof.kind=='combined' and 'chapter_'..saved.chapter_uid
                or proof.kind=='single' and proof.uid==saved.chapter_uid and 'chapter'
            if item and (proof.kind=='single' or proof.items[item]) and proof.file_id==copy.identity.file_id
                and proof.rendered_paths[item]==copy.record.render_path then
                local result=prepare_copy(copy,saved)
                if result then return result end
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
    local reader,settings,library=host.ui,host.settings,host.library_db
    local session,epoch=host._reader_session_gen,host.discovery_epoch or 0
    local document=reader and reader.document
    local old_path=document and document.file
    local origin=document and Context.location(document,reader.view and reader.view.view_mode)
    local function reader_current()
        return host.settings==settings and host.library_db==library and host._reader_session_gen==session
            and scope_current(host) and host.ui==reader and (reader and reader.document)==document
            and (not document or document.file==old_path)
            and (not origin or Context.same_location(origin,Context.location(document,reader.view and reader.view.view_mode)))
    end
    local function active()
        return (host.discovery_epoch or 0)==epoch and current() and reader_current()
    end
    local function reopen(path,landed,book_id,verified)
        local function dispatch_guard(closed)
            if closed then
                if not reader_current() or (host.discovery_epoch or 0)~=epoch+1 or host._offline_changes_menu
                    or host.shelf_view or host._book_detail_view then return false end
            elseif not active() then return false end
            if not verified() then return changed() end
            -- Only a dispatch that survived menu closure can change the outgoing
            -- reader's sync state or checkpoint its page.
            if closed then prepare_departure(host,book_id) end
            return true
        end
        return LocalExport.open_resume(host,path,landed,{dispatch_guard=dispatch_guard})~=false
    end
    if type(row)=='table' and row.kind=='reminder' then
        return open_reminder(host,owner,row,scope,active,scope_current,reopen,changed)
    end
    local function open_copy(value)
        if type(value)~='table' or type(value.saved)~='table' or type(value.position)~='table'
            or type(value.stamp)~='string' then return changed() end
        local function saved_current(next_host)
            return registered_path(next_host,account,value)
                and Resume.same_position(Pending.resume_position(next_host,account,row),value.saved)
        end
        local function verified()
            return saved_current(host) and Open.stamp(value.path)==value.stamp
        end
        local point=value.position
        local function landed(next_reader)
            local next_host=next_reader and next_reader.weread
            local opened_document=next_reader and next_reader.document
            if not next_host or next_host.ui~=next_reader or not opened_document or opened_document.file~=value.path
                or not scope_current(next_host) then return end
            local snapshot=require('weread.lib.position_source').document_metadata(opened_document,
                point.book_id,point.chapter_uid,point.render_path)
            if not Open.active_file_stamp(next_host,value.path)
                or not Open.matches_opened_file(value.path,value.stamp) or not saved_current(next_host)
                or not snapshot or snapshot.identity.file_id~=point.file_id or snapshot.metadata~=value.metadata then
                next_host:showInfo(_('The saved offline position changed. Please open it again.'))
                return
            end
            local sync=next_host.progress_sync
            if not sync then return end
            if next_host==host then keep_current_reader_local(host) end
            local frame=sync:begin_file_resume({preserve_pending=true})
            if frame then Resume.jump(next_host,point,frame) end
        end
        if document and document.file==value.path then
            if not verified() then return changed() end
            return landed(reader)
        end
        return reopen(value.path,landed,row.book_id,verified)
    end
    return Open.start(host,owner,active,function()
        local saved=Pending.resume_position(host,account,row)
        local book=saved and saved_book(host,account,saved.book_id)
        if not book then return end
        local copy=resolve(host,account,saved,book)
        if copy then return copy end
        local checkpoint=require('weread.ui.checkpoint_reading')
        if not checkpoint.has_workspace(host,book) then return end
        local candidates=checkpoint.find(host,saved.book_id,saved.chapter_uid,scope,active,saved.book_version)
        if candidates then return {saved=saved,candidates=candidates} end
    end,function(value)
        if not value or not value.candidates then return open_copy(value) end
        local saved=value.saved
        local function position_current()
            return Resume.same_position(Pending.resume_position(host,account,row),saved)
        end
        if not position_current() then return changed() end
        return require('weread.ui.checkpoint_reading').open(host,{book_id=saved.book_id},
            saved.chapter_uid,value.candidates,active,{
                owner=owner,expected_version=saved.book_version,preserve_catalog=true,check_catalog=position_current,
                on_unavailable=changed,
                bind=function(path)
                    local copy=source_copy(path,saved)
                    return copy and prepare_copy(copy,saved,locate_staged)
                end,
                on_ready=function(path,bound)
                    -- Publication renames the same inode, which can change ctime.
                    local stamp=Open.stamp(path)
                    if not bound or not stamp or not Open.matches_opened_file(path,bound.stamp) then return changed() end
                    bound.path,bound.stamp=path,stamp
                    return open_copy(bound)
                end,
            })
    end,{max_bytes=65536})
end

return M
