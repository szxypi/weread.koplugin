-- Open committed chapters from an unfinished download without updating its plan.
local Access=require('weread.lib.read_access')
local Content=require('weread.lib.content')
local Identity=require('weread.lib.book_file_identity')
local Operations=require('weread.lib.book_operation')
local Cache=require('weread.lib.chapter_cache_path')
local Recovery=require('weread.ui.download_recovery')
local Plan=require('weread.lib.native_direct_batch_plan')
local _=require('weread.lib.plugin_util').tr
local M={}

local function root(host,book)
    return Content.book_resolved_dir(host.settings,book.book_id or book.bookId,book)
end

function M.list(host,entry,current)
    local target=Recovery.cachedTargets(host,entry,current)
    if not target then return end
    local lease,reason=Operations.open(root(host,target.book),false)
    if not lease then return reason=='absent' and {rows={}} or nil end
    local ok,rows=pcall(function()
        local workspace=Recovery.checkpointWorkspace(host,entry,target)
        if not workspace then return {} end
        local complete=Content.full_download_completed_chapters(workspace,target.chapters,nil,false,true)
        local result={}
        for index,chapter in ipairs(target.chapters) do
            if complete[index] then
                result[#result+1]={index=index,uid=chapter.chapterUid,text=chapter.title}
            end
        end
        return result
    end)
    lease:release()
    if ok then return {rows=rows} end
end

local function existing_copy(book,path,uid,version,xhtml,css,source)
    if not Cache.is_saved_copy(path,book.cache_dir,book.book_id,uid)
        or require('libs/libkoreader-lfs').symlinkattributes(path,'mode')~='file' then return end
    local Position=require('weread.lib.position_source')
    local chapter_path,style_path='OEBPS/text/chapter.xhtml','OEBPS/style.css'
    local wanted={[Identity.PATH]=Identity.MAX_BYTES,[chapter_path]=#xhtml,[style_path]=math.max(1,#css)}
    local meta=source and Position.meta_path(uid)
    if meta then wanted[meta]=Position.MAX_META_BYTES end
    local archive=require('weread.lib.source_archive')
    local members=archive.read(path,wanted)
    local identity=members and Identity.decode(members[Identity.PATH])
    if not identity or identity.book_id~=book.book_id or identity.book_version~=version or identity.chapter_count~=1
        or members[chapter_path]~=xhtml or members[style_path]~=css then return end
    local record=meta and Position.decode_metadata(members[meta])
    if source and (not record or record.capture_id~=source.receipt or record.file_id~=identity.file_id) then return end
    if archive.epub_container_readable(path)~=false then return path end
end

function M.open(host,entry,item,current,run)
    local unavailable=_('This saved chapter could not be opened. Check storage or reconnect to continue the download.')
    local scope=host.settings:get_auth_scope()
    if not scope or not current() then return end
    local id=entry.record.book_id
    local book,conflict=Access.load_cached_book(host.settings,id)
    if conflict then host:showInfo(unavailable);return end
    book=book or {book_id=id}
    local dir=root(host,book)
    local lease=Operations.open(dir,false)
    if not lease then host:showInfo(unavailable);return end
    local prepared,stage=pcall(Cache.plan,{book_id=id},{chapterUid=item.uid},dir,true,true)
    if not prepared then lease:release();host:showInfo(unavailable);return end
    local uid=item.uid
    local previous,alternate=Access.cached_chapter_candidates(book.cached_chapters,uid)
    local copy
    local function cleanup()
        if copy then Cache.discard_copy(copy);copy=nil end
        os.remove(stage.path)
        os.remove(stage.path..'.part')
        lease:release()
    end
    local function live()
        return current() and host.settings:auth_scope_matches(scope) and lease:owns()
    end
    run(host,live,_('Opening saved chapter…'),function()
        local target=Recovery.cachedTargets(host,entry,live)
        local chapter=target and target.chapters[item.index]
        if not chapter or chapter.chapterUid~=uid or root(host,target.book)~=dir then return end
        local workspace=Recovery.checkpointWorkspace(host,entry,target)
        if not workspace then return end
        local html,assets,css,source=Content.load_completed_download_chapter(
            workspace,chapter,item.index,Content.load_full_download_css(workspace))
        if not html then return end
        local rendered=Content.single_chapter_xhtml(target.book,chapter,html)
        local existing=existing_copy(target.book,previous,uid,target.plan.version,rendered,css,source)
            or existing_copy(target.book,alternate,uid,target.plan.version,rendered,css,source)
        if existing then return {path=existing} end
        local _,staged=Content.save_chapter_epub(host.settings,target.book,chapter,html,assets,css,
            {book_id=id,book_version=target.plan.version},source,nil,live,stage)
        return {copy=staged,chapter=chapter}
    end,function(result)
        local latest=Plan:new(host.library_db,scope,entry.kind):read(id,live)
        local saved,changed=Access.load_cached_book(host.settings,id)
        local first,second=Access.cached_chapter_candidates(saved and saved.cached_chapters,uid)
        if not result or not latest or latest.revision~=entry.record.revision or changed or first~=previous
            or second~=alternate or root(host,saved or book)~=dir then host:showInfo(unavailable);return end
        local path=result.path
        if path~=previous and path~=alternate then path=nil end
        if result.copy and result.chapter then
            copy=result.copy
            if copy.path~=stage.path or copy.target~=stage.target then copy=nil end
            if not copy or not Cache.publish_copy(copy) then host:showInfo(unavailable);return end
            local change={cache_dir=dir,cached_chapters={[uid]=copy.target}}
            Content.register_annotation_document(change,copy.target,{result.chapter})
            local called,recorded=pcall(host.settings.record_download,host.settings,id,saved or {
                book_id=id,title=entry.book.title,author=entry.book.author,bookVersion=latest.version,
                intro=entry.book.intro,cover=entry.book.cover,
            },change)
            if not called or recorded~=true then host:showInfo(unavailable);return end
            path,copy=copy.target,nil
        end
        if not path then host:showInfo(unavailable);return end
        cleanup()
        host:openFile(path,nil,saved or entry.book,current)
    end,true,false,cleanup)
end
return M
