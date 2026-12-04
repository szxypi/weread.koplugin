-- Identify a previously saved Skill cache independently of the older login.
-- The key is only used to derive the existing local cache's partition.
local Crypto = require('weread.lib.crypto')
local ServicePolicy = require('weread.lib.service_policy')
local M = {}
local identities = setmetatable({}, {__mode='k'})

function M.enabled(settings)
    return settings and type(settings.settings_file)=='string'
        and not ServicePolicy.allows_legacy(settings)
end

function M.identity(settings)
    if not M.enabled(settings) then return nil end
    local key=settings:get('api_key','')
    if not ServicePolicy.valid_api_key(key) then return nil end
    local cached=identities[settings]
    if not cached or cached.key~=key then
        cached={key=key,identity={account='skills-'..Crypto.sha256_hex('weread-library:skills\0'..key)}}
        identities[settings]=cached
    end
    return cached.identity
end

function M.library(host)
    local db=host.library_db
    return db and db.forOfficialProfile and db:forOfficialProfile() or db
end

function M.account(host)
    local db=M.library(host)
    return db and db:accountKey()
end

function M.owns_cache(host, account)
    local db = M.library(host)
    return db and db.official_profile ~= nil and db.official_profile == account
end

function M.book_link(book)
    for _,name in ipairs({'readerLink','deepLink'}) do
        local value=book[name]
        if type(value)=='string' and #value<=2048 and not value:find('[%z%c%s\\]')
            and value:match('^https://weread%.qq%.com/') then return value end
    end
end

return M
