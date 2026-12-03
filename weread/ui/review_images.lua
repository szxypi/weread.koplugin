-- A review owns its pending image request and any image viewer above it.
local UI=require('ui/uimanager')
local Images=require('weread.ui.thought_images')
local Popup=require('weread.ui.shelf_popup')
local Util=require('weread.lib.plugin_util')
local _,T=Util.tr,Util.T
local M={}

local function stop_batch(host,owner,closing)
    local job=owner.review_image_batch
    if not job then return end
    owner.review_image_batch=nil
    job.guard:close()
    if job.worker then job.worker:cancel() end
    if host.busy_message==job.dialog then host.busy_message=nil end
    if not closing and Popup.current(job.view,job.dialog) then Popup.close(job.view) end
end

function M.cancel(host,owner)
    if owner then stop_batch(host,owner) end
    local image_owner=owner and owner.review_image_owner
    if not image_owner then return end
    owner.review_image_owner=nil
    Images.cancel(host,image_owner)
    local widget=image_owner.widget;image_owner.widget=nil
    if widget then UI:close(widget) end
end

function M.open(host,owner,book,review,index,detail,current_view)
    if not current_view() or owner.detail~=detail or owner.review_image_owner then return false end
    local id=book.book_id or book.bookId
    if type(id)=='number' then id=string.format('%.0f',id) end
    local urls=require('weread.lib.thought_attachments').decode(review.attachment_urls)
    if not urls or not require('weread.lib.thought_image_store').key(id,review.review_id,urls[index]) then
        host:showInfo(_('Could not open this review image.'));return false
    end
    local image_owner={id=id,account=owner.account,generation=1}
    owner.review_image_owner=image_owner
    local function current()
        return owner.review_image_owner==image_owner and current_view() and owner.detail==detail
    end
    local adapter={
        cache_only=owner.saved_current~=nil,
        loading=_('Loading review image…'),failure=_('Could not open this review image.'),
        offline=_(owner.saved_current and 'Not saved on this device' or 'This image is not saved on this device. Connect to view it.'),
        title=_('Review image'),
        viewer_current=function() return current() and not image_owner.widget end,
        scope_current=current,
        stopped=function()
            if owner.review_image_owner==image_owner and not image_owner.widget then owner.review_image_owner=nil end
        end,
        show=function(widget)
            if not current() then return false end
            local old=widget.onCloseWidget
            widget.onCloseWidget=function(value,...)
                if image_owner.widget==value then image_owner.widget=nil end
                if owner.review_image_owner==image_owner then owner.review_image_owner=nil end
                if old then return old(value,...) end
            end
            image_owner.widget=widget;UI:show(widget);return true
        end,
        close_failed=function(widget,image)
            if image_owner.widget==widget then
                image_owner.widget=nil;pcall(UI.close,UI,widget)
            elseif image.free then image:free() end
        end,
    }
    local opened=Images.open(host,image_owner,{reviewId=review.review_id,attachment_urls=review.attachment_urls},
        index,detail,current,1,adapter)
    if not opened and owner.review_image_owner==image_owner then owner.review_image_owner=nil end
    return opened
end

