package.path='./?.lua;'..package.path
local scope={vid='7',epoch=1}
local source={book_id='41',chapter_uid='2',book_version=3,file_id=string.rep('a',64),key='s',copy=0,
    source_sha256='source',catalog_sha256='catalog',catalog_order=1,catalog_count=2,catalog_next='3'}
local target={book_id='41',chapter_uid='3',book_version=3,file_id=string.rep('b',64),key='t',copy=0,
    source_sha256='target',catalog_sha256='catalog',catalog_order=2,catalog_count=2,catalog_prev='2'}
local row={bookmarkId='b',type=1,chapterUid=3,range='1-5',markText='text'}
local state
local cache={same_edition=require('weread.lib.native_direct_cache').same_edition}
function cache.valid_entry(entry,book,vid) return type(entry)=='table' and entry.book_id==book and vid=='7' end
function cache.identify(_,_,path,current)
    if not current() then return nil end
    if path=='/native/source' then return state.source end
    if path=='/native/target' then state.target_identifications=state.target_identifications+1;return state.target end
end
function cache.list(_,owner,book,current,uid,published_filter,recovery)
    assert(owner==scope.vid and book==source.book_id and uid==target.chapter_uid and current())
    state.published_filter=published_filter
    state.recovery_filter=recovery and recovery.matches
    return state.rows
end
function cache.open(_,_,_,entry,current,with_entry)
    assert(with_entry)
    if current() and not state.damaged then return {path='/native/target',file_id=entry.file_id},entry end
end
function cache.open_current(_,vid,entry,opened)
    return vid==scope.vid and opened.file_id==entry.file_id and not state.replaced
end
package.loaded['weread.lib.native_direct_cache']=cache
package.loaded['weread.lib.native_direct_path']={contains=function(_,path) return path=='/native/target' end}
package.loaded['weread.lib.mark_edit_contract']={row_hash=function(r) return r.bookmarkId..':'..r.range end}
package.loaded['weread.lib.personal_mark_task']={prepare_direct=function(_,_,_,path,entry,metadata,rows,online,local_source_sha)
    assert(path=='/native/target' and type(online)=='boolean')
    if state.draft then assert(not online and local_source_sha==target.source_sha256) end
    state.prepared=state.prepared+1
    if state.replace_after_prepare then state.replaced=true end
    if state.bad_quote or (state.need_online or entry==state.without_source) and not online then return {metadata=metadata,rows={}} end
    return {metadata=metadata,rows={{bookmarkId=rows[1].bookmarkId,reference_hash=rows[1].bookmarkId..':'..rows[1].range}}}
end}
package.loaded['weread.lib.native_read_access']={capture=function() return state.access end,
    matches=function(_,access) return state.valid and access==state.access end}
package.loaded['weread.lib.native_authorization']={new=function() return {cancel=function() state.cancelled=true end} end}
package.loaded['weread.lib.native_book_catalog']={read=function() if state.http_error then error(state.http_error,0) end;return {} end}
package.loaded['weread.ui.native_direct_reading']={project=function() return state.catalog end}
package.loaded['weread.lib.native_direct_reader']={build=function(_,_,_,chapter,expected,options)
    assert(chapter.chapterUid=='3' and expected.chapter_uid=='3' and options.is_current())
    state.built=state.built+1;return {path='/native/target',saved_entry=state.published,file_id=state.published.file_id}
end}
local Target=require('weread.lib.native_direct_note_target')
local settings={get_auth_scope=function() return scope end,auth_scope_matches=function(_,v) return state.valid and v==scope end}
local function fixture(online)
    state={source=source,target=target,published=target,rows={target},valid=true,online=online,prepared=0,built=0,target_identifications=0,
        access={scope={vid='7'},credentials={},fingerprint='fingerprint'},
        catalog={version=3,reading_digest='catalog',chapters={{chapterUid='2'}, {chapterUid='3',downloadable=true}}}}
end
local function resolve(origin)
    return Target.resolve({},settings,{},origin or source,'/native/source',{book_id='41'},row,state.online,function() return state.valid end)
end
local function with_no_sidecar(entry,digest)
    local copy={}
    for key,value in pairs(entry) do copy[key]=value end
    copy.catalog_sha256,copy.catalog_order,copy.catalog_count,copy.catalog_prev,copy.catalog_next=nil,nil,nil,nil,nil
    copy.source_catalog_sha256=digest
    return copy
