-- A successful cross-file jump can return to the reader that launched it.
local LocalExport=require('weread.lib.local_export')
local Open=require('weread.ui.cached_chapter_open')
local NativePosition=require('weread.lib.chapter_link_position')
local Context=require('weread.lib.source_context')
local _=require('weread.lib.plugin_util').tr
local M={}

local function stamp(path)
    if path then
        return Open.stamp_info(require('libs/libkoreader-lfs').symlinkattributes(path))
    end
end

local function same_scope(host,origin)
    return host.settings.data_dir==origin.data_dir and host.library_db:accountKey()==origin.account
        and host.settings:auth_scope_matches(origin.scope)
end

local function active_document(host)
    local ui=host.ui
    local Reader=package.loaded['apps/reader/readerui']
    if Reader and not host._weread_suspended and ui and ui.rolling and ui==Reader.instance then
        return ui.document
    end
end

function M.capture(host,account,scope)
    local doc=active_document(host)
    local original=doc and LocalExport.opened_stamp(doc)
    if not original or stamp(doc.file)~=original then return end
    local origin={path=doc.file,stamp=original,data_dir=host.settings.data_dir,account=account,scope=scope}
    if not same_scope(host,origin) then return end
    local point=NativePosition.capture(host.ui)
    if type(point.xpointer)=='string' and #point.xpointer>0 and #point.xpointer<=8192
        and doc:isXPointerInDocument(point.xpointer) then
        origin.point=point
        return origin
    end
end

function M.attach(host,origin,verified_stamp)
    local doc=active_document(host)
    local opened=doc and LocalExport.opened_stamp(doc)
    if not opened or doc.file==origin.path or not same_scope(host,origin) or stamp(doc.file)~=opened
        or not Open.matches_opened_file(doc.file,verified_stamp) then return end
    host._mark_navigation_return={origin=origin,document=doc,session=host._reader_session_gen,path=doc.file,stamp=opened}
end

function M.available(host)
    local receipt=host._mark_navigation_return
    if receipt and active_document(host)==receipt.document and receipt.document.file==receipt.path
        and host._reader_session_gen==receipt.session and same_scope(host,receipt.origin) then return receipt end
end

local function unavailable(host)
    host:showInfo(_('The original reading position is unavailable or has changed.'))
    return false
end

local function location(host,doc)
    return Context.location(doc,host.ui.view and host.ui.view.view_mode)
end

function M.back(host,receipt)
    if not receipt or M.available(host)~=receipt then return false end
    local origin=receipt.origin
    local settings,library=host.settings,host.library_db
    local epoch=host.discovery_epoch or 0
    local before=location(host,receipt.document)
    return LocalExport.open_resume(host,origin.path,function(reader)
        local active=reader and reader.weread
        local doc=reader and reader.document
        -- KOReader publishes ReaderUI.instance after calling after_open_callback.
        if not active or active.ui~=reader or active._weread_suspended or not reader.rolling
            or not doc or doc.file~=origin.path or not same_scope(active,origin) then return end
        -- History updates access time as KOReader opens the verified inode.
        if stamp(origin.path)~=LocalExport.opened_stamp(doc)
            or not Open.matches_opened_file(origin.path,origin.stamp)
            or not NativePosition.restore(reader,origin.point) then return unavailable(active) end
    end,{dispatch_guard=function(closed)
        if M.available(host)~=receipt or host.settings~=settings or host.library_db~=library
            or (host.discovery_epoch or 0)~=epoch+(closed and 1 or 0)
            or not Context.same_location(before,location(host,receipt.document)) then return false end
        if stamp(receipt.path)~=receipt.stamp or stamp(origin.path)~=origin.stamp then return unavailable(host) end
        if closed then host._mark_navigation_return=nil end
        return true
    end})
end

return M
