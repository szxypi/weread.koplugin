-- Chapter-scoped source coordinates <-> native DOM anchors. No networking,
-- navigation, whole-book search, mutable catalog mapping or settings writes.
local Coordinates = require('weread.lib.source_coordinates')
local Catalog = require('weread.lib.chapter_catalog')
local Source = require('weread.lib.position_source')
local Identity = require('weread.lib.book_file_identity')
local TextEnd = require('weread.lib.document_text_end')
local M = { MAX_TEXT_BYTES = 8 * 1024 * 1024, CHECKPOINT_INTERVAL = 256, MAX_EDGE_STEPS = 65536 }
local REPAIR_RADIUS = 16
local Index = {}
Index.__index = Index
local function fail(reason) error('source_dom/' .. reason, 0) end
local function protected(task)
    local ok, value = pcall(task)
    if ok then return value end
    return nil, type(value) == 'string' and value:match('^source_dom/[a-z_]+$') and value or 'source_dom/native_failure'
end

-- Same Unicode scalar and whitespace policy as source_coordinates schema 1.
-- Keep literal bracketed numbers and BOM; annotation-specific cleanup would
-- silently move source positions around original text such as "[36]".
local function scalar(text, at)
    local a,b,c,d = text:byte(at, at + 3)
    if not a then fail('invalid_utf8') end
    if a < 128 then return a, 1 end
    local function tail(n) return n and n >= 128 and n <= 191 end
    if a >= 194 and a <= 223 and tail(b) then return (a-192)*64+b-128,2 end
    if a >= 224 and a <= 239 and tail(b) and tail(c) and (a ~= 224 or b >= 160) and (a ~= 237 or b < 160) then
        return (a-224)*4096+(b-128)*64+c-128,3
    end
    if a >= 240 and a <= 244 and tail(b) and tail(c) and tail(d) and (a ~= 240 or b >= 144) and (a ~= 244 or b <= 143) then
        return (a-240)*262144+(b-128)*4096+(c-128)*64+d-128,4
    end
    fail('invalid_utf8')
end
local function whitespace(cp)
    return (cp >= 9 and cp <= 13) or (cp >= 28 and cp <= 32) or cp == 133 or cp == 160 or cp == 5760
        or (cp >= 8192 and cp <= 8202) or cp == 8232 or cp == 8233 or cp == 8239 or cp == 8287 or cp == 12288