end
local checks=0
local function expect(value) checks=checks+1;assert(value,'check '..checks) end
fixture(false);local result=resolve();expect(result and result.path=='/native/target' and state.prepared==1
    and result.file.file_id==target.file_id and result.saved_source and state.built==0 and state.target_identifications==0)
fixture(function() error('checked the link before all saved copies') end)
state.without_source={};for key,value in pairs(target) do state.without_source[key]=value end
state.without_source.copy=1
state.rows={state.without_source,target}
result=resolve();expect(result and result.entry==target and state.prepared==2 and state.built==0)
local probed=0
fixture(function() probed=probed+1;return true end);state.need_online=true
result=resolve();expect(result and not result.saved_source and state.prepared==2 and probed==1 and state.built==0)
fixture(false);state.rows={};local _,why=resolve();expect(why=='not_saved' and state.built==0)
fixture(false);state.bad_quote=true;result,why=resolve();expect(not result and why=='not_saved')
fixture(false);state.damaged=true;result,why=resolve();expect(not result and why=='not_saved' and state.prepared==0)
fixture(false);state.replace_after_prepare=true;result,why=resolve();expect(not result and why=='not_saved' and state.prepared==1)
fixture(false);state.source={};result,why=resolve();expect(not result and why=='source_changed')
local source_without_ref=with_no_sidecar(source,'catalog')
local target_without_ref=with_no_sidecar(target,'catalog')
fixture(false);state.source=source_without_ref
result=resolve(source_without_ref);expect(result and result.entry==target and state.prepared==1)
fixture(false);state.rows={target_without_ref}
result=resolve();expect(result and result.entry==target_without_ref and state.prepared==1)
fixture(false);state.source=source_without_ref;state.rows={target_without_ref}
result=resolve(source_without_ref);expect(result and result.entry==target_without_ref and state.prepared==1)
fixture(false);state.source=with_no_sidecar(source)
result,why=resolve(state.source);expect(not result and why=='catalog_missing' and state.prepared==0)
fixture(false);state.rows={with_no_sidecar(target),with_no_sidecar(target,'different')}
result,why=resolve();expect(not result and why=='not_saved' and state.prepared==0)
fixture(false);state.source=with_no_sidecar(source,'different')
result,why=resolve(source_without_ref);expect(not result and why=='source_changed' and state.prepared==0)
local conflicting_source=with_no_sidecar(source,'different')
conflicting_source.catalog_sha256=source.catalog_sha256
fixture(false);state.source=conflicting_source
result,why=resolve(conflicting_source);expect(not result and why=='catalog_changed' and state.prepared==0)
fixture(true);state.source=source_without_ref;state.rows={}
result=resolve(source_without_ref);expect(result and state.built==1 and state.prepared==1)
fixture(true);state.source=source_without_ref;state.rows={};table.remove(state.catalog.chapters,1)
result,why=resolve(source_without_ref);expect(not result and why=='catalog_changed' and state.built==0)
fixture(false);state.valid=false;result,why=resolve();expect(not result and why=='invalid')
fixture(false);state.rows={target,{book_id='41',chapter_uid='3',book_version=3,catalog_sha256='catalog',catalog_count=2,source_sha256='different'}}
result,why=resolve();expect(not result and why=='ambiguous' and state.prepared==0)
fixture(true);state.rows={target,{book_id='41',chapter_uid='3',book_version=3,catalog_sha256='catalog',catalog_count=2,source_sha256='different'}}
result,why=resolve();expect(result and not why and state.built==1 and state.prepared==1 and state.cancelled)
fixture(true);state.rows={target,{book_id='41',chapter_uid='3',book_version=3,catalog_sha256='catalog',catalog_count=2,source_sha256='different'}}
state.bad_quote=true;result,why=resolve();expect(not result and why=='target_unavailable' and state.built==1 and state.cancelled)
fixture(true);state.rows={};result=resolve();expect(result and not result.saved_source and state.built==1 and state.cancelled
    and state.prepared==1 and state.target_identifications==0)
