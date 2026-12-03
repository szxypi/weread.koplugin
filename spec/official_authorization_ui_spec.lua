package.path = "./?.lua;" .. package.path

local shown, messages, scheduled, changes, settings_writes
local function widget()
    return { new = function(_self, options) return options end }
end
for _, name in ipairs({ "buttondialog", "confirmbox", "infomessage", "inputdialog", "menu", "qrmessage" }) do
    package.preload["ui/widget/" .. name] = widget
end
local function unexpected()
    error("legacy device authorization must stop before network or storage")
end
package.preload["ui/uimanager"] = function()
    return {
        show = function(_self, dialog) shown = dialog end,
        close = function(_self, dialog) if shown == dialog then shown = nil end end,
        scheduleIn = function() scheduled = scheduled + 1 end,
    }
end
package.preload["device"] = function() return {} end
package.preload["ui/bidi"] = function() return {} end
package.preload["ffi/util"] = function() return { template = function(s) return s end } end
package.preload["weread.lib.plugin_util"] = function()
    return {
        tr = function(s) return s end,
        T = function(s, url) return s:gsub("%%1", url) end,
    }
end
package.preload["weread.lib.logger"] = function() return { scoped = function() return {} end } end
package.preload["weread.lib.native_credentials"] = function() return { new = function() return {} end } end
package.preload["weread.lib.web_renewal"] = function() return { new = unexpected } end

local Common = require("weread.ui.common")
local QRLogin = require("weread.lib.qr_login")
local NativeAuthorization = require("weread.ui.native_authorization")
local WebRenewal = require("weread.ui.web_renewal")
local PrefetchRecovery = require("weread.ui.prefetch_auth_recovery")

shown, messages, scheduled, changes, settings_writes = nil, {}, 0, 0, 0
local credentials = { api_key = "", cookies = { wr_skey = "synthetic-web-only" }, account = { user_vid = "900001" } }
local settings = {
    get = function(_self, name, default) return credentials[name] or default end,
    set_official_api_key = function(_self, key)
        settings_writes = settings_writes + 1
        if key == "wrk-xxxxxxxx-save-failure" then return false end
        credentials.api_key = key
        return true
    end,
    is_cookie_configured = unexpected,
}
local host = setmetatable({
    settings = settings,
    showInfo = function(_self, text) messages[#messages + 1] = text end,
    showInputDialog = function(_self, dialog) shown = dialog end,
    onWeReadAccountChanged = function() changes = changes + 1 end,
    refreshLoginMenu = function() end,
    isNetworkConnected = unexpected,
    isNetworkOnline = unexpected,
    runOnlineTask = unexpected,
}, { __index = Common })
host.qr_login = QRLogin:new(host, {}, settings)
local native = NativeAuthorization:new(host, {}, settings, { worker = { cancel = function() end, start = unexpected } })
host.native_authorization = native

assert(not host:requireLogin(true, false))
assert(messages[#messages]:find("Account protection", 1, true))
assert(not native:start() and not native:renew())
assert(not WebRenewal.manual(host))
local ok, reason = WebRenewal.run(host, {}, unexpected)
assert(not ok and reason == "device_protection" and WebRenewal.service(host) == nil)
assert(not PrefetchRecovery.start(host, {}, {}))
assert(scheduled == 0 and settings_writes == 0)

assert(not host.qr_login:start())
assert(shown.title:find("https://weread.qq.com/r/weread-skills", 1, true))
assert(not native:showMenu())
assert(shown.title:find("Skill API key required", 1, true))
assert(not host:requireLogin(false, true))
shown.buttons[1][1].callback()
local input = shown
assert(input.input == "" and input.text_type == "password")
local candidate = "synthetic-web-only"
input.getInputText = function() return candidate end
input.buttons[1][2].callback()
assert(shown == input and settings_writes == 0 and changes == 0)
candidate = "wrk-xxxxxxxx-save-failure"
input.buttons[1][2].callback()
assert(shown == input and settings_writes == 1 and changes == 0 and credentials.api_key == "")
candidate = " wrk-xxxxxxxx-skill-token "
input.buttons[1][2].callback()
assert(shown == nil and settings_writes == 2 and changes == 1)
assert(host:requireLogin(false, true) and not host:requireLogin(true, true))

host:showOfficialAuthorization()
assert(shown.title:find("key saved", 1, true) and not shown.title:find(credentials.api_key, 1, true))
shown.buttons[1][1].callback()
assert(shown.input == "" and shown.text_type == "password")
shown.buttons[1][1].callback()
host:showOfficialAuthorization()
shown.buttons[2][1].callback()
shown.ok_callback()
assert(credentials.api_key == "" and changes == 2 and scheduled == 0)
assert(credentials.cookies.wr_skey == "synthetic-web-only" and credentials.account.user_vid == "900001")
for _, message in ipairs(messages) do
    assert(not message:find("wrk%-synthetic") and not message:find("wrk%-failed") and not message:find("synthetic%-web"))
end

print("official_authorization_ui_spec: legacy entry isolation, masked key setup, validation and local removal passed")
