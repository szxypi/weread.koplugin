-- Cache access has no authorization or network path. Restored batches never
-- carry source revisions or native recommendation session IDs into requests.
local Cache=require('weread.lib.discovery_cache')
local OfficialProfile=require('weread.lib.official_gateway_profile')
local _=require('weread.lib.plugin_util').tr
local M={SAVED_BOOK_LIMIT=100}
local function store(host,account)
    if account then return Cache:new(OfficialProfile.library(host),host.client) end
    return require('weread.lib.public_discovery_cache'):new(host.settings,host.client)
end
function M.read(host,query,cursor,continuation)
    if not host.library_db then return nil end
    local account=OfficialProfile.account(host)
    if continuation and continuation.account~=account then return nil end
    local category=account and query and query.kind=='category'
    local shared=category and continuation and continuation._shared_public_category
    local ok,value,from_public=pcall(function()
        if not shared then
            local resolve_public=account and not query and cursor==nil and function(key,generation,batch)
                local restored=store(host):read_reference(key,generation,batch)
                if restored then restored._shared_public_category=true end
                return restored
            end
            local own=store(host,account):read(query,cursor,resolve_public)
            if own or not (category and cursor==0 and not continuation) then return own end
        end
        return store(host):read(query,cursor),true
    end)
    if not ok or not value or account~=OfficialProfile.account(host)
        or query and query.public_only and value.source_kind~='public' then return nil end
    if continuation then
        -- A row's serial can change as more batches are saved. Only a new
        -- generation replaces the list that the current page is browsing.
        local prior,ref=continuation._cache_view,value._cache_view
        if not prior or not ref or prior.key~=ref.key or prior.generation~=ref.generation
            or continuation.source_kind~=value.source_kind then return nil end
    end
    if from_public then value._shared_public_category=true end
    value.account=account
    return value
end
function M.open(host,query,cursor,origin,continuation,batch_direction)
    local value=M.read(host,query,cursor,continuation)
    if not value then return false end
    require('weread.ui.bookstore_navigation').show(host,value,origin,continuation,batch_direction)
    return true
end

function M.search_books(host,keyword,cursor)
    local Search=require('weread.lib.shelf_search')
    if type(keyword)~='string' then return end
    local needle=Search.prepare(keyword)
    local limit=M.SAVED_BOOK_LIMIT
    if cursor and type(cursor)~='table' then return end
    local offset=cursor and cursor.offset or 0
    if cursor and (type(offset)~='number' or offset<limit or offset%limit~=0
        or type(cursor.prefix)~='string' or #cursor.prefix~=64) then return end
    local terms,fold=Search.terms(needle),Search.cached_fold()
    local account=OfficialProfile.account(host)
    local result={account=account,books={}}
    local seen,prefix={},{}
    local Protocol=require('weread.lib.protocol')
    -- Keep the cache's original ordering and reject a continuation if an
    -- intervening refresh changed the already visited matching IDs.
    local function seal()
        return require('weread.lib.crypto').sha256_hex((needle or '')..'\0'..table.concat(prefix,'\0'))
    end
    local function collect(book)
        local id=book.bookId
        if seen[id] or Protocol.is_mp_book(id) or not Search.matches(book,needle,terms,fold) then return end
        if #result.books==limit then
            result.next_cursor={offset=#prefix,prefix=seal()}
            return false
        end
        seen[id]=true
        prefix[#prefix+1]=id
        if #prefix==offset and seal()~=cursor.prefix then
            result.changed=true
            return false
        end
        if #prefix>offset then result.books[#result.books+1]=book end
    end
    if account and not store(host,account):visit_saved_books(collect) then return end
    if not result.changed and not result.next_cursor and not store(host):visit_saved_books(collect) then return end
    if offset>0 and #result.books==0 then result.changed=true end
    if account==OfficialProfile.account(host) then return result end
end
function M.save(host,state,previous,continuation)
    -- Guest search terms are not written to the shared public category cache.
    if state.kind=='search' and state.source_kind=='public' and not OfficialProfile.account(host) then return false end
    local ok,generation,reference=pcall(function()
        local account=OfficialProfile.account(host)
        if state.account~=account then return nil end
        return store(host,account):write(state,previous,continuation)
    end)
    if ok and generation then state._cache_generation=generation;state._cache_view=reference;return true end
    if host.showTransientInfo then host:showTransientInfo(_('Could not save books for offline use. The current list is still available.'),3) end
    return false
end
function M.remember(host,state,position)
    if not state._cache_view or state.account~=OfficialProfile.account(host)
        or state._shared_public_category and not state.account then return false end
    local ok,saved=pcall(function() return store(host,state.account):remember(state,position,state._shared_public_category) end)
    return ok and saved==true
end
return M
