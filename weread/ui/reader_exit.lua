-- Close through KOReader so its normal document and position saves run.
local M={}

local function same_device_session(host, snapshot, scope)
    if not host or host._weread_suspended or not host.library_db
        or host.library_db:accountKey() ~= snapshot.account or host.settings:get('auth_epoch', 0) ~= snapshot.epoch then
        return false
    end
    if scope then return host.settings:auth_scope_matches(scope) end
    return not host.settings:get_auth_scope() and not host.settings:get_auth_scope(true)
end

function M.close(host,reader,scope,device_home)
    local document=reader and reader.document
    if host.ui~=reader or not document or host._weread_suspended then return false end
    local account=scope and host.library_db and host.library_db:accountKey()
    if scope and (not account or not host.settings:auth_scope_matches(scope)) then return false end
    local ui
    if device_home then
        ui = require('ui/uimanager')
        if device_home.document ~= document or host._device_epub_document ~= document
            or ui:getTopmostVisibleWidget() ~= reader or not same_device_session(host, device_home, scope) then return false end
    elseif not scope then
        local path=document.file
        reader:onClose()
        if path and reader.showFileManager then reader:showFileManager(path) end
        return true
    end

    local FileManager=require('apps/filemanager/filemanager')
    reader:onClose(false)
    if device_home then
        local top = ui:getTopmostVisibleWidget()
        if top and top ~= FileManager.instance then return true end
    end
    if not FileManager.instance then FileManager:showFiles() end
    local next_host=FileManager.instance and FileManager.instance.weread
    if device_home then
        if ui:getTopmostVisibleWidget() == FileManager.instance and same_device_session(next_host, device_home, scope) then
            next_host:launch()
        end
    elseif next_host and next_host.library_db and next_host.library_db:accountKey()==account
        and next_host.settings:auth_scope_matches(scope) then next_host:launch() end
    return true
end

return M
