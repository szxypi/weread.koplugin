-- Explicit opens are local to the device and its current real or mock profile.
local M = {}
local LIMIT = 12
local snapshots = setmetatable({}, {__mode="k"})
local document_entries = setmetatable({}, {__mode="k"})
local verified = setmetatable({}, {__mode="k"})

local function key(host)
    return host.settings.mock_endpoint and "weread_mock_device_epub_recent" or "weread_device_epub_recent"
end

local function valid(row)
    return type(row) == "table" and type(row.path) == "string" and row.path:sub(1, 1) == "/"
        and not row.path:find("%z") and row.path:lower():match("%.epub$")
        and type(row.title) == "string" and row.title ~= "" and type(row.stamp) == "string"
        and type(row.checksum) == "string"
end

local function saved(host)
    local rows = {}
    if not (host and host.settings and G_reader_settings and G_reader_settings.readSetting) then return rows end
    local value = G_reader_settings:readSetting(key(host))
    if valid(value) then return {value}, false, value end -- Original single-book shortcut.
    if type(value) ~= "table" or value.version ~= 1 or type(value.entries) ~= "table" then return rows end
    local seen = {}
    for i = 1, math.min(#value.entries, LIMIT) do
        local row = value.entries[i]
        if valid(row) and not seen[row.path] then
            rows[#rows+1] = row
            seen[row.path] = true
        end
    end
    return rows, value.hidden == true, value
end

local function store(host, rows, hidden)
    if #rows == 0 then G_reader_settings:delSetting(key(host))
    else G_reader_settings:saveSetting(key(host), {version=1, entries=rows, hidden=hidden or nil}) end
    G_reader_settings:flush()
end

local function snapshot(host, row, home)
    local copy = {path=row.path, title=row.title, stamp=row.stamp, checksum=row.checksum}
    -- Bind callbacks to their original settings row. Forgetting and then adding
    -- the same file again creates a new entry, even if its metadata is identical.
    snapshots[copy] = {key=key(host), row=row, home=home}
    return copy
end

local function same(host, row, expected)
    local proof = snapshots[expected]
    return type(expected) == "table" and row.path == expected.path and row.stamp == expected.stamp
        and row.title == expected.title and row.checksum == expected.checksum
        and (not proof or proof.key == key(host) and proof.row == row)
end

local function entry_index(host, rows, expected)
    for i, row in ipairs(rows) do
        if same(host, row, expected) then return i end
    end
end

local function current_stamp(row, recheck)
    if require("ffi/util").realpath(row.path) ~= row.path then return end
    local open = require("weread.ui.cached_chapter_open")
    local stamp = open.stamp(row.path)
    if not open.same_opened_file(stamp, row.stamp) then return end
    if not recheck then
        local cached = verified[row]
        if cached and cached.stamp == stamp then
            if cached.checksum == row.checksum then return stamp end
            return
        end
        if row.stamp == stamp then return stamp end
    end
    -- Native history touches ctime. Reuse KOReader's bounded content sample
    -- when drawing the same unchanged file, and recheck on explicit opens.
    local checksum = require("util").partialMD5(row.path)
    if checksum and open.stamp(row.path) == stamp then
        verified[row] = {stamp=stamp, checksum=checksum}
        if checksum == row.checksum then return stamp end
    end
end

-- Other explicit device shortcuts use the same path, file identity and bounded content sample.
function M.file_stamp(record)
    if valid(record) then return current_stamp(record, true) end
end

-- An unread book can be added to Read later without manufacturing a reading-history entry.
-- Sample just the explicitly held file. Keep its catalog proof in memory until the action finishes.
function M.library_entry(host, root, item)
    local catalog = require("weread.lib.device_library_catalog")
    if not item or item.kind ~= "file" or not catalog.current(root, item) then return end
    local checksum = require("util").partialMD5(item.path)
    if not checksum or not catalog.current(root, item) then return end
    local filename = item.path:match("([^/]+)$")
    local title = filename:sub(1, -6)
    local record = {path=item.path, title=title ~= "" and title or filename, stamp=item.stamp, checksum=checksum}
    if not valid(record) then return end
    snapshots[record] = {key=key(host), directory=host.settings.data_dir, root=root, item=item}
    return record
end

function M.list(host)
    local result = {}
    for i, row in ipairs(saved(host)) do result[i] = snapshot(host, row) end
    return result
end

function M.matches_entry(host, expected)
    return entry_index(host, saved(host), expected) ~= nil
end

-- Keep the identity captured at open even when the reader removes its history entry.
function M.current_entry(host)
    local document = host.ui and host.ui.document
    if not document or document ~= host._device_epub_document then return end
    local row = document_entries[document]
    if not row or row.path ~= document.file then return end
    local copy = snapshot(host, row)
    snapshots[copy].document = document
    return copy
end

function M.entry_stamp(host, expected)
    local proof = snapshots[expected]
    if proof and proof.item then
        if proof.key == key(host) and proof.directory == host.settings.data_dir
            and proof.item.path == expected.path and proof.item.stamp == expected.stamp
            and require("weread.lib.device_library_catalog").current(proof.root, proof.item) then
            return current_stamp(expected, true)
        end
        return
    end
    if proof and proof.document then
        local document = host.ui and host.ui.document
        if document == proof.document and document == host._device_epub_document
            and document_entries[document] == proof.row and same(host, proof.row, expected) then
            return current_stamp(proof.row, true)
        end
        return
    end
    local rows = saved(host)
    local i = entry_index(host, rows, expected)
    if i then return current_stamp(rows[i], true) end
end

function M.forget_entry(host, expected)
    local rows, hidden = saved(host)
    local i = entry_index(host, rows, expected)
    if not i then return false end
    table.remove(rows, i)
    store(host, rows, hidden)
    return true
end

function M.recent(host, recheck)
    local rows, hidden, state = saved(host)
    if hidden then return end
    for _, row in ipairs(rows) do
        local stamp = current_stamp(row, recheck)
        if stamp then return snapshot(host, row, state), stamp end
    end
end

function M.matches(host, expected)
    local rows, hidden, state = saved(host)
    local proof = snapshots[expected]
    if hidden or proof and proof.home and proof.home ~= state then return false end
    for _, row in ipairs(rows) do
        if same(host, row, expected) then return true end
        if current_stamp(row) then break end
    end
    return false
end

function M.forget(host, expected)
    if not M.matches(host, expected) then return false end
    store(host, saved(host), true)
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
    local rows, hidden = saved(host)
    local entry
    for i, row in ipairs(rows) do
        if row.path == path then
            -- An explicit file-picker open can intentionally select a replacement.
            -- Some devices report file times only to the nearest second.
            if row.title == title and current_stamp(row, true) == current then
                document_entries[document] = row
                if i == 1 and not hidden then return end
                entry = row
            end
            table.remove(rows, i)
            break
        end
    end
    if not entry then
        local checksum = require("util").partialMD5(path)
        if not checksum or current ~= open.stamp(path) then return end
        entry = {path=path, stamp=current, title=title, checksum=checksum}
        verified[entry] = {stamp=current, checksum=checksum}
    end
    document_entries[document] = entry
    table.insert(rows, 1, entry)
    if #rows > LIMIT then table.remove(rows) end
    store(host, rows)
end

return M
