-- Bind a note export's original page to its actual files and account scope.
local LocalExport=require('weread.lib.local_export')
local Open=require('weread.ui.cached_chapter_open')
local NativePosition=require('weread.lib.chapter_link_position')
local _=require('weread.lib.plugin_util').tr
local M={}
local KEY='weread_note_origins'
local MAX_SIDECAR_RECEIPTS=4

local function text(value,limit)
    return type(value)=='string' and #value>0 and #value<=limit and not value:find('[%z%c]')
end

local function absolute(path)
    return text(path,4096) and path:sub(1,1)=='/'
end

local function is_stamp(value)
    return text(value,144) and value:match('^%-?%d+:%-?%d+:%d+:%-?%d+:%-?%d+$')
end

local function stamp(path)
    if absolute(path)
        and require('libs/libkoreader-lfs').symlinkattributes(path,'mode')=='file' then return Open.stamp(path) end
end

local function same_scope(host,origin)
    local settings=host.settings
    return settings.data_dir==origin.data_dir and settings:get('auth_epoch',0)==origin.epoch
        and (host.library_db and host.library_db:accountKey())==origin.account
        and (origin.auth and settings:auth_scope_matches(origin.auth)
            or not origin.auth and not settings:get_auth_scope() and not settings:get_auth_scope(true))
end

local function valid_origin(origin)
    return type(origin)=='table' and absolute(origin.path) and is_stamp(origin.stamp)
        and text(origin.data_dir,4096) and type(origin.epoch)=='number' and origin.epoch>=0
        and origin.epoch%1==0 and origin.epoch<9007199254740991
        and (origin.account==nil and origin.auth==nil
            or type(origin.auth)=='table' and text(origin.account,20) and #origin.account==20
                and origin.account:match('^[a-f0-9]+$') and text(origin.auth.vid,32)
                and origin.auth.vid:match('^[1-9]%d*$') and origin.auth.epoch==origin.epoch)
        and type(origin.point)=='table' and text(origin.point.xpointer,4096)
        and (origin.point.viewport==nil or type(origin.point.viewport)=='table')
        and origin.point.marker_xpointer==nil
end

local function export_directory_stamp(host,path)
    if not absolute(path) then return end
    local dir=LocalExport.directory(host.settings,'notes')
    local parent,name=path:match('^(.*)/([^/]+)$')
    if not dir or parent~=dir then return end
    local inventory=require('weread.lib.exported_notes_search')
    local format=inventory.format(name)
    if format=='txt' or format=='md' then
        local lfs=require('libs/libkoreader-lfs')
        if inventory.file_stamp(lfs,path) then return inventory.directory_stamp(lfs,dir) end
    end
end

local function saved_receipts(doc_settings)
    local records=doc_settings and doc_settings:readSetting(KEY)
    return type(records)=='table' and records or {}
end

local function valid_receipt(record)
    return type(record)=='table' and record.schema==1 and absolute(record.path)
        and is_stamp(record.stamp) and text(record.directory,144) and valid_origin(record.origin)
        and record.origin.path~=record.path
end

local function attach(host,ui,origin,path,current)
    local receipt={origin=origin,path=path,stamp=current,document=ui.document,session=host._reader_session_gen}
    host._notes_export_return=receipt
    return receipt
end

