-- Resolve the best offline copy in a worker. Only the live UI can open it.
local Access=require('weread.lib.read_access')
local Context=require('weread.lib.source_context')
local Reading=require('weread.ui.book_reading')
local Scope=require('weread.ui.page_scope')
local Worker=require('weread.ui.cached_chapter_open')
local UI=require('ui/uimanager')
local _=require('weread.lib.plugin_util').tr
local M={}

local function same_fields(left,right)
    if left==right then return true end
    if type(left)~='table' or type(right)~='table' then return false end
    for key,value in pairs(left) do if right[key]~=value then return false end end
    for key in pairs(right) do if left[key]==nil then return false end end
    return true
end

local function same_resume(left,right,account)
    if left.cached_full_book~=right.cached_full_book or left.cached_file~=right.cached_file
        or not same_fields(left.cached_chapters,right.cached_chapters)
        or left.progress~=right.progress
        or not same_fields(left.unindexed_resume,right.unindexed_resume)
        or not same_fields(left.cb_cloud_view_resume,right.cb_cloud_view_resume) then return false end
    return Reading.same_chapter_hints(left,right,account)
end

local function file_unchanged(copy)
    return copy.stamp and Worker.stamp(copy.path)==copy.stamp
end

function M.start(host,book,view,origin,resolve,open,on_miss)
    local owner=view or origin.owner
    local scope=Scope.capture(host,owner,view and '_book_detail_view')
    local epoch=host.settings:get('auth_epoch',0)
    local account=host.library_db and host.library_db:accountKey()
    local document=host.ui and host.ui.document
    local sync=host.progress_sync
    local generation,navigation=sync and sync.generation,sync and sync.chapter_navigation_generation
    local function location()
        return Context.location(document,host.ui.view and host.ui.view.view_mode)
    end
    local point=document and location()
    local function current()
        local top=UI:getTopmostVisibleWidget()
        local job=host._cached_chapter_open
        return (top==owner or job and job.owner==owner and job.busy and top==job.busy)
            and not host._weread_suspended and (not view or not view._detail_closed)
            and (not origin or origin.current()) and scope() and host.settings:get('auth_epoch',0)==epoch
            and host.progress_sync==sync
            and (not sync or sync.generation==generation and sync.chapter_navigation_generation==navigation)
            and (not point or Context.same_location(point,location()))
    end
    local function changed()
        host:showInfo(_('Reading position or cache changed. Please try again.'))
        return false
    end
    if host._read_resume_token then require('weread.ui.read_resume').cancel(host) end
    local unindexed=package.loaded['weread.ui.unindexed_resume']
    if unindexed then unindexed.cancel(host) end
    return Worker.start(host,owner,current,function()
        return resolve(Worker.stamp)
    end,function(result)
        if type(result)~='table' or result.error then
            host:showInfo(_('The downloaded chapter is unavailable or could not be verified.'))
            return false
        end
        local load_book=view and view._download_book_record or origin and origin.load_book
        local latest
        if load_book then latest=load_book()
        else latest=Access.load_cached_book(host.settings,book.book_id or book.bookId) end
        if not latest or not same_resume(book,latest,account) then return changed() end
        local function catalog_current()
            return not result.resume_catalog or require('weread.lib.cached_catalog_snapshot').current(
                host,latest,result.resume_catalog,Worker.stamp)
        end
        if not catalog_current() then return changed() end
        if result.path then
            return open(host,latest,result,function()
                if not current() then return false end
                if not file_unchanged(result) or not catalog_current() then return changed() end
                return true
            end)
        end
        if result.copies then
            for _,copy in ipairs(result.copies) do if not file_unchanged(copy) then return changed() end end
            return open(host,latest,result)
        end
        return on_miss(result.reason,result.uid,result.resume_catalog,result.resume_idx)
    end,{message=_('Checking downloaded copy…\nTap or press a key to cancel.'),max_bytes=65536,
        shelf_owner=not view and owner or nil})
end

return M
