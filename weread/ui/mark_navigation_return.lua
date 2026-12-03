-- A successful cross-file jump can return to the reader that launched it.
local LocalExport=require('weread.lib.local_export')
local Open=require('weread.ui.cached_chapter_open')
local NativePosition=require('weread.lib.chapter_link_position')
local Store=require('weread.lib.mark_navigation_return_store')
local Context=require('weread.lib.source_context')
local _=require('weread.lib.plugin_util').tr
local M={}
local MAX_ARCHIVE_BYTES=512*1024*1024
local slots={
    note={receipt='_mark_navigation_return',loaded='_mark_navigation_return_loaded'},
    search={receipt='_search_navigation_return',loaded='_search_navigation_return_loaded'},
}

local function file_info(path)
    return require('libs/libkoreader-lfs').symlinkattributes(path)
end

local function stamp(path)
    return Open.stamp_info(file_info(path))
end

local function same_copy(current,expected)
    -- Opening in KOReader can touch access time and thereby advance ctime.
    return current and expected and current:match('^(.+):')==expected:match('^(.+):')
end

local function same_scope(host,origin)
    if host.settings.data_dir~=origin.data_dir or not host.library_db
        or host.library_db:accountKey()~=origin.account then return false end
    if origin.scope then return host.settings:auth_scope_matches(origin.scope) end
    return origin.kind=='search' and origin.account==nil and not host.settings:get_auth_scope()
        and not host.settings:get_auth_scope(true) and host.settings:get('auth_epoch',0)==origin.auth_epoch
end

local function active_document(host)
    local ui=host.ui
    local Reader=package.loaded['apps/reader/readerui']
    if Reader and not host._weread_suspended and ui and ui.rolling and ui==Reader.instance then
        return ui.document
    end
end

function M.capture(host,account,scope,kind)
    local doc=active_document(host)
    local original=doc and LocalExport.opened_stamp(doc)
    if not original or stamp(doc.file)~=original then return end
    local origin={path=doc.file,stamp=original,data_dir=host.settings.data_dir,account=account,scope=scope,
        kind=kind or 'note',auth_epoch=not scope and host.settings:get('auth_epoch',0) or nil}
    if not same_scope(host,origin) then return end
    local point=NativePosition.capture(host.ui)
    if type(point.xpointer)=='string' and #point.xpointer>0 and #point.xpointer<=8192
        and doc:isXPointerInDocument(point.xpointer) then
        origin.point=point
        -- Capture happens in the verified cross-file dispatch. Invalidate the
        -- previous handoff in this slot even if the incoming jump is cancelled.
        if scope and account then origin.reservation=Store.reserve(host.library_db,origin.kind) end
        return origin
    end
end

local function fingerprint(path,expected,expected_digest)
    local info=file_info(path)
    local before=Open.stamp_info(info)
    if not before or info.size<1 or info.size>MAX_ARCHIVE_BYTES then return end
    if expected_digest then
        if not same_copy(before,expected) then return end
    elseif before~=expected then return end
    local digest=require('weread.lib.personal_upload').fingerprint({path=path,size=info.size,identity=info},
        function() return true end)
    if digest and (not expected_digest or digest==expected_digest) and stamp(path)==before then
        return {path=path,stamp=before,sha256=digest}
    end
end

local function verify(receipt)
    local origin=receipt.origin
    local saved=receipt.saved
    local departure=fingerprint(origin.path,origin.stamp,saved and saved.origin.sha256)
    if not departure then return end
    local arrival=fingerprint(receipt.path,receipt.stamp,saved and saved.arrival.sha256)
    if arrival and stamp(origin.path)==departure.stamp then return {origin=departure,arrival=arrival} end
end

local function persist(host,receipt)
    local db=host.library_db
    local reservation=receipt.origin.reservation
    if not reservation then return end
    local ok,worker=pcall(function()
        return require('weread.lib.memory_worker'):new{scheduler=require('ui/uimanager'),codec=host.client,fast_start=true}
    end)
    if not ok then return end
    pcall(worker.start,worker,function() return verify(receipt) end,function(files)
        if type(files)~='table' or not files.origin or not files.arrival or host[receipt.slot.receipt]~=receipt
            or host.library_db~=db or not same_scope(host,receipt.origin)
            or stamp(receipt.origin.path)~=files.origin.stamp or stamp(receipt.path)~=files.arrival.stamp then return end
        receipt.saved=Store.save(db,reservation,receipt.origin,files)
    end)
