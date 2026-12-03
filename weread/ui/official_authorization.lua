local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local InputDialog = require("ui/widget/inputdialog")
local ServicePolicy = require("weread.lib.service_policy")
local UIManager = require("ui/uimanager")
local PluginUtil = require("weread.lib.plugin_util")
local _, T = PluginUtil.tr, PluginUtil.T

local M = {}
local AUTHORIZATION_URL = "https://weread.qq.com/r/weread-skills"

local function change_key(host, expected, key)
    if ServicePolicy.allows_legacy(host.settings) or host.settings:get("api_key", "") ~= expected then
        host:showInfo(_("Authorization changed. Reopen WeRead authorization to continue."))
        return false
    end
    if key == expected then return true end
    if not host.settings:set_official_api_key(key) then
        host:showInfo(_("Could not save WeRead authorization on this device."))
        return false
    end
    if host.onWeReadAccountChanged then host:onWeReadAccountChanged() end
    host:refreshLoginMenu()
    return true
end

local function input_key(host, expected)
    local dialog
    dialog = InputDialog:new{
        title = _("WeRead Skill API key"),
        input = "",
        text_type = "password",
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Save"), callback = function()
                local key = dialog:getInputText():match("^%s*(.-)%s*$")
                if not ServicePolicy.valid_api_key(key) then
                    host:showInfo(_("Enter the API key from the official WeRead Skill page."))
                    return
                end
                if change_key(host, expected, key) then
                    UIManager:close(dialog)
                    host:showInfo(_("WeRead Skill API key saved."))
                end
            end },
        }},
    }
    host:showInputDialog(dialog)
end

function M.show(host)
    local expected = host.settings:get("api_key", "")
    local configured = ServicePolicy.valid_api_key(expected)
    local status = configured and _("WeRead Skill API key saved.") or _("WeRead Skill API key required.")
    local guide = T(_("Open the official page on your phone or computer to get a WeRead Skill API key.\n%1"), AUTHORIZATION_URL)
    local dialog
    dialog = ButtonDialog:new{
        title = status .. "\n\n" .. guide,
        buttons = {
            {{ text = configured and _("Replace API key") or _("Enter API key"), callback = function()
                UIManager:close(dialog)
                input_key(host, expected)
            end }},
            {{ text = _("Remove API key from this device"), enabled = expected ~= "", callback = function()
                UIManager:close(dialog)
                UIManager:show(ConfirmBox:new{
                    text = _("Remove the WeRead Skill API key from KOReader? Downloaded books and local notes will remain."),
                    ok_text = _("Remove"),
                    ok_callback = function()
                        if change_key(host, expected, "") then host:showInfo(_("API key removed from this device.")) end
                    end,
                })
            end }},
            {{ text = _("Close"), callback = function() UIManager:close(dialog) end }},
        },
    }
    UIManager:show(dialog)
end

return M
