local Text = require('weread.lib.utf8_text')
local M = {}
local manual_options = {cached=true, shelf_current=true, from_reader=true, reader_current=true, anchor=true}

function M.manual(options)
    if not options or options.cached ~= true then return false end
    for key in pairs(options) do
        if not manual_options[key] then return false end
    end
    return true
end

function M.copy_id(row)
    return row and row.key..':'..tostring(row.copy)
end

-- Called by the background cache inventory. Older or mixed editions have no
-- common verified catalog. In that case only the exact set of copies qualifies.
function M.edition(rows)
    if #rows == 0 then return end
    local first = rows[1]
    local digest = first.source_catalog_sha256 or first.catalog_sha256
    local same = digest ~= nil
    for _, row in ipairs(rows) do
        if row.book_version ~= first.book_version or (row.source_catalog_sha256 or row.catalog_sha256) ~= digest
            or row.catalog_sha256 and row.catalog_sha256 ~= digest then same = false; break end
    end
    if same then return tostring(first.book_version)..':'..digest end
    local ids = {}
    for i, row in ipairs(rows) do ids[i] = M.copy_id(row) end
    table.sort(ids)
    return 'copies:'..require('weread.lib.crypto').sha256_hex(table.concat(ids,'\n'))
end

local function same_position(a,b)
    return a==b or type(a)=='table' and type(b)=='table' and a.first==b.first and a.focus==b.focus
end

function M.open(db, ctx, edition, anchor)
    if type(edition)~='string' or #edition>80 or not db or not db.getProfileState or not db.compareProfileState
        or not ctx.account or db:accountKey()~=ctx.account then return end
    local key = 'native_saved_browse_v1:'..(anchor and 'reader:' or 'library:')..ctx.book.book_id
    local origin = M.copy_id(anchor)
    local raw = db:getProfileState(key)
    local saved = type(raw)=='table' and raw.epoch==ctx.scope.epoch and raw.edition==edition
        and raw.origin==origin and Text.valid(raw.query,1024,true) and raw or nil
    return saved, function(query, base, filtered)
        if not Text.valid(query,1024,true) or db:accountKey()~=ctx.account
            or saved and saved.query==query and same_position(saved.base,base) and same_position(saved.filtered,filtered) then return end
        local update={epoch=ctx.scope.epoch,edition=edition,origin=origin,query=query,base=base,filtered=filtered}
        if db:compareProfileState(key,raw,update) then raw,saved=update,update end
    end
end

return M
