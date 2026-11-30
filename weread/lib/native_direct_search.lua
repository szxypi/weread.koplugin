-- Worker-only search of verified, account-bound native chapter EPUBs. The
-- generated XHTML has no Web position authority: anchors are local-only.
local Cache=require('weread.lib.native_direct_cache')
local Coordinates=require('weread.lib.source_coordinates')
local Crypto=require('weread.lib.crypto')
local Dom=require('weread.lib.source_dom')
local Protocol=require('weread.lib.protocol')
local NativeProtocol=require('weread.lib.native_position_protocol')
local Unicode=require('weread.lib.unicode_search')
local M={MAX_HITS=30,MAX_EXAMINED=100}

local function fold_ascii(value)
    return (value:gsub('[A-Z]',function(char) return string.char(char:byte()+32) end))
end
local function live(current)
    local ok,value=pcall(current)
    return ok and value==true
end

function M.valid_render_digest(value)
    return type(value)=='string' and #value==64 and value:match('^[a-f0-9]+$')~=nil
end

-- `from` is an original normalized UTF-8 byte offset, never a folded offset.
-- The caller must pin account, reader, and document through `current`.
local function scan(settings,account,entry,keyword,from,ignore_case,current,options,expected_file_id)
    local max_hits=options and options.max_hits
    local render_sha256=options and options.render_sha256
    if max_hits==nil then max_hits=M.MAX_HITS end
    if type(current)~='function' or type(account)~='string' or NativeProtocol.id(account)~=account
        or type(entry)~='table' or type(entry.book_id)~='string'
        or not Cache.valid_entry(entry,entry.book_id,account)
        or type(keyword)~='string' or #keyword<1 or #keyword>160
        or type(from)~='number' or from~=from or from%1~=0 or from<1 or from>Coordinates.MAX_BYTES*4+1
        or not NativeProtocol.integer(max_hits,1,M.MAX_HITS)
        or render_sha256~=nil and not M.valid_render_digest(render_sha256)
        or ignore_case~=nil and type(ignore_case)~='boolean' or not live(current) then return {error='invalid'} end
    local cache=options and options.cache or Cache
    local ok,result=pcall(function()
        local wanted=Dom.normalize(keyword)
        if type(wanted)~='string' or wanted=='' then return {error='invalid'} end
        local saved,raw,recheck=cache.open_search(settings,account,entry,current)
        if not saved or type(saved.file_id)~='string' or #saved.file_id~=64
            or not saved.file_id:match('^[a-f0-9]+$') or not live(current) then return {error='unavailable'} end
        if expected_file_id and saved.file_id~=expected_file_id then return {error='changed'} end
        if type(raw)~='string' or #raw>Coordinates.MAX_BYTES then return {error='unavailable'} end
        if render_sha256 and Crypto.sha256_hex(raw)~=render_sha256 then return {error='changed'} end
        local function finish(value)
            if not live(current) then return {error='cancelled'} end
            if recheck()~=true or not live(current) then return {error='unavailable'} end
            return value
        end
        local map=Coordinates.build(raw,{format='web_xhtml'})
        if not map then return {error='unavailable'} end
        if not live(current) then return {error='cancelled'} end
        local haystack,needle,at,resume=map.flat,wanted,from,from
        local unicode
        if ignore_case then
            if Unicode.available() and (haystack:find('[\128-\255]') or needle:find('[\128-\255]')) then
                local why
                unicode,why=Unicode.build(haystack,from,needle)
                if not unicode then return {error=why or 'unavailable'} end
                haystack,needle,at=unicode.text,unicode.needle,1
            else haystack,needle=fold_ascii(haystack),fold_ascii(needle) end
        end
        local hits,examined,unresolved={},0,0
        while #hits<max_hits and examined<M.MAX_EXAMINED do
            if not live(current) then return {error='cancelled'} end
            local first=haystack:find(needle,at,true)
            if not first then at=nil;break end
            examined=examined+1
            local source_first,exact=first,true
            if unicode then
                local size,starts
                source_first,size,starts=unicode.locate(first)
                local ending,_,_,ending_byte=unicode.locate(first+#needle-1)
                exact=source_first~=nil and size>0 and ending~=nil and starts and ending_byte==first+#needle-1
                resume=source_first and source_first+1 or resume
            else resume=first+1 end
            at=first+1
            if exact then
                if expected_file_id and source_first~=from then return {error='changed'} end
                local found,co=pcall(map._point,map,source_first)
                local anchor=found and (map:anchor(co,{segment_only=true}) or map:anchor(co))
                if anchor then
                    local hit={anchor=anchor,chapter_uid=entry.chapter_uid,file_id=saved.file_id,byte=source_first}
                    if expected_file_id then return finish({path=saved.path,hit=hit,file=saved}) end
                    hit.context=map:snippet(source_first,80) or Protocol.utf8_substr(map.flat:sub(source_first),80)
                    hits[#hits+1]=hit
                else unresolved=unresolved+1 end
            else unresolved=unresolved+1 end
        end
        if not live(current) then return {error='cancelled'} end
        if expected_file_id then return {error='changed'} end
        local next_byte=at and haystack:find(needle,at,true) and resume or nil
        return finish({hits=hits,next_byte=next_byte,complete=next_byte==nil,unresolved=unresolved,
            render_sha256=render_sha256 or (next_byte or #hits>0) and Crypto.sha256_hex(raw) or nil})
    end)
    return ok and result or {error='unavailable'}
end
function M.scan(settings,account,entry,keyword,from,ignore_case,current,options)
    return scan(settings,account,entry,keyword,from,ignore_case,current,options)
end

-- Recompute one selected match from its saved file and original byte offset.
function M.find_hit(settings,account,entry,keyword,selected,ignore_case,current,dependencies)
    if type(selected)~='table' or type(selected.file_id)~='string' or #selected.file_id~=64
        or not selected.file_id:match('^[a-f0-9]+$')
        or selected.render_sha256~=nil and not M.valid_render_digest(selected.render_sha256) then return {error='invalid'} end
    local options={cache=dependencies and dependencies.cache,max_hits=dependencies and dependencies.max_hits,
        render_sha256=selected.render_sha256 or dependencies and dependencies.render_sha256}
    return scan(settings,account,entry,keyword,selected.byte,ignore_case,current,options,selected.file_id)
end

function M.same_hit_copy(original,candidate)
    if candidate.book_id~=original.book_id or candidate.chapter_uid~=original.chapter_uid
        or candidate.book_version~=original.book_version or candidate.source_sha256~=original.source_sha256
        or candidate.text_digest~=original.text_digest then return false end
    local catalog=original.source_catalog_sha256 or original.catalog_sha256
    local other=candidate.source_catalog_sha256 or candidate.catalog_sha256
    if original.catalog_sha256 and original.catalog_sha256~=catalog
        or candidate.catalog_sha256 and candidate.catalog_sha256~=other then return false end
    if catalog and other then return catalog==other end
    return original.key==candidate.key
end

local function same_anchor(a,b)
    if type(a)~='table' or type(b)~='table' then return false end
    for _,key in ipairs({'co','text','point_offset','point_unit','basis'}) do if a[key]~=b[key] then return false end end
    return true
end

-- Resolve the exact hit, including its original rendered bytes, before
-- handing the chosen copy across the reader boundary.
function M.resolve_hit(settings,account,entry,keyword,hit,ignore_case,current,same_copy,dependencies)
    if type(entry)~='table' or type(hit)~='table' then return nil end
    local function find(candidate)
        local result=M.find_hit(settings,account,candidate,keyword,hit,ignore_case,current,dependencies)
        local found=result.hit
        if not found or found.byte~=hit.byte or found.file_id~=hit.file_id or not same_anchor(found.anchor,hit.anchor) then return nil end
        found.render_sha256=hit.render_sha256
        result.entry=candidate
        return result
    end
    local original=find(entry)
    if original or same_copy or not M.valid_render_digest(hit.render_sha256) or not live(current) then return original end
    local cache=dependencies and dependencies.cache or Cache
    local rows=cache.list(settings,account,entry.book_id,current,entry.chapter_uid,function(candidate)
        return (candidate.key~=entry.key or candidate.copy~=entry.copy) and M.same_hit_copy(entry,candidate)
    end)
    for _,candidate in ipairs(rows or {}) do
        if not live(current) then return nil end
        local result=find(candidate)
        if result then return result end
    end
end
return M