local function remember(host,reader,origin,path,current)
    local directory=export_directory_stamp(host,path)
    if not directory or not reader.doc_settings then return end
    local receipts={{schema=1,origin=origin,path=path,stamp=current,directory=directory}}
    -- Hash-based DocSettings can be shared by identical text exports. Keep
    -- separate names and accounts, with a bounded history in that sidecar.
    local previous=saved_receipts(reader.doc_settings)
    for index=1,MAX_SIDECAR_RECEIPTS do
        local record=previous[index]
        if valid_receipt(record) and (record.path~=path or record.origin.account~=origin.account) then
            receipts[#receipts+1]=record
            if #receipts==MAX_SIDECAR_RECEIPTS then break end
        end
    end
    reader.doc_settings:saveSetting(KEY,receipts)
end

function M.available(host)
    local ui=host.ui
    if not ui or not ui.document or host._weread_suspended or ui~=require('apps/reader/readerui').instance then return end
    local receipt,path=host._notes_export_return,ui.document.file
    if receipt then
        if ui.document==receipt.document and path==receipt.path and host._reader_session_gen==receipt.session
            and same_scope(host,receipt.origin) then return receipt end
        return
    end
    if LocalExport.kind(host.settings,path)~='notes' then return end
    local records=saved_receipts(ui.doc_settings)
    for index=1,MAX_SIDECAR_RECEIPTS do
        local record=records[index]
        if valid_receipt(record) and path==record.path and same_scope(host,record.origin)
            and LocalExport.kind(host.settings,record.origin.path)~='notes'
            and export_directory_stamp(host,path)==record.directory then
            local current=LocalExport.opened_stamp(ui.document)
            if current and stamp(path)==current and Open.matches_opened_file(path,record.stamp) then
                return attach(host,ui,record.origin,path,current)
            end
        end
    end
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
    return LocalExport.open(host,path,function(reader)
        local target=reader and reader.weread
        local document=reader and reader.document
        local current=LocalExport.opened_stamp(document)
        if not target or not document or document.file~=path or not current or stamp(path)~=current
            or not Open.matches_opened_file(path,expected) or not same_scope(target,source) then return end
        attach(target,reader,source,path,current)
        remember(target,reader,source,path,current)
    end,{dispatch_guard=Open.dispatch_guard(host,path,expected)})
end

local function unavailable(host)
    host:showInfo(_('The original reading position is unavailable or has changed.'))
    return false
end

local function refresh_origin_stamp(host,receipt,opened)
    local origin=receipt.origin
    if opened==origin.stamp or stamp(receipt.path)~=receipt.stamp then return end
    local directory=export_directory_stamp(host,receipt.path)
    if not directory then return end
    local doc_settings=require('docsettings'):open(receipt.path)
    local records=saved_receipts(doc_settings)
    for index=1,MAX_SIDECAR_RECEIPTS do
        local record=records[index]
        if valid_receipt(record) and record.path==receipt.path and record.directory==directory
            and record.origin.path==origin.path and record.origin.stamp==origin.stamp
            and same_scope(host,record.origin) and Open.matches_opened_file(receipt.path,record.stamp)
            and require('util').tableEquals(record.origin.point,origin.point) then
            if stamp(receipt.path)~=receipt.stamp or stamp(origin.path)~=opened then return end
            -- KOReader updates the access time in its history before ReaderReady.
            -- Refresh only the exact receipt that was just used to restore a page.
            local refreshed={}
            for key,value in pairs(record.origin) do refreshed[key]=value end
            refreshed.stamp=opened
            record.origin=refreshed
            doc_settings:saveSetting(KEY,records)
            local saved_dir=doc_settings:flush(nil,true)
            local original_settings=host.ui.doc_settings
            if saved_dir and original_settings and original_settings.hash_sidecar_dir==saved_dir
                and original_settings.sidecar_filename==doc_settings.sidecar_filename then
                original_settings:saveSetting(KEY,records)
            end
            return
        end
    end
end

function M.back(host,receipt)
    if not receipt or receipt~=M.available(host) then return false end
    local origin=receipt.origin
    if stamp(receipt.path)~=receipt.stamp or stamp(origin.path)~=origin.stamp then return unavailable(host) end
    -- The anchor already resolved in the outgoing, fully rendered view.
    -- Verify it again in the actual reopened ReaderUI with the user's layout.
    host._notes_export_return=nil
    local check_origin=Open.dispatch_guard(host,origin.path,origin.stamp)
    return LocalExport.open_resume(host,origin.path,function(reader)
        local target=reader and reader.weread
        local document=reader and reader.document
        local expected=LocalExport.opened_stamp(document)
        if not target or not document or document.file~=origin.path then return end
        if not expected or stamp(origin.path)~=expected or not Open.matches_opened_file(origin.path,origin.stamp)
            or not same_scope(target,origin) or not NativePosition.restore(reader,origin.point) then return unavailable(target) end
        pcall(refresh_origin_stamp,target,receipt,expected)
    end,{dispatch_guard=function()
        if stamp(receipt.path)~=receipt.stamp then return unavailable(host) end
        return check_origin()
    end})
end

return M
