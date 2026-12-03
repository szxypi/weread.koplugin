package.path = "./?.lua;" .. package.path

local Identity = require("weread.lib.book_file_identity")
local Crypto = require("weread.lib.crypto")
local nodes, books, archives, metadata = {}, {}, {}, {}
local sequence, acquired, released, written = 0, 0, 0, 0
local owner, busy
local indexes = {}

local function add(path, mode, data)
    sequence = sequence + 1
    nodes[path] = { mode = mode, dev = 1, ino = sequence, modification = 12, change = 14, size = #data }
    return nodes[path]
end

local function save_book(id, record)
    local dir = "/old/" .. id
    record.book_id = id
    add(dir, "directory", "")
    add(dir .. "/metadata.json", "file", id)
    metadata[dir .. "/metadata.json"] = id
    indexes[id], books[id] = { cache_dir = dir }, record
end

local function generate(path, id, uid, valid)
    add(path, "file", "archive")
    local book = { book_id = id, bookVersion = 2 }
    local identity = Identity.encode(book, { {} }, Identity.capture(book), Crypto.sha256_hex(path))
    local item = uid and "chapter" or "chapter_01"
    archives[path] = {
        kind = uid and "single" or "combined", uid = uid, valid = valid ~= false,
        book_id = id, identity = identity, file_id = Identity.decode(identity).file_id,
        opf_hash = Crypto.sha256_hex(path .. ":opf"), order = { item },
        rendered_paths = { [item] = "OEBPS/text/chapter.xhtml" },
    }
end

package.loaded["libs/libkoreader-lfs"] = {
    symlinkattributes = function(path) return nodes[path] end,
}
package.loaded["json"] = { decode = function(id) return assert(books[id]) end }
package.loaded["weread.lib.book_operation"] = {
    path = function(path)
        if type(path) == "string" and path:sub(1, 1) == "/" and not path:find("/../", 1, true) then return path end
    end,
    open = function(path, create)
        assert(path:sub(1, 5) == "/old/" and create)
        acquired = acquired + 1
        if busy then return end
        return { owns = function() return true end, release = function() released = released + 1 end }
    end,
}
package.loaded["weread.lib.content"] = {
    book_dir_name = function(id) return id end,
    book_resolved_dir = function(_settings, _id, index) return index.cache_dir end,
}
package.loaded["weread.lib.chapter_cache_claim"] = {
    shared = function(book, path)
        local count = 0
        for _, candidate in pairs(book.cached_chapters or {}) do
            if candidate == path then count = count + 1 end
        end
        return count > 1 or count == 1 and book.cached_full_book == path
    end,
    combined = function(book, path)
        local proof = archives[path]
        if proof and proof.kind == "combined" and proof.book_id == book.book_id then return proof end
    end,
    inspect = function(book, path)
        local proof = archives[path]
        if proof and proof.book_id == book.book_id and book.cached_chapters[proof.uid] == path then return proof end
        return { kind = "unknown" }
    end,
}
package.loaded["weread.lib.source_archive"] = {
    MAX_FILE_BYTES = 512 * 1024 * 1024,
    read = function(path)
        return archives[path] and { [Identity.PATH] = archives[path].identity }
    end,
    epub_container_readable = function(path) return archives[path].valid end,
    epub_chapter_readable = function(path) return archives[path].valid end,
    epub_chapters_readable = function(path, members) return { [members[1]] = archives[path].valid } end,
}
package.loaded["weread.lib.book_store"] = {
    record_download = function(_settings, id, index, book, change)
        assert(index == indexes[id] and book.book_id == id and change.cache_dir == nil)
        assert(index.cache_dir == "/old/" .. id, "planner took ownership of the recovery folder")
        assert(released == written, "write was not protected by the current book lease")
        written = written + 1
        local existing = books[id]
        if change.cached_full_book then
            existing.cached_full_book, existing.cached_file = change.cached_full_book, change.cached_full_book
        end
        for uid, path in pairs(change.cached_chapters) do existing.cached_chapters[uid] = path end
        return true
    end,
}
local open = io.open
rawset(io, "open", function(path, ...)
    if not metadata[path] then return open(path, ...) end
    return { read = function() return metadata[path] end, close = function() return true end }
end)

local Relink = require("weread.lib.cache_relink")
local settings = {
    get_book_indexes = function() return indexes end,
    find_book_by_file = function() return owner end,
}
local options = { root = "/library", settings = settings }
add("/old", "directory", "")
add("/library", "directory", "")
add("/library/42", "directory", "")
save_book("42", { cached_full_book = "/old/42/book.epub", cached_file = "/old/42/book.epub",
    cached_chapters = { ["7"] = "/old/42/seven.epub", ["9"] = "/old/42/nine.epub" },
    pending_upload_position = { chapter = "7", offset = 11 } })
generate("/library/42/book.epub", "42")
generate("/library/42/seven.epub", "42", "7")
generate("/library/42/nine.epub", "42", "9")
generate("/old/42/nine.epub", "42", "9")
generate("/library/42/unrelated.epub", "42")
save_book("43", { cached_file = "/old/43/book.epub" })
add("/library/43", "link", "")
generate("/library/43/book.epub", "43")
save_book("44", { cached_file = "/old/44/book.epub" })
add("/library/44", "directory", "")
generate("/library/44/book.epub", "another")
save_book("45", { cached_file = "/old/45/book.epub" })
add("/library/45", "directory", "")
generate("/library/45/book.epub", "45", nil, false)
save_book("46", { cached_file = "/old/46/book.epub" })
add("/library/46", "directory", "")
generate("/library/46/book.epub", "46")
add("/library/46/book.epub", "link", "")
save_book("47", { cached_file = "/old/47/book.epub" })
add("/library/47", "directory", "")
generate("/library/47/book.epub", "47")
nodes["/old/47/metadata.json"] = nil

local plan = Relink.plan(options)
assert(#plan == 1 and plan[1].book_id == "42" and #plan[1].files == 2)
assert(books["42"].cached_file == "/old/42/book.epub" and written == 0)
local function rejected()
    local recovered, skipped = Relink.apply(options, plan)
    assert(recovered == 0 and skipped == 1 and written == 0)
end
busy = true
rejected()
busy = false
owner = "other"
rejected()
owner = nil
local candidate = nodes["/library/42/seven.epub"]
candidate.change = candidate.change + 1
rejected()
candidate.change = candidate.change - 1
local metadata_stamp = nodes["/old/42/metadata.json"]
metadata_stamp.change = metadata_stamp.change + 1
rejected()
metadata_stamp.change = metadata_stamp.change - 1
local old_path = "/old/42/seven.epub"
generate(old_path, "42", "7")
rejected()
nodes[old_path] = nil
assert(released == acquired - 1, "failed validations must release their lease")
-- Start a fresh lease count for the successful write.
acquired, released = 0, 0
local recovered, skipped = Relink.apply(options, plan)
assert(recovered == 1 and skipped == 0 and written == 1 and released == acquired)
assert(books["42"].cached_full_book == "/library/42/book.epub"
    and books["42"].cached_chapters["7"] == "/library/42/seven.epub"
    and books["42"].cached_chapters["9"] == "/old/42/nine.epub"
    and books["42"].pending_upload_position.offset == 11)
assert(#Relink.plan(options) == 0, "an already restored file must not be adopted again")
rawset(io, "open", open)
print("cache_relink_spec: protected EPUB identity, leases and retained local book state passed")
