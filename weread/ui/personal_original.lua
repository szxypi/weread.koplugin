-- Explicitly associate a local original with a chosen book.
local Model=require('weread.lib.personal_upload')
local Original=require('weread.lib.personal_original')
local CachedOpen=require('weread.ui.cached_chapter_open')
local Popup=require('weread.ui.shelf_popup')
local UI=require('ui/uimanager')
local Confirm=require('ui/widget/confirmbox')
local _=require('weread.lib.plugin_util').tr
local T=require('ffi/util').template
local M={}
local function current(host,ctx)
    return host._personal_original_attach==ctx and host._book_detail_view==ctx.view
        and not host._weread_suspended and host.library_db==ctx.library and ctx.library:accountKey()==ctx.account
        and host._reader_session_gen==ctx.session and (host.discovery_epoch or 0)==ctx.epoch
        and (host.ui and host.ui.document)==ctx.document
        and (host.ui and host.ui.document and host.ui.document.file)==ctx.file
end
function M.cancel(host)
    local ctx=host._personal_original_attach;host._personal_original_attach=nil
    if not ctx then return end
    CachedOpen.cancel(host,ctx)
    if ctx.dialog then UI:close(ctx.dialog);ctx.dialog=nil end
    if ctx.chooser then UI:close(ctx.chooser);ctx.chooser=nil end
end
function M.forget(host,book,view,expected)
    M.cancel(host)
    local id=book and (book.book_id or book.bookId)
    local account=host.library_db and host.library_db:accountKey()
    if type(id)~='string' or not account or type(expected)~='table' or host._book_detail_view~=view then return false end
    local ctx={account=account,library=host.library_db,session=host._reader_session_gen,epoch=host.discovery_epoch or 0,
        document=host.ui and host.ui.document,file=host.ui and host.ui.document and host.ui.document.file,view=view}
    host._personal_original_attach=ctx
    local dialog
    dialog=Confirm:new{text=_('Remove this book’s local file association? The original file and cloud book are kept.'),
        ok_text=_('Remove association'),cancel_callback=function() if current(host,ctx) then M.cancel(host) end end,
        ok_callback=function()
            if not current(host,ctx) or ctx.dialog~=dialog then return end
            local ok,removed=pcall(Original.forget,host,id,expected)
            M.cancel(host)
            if ok and removed then
                UI:close(view);if host._book_detail_view==view then host._book_detail_view=nil end
                host:showBookMenu(book);host:showInfo(_('Local file association removed. The original file is kept.'))
            else host:showInfo(_('The local file association changed or could not be removed.')) end
        end}
    ctx.dialog=dialog;UI:show(dialog);return true
end
local function check_and_link(host,ctx,book,id,input)
    local view=ctx.view
    local previous=Original.snapshot(host,id) or false
    local dialog=ctx.dialog;ctx.dialog=nil;UI:close(dialog)
    local function linking() return current(host,ctx) end
    CachedOpen.start(host,ctx,linking,function()
        return {sha256=Model.fingerprint(input,linking)}
    end,function(proof)
        local saved,linked=false,false
        if type(proof)=='table' and type(proof.sha256)=='string' then
            saved,linked=pcall(Original.remember,host,id,input,proof.sha256,previous)
        end
        M.cancel(host)
        if saved and linked then
            UI:close(view);if host._book_detail_view==view then host._book_detail_view=nil end
            host:showBookMenu(book);host:showInfo(_('Local original linked. Its reading position will not sync to WeRead.'))
        else host:showInfo(_('Could not link this local file.')) end
    end,{max_bytes=65536,timeout=1800,message=_('Checking linked local original…'),
        on_cancel=function() if host._personal_original_attach==ctx then M.cancel(host) end end})
