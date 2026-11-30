package.path='./?.lua;'..package.path
local helper=require('spec.helpers.annotation_test_store')
local Library=require('weread.lib.library_db')
local Plan=require('weread.lib.native_direct_batch_plan')

local vid='123'
local scope={vid=vid}
local path,other_path=os.tmpname(),os.tmpname()
local library=Library:new({get=function() return {user_vid=vid} end})
function library:databasePath() return vid=='123' and path or other_path end
function library:open()
    local db=helper.connect(self:databasePath())
    db:exec('CREATE TABLE IF NOT EXISTS profile_state (name TEXT PRIMARY KEY, payload TEXT)')
    return db
end
function library:openRead() return self:open() end
local catalog={book_id='42',version=1,reading_digest=string.rep('a',64),chapters={{},{},{}}}
local active=true
local function current() return active end
local plan=Plan:new(library,scope)
assert(not plan:read('42',current))
assert(not plan:begin(catalog,{first=1},nil,current),'partial bounds fell back to a wider range')
local initial=assert(plan:begin(catalog,{first=2,last=3},nil,current))
local reopened=Plan:new(library,scope)
local persisted=assert(reopened:read('42',current))
assert(persisted.revision==initial.revision)
local range=assert(reopened:range(persisted,catalog))
assert(range.first==2 and range.last==3)
local matching={book_id='42',book_version=persisted.version,catalog_sha256=persisted.digest,catalog_count=3,catalog_order=2}
assert(Plan.saved_chapter_order(persisted,matching)==2)
for field,wrong in pairs({book_id='43',book_version=2,catalog_sha256=string.rep('b',64),catalog_count=4,catalog_order=1}) do
    local previous=matching[field]
    matching[field]=wrong
    assert(not Plan.saved_chapter_order(persisted,matching),'chapter with mismatched '..field..' joined the range')
    matching[field]=previous
