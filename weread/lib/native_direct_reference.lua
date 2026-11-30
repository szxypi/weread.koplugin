-- Native chapter writes require independent native and Web verification.
-- The selection menu may use the pinned chapter's downloaded source;
-- online submission must independently verify it against the Web source.
local Access=require('weread.lib.native_read_access')
local Currentness=require('weread.lib.source_currentness')
local Cache=require('weread.lib.native_direct_cache')
local Path=require('weread.lib.native_direct_path')
local Position=require('weread.lib.native_direct_position')
local Reference=require('weread.lib.selection_reference')
local M={}
local function active(settings,native,web,current)
    local ok,value=pcall(current)
    return ok and value==true and Access.matches(settings,native) and Currentness.matches(settings,web)
end
local function verified(client,settings,entry,file,native,web,current,resolve_index)
    local raw,why,_,index,format=Position.verified_source(client,settings,entry,file,native,web,current,
        {allow_txt=true,resolve_index=resolve_index})
    return raw,why,format,index
end
local function remember(library,entry,raw,format)
    if library then
        -- Keep verified notes available when the reader goes offline after sending.
        pcall(function() require('weread.lib.native_direct_mark_source_store'):new(library):write(entry,raw,format) end)
    end
end
function M.capture(client,settings,entry,file,input,native,web,current,bookmark,library)
    if type(current)~='function' or not Path.contains(settings,file) or not active(settings,native,web,current) then return nil,'invalid' end
    local raw,why,format=verified(client,settings,entry,file,native,web,current)
    if not raw then return nil,why end
    local ref=bookmark and require('weread.lib.bookmark_reference') or Reference
    local row,reason=ref.capture_direct(input,entry,file,raw,format)
    if not active(settings,native,web,current) then return nil,'session_changed' end
    if row then remember(library,entry,raw,format) end
    if not active(settings,native,web,current) then return nil,'session_changed' end
    return row,reason
end
local function cached_source(library,pinned,file,live)
    if not live() then return nil,'session_changed' end
    local ok,raw,format=pcall(function() return require('weread.lib.native_direct_mark_source_store'):new(library):read(pinned) end)
    if not live() then return nil,'session_changed' end
    if not ok or not raw then
        ok,raw=pcall(Cache.read_raw_source,file,pinned)
        format='web_xhtml'
        if not ok or not raw then ok,raw=pcall(Cache.read_raw_source,file,pinned,'txt');format='web_txt' end
        if not live() then return nil,'session_changed' end
        if not ok or not raw then return nil,'offline_source_unavailable' end
    end
    return raw,nil,format
end
local function cached(settings,library,entry,file,scope)
    local function live() return settings:auth_scope_matches(scope) end
    if type(scope)~='table' or not Path.contains(settings,file) or not live() then return nil,'invalid' end
    local pinned=Cache.identify(settings,scope.vid,file,live)
    if type(pinned)~='table' or type(entry)~='table' then return nil,'source_changed' end
    for _,key in ipairs({'owner','book_id','chapter_uid','chapter_idx','book_version','key','copy','file_id','source_sha256'}) do
        if pinned[key]~=entry[key] then return nil,'source_changed' end
    end
    local raw,reason,format=cached_source(library,pinned,file,live)
    if reason~='offline_source_unavailable' then return raw,reason,format end
    raw,format=Cache.read_sibling_source(settings,scope.vid,pinned,live)
    if not live() then return nil,'session_changed' end
    if not raw then return nil,reason end
    local later=Cache.identify(settings,scope.vid,file,live)
    if not live() then return nil,'session_changed' end
    if not later or later.file_id~=pinned.file_id or later.source_sha256~=pinned.source_sha256 then
        return nil,'source_changed'
    end
    return raw,nil,format
end
function M.capture_cached(settings,library,entry,file,input,scope,bookmark)
    local raw,why,format=cached(settings,library,entry,file,scope)
    if not raw then return nil,why end
    local reference=bookmark and require('weread.lib.bookmark_reference') or Reference
    local row,reason=reference.capture_direct(input,entry,file,raw,format,true)
    if not settings:auth_scope_matches(scope) then return nil,'session_changed' end
    return row,reason
