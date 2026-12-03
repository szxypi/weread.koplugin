-- The most recent explicit device open belongs to KOReader's local profile.
-- Each environment has its own key. No WeRead account or book index is involved.
local M = {}
local verified

local function key(host)
    return host.settings.mock_endpoint and "weread_mock_device_epub_recent" or "weread_device_epub_recent"
end

local function saved(host)
    if host and host.settings and G_reader_settings and G_reader_settings.readSetting then
        local value = G_reader_settings:readSetting(key(host))
        if type(value) == "table" and type(value.path) == "string" and value.path:sub(1, 1) == "/"
            and not value.path:find("%z") and value.path:lower():match("%.epub$")
            and type(value.title) == "string" and value.title ~= "" and type(value.stamp) == "string"
            and type(value.checksum) == "string" then
            return value
        end
    end
end

local function same(first, second)
    return first and type(second) == "table" and first.path == second.path and first.stamp == second.stamp
        and first.title == second.title and first.checksum == second.checksum
end

local function current_stamp(row, recheck)
    if not row or require("ffi/util").realpath(row.path) ~= row.path then return end
    local open = require("weread.ui.cached_chapter_open")
    local stamp = open.stamp(row.path)
    if not open.same_opened_file(stamp, row.stamp) then return end
    if not recheck then
        if row.stamp == stamp then return stamp end
        if verified and verified.path == row.path and verified.stamp == stamp then
            if verified.checksum == row.checksum then return stamp end
            return
        end
    end
    -- Native history touches ctime. Resolve that case with KOReader's bounded
    -- content sample, then reuse it while drawing the same unchanged file.
    local checksum = require("util").partialMD5(row.path)
    if checksum and open.stamp(row.path) == stamp then
        verified = { path = row.path, stamp = stamp, checksum = checksum }
        if checksum == row.checksum then return stamp end
    end
end

function M.recent(host, recheck)
    local row = saved(host)
    local stamp = current_stamp(row, recheck)
    if stamp then
        -- Give each view a snapshot; callers must never mutate the persisted table.
        return { path = row.path, title = row.title, stamp = row.stamp, checksum = row.checksum }, stamp
    end
end

function M.matches(host, expected)
    return same(saved(host), expected) == true
end

function M.forget(host, expected)
    if not M.matches(host, expected) then return false end
    G_reader_settings:delSetting(key(host))
    G_reader_settings:flush()
    return true
end

local function label(text)
    if type(text) ~= "string" or #text > 1024 then return end
    text = text:gsub("[%z%c]", " "):match("^%s*(.-)%s*$")
    if require("weread.lib.utf8_text").valid(text, 1024) then return text end
end

function M.remember(host, path, stamp)
    local reader = host.ui
    local document = reader and reader.document
    if not document or document ~= host._device_epub_document or document.file ~= path or host._weread_suspended then return end
    local open = require("weread.ui.cached_chapter_open")
    local current = open.stamp(path)
    if not open.same_opened_file(current, stamp) then return end
    local props = reader.doc_props or {}
    local filename = path:match("([^/]+)$")
    local title = label(props.display_title) or label(props.title) or label(filename:sub(1, -6)) or label(filename)
    if not title then return end
    local previous = saved(host)
    if previous and previous.path == path and previous.title == title and current_stamp(previous) == current then return end
    local checksum = require("util").partialMD5(path)
    if not checksum or current ~= open.stamp(path) then return end
    verified = { path = path, stamp = current, checksum = checksum }
    local row = { path = path, stamp = current, title = title, checksum = checksum }
    G_reader_settings:saveSetting(key(host), row)
    G_reader_settings:flush()
end

return M
