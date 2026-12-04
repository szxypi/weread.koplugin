-- Bounded, worker-only search over source snapshots in downloaded EPUBs.
-- Search candidates are local only; clicking one rechecks its archive and
-- source anchor before any reader movement, and never grants sync authority.
local Access=require('weread.lib.read_access')
local Archive=require('weread.lib.source_archive')
local Catalog=require('weread.lib.chapter_catalog')
local Coordinates=require('weread.lib.source_coordinates')
local Dom=require('weread.lib.source_dom')
local Identity=require('weread.lib.book_file_identity')
local Protocol=require('weread.lib.protocol')
local Source=require('weread.lib.position_source')
local Crypto=require('weread.lib.crypto')
local UnicodeSearch=require('weread.lib.unicode_search')
local M={MAX_HITS=30,MAX_EXAMINED=100,MAX_PATHS=5,MAX_ARCHIVE_BATCH=math.floor((Archive.MAX_BATCH_MEMBERS-1)/4)}
M.unicode_casefold_available=UnicodeSearch.available
M.ARCHIVE_PREFETCH_BYTES=Archive.MAX_BATCH_BYTES-Identity.MAX_BYTES

-- ASCII case folding preserves UTF-8 byte offsets; the original text remains
-- the source of the displayed context and of every navigation anchor.
local function fold_ascii(value)
    return (value:gsub('[A-Z]',function(char) return string.char(char:byte()+32) end))
end

function M.valid_path(value)
    return type(value)=='string' and value~='' and #value<=4096 and not value:find('[%z%c]')
end

function M.valid_capture_id(value)
    return type(value)=='string' and #value==64 and value:match('^[0-9a-f]+$')~=nil
end

function M.valid_retained(value)
    return type(value)=='table' and M.valid_path(value.path) and type(value.version)=='number'
        and Identity.version(value.version)>0
end

function M.valid_checkpoint(value)
    return type(value)=='table' and (value.kind=='standard' or value.kind=='selected')
        and type(value.revision)=='string' and #value.revision==32 and value.revision:match('^[0-9a-f]+$')~=nil
        and (value.slot==nil or M.valid_capture_id(value.slot))
        and (value.previous_version==nil or value.slot~=nil and type(value.previous_version)=='number'
            and Identity.version(value.previous_version)>0)
        and type(value.index)=='number' and value.index%1==0 and value.index>=1 and value.index<=Catalog.MAX_CHAPTERS
end

-- Read only members named by independently decoded metadata; a matching raw
-- hash alone is not enough if the rendered chapter or archive identity changed.
local function read_snapshot(file,book,uid,read_archive,with_metadata_hash)
    if not M.valid_path(file) or not Access.display_book_id(book) or not Access.book_id(uid) then return nil end
    local read=read_archive or Archive.read
    local ok,value=pcall(function()
        local meta_path=Source.meta_path(uid)
        local head=read(file,{[Identity.PATH]=Identity.MAX_BYTES,[meta_path]=Source.MAX_META_BYTES})
        local identity=head and Identity.decode(head[Identity.PATH])
        local metadata=head and head[meta_path]
        local verified=Source.verify_snapshot({metadata=metadata,identity=identity,book_id=book,chapter_uid=uid},
            function(render_path,raw_hash)
                local raw_path=Source.raw_path(raw_hash)
                local alias=Source.path_meta_path(render_path)
                local members=read(file,{[raw_path]=Source.MAX_BYTES,[render_path]=Source.MAX_RENDERED_BYTES,
                    [alias]=Source.MAX_META_BYTES})
                if members and members[alias]==metadata then return members[raw_path],members[render_path] end
            end)
        if not verified then return nil end
        local snapshot={identity=identity,metadata=metadata,record=verified}
        if with_metadata_hash then snapshot.metadata_hash=Crypto.sha256_hex(metadata) end
        return snapshot
    end)
    return ok and value or nil
end

function M.snapshot(file,book,uid,read_archive)
    return read_snapshot(file,book,uid,read_archive,true)
end

