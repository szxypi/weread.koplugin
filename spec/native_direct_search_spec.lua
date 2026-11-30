package.path='./?.lua;'..package.path
package.preload.util=function() return {htmlEntitiesToUtf8=function(value)
    return value:gsub('&amp;','&'):gsub('&lt;','<'):gsub('&gt;','>'):gsub('&quot;','"')
end} end
local Crypto=require('weread.lib.crypto')
local Search=require('weread.lib.native_direct_search')
local checks=0
local function expect(value,message) checks=checks+1;assert(value,message) end
local account='123'
local entry={owner=Crypto.sha256_hex('native-direct-account\0'..account),book_id='42',chapter_uid='37',book_version=1,
    chapter_idx=1,title='Chapter',missing_images=0,text_digest=string.rep('1',64),source_sha256=string.rep('2',64),
    key=string.rep('3',64),copy=0}
local paragraphs={}
for i=1,37 do paragraphs[#paragraphs+1]=string.format('<p>distinct context %03d needle distinct trailing %03d</p>',i,i) end
local raw='<html><body>'..table.concat(paragraphs)..'</body></html>'
local calls,rechecks,live_state=0,0,true
local saved={path='/verified.epub',file_id=string.rep('4',64)}
local function recheck() rechecks=rechecks+1;return true end
local deps={cache={open_search=function(_,owner,chapter)
    assert(owner==account and chapter==entry)
    calls=calls+1;return saved,raw,recheck
end}}
local function current() return live_state end
local function scan(keyword,from,ignore)
    return Search.scan({},account,entry,keyword,from or 1,ignore,current,deps)
end
local first=scan('needle')
expect(#first.hits==30 and first.next_byte and not first.complete and first.render_sha256==Crypto.sha256_hex(raw)
    and calls==1 and rechecks==1,'first batch or file recheck failed')
expect(first.hits[1].chapter_uid=='37' and first.hits[1].file_id==saved.file_id
    and first.hits[1].anchor.basis=='filtered_xhtml_utf16' and first.hits[1].context:find('needle',1,true),
    'local result lacks a verifiable anchor')
local function resolve(selected,keyword,ignore)
    return Search.find_hit({},account,entry,keyword or 'needle',selected,ignore,current,deps)
end
local Coordinates=require('weread.lib.source_coordinates');local build=Coordinates.build;local anchors=0
Coordinates.build=function(...)
    local map=build(...);local anchor=map.anchor
    map.anchor=function(...)
        anchors=anchors+1
        return anchor(...)
    end
    return map
end
local selected=first.hits[1]
calls=0;rechecks=0;local resolved=resolve(selected)
Coordinates.build=build
expect(resolved.path==saved.path and resolved.hit.byte==selected.byte and resolved.hit.anchor.co==selected.anchor.co
    and resolved.hit.file_id==selected.file_id and calls==1 and rechecks==1 and anchors==1,'selected match scanned more than its own anchor')
expect(resolve({file_id=selected.file_id,byte=selected.byte+1}).error=='changed','a later match replaced the selected byte')
Coordinates.build=function() error('wrong file was indexed') end
expect(resolve({file_id=string.rep('5',64),byte=selected.byte}).error=='changed','wrong file was searched')
Coordinates.build=build
deps.render_sha256=first.render_sha256
local second=scan('needle',first.next_byte)
expect(#second.hits==7 and second.complete and second.render_sha256==first.render_sha256
    and first.hits[1].anchor.co~=second.hits[1].anchor.co,
    'continuation lost or repeated results')
local original_render=raw
raw=raw:gsub('distinct','Distinct',1)
expect(scan('needle',first.next_byte).error=='changed','same-size different XHTML accepted the old cursor')
raw=original_render
deps.render_sha256='bad'
expect(scan('needle',first.next_byte).error=='invalid','malformed continuation digest was accepted')
deps.render_sha256=nil
deps.max_hits=7
local exact_end=scan('needle',first.next_byte)
expect(exact_end.complete and not exact_end.next_byte and #exact_end.hits==7
    and exact_end.hits[7].byte==second.hits[7].byte,'an exact-full scan reported another batch')
deps.max_hits=1
local limited=scan('needle')
expect(#limited.hits==1 and limited.next_byte and limited.hits[1].byte==first.hits[1].byte
    and scan('needle',limited.next_byte).hits[1].byte==first.hits[2].byte,
    'the requested result limit skipped or duplicated a byte on resume')
deps.max_hits=0;expect(scan('needle').error=='invalid','empty scan budget was accepted')
deps.max_hits=nil
local folded=scan('NeEdLe',1,true)
expect(#folded.hits==30 and folded.hits[1].anchor.co==first.hits[1].anchor.co,'case fold changed location')
expect(#scan('NeEdLe',1,false).hits==0,'case-sensitive search ignored case')
expect(scan(' ',1).error=='invalid' and scan('needle',0).error=='invalid'
    and scan('needle',1,'yes').error=='invalid','invalid query accepted')
expect(Search.scan({},'999',entry,'needle',1,false,current,deps).error=='invalid','other account searched cache')
live_state=false;expect(scan('needle').error=='invalid','stale session accepted');live_state=true
local original=deps.cache.open_search
deps.cache.open_search=function() return saved,raw,function() return false end end
expect(scan('needle').error=='unavailable','changed file accepted after scanning')
expect(resolve(selected).error=='unavailable','changed file accepted after resolving the selected match')
Coordinates.build=function(...) live_state=false;return build(...) end
deps.cache.open_search=original
expect(scan('needle').error=='cancelled','cancelled scan returned results');live_state=true
Coordinates.build=build
deps.cache.open_search=function() return saved,nil,recheck end
expect(scan('needle').error=='unavailable','missing archive content accepted')
deps.cache.open_search=original
raw='<html><body><p>中文 English needle 结束，唯一上下文用于校验定位。</p></body></html>'
local chinese=scan('中文 English')
expect(#chinese.hits==1 and chinese.hits[1].context:find('中文 English',1,true),'mixed-language query failed')
local mixed=resolve(chinese.hits[1],'中文 eNglIsh',true)
expect(mixed.hit and mixed.hit.byte==chinese.hits[1].byte,'case-insensitive selection lost its original byte')
expect(chinese.complete and chinese.render_sha256==Crypto.sha256_hex(raw),'a complete result has no rendered proof')
local selected_hit=chinese.hits[1];selected_hit.render_sha256=chinese.render_sha256
entry.source_catalog_sha256=string.rep('a',64)
local function copy(index)
    local sibling={}
    for key,value in pairs(entry) do sibling[key]=value end
    sibling.copy=index;return sibling
end
local other_edition,other_render,identical=copy(1),copy(2),copy(3)
other_edition.catalog_sha256=string.rep('b',64);other_edition.source_catalog_sha256=other_edition.catalog_sha256
identical.key=string.rep('6',64)
local legacy=copy(4);legacy.source_catalog_sha256=nil
expect(Search.same_hit_copy(entry,legacy) and not Search.same_hit_copy(identical,legacy),
    'a legacy candidate without a catalog did not require an identical cache key')
local original_readable=true;local scans,lists={},0
deps.cache.open_search=function(_,_,candidate)
    scans[#scans+1]=candidate.copy
    if candidate==entry and not original_readable then return end
    return {path='/copy-'..candidate.copy,file_id=saved.file_id},
        candidate==other_render and raw:gsub('English','EnglisH') or raw,recheck
end
deps.cache.list=function(_,owner,book,is_current,uid,accept)
    assert(owner==account and book==entry.book_id and uid==entry.chapter_uid and is_current())
    lists=lists+1
    local rows={}
    for _,candidate in ipairs({entry,other_edition,other_render,identical}) do
        if accept(candidate) then rows[#rows+1]=candidate end
    end
    return rows
end
local function open_selected(same_copy)
    return Search.resolve_hit({},account,entry,'中文 English',selected_hit,false,current,same_copy,deps)
end
expect(open_selected().entry==entry and lists==0 and #scans==1,'ordinary navigation listed alternatives')
original_readable=false;scans={}
local recovered=assert(open_selected())
expect(recovered.entry==identical and recovered.path=='/copy-3' and recovered.hit.render_sha256==selected_hit.render_sha256
    and table.concat(scans,',')=='0,2,3','navigation accepted a changed edition or different rendered text')
expect(not open_selected(true) and lists==1,'the incoming reader looked for another copy')
selected_hit.anchor.co=selected_hit.anchor.co+1
expect(not open_selected(),'an identical file was opened for a changed anchor')
selected_hit.render_sha256=nil;lists=0
expect(not open_selected() and lists==0,'a result without a rendered proof tried other copies')
print(('native_direct_search_spec: %d checks'):format(checks))
