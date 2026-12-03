local MockEnvironment = require("weread.lib.mock_environment")

local M = {
    GATEWAY_URL = "https://i.weread.qq.com/api/agent/gateway",
    BLOCKED = "weread/live_access_paused",
}

function M.allows_legacy(settings)
    return type(settings) == "table" and MockEnvironment.is_endpoint(settings.mock_endpoint)
end

-- Recognize the namespace of an existing, locally saved Skills cache.
function M.valid_api_key(key)
    return type(key) == "string" and #key <= 4096 and key:match("^wrk%-[%w_%-]+$") ~= nil
end

return M
