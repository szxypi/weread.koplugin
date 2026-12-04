-- Actual SQLite with a deterministic fixture codec; no network or personal data.
package.path='./?.lua;'..package.path
local helper=require('spec.helpers.annotation_test_store')
local json=require('json')
local Crypto=require('weread.lib.crypto')
local Store=require('weread.lib.native_direct_catalog_store')
local scope={vid='123',epoch=1}
local current_scope=scope
local owner=require('weread.lib.native_position_contract').account_key(scope.vid)
local db_path=os.tmpname()
local library={accountKey=function() return owner end,
    open=function() return helper.connect(db_path) end,openRead=function() return helper.connect(db_path) end}
local settings={auth_scope_matches=function(_,value) return value==current_scope end}
local codec={json_encode=function(_,value) return json.encode(value) end,
    json_decode=function(_,value) return json.decode(value) end}
local live=function() return true end
local digest=Crypto.sha256_hex('catalog-0')
local catalog={book_id='42',version=7,reading_digest=digest,chapters={
    {chapterUid='11',wordCount=100,wordCountKnown=true},
    {chapterUid='12',wordCount=200,wordCountKnown=true},
    {chapterUid='13',wordCount=700,wordCountKnown=true},
}}
local entry={owner=Crypto.sha256_hex('native-direct-account\0'..scope.vid),book_id='42',chapter_uid='12',
    book_version=7,chapter_idx=1,title='Fixture',missing_images=0,text_digest=string.rep('b',64),
    source_sha256=string.rep('c',64),key=string.rep('d',64),copy=0,catalog_sha256=digest,
    catalog_order=2,catalog_count=3,catalog_prev='11',catalog_next='13'}
assert(not Store.read(library,settings,codec,scope,entry,live),'missing table returned a catalog')
assert(not Store.read_weights(library,settings,codec,scope,entry,live),'missing table returned weights')
assert(Store.save(library,settings,codec,scope,catalog,live),'catalog save failed')
local first=assert(Store.read(library,settings,codec,scope,entry,live))
assert(not Store.read_download_catalog(library,settings,codec,scope,'42',live),
    'the old progress outline supplied download permissions')
local download_model={book_id='42',version=7,reading_digest=digest,chapters={
    {chapterUid='11',title='Selectable',downloadable=true,chapterIdx=0},
    {chapterUid='12',title='Unavailable',downloadable=false,chapterIdx=1},
}}
local download_digest=assert(Store.save_download_catalog(library,settings,codec,scope,download_model,live))
local download,receipt=Store.read_download_catalog(library,settings,codec,scope,'42',live)
assert(download.chapters[1].title=='Selectable' and download.chapters[1].downloadable
    and not download.chapters[2].downloadable and receipt==download_digest
    and Store.download_catalog_current(library,settings,scope,'42',receipt,live))
local other_scope={vid='456',epoch=1}
current_scope=other_scope
assert(not Store.read_download_catalog(library,settings,codec,other_scope,'42',live)
    and not Store.download_catalog_current(library,settings,scope,'42',receipt,live))
current_scope=scope
download_model.version=8
assert(Store.save_download_catalog(library,settings,codec,scope,download_model,live))
assert(not Store.download_catalog_current(library,settings,scope,'42',receipt,live),'a replaced download catalog stayed current')
assert(first.chapters[2].words==200 and math.abs(Store.estimate(first,entry,50)-20)<1e-9)
local weights=assert(Store.read_weights(library,settings,codec,scope,entry,live))
assert(weights.before==100 and weights.chapter==200 and weights.total==1000 and weights.chapters==nil)
assert(Store.estimate_from_weights(weights,50)==Store.estimate(first,entry,50))
assert(first.schema==1 and Store.saved_orders(first,{entry})[1]==2,'an older snapshot lost its verified chapter order')
local plan={book_id='42',version=7,digest=digest,count=3,first=2,last=3}
local open_read,read_count=library.openRead,0
library.openRead=function(self) read_count=read_count+1;return open_read(self) end
local lookup=Store.plan_chapter_lookup(library,settings,codec,scope,plan,live)
assert(read_count==0 and lookup('12')==2 and lookup('11')==nil and lookup('13')==3 and read_count==1,
    'download recovery read the catalog eagerly or more than once, or used chapters outside the range')