local function plan(items,limit)
    local Attachment=require('weread.lib.thought_attachments')
    local key=require('weread.lib.thought_edit_contract').key
    local entries,seen={},{}
    for _index,review in ipairs(items) do
        local id=review.review_id
        local urls=key(id) and Attachment.decode(review.attachment_urls)
        if urls then
            local previous=seen[id] or {}
            seen[id]=previous
            for _image,url in ipairs(urls) do
                if not previous[url] then
                    if #entries==limit then return entries,true end
                    entries[#entries+1]={review=id,url=url}
                    previous[url]=true
                end
            end
        end
    end
    return entries,false
end

local function save_batch(host,owner,id,items,current)
    local view=owner.view
    if not view or not current() or view._shelf_popup or host.busy_message or host._weread_suspended then return end
    local Network=require('weread.lib.network_link')
    local label=_('Save review images for offline use')
    if not Network.available(host) then host:showOffline(label);return end
    local Store=require('weread.lib.thought_image_store')
    local entries,limited=plan(items,Store.MAX_ENTRIES)
    if #entries==0 then host:showInfo(_('No review images available to save.'));return end
    local ok,guard=pcall(function() return require('weread.lib.native_position_guard'):new() end)
    if not ok or not guard then host:showInfo(_('Could not start saving review images.'));return end
    local library=host.library_db
    local job={guard=guard,view=view}
    owner.review_image_batch=job
    local function active()
        return owner.review_image_batch==job and guard:valid() and not host._weread_suspended
            and host.library_db==library and library:accountKey()==owner.account
            and current() and Popup.current(view,job.dialog)
    end
    local function finish(result)
        if owner.review_image_batch~=job then return end
        local visible=active()
        stop_batch(host,owner)
        if not visible then return end
        if type(result)~='table' or type(result.saved)~='number' or type(result.cached)~='number'
            or result.saved<0 or result.cached<0 or result.saved+result.cached~=#entries then
            host:showInfo(_('Review image saving stopped. Previously saved images are kept.'));return
        end
        local message=T(_('Review images: %1 saved, %2 already cached.'),tostring(result.saved),tostring(result.cached))
        if limited then
            message=message..'\n'..T(_('This batch checked the first %1 picture references.'),tostring(#entries))
        end
        host:showInfo(message)
    end
    local function progress(done)
        return T(_('Saving review images: %1/%2'),tostring(done),tostring(#entries))
    end
    local shown,dialog=pcall(function() return require('weread.ui.download_dialog'):new{
        title=progress(0),progress_max=#entries,buttons={{{text=_('Cancel'),callback=function() finish() end}}},
    } end)
    if not shown or not dialog then
        stop_batch(host,owner);host:showInfo(_('Could not start saving review images.'));return
    end
    job.dialog=dialog
    host.busy_message=dialog
    local closed=dialog.onCloseWidget
    dialog.onCloseWidget=function(widget,...)
        if owner.review_image_batch==job then stop_batch(host,owner,true) end
        if closed then return closed(widget,...) end
    end
    job.on_disconnect=function() if owner.review_image_batch==job then finish() end end
    if not Popup.show(view,dialog,function(widget) widget:show() end) then stop_batch(host,owner);return end
    local created,worker=pcall(function() return require('weread.lib.memory_worker'):new{
        scheduler=UI,codec=host.client,timeout=300,
    } end)
    if not created or not worker then finish();return end
    job.worker=worker
    local function task(report)
        local Image=require('weread.lib.thought_image')
        local store=Store:new(library)
        local keys,saved,cached={},0,0
        local function writable() return active() and Network.available(host) end
        local paced=false
        for index,entry in ipairs(entries) do
            if not writable() then return end
            local key=Store.key(id,entry.review,entry.url)
            local reference=keys[entry.url]
            local status
            if reference then
                if store:read(owner.account,key) then status='cached'
                else
                    local bytes=store:read(owner.account,reference)
                    if bytes then
                        local accepted=store:write(owner.account,key,bytes,{preserve_existing=true,current=writable})
                        status=accepted=='exists' and 'cached' or accepted and 'saved'
                    end
                end
            else
                if paced then require('socket').sleep(.25) end
                status=Image.prefetch(host.client,library,owner.account,id,entry.review,entry.url,writable)
                paced=status=='saved'
                keys[entry.url]=key
            end
            if not status then return end
            if status=='saved' then saved=saved+1 else cached=cached+1 end
            report(index)
        end
        return {saved=saved,cached=cached}
    end
    local started,running=pcall(worker.start,worker,task,function(result)
        if owner.review_image_batch==job then finish(result) end
    end,function(done)
        if active() then dialog:reportProgress(done,progress(done)) end
    end,#entries)
    if (not started or not running) and owner.review_image_batch==job then finish() end
end

function M.batch_action(host,owner,id,items,current)
    if not owner.account or not require('weread.lib.my_cloud_marks').display_id(id) then return end
    for _index,review in ipairs(items) do
        if review.review_id and type(review.attachment_urls)=='string' and review.attachment_urls~='' then
            return function() return save_batch(host,owner,id,items,current) end
        end
    end
end

function M.network_disconnected(owner)
    local job=owner and owner.review_image_batch
    if job then job.on_disconnect() end
end
return M
