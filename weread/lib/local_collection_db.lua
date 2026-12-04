-- Personal collections live outside evictable book caches. Use read-only lookups
-- until the first explicit write, and roll back if the selected account changes.
local Profile = require('weread.lib.official_gateway_profile')
local M = {}

function M.query(db, sql, values, collect)
    local stmt = db:prepare(sql)
    local ok, result = pcall(function()
        stmt:bind(unpack(values))
        if collect then
            local rows = {}
            for row in stmt:rows() do rows[#rows + 1] = row end
            return rows
        end
        return stmt:step()
    end)
    stmt:close()
    if not ok then error(result, 0) end
    return result
end

function M.directory(host)
    local path = host and host.settings and host.settings.data_dir
    if type(path) == 'string' and path ~= '' then return path end
end

-- As with local recovery copies, a missing file is empty. Other filesystem,
-- schema and SQLite errors leave the existing list untouched.
function M.access(host, expected_account, write, filename, schema, run)
    local dir = M.directory(host)
    if not dir then return nil, 'storage' end
    local function current()
        return M.directory(host) == dir and (expected_account == false or Profile.account(host) == expected_account)
    end
    if not current() then return nil, 'stale' end
    local db, transaction
    local ok, value, reason = pcall(function()
        local path = dir..'/'..filename
        local mode, _, errno = require('libs/libkoreader-lfs').symlinkattributes(path, 'mode')
        if not mode then
            if errno ~= 2 then return nil, 'storage' end
            if not write then return run(nil, dir) end
            local lease = require('weread.lib.file_lease').open(path, {create=true})
            if not lease then return nil, 'storage' end
            lease:release()
        elseif mode ~= 'file' then return nil, 'storage' end
        local sqlite = require('lua-ljsqlite3/init')
        db = write and sqlite.open(path) or sqlite.open(path, 'ro')
        db:set_busy_timeout(75)
        if write then
            db:exec('PRAGMA synchronous=FULL')
            db:exec('BEGIN IMMEDIATE')
            transaction = true
            db:exec(schema)
        end
        local result, why = run(db, dir)
        if not current() then return nil, 'stale' end
        if transaction and result then
            db:exec('COMMIT')
            transaction = false
        end
        return result, why
    end)
    if transaction then pcall(db.exec, db, 'ROLLBACK') end
    if db then pcall(db.close, db) end
    if ok then return value, reason end
    return nil, 'storage'
end

return M