plan.count=2
lookup=Store.plan_chapter_lookup(library,settings,codec,scope,plan,live)
assert(not lookup('12'),'a different catalog length supplied a download range')
library.openRead=open_read
local unlinked={}
for key,value in pairs(entry) do if not key:match('^catalog_') then unlinked[key]=value end end
assert(not Store.read_reference(library,settings,codec,scope,unlinked,live),'an old entry without a digest acquired a catalog')
unlinked.source_catalog_sha256=digest
local function reference() return Store.read_reference(library,settings,codec,scope,unlinked,live) end
local recovered=assert(reference())
assert(recovered.catalog_order==2 and recovered.catalog_prev=='11' and recovered.catalog_next=='13'
    and not unlinked.catalog_order,'reference recovery changed the actual entry')
local function progress() return Store.read_weights(library,settings,codec,scope,unlinked,live) end
local recovered_weights,progress_reference=progress()
assert(Store.estimate_from_weights(recovered_weights,50)==20 and progress_reference.catalog_order==2
    and progress_reference.catalog_count==3 and not unlinked.catalog_sha256,'progress failed to recover the exact saved catalog')
local saved_list=assert(Store.read_saved_catalog(library,settings,codec,scope,unlinked,live))
assert(saved_list.schema==1 and Store.saved_orders(saved_list,{unlinked})[1]==2,'the flat catalog did not recover its saved order')
unlinked.book_version=0;assert(not reference(),'another version acquired a catalog');unlinked.book_version=7
unlinked.chapter_uid='99';assert(not reference(),'an unlisted chapter acquired a catalog');unlinked.chapter_uid='12'
unlinked.source_catalog_sha256=string.rep('e',64);assert(not reference() and not progress(),'a different digest acquired a catalog')
unlinked.source_catalog_sha256=digest
catalog.chapters[2].wordCountKnown=false
assert(Store.save(library,settings,codec,scope,catalog,live))
recovered_weights,progress_reference=progress()
assert(reference() and not Store.read_weights(library,settings,codec,scope,entry,live)
    and not recovered_weights and progress_reference.catalog_order==2,'order recovery required weights or created an estimate')
catalog.chapters[2].wordCountKnown=true
assert(Store.save(library,settings,codec,scope,catalog,live))
local calls=0;catalog.chapters[2].wordCount=201
assert(not Store.save(library,settings,codec,scope,catalog,function() calls=calls+1;return calls<3 end),
    'changed session committed a catalog')
assert(assert(Store.read(library,settings,codec,scope,entry,live)).chapters[2].words==200,
    'failed transaction changed the catalog')
catalog.chapters[2].wordCount=200
catalog.chapters[1].level,catalog.chapters[1].title=0,'First section'
catalog.chapters[2].level,catalog.chapters[2].wordCountKnown=3,false
catalog.chapters[3].level=0
assert(Store.save(library,settings,codec,scope,catalog,live))
local outline=assert(Store.read(library,settings,codec,scope,entry,live))
assert(outline.schema==2 and outline.chapters[1].title=='First section' and outline.chapters[2].level==3
    and not outline.chapters[2].words and not Store.estimate(outline,entry,50),
    'saved outline required every word count or supplied an unsupported estimate')
