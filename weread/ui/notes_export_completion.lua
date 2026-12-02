local Notes=require('weread.lib.notes_export')
local UI=require('ui/uimanager')
local _=require('weread.lib.plugin_util').tr
local M={}

function M.close(host,owner)
    local dialog=host._notes_export_completion
    if not dialog or owner and dialog.export_owner~=owner then return end
    host._notes_export_completion=nil
    UI:close(dialog)
end

function M.show(host,owner,current,output,bytes,accepted,text)
    M.close(host)
    local path=output.path
    if not Notes.is_export_path(host.settings,path) or not path:match('%.txt$') or not accepted then
        host:showInfo(text)
        return
    end

    local ui,settings=host.ui,host.settings
    local document=ui and ui.document
    local session=host._reader_session_gen
    local auth=settings.get_auth_scope and settings:get_auth_scope()
    local account=host.library_db and host.library_db:accountKey()
    local dialog
    local function clear()
        if host._notes_export_completion==dialog then host._notes_export_completion=nil end
    end
    dialog=require('ui/widget/confirmbox'):new{
        text=text,keep_dialog_open=true,flush_events_on_show=true,
        ok_text=_('Open exported notes'),cancel_text=_('Close'),cancel_callback=clear,
        ok_callback=function()
            if host._notes_export_completion~=dialog then return end
            M.close(host,owner)
            if host.ui~=ui or (ui and ui.document)~=document or host._reader_session_gen~=session
                or host._weread_suspended or host.settings~=settings or not current()
                or (host.library_db and host.library_db:accountKey())~=account then return end
            if auth then
                if not settings:auth_scope_matches(auth) then return end
            elseif settings.get_auth_scope and settings:get_auth_scope() then return end
            local checked,owns,info=pcall(output.accept,output,bytes)
            if not checked or not owns or not info or output.path~=path or not Notes.is_export_path(settings,path)
                or info.modification~=accepted.modification or info.change~=accepted.change then
                host:showInfo(_('The exported notes file is unavailable or has changed.'))
                return
            end
            -- ReaderUI closes the outgoing document synchronously in switchDocument.
            host._notes_export_departing_document=document
            local opened,err=pcall(host.openFile,host,path)
            host._notes_export_departing_document=nil
            if not opened then error(err,0) end
        end,
    }
    local on_close=dialog.onCloseWidget
    dialog.onCloseWidget=function(instance,...)
        clear()
        if on_close then return on_close(instance,...) end
    end
    dialog.export_owner=owner
    host._notes_export_completion=dialog
    UI:show(dialog)
end

return M
