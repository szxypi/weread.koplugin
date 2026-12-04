package.path='./?.lua;'..package.path
package.preload.util=function() return {htmlEntitiesToUtf8=function(s) return s:gsub('&amp;','&') end} end
local Fixture=require('spec.helpers.thought_edit_fixture')
local codec=Fixture.codec()
local saved={book_id='41',updated={},chapters={}}
local writes,fetches=0,0
package.preload['weread.lib.my_cloud_marks_store']=function() return {
    new=function() return {read=function() return saved end,write=function() writes=writes+1 end} end,
} end
local Marks=require('weread.lib.my_cloud_marks')
Marks.fetch=function(_client,book,options)
    fetches=fetches+1;assert(book=='41' and options.native.accessToken=='synthetic')
    if options.native.fail then error('private failure') end
    return {book_id=book,updated={},chapters={},fresh=true}
end
local Task=require('weread.lib.personal_mark_task')
local Crypto=require('weread.lib.crypto')
local Source=require('weread.lib.position_source')
local Identity=require('weread.lib.book_file_identity')
local checks=0
local function expect(value,message) checks=checks+1;assert(value,message or ('check '..checks)) end
local offline=Task.load(codec,{},'41',nil,false)
expect(offline.snapshot==saved and not offline.refreshed and fetches==0)
local access={accessToken='synthetic',renewal_pending=true}
Task.load(codec,{},'41',access,true);expect(fetches==0,'pending renewal dispatched a request')
access.renewal_pending=false
local fresh=Task.load(codec,{},'41',access,true)
expect(fresh.refreshed and fresh.snapshot.fresh and fresh.previous==nil,'worker returned duplicate large snapshots')
access.fail=true
expect(Task.load(codec,{},'41',access,true).snapshot==saved,'network failure lost offline snapshot')
expect(fetches==2 and writes==0,'load wrote cache or retried authorization')
local raw='<html><body><p>Unique &amp; selected <b>text</b> content that remains intact.</p></body></html>'
local book,chapter={book_id='41',bookVersion=7},{chapterUid='2'}
local path='OEBPS/text/chapter.xhtml'
local root=Identity.encode(book,{chapter},Identity.capture(book),Crypto.sha256_hex(raw))
local metadata=assert(Source.bind(assert(Source.capture(book,chapter,raw,'web_xhtml')),assert(Identity.decode(root)),path,Crypto.sha256_hex(raw)))
local members={[Identity.PATH]=root,[Source.meta_path('2')]=metadata,[Source.path_meta_path(path)]=metadata,
    [Source.raw_path(Crypto.sha256_hex(raw))]=raw,[path]=raw}
