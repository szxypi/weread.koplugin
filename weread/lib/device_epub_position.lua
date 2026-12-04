-- A cached WeRead EPUB and an explicitly opened device EPUB can be the same
-- file. Keep their anchors in the same KOReader sidecar, under separate keys.
local Open = require("weread.ui.cached_chapter_open")
local M = {}
local key = "weread_device_epub_position"
local shared_fields = { "last_xpointer", "last_percent", "last_page", "percent_finished" }

local function write(config, name, value)
    if value == nil then config:delSetting(name) else config:saveSetting(name, value) end
end

local function restore_shared(session)
    for _, field in ipairs(shared_fields) do write(session.config, field, session.shared[field]) end
    if session.paging then write(session.config, "page_positions", session.shared.page_positions) end
end

local function fraction(value)
    return type(value) == "number" and value >= 0 and value <= 1
end

local function valid(row, paging)
    if type(row) ~= "table" then return false end
    if paging then
        return type(row.page) == "number" and row.page >= 1 and row.page < 2^31 and row.page % 1 == 0
            and (row.page_position == nil or fraction(row.page_position))
    end
    return type(row.xpointer) == "string" and #row.xpointer > 0 and #row.xpointer <= 65536
        and not row.xpointer:find("[%z%c]")
end

function M.load(host, config, document)
    host._device_epub_position = nil
    if not document or host._device_epub_document ~= document then return end
    local path = document.file
    if not require("weread.lib.native_direct_path").contains(host.settings, path)
        and not require("weread.lib.native_account_location").has_cached_location(host.settings, config, path) then return end
    local stamp = Open.stamp(path)
    local checksum = stamp and require("util").partialMD5(path)
    if not checksum or Open.stamp(path) ~= stamp then return end
    local shared = {}
    for _, field in ipairs(shared_fields) do shared[field] = config:readSetting(field) end
    local session = { config = config, document = document, path = path, stamp = stamp, checksum = checksum,
        shared = shared, paging = host.ui.paging ~= nil }
    host._device_epub_position = session
    local row = config:readSetting(key)
    local saved = valid(row, session.paging) and row.checksum == checksum and Open.same_opened_file(stamp, row.stamp)
    if session.paging then
        shared.page_positions = config:readSetting("page_positions")
        -- ReaderPaging edits this table in place. Give the local session its
        -- own offsets even when starting at the existing native position.
        local positions = {}
        if saved then
            positions[row.page] = row.page_position
        elseif type(shared.page_positions) == "table" then
            for page, offset in pairs(shared.page_positions) do positions[page] = offset end
        end
        config:saveSetting("page_positions", positions)
    end
    if saved then
        if session.paging then config:saveSetting("last_page", row.page)
        else config:saveSetting("last_xpointer", row.xpointer) end
    end
    if saved or session.paging then
        -- ReadSettings has consumed the native initial anchor by this point.
        -- Other sidecar saves during reading should see the original fields.
        host.ui:registerPostInitCallback(function() restore_shared(session) end)
    end
end

function M.save(host)
    local session = host._device_epub_position
    local ui = host.ui
    if not session or host._device_epub_document ~= session.document or not ui or ui.doc_settings ~= session.config
        or ui.document and ui.document ~= session.document then return end
    -- ReaderRolling / ReaderPaging have populated these fields using the live
    -- viewport, even when SaveSettings follows CloseDocument.
    local config = session.config
    local row = { stamp = session.stamp, checksum = session.checksum }
    if session.paging then
        row.page = config:readSetting("last_page")
        local positions = config:readSetting("page_positions")
        row.page_position = type(positions) == "table" and positions[row.page] or nil
    else
        row.xpointer = config:readSetting("last_xpointer")
    end
    restore_shared(session)
    if not valid(row, session.paging) then return end
    local current = Open.stamp(session.path)
    if not Open.same_opened_file(current, session.stamp) then return end
    if current ~= session.stamp then
        if require("util").partialMD5(session.path) ~= session.checksum or Open.stamp(session.path) ~= current then return end
        session.stamp, row.stamp = current, current
    end
    config:saveSetting(key, row)
end

return M
