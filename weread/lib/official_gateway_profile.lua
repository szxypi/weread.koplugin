-- A Skill key identifies its own local cache. The service does not return a
-- verified account ID that can associate the key with an older login.
local Crypto = require('weread.lib.crypto')
local M = {}
local identities = setmetatable({}, {__mode='k'})

function M.enabled(settings)
    return settings and type(settings.settings_file)=='string'
        and not require('weread.lib.service_policy').allows_legacy(settings)
end

function M.identity(settings)
    if not M.enabled(settings) then return nil end
    local key=settings:get('api_key','')
    if not require('weread.lib.service_policy').valid_api_key(key) then return nil end
    local identity=identities[settings]
    if not identity or identity.key~=key then
        identity={key=key,account='skills-'..Crypto.sha256_hex('weread-library:skills\0'..key)}
        identities[settings]=identity
    end
    return identity
end

function M.capture(settings)
    local identity=M.identity(settings)
    if not identity then return nil end
    local ok,data=pcall(dofile,settings.settings_file)
    if not ok or type(data)~='table' or data.api_key~=identity.key
        or (data.auth_epoch or 0)~=settings:get('auth_epoch',0) then return nil end
    return identity
end

function M.library(host)
    local db=host.library_db
    return db and db.forOfficialProfile and db:forOfficialProfile() or db
end

function M.account(host)
    local db=M.library(host)
    return db and db:accountKey()
end

function M.book_link(book)
    for _,name in ipairs({'readerLink','deepLink'}) do
        local value=book[name]
        if type(value)=='string' and #value<=2048 and not value:find('[%z%c%s\\]')
            and value:match('^https://weread%.qq%.com/') then return value end
    end
end

return M
