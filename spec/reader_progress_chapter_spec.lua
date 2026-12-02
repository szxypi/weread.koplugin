-- Re-read chapter data; never navigate using a stale hydrated book table.
package.path='./?.lua;'..package.path
local catalog,book
package.preload['weread.lib.content']=function() return {load_catalog_cache=function(_,_,target)
    target.chapters=catalog;return catalog
end} end
local Resolve=require('weread.lib.reader_progress_chapter')
local baseline={book_id='1',bookVersion=1,cache_dir='/cache/1',cached_chapters={['2']='/2.epub'}}
local expected={book=baseline,book_id='1',file='/2.epub',index=2,current='2',previous='1',next='3'}
local host={settings={get_book=function() return book end},library_db={},
    getChapterInfoFromFile=function(_,entry,file)
        for i,row in ipairs(entry.chapters) do if entry.cached_chapters[tostring(row.chapterUid)]==file then return i,row,false end end
    end}
local function reset()
    catalog={{chapterUid='1'},{chapterUid='2'},{chapterUid='3'}}
    book={book_id='1',bookVersion=1,cache_dir='/cache/1',cached_chapters={['2']='/2.epub'}}
end
reset();local fresh,target=Resolve.resolve(host,expected,-1)
assert(fresh==book and fresh~=baseline and target==catalog[1])
assert(select(2,Resolve.resolve(host,expected,1))==catalog[3])
book.bookVersion=2;assert(not Resolve.resolve(host,expected,1));reset()
book.cached_chapters['2']='/different.epub';assert(not Resolve.resolve(host,expected,1));reset()
catalog[3].chapterUid='4';assert(not Resolve.resolve(host,expected,1));reset()
catalog[1],catalog[2]=catalog[2],catalog[1];assert(not Resolve.resolve(host,expected,1));reset()
catalog[3].chapterUid='2';expected.next='2';assert(not Resolve.resolve(host,expected,1));expected.next='3';reset()
catalog[4]={chapterUid='3'};assert(not Resolve.resolve(host,expected,1),'ambiguous target chapter accepted');reset()
catalog[3].chapterUid=9007199254740992;assert(not Resolve.resolve(host,expected,1),'inexact numeric chapter accepted');reset()
local cached=catalog;catalog=nil;host.library_db.getChapters=function() return cached end
assert(select(2,Resolve.resolve(host,expected,1))==cached[3])
assert(not Resolve.resolve(host,{book=baseline,book_id='1'},1) and not Resolve.resolve(host,expected,0))

local Identity=require('weread.lib.book_file_identity')
local Crypto=require('weread.lib.crypto')
reset()
catalog[4]={chapterUid='4'};catalog[5]={chapterUid='5'}
local opf='<manifest><item id="chapter_2" href="text/chapter-001.xhtml"/>'
    ..'<item id="chapter_4" href="text/chapter-002.xhtml"/></manifest>'
    ..'<spine><itemref idref="chapter_2"/><itemref idref="chapter_4"/></spine>'
local identity=Identity.encode(book,{catalog[2],catalog[4]},Identity.capture(book),Crypto.sha256_hex('text'))
local proof={kind='combined',order={'chapter_2','chapter_4'},items={chapter_2=true,chapter_4=true},
    file_id=Identity.decode(identity).file_id,book_version=1,opf_hash=Crypto.sha256_hex(opf)}
local document={file='/combined.epub'}
local page_flow=0
local render_path='OEBPS/text/chapter-001.xhtml'
function document:getDocumentFileContent(path) return path==Identity.PATH and identity or opf end
function document:getCurrentPage() return 12 end
function document:getCurrentPos() return 240 end
function document:getPageCount() return 24 end
function document:getPageXPointer() return '/body/DocFragment[1]/body/p.0' end
function document:getNormalizedXPointer(value) return value end
function document:getHTMLFromXPointers() return '<DocFragment Source="'..render_path..'">' end
function document:getPageFlow() return page_flow end
local Snapshot=require('weread.lib.cached_catalog_snapshot')
assert(Snapshot.matches_document(document,'1',1) and not Snapshot.matches_document(document,'1',2)
    and not Snapshot.matches_document(document,'2',1),'saved chapter order accepted the wrong book or version')
host.ui={document=document,getCurrentPage=document.getCurrentPage,handleEvent=function() end}
host.getChapterInfoFromFile=function() return nil,nil,true,true,proof end
local at_end={book=baseline,book_id='1',file=document.file,index=4,current='4',previous='3',next='5',
    combined_file=proof.file_id,combined_opf=proof.opf_hash}
