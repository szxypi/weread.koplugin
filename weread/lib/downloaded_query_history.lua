-- Queries from the downloaded chapter reader belong to its local library.
local Text = require('weread.lib.utf8_text')
local M = { LIMIT = 12, KEY = 'downloaded_chapter_queries_v1' }

local function valid_query(keyword, ignore_case)
    return type(ignore_case) == 'boolean' and Text.valid(keyword, 160)
        and (require('weread.lib.source_dom').normalize(keyword) or '') ~= ''
end

local function valid(state)
    if type(state) ~= 'table' or state.schema ~= 1 or type(state.entries) ~= 'table' then return false end
    local length = #state.entries
    if length > M.LIMIT then return false end
    local count = 0
    for index, entry in pairs(state.entries) do
        if type(index) ~= 'number' or index < 1 or index > length or index % 1 ~= 0
            or type(entry) ~= 'table' or not valid_query(entry.keyword, entry.ignore_case) then return false end
        count = count + 1
    end
    return count == length
end

function M.available(db, account)
    return account and db and db.getProfileState and db.compareProfileState and db:accountKey() == account
end

function M.read(db, account)
    if not M.available(db, account) then return end
    local ok, state = pcall(db.getProfileState, db, M.KEY)
    if ok and db:accountKey() == account and (state == nil or valid(state)) then
        return state and state.entries or {}, state
    end
end

local function save(db, account, original, entries)
    if not M.available(db, account) then return false end
    local ok, saved = pcall(db.compareProfileState, db, M.KEY, original, { schema = 1, entries = entries })
    return ok and saved == true and db:accountKey() == account
end

function M.record(db, account, keyword, ignore_case)
    if not M.available(db, account) or not valid_query(keyword, ignore_case) then return false end
    for _attempt = 1, 2 do
        local before, original = M.read(db, account)
        if not before then return false end
        if before[1] and before[1].keyword == keyword and before[1].ignore_case == ignore_case then return true end
        local after = {{ keyword = keyword, ignore_case = ignore_case }}
        for _, entry in ipairs(before) do
            if (entry.keyword ~= keyword or entry.ignore_case ~= ignore_case) and #after < M.LIMIT then
                after[#after + 1] = entry
            end
        end
        if save(db, account, original, after) then return true end
    end
    return false
end

function M.remove(db, account, original, index)
    if not valid(original) or index and not original.entries[index] then return false end
    local after = {}
    if index then
        for i, entry in ipairs(original.entries) do
            if i ~= index then after[#after + 1] = entry end
        end
    end
    return save(db, account, original, after)
end

return M
