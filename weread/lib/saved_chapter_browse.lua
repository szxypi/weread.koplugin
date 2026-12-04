-- Keep a manual downloaded-chapter search with its verified catalog.
local Text = require('weread.lib.utf8_text')
local M = {}

local function entry_uid(entries, index)
    local entry = index and entries[index]
    return entry and entry.chapter_id
end

function M.position(entries, index)
    return {first=entry_uid(entries,index.first), focus=entry_uid(entries,index.focus)}
end

function M.resolve(entries, saved)
    if type(saved) ~= 'table' then return end
    local first, focus
    for i,entry in ipairs(entries) do
        local uid = entry.chapter_id
        if uid then
            if uid == saved.first then first=i end
            if uid == saved.focus then focus=i end
        end
    end
    if first or focus then return {first=first,focus=focus} end
end

local function same(left,right)
    return left==right or type(left)=='table' and type(right)=='table'
        and left.first==right.first and left.focus==right.focus
end

function M.open(host, source, revision, anchor, edition)
    local reader = source.reader
    if not revision or reader and (reader.adjacent or reader.earlier_version or reader.unavailable_chapter or reader.subtitle) then return end
    local db = host.library_db
    local id = require('weread.lib.read_access').display_book_id(source.book_id)
    local auth = host.settings:get_auth_scope()
    local account = db:accountKey()
    if not id or not auth or not account or revision~=db:getChapterCatalogRevision(id) then return end
    local key = 'saved_chapter_browse_v1:'..(reader and 'reader:' or 'detail:')..id
    local raw = db:getProfileState(key)
    local version = edition or 0
    if reader and reader.exact_version and reader.exact_version~=version then return end
    local origin = anchor and anchor.uid
    local state = type(raw)=='table' and raw.epoch==auth.epoch and raw.revision==revision
        and raw.version==version and raw.origin==origin and Text.valid(raw.query,1024,true) and raw or nil
    local function current()
        return source.current() and host.library_db==db and db:accountKey()==account
            and host.settings:auth_scope_matches(auth) and db:getChapterCatalogRevision(id)==revision
    end
    local function save(query, base, filtered)
        if not Text.valid(query,1024,true)
            or state and query==state.query and same(state.base,base) and same(state.filtered,filtered) then return end
        if not current() then return end
        local update = {revision=revision,epoch=auth.epoch,version=version,origin=origin,query=query,base=base,filtered=filtered}
        if db:compareProfileState(key,raw,update) then raw,state=update,update end
    end
    return state,save,current
end

return M
