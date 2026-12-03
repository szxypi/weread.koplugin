-- Independent archive reads for chapter links. No native document
-- handles, networking, UI state, or credential objects enter this worker.
local Archive=require('weread.lib.source_archive')
local Identity=require('weread.lib.book_file_identity')
local Footnotes=require('weread.lib.footnotes')
local Links=require('weread.lib.book_link_paths')
local Crypto=require('weread.lib.crypto')
local Access=require('weread.lib.read_access')
local Claims=require('weread.lib.chapter_cache_claim')
local opf_limit=require('weread.lib.chapter_catalog').MAX_PACKAGE_BYTES
local M={RENDER_PATH='OEBPS/text/chapter.xhtml',MAX_CATALOG=10000}
local function text(value,maximum)
    return type(value)=='string' and #value>0 and #value<=maximum and not value:find('[%z%c]')
end
local function hash(value) return type(value)=='string' and #value==64 and value:match('^[a-f0-9]+$')~=nil end
local function uid(chapter) return type(chapter)=='table' and tostring(chapter.chapterUid or chapter.uid or '') or '' end
local function failure(reason) return {kind='unavailable',reason=reason} end
local function read(path,book_id,chapter_uid,expected,reader,required_version)
    if not text(path,4096) then return nil,'file_unavailable' end
    local members=(reader or Archive.read)(path,{[Identity.PATH]=Identity.MAX_BYTES,
        ['OEBPS/content.opf']=1024*1024,[M.RENDER_PATH]=Archive.MAX_MEMBER_BYTES})
    if not members then return nil,'file_unavailable' end
    local identity=Identity.decode(members[Identity.PATH])
    if not identity or identity.book_id~=book_id or identity.chapter_count~=1
        or expected and identity.file_id~=expected then return nil,'file_changed' end
    if required_version then
        if identity.book_version~=required_version
            or required_version==0 and not Identity.has_text_digest(members[Identity.PATH]) then return nil,'version_mismatch' end
        -- Apply the same source and single-chapter spine check as ReaderUI.
        local document={getDocumentFileContent=function(_,member) return members[member] end}
        if not Claims.document_single(document,book_id,chapter_uid,identity) then return nil,'chapter_mismatch' end
    end
    local count,identifier=0,nil
    for _i,value in ipairs(Footnotes.element_texts(members['OEBPS/content.opf'],'dc:identifier')) do
        count=count+1;identifier=Links.attribute(value.text)
    end
    if count~=1 or identifier~='weread-' .. book_id .. '-' .. chapter_uid then return nil,'chapter_mismatch' end
    return {identity=identity,html=members[M.RENDER_PATH],sha256=Crypto.sha256_hex(members[M.RENDER_PATH])}
end

local function bind(link,path,target)
    if link.source_version>0 and (link.exact_version or target.identity.book_version>0)
        and link.source_version~=target.identity.book_version then return nil,'version_mismatch' end
    if link.anchor and link.anchor~='' then
        local count=Footnotes.count_link_anchor(target.html,link.anchor)
        if count~=1 then return nil,count==0 and 'anchor_missing' or 'anchor_ambiguous' end
    end
    return {target_path=path,target_file_id=target.identity.file_id,
        target_sha256=target.sha256 or Crypto.sha256_hex(target.html),anchor_verified=true,combined=target.combined}
end

-- Read the actual spine member without importing the ReaderUI ZIP handle.
-- For history, the viewport's rendered member replaces the chapter UID.
function M.read_combined(book,path,chapter_uid,expected,reader,render_path)
    local path_proof=Claims.combined(book,path)
    if not path_proof or not path_proof.file_id or expected and path_proof.file_id~=expected then return end
    local item=chapter_uid and 'chapter_'..chapter_uid
    if not item and render_path then
        for candidate,member in pairs(path_proof.rendered_paths) do
            if path_proof.items[candidate] and member==render_path then
                if item then return end
                item=candidate
            end
        end
    end
    local member=item and path_proof.items[item] and path_proof.rendered_paths[item]
    if not member or render_path and member~=render_path then return end
    for candidate,other in pairs(path_proof.rendered_paths) do
        if candidate~=item and path_proof.items[candidate] and other==member then return end
    end
    local opf_path='OEBPS/content.opf'
    local members=(reader or Archive.read)(path,{[opf_path]=opf_limit,[Identity.PATH]=Identity.MAX_BYTES,
        [member]=Archive.MAX_MEMBER_BYTES})
    local identity=members and Identity.decode(members[Identity.PATH])
    if not identity or identity.file_id~=path_proof.file_id or Crypto.sha256_hex(members[opf_path])~=path_proof.opf_hash then return end
    return {identity=identity,html=members[member],sha256=Crypto.sha256_hex(members[member]),
        uid=item:sub(9),combined={kind='combined',opf_hash=path_proof.opf_hash,file_id=path_proof.file_id,
            render_path=member,partial=not Claims.complete(path_proof,book.chapters)}}
