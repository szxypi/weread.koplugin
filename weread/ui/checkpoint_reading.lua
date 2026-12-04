-- Open committed chapters from an unfinished download without updating its plan.
local Access=require('weread.lib.read_access')
local Content=require('weread.lib.content')
local Identity=require('weread.lib.book_file_identity')
local Claims=require('weread.lib.chapter_cache_claim')
local Operations=require('weread.lib.book_operation')
local Cache=require('weread.lib.chapter_cache_path')
local Context=require('weread.lib.source_context')
local MAX_CHAPTERS=require('weread.lib.chapter_catalog').MAX_CHAPTERS
local Recovery=require('weread.ui.download_recovery')
local Plan=require('weread.lib.native_direct_batch_plan')
local Open=require('weread.ui.cached_chapter_open')
local _=require('weread.lib.plugin_util').tr
local M={}

local function root(host,book)
    return Content.book_resolved_dir(host.settings,book.book_id or book.bookId,book)
end

function M.has_workspace(host,book)
    if not Access.display_book_id(book.book_id or book.bookId) then return false end
    local dir=root(host,book)
    local fs=require('libs/libkoreader-lfs')
    return fs.symlinkattributes(Content.full_download_workspace_dir(dir,false),'mode')=='directory'
        or fs.symlinkattributes(Content.full_download_workspace_dir(dir,true),'mode')=='directory'
        or fs.symlinkattributes(Content.full_download_workspace_parent(dir),'mode')=='directory'
end

-- Inventory runs in a worker. Stop at the first chapter the reader can
-- materialize and leave the workspace and its plan untouched.
function M.has_saved_text(host,entry,current,allow_previous_version)
    local target=Recovery.cachedTargets(host,entry,current,allow_previous_version)
    if not target then return false end
    local lease=Operations.open(root(host,target.book),false)
    if not lease then return false end
    local function live() return current() and lease:owns() end
    local ok,found=pcall(function()
        local workspace=Recovery.checkpointWorkspace(host,entry,target)
        if not workspace then return false end
        local first=target.chapters[1]
        local first_receipt=first and Content.full_download_checkpoint_path(workspace,first,1)
        local first_saved=first_receipt and require('libs/libkoreader-lfs').symlinkattributes(first_receipt,'mode')=='file'
        local css
        if first_saved and live() then
            css=Content.load_full_download_css(workspace)
            if Content.load_completed_download_chapter(workspace,first,1,css) then return true end
        end
        local indices=Content.full_download_checkpoint_indices(workspace,target.chapters,live)
        if #indices==0 then return false end
        if not first_saved then css=Content.load_full_download_css(workspace) end
        for offset,index in ipairs(indices) do
            if offset%32==1 and not live() then return false end
            if (not first_saved or index~=1) and Content.load_completed_download_chapter(workspace,target.chapters[index],index,css) then
                return true
            end
        end
        return false
    end)
    local authorized=live()
    lease:release()
    return authorized and ok and found, target.previous_version==true
end

