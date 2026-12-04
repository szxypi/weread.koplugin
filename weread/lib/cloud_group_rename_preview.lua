-- Verify observations for a possible group rename without transport or storage.
local Snapshot = require("weread.lib.shelf_snapshot")
local Text = require("weread.lib.utf8_text")
local M = {}
local MAX_GROUPS, MAX_REFERENCES = 1000, 50000

local function array_size(values, maximum, array_mt)
    if type(values) ~= "table" or #values > maximum or (array_mt and getmetatable(values) ~= array_mt) then
        return nil
    end
    local size, count = #values, 0
    for key in pairs(values) do
        if type(key) ~= "number" or key % 1 ~= 0 or key < 1 or key > size then return nil end
        count = count + 1
    end
    if count == size then return size end
end

local function archive_id(value)
    local id = Snapshot.identity(value)
    if not id or #id > 16 or not id:match("^[1-9]%d*$") then return nil end
    if #id < 16 or id <= "9007199254740990" then return id end
end

local function member_set(values)
    local members = {}
    -- Keep the exact wire identity, including CB_ and MP_WXS_ references.
    for _, value in ipairs(values) do
        local id = Snapshot.identity(value)
        if not id or members[id] then return nil end
        members[id] = true
    end
    return members
end

local function project(source, native)
    if type(source) ~= "table" or not Snapshot.metadata(source.books, 0) then return nil end
    local array_mt = getmetatable(source.books)
    if not array_size(source.archive, MAX_GROUPS, array_mt) then return nil end
    local result = { books = {}, groups = {} }
    for _, book in ipairs(source.books) do
        if book.bookId == nil then return nil end
        result.books[Snapshot.id(book)] = true
    end
    local references = 0
    for _, row in ipairs(source.archive) do
        local id = type(row) == "table" and archive_id(row.archiveId)
        if not id or result.groups[id] or not Text.valid(row.name, 4096, false) then return nil end
        local book_count = array_size(row.bookIds, Snapshot.MAX_BOOKS, array_mt)
        local album_count = row.albumIds ~= nil and array_size(row.albumIds, Snapshot.MAX_BOOKS, array_mt)
        if not book_count or ((native or row.albumIds ~= nil) and not album_count) then return nil end
        references = references + book_count + (album_count or 0)
        if references > MAX_REFERENCES then return nil end
        local books = member_set(row.bookIds)
        local albums = album_count and member_set(row.albumIds) or nil
        if not books or (album_count and not albums) then return nil end
        result.groups[id] = { name = row.name, books = books, albums = albums,
            book_count = book_count, album_count = album_count or nil }
    end
    return result
end

local function same_members(left, right)
    if left == nil or right == nil then return left == right end
    for id in pairs(left) do
        if not right[id] then return false end
    end
    for id in pairs(right) do
        if not left[id] then return false end
    end
    return true
end

local function same_groups(left, right, cross_channel)
    for id, row in pairs(left) do
        local other = right[id]
        if not other or row.name ~= other.name or not same_members(row.books, other.books) then return false end
        if (not cross_channel or other.albums ~= nil) and not same_members(row.albums, other.albums) then
            return false
        end
    end
    for id in pairs(right) do
        if not left[id] then return false end
    end
    return true
end

local function valid_scope(scope)
    return type(scope) == "table" and type(scope.vid) == "string" and #scope.vid <= 32
        and scope.vid:match("^[1-9]%d*$") and type(scope.epoch) == "number"
        and scope.epoch >= 0 and scope.epoch <= 9007199254740990 and scope.epoch % 1 == 0
end

local function same_scope(read, scope)
    return type(read) == "table" and type(read.scope) == "table"
        and read.scope.vid == scope.vid and read.scope.epoch == scope.epoch
        and type(read.revision) == "string" and #read.revision == 64 and read.revision:match("^[a-f0-9]+$")
end

local function read_pair(pair, scope)
    if type(pair) ~= "table" or not same_scope(pair.native, scope) or not same_scope(pair.web, scope) then
        return nil, "scope_mismatch"
    end
    if type(pair.native.shelf) ~= "table" or type(pair.web.shelf) ~= "table" then
        return nil, "incomplete_snapshot"
    end
    if rawequal(pair.native.shelf, pair.web.shelf) then return nil, "reused_snapshot" end
    local native = project(pair.native.shelf, true)
    local web = project(pair.web.shelf, false)
    if not native or not web then return nil, "incomplete_snapshot" end
    if not same_members(native.books, web.books) or not same_groups(native.groups, web.groups, true) then
        return nil, "channel_mismatch"
    end
    return { native = native, web = web }
end

-- The caller supplies fresh pairs independently read under its captured
-- account scope. A revision is the channel's login fingerprint (not a token).
-- Read raw shelf responses: the display projection omits album membership.
-- Returned counts describe the observations only and contain no private IDs.
function M.verify(first, second, scope, target)
    if not valid_scope(scope) then return nil, "invalid_scope" end
    local id = type(target) == "table" and archive_id(target.archive_id)
    if not id or id == "1" then return nil, "invalid_group" end
    if not Text.valid(target.old_name, 4096, false) or not Text.valid(target.new_name, 4096, false)
        or target.new_name == target.old_name or target.new_name:find("^%s") or target.new_name:find("%s$")
        or target.old_name == "归档" or target.new_name == "归档" then return nil, "invalid_name" end

    local before, reason = read_pair(first, scope)
    if not before then return nil, reason end
    local after, reread_reason = read_pair(second, scope)
    if not after then return nil, reread_reason end
    for _, read in ipairs({ second.native, second.web }) do
        if rawequal(read.shelf, first.native.shelf) or rawequal(read.shelf, first.web.shelf) then
            return nil, "reused_snapshot"
        end
    end
    for _, source in ipairs({ "native", "web" }) do
        if first[source].revision ~= second[source].revision then return nil, "scope_mismatch" end
        if not same_members(before[source].books, after[source].books)
            or not same_groups(before[source].groups, after[source].groups, false) then
            return nil, "shelf_changed"
        end
    end

    local group = after.native.groups[id]
    if not group or group.name ~= target.old_name then return nil, "group_changed" end
    for _, row in pairs(after.native.groups) do
        if row.name == target.new_name then return nil, "name_conflict" end
    end
    local unavailable_books = 0
    for member in pairs(group.books) do
        if not after.native.books[member] then unavailable_books = unavailable_books + 1 end
    end
    return { book_count = group.book_count, unavailable_books = unavailable_books,
        album_count = group.album_count, web_albums_visible = after.web.groups[id].albums ~= nil }
end

return M