local reads=0
local function archive(file,wanted)
    reads=reads+1;assert(file=='/cached.epub');local result={}
    for name,limit in pairs(wanted) do if members[name] then assert(#members[name]<=limit);result[name]=members[name] end end
    return result
end
local row={bookmarkId='synthetic-own',type=1,chapterUid=2,markText='Unique & selected text',range='15-48'}
local result=Task.prepare('/cached.epub','41',metadata,{row},archive)
expect(#result.rows==1 and result.rows[1].bookmarkId==row.bookmarkId and reads==1)
expect(result.rows[1].raw==nil and result.rows[1].markText==nil,'private source leaked from worker')
expect(result.rows[1].first_anchor.co<result.rows[1].last_anchor.co,'both span boundaries were not prepared')
local Thought=require('weread.lib.thought_edit_contract')
local identity='selection:2:'..row.range..':'..Crypto.sha256_hex(raw)
local anchored={bookmarkId=identity,type=1,chapterUid=2,range=row.range,markText=row.markText}
local draft={bookmarkId='\2'..identity,type=1,chapterUid=2,range=row.range,draft_reference=identity,
    draft_thought_hash=Thought.reference_hash('create',anchored)}
local projected=Task.prepare('/cached.epub','41',metadata,{draft,row},archive)
expect(#projected.rows==2 and projected.rows[1].bookmarkId==draft.bookmarkId and projected.rows[1].draft_quote==row.markText
    and not projected.rows[2].draft_quote and not draft.markText,'draft resolution did not enforce separate bounded references')
local original_hash=draft.draft_thought_hash;draft.draft_thought_hash=Crypto.sha256_hex('changed')
expect(#Task.prepare('/cached.epub','41',metadata,{row,draft},archive).rows==1,'a mismatched draft hash hid the saved highlight or projected the draft')
draft.draft_thought_hash=original_hash;draft.draft_reference=identity:gsub('[a-f0-9]+$',string.rep('a',64))
expect(#Task.prepare('/cached.epub','41',metadata,{draft},archive).rows==0,'a different source edition gained a draft')
local Coordinates=require('weread.lib.source_coordinates')
local build,builds=Coordinates.build,0
Coordinates.build=function(...) builds=builds+1;return build(...) end
local invalid=Fixture.clone(row);invalid.markText='Changed quotation'
local multiple=Task.prepare('/cached.epub','41',metadata,{invalid,row,row},archive)
Coordinates.build=build
expect(#multiple.rows==2 and builds==1,'batch did not independently validate rows with one source map')
for _i,key in ipairs({Identity.PATH,Source.meta_path('2'),Source.path_meta_path(path),Source.raw_path(Crypto.sha256_hex(raw)),path}) do
    local previous=members[key];members[key]='changed'
    expect(not pcall(Task.prepare,'/cached.epub','41',metadata,{row},archive),'corrupt source member accepted')
    members[key]=previous
end
expect(not pcall(Task.prepare,'/cached.epub','99',metadata,{row},archive),'foreign book accepted')
local wrong=Fixture.clone(row);wrong.markText='Changed quotation'
expect(#Task.prepare('/cached.epub','41',metadata,{wrong},archive).rows==0,'changed quote accepted')
wrong=Fixture.clone(row);wrong.chapterUid=3
expect(#Task.prepare('/cached.epub','41',metadata,{wrong},archive).rows==0,'foreign chapter accepted')
local many={};for n=1,Task.BATCH+1 do many[n]=row end
expect(not pcall(Task.prepare,'/cached.epub','41',metadata,many,archive),'unbounded source batch accepted')
local span=result.rows[1]
local verified=Task.verify{{bookmarkId=row.bookmarkId,text='Unique & selected\ntext',normalized_sha256=span.normalized_sha256},
    {bookmarkId='bad',text='Unique & changed text',normalized_sha256=span.normalized_sha256},
    {bookmarkId='too-large',text=string.rep('a',Task.MAX_NATIVE_BYTES+1),normalized_sha256=span.normalized_sha256}}
expect(#verified==1 and verified[1]==row.bookmarkId,'native full-span verification accepted changed text')
expect(#Task.verify(many)==0,'unbounded native verification accepted')
local point={bookmarkId='synthetic-point',type=0,chapterUid=2,range='15',markText='Unique & selected text'}
local mixed=Task.prepare('/cached.epub','41',metadata,{row,point},archive)
expect(#mixed.rows==2 and mixed.rows[2].bookmark==true and mixed.rows[1].bookmark==nil)
expect(mixed.rows[2].anchor.co==15 and mixed.rows[2].anchor.point_offset==0,'bookmark point shifted')
expect(not mixed.rows[2].first_anchor and not mixed.rows[2].last_anchor and not mixed.rows[2].normalized_sha256,
    'point bookmark was converted into a text range')
for _i,field in ipairs({'range','markText','chapterUid'}) do
    local bad=Fixture.clone(point);bad[field]=({range='15-48',markText='changed',chapterUid=3})[field]
    expect(#Task.prepare('/cached.epub','41',metadata,{bad},archive).rows==0,'invalid bookmark received a DOM anchor')
end
local missing=Fixture.clone(point);missing.markText=nil
expect(#Task.prepare('/cached.epub','41',metadata,{missing},archive).rows==1,'preview-less exact point unavailable')
local imported_book={book_id='CB_Synthetic',bookVersion=7}
local imported_root=Identity.encode(imported_book,{chapter},Identity.capture(imported_book),Crypto.sha256_hex(raw))
local imported_meta=assert(Source.bind(assert(Source.capture(imported_book,chapter,raw,'web_xhtml')),
    assert(Identity.decode(imported_root)),path,Crypto.sha256_hex(raw)))
members[Identity.PATH]=imported_root;members[Source.meta_path('2')]=imported_meta;members[Source.path_meta_path(path)]=imported_meta
local imported=Task.prepare('/cached.epub','CB_Synthetic',imported_meta,{row,point},archive)
expect(#imported.rows==2 and imported.rows[1].normalized_sha256==span.normalized_sha256
    and imported.rows[2].bookmark==true,'imported source produced different validated highlight or bookmark')
expect(#Task.prepare('/cached.epub','CB_Synthetic',imported_meta,{missing},archive).rows==0,
    'imported preview-less bookmark gained an indicator')
expect(#Task.prepare('/cached.epub','CB_Synthetic',imported_meta,{wrong},archive).rows==0,
    'foreign imported chapter gained a highlight')
local txt_prefix='A self-authored test begins with one emoji: 😀.\n'
local txt_quote='A unique synthetic passage for testing a plain text highlight.'
local txt=txt_prefix..txt_quote..'\nA separate sentence provides context.'
local rendered='<html><body><p>Synthetic rendered TXT.</p></body></html>'
local txt_root=Identity.encode(imported_book,{chapter},Identity.capture(imported_book),Crypto.sha256_hex(rendered))
local txt_meta=assert(Source.bind(assert(Source.capture(imported_book,chapter,txt,'web_txt')),
    assert(Identity.decode(txt_root)),path,Crypto.sha256_hex(rendered)))
members={[Identity.PATH]=txt_root,[Source.meta_path('2')]=txt_meta,[Source.path_meta_path(path)]=txt_meta,
    [Source.raw_path(Crypto.sha256_hex(txt))]=txt,[path]=rendered}
local txt_row={bookmarkId='synthetic-txt-highlight',type=1,chapterUid=2,range='48-110',markText=txt_quote}
local txt_output=Task.prepare('/cached.epub','CB_Synthetic',txt_meta,{txt_row,point},archive)
expect(#txt_output.rows==1 and txt_output.rows[1].first_anchor.co==48 and txt_output.rows[1].last_anchor.co==110,
    'verified TXT highlight or mismatched TXT bookmark changed')
local txt_point={bookmarkId='synthetic-txt-bookmark',type=0,chapterUid=2,range='48',markText=txt_quote}
local txt_mixed=Task.prepare('/cached.epub','CB_Synthetic',txt_meta,{txt_row,txt_point},archive)
expect(#txt_mixed.rows==2 and txt_mixed.rows[2].bookmark and txt_mixed.rows[2].anchor.co==48,
    'verified TXT bookmark indicator missing')
wrong=Fixture.clone(txt_row);wrong.range='49-111'
expect(#Task.prepare('/cached.epub','CB_Synthetic',txt_meta,{wrong},archive).rows==0,'mismatched TXT highlight displayed')
members[Source.raw_path(Crypto.sha256_hex(txt))]='changed'
expect(not pcall(Task.prepare,'/cached.epub','CB_Synthetic',txt_meta,{txt_row},archive),'changed TXT source displayed')
print('personal_mark_task_spec: '..checks..' checks passed')