function M.list(host,entry,current,skip_uids,probe_receipts,allow_previous_version)
    local target=Recovery.cachedTargets(host,entry,current,allow_previous_version)
    if not target then return end
    local lease,reason=Operations.open(root(host,target.book),false)
    if not lease then return reason=='absent' and {rows={}} or nil end
    local function live() return current() and lease:owns() end
    local ok,rows=pcall(function()
        local workspace=Recovery.checkpointWorkspace(host,entry,target)
        if not workspace then return {} end
        if probe_receipts then return Content.preview_download_chapters(workspace,target.chapters,skip_uids,live) end
        local complete=Content.full_download_completed_chapters(workspace,target.chapters,nil,false,true,skip_uids,live)
        local result={}
        for index,chapter in ipairs(target.chapters) do
            if complete[index] then
                result[#result+1]={index=index,uid=chapter.chapterUid,text=chapter.title}
            end
        end
        return result
    end)
    local owns=lease:owns()
    lease:release()
    if ok and owns and current() then
        return {rows=rows,previous_version=target.previous_version},target.position_catalog,target.plan.version
    end
end

local function file_stamp(path)
    if type(path)=='string' then
        return Open.stamp_info(require('libs/libkoreader-lfs').symlinkattributes(path))
    end
end

local function existing_copy(book,path,uid,version,xhtml,assets,css,source)
    if not Cache.is_saved_copy(path,book.cache_dir,book.book_id,uid) then return end
    local stamp=file_stamp(path)
    if not stamp then return end
    local Archive=require('weread.lib.source_archive')
    local chapter_path,style_path='OEBPS/text/chapter.xhtml','OEBPS/style.css'
    local identity,source_file_id
    local wanted={
        ['META-INF/container.xml']={maximum=1024*1024,validate=function(raw) return raw~='' end},
        [Identity.PATH]={maximum=Identity.MAX_BYTES,validate=function(raw)
            identity=Identity.decode(raw)
            return identity and identity.book_id==book.book_id and identity.book_version==version and identity.chapter_count==1
        end},
        [chapter_path]={maximum=#xhtml,bytes=xhtml},
        [style_path]={maximum=math.max(1,#css),bytes=css},
    }
    for _,asset in ipairs(assets) do
        wanted['OEBPS/'..asset.href]={maximum=Archive.MAX_FILE_BYTES,file=asset.image_file}
    end
    if source then
        local Position=require('weread.lib.position_source')
        local rendered_digest=require('weread.lib.crypto').sha256_hex(xhtml)
        local function position_matches(raw)
            local record=Position.decode_metadata(raw)
            if not record or record.capture_id~=source.capture_id or record.book_version~=version
                or record.render_path~=chapter_path or record.render_sha256~=rendered_digest
                or source_file_id and record.file_id~=source_file_id then return false end
            source_file_id=record.file_id
            return true
        end
        for _,name in ipairs({Position.meta_path(uid),Position.path_meta_path(chapter_path)}) do
            wanted[name]={maximum=Position.MAX_META_BYTES,validate=position_matches}
        end
        wanted[Position.raw_path(source.raw_sha256)]={maximum=source.raw_bytes,bytes=source.data}
    end
    if Archive.verify_members(path,wanted,true)
        and (not source or source_file_id==identity.file_id) and file_stamp(path)==stamp then return path,stamp end
end

-- Look up plan revisions alongside the ordinary cached-file check. The
-- selected plan can only supply chapters explicitly included in that download.
function M.find(host,id,uid,scope,current,version)
    if not host.library_db or not scope or not Access.display_book_id(id) or uid and not Access.book_id(uid) then return end
    local result={}
    for _,kind in ipairs({'standard','selected'}) do
        local store=Plan:new(host.library_db,scope,kind)
        local records=store:list(current,id) or {store:read(id,current)}
        table.sort(records,function(a,b)
            if a.version~=b.version then return a.version>b.version end
            if a.saved_only~=b.saved_only then return not a.saved_only end
            return (a.slot or '')<(b.slot or '')
        end)
        for _,record in ipairs(records) do
            if (not version or record.version==version)
                and (not uid or kind=='standard' or (','..record.selection..','):find(','..uid..',',1,true)) then
                result[#result+1]={kind=kind,revision=record.revision,slot=record.slot,version=record.version}
            end
        end
    end
    if #result>0 then return result end
end

function M.has_plan(host,book)
    local db=host.library_db
    local id=Access.display_book_id(book.book_id or book.bookId)
    local scope=host.settings.get_auth_scope and host.settings:get_auth_scope()
    if not id or not scope or not db or not db.getProfileState or not M.has_workspace(host,book) then return false end
    return M.find(host,id,nil,scope,function() return host.settings:auth_scope_matches(scope) end)~=nil
end

local function same_chapter_order(left,right,check_ordinals)
    if #left~=#right then return false end
    for index,chapter in ipairs(left) do
        local other=right[index]
        if chapter.chapterUid~=other.chapterUid or check_ordinals and chapter.chapterIdx~=other.chapterIdx then return false end
    end
    return true
end

-- Merge only unpublished UIDs into the normal downloaded-chapter projection.
function M.available(host,book_id,book,current,already_cached,options)
    options=options or {}
    local scope=host.settings.get_auth_scope and host.settings:get_auth_scope()
    local id=Access.display_book_id(book_id)
    local function live()
        return current() and host.settings:auth_scope_matches(scope)
    end
    local plans=M.find(host,id,nil,scope,live,options.previous_version or options.exact_version)
    local chapters={}
    local previous,previous_uids={},{}
    local book_version=Identity.version(book.bookVersion)
    local catalog,version,conflicting_order
    local skip=setmetatable({}, {__index=already_cached})
    -- Search verifies the source and resolves duplicate receipts when it scans.
    local probe_receipts=options.probe_receipts
    for _,plan in ipairs(plans or {}) do
        local entry={kind=plan.kind,book={bookId=id,title=book.title,author=book.author,
            intro=book.intro,cover=book.cover},record={revision=plan.revision,slot=plan.slot}}
        local earlier=(options.include_previous_versions==true or options.previous_version~=nil) and plan.version<book_version
        local skipped=skip
        if earlier then
            previous_uids[plan.version]=previous_uids[plan.version] or {}
            skipped=previous_uids[plan.version]
        end
        local result,plan_catalog,plan_version=M.list(host,entry,live,skipped,probe_receipts,earlier)
        if options.include_catalog and plan_catalog then
            if not version or plan_version>version then
                catalog,version,conflicting_order=plan_catalog,plan_version,false
            elseif plan_version==version and not conflicting_order then
                conflicting_order=not same_chapter_order(catalog,plan_catalog)
            end
        end
        if result and (result.previous_version==true)==earlier then
            for _,row in ipairs(result.rows) do
                local reference={kind=plan.kind,revision=plan.revision,index=row.index,slot=plan.slot}
                if earlier then
                    if #previous==MAX_CHAPTERS then
                        previous.incomplete=true;break
                    end
                    reference.previous_version=plan_version
                    previous[#previous+1]={uid=row.uid,title=row.text,checkpoint=reference}
                else
                    reference.title=row.text
                    if options.include_verified_versions and not probe_receipts then reference.verified_version=plan_version end
                    chapters[row.uid]=reference
                end
                skipped[row.uid]=true
            end
        end
    end
    return chapters,not conflicting_order and catalog or nil,previous
end

local function entry_for(book,id,candidate)
    return {kind=candidate.kind,book={bookId=id,title=book.title,author=book.author,
        intro=book.intro,cover=book.cover},record={revision=candidate.revision,slot=candidate.slot}}
end

function M.book_has_saved_text(host,book,scope,current)
    if not host.library_db or not host.library_db.getProfileState or not M.has_workspace(host,book) then return false end
    local id=Access.display_book_id(book.book_id or book.bookId)
    for _,candidate in ipairs(M.find(host,id,nil,scope,current) or {}) do
        if not current() then return false end
        if M.has_saved_text(host,entry_for(book,id,candidate),current) then return true end
    end
    return false
end

-- Navigation needs the checked order and its freshness proof, not a scan of
-- every chapter's content. The chapter opener verifies the selected body.
function M.order_catalog(host,book,stamp,raw_digest,previous_version)
    local scope=host.settings.get_auth_scope and host.settings:get_auth_scope()
    local id=Access.display_book_id(book.book_id or book.bookId)
    if not scope or not id or not M.has_workspace(host,book) then return end
    local function live()
        return not host._weread_suspended and host.settings:auth_scope_matches(scope)
    end
    local plans=M.find(host,id,nil,scope,live,previous_version)
    local latest,reference,conflict,digest
    for _,plan in ipairs(plans or {}) do
        if plan.slot then
            local target=Recovery.cachedTargets(host,entry_for(book,id,plan),live,previous_version~=nil,stamp)
            if previous_version and target and (not target.previous_version or target.plan.version~=previous_version) then
                target=nil
            end
            local observed=target and raw_digest and raw_digest(target.raw_catalog)
            if target and (not raw_digest or observed) then
                if not latest or target.plan.version>latest.plan.version then
                    latest,reference,conflict,digest=target,plan,false,observed
                elseif target.plan.version==latest.plan.version and not conflict then
                    conflict=observed~=digest
                        or not same_chapter_order(latest.position_catalog,target.position_catalog,previous_version~=nil)
                end
            end
        end
    end
    if latest and not conflict then
        return raw_digest and latest.raw_catalog or latest.position_catalog,{kind='download',scope=scope,record=reference,path=latest.path,
            stamp=latest.stamp,version=latest.plan.version,previous_version=latest.previous_version}
    end
    -- A retained catalog is a fallback once the earlier task is gone.
    if plans then return nil,nil,true end
end

function M.order_current(host,book,snapshot,stamp)
    if not host.library_db or stamp(snapshot.path)~=snapshot.stamp
        or snapshot.previous_version and Identity.version(book.bookVersion)<=snapshot.version then return false end
    local ref=snapshot.record
    local function current()
        return host.settings:auth_scope_matches(snapshot.scope)
    end
    local plan=Plan:new(host.library_db,snapshot.scope,ref.kind):read(book.book_id or book.bookId,current,ref.slot)
    return plan and not plan.completed and plan.revision==ref.revision and plan.version==snapshot.version
end

function M.resume_uid(host,book,account,stamp)
    local Reading=require('weread.ui.book_reading')
    local Catalog=require('weread.lib.cached_catalog_snapshot')
    local source
    local uid,index=Reading.resume_uid(nil,book,account,function()
        local inspect={}
        for key,value in pairs(book) do inspect[key]=value end
        local catalog,regular=Catalog.read(host,inspect,stamp,true)
        if catalog then source=regular;return catalog end
        local saved,proof=Catalog.download(host,book,stamp,regular,function(raw)
            local normalized=Reading.catalog(raw)
            local layout=normalized and Plan.standard_catalog(Access.display_book_id(book.book_id or book.bookId),0,normalized)
            return layout and layout.reading_digest
        end)
        local version=Identity.version(book.bookVersion)
        if proof and (version==0 or proof.version==version) then
            source=proof
            return saved
        end
    end)
    return uid,index~=nil and source or nil,index
end

-- Reuse the checked catalog within a search batch. A matched file will be
-- materialized only after the user selects a result.
function M.search_reader(host,id,current)
    local book=Access.load_cached_book(host.settings,id)
    local dir=book and root(host,book)
    local plans,lease,alternatives={}
    local function live() return current() and lease:owns() end
    local function load_plan(candidate,previous_version)
        local key=candidate.kind..':'..candidate.revision..':'..(candidate.slot or '')..':'..(previous_version or 0)
        if plans[key]==nil then
            local entry=entry_for(book,id,candidate)
            local target=Recovery.cachedTargets(host,entry,live,previous_version~=nil)
            if previous_version and target and (not target.previous_version or target.plan.version~=previous_version) then
                target=nil
            end
            local workspace=target and root(host,target.book)==dir and Recovery.checkpointWorkspace(host,entry,target)
            plans[key]=workspace and {target=target,workspace=workspace,css=Content.load_full_download_css(workspace)} or false
        end
        return plans[key]
    end
    local function accept(plan,uid,candidate,use)
        local chapter=plan and plan.target.chapters[candidate.index]
        if not live() or not chapter or chapter.chapterUid~=uid then return false end
        local snapshot=Content.checkpoint_search_snapshot(plan.workspace,plan.target.book,chapter,candidate.index,plan.css)
        return snapshot and live() and use(snapshot)
    end
    local function read(uid,candidate,use)
        if not dir or not current() then return end
        lease=lease or Operations.open(dir,false)
        if not lease or not live() then return end
        local previous_version=candidate.previous_version
        if accept(load_plan(candidate,previous_version),uid,candidate,use) then return candidate end
        -- A readable checkpoint may lack the original text needed for search.
        -- Try other receipts for the same edition when the projected copy fails.
        if not alternatives then
            alternatives=M.find(host,id,nil,host.settings:get_auth_scope(),live) or {}
        end
        for _,other in ipairs(alternatives) do
            if not live() then return end
            if (not previous_version or other.version==previous_version)
                and (other.kind~=candidate.kind or other.revision~=candidate.revision or other.slot~=candidate.slot) then
                local plan=load_plan(other,previous_version)
                if plan then
                    if not plan.indices then
                        plan.indices={}
                        for index,chapter in ipairs(plan.target.chapters) do plan.indices[chapter.chapterUid]=index end
                    end
                    local index=plan.indices[uid]
                    if index then
                        local ref={kind=other.kind,revision=other.revision,index=index,slot=other.slot,previous_version=previous_version}
                        if accept(plan,uid,ref,use) then return ref end
                    end
                end
            end
        end
    end
    return read,function() if lease then lease:release() end end
end

local function load_chapter(host,metadata,id,uid,candidate,dir,current,allow_previous_version,catalog_stamp)
    local entry=entry_for(metadata,id,candidate)
    local target=Recovery.cachedTargets(host,entry,current,allow_previous_version,nil,catalog_stamp)
    if not target or root(host,target.book)~=dir then return end
    local index=candidate.index
    if not index then
        for i,chapter in ipairs(target.chapters) do
            if chapter.chapterUid==uid then index=i;break end
        end
    end
    local chapter=target.chapters[index]
    if not chapter or chapter.chapterUid~=uid then return end
    local workspace=Recovery.checkpointWorkspace(host,entry,target)
    if not workspace then return end
    local html,assets,css,source,resolved=Content.load_completed_download_chapter(
        workspace,chapter,index,Content.load_full_download_css(workspace),true)
    if html then return target,chapter,html,assets,css,source,resolved end
end

-- An EPUB previously generated from a paused chapter can pass the usual
-- container and text checks even when its illustrations no longer match.
function M.illustration_repair_candidate(host,book,uid,path)
    if not path:match('%-saved%-[0-9a-f]+%.epub$') then return end
    local id=Access.display_book_id(book.book_id or book.bookId)
    if not id or not Access.book_id(uid) then return end
    local dir=root(host,book)
    if not Cache.is_saved_copy(path,dir,id,uid) or not M.has_workspace(host,book) then return end
    local scope=host.settings:get_auth_scope()
    if not scope then return end
    local lease=Operations.open(dir,false)
    if not lease then return end
    local function current() return host.settings:auth_scope_matches(scope) and lease:owns() end
    local ok,result=pcall(function()
        for _,candidate in ipairs(M.find(host,id,uid,scope,current) or {}) do
            if not current() then return end
            local target,chapter,html,assets,css,_,source=load_chapter(host,book,id,uid,candidate,dir,current)
            if target and #assets>0 then
                local rendered=Content.single_chapter_xhtml(target.book,chapter,html)
                if existing_copy(target.book,path,uid,target.plan.version,rendered,assets,css,source) then return end
                if existing_copy(target.book,path,uid,target.plan.version,rendered,{},css,source) then return candidate end
            end
        end
    end)
    local live=current()
    lease:release()
    if ok and live then return result end
end

function M.open(host,metadata,uid,candidates,current,options)
    options=options or {}
    local allow_previous_version=options.previous_version==true
    local function unavailable()
        if not current() then return false end
        if options.on_unavailable then return options.on_unavailable() end
        host:showInfo(_('This saved chapter could not be opened. Check storage or reconnect to continue the download.'))
        return false
    end
    if #candidates==0 then return unavailable() end
    local settings,library,ui=host.settings,host.library_db,host.ui
    local scope=settings:get_auth_scope()
    if not scope then return unavailable() end
    if not current() then return false end
    local id=Access.display_book_id(metadata.book_id or metadata.bookId)
    if not id then return unavailable() end
    local book,conflict=Access.load_cached_book(host.settings,id)
    if conflict then return unavailable() end
    book=book or {book_id=id}
    local dir=root(host,book)
    local lease=Operations.open(dir,false)
    if not lease then return unavailable() end
    local prepared,stage=pcall(Cache.plan,{book_id=id},{chapterUid=uid},dir,true,true)
    if not prepared then lease:release();return unavailable() end
    local previous,alternate=Access.cached_chapter_candidates(book.cached_chapters,uid)
    local document=ui and ui.document
    local document_path=document and document.file
    local session,epoch=host._reader_session_gen,host.discovery_epoch or 0
    local function viewport()
        return document and Context.location(document,ui.view and ui.view.view_mode)
    end
    local opening=viewport()
    local function scope_current()
        return not host._weread_suspended and host.settings==settings and host.library_db==library
            and settings:auth_scope_matches(scope)
    end
    local function source_current(closed)
        return scope_current()
            and host.ui==ui and (ui and ui.document)==document and (not document or document.file==document_path)
            and host._reader_session_gen==session
            and (host.discovery_epoch or 0)==epoch+(closed and 1 or 0)
            and (not opening or Context.same_location(opening,viewport()))
    end
    local copy,cleaned
    local function cleanup()
        if cleaned then return end
        cleaned=true
        if copy then Cache.discard_copy(copy) end
        os.remove(stage.path..'.part')
        os.remove(stage.path)
        lease:release()
    end
    local function live()
        return current() and host.settings:auth_scope_matches(scope) and lease:owns()
    end
    local function fail()
        cleanup()
        return unavailable()
    end
    local function restore_missing_catalog(target)
        if options.preserve_catalog or not target.position_catalog or not live() then return end
        if options.check_catalog and not options.check_catalog() then return end
        local path=Content.catalog_cache_path(host.settings,target.book)
        if not path or require('libs/libkoreader-lfs').symlinkattributes(path,'mode') then return end
        local fresh,changed=Access.load_cached_book(host.settings,id)
        if changed or fresh and Identity.version(fresh.bookVersion)>target.plan.version then return end
        if Content.save_catalog_cache(host.client,host.settings,target.book,target.position_catalog) then
            return {path=path,stamp=file_stamp(path)}
        end
    end
    return Open.start(host,options.owner,live,function()
        if options.check_catalog and not options.check_catalog() then return {catalog_changed=true} end
        for i,candidate in ipairs(candidates) do
            local target,chapter,html,assets,css,source,resolved=load_chapter(host,metadata,id,uid,candidate,dir,live,
                allow_previous_version,not options.on_ready and file_stamp or nil)
            if target and (options.expected_idx==nil or chapter.chapterIdx==options.expected_idx)
                and (options.expected_version==nil or target.plan.version==options.expected_version)
                and (options.previous_version==nil or (target.previous_version==true)==options.previous_version) then
                local version=target.plan.version
                local rendered=Content.single_chapter_xhtml(target.book,chapter,html)
                local existing,stamp
                if target.previous_version then
                    local claims={}
                    for path in pairs(type(book.annotation_documents)=='table' and book.annotation_documents or {}) do
                        if Claims.retained_copy(book,path,uid,claims) then
                            if not live() then return end
                            existing,stamp=existing_copy(target.book,path,uid,version,rendered,assets,css,resolved)
                            if existing then break end
                        end
                    end
                else
                    existing,stamp=existing_copy(target.book,previous,uid,version,rendered,assets,css,resolved)
                    if not existing then existing,stamp=existing_copy(target.book,alternate,uid,version,rendered,assets,css,resolved) end
                end
                if existing then
                    local bound=options.bind and options.bind(existing)
                    if (not options.bind or bound) and file_stamp(existing)==stamp then
                        return {path=existing,candidate=i,bound=bound,previous_version=target.previous_version,catalog=target.source,
                            stamp=stamp,restored_catalog=restore_missing_catalog(target)}
                    end
                end
                local _,staged=Content.save_chapter_epub(host.settings,target.book,chapter,html,assets,css,
                    {book_id=id,book_version=version},source,nil,live,stage)
                local staged_stamp=file_stamp(staged.path)
                local bound=staged_stamp and options.bind and options.bind(staged.path)
                -- The click must still refer to the same captured chapter.
                if staged_stamp and (not options.bind or bound) and file_stamp(staged.path)==staged_stamp then
                    return {copy=staged,chapter=chapter,candidate=i,bound=bound,previous_version=target.previous_version,catalog=target.source,
                        stamp=staged_stamp,restored_catalog=restore_missing_catalog(target)}
                end
                Cache.discard_copy(staged)
            end
        end
    end,function(result)
        if result and result.catalog_changed or options.check_catalog and not options.check_catalog(result and result.restored_catalog) then
            cleanup()
            if current() then host:showInfo(_('Reading position or cache changed. Please try again.')) end
            return false
        end
        local candidate=result and candidates[result.candidate]
        if not candidate then return fail() end
        local store=Plan:new(library,scope,candidate.kind)
        local latest=store:read(id,live,candidate.slot)
        local saved,changed=Access.load_cached_book(host.settings,id)
        local first,second=Access.cached_chapter_candidates(saved and saved.cached_chapters,uid)
        if not latest or latest.revision~=candidate.revision
            or options.expected_version and latest.version~=options.expected_version or changed or first~=previous
            or second~=alternate or root(host,saved or book)~=dir then return fail() end
        local previous_version=saved and Identity.version(saved.bookVersion)>latest.version or false
        if previous_version~=(result.previous_version==true) then return fail() end
        local path,stamp=result.path,result.stamp
        local recorded_book=saved
        if path and (not stamp or file_stamp(path)~=stamp
            or previous_version and not Claims.retained_copy(saved,path,uid)
            or not previous_version and path~=previous and path~=alternate) then return fail() end
        if result.copy and result.chapter then
            copy=result.copy
            if copy.path~=stage.path or copy.target~=stage.target then copy=nil end
            if not copy or not stamp or file_stamp(copy.path)~=stamp or not Cache.publish_copy(copy)
                or not Open.matches_opened_file(copy.target,stamp) then return fail() end
            stamp=file_stamp(copy.target)
            if not stamp then return fail() end
            local change={cache_dir=dir}
            if not previous_version then change.cached_chapters={[uid]=copy.target} end
            Content.register_annotation_document(change,copy.target,{result.chapter})
            local called,recorded,record=pcall(settings.record_download,settings,id,saved or {
                book_id=id,title=metadata.title,author=metadata.author,bookVersion=latest.version,
                intro=metadata.intro,cover=metadata.cover,
            },change)
            if not called or recorded~=true then return fail() end
            recorded_book=record or saved
            path,copy=copy.target,nil
        end
        if not path or file_stamp(path)~=stamp then return fail() end
        cleanup()
        if options.on_ready then return options.on_ready(path,result.bound,result.restored_catalog,previous_version) end
        local recorded_first,recorded_second=Access.cached_chapter_candidates(recorded_book and recorded_book.cached_chapters,uid)
        local recorded_version=Identity.version(saved and saved.bookVersion or recorded_book and recorded_book.bookVersion)
        local function dispatch_guard(closed)
            if not source_current(closed) or (closed and (host.shelf_view or host._book_detail_view
                or host._saved_chapter_menu or host._chapter_list_view or host._cached_chapter_open)) then return false end
            local plan=store:read(id,scope_current,candidate.slot)
            local fresh,conflicts=Access.load_cached_book(settings,id)
            local a,b=Access.cached_chapter_candidates(fresh and fresh.cached_chapters,uid)
            local catalog=result.catalog
            local catalog_current=catalog and (catalog.path and file_stamp(catalog.path)==catalog.stamp
                or catalog.revision and library:getChapterCatalogRevision(id)==catalog.revision)
            if plan and not plan.completed and plan.revision==latest.revision and plan.version==latest.version
                and not conflicts and root(host,fresh or book)==dir and Identity.version(fresh and fresh.bookVersion)==recorded_version
                and a==recorded_first and b==recorded_second and (not previous_version or Claims.retained_copy(fresh,path,uid))
                and catalog_current and (not options.check_catalog or options.check_catalog(result.restored_catalog))
                and file_stamp(path)==stamp then return true end
            host:showInfo(_('Reading position or cache changed. Please try again.'))
            return false
        end
        local open_options={archive_stamp=stamp,dispatch_guard=dispatch_guard,position=options.resume_position,
            recreated_chapter_uid=result.copy and uid or nil,selected_chapter_uid=options.remember_selection and uid or nil}
        if previous_version then
            if not current() then return false end
            return host:openFile(path,nil,nil,nil,open_options)
        end
        return host:openFile(path,nil,saved or metadata,current,open_options)
    end,{max_bytes=65536,message=_('Opening saved chapter…'),cleanup=cleanup,
        on_cancel=options.on_cancel,on_stale=options.on_stale})
end

function M.open_earlier(host,book,uid,version,current,options)
    local scope=host.settings:get_auth_scope()
    local candidates=M.find(host,Access.display_book_id(book.book_id or book.bookId),uid,scope,current,version)
    options.previous_version=true
    options.expected_version=version
    return M.open(host,book,uid,candidates or {},current,options)
end

-- Recover the exact chapter before offering another cached chapter or an
-- online download. Seeking is enabled only for a matching local text point.
function M.resume(host,book,uid,view,origin,on_unavailable,known_catalog,known_index,checked_candidate)
    local db=host.library_db
    if not host.client or not db or not db.getProfileState then return false end
    local scope=host.settings.get_auth_scope and host.settings:get_auth_scope()
    local id=Access.display_book_id(book.book_id or book.bookId)
    if not id or not scope then return false end
    if not M.has_workspace(host,book) then return false end
    local Reading=require('weread.ui.book_reading')
    local account=db:accountKey()
    local positions=Reading.local_positions(book,account)
    if not uid and not (book.chapter_uid or book.chapter_idx) then
        local pending,pending_idx=Reading.local_chapter_hint(positions[1],id,account)
        local recent,recent_idx=Reading.local_chapter_hint(positions[2],id,account)
        if not (pending or pending_idx or recent or recent_idx) then return false end
    end
    local owner=view or origin and origin.owner or host.shelf_view
    local page_current=require('weread.ui.page_scope').capture(host,owner,view and '_book_detail_view' or 'shelf_view')
    local function current()
        return not host._weread_suspended and page_current() and (not origin or origin.current())
    end
    if not current() then return false end
    local Resume=require('weread.ui.read_resume')
    local function open_resume(result)
        if not result or not result.candidates then return on_unavailable() end
        local position=Resume.from_book(book,account)
        if position and position.chapter_uid~=result.uid then position=nil end
        local function matching_book(restored)
            local latest=Access.load_cached_book(host.settings,id)
            if not latest or not Reading.same_chapter_hints(book,latest,account) then return end
            if result.source and not require('weread.lib.cached_catalog_snapshot').current(host,latest,result.source,Open.stamp,restored) then return end
            local saved=Resume.from_book(latest,account)
            if saved and saved.chapter_uid~=result.uid then saved=nil end
            return Resume.same_position(position,saved)
        end
        return M.open(host,book,result.uid,result.candidates,current,{
            owner=owner,on_unavailable=on_unavailable,expected_idx=result.index,check_catalog=matching_book,
            resume_position=position,
            bind=position and function(path)
                local snapshot=require('weread.lib.cached_book_search').snapshot(path,id,result.uid)
                local record=snapshot and snapshot.record
                return record and record.raw_sha256==position.raw_sha256
                    and require('weread.lib.position_source').coordinate_basis(record.format)==position.basis
            end or nil,
        })
    end
    if checked_candidate then
        open_resume({uid=uid,candidates={checked_candidate},source=known_catalog,index=known_index})
    else
        Open.start(host,owner,current,function()
            local target,source,index=Access.book_id(uid),known_catalog,known_index
            if not target then target,source,index=M.resume_uid(host,book,account,Open.stamp) end
            if not target then return end
            local candidates=M.find(host,id,target,scope,current)
            if candidates then return {uid=target,candidates=candidates,source=source,index=index} end
        end,open_resume,{max_bytes=65536,message=_('Checking saved chapters…')})
    end
    return true
end

return M
