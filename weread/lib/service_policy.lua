local MockEnvironment = require("weread.lib.mock_environment")
local WeRead = require("weread.lib.protocol")

local M = {
    GATEWAY_URL = "https://i.weread.qq.com/api/agent/gateway",
    BLOCKED = "weread/official_access_only",
}

-- Tencent's published WeRead Skills read operations used by the plugin.
-- https://github.com/Tencent/WeChatReading/tree/main/skills
local operations = {
    ["/shelf/sync"] = {},
    ["/store/search"] = { keyword = "string", scope = "number", context = "string", count = "number", maxIdx = "number" },
    ["/book/recommend"] = { context = "string", count = "number", maxIdx = "number" },
    ["/book/similar"] = { bookId = "string", context = "string", count = "number", maxIdx = "number", sessionId = "string" },
    ["/book/info"] = { bookId = "string" },
    ["/book/chapterinfo"] = { bookId = "string" },
    ["/book/getprogress"] = { bookId = "string" },
    ["/book/underlines"] = { bookId = "string", chapterUid = "number", synckey = "number" },
    ["/book/readreviews"] = { bookId = "string", chapterUid = "number", reviews = "ranges" },
    ["/review/list"] = { bookId = "string", reviewListType = "number", count = "number", maxIdx = "number", synckey = "number" },
    ["/readdata/detail"] = { mode = "string", baseTime = "number" },
}

local required = {
    ["/store/search"] = { "keyword", "context", "scope" },
    ["/book/recommend"] = { "context" },
    ["/book/similar"] = { "bookId", "context", "count", "maxIdx" },
    ["/book/info"] = { "bookId" },
    ["/book/chapterinfo"] = { "bookId" },
    ["/book/getprogress"] = { "bookId" },
    ["/book/underlines"] = { "bookId", "chapterUid" },
    ["/book/readreviews"] = { "bookId", "chapterUid", "reviews" },
    ["/review/list"] = { "bookId" },
}

function M.allows_legacy(settings)
    return type(settings) == "table" and MockEnvironment.is_endpoint(settings.mock_endpoint)
end

function M.valid_api_key(key)
    return type(key) == "string" and #key <= 4096 and key:match("^wrk%-.+$") ~= nil
        and not key:find("[%c%s]")
end

local function valid_scalar(value, expected_type, key)
    if type(value) ~= expected_type then return false end
    if expected_type == "number" then
        return value >= 0 and value <= 9007199254740991 and value % 1 == 0
    end
    return #value <= 4096 and not value:find("%c") and not value:find(key, 1, true)
end

local range_fields = { range = "string", count = "number", maxIdx = "number", synckey = "number" }
local function valid_ranges(ranges, key)
    if type(ranges) ~= "table" or #ranges < 1 or #ranges > 100 then return false end
    for index, range in pairs(ranges) do
        if type(index) ~= "number" or index < 1 or index > #ranges or index % 1 ~= 0
            or type(range) ~= "table" or type(range.range) ~= "string" then
            return false
        end
        for field, value in pairs(range) do
            if not valid_scalar(value, range_fields[field], key) then return false end
        end
    end
    return true
end

function M.allowed_operation(payload, key)
    if type(payload) ~= "table" or type(payload.api_name) ~= "string"
        or payload.skill_version ~= WeRead.SKILL_VERSION then return nil end
    local fields = operations[payload.api_name]
    if not fields then return nil end
    for _, name in ipairs(required[payload.api_name] or {}) do
        if payload[name] == nil or payload[name] == "" then return nil end
    end
    for name, value in pairs(payload) do
        if name ~= "api_name" and name ~= "skill_version" then
            local expected_type = fields[name]
            if expected_type == "ranges" then
                if not valid_ranges(value, key) then return nil end
            elseif not valid_scalar(value, expected_type, key) then
                return nil
            end
        end
    end
    return payload.api_name
end

return M