end
function M.capture_selection(client,settings,library,entry,file,input,scope,bookmark,online)
    local row,reason=M.capture_cached(settings,library,entry,file,input,scope,bookmark)
    if row or reason~='offline_source_unavailable' or not online or entry.chapter_idx==nil then return row,reason end
    local function live() return settings:auth_scope_matches(scope) end
    if not live() then return nil,'session_changed' end
    local native=Access.capture(settings)
    if not native or native.renewal_pending then return nil,'auth_expired' end
    local web=Currentness.capture(settings)
    if not web or not web.web or not web.web.cookies or web.web.cookies.wr_vid~=scope.vid then return nil,'web_expired' end
    return M.capture(client,settings,entry,file,input,native,web,live,bookmark,library)
end
function M.restore_cached(settings,library,entry,file,key,scope)
    local raw,why,format=cached(settings,library,entry,file,scope)
    if not raw then return nil,why end
    local row,reason=Reference.restore_direct(entry,file,key,raw,format,true)
    if not settings:auth_scope_matches(scope) then return nil,'session_changed' end
    return row,reason
end
-- A local draft can locate its original chapter without an open reader or
-- service credentials. The file receipt and raw source still have to match.
function M.restore_downloaded(settings,library,scope,book_id,key,origin)
    local selection=Reference.parse(key)
    local function live() return settings:auth_scope_matches(scope) end
    if not selection or type(scope)~='table' or not live() then return nil end
    local function matches(entry)
        return entry.source_sha256==selection.raw_sha256
            and (not origin or (entry.key~=origin.key or entry.copy~=origin.copy)
                and entry.chapter_idx==origin.chapter_idx and Cache.same_edition(origin,entry))
    end
    local entries=Cache.list(settings,scope.vid,book_id,live,selection.chapter_uid,origin and matches or nil)
    for _,entry in ipairs(entries or {}) do
        if not live() then return nil end
        if matches(entry) then
            local opened,pinned=Cache.open(settings,scope.vid,book_id,entry,live,true)
            if opened and pinned and matches(pinned) then
                local raw,_,format=cached_source(library,pinned,opened.path,live)
                local row=raw and Reference.restore_direct(pinned,opened.path,key,raw,format,true)
                if row and live() then return row,{path=opened.path,file_id=pinned.file_id,entry=pinned,file=opened} end
            end
        end
    end
end
function M.verify(client,settings,native,row,file,current,bookmark,draft,library)
    if type(current)~='function' or not Path.contains(settings,file) or type(native)~='table'
        or type(native.scope)~='table' or not Access.matches(settings,native) then return nil,'invalid' end
    local web=Currentness.capture(settings)
    if not web or not web.web or not web.web.cookies or web.web.cookies.wr_vid~=native.scope.vid then return nil,'web_expired' end
    local function live() return active(settings,native,web,current) end
    if not live() then return nil,'session_changed' end
    local entry=Cache.identify(settings,native.scope.vid,file,live)
    if not entry or not live() then return nil,'source_changed' end
    local resolve_index=draft and type(row)=='table' and row.chapterIdx==nil
    local raw,why,format,index=verified(client,settings,entry,file,native,web,live,resolve_index)
    if not raw then return nil,why end
    local ref=bookmark and require('weread.lib.bookmark_reference') or Reference
    local checked,reason=ref.verify_direct(row,entry,file,raw,format,resolve_index and index or nil)
    if not live() then return nil,'session_changed' end
    if checked then remember(library,entry,raw,format) end
    if not live() then return nil,'session_changed' end
    return checked,reason,entry.book_version,format
end
function M.restore(client,settings,entry,file,key,native,web,current,library)
    if type(current)~='function' or not Path.contains(settings,file) or not active(settings,native,web,current) then return nil,'invalid' end
    local raw,why,format=verified(client,settings,entry,file,native,web,current,type(entry)=='table' and entry.chapter_idx==nil)
    if not raw then return nil,why end
    local row,reason=Reference.restore_direct(entry,file,key,raw,format,true)
    if not active(settings,native,web,current) then return nil,'session_changed' end
    if row then remember(library,entry,raw,format) end
    if not active(settings,native,web,current) then return nil,'session_changed' end
    return row,reason
end
return M
