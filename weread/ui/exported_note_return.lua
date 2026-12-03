-- Keep one in-memory reading origin while browsing exported notes.
local LocalExport=require('weread.lib.local_export')
local Open=require('weread.ui.cached_chapter_open')
local NativePosition=require('weread.lib.chapter_link_position')
local _=require('weread.lib.plugin_util').tr
local M={}

local function stamp(path)
    if type(path)=='string' and #path<=4096 and path:sub(1,1)=='/' and not path:find('[%z%c]')
        and require('libs/libkoreader-lfs').symlinkattributes(path,'mode')=='file' then return Open.stamp(path) end
end

local function same_scope(host,origin)
    local settings=host.settings
    return settings.data_dir==origin.data_dir and settings:get('auth_epoch',0)==origin.epoch
        and (host.library_db and host.library_db:accountKey())==origin.account
        and (origin.auth and settings:auth_scope_matches(origin.auth)
            or not origin.auth and not settings:get_auth_scope() and not settings:get_auth_scope(true))
end

function M.available(host)
    local receipt=host._notes_export_return
    local ui=host.ui
    if receipt and ui and not host._weread_suspended and ui==require('apps/reader/readerui').instance
        and ui.document==receipt.document and receipt.document.file==receipt.path
        and host._reader_session_gen==receipt.session and same_scope(host,receipt.origin) then return receipt end
end

local function capture(host)
    local ui=host.ui
    local document=ui and ui.document
    if not document or host._weread_suspended or not ui.rolling then return end
    local path=document.file
    if LocalExport.kind(host.settings,path)=='notes' then
        local receipt=M.available(host)
        if receipt and stamp(path)==receipt.stamp then return receipt.origin end
        return
    end
    local identity=LocalExport.opened_stamp(document)
    if not identity or stamp(path)~=identity then return end
    local point=NativePosition.capture(ui)
    local xpointer=point.xpointer
    if type(xpointer)~='string' or #xpointer==0 or #xpointer>4096 or xpointer:find('[%z%c]')
        or not document:isXPointerInDocument(xpointer) then return end
    local settings=host.settings
    local origin={path=path,stamp=identity,point=point,data_dir=settings.data_dir,
        epoch=settings:get('auth_epoch',0),auth=settings:get_auth_scope(),
        account=host.library_db and host.library_db:accountKey()}
    if same_scope(host,origin) then return origin end
end

function M.open(host,path)
    local source=host.ui and host.ui.rolling and LocalExport.kind(host.settings,path)=='notes' and capture(host)
    local expected=source and stamp(path)
    if not expected or source.path==path then return LocalExport.open(host,path) end
    LocalExport.open(host,path,function(reader)
        local target=reader and reader.weread
        local document=reader and reader.document
        local current=LocalExport.opened_stamp(document)
        if not target or not document or document.file~=path or not current or stamp(path)~=current
            or not Open.matches_opened_file(path,expected) or not same_scope(target,source) then return end
        target._notes_export_return={origin=source,path=path,stamp=current,document=document,session=target._reader_session_gen}
    end)
end

local function unavailable(host)
    host:showInfo(_('The original reading position is unavailable or has changed.'))
end

function M.back(host,receipt)
    if not receipt or receipt~=M.available(host) then return false end
    local origin=receipt.origin
    if stamp(receipt.path)~=receipt.stamp or stamp(origin.path)~=origin.stamp then return unavailable(host) end
    -- The anchor already resolved in the outgoing, fully rendered view.
    -- Verify it again in the actual reopened ReaderUI with the user's layout.
    host._notes_export_return=nil
    return LocalExport.open_resume(host,origin.path,function(reader)
        local target=reader and reader.weread
        local document=reader and reader.document
        local expected=LocalExport.opened_stamp(document)
        if not target or not document or document.file~=origin.path then return end
        if not expected or stamp(origin.path)~=expected or not Open.matches_opened_file(origin.path,origin.stamp)
            or not same_scope(target,origin) or not NativePosition.restore(reader,origin.point) then unavailable(target) end
    end)
end

return M