end

function M.bind_combined(link,book,path,reader)
    local target=M.read_combined(book,path,link.target_uid,nil,reader)
    if target then return bind(link,path,target) end
end

-- A target produced from a paused download must pass the same archive and
-- literal anchor checks as one that was already mapped to the book.
function M.bind_target(link,path,reader)
    local target,reason=read(path,link.book_id,link.target_uid,nil,reader,link.exact_version and link.source_version)
    if not target then return nil,reason end
    return bind(link,path,target)
end

-- The native cache has already verified the account, chapter and archive.
function M.bind_saved(link,opened,html)
    return bind(link,opened.path,{identity={file_id=opened.file_id,book_version=opened.book_version},
        html=html})
end

function M.prepare(input,reader,read_saved_source)
    if type(input)~='table' or not text(input.book_id,256) or not text(input.chapter_uid,256)
        or not text(input.file,4096) or not hash(input.file_id) or not text(input.native_uri,8192)
        or type(input.chapters)~='table' or #input.chapters==0 or #input.chapters>M.MAX_CATALOG
        or type(input.cached_chapters)~='table' then return failure('input_invalid') end
    local chapters=input.chapters
    local seen,current={},nil
    local length=#chapters
    local catalog_count=0
    for key in pairs(chapters) do
        if type(key)~='number' or key%1~=0 or key<1 or key>length then return failure('catalog_invalid') end
        catalog_count=catalog_count+1
    end
    if catalog_count~=length then return failure('catalog_invalid') end
    for _i,chapter in ipairs(chapters) do
        local key=uid(chapter)
        if not text(key,256) or seen[key] then return failure('catalog_ambiguous') end
        if chapter.files~=nil and type(chapter.files)~='table' then return failure('catalog_invalid') end
        seen[key]=true
        if key==input.chapter_uid then current=chapter end
    end
    if not current then return failure('source_unavailable') end
    local source,reason
    if read_saved_source then
        source,reason=read_saved_source(input.file,input.file_id)
        if source and source.identity.file_id~=input.file_id then return failure('file_changed') end
    else
        if not Access.is_cached_chapter(input.cached_chapters,input.chapter_uid,input.file) then
            return failure('source_unavailable')
        end
        source,reason=read(input.file,input.book_id,input.chapter_uid,input.file_id,reader,input.earlier_version)
    end
    if not source then return failure(reason or 'source_unavailable') end
    local render_path=source.combined and source.combined.render_path or M.RENDER_PATH
    local native=Links.native_uri_key(render_path,input.native_uri,input.fragment_number)
    if not native then return failure('link_unsupported') end
    local scan=Footnotes.scan_links(source.html,current)
    local plan,planned
    for _i,href in ipairs(scan.link_hrefs) do
        if Links.rebased_href(render_path,href)==native then
            plan=plan or Links.catalog_planner(chapters,scan)
            local candidate=plan(href)
            if not candidate or candidate.uid==input.chapter_uid then return failure('link_unavailable') end
            if planned and (planned.uid~=candidate.uid or planned.anchor~=candidate.anchor) then return failure('link_ambiguous') end
            planned=candidate
        end
    end
    if not planned then return failure('link_unavailable') end
    local result={kind='needs_download',book_id=input.book_id,source_uid=input.chapter_uid,
        source_file_id=source.identity.file_id,source_sha256=source.sha256,source_version=source.identity.book_version,
        target_uid=planned.uid,anchor=planned.anchor,anchor_verified=false}
    local preferred,alternate=Access.cached_chapter_candidates(input.cached_chapters,planned.uid)
    for _,path in ipairs({preferred or false,alternate or false}) do
        if text(path,4096) then
            local target,target_reason=read(path,input.book_id,planned.uid,nil,reader,input.earlier_version)
            if target then
                local bound,bind_reason=bind(result,path,target)
                if bound then
                    result.kind,result.reason='ready',nil
                    for key,value in pairs(bound) do result[key]=value end
                    return result
                end
                if result.kind~='unavailable' then result.kind,result.reason='unavailable',bind_reason end
            elseif not result.reason then result.reason=target_reason end
        end
    end
    return result
end
M.read=read
return M
