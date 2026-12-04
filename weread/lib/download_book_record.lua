local ReadAccess = require('weread.lib.read_access')
local M = {}

function M.owner(record)
    if not record then return end
    if record._library_account_key ~= nil then return record._library_account_key end
    return record.home_recent_account or record.recent_read_account
end

function M.load(host, id)
    local record, conflict = ReadAccess.load_cached_book(host.settings, id)
    local account = host.library_db and host.library_db:accountKey()
    if not record or not account then return nil, conflict end
    local owner = M.owner(record)
    -- A shelf match can recover an old download without any owner metadata.
    if owner == account or owner == nil and host.library_db:getShelfEntry(id) then return record end
end

return M
