package.path = "./?.lua;" .. package.path

local messages, scheduled = {}, 0
local function widget()
    return { new = function(_self, options) return options end }
end
for _, name in ipairs({ "buttondialog", "confirmbox", "infomessage", "inputdialog", "menu", "qrmessage" }) do
    package.preload["ui/widget/" .. name] = widget
end
local function unexpected()
    error("account protection must stop before credential access, editing or network")
end
package.preload["ui/uimanager"] = function()
    return {
        show = unexpected,
        close = unexpected,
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

local settings = {
    api_key = "wrk-xxxxxxxx-legacy-fixture",
    get = unexpected,
    set = unexpected,
    flush = unexpected,
    is_cookie_configured = unexpected,
    is_api_configured = unexpected,
}
local host = setmetatable({
    settings = settings,
    showInfo = function(_self, text) messages[#messages + 1] = text end,
    showInputDialog = unexpected,
    onWeReadAccountChanged = unexpected,
    refreshLoginMenu = unexpected,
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

assert(not host.qr_login:start())
assert(not native:showMenu())
assert(not native:chooseSource())
assert(not host:requireLogin(false, true))
assert(not host:requireLogin(true, true))
assert(host:requireLogin(false, false))

assert(host:showOfficialAuthorization())
host:showAccountStatus()
assert(#messages >= 9 and scheduled == 0)
for _, message in ipairs(messages) do
    assert(message:find("Account protection", 1, true))
    assert(not message:find(settings.api_key, 1, true))
end

print("official_authorization_ui_spec: online entry points blocked before reading saved credentials or opening a login")
