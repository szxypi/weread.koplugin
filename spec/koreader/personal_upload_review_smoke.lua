-- Verify a persisted upload receipt in a separate native KOReader process.
require('setupkoenv')
local home=assert(os.getenv('KO_HOME'))
G_defaults=require('luadefaults'):open()
G_reader_settings=require('luasettings'):open(home..'/settings.reader.lua')
G_reader_settings:saveSetting('extra_plugin_paths',{home..'/plugins'});G_reader_settings:saveSetting('language','zh_CN')
require('gettext').changeLang('zh_CN')
package.path=home..'/plugins/weread.koplugin/?.lua;'..package.path
local Device=require('device');require('document/canvascontext'):init(Device)
local Loader=require('pluginloader');Loader.enabled_plugins,Loader.disabled_plugins,Loader.loaded_plugins={},{},{}
for _,entry in ipairs(Loader:_discover()) do if entry.name=='weread' then Loader:_load{entry} end end
assert(#Loader.enabled_plugins==1)
local UI=require('ui/uimanager');UI:setRunForeverMode();UI:setInputTimeout(0)
local FM=require('apps/filemanager/filemanager');FM:showFiles(home)
local plugin=assert(FM.instance.weread)
assert(plugin.settings.mock_endpoint and plugin.settings.mock_endpoint:match('^http://127%.0%.0%.1:%d+$'))
local tr=require('weread.lib.i18n').tr
local Module=require('weread.ui.personal_upload')
local journal=require('weread.lib.personal_upload_journal'):new(plugin.settings,plugin.client)
local scope=assert(plugin.settings:get_auth_scope())
local book_id='CB_uploadBig'
local path=home..'/SyntheticBig.txt'
local socket=require('socket')
local function pump(test)
    local deadline=socket.gettime()+30
    repeat
        UI:shiftScheduledTasksBy(-1e9);UI:setInputTimeout(0);UI:handleInput()
        if test() then return end
        assert(socket.gettime()<deadline,'upload verification timed out');socket.sleep(.01)
    until false
end

if os.getenv('WEREAD_PERSONAL_UPLOAD_REVIEW_REOPEN')=='1' then
    local record=assert(journal:read(scope))
    assert(record.phase=='pending' and record.receipt and record.receipt.book_id==book_id,'fresh process lost proof of accepted upload')
    assert(not io.open(path,'rb'),'the verification fixture still has its original upload path')
    assert(Module.open(plugin));local pending=assert(plugin._personal_upload_ui.dialog)
    local verify=assert(pending.buttons[1][1])
    assert(verify.text==tr('Verify upload in cloud bookshelf'))
    local original_link=plugin.isNetworkLinkAvailable
    plugin.isNetworkLinkAvailable=function() return false end
    verify.callback()
    assert(plugin._personal_upload_ui.dialog==pending and journal:owns(scope,record),'offline tap changed the receipt or menu')
    plugin.isNetworkLinkAvailable=original_link
    local notice=UI:getTopmostVisibleWidget();if notice and notice~=pending and notice.text then UI:close(notice) end
    verify.callback();pump(function() return not plugin._personal_upload_ui end)
    assert(journal:read(scope).phase=='idle','read-only verification did not clear the exact receipt')
    local cached=assert(plugin.library_db:getShelfStatus(book_id))
    assert(cached.present==true,'verified upload missing from cached shelf')
    assert(not require('weread.lib.personal_original').resolve(plugin,book_id),'verification guessed a local file association')
    print('PASS: fresh process verified exactly one accepted upload without resending')
    return
end

local prior=plugin.library_db:getShelfStatus(book_id)
assert(journal:read(scope).phase=='idle' and (not prior or prior.present~=true))
local file=assert(io.open(path,'wb'))
local chunk=string.rep('L',65536)
for _=1,144 do assert(file:write(chunk)) end
assert(file:write('L'));assert(file:close())
local Members=require('weread.lib.shelf_membership_write')
local fetch=Members.fetch
function Members.fetch(...)
    if journal:read(scope).receipt then error('native_auth/shelf/http_503',0) end
    return fetch(...)
end
assert(Module.open(plugin));local chooser=assert(plugin._personal_upload_ui.chooser)
chooser:onMenuHold({path=path});assert(chooser.button_dialog).buttons[1][2].callback()
pump(function() return plugin._personal_upload_ui and plugin._personal_upload_ui.dialog~=nil end)
plugin._personal_upload_ui.dialog.ok_callback()
pump(function() return not plugin._personal_upload_ui end)
Members.fetch=fetch
local record=assert(journal:read(scope))
assert(record.phase=='pending' and record.receipt and record.receipt.book_id==book_id,
    'temporarily unavailable shelf lost the accepted notification')
assert(os.rename(path,path..'.moved'))
print('PASS: accepted upload retained scoped verification across process shutdown')
