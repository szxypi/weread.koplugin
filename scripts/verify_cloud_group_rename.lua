-- Offline maintenance probe. Supply two raw shelf pairs as JSON on stdin.
-- The report is safe to print; input, names, IDs and revisions stay private.
local Preview = require("weread.lib.cloud_group_rename_preview")
local Json = require("dkjson")
local ARRAY_MT = { __jsontype = "array" }
local OBJECT_MT = { __jsontype = "object" }
local MAX_INPUT = 17 * 1024 * 1024

local function demo()
    local scope = { vid = "2048", epoch = 3 }
    local function read(native)
        return {
            scope = scope, revision = string.rep(native and "a" or "b", 64),
            shelf = {
                books = { { bookId = "CB_088527" } },
                archive = {
                    { archiveId = 105, name = "待整理", bookIds = { "CB_088527" },
                        albumIds = native and {} or nil },
                },
            },
        }
    end
    return {
        scope = scope,
        target = { archive_id = 105, old_name = "待整理", new_name = "架构笔记" },
        first = { native = read(true), web = read(false) },
        second = { native = read(true), web = read(false) },
    }
end

local function wire_pair(value)
    if getmetatable(value) ~= OBJECT_MT then return false end
    for _, name in ipairs({ "native", "web" }) do
        local read = value[name]
        if getmetatable(read) ~= OBJECT_MT or getmetatable(read.shelf) ~= OBJECT_MT
            or getmetatable(read.shelf.books) ~= ARRAY_MT then return false end
    end
    return true
end

local function load_input()
    if #arg == 1 and arg[1] == "--demo" then return demo() end
    if #arg ~= 0 then return nil end
    local raw = io.read(MAX_INPUT + 1)
    if not raw or #raw > MAX_INPUT then return nil end
    local input, next_pos, err = Json.decode(raw, 1, Json.null, OBJECT_MT, ARRAY_MT)
    if err or getmetatable(input) ~= OBJECT_MT or raw:find("%S", next_pos)
        or not wire_pair(input.first) or not wire_pair(input.second) then return nil end
    return input
end

local function report()
    local input = load_input()
    if not input then return { result = "INVALID_INPUT" }, 2 end
    local result, reason = Preview.verify(input.first, input.second, input.scope, input.target)
    if not result then return { result = "REJECTED", reason = reason }, 1 end
    result.result = "PREVIEW_VERIFIED"
    return result, 0
end

local ok, output, status = pcall(report)
if not ok then output, status = { result = "INVALID_INPUT" }, 2 end
output.requests = 0
io.write(Json.encode(output), "\n")
os.exit(status)
