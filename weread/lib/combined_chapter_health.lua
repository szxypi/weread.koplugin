-- A compact, in-memory result for one unchanged, verified EPUB.
local Archive = require('weread.lib.source_archive')
local Catalog = require('weread.lib.chapter_catalog')
local M = { MAX_BYTES = Catalog.MAX_CHAPTERS + 4096 + 256 }

local function unpack_result(wire)
    if type(wire) ~= 'string' or #wire > M.MAX_BYTES then return end
    local flags, stamp, hash, path = wire:match('^([01?]+)\n([%d:%-]+)\n([a-f0-9]+)\n(.+)$')
    if flags and #flags <= Catalog.MAX_CHAPTERS and #stamp <= 128 and #hash == 64
        and #path <= 4096 and not path:find('%z') then
        return flags, stamp, hash, path
    end
end

local function stable(stamp)
    local change = stamp and tonumber(stamp:match(':([%-]?%d+)$'))
    -- Wait out coarse filesystem timestamps before reusing a stamp.
    return change and change + 2 <= os.time()
end

function M.accept(wire, stamp_file)
    local flags, stamp, _, path = unpack_result(wire)
    if flags and stable(stamp) and stamp_file(path) == stamp then return wire end
end

function M.check(path, proof, previous, stamp_file)
    local stamp = stamp_file(path)
    local flags, before, hash, name = unpack_result(previous)
    local reusable = stable(stamp)
    local unreadable = {}
    if reusable and name == path and before == stamp and hash == proof.opf_hash and #flags == #proof.order then
        for index in flags:gmatch('()0') do unreadable[proof.order[index]] = true end
        return unreadable
    end

    local checked = Archive.epub_chapters_readable(path, proof.rendered_paths)
    if stamp and stamp_file(path) ~= stamp then return nil end
    if not checked then return unreadable end
    local statuses = reusable and {} or nil
    for index, id in ipairs(proof.order) do
        local member = proof.rendered_paths[id]
        local status = member and checked[member]
        if status == false and member then unreadable[id] = true end
        if statuses then
            if member and status == nil then
                statuses = nil -- An incomplete probe is retried the next time.
            else
                statuses[index] = unreadable[id] and '0' or status == true and '1' or '?'
            end
        end
    end
    if statuses and #statuses > 0 and proof.opf_hash then
        local wire = table.concat({table.concat(statuses), stamp, proof.opf_hash, path}, '\n')
        if unpack_result(wire) then return unreadable, wire end
    end
    return unreadable
end

return M
