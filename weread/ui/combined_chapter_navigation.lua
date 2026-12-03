-- Navigate a verified combined EPUB to its actual spine member.
local Dom=require('weread.lib.source_dom')
local Claims=require('weread.lib.chapter_cache_claim')
local PositionMapper=require('weread.lib.position_mapper')
local Source=require('weread.lib.position_source')
local _=require('weread.lib.plugin_util').tr
local M={}
local function stat(path)
    return require('libs/libkoreader-lfs').symlinkattributes(path)
end
local function same_file(a,b)
    return a and b and a.mode=='file' and b.mode=='file' and a.dev==b.dev and a.ino==b.ino
        and a.size==b.size and a.modification==b.modification
end
local function account(host)
    if not host.library_db or type(host.library_db.accountKey)~='function' then return nil end
    return host.library_db:accountKey()
end
local function valid(guard)
    local ok,value=pcall(guard)
    return ok and value==true
end
local function failure(host)
    if host and type(host.showInfo)=='function' then
        host:showInfo(_('Could not verify this chapter in the combined book. Download the chapter again.'))
    end
end
local function local_only_notice(host,options)
    if host and type(host.showTransientInfo)=='function' then
        local message=options.unweighted_combined
            and _('Chapter word counts are unavailable. The page is saved locally and the previous pending sync is preserved.')
            or _('This combined file cannot be verified against the complete book. Progress sync is paused for this reading session; the previous position is kept.')
        host:showTransientInfo(message,4)
    end
end
local function resume_options(host,document,book_id,uid,proof,partial)
    if partial then return {partial_combined=true} end
    local ok,catalog=pcall(function()
        local book=host.settings:get_book(book_id)
        local rows=book and host:ensureChaptersLoaded(book,true)
        if Claims.document_complete(proof,document,book_id,rows) then return rows end
    end)
    if not ok or not catalog then return {partial_combined=true} end
    if not PositionMapper.has_weighted_chapter(catalog,uid) then return {unweighted_combined=true} end
end
local function choice(document,book_id,uid)
    local snapshot=Source.document_metadata(document,book_id,uid)
    if snapshot then
        return {book_id=book_id,chapter_uid=uid,file_id=snapshot.identity.file_id,
            raw_sha256=snapshot.record.raw_sha256,basis=Source.coordinate_basis(snapshot.record.format),upload_verified=false}
    end
end
local function move(reader,target)
    local doc=reader and reader.document
    if not doc or type(target)~='string' or not doc:isXPointerInDocument(target)
        or not reader.rolling or type(reader.rolling.onGotoXPointer)~='function' then return false end
    if reader.link and type(reader.link.addCurrentLocationToStack)=='function' then
        reader.link:addCurrentLocationToStack()
    end
    local ok=pcall(reader.rolling.onGotoXPointer,reader.rolling,target)
    return ok and doc:isXPointerInCurrentPage(target)
end

local function resume_page(host,reader,book,uid,chapter_start)
    local sync,document=host.progress_sync,reader.document
    if not sync then return false end
    local Resume=require('weread.ui.read_resume')
    local owner=account(host)
    local position,view=Resume.from_book(book,owner)
    local target
    if position and position.chapter_uid==uid then
        local viewport=view and sync:_viewport(document)
        target=Resume.bind(document,position,view,owner,viewport)
    end
    local options={partial_combined=not target,allow_partial_combined=true,
        combined_target_uid=uid,preserve_unmapped_source=true,remember_partial_page=true}
    -- Close the sync gate before moving from the saved page of this archive.
    local frame=sync:begin_file_resume(options)
    if not frame then failure(host);return false end
    local point=document:getXPointer()
    local already_in_chapter=Dom.fragment(point)==Dom.fragment(chapter_start)
    if not already_in_chapter and not move(reader,chapter_start) then
        sync:finish_file_resume(frame,false)
        failure(host);return false
    end
    if target then
        if not already_in_chapter and not frame.local_only then
            -- A failed exact lookup should keep the verified chapter page and
            -- the older pending source point until the reader moves again.
            frame=sync:begin_file_resume(options)
            if not frame then failure(host);return false end
        end
        return Resume.jump(host,target,frame)
    end
    if not sync:finish_file_resume(frame,true,choice(document,tostring(book.book_id or book.bookId),uid)) then
        failure(host);return false
    end
    if not already_in_chapter then
        host:showTransientInfo(_('Could not restore the previous text position. This file’s local position is kept.'),4)
    end
    return true