end
function M.start(host,book,view)
    M.cancel(host)
    local id=book and (book.book_id or book.bookId)
    local account=host.library_db and host.library_db:accountKey()
    if type(id)~='string' or not id:match('^CB_[A-Za-z0-9]+$') or not account
        or host._book_detail_view~=view then return false end
    local ctx={account=account,library=host.library_db,session=host._reader_session_gen,epoch=host.discovery_epoch or 0,
        document=host.ui and host.ui.document,file=host.ui and host.ui.document and host.ui.document.file,view=view};host._personal_original_attach=ctx
    local root=host.ui and host.ui.file_chooser and host.ui.file_chooser.path
        or G_reader_settings and G_reader_settings:readSetting('home_dir') or '/'
    local chooser
    chooser=require('ui/widget/pathchooser'):new{path=root,select_directory=false,select_file=true,
        file_filter=Model.accepts_name,
        title=_('Choose a local original'),onConfirm=function(path)
            if not current(host,ctx) or ctx.chooser~=chooser then return end
            ctx.chooser=nil
            UI:nextTick(function()
                if not current(host,ctx) then return end
                local ok,input=pcall(Model.capture_original,path)
                if not ok or not input then
                    M.cancel(host);host:showInfo(_('Could not use this local file.'));return
                end
                local dialog
                dialog=Confirm:new{text=T(_('Use “%1” as the local original for this book?\n\nThe plugin cannot verify that its contents match. Local reading does not sync to WeRead.'),input.name),
                    ok_text=_('Use local original'),cancel_callback=function() if current(host,ctx) then M.cancel(host) end end,
                    ok_callback=function()
                        if not current(host,ctx) or ctx.dialog~=dialog then return end
                        check_and_link(host,ctx,book,id,input)
                    end}
                ctx.dialog=dialog;UI:show(dialog)
            end)
        end}
    local close=chooser.onCloseWidget
    chooser.onCloseWidget=function(instance,...)
        if current(host,ctx) and ctx.chooser==instance then ctx.chooser=nil;M.cancel(host) end
        if close then return close(instance,...) end
    end
    ctx.chooser=chooser;UI:show(chooser);return true
end

local function verify_read(host,id,owner,origin_current,record,on_empty,ready)
    if not owner or owner._shelf_popup or not record then return false end
    local detail=host._book_detail_view==owner
    local scope=require('weread.ui.page_scope').capture(host,owner,detail and '_book_detail_view')
    local function can_open()
        return not host._weread_suspended and (not detail or not owner._detail_closed)
            and scope() and (not origin_current or origin_current())
    end
    if not can_open() then return false end
    CachedOpen.start(host,owner,can_open,function()
        local path=Original.resolve(host,id,record)
        if path then return {path=path,stamp=CachedOpen.stamp(path)} end
    end,function(proof)
        if owner._shelf_popup then return end
        if type(proof)~='table' or not proof.stamp or CachedOpen.stamp(proof.path)~=proof.stamp
            or not Original.matches_record(host,id,record) then
            if on_empty then return on_empty() end
            return
        end
        return ready(proof,can_open)
    end,{max_bytes=65536,shelf_owner=not detail and owner or nil,
        message=_('Checking linked local original…')})
    return true
end

function M.offer_read(host,id,owner,origin_current,record,on_empty)
    return verify_read(host,id,owner,origin_current,record,on_empty,function(proof,can_open)
        local dialog
        dialog=Confirm:new{keep_dialog_open=true,flush_events_on_show=true,
            text=T(_('Read the linked original file on this device?\n\n%1\n\nIts reading position is saved locally.'),
                proof.path:match('[^/]+$')),
            ok_text=_('Read original file'),cancel_text=_('Cancel'),
            ok_callback=function()
                if not can_open() or not Popup.current(owner,dialog) then return end
                Popup.close(owner)
                if Original.resolve(host,id,record)~=proof.path or CachedOpen.stamp(proof.path)~=proof.stamp then
                    host:showInfo(_('The local original file is unavailable or has changed.'));return
                end
                return Original.open(host,proof.path,id)
            end}
        Popup.show(owner,dialog)
    end)
end

function M.resume(host,id,owner,origin_current,record)
    return verify_read(host,id,owner,origin_current,record,function()
        host:showInfo(_('The local original file is unavailable or has changed.'))
    end,function(proof)
        return Original.open(host,proof.path,id)
    end)
end
return M