end

function M.attach(host,origin,verified_stamp)
    local doc=active_document(host)
    local opened=doc and LocalExport.opened_stamp(doc)
    if not opened or doc.file==origin.path or not same_scope(host,origin) or stamp(doc.file)~=opened
        or not Open.matches_opened_file(doc.file,verified_stamp) then return end
    local slot=slots[origin.kind]
    local receipt={origin=origin,document=doc,session=host._reader_session_gen,path=doc.file,stamp=opened,slot=slot}
    host[slot.receipt]=receipt
    persist(host,receipt)
end

local function is_live(host,receipt)
    return receipt and host[receipt.slot.receipt]==receipt and active_document(host)==receipt.document
        and receipt.document.file==receipt.path and host._reader_session_gen==receipt.session
        and same_scope(host,receipt.origin)
end

function M.available(host,kind)
    kind=kind or 'note'
    local slot=slots[kind]
    local receipt=host[slot.receipt]
    if is_live(host,receipt) then return receipt end
    local doc=active_document(host)
    local opened=doc and LocalExport.opened_stamp(doc)
    if not opened or type(doc.file)~='string' or not doc.file:lower():match('%.epub$')
        or host[slot.loaded]==doc then return end
    host[slot.loaded]=doc
    local scope=host.settings:get_auth_scope()
    local account=host.library_db:accountKey()
    if not account or not scope or not host.settings:auth_scope_matches(scope) then return end
    local saved,origin=Store.load(host.library_db,kind,account,scope,host.settings.data_dir)
    if not saved or doc.file~=saved.arrival.path or stamp(doc.file)~=opened or not same_copy(opened,saved.arrival.stamp)
        or not same_copy(stamp(origin.path),origin.stamp) then return end
    receipt={origin=origin,document=doc,session=host._reader_session_gen,path=doc.file,stamp=opened,
        saved=saved,reopened=true,slot=slot}
    host[slot.receipt]=receipt
    return receipt
end

local function unavailable(host)
    host:showInfo(_('The original reading position is unavailable or has changed.'))
    return false
end

local function location(host,doc)
    return Context.location(doc,host.ui.view and host.ui.view.view_mode)
end

local function land(host,receipt,origin_stamp,current)
    local origin=receipt.origin
    return LocalExport.open_resume(host,origin.path,function(reader)
        local active=reader and reader.weread
        local doc=reader and reader.document
        -- KOReader publishes ReaderUI.instance after calling after_open_callback.
        if not active or active.ui~=reader or active._weread_suspended or not reader.rolling
            or not doc or doc.file~=origin.path or not same_scope(active,origin) then return end
        -- History updates access time as KOReader opens the verified inode.
        local current_stamp=stamp(origin.path)
        if current_stamp~=LocalExport.opened_stamp(doc)
            or not same_copy(current_stamp,origin_stamp)
            or not NativePosition.restore(reader,origin.point) then return unavailable(active) end
        if receipt.saved then Store.consume(active.library_db,origin.kind,receipt.saved) end
    end,{dispatch_guard=function(closed)
        if not current(closed) then return false end
        if stamp(receipt.path)~=receipt.stamp or stamp(origin.path)~=origin_stamp
            or receipt.reopened and not Store.owns(host.library_db,origin.kind,receipt.saved) then return unavailable(host) end
        if closed then host[receipt.slot.receipt]=nil end
        return true
    end})
end

function M.back(host,receipt)
    if not is_live(host,receipt) then return false end
    local settings,library=host.settings,host.library_db
    local epoch=host.discovery_epoch or 0
    local before=location(host,receipt.document)
    local function current(closed)
        return is_live(host,receipt) and host.settings==settings and host.library_db==library
            and (host.discovery_epoch or 0)==epoch+(closed and 1 or 0)
            and Context.same_location(before,location(host,receipt.document))
    end
    if not receipt.reopened then return land(host,receipt,receipt.origin.stamp,current) end
    if stamp(receipt.path)~=receipt.stamp or not Store.owns(library,receipt.origin.kind,receipt.saved) then return unavailable(host) end
    return Open.start(host,receipt,current,function() return verify(receipt) end,function(files)
        if type(files)~='table' or not files.origin or not files.arrival
            or files.arrival.stamp~=receipt.stamp then return unavailable(host) end
        return land(host,receipt,files.origin.stamp,current)
    end,{max_bytes=65536})
end

return M
