-- A shelf snapshot travels as individual JSON records over the worker pipe.
-- Preserve the distinction between absent lists and known empty lists.
local M = {}
local lists = {b='books', a='archives', r='recent'}
local BLOCK_BYTES = 65536

function M.write(codec, snapshot, send)
    local parts, size = {}, 0
    local function append(bytes)
        if size > 0 and size + #bytes > BLOCK_BYTES then
            if not send(table.concat(parts)) then return false end
            parts, size = {}, 0
        end
        if #bytes >= BLOCK_BYTES then return send(bytes) end
        parts[#parts + 1], size = bytes, size + #bytes
        return true
    end
    local counts = {}
    for key, name in pairs(lists) do
        if snapshot[name] then counts[key] = #snapshot[name] end
    end
    local header = {account=snapshot.account,preferences=snapshot.preferences,
        recent_limit=snapshot.recent_limit,counts=counts}
    if not append('h' .. codec:json_encode(header) .. '\n') then return false end
    for key, name in pairs(lists) do
        for _, entry in ipairs(snapshot[name] or {}) do
            if not append(key .. codec:json_encode(entry) .. '\n') then return false end
        end
    end
    return append('end\n') and send(table.concat(parts))
end

function M.reader(codec, account)
    local fragments, snapshot, counts = {}, nil, nil
    local finished = false
    local function frame(line)
        if line == 'end' then
            if not snapshot then return false end
            for key, count in pairs(counts) do
                if #snapshot[lists[key]] ~= count then return false end
            end
            finished = true
            return true
        end
        local key = line:sub(1, 1)
        if not snapshot then
            if key ~= 'h' then return false end
            local value = codec:json_decode(line:sub(2))
            if type(value) ~= 'table' or value.account ~= account or type(value.counts) ~= 'table' then
                return false
            end
            counts = value.counts
            snapshot = {account=account, preferences=value.preferences, recent_limit=value.recent_limit}
            for name, count in pairs(counts) do
                if not lists[name] or type(count) ~= 'number' or count < 0 or count % 1 ~= 0 then return false end
                snapshot[lists[name]] = {}
            end
        else
            local entries = lists[key] and snapshot[lists[key]]
            if not entries or #entries >= counts[key] then return false end
            local value = codec:json_decode(line:sub(2))
            if value == nil or key ~= 'a' and type(value) ~= 'table' then return false end
            entries[#entries + 1] = value
        end
        return true
    end
    local function receive(bytes)
        local offset = 1
        while offset <= #bytes do
            if finished then finished = false; return false end
            local newline = bytes:find('\n', offset, true)
            if not newline then
                fragments[#fragments + 1] = bytes:sub(offset)
                return true
            end
            local line = bytes:sub(offset, newline - 1)
            if #fragments > 0 then
                fragments[#fragments + 1] = line
                line, fragments = table.concat(fragments), {}
            end
            if not frame(line) then return false end
            offset = newline + 1
        end
        return true
    end
    return receive, function(success) return success and finished and snapshot or nil end
end

return M
