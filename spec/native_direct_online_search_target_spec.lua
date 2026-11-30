package.path='./?.lua;'..package.path
package.preload.util=function() return {htmlEntitiesToUtf8=function(value)
    return value:gsub('&amp;','&'):gsub('&lt;','<'):gsub('&gt;','>'):gsub('&quot;','"')
end} end
local Crypto=require('weread.lib.crypto')
local raw='<html><body><p>Unique preceding context before <b>needle</b> and a distinct following sentence.</p></body></html>'
local begin=assert(raw:find('needle',1,true))-1
local hit={chapter_uid='3',start=begin,finish=begin+6+#'</b>',text='needle',source_verified=false}
local scope={vid='7',epoch=1}
local source={book_id='41',chapter_uid='2',book_version=3,file_id=string.rep('a',64),key='s',copy=0,
    source_sha256=Crypto.sha256_hex(raw),catalog_sha256='catalog',catalog_order=1,catalog_count=2,catalog_next='3'}
local destination={book_id='41',chapter_uid='3',book_version=3,file_id=string.rep('b',64),key='t',copy=0,
    source_sha256=Crypto.sha256_hex(raw),catalog_sha256='catalog',catalog_order=2,catalog_count=2,catalog_prev='2'}
local state
local position_same=require('weread.lib.native_direct_position').same
local cache={same_edition=require('weread.lib.native_direct_cache').same_edition}
function cache.valid_entry(entry,book,vid) return type(entry)=='table' and entry.book_id==book and vid=='7' end
function cache.identify(_,_,path,current,with_snapshot)
    if not current() then return nil end
    local pinned
    if path=='/native/source' then pinned=state.source end
    if path=='/native/target' then state.target_identifications=state.target_identifications+1;pinned=state.target end
    return pinned,with_snapshot and pinned and {path=path,file_id=pinned.file_id} or nil
end
function cache.list(_,owner,book,current,uid)
    assert(owner==scope.vid and book==source.book_id and uid==destination.chapter_uid and current())
    return state.rows
end
function cache.open(_,_,_,entry,current,with_entry)
    assert(with_entry)
    if current() and not state.damaged and entry==state.target then return {path='/native/target'},state.target end
end
function cache.read_raw_source(path,entry,format)
    assert(path=='/native/target' and entry==state.target or path=='/native/source' and entry==state.source)
    if (format=='txt')==(state.format=='web_txt') then return state.raw end
end
function cache.read_sibling_source(_,account,entry,current)
    assert(account==scope.vid and (entry==state.target or entry==state.source) and current())
    state.sibling_reads=(state.sibling_reads or 0)+1
    return state.sibling,state.format
end
package.loaded['weread.lib.native_direct_cache']=cache
package.loaded['weread.lib.native_direct_path']={contains=function(_,path) return path=='/native/target' or path=='/native/source' end}
package.loaded['weread.lib.native_direct_position']={same=position_same,
    verified_source=function(_,_,entry,path,_,_,current,options)
        assert((path=='/native/target' and entry==state.target or path=='/native/source' and entry==state.source) and current()
            and options.allow_txt==true)
        state.reads=state.reads+1
        if state.error then return nil,state.error end
        if state.change_source then state.source={} end
        if state.change_target then state.target={} end
        if state.revoke then state.valid=false end
        return state.raw,nil,nil,nil,state.format
    end}
package.loaded['weread.lib.native_read_access']={matches=function(_,access)
    assert(not state.reject_auth);return state.valid and access==state.native end}
package.loaded['weread.lib.source_currentness']={matches=function(_,access)
    assert(not state.reject_auth);return state.valid and access==state.web end}
package.loaded['weread.lib.native_authorization']={new=function() return {cancel=function() state.cancelled=true end} end}
package.loaded['weread.lib.native_book_catalog']={read=function() if state.http_error then error(state.http_error,0) end;return {} end}
package.loaded['weread.ui.native_direct_reading']={project=function() return state.catalog end}
package.loaded['weread.lib.native_direct_reader']={build=function(_,_,_,chapter,expected,options)
    assert(chapter.chapterUid=='3' and expected.chapter_uid=='3' and options.is_current())
    state.built=state.built+1;return {path='/native/target',saved_entry=state.published}
end}
local Search=require('weread.lib.native_direct_online_search_target')
local settings={auth_scope_matches=function(_,owner) return state.valid and owner==scope end}
local function fixture()
    state={source=source,target=destination,published=destination,rows={destination},valid=true,raw=raw,format='web_xhtml',
        reads=0,built=0,target_identifications=0,
        native={scope=scope,credentials={vid='7'},fingerprint='fingerprint'},web={web={cookies={wr_vid='7'}}},
        catalog={version=3,reading_digest='catalog',chapters={{chapterUid='2'}, {chapterUid='3',downloadable=true}}}}
end
local function resolve(download,selected,saved,origin)
    if saved then
        return Search.resolve_saved(settings,origin or source,'/native/source',selected or hit,scope)
    end
    return Search.resolve({},settings,origin or source,'/native/source',selected or hit,state.native,state.web,
        function() return state.valid end,download,{book_id='41'})
end
local function bound(entry,with_ref,reading_digest)
    local copy={}
    for key,value in pairs(entry) do copy[key]=value end
    copy.source_catalog_sha256=reading_digest
    if not with_ref then
        copy.catalog_sha256,copy.catalog_order,copy.catalog_count,copy.catalog_prev,copy.catalog_next=nil,nil,nil,nil,nil
    end
    return copy
end
local checks=0
local function expect(value,label) checks=checks+1;assert(value,label or ('check '..checks)) end
fixture();local result,why=resolve(false)
expect(result and not why and result.entry==destination and result.path=='/native/target' and result.reused and result.local_only
    and result.file.path==result.path and result.file.file_id==destination.file_id
    and result.anchor and state.reads==1 and state.built==0 and state.target_identifications==1,
    'saved match did not use its verified identity and recheck after source processing')
expect(result.anchor.point_unit=='unicode_scalars' and result.anchor.basis=='filtered_xhtml_utf16',
    'local anchor lacked source identity')
fixture();state.rows={};result,why=resolve(false);expect(not result and why=='not_saved' and state.built==0,'missing chapter downloaded without consent')
fixture();state.rows={};result,why=resolve(true)
expect(result and not why and result.reused==false and state.built==1 and state.cancelled and state.target_identifications==1,
    'downloaded chapter did not reuse its publication proof and recheck after source processing')
fixture();state.rows={};state.published=nil;result,why=resolve(true)
expect(not result and why=='source_changed' and state.reads==0 and state.target_identifications==0,'missing publication proof was accepted')
fixture();state.rows={};state.change_target=true;result,why=resolve(true)
expect(not result and why=='source_changed' and state.built==1 and state.target_identifications==1,
    'downloaded chapter change during lookup was accepted')
fixture();state.rows={};state.catalog.reading_digest='different';result,why=resolve(true)
expect(not result and why=='catalog_changed' and state.built==0 and state.cancelled,'changed catalog accepted')
fixture();state.rows={};state.catalog.chapters[2].downloadable=false;result,why=resolve(true)
expect(not result and why=='not_entitled' and state.built==0,'unavailable chapter downloaded')
fixture();state.raw=raw:gsub('needle','altered');result,why=resolve(false)
expect(not result and why=='source_changed','changed source returned a target')
fixture();local wrong={chapter_uid='3',start=begin,finish=begin+6,text='wrong',source_verified=false}
result,why=resolve(false,wrong);expect(not result and why=='target_unavailable','changed quote accepted')
fixture();state.error='web_expired';result,why=resolve(true)
expect(not result and why=='web_expired' and state.built==0,'expired web session triggered download')
fixture();state.source={};result,why=resolve(false);expect(not result and why=='source_changed','changed source chapter accepted')
fixture();state.change_source=true;result,why=resolve(false);expect(not result and why=='source_changed','source change during lookup accepted')
fixture();state.change_target=true;result,why=resolve(false);expect(not result and why=='source_changed','target change during lookup accepted')
fixture();state.revoke=true;result,why=resolve(false);expect(not result and why=='session_changed','session change during lookup accepted')
fixture();state.valid=false;result,why=resolve(false);expect(not result and why=='invalid','changed account accepted')
fixture();state.native.renewal_pending=true;result,why=resolve(true);expect(not result and why=='invalid','pending renewal accepted')
fixture();state.web.web.cookies.wr_vid='8';result,why=resolve(true);expect(not result and why=='invalid','other web account accepted')
fixture();state.rows={};state.http_error='native_auth/native_catalog_info/http_429';result,why=resolve(true)
expect(not result and why=='rate_limited' and state.cancelled,'rate limit was hidden')
fixture();local same={chapter_uid='2',start=begin,finish=begin+6+#'</b>',text='needle',source_verified=false}
result,why=resolve(false,same);expect(result and not why and result.path=='/native/source' and state.built==0,'current chapter did not resolve')
fixture();state.format='web_txt';state.raw='\239\187\191Opening needle.\r\n😀 Other text with a unique ending.'
state.target={};for key,value in pairs(destination) do state.target[key]=value end
state.target.source_sha256=Crypto.sha256_hex(state.raw);state.rows={state.target}
local txt={chapter_uid='3',start=0,finish=7,text='Opening',source_verified=false}
result,why=resolve(false,txt)
expect(result and not why and result.anchor.basis=='raw_txt_utf16' and result.anchor.co==1
    and result.anchor.text:sub(1,7)=='Opening' and result.local_only,'hidden BOM altered the first native TXT search result')
state.format=nil;result,why=resolve(false,txt)
expect(not result and why=='source_changed','unknown source format was accepted')
fixture();state.reject_auth=true;result,why=resolve(true,nil,true)
expect(result and not why and state.reads==0 and state.built==0,'saved lookup contacted the online source')
state.raw=raw:gsub('needle','changed');result,why=resolve(true,nil,true)
expect(not result and why=='source_changed' and state.reads==0,'saved lookup accepted changed source bytes')
fixture();state.rows={};result,why=resolve(true,nil,true)
expect(not result and why=='not_saved' and state.built==0,'saved lookup downloaded a missing chapter')
local before_loss=bound(source,true,'catalog')
local current_copy=bound(source,false,'catalog')
local other_copy=bound(destination,false,'catalog')
fixture();state.reject_auth=true;state.source=current_copy;state.target=other_copy;state.rows={other_copy}
result,why=resolve(false,nil,true,before_loss)
expect(result and not why and result.entry==other_copy and state.reads==0 and state.built==0,
    'loaded results lost their verified file after the chapter records were removed')
result,why=resolve(false,same,true,current_copy)
expect(result and not why and result.entry==current_copy and state.reads==0,'a saved result could not open within the current chapter')
fixture();state.source=current_copy;state.rows={};state.published=other_copy;state.target=other_copy
result,why=resolve(true,nil,false,current_copy)
expect(result and not why and result.entry==other_copy and state.built==1,'online download ignored the bound catalog digest')
fixture();state.source=bound(source,false,'other')
result,why=resolve(false,nil,true,before_loss)
expect(not result and why=='source_changed','a change in the current copy was mistaken for loss of its chapter record')
fixture();state.source=current_copy;state.rows={bound(destination,true,'other')}
result,why=resolve(false,nil,true,current_copy)
expect(not result and why=='not_saved','a saved chapter with contradictory catalog evidence was used')
fixture();local conflicting={}
for key,value in pairs(destination) do conflicting[key]=value end
conflicting.source_sha256=Crypto.sha256_hex('a different edition');state.rows[2]=conflicting
result,why=resolve(false,nil,true)
expect(not result and why=='source_changed' and state.reads==0,'ambiguous saved editions were used for navigation')
fixture();state.reject_auth=true;state.sibling,state.raw=raw,nil
result,why=resolve(false,same,true)
expect(result and not why and result.path=='/native/source' and state.sibling_reads==1 and state.reads==0,
    'another verified copy did not locate a result in the current chapter')
fixture();state.reject_auth=true
result,why=Search.resolve_saved(settings,source,'/native/source',hit,{vid='7',epoch=2})
expect(not result and why=='invalid','old account scope located a saved chapter')
print(('native_direct_online_search_target_spec: %d checks'):format(checks))
