package.path = "./?.lua;./?/init.lua;" .. package.path

local Preview = require("weread.lib.cloud_group_rename_preview")
local scope = { vid = "2048", epoch = 3 }
local target = { archive_id = "105", old_name = "待整理", new_name = "架构笔记" }
local checks = 0

local function shelf(native)
    return {
        books = { { bookId = 17 }, { bookId = "CB_088527" }, { bookId = "MP_WXS_55" },
            { bookId = "9007199254740994" } },
        archive = {
            { archiveId = 1, name = "归档", bookIds = { "9007199254740994" }, albumIds = native and {} or nil },
            { archiveId = native and 105 or "105", name = "待整理",
                bookIds = { 17, "MP_WXS_55", "CB_088527", "CB_099999" }, albumIds = native and { 300, "301" } or nil },
            { archiveId = "106", name = "待整理", bookIds = {}, albumIds = native and {} or nil },
        },
    }
end

local function pair()
    return {
        native = { scope = { vid = "2048", epoch = 3 }, revision = string.rep("a", 64), shelf = shelf(true) },
        web = { scope = { vid = "2048", epoch = 3 }, revision = string.rep("b", 64), shelf = shelf(false) },
    }
end

local function expect_failure(expected, first, second, desired)
    checks = checks + 1
    local result, reason = Preview.verify(first, second, scope, desired or target)
    assert(result == nil and reason == expected, ("expected %s, got %s"):format(expected, tostring(reason)))
end

local first, second = pair(), pair()
local native_second, web_second = second.native.shelf, second.web.shelf
-- Preserve exact typed references while ignoring server array order.
native_second.books[1], native_second.books[4] = native_second.books[4], native_second.books[1]
native_second.archive[2].bookIds = { "CB_099999", "17", "CB_088527", "MP_WXS_55" }
native_second.archive[2].albumIds = { 301, "300" }
native_second.archive[2], native_second.archive[3] = native_second.archive[3], native_second.archive[2]
web_second.archive[2].bookIds = { "CB_088527", 17, "CB_099999", "MP_WXS_55" }

local preview = assert(Preview.verify(first, second, scope, target))
assert(preview.book_count == 4 and preview.unavailable_books == 1 and preview.album_count == 2
    and preview.web_albums_visible == false, "target resolved by name or lost unavailable/typed members")
assert(native_second.archive[3].albumIds[1] == 301 and first.native.shelf.archive[2].bookIds[1] == 17
    and target.new_name == "架构笔记", "preview mutated observations or selection")

first.web.shelf.archive[2].albumIds = { "301", 300 }
second.web.shelf.archive[2].albumIds = { 300, 301 }
assert(assert(Preview.verify(first, second, scope, target)).web_albums_visible)
second.web.shelf.archive[2].albumIds = { 300 }
expect_failure("channel_mismatch", first, second)
second.web.shelf.archive[2].albumIds = nil
expect_failure("shelf_changed", first, second)

local function reject(expected, mutate)
    local a, b = pair(), pair()
    mutate(a, b)
    expect_failure(expected, a, b)
end

reject("scope_mismatch", function(_, b) b.native.scope.vid = "2049" end)
reject("scope_mismatch", function(_, b) b.web.scope.epoch = 4 end)
reject("scope_mismatch", function(_, b) b.web.revision = string.rep("c", 64) end)
reject("scope_mismatch", function(_, b) b.native.revision = "token" end)
reject("reused_snapshot", function(a, b) b.web.shelf = a.web.shelf end)
reject("reused_snapshot", function(a, b) b.web.shelf = a.native.shelf end)
reject("reused_snapshot", function(_, b) b.web.shelf = b.native.shelf end)
reject("incomplete_snapshot", function(_, b) b.web.shelf.archive = nil end)
reject("incomplete_snapshot", function(_, b)
    b.native.shelf.archive[2].albumIds = nil
    b.native.shelf.archive[2].lectureBookIds = { 300, 301 } -- request hint, no observed read alias
end)
reject("incomplete_snapshot", function(_, b) b.native.shelf.archive[2].albumIds = { [1] = 1, [3] = 3 } end)
reject("incomplete_snapshot", function(_, b) b.web.shelf.archive[2].albumIds = { bad = true } end)
reject("incomplete_snapshot", function(_, b) b.web.shelf.archive[1].bookIds = { 17, "17" } end)
reject("incomplete_snapshot", function(_, b) b.native.shelf.archive[2].albumIds = { 300, "300" } end)
reject("incomplete_snapshot", function(_, b) b.native.shelf.archive[2].archiveId = "106" end)
reject("incomplete_snapshot", function(_, b) b.web.shelf.archive[1].archiveId = "01" end)
reject("incomplete_snapshot", function(_, b) b.web.shelf.books[1] = { book_id = 17 } end)
reject("incomplete_snapshot", function(_, b) b.web.shelf.books[4].bookId = 9007199254740994 end)
reject("incomplete_snapshot", function(_, b) b.web.shelf.books[4].bookId = "CB_088527" end)
reject("channel_mismatch", function(_, b) b.web.shelf.books[4].bookId = "9007199254740995" end)
reject("channel_mismatch", function(_, b) b.native.shelf.archive[2].name = "并行修改" end)
reject("channel_mismatch", function(_, b) b.web.shelf.archive[2].bookIds[3] = "CB_088528" end)
reject("shelf_changed", function(_, b) b.native.shelf.archive[2].albumIds[2] = "302" end)
reject("shelf_changed", function(_, b)
    b.native.shelf.archive[3].name = "第三组"
    b.web.shelf.archive[3].name = "第三组"
end)
reject("shelf_changed", function(_, b)
    b.native.shelf.books[4].bookId = "9007199254740995"
    b.web.shelf.books[4].bookId = "9007199254740995"
end)
reject("name_conflict", function(a, b)
    for _, reads in ipairs({ a, b }) do
        reads.native.shelf.archive[3].name = "架构笔记"
        reads.web.shelf.archive[3].name = "架构笔记"
    end
end)

expect_failure("invalid_group", pair(), pair(), { archive_id = 1, old_name = "归档", new_name = "历史" })
expect_failure("invalid_group", pair(), pair(), { archive_id = "9007199254740999", old_name = "旧", new_name = "新" })
expect_failure("invalid_group", pair(), pair(), { archive_id = "name:待整理", old_name = "待整理", new_name = "新" })
expect_failure("group_changed", pair(), pair(), { archive_id = 105, old_name = "旧", new_name = "新" })
expect_failure("group_changed", pair(), pair(), { archive_id = 107, old_name = "待整理", new_name = "新" })
for _, name in ipairs({ "", "   ", " leading", "trailing ", "归档", "\0", string.char(237, 160, 128), "待整理" }) do
    expect_failure("invalid_name", pair(), pair(), { archive_id = 105, old_name = "待整理", new_name = name })
end

local empty_a, empty_b = pair(), pair()
for _, reads in ipairs({ empty_a, empty_b }) do
    for _, read in pairs(reads) do
        read.shelf.archive[2].bookIds = {}
        read.shelf.archive[2].albumIds = {}
    end
end
local empty = assert(Preview.verify(empty_a, empty_b, scope, target))
assert(empty.book_count == 0 and empty.album_count == 0 and empty.web_albums_visible, "empty group became unknown")
assert(select(2, Preview.verify(pair(), pair(), { vid = "2048", epoch = 0 / 0 }, target)) == "invalid_scope")

print(("cloud_group_rename_preview_spec passed (%d rejection cases)"):format(checks))