fixture(true);state.rows={};state.published={book_id='41',chapter_uid='8'};result,why=resolve()
expect(not result and why=='target_unavailable' and state.prepared==0 and state.target_identifications==0)
fixture(true);state.rows={};state.catalog.reading_digest='different';result,why=resolve();expect(not result and why=='catalog_changed' and state.built==0 and state.cancelled)
fixture(true);state.rows={};state.catalog.chapters[2].downloadable=false;result,why=resolve();expect(not result and why=='not_entitled' and state.built==0)
fixture(true);state.rows={};state.access.renewal_pending=true;result,why=resolve();expect(not result and why=='auth_expired' and state.built==0)
fixture(true);state.rows={};state.http_error='native_auth/native_catalog_info/http_401';result,why=resolve();expect(not result and why=='auth_expired' and state.cancelled)
fixture(true);state.rows={};state.http_error='native_auth/native_catalog_catalog/http_429';result,why=resolve();expect(not result and why=='rate_limited' and state.cancelled)

local function detached(current)
    return Target.resolve_saved({},settings,{},'41',row,current or function() return true end)
end
local function edition(changes)
    local copy={}
    for key,value in pairs(target) do copy[key]=value end
    for key,value in pairs(changes) do copy[key]=value end
    return copy
end
fixture(false);resolve()
local recovery=assert(state.recovery_filter)
local legacy=with_no_sidecar(target)
local reference={catalog_sha256='catalog',catalog_count=2}
expect(recovery(target_without_ref)==true and recovery(legacy,'catalog',reference)==true)
expect(recovery(legacy)==nil and recovery(edition{book_version=2},'catalog',reference)==false)
expect(recovery(target_without_ref,'other',{catalog_sha256='other',catalog_count=2})==false)
expect(recovery(legacy,'catalog',{catalog_sha256='catalog',catalog_count=3})==false)
fixture(false);state.rows={edition{source_catalog_sha256='different'},edition{catalog_count=3}}
result,why=resolve();expect(not result and why=='not_saved' and state.prepared==0)
fixture(false);state.rows={target_without_ref,edition{source_sha256='other'}}
result,why=resolve();expect(not result and why=='ambiguous' and state.prepared==0)
fixture(false);state.need_online=true;result,why=detached()
expect(not result and why=='not_saved' and state.prepared==1 and state.built==0)
fixture(false);result,why=Target.resolve_saved({},settings,{},'41',
    {bookmarkId='point',type=0,chapterUid=3,range='15'},function() return true end)
expect(not result and why=='not_saved' and state.prepared==0)
fixture(false);state.rows={edition{book_id='9'},edition{chapter_uid='8'},target,edition{copy=1}};result=detached()
expect(result and result.entry==target and state.prepared==1 and not state.recovery_filter)
for _,change in ipairs({{source_sha256='other'},{book_version=2}}) do
    fixture(false);state.rows={target,edition(change)};result,why=detached()
    expect(not result and why=='ambiguous' and state.prepared==2 and state.built==0)
end
fixture(false);state.without_source=edition{book_version=2};state.rows={state.without_source,target}
result=detached();expect(result and result.entry==target and state.prepared==2)
fixture(false);state.rows={target,edition{book_version=2}};state.without_source=state.rows[2]
result=detached();expect(result and result.entry==target and state.prepared==2)
fixture(false);state.replace_after_prepare=true;result,why=detached()
expect(not result and why=='not_saved' and state.prepared==1)
fixture(false);state.valid=false;result,why=detached()
expect(not result and why=='session_changed' and state.prepared==0)
fixture(false);result,why=detached(function() return state.prepared==0 end)
expect(not result and why=='session_changed' and state.prepared==1)
local function draft(current)
    state.draft=true
    return Target.resolve_draft({},settings,{}, {book_id=source.book_id,chapter_uid=target.chapter_uid,
        raw_sha256=target.source_sha256,chapter_idx=2},row,current or function() return state.valid end)
end
fixture(false)
local pinned=edition{chapter_idx=2}
state.without_source=edition{chapter_idx=2,copy=1}
state.rows={edition{chapter_idx=3},edition{chapter_idx=2,source_sha256='elsewhere'},state.without_source,pinned}
result=draft()
expect(result and result.entry==pinned and state.prepared==2 and state.built==0)
expect(state.recovery_filter==state.published_filter and state.recovery_filter(pinned)
    and not state.recovery_filter(edition{chapter_idx=3})
    and not state.recovery_filter(edition{chapter_idx=2,source_sha256='elsewhere'}))
fixture(false);state.rows={edition{chapter_idx=2}};state.replace_after_prepare=true
expect(not draft() and state.prepared==1 and state.built==0)
fixture(false);state.rows={pinned,edition{chapter_idx=2,copy=1}}
expect(not draft(function() return state.prepared==0 end) and state.prepared==1)
print('native_direct_note_target_spec: '..checks..' checks passed')
