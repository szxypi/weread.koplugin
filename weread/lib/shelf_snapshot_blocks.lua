-- Binary blocks around the snapshot records. Use KOReader's Zstd library
-- when present and keep both compressed and uncompressed blocks bounded.
local M = {SIZE=65536}
local MAX_HEADER = 12 -- z65536/65536
local native

function M.compression()
    if native ~= nil then return native or nil end
    local ok, codec = pcall(function()
        local ffi = require('ffi')
        require('ffi/zstd_h')
        local zstd = ffi.loadlib('zstd', '1')
        local compress, decompress, is_error = zstd.ZSTD_compress, zstd.ZSTD_decompress, zstd.ZSTD_isError
        local capacity = M.SIZE
        local buffer = ffi.new('uint8_t[?]', capacity)
        return {
            encode = function(bytes)
                local size = compress(buffer, capacity, bytes, #bytes, 1)
                if is_error(size) ~= 0 then return end
                return ffi.string(buffer, size)
            end,
            decode = function(bytes, expected)
                if expected < 1 or expected > capacity then return end
                local size = decompress(buffer, expected, bytes, #bytes)
                if size ~= expected or is_error(size) ~= 0 then return end
                return ffi.string(buffer, size)
            end,
        }
    end)
    native = ok and codec or false
    return native or nil
end

function M.pack(bytes, compression)
    if not compression or #bytes < 4096 or #bytes > M.SIZE then return end
    local packed = compression.encode(bytes)
    if packed and #packed <= #bytes * .75 then
        return ('z%d/%d\n'):format(#packed, #bytes) .. packed
    end
end

function M.write(send, bytes, compression)
    for start = 1, #bytes, M.SIZE do
        local raw = #bytes <= M.SIZE and bytes or bytes:sub(start, start + M.SIZE - 1)
        local packed = M.pack(raw, compression)
        if not send(packed or ('r%d/%d\n'):format(#raw, #raw) .. raw) then return false end
    end
    return true
end

function M.reader(consume, compression)
    local header, parts = '', {}
    local remaining, expanded, compressed
    local function receive(bytes, offset)
        offset = offset or 1
        local decoded = 0
        while offset <= #bytes do
            if not remaining then
                local newline = bytes:find('\n', offset, true)
                local last = newline and newline - 1 or #bytes
                if #header + last - offset + 1 > MAX_HEADER then return false end
                header = header .. bytes:sub(offset, last)
                if not newline then return true end
                local kind, size, output = header:match('^([rz])(%d+)/(%d+)$')
                size, output = tonumber(size), tonumber(output)
                if not kind or size < 1 or output > M.SIZE or size > output then return false end
                compressed = kind == 'z'
                if compressed and (not compression or size == output) or not compressed and size ~= output then
                    return false
                end
                remaining, expanded = size, output
                header, offset = '', newline + 1
            end
            -- A very small packed block can represent a full read's worth
            -- of records. Finish at most one block's bytes per receive call.
            if decoded + expanded > M.SIZE then
                return function() return receive(bytes, offset) end
            end
            local count = math.min(remaining, #bytes - offset + 1)
            local chunk = bytes:sub(offset, offset + count - 1)
            offset, remaining = offset + count, remaining - count
            if remaining > 0 then
                if count > 0 then parts[#parts + 1] = chunk end
                return true
            end
            if #parts > 0 then
                parts[#parts + 1] = chunk
                chunk, parts = table.concat(parts), {}
            end
            if compressed then chunk = compression.decode(chunk, expanded) end
            if not chunk or #chunk ~= expanded or not consume(chunk) then return false end
            decoded, remaining = decoded + expanded, nil
        end
        return true
    end
    return receive, function() return remaining == nil and header == '' end
end

return M