end
local function normalize(text, yield)
    if type(text) ~= 'string' or #text > M.MAX_TEXT_BYTES then fail('text_limit') end
    local chunks, pieces, at, first, count = {}, {}, 1, 1, 0
    local function append(last)
        if first <= last then pieces[#pieces+1] = text:sub(first,last) end
        if #pieces >= 256 then chunks[#chunks+1],pieces = table.concat(pieces),{} end
    end
    local next_yield = 16384
    while at <= #text do
        local cp, width = scalar(text,at)
        if whitespace(cp) then append(at-1); first = at+width else count=count+1 end
        at=at+width
        if at >= next_yield then
            if yield then yield() end
            next_yield=at+16384
        end
    end
    append(#text)
    chunks[#chunks+1] = table.concat(pieces)
    return table.concat(chunks),count
end
function M.normalize(text) return protected(function() return normalize(text) end) end
local function byte_after(text, count)
    if type(count) ~= 'number' or count < 0 or count % 1 ~= 0 then fail('invalid_point') end
    local at = 1
    for _i = 1,count do local _,width=scalar(text,at); at=at+width end
    return at
end
local function attributes(raw)
    local fields = {}
    for key, _quote, value in raw:gmatch('([%w_:%-]+)%s*=%s*([\'"])(.-)%2') do
        if fields[key] then fail('ambiguous_attributes') end
        fields[key] = value
    end
    return fields
end
local function fragment(xp)
    if type(xp) ~= 'string' then return nil end
    return xp:match('^(/body/DocFragment%[%d+%])') or xp:match('^(/body/DocFragment)[/%.]')
        or (xp == '/body/DocFragment' and xp or nil)
end
local function clear(document)
    if type(document.clearSelection) == 'function' then pcall(document.clearSelection,document) end
end
function M.fragment(xpointer) return fragment(xpointer) end

-- An empty range serialized with its ancestors gives the actual Source
-- attribute without copying an entire chapter into the UI event loop.
function M.member(document, xpointer)
    return protected(function()
        local xp = document:getNormalizedXPointer(xpointer)
        local root = fragment(xp)
        if not root then fail('chapter_unavailable') end
        local html = document:getHTMLFromXPointers(xp, xp, 0, true)
        if type(html) ~= 'string' or #html > 8192 then fail('text_limit') end
        local header = html:match('<DocFragment%s+([^>]+)>')
        local path = header and attributes(header).Source
        if not path then fail('chapter_unavailable') end
        return { root = root, render_path = path, xpointer = xp }
    end)
end
function Index:_check()
    if self.invalid then fail(self.invalid) end
    if self.options.is_current then
        local ok,current=pcall(self.options.is_current)
        if not ok or current ~= true then self.invalid='cancelled'; fail('cancelled') end
    end
    local current = Identity.read_document(self.document,self.book_id)
    if self.file_id and current.file_id ~= self.file_id then self.invalid='file_changed'; fail('file_changed') end
end
function Index:_yield()
    self:_check()
    if self.options.yield then self.options.yield() end
    self:_check()
end
function Index:_extract(first,last)
    self:_check()
    local ok,text = pcall(self.document.getTextFromXPointers,self.document,first,last)
    clear(self.document)
    self:_check()
    if not ok or type(text) ~= 'string' then fail('text_unavailable') end
    return text
end

local function manifest_items(opf)
    local _,start=opf:find('<manifest%s*>')
    local finish=start and opf:find('</manifest>',start+1,true)
    if not finish then fail('spine_unavailable') end
    local next_at=start+1
    return function()
        local first,last,attrs=opf:find('<item%s+([^>]+)>',next_at)
        if not first or last>=finish then return end
        next_at=last+1
        return attrs
    end
end

-- Map a rendered combined-book fragment back to its unique manifest item.
function M.chapter_member(opf,path)
    if type(opf)~='string' or #opf>Catalog.MAX_PACKAGE_BYTES or type(path)~='string' then return nil end
    local href=path:match('^OEBPS/(text/chapter%-%d+%.xhtml)$')
    if not href then return nil end
    return protected(function()
        local found,seen=nil,{}
        for raw in manifest_items(opf) do
            local item=attributes(raw)
            if not item.id or seen[item.id] then fail('spine_ambiguous') end
            seen[item.id]=true
            if item.href==href then
                if found or not item.id:match('^chapter_[%w_-]+$') then fail('chapter_mismatch') end
                found=item.id
            end
        end
        return found
    end)
end

local function spine(opf, path)
    if type(opf) ~= 'string' or #opf > Catalog.MAX_PACKAGE_BYTES then fail('spine_unavailable') end
    local refs = opf:match('<spine[^>]*>(.-)</spine>')
    if not refs then fail('spine_unavailable') end
    local href=path:match('^OEBPS/(.+)$')
    local items = {}
    for attrs in manifest_items(opf) do
        local item = attributes(attrs)
        if not item.id or not item.href or items[item.id]~=nil then fail('spine_ambiguous') end
        items[item.id] = item.href == href
    end
    local index,found,total = nil,0,0
    for attrs in refs:gmatch('<itemref%s+([^>]+)>') do
        local ref = attributes(attrs)
        if not ref.idref or items[ref.idref]==nil then fail('spine_unavailable') end
        total=total+1
        if total > 100001 then fail('spine_limit') end
        if items[ref.idref] then index,found = total,found+1 end
    end
    if found ~= 1 then fail('spine_ambiguous') end
    return index,total
end

-- Resolve a downloaded EPUB chapter by its source identifier and its actual
-- rendered spine member. Titles and the saved reading position are not IDs.
function M.chapter_start(document,book_id,uid,expected,anchor)
    return protected(function()
        local Context=require('weread.lib.reader_context')
        book_id=Context.identifier(book_id)
        uid=Context.identifier(uid,true)
        local identity=Identity.read_document(document,book_id)
        if identity.version_source=='book_mismatch' then fail('book_mismatch') end
        local opf=document:getDocumentFileContent('OEBPS/content.opf')
        if type(opf)~='string' or #opf>Catalog.MAX_PACKAGE_BYTES then fail('spine_unavailable') end
        if expected and (type(expected.opf_hash)~='string'
            or require('weread.lib.crypto').sha256_hex(opf)~=expected.opf_hash
            or expected.file_id and identity.file_id~=expected.file_id) then fail('file_changed') end
        local single=expected and expected.kind=='single'
        local source,count=opf:match('<dc:source>([^<]+)</dc:source>'),0
        for _ in opf:gmatch('<dc:source>') do count=count+1 end
        if count~=1 or source~=require('weread.lib.protocol').reader_url(book_id,single and uid or nil) then fail('book_mismatch') end
        local wanted=single and 'chapter' or 'chapter_'..uid
        local href,found=nil,0
        for raw in manifest_items(opf) do
            local item=attributes(raw)
            if item.id==wanted then href=item.href;found=found+1 end
        end
        if found~=1 or type(href)~='string' or (single and href~='text/chapter.xhtml'
            or not single and not href:match('^text/chapter%-%d+%.xhtml$')) then
            fail('chapter_unavailable')
        end
        local path='OEBPS/'..href
        if expected and expected.render_path and expected.render_path~=path then fail('chapter_mismatch') end
        local ordinal=spine(opf,path)
        local root=document:getNormalizedXPointer('/body/DocFragment['..ordinal..']')
        if type(root)~='string' or fragment(root)~=root then fail('chapter_unavailable') end
        local member=M.member(document,root..'.0')
        if not member or member.root~=root or member.render_path~=path then fail('chapter_mismatch') end
        local snapshot=Source.document_metadata(document,book_id,uid)
        if snapshot and snapshot.record.render_path~=path then fail('chapter_mismatch') end
        if anchor and anchor~='' then
            local target='#_doc_fragment_'..(ordinal-1)..'_ '..anchor
            if not document:isXPointerInDocument(target) or fragment(document:getNormalizedXPointer(target))~=root then
                fail('anchor_unavailable')
            end
            return target
        end
        local first=type(document.getNextVisibleChar)=='function' and document:getNextVisibleChar(root..'.0')
        if type(first)=='string' and fragment(first)==root then return first end
        return member.xpointer
    end)
end

local function open_index(document,book_id,uid,options,metadata,direct_source)
    return protected(function()
        local self = setmetatable({ document=document, options=options or {}, book_id=tostring(book_id),
            stats={steps=0,checkpoints=1} },Index)
        self:_check()
        -- This pins the current open archive, never a pathname or library record.
        local source
        if direct_source then
            source=direct_source
        elseif metadata then
            local snapshot = Source.document_metadata(document,book_id,uid)
            if snapshot and snapshot.metadata == metadata then source = snapshot.record end
        else source = Source.read_document(document,book_id,uid) end
        if not source then fail('source_unavailable') end
        self.file_id,self.chapter_uid,self.render_path=source.file_id,source.chapter_uid,source.render_path
        self:_check()
        self.basis = Source.coordinate_basis(source.format)
        if not self.basis then fail('format_unsupported') end
        if not metadata and not direct_source then
            self.map = Coordinates.build(source.raw,{format=source.format,allow_multiple_bodies=true})
            if not self.map then fail("source_unsupported") end
        end
        local ordinal,total=spine(document:getDocumentFileContent('OEBPS/content.opf'),source.render_path)
        self.root=document:getNormalizedXPointer('/body/DocFragment[' .. ordinal .. ']')
        if type(self.root) ~= 'string' or fragment(self.root) ~= self.root then fail('chapter_unavailable') end
        -- Ordinal lookup is only a candidate. Verify CREngine's actual Source
        -- attribute against the archive-bound rendered member, ignoring titles.
        if metadata or direct_source then
            local member = M.member(document,self.root .. '.0')
            if not member or member.root ~= self.root or member.render_path ~= source.render_path then fail('chapter_mismatch') end
        else
            local html = document:getHTMLFromXPointer(self.root,0,false)
            if type(html) ~= 'string' or #html > M.MAX_TEXT_BYTES*2 then fail('text_limit') end
            local header = html:match('^<DocFragment%s+([^>]+)>')
            if not header or attributes(header).Source ~= source.render_path then fail('chapter_mismatch') end
        end
        self:_yield()
        local ending, ending_error
        local end_options = { root=self.root, max_steps=M.MAX_EDGE_STEPS, max_bytes=M.MAX_TEXT_BYTES,
            yield=function() self:_yield() end }
        if ordinal < total then
            local point=document:getPrevVisibleChar('/body/DocFragment[' .. (ordinal+1) .. '].0')
            ending,ending_error=TextEnd.node(document,point,end_options)
        else
            -- ReaderUI has already rendered the last page. Do not trigger
            -- rendering or move the viewport merely to find a DOM endpoint.
            if not document.been_rendered then fail('document_not_ready') end
            ending,ending_error=TextEnd.last(document,end_options)
        end
        if not ending then
            self:_check()
            fail(type(ending_error)=='string' and ending_error:match('^document_text_end/([a-z_]+)$') or 'chapter_end_unavailable')
        end
        self.ending=ending
        self.text=self:_extract(self.root .. '.0',self.ending)
        self.flat=normalize(self.text,function() self:_yield() end)
        if self.flat == '' then fail('text_unavailable') end
        self.points={{ptr=#self.text,flat=#self.flat+1,xp=self.ending}}
        self.indexed_ptr,self.new_steps=#self.text,0
        self:_check()
        return self
    end)
end

function M.open(document,book_id,uid,options)
    return open_index(document,book_id,uid,options)
end

-- The original member bytes and both hashes were checked in the independent
-- worker. This path only rechecks pinned metadata and builds the native index.
function M.open_prepared(document,book_id,metadata,options)
    local record = Source.decode_metadata(metadata)
    if not record or record.book_id ~= tostring(book_id) then return nil, 'source_dom/source_unavailable' end
    return open_index(document,book_id,record.chapter_uid,options,metadata)
end

-- A native single-chapter EPUB has no Web source metadata. Its caller must
-- first verify the cache and original bytes in a worker and keep the reader
-- and account pinned for the entire cooperative DOM walk.
function M.open_direct_prepared(document,book_id,uid,identity,options)
    local Access=require('weread.lib.read_access')
    if not document or Access.book_id(book_id)~=book_id or Access.book_id(uid)~=uid
        or type(identity)~='table' or type(identity.file_id)~='string' or #identity.file_id~=64
        or not identity.file_id:match('^[a-f0-9]+$') or identity.book_id~=book_id
        or not require('weread.lib.native_position_protocol').integer(identity.book_version,0,2147483647)
        or type(options)~='table' or type(options.is_current)~='function'
        or options.source_format~=nil and options.source_format~='web_txt' then return nil,'source_dom/source_unavailable' end
    local actual=Identity.read_document(document,book_id)
    if actual.file_id~=identity.file_id or actual.book_id~=book_id or actual.book_version~=identity.book_version then
        return nil,'source_dom/file_changed'
    end
    local source={book_id=book_id,chapter_uid=uid,file_id=identity.file_id,
        render_path='OEBPS/text/chapter.xhtml',format=options.source_format or 'web_xhtml'}
    return open_index(document,book_id,uid,options,nil,source)
end

local function copy(point) return {ptr=point.ptr,flat=point.flat,xp=point.xp} end
function Index:_page_checkpoint(last)
    local document=self.document
    if not document.getPageCount or not document.getPageXPointer then return end
    local ok,pages=pcall(document.getPageCount,document)
    if not ok or type(pages)~='number' or pages<32 or pages>100000 or pages%1~=0 then return end
    local lo,hi,best=1,pages,nil
    -- A native page boundary is only a candidate checkpoint. Its complete
    -- chapter prefix must match the pinned native text before it can shorten
    -- the exact character walk; no page ratio or nearest-text inference.
    while lo<=hi do
        self:_yield()
        local mid=math.floor((lo+hi)/2)
        local found,xp=pcall(document.getPageXPointer,document,mid)
        if not found or type(xp)~='string' then return end
        if fragment(xp)~=self.root then
            if not document.compareXPointers then return end
            local compared,order=pcall(document.compareXPointers,document,self.root..'.0',xp)
            if not compared or order~=1 and order~=-1 then return end
            if order==1 then hi=mid-1 else lo=mid+1 end
        else
            local prefix=self:_extract(self.root..'.0',xp)
            local flat=normalize(prefix,function() self:_yield() end)
            if self.flat:sub(1,#flat)~=flat then fail('walk_diverged') end
            if #flat+1>=last then
                if self.text:sub(1,#prefix)==prefix then best={ptr=#prefix,flat=#flat+1,xp=xp} end
                hi=mid-1
            else lo=mid+1 end
        end
    end
    self:_check()
    return best
end
function Index:_endpoints(first,target,last)
    -- Checkpoints descend through the chapter; retain one native pointer per
    -- 256 characters, not a pointer/table for every scalar in a long chapter.
    local lo,hi,best=1,#self.points,1
    while lo <= hi do
        local mid=math.floor((lo+hi)/2)
        if self.points[mid].flat >= last then best,lo=mid,mid+1 else hi=mid-1 end
    end
    local cursor=copy(self.points[best])
    if cursor.flat-last>4096 then
        local page=self:_page_checkpoint(last)
        if page and page.flat<cursor.flat then cursor=page end
    end
    local needed,result={[first]=true,[target]=true,[last]=true},{}
    if needed[cursor.flat] then result[cursor.flat]=cursor.xp end
    while cursor.flat > first and cursor.ptr >= 1 do
        self.stats.steps=self.stats.steps+1
        if self.stats.steps % 128 == 0 then self:_yield() end
        local start=cursor.ptr
        while start > 1 and self.text:byte(start) >= 128 and self.text:byte(start) < 192 do start=start-1 end
        local cp,width=scalar(self.text,start)
        if cp ~= 10 and cp ~= 13 then
            local previous=self.document:getPrevVisibleChar(cursor.xp)
            if not previous or fragment(previous) ~= self.root then fail('walk_diverged') end
            cursor.xp=previous
            if not whitespace(cp) then
                cursor.flat=cursor.flat-width
                if needed[cursor.flat] then result[cursor.flat]=cursor.xp end
            end
        end
        cursor.ptr=start-1
        if cursor.ptr < self.indexed_ptr then
            self.indexed_ptr,self.new_steps=cursor.ptr,self.new_steps+1
            if self.new_steps >= M.CHECKPOINT_INTERVAL then
                self.points[#self.points+1]=copy(cursor)
                self.stats.checkpoints,self.new_steps=#self.points,0
            end
        end
    end
    if not result[first] or not result[target] or not result[last] then fail('walk_diverged') end
    return result[first],result[target],result[last]
end

-- Some CRE layouts advance the visible-character cursor differently from
-- range extraction. Recover only a nearby boundary whose complete chapter
-- prefix exactly matches the already indexed native text. The full quote and
-- local prefix are still checked below before a pointer is returned.
function Index:_verified_boundary(candidate, byte)
    local expected=self.flat:sub(1,byte-1)
    local seen={}
    local function matches(xp)
        if type(xp)~='string' or fragment(xp)~=self.root or seen[xp] then return false end
        seen[xp]=true
        return normalize(self:_extract(self.root..'.0',xp),function() self:_yield() end)==expected
    end
    if matches(candidate) then return candidate end
    local previous,following=candidate,candidate
    for _i=1,REPAIR_RADIUS do
        self:_yield()
        if previous then
            previous=self.document:getPrevVisibleChar(previous)
            if matches(previous) then return previous end
            if type(previous)~='string' or fragment(previous)~=self.root then previous=nil end
        end
        if following and type(self.document.getNextVisibleChar)=='function' then
            following=self.document:getNextVisibleChar(following)
            if matches(following) then return following end
            if type(following)~='string' or fragment(following)~=self.root then following=nil end
        else following=nil end
        if not previous and not following then break end
    end
end

function Index:_protected(task)
    local result,err=protected(task)
    if not result and (err == 'source_dom/walk_diverged' or err == 'source_dom/cancelled'
        or err == 'source_dom/file_changed') then self.invalid=err:sub(#'source_dom/'+1) end
    return result,err
end

function Index:locate(co)
    local active,reason=protected(function() self:_check();return true end)
    if not active then return nil,reason end
    if not self.map then return nil,'source_dom/source_unavailable' end
    local anchor,err=self.map:anchor(co,{segment_only=true})
    if not anchor then anchor,err=self.map:anchor(co) end
    if not anchor then
        return nil,err == 'source_coordinates/offset_ambiguous' and 'source_dom/source_ambiguous' or 'source_dom/source_offset_unavailable'
    end
    return self:locate_anchor(anchor)
end

function Index:locate_anchor(anchor)
    return self:_protected(function()
        self:_check()
        if type(anchor) ~= 'table' or type(anchor.text) ~= 'string' or #anchor.text > Coordinates.MAX_ANCHOR_BYTES
            or anchor.basis ~= self.basis or anchor.point_unit ~= 'unicode_scalars'
            or type(anchor.co) ~= 'number' or anchor.co < 0 or anchor.co % 1 ~= 0 or anchor.co > Coordinates.MAX_BYTES*8
            or type(anchor.point_offset) ~= 'number' or anchor.point_offset < 0 or anchor.point_offset % 1 ~= 0 then
            fail('invalid_anchor')
        end
        local text, count=normalize(anchor.text)
        if text ~= anchor.text or count < 12 or anchor.point_offset > count then fail('invalid_anchor') end
        local co=anchor.co
        local first,last=self.flat:find(anchor.text,1,true)
        if not first then fail('anchor_missing') end
        if self.flat:find(anchor.text,first+1,true) then fail('anchor_ambiguous') end
        local relative=byte_after(anchor.text,anchor.point_offset)-1
        local begin,target,ending=self:_endpoints(first,first+relative,last+1)
        -- Native walking and extraction can disagree around hidden/generated
        -- content or collapsed whitespace. Verify the complete quote AND its
        -- exact prefix; a failed walk never falls back to an approximate page.
        local full=normalize(self:_extract(begin,ending))
        local prefix=full == anchor.text and (begin == target and '' or normalize(self:_extract(begin,target))) or nil
        if full ~= anchor.text or prefix ~= anchor.text:sub(1,relative) then
            begin=self:_verified_boundary(begin,first)
            target=self:_verified_boundary(target,first+relative)
            ending=self:_verified_boundary(ending,last+1)
            if not begin or not target or not ending
                or normalize(self:_extract(begin,ending)) ~= anchor.text
                or (begin == target and '' or normalize(self:_extract(begin,target))) ~= anchor.text:sub(1,relative) then
                fail('walk_diverged')
            end
        end
        self:_check()
        self._last_located_byte=first+relative
        return { xpointer=target,co=co,book_id=self.book_id,chapter_uid=self.chapter_uid,
            file_id=self.file_id,render_path=self.render_path,basis='verified_source_dom' }
    end)
end

-- Reuse the cooperatively normalized chapter, rather than extracting an
-- unbounded native selection on the reader event loop. Both endpoint walks
-- still verify their complete local quote and prefix independently.
function Index:locate_span(first_anchor,last_anchor,limit)
    if type(limit)~='number' or limit<1 or limit>M.MAX_TEXT_BYTES or limit%1~=0 then
        return nil,'source_dom/invalid_span'
    end
    local first,reason=self:locate_anchor(first_anchor)
    if not first then return nil,reason end
    local start=self._last_located_byte
    local last,ending_reason=self:locate_anchor(last_anchor)
    if not last then return nil,ending_reason end
    local finish=self._last_located_byte
    return self:_protected(function()
        self:_check()
        if not start or not finish or finish<=start or finish-start>limit
            or self.document:compareXPointers(first.xpointer,last.xpointer)~=1 then fail('invalid_span') end
        return {pos0=first.xpointer,pos1=last.xpointer,text=self.flat:sub(start,finish-1)}
    end)
end

-- Fallback for a direct chapter when CRE's backward character walk diverges.
-- Search is only a candidate: source anchors, both full native prefixes and
-- the complete selected text must independently agree.
local function search_boundary(self,anchor)
    if type(anchor)~='table' or type(anchor.text)~='string' or #anchor.text>Coordinates.MAX_ANCHOR_BYTES
        or anchor.basis~=self.basis or anchor.point_unit~='unicode_scalars'
        or type(anchor.co)~='number' or anchor.co<0 or anchor.co%1~=0 or anchor.co>Coordinates.MAX_BYTES*8
        or type(anchor.point_offset)~='number' or anchor.point_offset<0 or anchor.point_offset%1~=0 then fail('invalid_anchor') end
    local text,count=normalize(anchor.text)
    if text~=anchor.text or count<12 or anchor.point_offset>count then fail('invalid_anchor') end
    local first=self.flat:find(anchor.text,1,true)
    if not first then fail('anchor_missing') end
    if self.flat:find(anchor.text,first+1,true) then fail('anchor_ambiguous') end
    return first+byte_after(anchor.text,anchor.point_offset)-1
end
local function verified_search(self,first,last,quote,limit)
    if last<=first or last-first>limit then fail('invalid_span') end
    local wanted=normalize(quote)
    if wanted=='' or self.flat:sub(first,last-1)~=wanted then fail('invalid_span') end
    self:_yield()
    local found=self.document:findAllText(quote,false,0,32,false,0)
    self:_check()
    if type(found)~='table' or #found==0 or #found>32 then fail('search_ambiguous') end
    local function prefix(point,ending)
        local actual=normalize(self:_extract(self.root..'.0',point),function() self:_yield() end)
        return #actual==ending-1 and actual==self.flat:sub(1,ending-1)
    end
    local chosen
    for _,candidate in ipairs(found) do
        if type(candidate)~='table' then fail('invalid_span') end
        local a,b=candidate.start,candidate['end']
        if fragment(a)==self.root and fragment(b)==self.root and self.document:compareXPointers(a,b)==1
            and prefix(a,first) and prefix(b,last) then
            local text=self:_extract(a,b);local normalized=normalize(text,function() self:_yield() end)
            if normalized==wanted then
                if chosen then fail('search_ambiguous') end
                chosen={pos0=a,pos1=b,text=text}
            end
        end
        self:_yield()
    end
    if not chosen then fail('walk_diverged') end
    self:_check();return chosen
end
local function search_scope(self,quote,limit,task)
    if self.invalid and self.invalid~='walk_diverged' then return nil,'source_dom/'..self.invalid end
    if type(limit)~='number' or limit<1 or limit>M.MAX_TEXT_BYTES or limit%1~=0
        or type(quote)~='string' or #quote==0 or #quote>4096
        or type(self.document.findAllText)~='function' then return nil,'source_dom/invalid_span' end
    local old_invalid=self.invalid;self.invalid=nil
    local result,reason=protected(function() self:_check();return task() end)
    if self.invalid~='cancelled' and self.invalid~='file_changed' then self.invalid=old_invalid end
    return result,reason
end
function Index:locate_span_search(first_anchor,last_anchor,quote,limit)
    return search_scope(self,quote,limit,function()
        return verified_search(self,search_boundary(self,first_anchor),search_boundary(self,last_anchor),quote,limit)
    end)
end
function Index:locate_point_search(anchor,quote,limit)
    return search_scope(self,quote,limit,function()
        local first=search_boundary(self,anchor);local text=normalize(quote)
        local span=verified_search(self,first,first+#text,quote,limit)
        return {xpointer=span.pos0,co=anchor.co,book_id=self.book_id,chapter_uid=self.chapter_uid,
            file_id=self.file_id,render_path=self.render_path,basis='verified_source_dom'}
    end)
end

function Index:capture(xpointer)
    if not self.map then return nil,'source_dom/source_unavailable' end
    return self:_protected(function()
        self:_check()
        local xp=self.document:getNormalizedXPointer(xpointer)
        if type(xp) ~= 'string' or fragment(xp) ~= self.root or not xp:find('/text()',1,true) then fail('invalid_point') end
        local node_offset=tonumber(xp:match('%.(%d+)$'))
        local node=self.document:getTextFromXPointer(xp)
        if not node_offset or type(node) ~= 'string' or #node > M.MAX_TEXT_BYTES then fail('invalid_point') end
        local at,count=1,0
        while at <= #node do
            local _,size=scalar(node,at)
            at,count=at+size,count+1
            if count % 4096 == 0 then self:_yield() end
        end
        if node_offset > count then fail('invalid_point') end
        local prefix=normalize(self:_extract(self.root .. '.0',xp))
        if self.flat:sub(1,#prefix) ~= prefix then fail('walk_diverged') end
        local byte=#prefix+1
        if byte > #self.flat+1 then fail('invalid_point') end
        local function attempt(first,after,offset)
            local point=self.map:locate_point(self.flat:sub(first,after-1),offset)
            if point then
                local located,reason=self:locate(point.co)
                if located then
                    local actual=normalize(self:_extract(self.root .. '.0',located.xpointer))
                    if actual == prefix then return located end
                elseif self.invalid then fail(self.invalid)
                elseif reason == 'source_dom/cancelled' then fail('cancelled') end
            end
        end
        local windows={}
        for _width_index,width in ipairs({24,48,96,192}) do
            local first,after,offset=byte,byte,0
            for _i=1,width do
                if first > 1 then
                    first=first-1
                    while first > 1 and self.flat:byte(first) >= 128 and self.flat:byte(first) < 192 do first=first-1 end
                    offset=offset+1
                end
                if after <= #self.flat then local _,size=scalar(self.flat,after); after=after+size end
            end
            local located=attempt(first,after,offset)
            if located then return located end
            windows[#windows+1]={byte,after,0};windows[#windows+1]={first,byte,offset}
        end
        local resolved
        for _i,window in ipairs(windows) do
            local located=attempt(window[1],window[2],window[3])
            if located then
                if resolved and resolved.co~=located.co then fail('source_point_unavailable') end
                resolved=located
            end
        end
        if resolved then return resolved end
        fail('source_point_unavailable')
    end)
end
return M
