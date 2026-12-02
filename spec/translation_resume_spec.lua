package.path='./?.lua;./?/init.lua;'..package.path
local helper=require('spec.helpers.annotation_test_store')
local Json=require('json')
local codec={json_encode=function(_self,v) return Json.encode(v) end,json_decode=function(_self,v) return Json.decode(v) end}
local Store=require('weread.lib.translation_resume')
local path_a,path_b=os.tmpname(),os.tmpname()
local account='account-a';local valid=true
local library={settings={auth_scope_matches=function(_self,scope) return valid and scope.account==account end},
    accountKey=function() return account end,open=function() return helper.connect(account=='account-a' and path_a or path_b) end}
local store=Store:new(library,codec,{account='account-a'})
local chapters={{chapterUid=1,title='One',tar='https://example.invalid/resource?signature=synthetic-secret'},
    {chapterUid=2,title='Two'}}
local source=string.rep('a',64)
local function make(resume,items,version,id) return store:begin('42',id or source,items or chapters,version or 7,resume) end
local token=assert(make(false))
local manifest_db=assert(library:open());local manifest_stmt=manifest_db:prepare('SELECT manifest FROM translation_pending WHERE book_id=?')
local manifest=assert(manifest_stmt:bind('42'):step())[1];manifest_stmt:close();manifest_db:close()
assert(#manifest==64 and not manifest:find('synthetic-secret',1,true),'catalogue access parameters were persisted')
assert(store:token('42').generation==token.generation and not store:token('missing').generation)
assert(store:tokens()['42'].generation==token.generation,'cleanup preview lost checkpoint generation')
assert(not store:summary('42',source),'empty checkpoint shown as resumable')
assert(store:put(token,'1','<p>first</p>'))
assert(store:get(token,'1')=='<p>first</p>')
assert(store:summary('42',source).count==1)
local restored=assert(make(true))
assert(restored.generation==token.generation and store:get(restored,'1')=='<p>first</p>','resume lost cached source')
assert(make(token).generation==token.generation and not make(token,nil,8) and not make(token,nil,7,string.rep('b',64)),
    'exact resume reused a different catalog or source')
assert(store:get(token,'1')=='<p>first</p>','exact resume altered a mismatching checkpoint')
assert(not store:summary('42',string.rep('b',64)),'other source inherited checkpoint')
local changed=assert(make(true,{{chapterUid=1,title='Changed'},{chapterUid=2,title='Two'}}))
assert(changed.generation~=token.generation and not store:get(changed,'1'),'changed catalog reused old content')
assert(not store:put(token,'2','stale'),'old process wrote to new generation')
assert(not store:clear(token) and store:token('42').generation==changed.generation,'stale cleanup removed replacement')
assert(store:put(changed,'1','replacement'))
assert(not make(token,{{chapterUid=1,title='Changed'},{chapterUid=2,title='Two'}})
    and store:get(changed,'1')=='replacement','exact resume reused or removed a replacement generation')
local newer=assert(make(true,nil,8))
assert(newer.generation~=changed.generation and not store:get(newer,'1'),'changed version reused old content')
assert(store:put(newer,'1','integrity'))
local db=assert(library:open());local stmt=db:prepare("UPDATE translation_pending_chapters SET raw='tampered' WHERE book_id='42'")
stmt:step();stmt:close();db:close()
assert(not store:get(newer,'1'),'corrupt source was accepted')
account='account-b';assert(not store:get(newer,'1') and not store:put(newer,'2','wrong owner'))
local other=Store:new(library,codec,{account='account-b'})
assert(not other:summary('42',source),'other account saw checkpoint')
account='account-a';valid=false;assert(not store:get(newer,'1') and not store:clear(newer),'expired login accessed checkpoint')
valid=true;assert(store:clear(newer) and not store:summary('42',source),'accepted checkpoint was not cleared')
local unversioned=assert(store:begin('42',source,chapters,nil,false))
assert(store:put(unversioned,'1','unversioned'))
assert(store:begin('42',source,chapters,nil,true).generation==unversioned.generation,
    'explicitly accepted unversioned chapters did not resume')
assert(store:clear(unversioned))
local capacity=Store.MAX_TOTAL;Store.MAX_TOTAL=10
local first=assert(store:begin('1',source,chapters,7,false))
local second=assert(store:begin('2',source,chapters,7,false))
assert(store:put(first,'1','12345678') and not store:put(second,'1','123'),'storage limit was not enforced')
assert(store:put(first,'1','12') and store:put(second,'1','123'),'replacement did not release capacity')
Store.MAX_TOTAL=capacity
local third=assert(store:begin('3',source,chapters,7,false))
local fourth=assert(store:begin('4',source,chapters,7,false))
assert(not store:begin('5',source,chapters,7,false),'checkpoint count was not bounded')
for _,entry in ipairs({first,second,third,fourth}) do assert(store:clear(entry)) end
local decode=codec.json_decode;local null=function() end
codec.json_decode=function(self,value) if value=='null' then return null end;return decode(self,value) end
local nullable={{chapterUid=1,title='One',optional=null}}
local with_null=assert(store:begin('6',source,nullable,7,false));assert(store:put(with_null,'1','captured'))
null=function() end;nullable[1].optional=null
local after_restart=assert(store:begin('6',source,nullable,7,true))
assert(after_restart.generation==with_null.generation and store:get(after_restart,'1')=='captured',
    'JSON null identity changed the cross-process catalogue fingerprint')
nullable[1].optional={}
local null_changed=assert(store:begin('6',source,nullable,7,true))
assert(null_changed.generation~=after_restart.generation and not store:get(null_changed,'1'),
    'JSON null was confused with an empty object')
assert(store:clear(null_changed));codec.json_decode=decode
local range=assert(Store.range_id('42',source,'1'))
local next_range=assert(Store.range_id('42',source,'2'))
local other_copy=assert(Store.range_id('42',string.rep('b',64),'1'))
assert(range~='42' and range~=next_range and range~=other_copy)
assert(not Store.range_id('42:1',source,'1') and not Store.range_id('42',source,'0'))
local full=assert(make(false))
local selected=assert(store:begin(range,source,chapters,7,false))
local neighbor=assert(store:begin(next_range,source,chapters,7,false))
assert(store:put(full,'1','full') and store:put(selected,'1','selected') and store:put(neighbor,'2','neighbor'))
local preview=assert(store:tokens()['42'])
local restarted=Store:new(library,codec,{account='account-a'})
assert(restarted:summary(range,source).generation==selected.generation
    and restarted:begin(range,source,chapters,7,selected).generation==selected.generation)
assert(not restarted:begin(next_range,source,chapters,7,selected) and not restarted:summary(other_copy,source))
assert(not restarted:begin(range,source,chapters,8,selected) and restarted:get(selected,'1')=='selected',
    'an updated catalog reused or removed the original checkpoint')
local replacement=assert(restarted:begin(range,source,chapters,7,false))
assert(restarted:put(replacement,'1','replacement') and not restarted:clear(preview),
    'old cleanup preview deleted a replaced range')
assert(restarted:get(full,'1')=='full' and restarted:get(neighbor,'2')=='neighbor'
    and restarted:get(replacement,'1')=='replacement')
assert(restarted:clear(replacement) and restarted:get(full,'1')=='full' and restarted:get(neighbor,'2')=='neighbor',
    'completing a range touched a separate checkpoint')
local group=assert(restarted:tokens()['42'])
assert(restarted:clear(group) and not restarted:summary('42',source) and not restarted:summary(next_range,source))
for _,path in ipairs({path_a,path_b}) do os.remove(path);os.remove(path..'-wal');os.remove(path..'-shm') end
print('translation_resume_spec: SQLite resume, identity, scope, integrity and replacement passed')