-- Keep published single chapters discoverable after their temporary download
-- has been discarded. An edition can have both published and staged text.
function M.earlier_chapters(book,id,checkpoints,previous_version)
    local earlier,by_uid=checkpoints or {},{}
    for _,entry in ipairs(earlier) do
        entry.previous_version,entry.paths=entry.checkpoint.previous_version,{}
        local uid=entry.uid
        by_uid[uid]=by_uid[uid] or {}
        by_uid[uid][entry.previous_version]=entry
    end
    local version=Identity.version(book.bookVersion)
    if version==0 then return earlier end
    local documents=type(book.annotation_documents)=='table' and book.annotation_documents or {}
    local Claims=require('weread.lib.chapter_cache_claim')
    local fs=require('libs/libkoreader-lfs')
    local paths,claims,seen={},{},{}
    local function add(path,uid)
        if not uid or seen[path] or fs.symlinkattributes(path,'mode')~='file' then return true end
        if #paths==Catalog.MAX_CHAPTERS then earlier.incomplete=true;return false end
        seen[path]=true
        paths[#paths+1]={uid=uid,path=path}
        return true
    end
    for path in pairs(documents) do
        local uid=M.valid_path(path) and Claims.retained_uid(book,path,claims)
        if not add(path,uid) then break end
    end
    if previous_version and not earlier.incomplete and type(book.cached_chapters)=='table' then
        -- The current directory may already know a newer edition while the
        -- single-chapter files are still mapped to their saved edition.
        for key,path in pairs(book.cached_chapters) do
            local uid=Access.book_id(key)
            if uid and M.valid_path(path) and path~=book.cached_full_book and not Claims.shared(book,path,claims)
                and not add(path,uid) then break end
        end
    end
    table.sort(paths,function(a,b) return a.path<b.path end)
    for _,copy in ipairs(paths) do
        local uid,path=copy.uid,copy.path
        local meta=Source.meta_path(uid)
        local head=Archive.read(path,{[Identity.PATH]=Identity.MAX_BYTES,[meta]=Source.MAX_META_BYTES})
        local identity=head and Identity.decode(head[Identity.PATH])
        local record=identity and Source.decode_metadata(head[meta])
        local old=identity and identity.book_version
        if old and old>0 and old<version and (not previous_version or old==previous_version)
            and identity.book_id==id and identity.chapter_count==1
            and record and record.book_id==id and record.chapter_uid==uid and record.book_version==old
            and record.file_id==identity.file_id and record.render_path=='OEBPS/text/chapter.xhtml' then
            by_uid[uid]=by_uid[uid] or {}
            local entry=by_uid[uid][old]
            if not entry then
                if #earlier==Catalog.MAX_CHAPTERS then earlier.incomplete=true;break end
                local descriptor=documents[path]
                local chapter=type(descriptor)=='table' and type(descriptor.chapters)=='table' and descriptor.chapters[1]
                local title=type(chapter)=='table' and chapter.title
                if type(title)~='string' or title=='' or #title>2048 or title:find('[%z%c]') then
                    title=require('weread.lib.i18n').tr('Chapter')..' '..uid
                end
                entry={uid=uid,title=title,previous_version=old,paths={}}
                by_uid[uid][old]=entry
                earlier[#earlier+1]=entry
            end
            if #entry.paths<M.MAX_PATHS then entry.paths[#entry.paths+1]=path
            else earlier.incomplete=true end
        end
    end
    return earlier
end

-- A full EPUB retains sealed UID-to-render-path metadata even when the
-- external catalog and all single-chapter mappings are gone. This is only a
-- discovery list: each chapter is independently verified before searching.
function M.discover(input,read_archive,list_metadata)
    local ok,result=pcall(function()
        if type(input)~='table' or type(input.book)~='string' or not Access.display_book_id(input.book)
            or not M.valid_path(input.file) then return {error='invalid'} end
        local read_together=not read_archive and not list_metadata
        local identity
        if not read_together then
            local read=read_archive or Archive.read
            local head=read(input.file,{[Identity.PATH]=Identity.MAX_BYTES})
            identity=head and Identity.decode(head[Identity.PATH])
            if not identity or identity.book_id~=input.book then return {error='unavailable'} end
        end
        local entries,sizes={},{}
        local incomplete=false
        local size_count,largest_member=0,0
        local function inspect(name,bytes)
            if not sizes or #name>128 then return end
            if name:match('^OEBPS/text/chapter%-%d+%.xhtml$') or name=='OEBPS/text/chapter.xhtml'
                or name:match('^OEBPS/weread%-position/raw%-[0-9a-f]+%.txt$') then
                if sizes[name]~=nil then
                    sizes[name]=false
                else
                    size_count=size_count+1
                    if size_count>Catalog.MAX_CHAPTERS*2 then sizes=nil;return end
                    local size=bytes and bytes>0 and bytes%1==0 and bytes<=Archive.MAX_MEMBER_BYTES and bytes
                    sizes[name]=size or false
                    if size then largest_member=math.max(largest_member,size) end
                end
            end
        end
        local function visit(name,metadata)
            local record=Source.decode_metadata(metadata)
            local uid=record and Access.book_id(record.chapter_uid)
            local render=record and record.render_path
            local index=render and tonumber(render:match('^OEBPS/text/chapter%-(%d+)%.xhtml$'))
            if not index and render=='OEBPS/text/chapter.xhtml' then index=1 end
            if not record or not uid or record.book_id~=input.book or Source.meta_path(uid)~=name or not index then
                incomplete=true
                return
            end
            entries[#entries+1]={uid=uid,index=index,raw_sha256=record.raw_sha256,render_path=render,
                file_id=record.file_id,book_version=record.book_version,meta_bytes=#metadata*2}
        end
        if list_metadata then
            local members=list_metadata(input.file)
            if type(members)~='table' or #members>Catalog.MAX_CHAPTERS then return {error='unavailable'} end
            for _,member in ipairs(members) do
                if type(member)~='table' then incomplete=true
                else visit(member.name,member.metadata) end
            end
        else
            local options=read_together and {identity={name=Identity.PATH,maximum=Identity.MAX_BYTES},inspect=inspect}
            local scanned,skipped,identity_bytes=Archive.position_metadata(input.file,visit,options)
            if not scanned then return {error='unavailable'} end
            if read_together then identity=Identity.decode(identity_bytes) end
            if not identity or identity.book_id~=input.book then return {error='unavailable'} end
            incomplete=incomplete or skipped==true
        end
        -- Small chapters fit on the existing count limit. Only send size
        -- hints when their sum could also reach the decompression limit.
        local needs_sizes=sizes and largest_member*2+Source.MAX_META_BYTES*2>M.ARCHIVE_PREFETCH_BYTES/M.MAX_ARCHIVE_BATCH
        local seen_uid,seen_index,kept={}, {},0
        for _,row in ipairs(entries) do
            if row.file_id~=identity.file_id or row.book_version~=identity.book_version
                or row.index<1 or row.index>identity.chapter_count
                or row.render_path=='OEBPS/text/chapter.xhtml' and identity.chapter_count~=1 then
                incomplete=true
            elseif seen_uid[row.uid] or seen_index[row.index] then return {error='ambiguous'}
            else
                seen_uid[row.uid],seen_index[row.index]=true,true
                if needs_sizes then
                    local rendered,raw=sizes[row.render_path],sizes[Source.raw_path(row.raw_sha256)]
                    local bytes=rendered and raw and rendered+raw+row.meta_bytes
                    if bytes and bytes<=M.ARCHIVE_PREFETCH_BYTES then row.member_bytes=bytes end
                end
                row.file_id,row.book_version,row.meta_bytes=nil,nil,nil
                kept=kept+1;entries[kept]=row
            end
        end
        for index=kept+1,#entries do entries[index]=nil end
        table.sort(entries,function(a,b) return a.index<b.index end)
        return {entries=entries,incomplete=incomplete or #entries~=identity.chapter_count}
    end)
    return ok and result or {error='unavailable'}
end

-- Use one bounded archive pass for a range of discovered chapters. The
-- regular snapshot checks still verify each requested member's identity and
-- hashes, including when a range was built from an older version of the file.
function M.batch_reader(file,requests)
    local wanted={[Identity.PATH]=Identity.MAX_BYTES}
    for _i,request in ipairs(requests) do
        local entry=request.archive
        local raw=Source.raw_path(entry.raw_sha256)
        if not raw then return nil end
        wanted[Source.meta_path(request.chapter)]=Source.MAX_META_BYTES
        wanted[Source.path_meta_path(entry.render_path)]=Source.MAX_META_BYTES
        wanted[entry.render_path]=Source.MAX_RENDERED_BYTES
        wanted[raw]=Source.MAX_BYTES
    end
    local members=Archive.read_batch(file,wanted)
    if not members then return nil end
    return function(pathname,names)
        if pathname~=file then return Archive.read(pathname,names) end
        local found={}
        for name,maximum in pairs(names) do
            local data=members[name]
            if not data or #data>maximum then return nil end
            found[name]=data
        end
        return found
    end
end

function M.scan(input,read_archive,read_checkpoint)
    local ok,result=pcall(function()
        if type(input)~='table' or type(input.book)~='string' or not Access.display_book_id(input.book)
            or type(input.chapter)~='string' or not Access.book_id(input.chapter)
            or type(input.paths)~='table' or #input.paths>M.MAX_PATHS or #input.paths<1 and not input.checkpoint
            or input.checkpoint~=nil and not M.valid_checkpoint(input.checkpoint)
            or input.previous_version~=nil and (type(input.previous_version)~='number'
                or Identity.version(input.previous_version)==0)
            or input.checkpoint and input.checkpoint.previous_version~=input.previous_version
            or type(input.keyword)~='string' or #input.keyword<1 or #input.keyword>160
            or input.ignore_ascii_case~=nil and type(input.ignore_ascii_case)~='boolean'
            or type(input.from)~='number' or input.from%1~=0 or input.from<1 or input.from>Source.MAX_BYTES*4+1
            or input.from>1 and not M.valid_capture_id(input.capture_id)
            or input.from==1 and input.capture_id~=nil then
            return {error='invalid'}
        end
        local keyword=Dom.normalize(input.keyword)
        if not keyword or keyword=='' then return {error='invalid'} end
        local snapshot,map,checkpoint,retained
        local seen={}
        local source_changed=false
        local function use(candidate)
            if not candidate or input.previous_version and (candidate.identity.book_version~=input.previous_version
                or candidate.identity.chapter_count~=1 or candidate.record.render_path~='OEBPS/text/chapter.xhtml') then return false end
            if input.capture_id and candidate.record.capture_id~=input.capture_id then
                source_changed=true
                return false
            end
            local candidate_map=Coordinates.build(candidate.record.raw,
                {format=candidate.record.format,allow_multiple_bodies=true})
            if not candidate_map then return false end
            snapshot,map=candidate,candidate_map
            return true
        end
        for _i,file in ipairs(input.paths) do
            if not M.valid_path(file) then return {error='invalid'} end
            if not seen[file] then
                seen[file]=true
                local candidate=read_snapshot(file,input.book,input.chapter,read_archive)
                if not candidate and input.capture_id and read_archive then
                    -- A replacement can have members outside the earlier archive index.
                    candidate=read_snapshot(file,input.book,input.chapter)
                end
                -- Captures identify the raw bytes and format across EPUB copies.
                if use(candidate) then
                    if input.previous_version then retained={path=file,version=input.previous_version} end
                    break
                end
            end
        end
        if not snapshot and input.checkpoint and read_checkpoint then
            checkpoint=read_checkpoint(input.chapter,input.checkpoint,use)
            if snapshot and not M.valid_checkpoint(checkpoint) then return {error='invalid'} end
        end
        if not snapshot then return {missing=true,source_changed=source_changed or nil,hits={}} end
        local record=snapshot.record
        local haystack=map.flat
        local unicode,at,resume=nil,input.from,input.from
        if input.ignore_ascii_case then
            if UnicodeSearch.available() and (haystack:find('[\128-\255]') or keyword:find('[\128-\255]')) then
                local reason
                unicode,reason=UnicodeSearch.build(haystack,input.from,keyword)
                if not unicode then return {error=reason or 'unavailable'} end
                haystack,keyword,at=unicode.text,unicode.needle,1
            else haystack,keyword=fold_ascii(haystack),fold_ascii(keyword) end
        end
        local hits,examined,unresolved={},0,0
        local metadata_hash
        local function finish_scan(next_byte)
            return {hits=hits,next_byte=next_byte,complete=next_byte==nil,unresolved=unresolved,
                capture_id=(next_byte or input.capture_id) and record.capture_id or nil}
        end
        while #hits<M.MAX_HITS and examined<M.MAX_EXAMINED do
            local first=haystack:find(keyword,at,true)
            if not first then return finish_scan() end
            examined=examined+1
            local source_first,exact,last=first,true,first+#keyword-1
            if unicode then
                local source_size,starts
                source_first,source_size,starts=unicode.locate(first)
                local ending,_,_,end_of_character=unicode.locate(last)
                exact=source_first~=nil and source_size>0 and ending~=nil and starts and end_of_character==last
                resume=source_first and source_first+1 or resume
            else resume=first+1 end
            at=first+1
            if exact then
                local found,co=pcall(map._point,map,source_first)
                local anchor=found and type(co)=='number' and (map:anchor(co,{segment_only=true}) or map:anchor(co))
                if anchor then
                    metadata_hash=metadata_hash or Crypto.sha256_hex(snapshot.metadata)
                    hits[#hits+1]={chapter_uid=input.chapter,offset=co,source_hash=record.raw_sha256,
                        file_id=record.file_id,metadata_hash=metadata_hash,checkpoint=checkpoint,retained=retained,
                        context=map:snippet(source_first,80) or Protocol.utf8_substr(map.flat:sub(source_first),80)}
                else unresolved=unresolved+1 end
            end
        end
        local next_byte=haystack:find(keyword,at,true) and resume or nil
        return finish_scan(next_byte)
    end)
    return ok and result or {error='unavailable'}
end

return M