assert(select(2,Resolve.resolve(host,at_end,1))==catalog[5],'partial EPUB lost its immediate successor')
assert(not Resolve.resolve(host,at_end,-1),'a file-end check permitted backwards navigation')
catalog[5].chapterUid='6';assert(not Resolve.resolve(host,at_end,1),'changed successor was accepted')
catalog[5].chapterUid='5'
catalog[6]={chapterUid='5'};assert(not Resolve.resolve(host,at_end,1),'duplicate successor was accepted');catalog[6]=nil
catalog[2],catalog[4]=catalog[4],catalog[2]
assert(not Resolve.resolve(host,at_end,1),'reordered partial file agreed with the catalog')
catalog[2],catalog[4]=catalog[4],catalog[2]
page_flow=1;assert(not Resolve.resolve(host,at_end,1),'nonlinear footnote end advanced to a new chapter');page_flow=0
proof.book_version=2;assert(not Resolve.resolve(host,at_end,1),'a different EPUB edition was accepted');proof.book_version=1
local from_viewport={book=baseline,book_id='1',file=document.file,index=2,current='2',previous='1',next='3',
    combined_file=proof.file_id,combined_opf=proof.opf_hash,from_viewport=true}
assert(select(2,Resolve.resolve(host,from_viewport,1))==catalog[3],'partial EPUB skipped the missing next chapter')
assert(select(2,Resolve.resolve(host,from_viewport,-1))==catalog[1],'partial EPUB lost the previous chapter')
render_path='OEBPS/text/chapter-002.xhtml'
assert(not Resolve.resolve(host,from_viewport,1),'changed chapter fragment was accepted')
render_path='OEBPS/text/chapter-001.xhtml'
page_flow=1
assert(not Resolve.resolve(host,from_viewport,1),'a footnote was treated as a chapter')
page_flow=0
opf=opf..' changed'
assert(not Resolve.resolve(host,at_end,1),'the open document did not match the verified file')
assert(not Resolve.resolve(host,from_viewport,-1),'viewport check accepted a replaced EPUB manifest')
do
    reset()
    local source={kind='sqlite',revision='synthetic'}
    require('weread.lib.cached_catalog_snapshot').read=function() return catalog,source end
    local uid='2'
    host.getChapterFileEvidence=function() return {uid=uid} end
    local request={book_id='1',file='/2.epub',direction=1}
    local function offline(selection)
        return Resolve.prepare_adjacent(host,request,selection,function() return 'stamp' end)
    end
    catalog[3].title,catalog[3].chapterIdx,catalog[3].tar='Synthetic title',3,'https://example.invalid/chapter-assets'
    local target_result=assert(offline(expected))
    assert(target_result.status=='target' and target_result.chapter.chapterUid=='3' and target_result.origin_uid=='2',
        'the worker lost the origin of a verified neighbor')
    assert(target_result.chapter.title==catalog[3].title and target_result.chapter.chapterIdx==3
        and target_result.chapter.tar==catalog[3].tar and not target_result.chapters,'worker lost chapter download metadata')
    local navigation=Snapshot.navigation
    local older_order
    Snapshot.navigation=function(_,_,_,earlier)
        if earlier then return older_order,older_order and {kind='retained_order',version=earlier} end
        return catalog,source
    end
    local Protocol=require('weread.lib.protocol')
    local single_opf='<dc:source>'..Protocol.reader_url('1','2')..'</dc:source><spine><itemref idref="chapter"/></spine>'
    local single_identity=Identity.encode(book,{catalog[2]},Identity.capture(book),Crypto.sha256_hex('single'))
    local single={file=request.file,getDocumentFileContent=function(_,path) return path==Identity.PATH and single_identity or single_opf end}
    book.bookVersion,book.cached_file=2,request.file
    request.document_version=Resolve.document_version(single,'1')
    local earlier=assert(offline())
    assert(earlier.earlier_version==1 and earlier.status=='order_unavailable' and earlier.file_uid=='2',
        'a still-mapped earlier chapter offered a step in the current edition catalog')
    older_order={{chapterUid='2'},{chapterUid='4'}}
    earlier=assert(offline())
    assert(earlier.earlier_version==1 and earlier.status=='target' and earlier.chapter.chapterUid=='4',
        'a still-mapped earlier chapter did not use its saved chapter order')
    local one_chapter_combined={file=request.file,getDocumentFileContent=function(_,path)
        if path==Identity.PATH then return single_identity end
        return '<dc:source>'..Protocol.reader_url('1')..'</dc:source><spine><itemref idref="chapter_2"/></spine>'
    end}
    assert(not Resolve.document_version(one_chapter_combined,'1'),
        'a combined EPUB with one chapter was routed as an earlier single chapter')
    book.cached_chapters['3'],book.cached_file=request.file,nil
    book.annotation_documents={[request.file]={clean=true,chapters={{chapterUid='2'}}}}
    assert(not Resolve.earlier_version(book,request.document_version,request.file),
        'a registration overrode an ambiguous chapter mapping')
    Snapshot.navigation=navigation
    book.bookVersion,book.annotation_documents,book.cached_chapters['3'],request.document_version=1,nil,nil,nil

    catalog={{chapterUid='1'},{chapterUid='3'}}
    local missing=assert(offline())
    assert(missing.status=='order_unavailable' and missing.file_uid=='2' and not offline(expected),
        'missing position was treated as the last chapter or lost the current file chapter')
    catalog={{chapterUid='2'},{chapterUid='3'},{chapterUid='3'}}
    assert(offline().status=='order_unavailable','an ambiguous successor was treated as a terminal boundary')
    catalog={{chapterUid='1'},{chapterUid='2'}}
    local ending=assert(offline());assert(ending.status=='last' and ending.origin_uid=='2')
    request.direction=-1;uid='1'
    assert(offline().status=='first')
    catalog[3]={chapterUid='1'}
    assert(offline().status=='order_unavailable','duplicate origin was accepted as the first chapter')
    catalog={}
    missing=assert(offline(expected))
    assert(missing.status=='order_unavailable' and missing.file_uid=='1','a missing catalog suppressed the safe picker')
    host.getChapterFileEvidence=function() return {combined=true,proof=proof} end
    proof.viewport_member='chapter_4'
    missing=assert(offline())
    assert(missing.status=='order_unavailable' and missing.file_uid=='4' and missing.proof.opf_hash==proof.opf_hash,
        'a missing catalog hid the combined file chapter or discarded its evidence')
    proof.viewport_member='chapter_3'
    assert(not offline().file_uid,'a manifest entry outside the spine was accepted as the current chapter')

    catalog={{chapterUid='2'},{chapterUid='4'}}
    proof.items.cover=true;proof.viewport_member='chapter_2'
    request.direction=1
    local selected={book=baseline,index=1,current='2',next='4',from_viewport=true,
        combined_file=proof.file_id,combined_opf=proof.opf_hash}
    target_result=assert(offline(selected))
    assert(target_result.status=='target' and target_result.chapter.chapterUid=='4','complete EPUB rejected an explicit chapter step')
    assert(offline().status=='last','complete EPUB end advanced to another file')
    proof.viewport_member=nil;request.viewport_path='OEBPS/text/cover.xhtml'
    selected.index,selected.current,selected.next=0,nil,'2'
    assert(assert(offline(selected)).chapter.chapterUid=='2','the cover did not lead to the first chapter')
    request.direction=-1;assert(not offline(selected),'the cover offered a previous chapter')
    request.direction=1;request.viewport_path='OEBPS/text/other.xhtml'
    assert(not offline(selected),'an unknown page was treated as the cover')

    catalog[3]={chapterUid='5'}
    proof.items.chapter_5=true;proof.order[3]='chapter_5';proof.viewport_member='chapter_2'
    proof.rendered_paths={chapter_4='OEBPS/text/chapter-002.xhtml',chapter_5='OEBPS/text/chapter-003.xhtml'}
    local Claims=require('weread.lib.chapter_cache_claim')
    local original=Claims.chapter_readable
    local readable=true
    Claims.chapter_readable=function(_,_,chapter_uid) assert(chapter_uid=='4');return readable end
    selected.index,selected.current,selected.previous,selected.next=2,'4','2','5'
    selected.from_trailing_view=true
    request.trailing_path=proof.rendered_paths.chapter_4
    assert(assert(offline(selected)).chapter.chapterUid=='5','opening the facing page again prevented forward reading')
    readable=false
    assert(not offline(selected),'a failed facing-page check hid the adjacent chapter')
    request.trailing_path=proof.rendered_paths.chapter_5;readable=true
    assert(not offline(selected),'an unrelated facing page hid the adjacent chapter')
    Claims.chapter_readable=original
end
print('reader_progress_chapter_spec: independent catalog and mapping checks passed')