end
matching.catalog_order=nil
assert(not Plan.saved_chapter_order(persisted,matching),'a chapter with no verified catalog slot joined the range')
local function lookup(uid) assert(uid=='12');return 2 end
matching.chapter_uid='12'
matching.source_catalog_sha256=string.rep('c',64)
assert(not Plan.saved_chapter_order(persisted,matching,lookup),'a conflicting bound catalog joined the range')
matching.catalog_sha256,matching.catalog_count=nil,nil
matching.source_catalog_sha256=persisted.digest
assert(Plan.saved_chapter_order(persisted,matching,lookup)==2,'the exact snapshot did not prove range membership')
assert(not Plan.saved_chapter_order(persisted,matching,function() return 1 end),'an out-of-range chapter joined the task')
catalog.reading_digest=string.rep('b',64)
assert(not reopened:range(persisted,catalog),'a changed catalog inherited the saved range')
assert(not reopened:begin(catalog,nil,nil,current),'an unobserved write replaced the saved plan')
local changed=assert(reopened:begin(catalog,{first=1,last=1},persisted,current))
assert(changed.revision~=persisted.revision)
assert(not reopened:remove('42',persisted,current),'late completion deleted a new download')
assert(not reopened:read('43',current),'a different book inherited the plan')
active=false
assert(not reopened:read('42',current) and not reopened:remove('42',changed,current))
active=true
vid='456'
assert(not reopened:read('42',current) and not reopened:remove('42',changed,current))
local other=Plan:new(library,{vid=vid})
assert(not other:read('42',current))
assert(other:begin(catalog,nil,nil,current))
vid='123'
assert(reopened:read('42',current).revision==changed.revision)
assert(reopened:remove('42',changed,current) and not reopened:read('42',current))
local db=library:open()
db:exec([[INSERT INTO profile_state VALUES ('eink_batch_v1:42','damaged')]])
db:close()
assert(not reopened:read('42',current),'a malformed plan became a resume offer')
catalog.book_id='43'
local listed=assert(reopened:begin(catalog,{first=2,last=2},nil,current))
assert(library:putProfileState('statistics',listed))
local records=assert(reopened:list(current))
assert(#records==1 and records[1].revision==listed.revision,'listing accepted damaged or unrelated rows')
local plain=Plan:new(library,scope,'standard')
local chapters={{chapterUid='11',chapterIdx=1},{chapterUid='12',chapterIdx=2}}
local epub=assert(Plan.standard_catalog('43',7,chapters))
assert(not plain:begin(epub,{first=2,last=2},nil,current),'an EPUB plan accepted a chapter range')
local saved=assert(plain:begin(epub,nil,nil,current))
local after_restart=Plan:new(library,scope,'standard')
assert(after_restart:read('43',current).revision==saved.revision and #assert(after_restart:list(current))==1)
assert(reopened:read('43',current).revision==listed.revision,'an EPUB plan overwrote a native range for the same book')
local reordered=assert(Plan.standard_catalog('43',7,{chapters[2],chapters[1]}))
assert(not plain:range(saved,reordered) and not plain:range(saved,Plan.standard_catalog('43',8,chapters)))
assert(plain:range(saved,Plan.standard_catalog('43',0,chapters)),'unknown version prevented independently checked staging')
assert(not reopened:setSavedOnly('43',listed,true,current),'native records must keep their existing lifecycle')
assert(plain:setSavedOnly('43',saved,true,current))
local retained=assert(after_restart:read('43',current))
assert(retained.saved_only and retained.revision~=saved.revision and plain:range(retained,epub))
assert(plain:checkpointScope(saved)==plain:checkpointScope(retained),'queue changes invalidated valid saved text')
assert(not plain:remove('43',saved,current) and not plain:setSavedOnly('43',saved,false,current))
assert(#assert(plain:list(current))==1 and plain:list(current)[1].saved_only)
assert(after_restart:setSavedOnly('43',retained,false,current))
local restored=assert(plain:read('43',current))
assert(not restored.saved_only and restored.revision~=retained.revision)
local imported=assert(Plan.standard_catalog('CB_Fixture',0,chapters))
assert(plain:begin(imported,nil,nil,current) and not reopened:read('CB_Fixture',current))
assert(after_restart:remove('43',restored,current) and not plain:read('43',current) and reopened:read('43',current))
local offline_catalog={book_id='77',version=1,reading_digest=string.rep('a',64),
    chapters={{downloadable=true},{downloadable=false},{downloadable=true}}}
local offline=assert(reopened:begin(offline_catalog,{first=2,last=3},nil,current))
assert(offline.downloadable=='01','the plan dropped the confirmed availability of a selected range')
assert(reopened:read('77',current).downloadable=='01' and reopened:list(current,'77')[1].downloadable=='01')
for _,invalid in ipairs({'1','10x','00',true}) do
    offline.downloadable=invalid
    assert(not reopened:verified(offline,'77'),'invalid offline evidence passed validation')
end
assert(reopened:remove('77',assert(reopened:read('77',current)),current))
local selections=Plan:new(library,scope,'selected')
local third={chapterUid='19',chapterIdx=3}
local picked=assert(selections:begin(Plan.standard_catalog('43',7,{chapters[1],third}),nil,nil,current))
selections=Plan:new(library,scope,'selected')
local reference=assert(selections:list(current))[1]
assert(reference.count==2 and reference.revision==picked.revision and reference.selection==nil)
local fresh={chapters[1],chapters[2],third}
local subset,persisted_selection=selections:selectChapters('43',7,fresh,reference,current)
assert(subset and #subset==2 and subset[1]==chapters[1] and subset[2]==third)
assert(persisted_selection and persisted_selection.selection=='11,19')
assert(not selections:selectChapters('43',7,{third,chapters[2],chapters[1]},reference,current))
assert(not selections:selectChapters('43',8,fresh,reference,current))
assert(not selections:selectChapters('43',7,chapters,reference,current))
local replacement=assert(selections:begin(Plan.standard_catalog('43',7,{chapters[2]}),nil,picked,current))
assert(not selections:selectChapters('43',7,fresh,reference,current) and not selections:remove('43',reference,current))
assert(#assert(selections:list(current))==1 and selections:read('43',current).revision==replacement.revision)
assert(selections:setSavedOnly('43',selections:list(current)[1],true,current))
local saved_ref=assert(selections:list(current))[1]
assert(saved_ref.saved_only and saved_ref.selection==nil and saved_ref.revision~=replacement.revision)
local saved_subset=assert(selections:selectChapters('43',7,fresh,saved_ref,current))
assert(#saved_subset==1 and saved_subset[1]==chapters[2])
assert(not selections:setSavedOnly('43',replacement,false,current))
local scoped_catalog=assert(Plan.standard_catalog('43',7,{chapters[1],third}))
local scoped_slot=assert(selections:catalogSlot(scoped_catalog))
local scoped=assert(selections:begin(scoped_catalog,nil,nil,current,scoped_slot))
assert(scoped.slot==scoped_slot and selections:checkpointScope(scoped)==scoped_slot)
assert(#assert(selections:list(current,'43'))==2 and #assert(selections:list(current,'4'))==0)
assert(selections:read('43',current).revision==saved_ref.revision)
assert(selections:read('43',current,scoped_slot).revision==scoped.revision)
assert(not selections:begin(scoped_catalog,nil,nil,current,string.rep('b',64))
    and not selections:begin(scoped_catalog,nil,replacement,current,scoped_slot))
local different_version=assert(Plan.standard_catalog('43',8,{chapters[1],third}))
assert(selections:catalogSlot(different_version)~=scoped_slot)
local selected_scoped=assert(selections:selectChapters('43',7,fresh,scoped,current))
assert(#selected_scoped==2 and selected_scoped[2]==third)
assert(selections:setSavedOnly('43',scoped,true,current))
local archived_scoped=assert(selections:read('43',current,scoped_slot))
assert(archived_scoped.saved_only and not selections:remove('43',scoped,current)
    and selections:remove('43',archived_scoped,current) and selections:read('43',current).saved_only)
local completing=assert(selections:begin(scoped_catalog,nil,nil,current,scoped_slot))
local compare=library.compareProfileState
library.compareProfileState=function(self,name,expected,value,durable)
    assert(durable and expected==completing and value.completed,'completion did not request a durable journal write')
    return compare(self,name,expected,value,durable)
end
local completed=assert(selections:markCompleted('43',completing,current))
library.compareProfileState=compare
local pending,cleanup=selections:list(current,'43',true)
assert(#pending==1 and pending[1].saved_only and #cleanup==1 and cleanup[1].revision==completed.revision
    and completed.revision~=completing.revision,'committed completion still appeared as unfinished')
assert(not selections:range(completed,scoped_catalog) and not selections:setSavedOnly('43',completed,true,current)
    and not selections:markCompleted('43',completing,current),'an obsolete record could resume or complete the task again')
local newer=assert(selections:begin(scoped_catalog,nil,cleanup[1],current,scoped_slot))
assert(not selections:remove('43',cleanup[1],current) and selections:read('43',current,scoped_slot).revision==newer.revision,
    'interrupted cleanup was allowed to delete a newer task')
assert(reopened:read('43',current).revision==listed.revision)
vid='456'
assert(not reopened:list(current) and not plain:list(current) and not selections:list(current)
    and #assert(other:list(current))==1,'listing exposed another account')
assert(not selections:setSavedOnly('43',saved_ref,false,current),'another account moved a saved selection')
os.remove(path);os.remove(other_path)
print('PASS: local chapter download plans survive reopen and protect book, account and newer ranges')
