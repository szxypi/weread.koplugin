-- Open a chapter for the compatibility progress mapper after verifying its EPUB.
local ConfirmBox=require('ui/widget/confirmbox')
local UI=require('ui/uimanager')
local Access=require('weread.lib.read_access')
local Archive=require('weread.lib.source_archive')
local CachePath=require('weread.lib.chapter_cache_path')
local Claims=require('weread.lib.chapter_cache_claim')
local Context=require('weread.lib.source_context')
local Identity=require('weread.lib.book_file_identity')
local Link=require('weread.lib.network_link')
local Open=require('weread.ui.cached_chapter_open')
local Util=require('weread.lib.plugin_util')
local _,T=Util.tr,Util.T
local M={}
local unavailable='target_chapter_unavailable'
local cancelled='target_chapter_download_cancelled'

local function verified_chapter(record,path,uid)
    local proof=Claims.inspect(record,path,nil,true)
    local item=proof.kind=='single' and proof.uid==uid and 'chapter'
        or proof.kind=='combined' and 'chapter_'..uid
    local member=item and proof.rendered_paths[item]
    local version=Identity.version(record.bookVersion)
    if not member or version>0 and proof.book_version and proof.book_version>0 and version~=proof.book_version then return false end
    local container=Archive.epub_container_readable(path)
    local body=Archive.epub_chapter_readable(path,member)
    if container~=nil and body~=nil then return container and body end
    -- Some older platforms lack the seekable ZIP probe. The bounded full walk
    -- can still verify this pair of entries in the worker.
    if container==false or body==false then return false end
    local name='META-INF/container.xml'
    local members=Archive.read(path,{[name]=1024*1024,[member]=Archive.MAX_MEMBER_BYTES})
    return members and #members[name]>0 and #members[member]>0
end

function M.open(host,book,chapter)
    if type(book)~='table' or type(chapter)~='table' then return false,unavailable end
    local id=Access.book_id(book.book_id or book.bookId)
    local uid=Access.book_id(chapter.chapterUid or chapter.chapterId)
    local reader,settings,library=host.ui,host.settings,host.library_db
    local document=reader and reader.document
    local function location() return document and Context.location(document,reader.view and reader.view.view_mode) end
    local origin=location()
    local auth=settings and settings:get_auth_scope()
    local owner=library and library:accountKey()
    local epoch=host.discovery_epoch or 0
    local sync=host.progress_sync
    local pending,scope=sync and sync.pending_jump,sync and sync:_scope()
    if not pending or not id or not uid or tostring(pending.book_id)~=id or tostring(pending.chapter_uid)~=uid
        or not auth or not owner or not origin then return false,unavailable end

    local function same_account()
        return host.settings==settings and host.library_db==library and library:accountKey()==owner
            and settings:auth_scope_matches(auth)
    end
    local function owned()
        return host.ui==reader and reader.document==document and host.progress_sync==sync
            and same_account() and sync.pending_jump==pending
    end
    local function view_current() return Context.same_location(origin,location()) end
    local function usable(closed)
        return not host._weread_suspended and owned() and Link.available(host)
            and (host.discovery_epoch or 0)==epoch+(closed and 1 or 0)
            and sync:chapter_request_current(pending,scope) and sync:cloud_choice_current(pending.baseline)
            and view_current()
    end
    local function current() return usable(false) end
    local function abandon(reason)
        if owned() then sync:cancel_pending_jump(reason,true) end
    end
    local function mapped(path)
        local record=Access.load_cached_book(settings,id)
        if record and (not record._library_account_key or record._library_account_key==owner)
            and Access.is_cached_chapter(record.cached_chapters,uid,path) then return record end
    end
    if not current() then return false,unavailable end
    pending.view_current=view_current

    local confirm_download
    local function try_open(path,stamp,from_cache)
        return Open.start(host,pending,current,function()
            local record=mapped(path)
            if not record or CachePath.file_stamp(path)~=stamp then return {changed=true} end
            if not verified_chapter(record,path,uid) then return end
            return {stamp=stamp}
        end,function(result)
            local notice=_('Reading position or cache changed. Please try again.')
            if not result or not result.stamp then
                if from_cache and not (result and result.changed) then return confirm_download(true) end
                abandon(unavailable)
                return host:showInfo(notice)
            end
            local function dispatch_guard(closed)
                if not usable(closed) then return false end
                if CachePath.file_stamp(path)==stamp and mapped(path) then return true end
                host:showInfo(notice)
                return false
            end
            local handoff=sync:chapter_handoff(path,function(next_host)
                if not next_host._weread_suspended and next_host.library_db and next_host.library_db:accountKey()==owner
                    and next_host.settings:auth_scope_matches(auth) and Open.active_file_stamp(next_host,path,stamp) then
                    return true
                end
                next_host:showInfo(notice)
                return false
            end)
            if not handoff or host:openFile(path,handoff,nil,nil,{dispatch_guard=dispatch_guard})==false then abandon(unavailable) end
        end,{on_cancel=function() abandon(cancelled) end,on_stale=function() abandon(unavailable) end})
    end
    confirm_download=function(ambiguous)
        local title=chapter.title or T(_('Chapter %1'),uid)
        local confirm
        confirm=ConfirmBox:new{
            text=ambiguous and T(_('The cached file cannot be confirmed as "%1". Download it again and open the cloud position? The old file and notes are kept.'),title)
                or T(_("Cloud progress is in \"%1\", but this chapter has not been downloaded.\n\nDownload and open it now?"),title),
            ok_text=_('Download target chapter'),cancel_text=_('Cancel'),
            ok_callback=host:safeCallback(_('Download target chapter'),function()
                UI:close(confirm)
                if not current() then return abandon(cancelled) end
                local started=require('weread.ui.download_recovery').start(host,book,{chapter},'chapter',{
                    single_chapter=true,silent_completion=true,offer_read=false,
                    bind_reader_open=true,read_current=same_account,recovery_current=current,
                    on_complete=function(ok,path,receipt)
                        if not ok or not current() then return abandon(ok and unavailable or path) end
                        -- Both download paths release their job after this callback.
                        UI:scheduleIn(.1,function()
                            if not current() or type(receipt)~='table' or receipt.path~=path or receipt.book_id~=id
                                or receipt.chapter_uid~=uid or not receipt.stamp then return abandon(unavailable) end
                            try_open(path,receipt.stamp,false)
                        end)
                    end,
                })
                if started==false then abandon(unavailable) end
            end),
            cancel_callback=function() abandon(cancelled) end,
        }
        UI:show(confirm)
        return true
    end
    local cached=Access.cached_chapter(book.cached_chapters,uid)
    local stamp=CachePath.file_stamp(cached)
    if stamp then return try_open(cached,stamp,true)~=false end
    return confirm_download(false)
end

return M
