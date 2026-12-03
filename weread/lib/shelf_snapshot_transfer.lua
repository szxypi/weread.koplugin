-- Shelf and download snapshots travel as individual JSON records over the worker pipe.
-- Preserve the distinction between absent lists and known empty lists.
local Blocks = require('weread.lib.shelf_snapshot_blocks')
local SnapshotJSON = require('weread.lib.shelf_snapshot_json')
local M = {compression=Blocks.compression}
local formats = {
    shelf = {lists={b='books', a='archives', r='recent'}, fields={'preferences', 'recent_limit'}},
    downloads = {lists={d='rows', p='plans'}, fields={'matches', 'more_downloads'}, max_record=4*1024*1024},
    notes = {lists={m='updated', v='reviews', c='chapters', t='title_rows'},
        fields={'book_id', 'schema', 'fetched_at'}, max_record=4*1024*1024,
        max_rows=require('weread.lib.my_cloud_marks').MAX_ROWS, json_arrays=true, records_per_step=64},
}
local native_tags = {B='b', A='a', R='r', H='h', D='d', P='p'}

function M.write(codec, snapshot, send, compression, native_decode, kind)
    local format = assert(formats[kind or 'shelf'])
    local lists = format.lists
    local parts, size = {}, 0
    local packed_stream
    local function write(bytes)
        if packed_stream == nil then
            -- Keep low-gain snapshots on the raw record stream.
            local first = Blocks.pack(bytes, compression)
            packed_stream = first ~= nil
            if not send(packed_stream and 'z\n' or 'r\n') then return false end
            if first then return send(first) end
        end
        if packed_stream then return Blocks.write(send, bytes, compression) end
        return send(bytes)
    end
    local function append(bytes)
        if size > 0 and size + #bytes > Blocks.SIZE then
            if not write(table.concat(parts)) then return false end
            parts, size = {}, 0
        end
        if #bytes >= Blocks.SIZE then return write(bytes) end
        parts[#parts + 1], size = bytes, size + #bytes
        return true
    end
    local function record(key, value)
        local encoded = codec:json_encode(value)
        if format.max_record and #encoded + 1 > format.max_record then return false end
        if native_decode and SnapshotJSON.eligible(value) then key = key:upper() end
        return append(key .. encoded .. '\n')
    end
    local counts = {}
    for key, name in pairs(lists) do
        if snapshot[name] then counts[key] = #snapshot[name] end
    end
    local header = {account=snapshot.account,counts=counts}
    for _, name in ipairs(format.fields) do header[name] = snapshot[name] end
    if not record('h', header) then return false end
    for key, name in pairs(lists) do
        for _, entry in ipairs(snapshot[name] or {}) do
            if not record(key, entry) then return false end
        end
    end
    return append('end\n') and write(table.concat(parts))
end

function M.reader(codec, account, compression, kind)
    local format = assert(formats[kind or 'shelf'])
    local lists = format.lists
    local decode, native_decode = SnapshotJSON.decoder(codec)
    local fragments, snapshot, counts = {}, nil, nil
    local fragment_bytes = 0
    local finished = false
    local function read_value(line, tag)
        local bytes = line:sub(2)
        if tag and native_decode then return decode(bytes, true) end
        return codec:json_decode(bytes)
    end
    local function frame(line)
        if line == 'end' then
            if not snapshot then return false end
            for key, count in pairs(counts) do
                if #snapshot[lists[key]] ~= count then return false end
            end
            finished = true
            return true
        end
        local tag = line:sub(1, 1)
        local native_tag = native_tags[tag]
        local key = native_tag or tag
        if not snapshot then
            if key ~= 'h' then return false end
            local value = read_value(line, native_tag)
            if type(value) ~= 'table' or value.account ~= account or type(value.counts) ~= 'table' then
                return false
            end
            counts = value.counts
            snapshot = {account=account}
            for _, name in ipairs(format.fields) do snapshot[name] = value[name] end
            for name, count in pairs(counts) do
                if not lists[name] or type(count) ~= 'number' or count < 0 or count % 1 ~= 0
                    or format.max_rows and count > format.max_rows then return false end
                snapshot[lists[name]] = format.json_arrays and codec:json_decode('[]') or {}
            end
        else
            local entries = lists[key] and snapshot[lists[key]]
            if not entries or #entries >= counts[key] then return false end
            local value = read_value(line, native_tag)
            if value == nil or key ~= 'a' and type(value) ~= 'table' then return false end
            entries[#entries + 1] = value
        end
        return true
    end
    local function records(bytes, offset)
        offset = offset or 1
        local count = 0
        while offset <= #bytes do
            if finished then finished = false; return false end
            local newline = bytes:find('\n', offset, true)
            local last = newline and newline - 1 or #bytes
            local line = bytes:sub(offset, last)
            if format.max_record and fragment_bytes + #line > format.max_record then return false end
            if not newline then
                fragments[#fragments + 1] = line
                fragment_bytes = fragment_bytes + #line
                return true
            end
            if #fragments > 0 then
                fragments[#fragments + 1] = line
                line, fragments, fragment_bytes = table.concat(fragments), {}, 0
            end
            if not frame(line) then return false end
            offset = newline + 1
            count = count + 1
            if not compression and count == format.records_per_step and offset <= #bytes then
                return function() return records(bytes, offset) end
            end
        end
        return true
    end
    local prefix, decoder = '', nil
    local compressed, at_boundary = Blocks.reader(records, compression)
    local function receive(bytes)
        if decoder then return decoder(bytes) end
        local needed = 2 - #prefix
        prefix = prefix .. bytes:sub(1, needed)
        if #prefix < 2 then return true end
        if prefix == 'r\n' then decoder = records
        elseif prefix == 'z\n' and compression then decoder = compressed
        else return false end
        return decoder(bytes:sub(needed + 1))
    end
    return receive, function(success)
        return success and (prefix == 'r\n' or at_boundary()) and finished and snapshot or nil
    end, native_decode
end

return M
