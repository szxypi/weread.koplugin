-- Restore missing EPUB pointers without taking ownership of the new folder.
local Access = require("weread.lib.read_access")
local Archive = require("weread.lib.source_archive")
local Claims = require("weread.lib.chapter_cache_claim")
local Content = require("weread.lib.content")
local Context = require("weread.lib.reader_context")
local Identity = require("weread.lib.book_file_identity")
local Operation = require("weread.lib.book_operation")
local Store = require("weread.lib.book_store")

local M = {}
local MAX_FILES, MAX_METADATA = 128, 2 * 1024 * 1024

local function resource_stamp(attributes, mode)
    if not attributes or attributes.mode ~= mode
        or type(attributes.dev) ~= "number" or type(attributes.ino) ~= "number" then return end
    local id = ("%.0f:%.0f"):format(attributes.dev, attributes.ino)
    if mode == "directory" then return id end
    if type(attributes.size) ~= "number" or type(attributes.modification) ~= "number"
        or type(attributes.change) ~= "number" then return end
    return id .. (":%.0f:%.0f:%.0f"):format(attributes.size, attributes.modification, attributes.change)
end

local function directory(fs, path)
    if not Operation.path(path) then return end
    local clean = path:gsub("/+$", "")
    local stamp = resource_stamp(fs.symlinkattributes(clean), "directory")
    if stamp then return clean, stamp end
end

local function read_metadata(fs, dir, id)
    local path = dir .. "/metadata.json"
    local attr = fs.symlinkattributes(path)
    local stamp = resource_stamp(attr, "file")
    if not stamp or attr.size < 1 or attr.size > MAX_METADATA then return end
    local file = io.open(path, "rb")
    if not file then return end
    local raw = file:read(MAX_METADATA + 1)
    file:close()
    if not raw or #raw ~= attr.size or stamp ~= resource_stamp(fs.symlinkattributes(path), "file") then return end
    local loaded, codec = pcall(require, "json")
    if not loaded then codec = require("rapidjson") end
    local ok, data = pcall(codec.decode, raw)
    if not ok or type(data) ~= "table" then return end
    local identified, stored_id = pcall(Context.book_id, data)
    if identified and stored_id == id then return data, stamp end
end

local function indexed_book(fs, settings, indexes, id)
    local index = Access.cached_book_for_update(indexes, id)
    if not index then return end
    local dir, owner = directory(fs, Content.book_resolved_dir(settings, id, index))
    if not dir or dir:match("/([^/]+)$") ~= Content.book_dir_name(id) then return end
    local metadata, stamp = read_metadata(fs, dir, id)
    if not metadata then return end
    local selected = { book_id = id }
    for _, field in ipairs({ "cached_full_book", "cached_file", "cached_chapters", "annotation_documents" }) do
        local value = metadata[field]
        if value == nil then value = index[field] end
        selected[field] = value
    end
    if (selected.cached_chapters ~= nil and type(selected.cached_chapters) ~= "table")
        or (selected.annotation_documents ~= nil and type(selected.annotation_documents) ~= "table") then return end
    return selected, index, dir, owner, stamp
end

local function saved_path(book, uid)
    if uid then
        local path, alternate = Access.cached_chapter_candidates(book.cached_chapters, uid)
        if alternate or Claims.shared(book, path) then return end
        return path
    end
    local full = book.cached_full_book or book.cached_file
    -- The metadata writer assigns both full-book pointers and may drop
    -- chapter aliases to the full EPUB. Leave mixed legacy claims untouched.
    if book.cached_file and book.cached_file ~= full then return end
    for _, path in pairs(book.cached_chapters or {}) do
        if path == full then return end
    end
    return full
end

