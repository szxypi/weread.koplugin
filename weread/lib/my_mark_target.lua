-- Own highlight range -> verified local source target. Python first verified
-- all 52 real ranges across five chapters; raw runes and progress units differ.
-- No networking, persistence, reader movement or permission for cloud writes.
local Coordinates=require('weread.lib.source_coordinates')
local Raw=require('weread.lib.annotation_source')
local Dom=require('weread.lib.source_dom')
local Data=require('weread.lib.my_cloud_marks')
local Access=require('weread.lib.read_access')
local Crypto=require('weread.lib.crypto')
local Protocol=require('weread.lib.protocol')
local M={}
local function fail(reason) error('my_mark_target/'..reason,0) end
local function integer(value,max) return type(value)=='number' and value>=0 and value%1==0 and value<=max end
local function chars(value) return value:gmatch('()([%z\1-\127\194-\244][\128-\191]*)') end
local function trim(value)
    local first,last
    for at,char in chars(value) do
        if Dom.normalize(char)~='' then first=first or at;last=at+#char-1 end
    end
    return first and value:sub(first,last) or ''
end
local function count(value)
    local n=0;for _at,_char in chars(value) do n=n+1 end;return n
end
-- Both scalar and UTF-16 ranges have been observed for imported TXT. Return
-- scalar boundaries only when each UTF-16 endpoint is a whole code point.
local function utf16_span(text,first,last)
    local units,runes,a,b=0,0,nil,nil
    for _at,char in chars(text) do
        if units==first then a=runes end
        if units==last then b=runes end
        units=units+(#char==4 and 2 or 1);runes=runes+1
    end
    if units==first then a=runes end
    if units==last then b=runes end
    if a and b and a<b then return a,b end
end
-- Cheap menu eligibility only. Parsing, quotation verification and source
-- conversion remain in the independent worker, including for very long text.
local function chapter_id(row,search)
    if type(row)~='table' then return nil end
    local value=row.chapterUid
    if integer(value,2147483647) and value>0 then return tostring(value) end
    if search and type(value)=='string' then return Data.id(value) end
end
local function can_locate(row,search)
    if type(row)~='table' or row.type~=1 or not chapter_id(row,search)
        or type(row.markText)~='string' or row.markText=='' or #row.markText>131072 or type(row.range)~='string' then return false end
    local first,last=row.range:match('^(%d+)%-(%d+)$')
    return first~=nil and #first<=10 and #last<=10 and tonumber(first)<tonumber(last) and tonumber(last)<=2147483647
end
function M.can_locate(row) return can_locate(row,false) end
function M.can_locate_search(row) return can_locate(row,true) end
local function project(raw,book,chapter,row,search,format)
    local ok,value=pcall(function()
        format=format or 'web_xhtml'
        if format~='web_xhtml' and format~='web_txt' then fail('source_unsupported') end
        if not Data.display_id(book) or not Data.id(chapter) or type(row)~='table' or row.type~=1
            or chapter_id(row,search)~=chapter
            or row.bookId~=nil and tostring(row.bookId)~=book then fail('scope') end
        local quote=row.markText
        local controls=format=='web_txt' and '[%z\1-\8\11\12\14-\31\127]' or '[%z\1-\8\11-\31\127]'
        if type(quote)~='string' or #quote>131072 or quote:find(controls) then fail('quote') end
        local needle=Dom.normalize(quote)
        if not needle or needle=='' then fail('quote') end
        local first,last
        if type(row.range)=='string' then first,last=row.range:match('^(%d+)%-(%d+)$') end
        if not first or #first>10 or #last>10 then fail('range') end
        first,last=tonumber(first),tonumber(last)
        if not first or not last or first>=last or last>2147483647 then fail('range') end
        local map=Coordinates.build(raw,{format=format,allow_multiple_bodies=true})
        if not map then fail('source_unsupported') end
        local source=raw:gsub('^\239\187\191','');local length=count(source)
        local spans=format=='web_txt' and Raw.plain(raw) or Raw.index(raw,{body_only=true})
        local candidates={}
        local function add_candidate(a,b)
            if a and b and a<b and b<=length and trim(Raw.quote(spans,tostring(a)..'-'..tostring(b)))==trim(quote) then
                for _i,prior in ipairs(candidates) do if prior[1]==a and prior[2]==b then return end end
                candidates[#candidates+1]={a,b}
            end
        end
        add_candidate(first,last)
        if format=='web_txt' then
            local a,b=utf16_span(source,first,last);add_candidate(a,b)
        end
        if #candidates~=1 then fail(#candidates==0 and 'quote_changed' or 'ambiguous') end
        first,last=candidates[1][1],candidates[1][2]
        local selected=Protocol.utf8_substr(needle,1024)
        local long=count(needle)>1024
        local points={}
        local function attempt(before,after)
            local prefix=assert(Dom.normalize(before));local suffix=assert(Dom.normalize(after))
            local candidate=prefix..selected..suffix
            local found=map:locate(candidate)
            if not found then return end
            local start=found.first+#prefix
            if map.flat:sub(start,start+#needle-1)~=needle then return end
            local point=map:locate_point(candidate,count(prefix))
            if point then points[point.co]=true end
        end
        attempt('','')
        for _i,width in ipairs({24,48,96,192}) do
            local before=first>0 and Raw.quote(spans,tostring(math.max(0,first-width))..'-'..tostring(first)) or ''
            local after=last<length and not long and Raw.quote(spans,tostring(last)..'-'..tostring(math.min(length,last+width))) or ''
            attempt(before,after);attempt('',after);attempt(before,'')
        end
        local offset,n=nil,0
        for candidate in pairs(points) do offset=candidate;n=n+1 end
        if n~=1 then fail(n==0 and 'unmatched' or 'ambiguous') end
        -- Refuse overlapping source coordinates or entity interiors before
        -- the later archive and native DOM binding can receive a target.
        local anchor=map:anchor(offset,{segment_only=true}) or map:anchor(offset)
        if not anchor then fail('boundary') end
        return {book_id=book,chapter_uid=chapter,chapter_offset=offset,raw_sha256=Crypto.sha256_hex(raw),
            raw_bytes=#raw,basis=format=='web_txt' and 'raw_txt_utf16' or 'filtered_xhtml_utf16',upload_verified=false}
    end)
    if ok then return value end
    return nil,type(value)=='string' and value:match('^my_mark_target/[a-z_]+$') and value or 'my_mark_target/unavailable'
end
function M.project(raw,book,chapter,row,format) return project(raw,book,chapter,row,false,format) end
function M.project_search(raw,book,chapter,row,format) return project(raw,book,chapter,row,true,format) end
-- Independent worker-only archive reads. No raw text or path from the mark
-- becomes a filename; candidates come from the reader and this book's cache.
local function bind_file(file,book,row,request_id,read_archive,projection,search)
    local ok,value=pcall(function()
        if type(file)~='string' or file=='' or #file>4096 or file:find('[%z%c]')
            or not Data.display_id(book)
            or type(row)~='table' or not chapter_id(row,search) then fail('scope') end
        local uid=chapter_id(row,search)
        local Source=require('weread.lib.position_source')
        local Identity=require('weread.lib.book_file_identity')
        local read=read_archive or require('weread.lib.source_archive').read
        local path=Source.meta_path(uid)
        local members=read(file,{[Identity.PATH]=Identity.MAX_BYTES,[path]=Source.MAX_META_BYTES})
        local identity=members and Identity.decode(members[Identity.PATH])
        local metadata=members and members[path]
        local record=Source.decode_metadata(metadata)
        if not identity or identity.book_id~=book or not record or record.book_id~=book
            or record.chapter_uid~=uid or record.file_id~=identity.file_id
            or record.format~='web_xhtml' and record.format~='web_txt' then fail('source_changed') end
        local raw_path=Source.raw_path(record.raw_sha256)
        local data=read(file,{[raw_path]=Source.MAX_BYTES,[record.render_path]=Source.MAX_RENDERED_BYTES})
        local verified=Source.verify_snapshot({metadata=metadata,identity=identity,book_id=book,chapter_uid=uid,
            raw=data and data[raw_path],rendered=data and data[record.render_path]})
        if not verified then fail('source_changed') end
        local remote,reason=(projection or (search and M.project_search or M.project))(verified.raw,book,uid,row,record.format)
        if not remote then error(reason,0) end
        local bound=require('weread.lib.source_cloud').bind({file=file,identity=identity,book_id=book,request_id=request_id},remote,read)
        if not bound.position or bound.metadata~=metadata then fail('source_changed') end
        bound.file,bound.identity=file,identity
        return bound
    end)
    if ok then return value end
    return {error=type(value)=='string' and value:match('^my_mark_target/[a-z_]+$') and value or 'my_mark_target/unavailable',request_id=request_id}
end
function M.bind_file(file,book,row,request_id,read_archive,projection)
    return bind_file(file,book,row,request_id,read_archive,projection,false)
end
function M.bind_search_file(file,book,row,request_id,read_archive,projection)
    return bind_file(file,book,row,request_id,read_archive,projection,true)
end
local MAX_RETAINED_CHOICES=12
local function resolve_retained(book,uid,seen,bind,request_id)
    if type(book.annotation_documents)~='table' then return end
    local Claims=require('weread.lib.chapter_cache_claim')
    local mapped_files={}
    for _key,file in pairs(type(book.cached_chapters)=='table' and book.cached_chapters or {}) do
        if type(file)=='string' then mapped_files[file]=true end
    end
    local candidates={}
    for file in pairs(book.annotation_documents) do
        if type(file)=='string' and not seen[file] and not mapped_files[file] and Claims.retained_single(book,file)==uid then
            candidates[#candidates+1]=file
        end
    end
    table.sort(candidates)
    local match,ambiguous,overflow
    local choices={}
    for _i,file in ipairs(candidates) do
        local value=bind(file,true)
        local position=value.position
        if position then
            if #choices<MAX_RETAINED_CHOICES then
                choices[#choices+1]={file=file,position=position}
            else
                overflow=true
            end
            if not match then
                match=value
            elseif match.position.raw_sha256~=position.raw_sha256 or match.position.basis~=position.basis
                or match.position.chapter_offset~=position.chapter_offset then
                ambiguous=true
            end
            if ambiguous and overflow then return {error='my_mark_target/ambiguous_retained_source',request_id=request_id} end
        end
    end
    if ambiguous then
        return {error='my_mark_target/ambiguous_retained_source',retained_choices=choices,request_id=request_id}
    end
    return match
end
local function resolve(book,current_file,row,request_id,read_archive,projection,search)
    if type(book)~='table' then return {error='my_mark_target/scope',request_id=request_id} end
    local raw_id=tostring(book.book_id or book.bookId or '')
    local id=Data.display_id(raw_id)
    local uid=chapter_id(row,search)
    if not id or not uid then return {error='my_mark_target/scope',request_id=request_id} end
    local seen={}
    local reason='my_mark_target/source_unavailable'
    local mapped,alternate=Access.cached_chapter_candidates(book.cached_chapters,uid)
    local allow_retained=row.type~=0 or require('weread.lib.bookmark_point').can_locate(row,true)
    local function bind(file,retained)
        if retained and not allow_retained then return {error='my_mark_target/source_unavailable'} end
        local value=bind_file(file,id,row,request_id,read_archive,projection,search)
        if value.position and retained then
            if value.identity.chapter_count~=1 then return {error='my_mark_target/source_changed'} end
            value.retained=true
        end
        return value
    end
    for _i,file in ipairs({current_file or false,mapped or false,
        book.cached_full_book or false,book.cached_file or false,alternate or false}) do
        if type(file)=='string' and not seen[file] then
            local retained=file~=mapped and file~=alternate and file~=book.cached_full_book and book.annotation_documents
                and require('weread.lib.chapter_cache_claim').retained_single(book,file)==uid
            if not retained or file==current_file then
                seen[file]=true
                local value=bind(file,retained)
                if value.position then return value end
                reason=value.error
            end
        end
    end
    return allow_retained and resolve_retained(book,uid,seen,bind,request_id) or {error=reason,request_id=request_id}
end
function M.resolve(book,current_file,row,request_id,read_archive,projection)
    return resolve(book,current_file,row,request_id,read_archive,projection,false)
end
function M.resolve_search(book,current_file,row,request_id,read_archive,projection)
    return resolve(book,current_file,row,request_id,read_archive,projection,true)
end
return M
