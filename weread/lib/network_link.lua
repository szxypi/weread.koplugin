-- WeRead task admission uses a link check only in the isolated test mode.
-- Protected instances can still read local data while Wi-Fi is connected.
local OfficialProfile = require("weread.lib.official_gateway_profile")
local M = {}
function M.protected(host)
    return OfficialProfile.enabled(host.settings)
end

function M.available(host)
    if M.protected(host) then return false end
    if type(host.isNetworkLinkAvailable)=='function' then return host:isNetworkLinkAvailable() end
    if type(host.isNetworkConnected)=='function' then return host:isNetworkConnected() end
    if type(host.isNetworkOnline)=='function' then return host:isNetworkOnline() end
    return true
end
return M