assert(not Store.read_weights(library,settings,codec,scope,entry,live),'unknown word count returned weights')
local stale={};for key,value in pairs(entry) do stale[key]=value end
stale.catalog_prev='99'
assert(not Store.read_weights(library,settings,codec,scope,stale,live),'unverified catalog order returned weights')
entry.source_catalog_sha256=string.rep('e',64)
local conflicted_weights,conflicted_reference=Store.read_weights(library,settings,codec,scope,entry,live)
assert(not conflicted_weights and not conflicted_reference,'a conflicting digest returned a reference or weights')
entry.source_catalog_sha256,entry.catalog_sha256=digest,string.rep('e',64)
local recovered_conflict=assert(Store.read_reference(library,settings,codec,scope,entry,live))
assert(recovered_conflict.catalog_sha256==digest and recovered_conflict.catalog_order==2
    and entry.catalog_sha256~=digest,'the conflicting chapter record overrode the catalog bound to the download')
entry.catalog_sha256=digest
entry.source_catalog_sha256=nil
local orders=assert(Store.saved_orders(outline,{stale,entry}))
assert(orders[1]==nil and orders[2]==2,'saved order accepted an inconsistent chapter reference')
local function without_ref(uid,catalog_digest,version)
    return {book_id='42',book_version=version or 7,chapter_uid=uid,source_catalog_sha256=catalog_digest}
end
local conflicting={};for key,value in pairs(entry) do conflicting[key]=value end
conflicting.source_catalog_sha256=string.rep('e',64)
orders=assert(Store.saved_orders(outline,{without_ref('13',digest),unlinked,without_ref('11',digest),
    without_ref('11',string.rep('e',64)),without_ref('11',digest,8),without_ref('99',digest),conflicting}))
assert(orders[1]==3 and orders[2]==2 and orders[3]==1 and not (orders[4] or orders[5] or orders[6] or orders[7]),
    'saved catalog lost its original order or included an unverified chapter')
outline.chapters[1].title='invalid\nline'
assert(not Store.saved_orders(outline,{entry}),'invalid section title was accepted')
catalog.chapters[2].wordCountKnown=true
assert(Store.save(library,settings,codec,scope,catalog,live))
assert(math.abs(Store.estimate(assert(Store.read(library,settings,codec,scope,entry,live)),entry,50)-20)<1e-9)
current_scope={vid='456',epoch=2}
assert(not Store.read(library,settings,codec,scope,entry,live) and not Store.save(library,settings,codec,scope,catalog,live),
    'changed account could access old catalog')
assert(not Store.read_weights(library,settings,codec,scope,entry,live),'old account could read catalog weights')
assert(not reference(),'old account could recover a catalog reference')
current_scope=scope
local db=helper.connect(db_path);db:exec('BEGIN IMMEDIATE')
assert(not Store.save(library,settings,codec,scope,catalog,live),'concurrent writer was ignored')
db:exec('ROLLBACK');db:close()
assert(Store.read(library,settings,codec,scope,entry,live),'concurrent writer damaged existing catalog')
for index=1,5 do
    catalog.reading_digest=Crypto.sha256_hex('catalog-'..index)
    assert(Store.save(library,settings,codec,scope,catalog,live))
end
assert(not Store.read(library,settings,codec,scope,entry,live),'oldest catalog was not evicted')
entry.catalog_sha256=catalog.reading_digest
assert(Store.read(library,settings,codec,scope,entry,live),'newest catalog was evicted')
db=helper.connect(db_path)
local query=db:prepare('SELECT COUNT(*) FROM native_direct_catalog_estimate WHERE book_id=?')
assert(tonumber(query:bind('42'):step()[1])==Store.MAX_PER_BOOK);query:close()
db:exec("UPDATE native_direct_catalog_estimate SET payload='corrupt'");db:close()
assert(not Store.read(library,settings,codec,scope,entry,live),'damaged catalog was accepted')
assert(not Store.read_weights(library,settings,codec,scope,entry,live),'damaged catalog returned weights')
unlinked.source_catalog_sha256=entry.catalog_sha256;assert(not reference(),'damaged catalog recovered a reference')
os.remove(db_path);os.remove(db_path..'-wal');os.remove(db_path..'-shm')
print('PASS: native catalog cache protects account, transactions, quota and integrity')