end

function M.open(host,book,chapter,path,current,proof,partial,resume,open_options)
    if not valid(current) then return false end
    if type(proof)~='table' or type(proof.opf_hash)~='string' then return false end
    local before=stat(path)
    if not before or before.mode~='file' then failure(host);return false end
    local ui=host.ui;local document=ui and ui.document
    local book_id=tostring(book.book_id or book.bookId or '')
    local uid=tostring(chapter.chapterUid or chapter.chapterId or '')
    local session=host._reader_session_gen or 0
    local epoch=host.settings:get('auth_epoch',0)
    local scope=host.settings.get_auth_scope and host.settings:get_auth_scope()
    local owner=account(host)
    local function same_account(target)
        if not target or not target.settings or target.settings:get('auth_epoch',0)~=epoch or account(target)~=owner then return false end
        if scope then return target.settings.auth_scope_matches and target.settings:auth_scope_matches(scope) end
        return not target.settings.get_auth_scope or not target.settings:get_auth_scope()
    end
    if document and document.file==path then
        local target=Dom.chapter_start(document,book_id,uid,proof)
        if not target then failure(host);return false end
        if not valid(current) then return false end
        host:closeWeReadUI()
        if open_options and not open_options.dispatch_guard(true) then return false end
        if host.ui~=ui or ui.document~=document or document.file~=path
            or (host._reader_session_gen or 0)~=session or not same_account(host)
            or not same_file(before,stat(path)) then return false end
        if resume then return resume_page(host,ui,book,uid,target) end
        local sync=host.progress_sync
        local options=resume_options(host,document,book_id,uid,proof,
            partial or sync and sync.file_resume and sync.file_resume.preserve_only)
        local frame
        if sync and options then
            frame=sync:begin_file_resume(options)
            if not frame then failure(host);return false end
        elseif sync then sync:begin_local_navigation() end
        local ok=move(ui,target)
        local point=ok and options and options.unweighted_combined and choice(document,book_id,uid) or nil
        if frame and not sync:finish_file_resume(frame,ok,point) then ok=false end
        if not ok then failure(host) end
        if ok and options then local_only_notice(host,options) end
        return ok
    end
    if not valid(current) then return false end
    if host.progress_sync then
        host.progress_sync:checkpoint_local('chapter_selection_departure')
        host.progress_sync:begin_file_resume_departure()
    end
    local used=false
    host:openFile(path,function(reader)
        if used then return false end
        used=true
        local next_host=reader and reader.weread
        if not reader or not reader.document or reader.document.file~=path or not next_host
            or (host._reader_session_gen or 0)~=session+(document and 1 or 0)
            or not same_account(host) or not same_account(next_host) or not same_file(before,stat(path))
            or tostring(next_host:detectWeReadBook() or '')~=book_id then return false end
        local sync=next_host.progress_sync
        if not sync or sync.navigation_generation~=0 or sync.pending_jump or sync.verified
            or next_host.cloud_source_request then return false end
        local target=Dom.chapter_start(reader.document,book_id,uid,proof)
        if not target then failure(next_host);return false end
        if resume then return resume_page(next_host,reader,book,uid,target) end
        local options=resume_options(next_host,reader.document,book_id,uid,proof,partial)
        local frame=sync:begin_file_resume(options)
        if not frame then failure(next_host);return false end
        local applied=move(reader,target)
        local point=applied and options and options.unweighted_combined and choice(reader.document,book_id,uid) or nil
        if not sync:finish_file_resume(frame,applied,point) or not applied then failure(next_host);return false end
        if options then local_only_notice(next_host,options) end
        return true
    end,book,nil,open_options)
    return true
end
return M
