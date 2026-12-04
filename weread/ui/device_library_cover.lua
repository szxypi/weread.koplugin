-- Read just the requested book cover in a child process. Return a screen-sized
-- preview through the existing memory pipe so no image or reading record is saved.
local UI = require('ui/uimanager')
local Open = require('weread.ui.cached_chapter_open')
local Popup = require('weread.ui.shelf_popup')
local Catalog = require('weread.lib.device_library_catalog')
local _ = require('weread.lib.plugin_util').tr
local M = {}

-- A bounded RGB preview, including its base64 envelope, fits the worker pipe.
local MAX_BYTES = 4 * 1024 * 1024

local function load_cover(root,row,screen_width,screen_height,channels)
    if not Catalog.current(root,row) then return {changed=true} end
    -- This is the worker's private registry. Reopen the file rather than reuse a
    -- document inherited from ReaderUI (the file at that path may have changed).
    require('document/documentregistry').registry = {}
    local bookinfo = require('apps/filemanager/filemanagerbookinfo')
    local image, custom = bookinfo:getCoverImage(nil,row.path)
    if not image and custom then image = bookinfo:getCoverImage(nil,row.path,true) end
    if not image then return end
    local BB = require('ffi/blitbuffer')
    local width, height = image:getWidth(), image:getHeight()
    local ratio = math.min(1,screen_width/width,screen_height/height,math.sqrt(MAX_BYTES/(width*height*channels)))
    local w, h = math.max(1,math.floor(width*ratio)), math.max(1,math.floor(height*ratio))
    if w*h*channels > MAX_BYTES then image:free(); return end
    if w ~= width or h ~= height then
        local scaled = image:scale(w,h)
        image:free()
        image = scaled
    end
    local packed = BB.new(w,h,channels==1 and BB.TYPE_BB8 or BB.TYPE_BBRGB24,nil,w*channels,w)
    packed:fill(BB.COLOR_WHITE)
    packed:alphablitFrom(image)
    image:free()
    local raw = BB.tostring(packed)
    packed:free()
    if not Catalog.current(root,row) then return {changed=true} end
    return {w=w,h=h,data=require('mime').b64(require('ffi/zlib').zlib_compress(raw))}
end

function M.action(host,root,row,get_viewer,current)
    return {id='device_library_cover',text=_('Preview book cover'),callback=function()
        local detail = get_viewer()
        if not detail or not current() or UI:getTopmostVisibleWidget() ~= detail then return end
        local owner = host._device_library
        if not owner or not Catalog.current(root,row) then return host:showInfo(_('This EPUB is no longer available.')) end
        local screen = require('device').screen
        local width, height = screen:getWidth(), screen:getHeight()
        local channels = screen:isColorEnabled() and 3 or 1
        local function active()
            local top = UI:getTopmostVisibleWidget()
            return current() and not host._weread_suspended and host._device_library == owner
                and get_viewer() == detail and (top == detail or host.busy_message and top == host.busy_message)
        end
        Open.start(host,owner,active,function()
            return load_cover(root,row,width,height,channels)
        end,function(result)
            if not Catalog.current(root,row) or result and result.changed then
                return host:showInfo(_('This EPUB is no longer available.'))
            end
            if not result or type(result.data) ~= 'string' then
                return host:showInfo(_('No local book cover could be displayed.'))
            end
            local size = result.w*result.h*channels
            if size < 1 or size > MAX_BYTES then return host:showInfo(_('No local book cover could be displayed.')) end
            local ok, raw = pcall(require('ffi/zlib').zlib_uncompress,require('mime').unb64(result.data),size)
            if not ok or #raw ~= size then return host:showInfo(_('No local book cover could be displayed.')) end
            local BB = require('ffi/blitbuffer')
            local image = BB.fromstring(result.w,result.h,channels==1 and BB.TYPE_BB8 or BB.TYPE_BBRGB24,raw,result.w*channels)
            local made, viewer = pcall(function() return require('ui/widget/imageviewer'):new{
                image=image,image_disposable=true,with_title_bar=false,fullscreen=true,
            } end)
            if not made then
                image:free()
                return host:showInfo(_('No local book cover could be displayed.'))
            end
            if not Popup.show(detail,viewer) then viewer:onCloseWidget() end
        end,{max_bytes=6*1024*1024,message=_('Loading book cover…')})
    end}
end

return M
