package.path='./?.lua;' .. package.path
package.preload['logger']=function() return {info=function() end,warn=function() end,err=function() end,dbg=function() end} end
local Worker=require('weread.lib.chapter_link_worker')
local Identity=require('weread.lib.book_file_identity')
local Crypto=require('weread.lib.crypto')
local checks=0
local function expect(value,message) checks=checks+1;assert(value,message) end
local chapters={{chapterUid=191,files={'Text/body.xhtml'}},{chapterUid=192,files={'Text/notes.xhtml'}}}
local body='<p>正文<a id="ref" epub:type="noteref" href="notes.xhtml#note">[1]</a>'
    .. '<a href="../Text/notes.xhtml#note">另一链接</a></p>'
local function package_for(uid,html,version,id)
    local book={bookId=id or '990191',bookVersion=version or 7}
    local raw=Identity.encode(book,{{chapterUid=uid}},Identity.capture(book),Crypto.sha256_hex(html))
    return {[Identity.PATH]=raw,['OEBPS/content.opf']='<package><dc:identifier id="bookid">weread-'
        .. book.bookId .. '-' .. uid .. '</dc:identifier></package>',[Worker.RENDER_PATH]=html}
end
local function setup(source_html,target_html)
    local archives={['/source.epub']=package_for('191',source_html or body),
        ['/target.epub']=package_for('192',target_html or '<aside id="note">图注<img src="note.svg"/></aside>')}
    local input={book_id='990191',chapter_uid='191',file='/source.epub',
        file_id=Identity.decode(archives['/source.epub'][Identity.PATH]).file_id,
        native_uri='OEBPS/text/notes.xhtml#note',chapters=chapters,
        cached_chapters={['191']='/source.epub',['192']='/target.epub'}}
    local reads={}
    local function read(path,wanted)
        expect(wanted[Identity.PATH]==Identity.MAX_BYTES and wanted[Worker.RENDER_PATH]>0,'reads are bounded and request source identity')
        reads[#reads+1]=path
        return archives[path]
    end
    return input,archives,read,reads
end
local function fresh(...)
    local values={setup(...)}
    return values[1],values[3],values[4]
end
local input,archives,read,reads=setup()
local result=Worker.prepare(input,read)
expect(result.kind=='ready' and result.target_uid=='192' and result.target_path=='/target.epub','cached target prepared')
expect(result.anchor=='note' and result.anchor_verified==true,'actual target anchor verified')
expect(result.source_file_id==input.file_id and result.source_sha256==Crypto.sha256_hex(body),'source identity and member digest retained')
expect(#reads==2 and result.target_file_id==Identity.decode(archives['/target.epub'][Identity.PATH]).file_id,'independent target identity checked')
expect(result.html==nil and result.upload_verified~=true,'no body or cloud upload grant returned')
do
    local old,members,read_archive=setup()
    local function sealed(uid,html,version,source_uid)
        local epub=package_for(uid,html,version)
        local source=require('weread.lib.protocol').reader_url(old.book_id,source_uid or uid)
        epub['OEBPS/content.opf']=epub['OEBPS/content.opf']:gsub('</package>',
            '<dc:source>'..source..'</dc:source><spine><itemref idref="chapter"/></spine></package>')
        return epub
    end
    old.earlier_version=7
    old.cached_chapters['192']=nil
    members['/source.epub']=sealed('191',body,7)
    local link=Worker.prepare(old,read_archive)
    expect(link.kind=='needs_download' and link.source_version==7,'earlier source still resolves its original link')
    link.exact_version=true
    members['/target.epub']=sealed('192','<p id="note">Original note</p>',7)
    expect(Worker.bind_target(link,'/target.epub',read_archive).anchor_verified,'exact older single-chapter target is verified')
    for _,version in ipairs({0,8}) do
        members['/target.epub']=sealed('192','<p id="note">Wrong edition</p>',version)
        local target,reason=Worker.bind_target(link,'/target.epub',read_archive)
        expect(not target and reason=='version_mismatch','newer and unknown copies cannot satisfy an earlier link')
    end
    members['/target.epub']=sealed('192','<p id="note">Conflicting chapter</p>',7,'191')
    expect(not Worker.bind_target(link,'/target.epub',read_archive),'conflicting target spine identity cannot transfer the reader')
    members['/source.epub']=sealed('191',body,7,'192')
    expect(Worker.prepare(old,read_archive).reason=='chapter_mismatch','conflicting older source cannot establish link history')
end
do
    local legacy,members,read_archive,visited=setup()
    legacy.cached_chapters[191]=legacy.file
    legacy.cached_chapters['191']='/stale-source.epub'
    legacy.cached_chapters[192]='/target.epub'
    legacy.cached_chapters['192']='/stale-target.epub'
    members['/stale-target.epub']=package_for('192','<p>没有目标锚点</p>')
    local recovered=Worker.prepare(legacy,read_archive)
    expect(recovered.kind=='ready' and recovered.target_path=='/target.epub' and recovered.anchor_verified
        and recovered.reason==nil and #visited==3 and visited[1]==legacy.file
        and visited[2]=='/stale-target.epub','verified numeric aliases must work for both ends of the link')
    members['/target.epub']=package_for('192','<p id="note">冲突版本</p>',8)
    recovered=Worker.prepare(legacy,read_archive)
    expect(recovered.kind=='unavailable' and recovered.reason=='anchor_missing',
        'a conflicting alternate cannot bypass the preferred anchor failure')
end
local Links=require('weread.lib.book_link_paths')
local unknown_index=Links.build({['191']={chapter=chapters[1],anchors={ref=true}},
    ['192']={chapter=chapters[2],anchors={},anchors_unknown=true}},chapters,{['192']='chapter-002.xhtml'})
expect(Links.plan(unknown_index,'191','notes.xhtml#note').anchor_verified==false,'catalog planning retains unknown anchor status')
expect(Links.resolve(unknown_index,'191','notes.xhtml#note')==nil,'unknown catalog anchor cannot authorize an existing-package link')
input.native_uri='OEBPS/Text/notes.xhtml#note'
expect(Worker.prepare(input,read).kind=='ready','native normalized relative URI matched to original href')
input,read,reads=fresh();input.cached_chapters['192']=nil
result=Worker.prepare(input,read)
expect(result.kind=='needs_download' and result.target_uid=='192' and result.anchor_verified==false and #reads==1,
    'uncached catalog plan is not anchor proof')
local bound=assert(Worker.bind_target(result,'/target.epub',read))
expect(bound.anchor_verified and bound.target_path=='/target.epub' and not result.anchor_verified,
    'staged chapter provided separate archive proof without changing the source plan')
local native={path='/native.epub',file_id=string.rep('a',64),book_version=7}
local rendered='<aside id="n&#111;te">墨水屏原文</aside>'
local native_bound=assert(Worker.bind_saved(result,native,rendered))
expect(native_bound.anchor_verified and native_bound.target_path==native.path and native_bound.target_file_id==native.file_id
    and native_bound.target_sha256==Crypto.sha256_hex(rendered) and not native_bound.html,
    'saved native chapter binds its literal anchor, verified identity and render digest')
local _,native_problem=Worker.bind_saved(result,native,rendered..rendered)
expect(native_problem=='anchor_ambiguous','saved native chapter cannot authorize an ambiguous anchor')
_,native_problem=Worker.bind_saved(result,native,'<p>无锚点</p>')
expect(native_problem=='anchor_missing','saved native chapter cannot authorize a missing anchor')
native.book_version=8
_,native_problem=Worker.bind_saved(result,native,rendered)
expect(native_problem=='version_mismatch','saved native chapter must match the known source version')
input,read,reads=fresh()
input.cached_chapters['191']=nil
local function read_saved_source(path,file_id)
    expect(path==input.file and file_id==input.file_id,'native source provider receives the pinned document identity')
    return {identity={file_id=file_id,book_version=7},html=body,sha256=Crypto.sha256_hex(body)}
end
local native_source=Worker.prepare(input,read,read_saved_source)
expect(native_source.kind=='ready' and native_source.target_uid=='192' and native_source.anchor=='note'
    and #reads==1 and reads[1]=='/target.epub','native source resolves the same catalog without a standard source mapping')
expect(Worker.prepare(input,read,function() return nil,'source_unavailable' end).reason=='source_unavailable',
    'native source must be verified before reading the target')
expect(Worker.prepare(input,read,function() return {identity={file_id=string.rep('b',64)}} end).reason=='file_changed',
    'native source proof for a replaced file cannot authorize a link')
do
    local combined,read_archive=fresh()
    combined.cached_chapters['191']=nil
    combined.chapters={chapters[1],{chapterUid=192,files={'Text/body.xhtml'}}}
    combined.fragment_number=2
    combined.native_uri='#_doc_fragment_2_ note'
    local combined_html='<p><a href="#note">同一原文中的另一章</a></p>'
    local function read_combined()
        return {identity={file_id=combined.file_id,book_version=7},html=combined_html,sha256=Crypto.sha256_hex(combined_html),
            combined={render_path='OEBPS/text/chapter-002.xhtml'}}
    end
    local folded=Worker.prepare(combined,read_archive,read_combined)
    expect(folded.kind=='ready' and folded.target_uid=='192' and folded.anchor=='note',
        'combined source can resolve a fragment to another part of its original file')
    combined.native_uri='#_doc_fragment_1_ note'
    expect(Worker.prepare(combined,read_archive,read_combined).reason=='link_unsupported',
        'fragment from a different rendered member cannot be treated as a source link')
end
input.cached_chapters['192']=nil
result=Worker.prepare(input,read,read_saved_source)
expect(result.kind=='needs_download' and result.target_uid=='192' and not result.anchor_verified,
    'unmapped target from a native source still needs independent anchor proof')
local function staged_archive(uid,html,version)
    return function() return package_for(uid,html,version) end
end
local _,problem=Worker.bind_target(result,'/stage.epub',staged_archive('192','<p id="note">甲</p><p id="note">乙</p>',7))
expect(problem=='anchor_ambiguous','staged archive cannot publish duplicate anchors')
_,problem=Worker.bind_target(result,'/stage.epub',staged_archive('191','<p id="note">别章</p>',7))
expect(problem=='chapter_mismatch','staged archive must belong to the exact target chapter')
_,problem=Worker.bind_target(result,'/stage.epub',staged_archive('192','<p id="note">新版</p>',8))
expect(problem=='version_mismatch','staged archive must match the source chapter version when known')
input,archives,read=setup();archives['/target.epub']=nil
expect(Worker.prepare(input,read).kind=='needs_download','missing cached file requests a fresh download plan')
input,read=fresh();input.file_id=string.rep('b',64)
expect(Worker.prepare(input,read).reason=='file_changed','source replacement rejected')
input,archives,read=setup();archives['/source.epub']=package_for('192',body)
input.file_id=Identity.decode(archives['/source.epub'][Identity.PATH]).file_id
expect(Worker.prepare(input,read).reason=='chapter_mismatch','source OPF chapter must match cached UID')
input,archives,read=setup();archives['/target.epub']=package_for('191','<p id="note">错误章节</p>')
expect(Worker.prepare(input,read).reason=='chapter_mismatch','wrong target chapter is never marked ready')
input,archives,read=setup()
archives['/target.epub']['OEBPS/content.opf']='<package><!-- <dc:identifier>weread-990191-192</dc:identifier> --></package>'
expect(Worker.prepare(input,read).reason=='chapter_mismatch','comment text cannot prove the target chapter identity')
input,archives,read=setup()
archives['/target.epub']['OEBPS/content.opf']='<package><!-- <dc:identifier>wrong</dc:identifier> -->'
    .. '<metadata><dc:identifier id="bookid">weread-990191-192</dc:identifier></metadata></package>'
expect(Worker.prepare(input,read).kind=='ready','real identifier is found without treating comment markup as an ID')
input,archives,read=setup();archives['/target.epub']=package_for('192','<p id="note">其他账号书籍</p>',7,'different-book')
expect(Worker.prepare(input,read).kind=='needs_download','foreign archive identity not accepted')
input,archives,read=setup();archives['/target.epub']=package_for('192','<p id="note">新版</p>',8)
local conflicting=Worker.prepare(input,read)
expect(conflicting.kind=='unavailable' and conflicting.reason=='version_mismatch' and conflicting.target_uid=='192'
    and not conflicting.anchor_verified,'conflicting observed version leaves only the verified route for alternate local copies')
input,archives,read=setup();archives['/target.epub']=package_for('192','<p id="note">旧缓存</p>',0)
expect(Worker.prepare(input,read).kind=='ready','unknown version remains local reading only')
input,read=fresh(nil,'<p id="another">没有目标</p>')
expect(Worker.prepare(input,read).reason=='anchor_missing','missing actual target rejected')
input,read=fresh(nil,'<p id="note">甲</p><p id="note">乙</p>')
expect(Worker.prepare(input,read).reason=='anchor_ambiguous','duplicate actual target rejected')
local fake_anchors='<!-- <p id="note">伪锚点</p> --><![CDATA[<p id="note">伪锚点</p>]]>'
    .. '<SCRIPT><p id="note">伪锚点</p></SCRIPT><STYLE><p id="note">伪锚点</p></STYLE>'
    .. '<a id="different" name="note">另一个锚点</a>'
input,read=fresh(nil,fake_anchors)
expect(Worker.prepare(input,read).reason=='anchor_missing','ignored markup and shadowed names cannot prove the target anchor')
input,read=fresh(nil,fake_anchors .. [[<a title="甲 > 乙" name='note'>命名锚点</a>]])
expect(Worker.prepare(input,read).kind=='ready','a single real named anchor with a quoted angle bracket is recognized')
input,read=fresh(nil,'<p id="note">甲</p><span id="n&#111;te"/>')
expect(Worker.prepare(input,read).reason=='anchor_ambiguous','literal and entity-encoded IDs both count as matches')
input,read=fresh();input.native_uri='OEBPS/text/forged.xhtml#note'
local catalog_planner=Links.catalog_planner
Links.catalog_planner=function() error('constructed a catalog index without a source link') end
expect(Worker.prepare(input,read).reason=='link_unavailable','URI must occur in the actual source chapter')
Links.catalog_planner=catalog_planner
input,read=fresh();input.native_uri='https://example.org/notes.xhtml#note'
expect(Worker.prepare(input,read).reason=='link_unsupported','external links not claimed')
input,read=fresh();input.cached_chapters['191']='/different.epub'
expect(Worker.prepare(input,read).reason=='source_unavailable','source cache mapping must still match')
input,read=fresh();input.chapters={chapters[1],chapters[1],chapters[2]}
expect(Worker.prepare(input,read).reason=='catalog_ambiguous','duplicate catalog UIDs rejected')
input,read=fresh();input.chapters={chapters[1],chapters[2],[4]={chapterUid=193,files={'Text/notes.xhtml'}}}
expect(Worker.prepare(input,read).reason=='catalog_invalid','sparse catalog cannot hide a conflicting file owner')
input,read=fresh();input.chapters={chapters[1],{chapterUid=192,files='not a list'}}
expect(Worker.prepare(input,read).reason=='catalog_invalid','malformed file metadata rejected')
input,read=fresh('<p><a href="notes.xhtml">注释章</a></p>','<p>章首，无锚点</p>');input.native_uri='OEBPS/text/notes.xhtml'
result=Worker.prepare(input,read)
expect(result.kind=='ready' and result.anchor==nil,'file-only citation prepared for chapter top')
input,read=fresh('<a href="notes.xhtml#%E4%B8%AD">资料</a>','<p id="&#x4E2D;">中文</p>')
input.native_uri='OEBPS/text/notes.xhtml#中'
result=Worker.prepare(input,read)
expect(result.kind=='ready' and result.anchor=='中','URI and XML numeric entity resolve to actual Unicode ID')
input,read=fresh('<a href="notes.xhtml#literal%252A">原文</a>','<p id="literal%2A">百分号锚点</p>')
input.native_uri='OEBPS/text/notes.xhtml#literal%2A'
expect(Worker.prepare(input,read).kind=='ready','native external fragment is not URI-decoded a second time')
input,read=fresh('<a href="#note">跨片段</a>','<p id="note">相同原文件另一片段</p>')
input.chapters={{chapterUid=191,files={'Text/shared.xhtml'}},{chapterUid=192,files={'Text/shared.xhtml'}}}
input.native_uri='#_doc_fragment_0_ note'
expect(Worker.prepare(input,read).kind=='ready','same original XHTML split into two independent EPUBs')
input,read,reads=fresh('<a href="notes.xhtml#note">资料</a>')
input.chapters={{chapterUid=191,files={'Text/body.xhtml','Other/body.xhtml'}},chapters[2]}
expect(Worker.prepare(input,read).reason=='link_unavailable' and #reads==1,
    'only one of two possible source directories resolved the link')
input,read,reads=fresh('<a href="notes.xhtml#note">资料</a>')
input.chapters={chapters[1],chapters[2],{chapterUid=193,files={'/Text/nested/../notes.xhtml'}}}
expect(Worker.prepare(input,read).reason=='link_unavailable' and #reads==1,
    'two catalog chapters normalize to the same target path')
input,read=fresh('<a href="notes.xhtml#note">资料</a>')
local synthetic_source={chapterUid=191,chapterIdx=1}
input.chapters={synthetic_source,chapters[2]}
expect(Worker.prepare(input,read).kind=='ready','a source without an original file can use a unique basename')
input.chapters[3]={chapterUid=193,files={'Other/notes.xhtml'}}
expect(Worker.prepare(input,read).reason=='link_unavailable','a source without an original file rejects a basename collision')
input.chapters[2]={chapterUid=192,files={'notes.xhtml'}}
expect(Worker.prepare(input,read).kind=='ready','the exact root path takes precedence over a basename match')
input,read=fresh('<a href="notes.xhtml#note">甲</a><a href="/OEBPS/text/notes.xhtml#note">乙</a>')
input.chapters={chapters[1],chapters[2],{chapterUid=193,files={'OEBPS/text/notes.xhtml'}}}
expect(Worker.prepare(input,read).reason=='link_ambiguous','colliding native URIs cannot choose an arbitrary original href')
input,read=fresh('<!-- <a href="forged.xhtml#note">伪链接</a> --><p>正文</p>');input.native_uri='OEBPS/text/forged.xhtml#note'
expect(Worker.prepare(input,read).reason=='link_unavailable','comment text cannot authorize a link')
input,read=fresh('<div id="large">' .. string.rep('长正文',3000) .. '<a href="notes.xhtml#note">注释</a></div>')
package.loaded.logger.warn=function() error('source-derived logging forbidden') end
expect(Worker.prepare(input,read).kind=='ready','link-only inspection never cleans/logs oversized private note prose')
expect(Worker.prepare({}).reason=='input_invalid','invalid worker envelope rejected')
print('chapter_link_worker_spec: ' .. checks .. ' checks passed')
