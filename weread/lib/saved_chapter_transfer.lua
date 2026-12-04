-- Transfer verified cache rows from the scanner without serializing a whole
-- catalog at once. Lengths preserve long titles and paths with line breaks.
local M = {}
local BLOCK_BYTES = 65536
local MAX_HEADER = 64
local MAX_INTEGER = 9007199254740991
local MAX_VERIFICATION = require('weread.lib.combined_chapter_health').MAX_BYTES

function M.write(result, send)
    if result.missing then return send('missing\n') end
    local parts, size = {}, 0
    local function append(bytes)
        local length = #bytes
        if length == 0 then return true end
        if size + length > BLOCK_BYTES and size > 0 then
            if not send(table.concat(parts)) then return false end
            parts, size = {}, 0
        end
        if length >= BLOCK_BYTES then return send(bytes) end
        parts[#parts + 1], size = bytes, size + length
        return true
    end
    for _, row in ipairs(result.rows) do
        local path = type(row.cached_path) == 'string' and row.cached_path or ''
        local stamp = row.retained_stamp or ''
        local header = ('%d %d %d %d %d%s\n'):format(#row.chapterUid, #row.title, #path, row.position or 0,
            row.checkpoint and 1 or 0, stamp~='' and ' '..#stamp or '')
        if not append(header) or not append(row.chapterUid) or not append(row.title) or not append(path) or not append(stamp) then
            return false
        end
    end
    if #result.rows>0 and result.revision and #result.revision==32 and result.revision:match('^%x+$')
        and not append(('catalog %s %d\n'):format(result.revision,result.edition or 0)) then return false end
    if result.suggested and not append(('suggest %d\n'):format(result.suggested)) then return false end
    local verification = result.verification
    if verification and (not append(('verify %d\n'):format(#verification)) or not append(verification)) then return false end
    return append('end\n') and send(table.concat(parts))
end

function M.reader()
    local rows, header = {}, ''
    local sizes, field, remaining, pieces, row, result, verifying, verification, suggested, revision, edition
    local names = {'chapterUid', 'title', 'cached_path', 'retained_stamp'}
    local function receive(bytes)
        local offset = 1
        while offset <= #bytes do
            if result then result = nil; return false end
            if not sizes then
                local newline = bytes:find('\n', offset, true)
                local last = newline and newline - 1 or #bytes
                if #header + last - offset + 1 > MAX_HEADER then return false end
                header = header .. bytes:sub(offset, last)
                if not newline then return true end
                offset = newline + 1
                local verification_length = tonumber(header:match('^verify (%d+)$'))
                local suggested_index = tonumber(header:match('^suggest (%d+)$'))
                local catalog, version = header:match('^catalog (%x+) (%d+)$')
                if header == 'end' then
                    result = {rows=rows,verification=verification,suggested=suggested,revision=revision,edition=edition}
                elseif header == 'missing' and #rows == 0 and not verification and not revision then
                    result = {missing=true}
                elseif catalog then
                    if #catalog~=32 or tonumber(version)>2147483647 or revision or suggested or verification or #rows==0 then return false end
                    revision,edition=catalog,tonumber(version)
                elseif suggested_index then
                    if suggested or verification or suggested_index<1 or suggested_index>#rows then return false end
                    suggested = suggested_index
                elseif verification_length then
                    if verification or verification_length < 1 or verification_length > MAX_VERIFICATION then return false end
                    sizes, remaining, pieces, verifying = {}, verification_length, {}, true
                else
                    if suggested or revision then return false end
                    local id, title, path, position, checkpoint = header:match('^(%d+) (%d+) (%d+) (%d+) ([01])$')
                    local stamp
                    if not id then
                        id, title, path, position, checkpoint, stamp = header:match('^(%d+) (%d+) (%d+) (%d+) ([01]) (%d+)$')
                    end
                    id, title, path, position = tonumber(id), tonumber(title), tonumber(path), tonumber(position)
                    stamp = tonumber(stamp)
                    if not id or id < 1 or id > 128 or title < 1 or title > MAX_INTEGER
                        or path > MAX_INTEGER or position > MAX_INTEGER or checkpoint=='1' and path>0
                        or stamp and (stamp<1 or stamp>128 or path<1 or path>4096) then return false end
                    sizes, field, remaining = {id, title, path, stamp}, 1, id
                    row = {position=position > 0 and position or nil,checkpoint=checkpoint=='1' or nil}
                    pieces = {}
                end
                header = ''
            else
                local length = math.min(remaining, #bytes - offset + 1)
                local piece = bytes:sub(offset, offset + length - 1)
                offset, remaining = offset + length, remaining - length
                if remaining > 0 then
                    pieces[#pieces + 1] = piece
                else
                    if #pieces > 0 then
                        pieces[#pieces + 1] = piece
                        piece = table.concat(pieces)
                        pieces = {}
                    end
                    if verifying then
                        verification, verifying, sizes = piece, nil, nil
                    else
                        if field==4 and not piece:match('^%-?%d+:%-?%d+:%-?%d+:%-?%d+:%-?%d+$') then return false end
                        row[names[field]] = piece
                        field = field + 1
                        remaining = sizes[field]
                        if not remaining or remaining == 0 then
                            rows[#rows + 1], sizes, row = row, nil, nil
                        end
                    end
                end
            end
        end
        return true
    end
    return receive, function(success) return success and result or nil end
end

return M