local function candidate(fs, settings, book, dir, uid, previous, scan_content)
    local old_path = saved_path(book, uid)
    if type(old_path) ~= "string" or not Operation.path(old_path) or fs.symlinkattributes(old_path) then return end
    local name = old_path:match("/([^/]+%.epub)$")
    if not name then return end
    local path = dir .. "/" .. name
    local attr = fs.symlinkattributes(path)
    local file_stamp = resource_stamp(attr, "file")
    if path == old_path or not file_stamp or previous and previous.stamp ~= file_stamp then return end
    if attr.size == 0 or attr.size > Archive.MAX_FILE_BYTES then return end
    local owner, _, reason = settings:find_book_by_file(path)
    if owner ~= nil and tostring(owner) ~= book.book_id or reason == "ambiguous" then return end

    local proof
    if uid then
        proof = Claims.inspect({ book_id = book.book_id, cached_chapters = { [uid] = path } }, path, nil, true)
        if proof.kind ~= "single" or proof.uid ~= uid then return end
    else
        proof = Claims.combined(book, path)
        if not proof then return end
        local descriptor = book.annotation_documents and book.annotation_documents[old_path]
        if type(descriptor) == "table" and descriptor.clean == true and not Claims.complete(proof, descriptor.chapters) then
            return
        end
    end
    local provenance = Archive.read(path, { [Identity.PATH] = Identity.MAX_BYTES })
    local raw_identity = provenance and provenance[Identity.PATH]
    local identity = Identity.decode(raw_identity)
    if not identity or identity.book_id ~= book.book_id or identity.file_id ~= proof.file_id
        or not Identity.has_text_digest(raw_identity) then return end
    if Archive.epub_container_readable(path) ~= true then return end

    if scan_content then
        if uid then
            local member = proof.rendered_paths and proof.rendered_paths.chapter
            if not member or Archive.epub_chapter_readable(path, member) ~= true then return end
        else
            local members = {}
            for _, key in ipairs(proof.order) do
                local member = proof.rendered_paths[key]
                if not member then return end
                members[#members + 1] = member
            end
            local readable = Archive.epub_chapters_readable(path, members)
            if not readable then return end
            for _, member in ipairs(members) do
                if readable[member] ~= true then return end
            end
        end
    end
    if resource_stamp(fs.symlinkattributes(path), "file") ~= file_stamp then return end
    return { uid = uid, old_path = old_path, path = path, stamp = file_stamp,
        source = proof.file_id, package = proof.opf_hash }
end

local function selected_books(indexes)
    local books, seen = {}, {}
    for key in pairs(indexes) do
        local ok, id = pcall(Context.identifier, key)
        if ok and not seen[id] then books[#books + 1], seen[id] = id, true end
    end
    table.sort(books)
    return books
end

function M.plan(options)
    local settings = options.settings
    local fs = require("libs/libkoreader-lfs")
    local root = directory(fs, options.root)
    local indexes = settings:get_book_indexes()
    local result, slots = {}, MAX_FILES
    if not root or not indexes then return result end

    for _, id in ipairs(selected_books(indexes)) do
        if slots == 0 then break end
        local target, target_owner = directory(fs, root .. "/" .. Content.book_dir_name(id))
        local book, old_dir, owner, stamp
        if target then
            local loaded, _, source, identity, metadata = indexed_book(fs, settings, indexes, id)
            book, old_dir, owner, stamp = loaded, source, identity, metadata
        end
        if book and target ~= old_dir then
            local files, seen = {}, {}
            local function add(uid)
                local file = candidate(fs, settings, book, target, uid, nil, true)
                if file and not seen[file.path] then
                    files[#files + 1], seen[file.path], slots = file, true, slots - 1
                end
            end
            add(nil)
            for key in pairs(book.cached_chapters or {}) do
                if slots == 0 then break end
                local ok, uid = pcall(Context.identifier, key, true)
                if ok then add(uid) end
            end
            if #files > 0 then
                result[#result + 1] = { book_id = id, old_dir = old_dir, owner = owner, metadata = stamp,
                    target_owner = target_owner, files = files }
            end
        end
    end
    return result
end

local function apply_book(fs, settings, root, entry, lease)
    local id = entry.book_id
    local indexes = settings:get_book_indexes()
    local book, index, dir, owner, stamp = indexed_book(fs, settings, indexes, id)
    if not book or dir ~= entry.old_dir or owner ~= entry.owner or stamp ~= entry.metadata then return false end
    local target, target_owner = directory(fs, root .. "/" .. Content.book_dir_name(id))
    if not target or target == dir or target_owner ~= entry.target_owner then return false end

    local change, seen = { cached_chapters = {} }, {}
    for _, previous in ipairs(entry.files) do
        if previous.uid ~= nil and Context.identifier(previous.uid, true) ~= previous.uid then return false end
        local current = candidate(fs, settings, book, target, previous.uid, previous, false)
        if not current or current.old_path ~= previous.old_path or current.path ~= previous.path
            or current.source ~= previous.source or current.package ~= previous.package
            or seen[current.path] then return false end
        seen[current.path] = current.stamp
        if current.uid then
            if change.cached_chapters[current.uid] then return false end
            change.cached_chapters[current.uid] = current.path
        elseif change.cached_full_book then
            return false
        else
            change.cached_full_book = current.path
        end
    end
    if not next(seen) or not lease:owns() then return false end
    for path, expected in pairs(seen) do
        if resource_stamp(fs.symlinkattributes(path), "file") ~= expected then return false end
    end
    if resource_stamp(fs.symlinkattributes(target), "directory") ~= target_owner
        or resource_stamp(fs.symlinkattributes(dir .. "/metadata.json"), "file") ~= stamp then return false end
    return Store.record_download(settings, id, index, { book_id = id }, change)
end

function M.apply(options, plan)
    local settings = options.settings
    local fs = require("libs/libkoreader-lfs")
    local root = directory(fs, options.root)
    local recovered, skipped = 0, 0
    for _, entry in ipairs(plan) do
        local ok_id, id = pcall(Context.identifier, entry.book_id)
        local dir, owner = directory(fs, entry.old_dir)
        local lease
        if root and ok_id and id == entry.book_id and dir and owner == entry.owner
            and dir:match("/([^/]+)$") == Content.book_dir_name(id)
            and type(entry.files) == "table" and #entry.files <= MAX_FILES then
            local index = Access.cached_book_for_update(settings:get_book_indexes(), id)
            if index and Content.book_resolved_dir(settings, id, index):gsub("/+$", "") == dir then
                lease = Operation.open(dir, true)
            end
        end
        local ok, written
        if lease then
            ok, written = pcall(apply_book, fs, settings, root, entry, lease)
            lease:release()
        end
        if ok and written then recovered = recovered + 1 else skipped = skipped + 1 end
    end
    return recovered, skipped
end

return M
