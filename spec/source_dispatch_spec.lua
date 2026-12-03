package.path='./?.lua;'..package.path
local Dispatch=require('weread.lib.source_dispatch')
local checks=0
local function expect(value,message) checks=checks+1; assert(value,message or ('check '..checks)) end
local function copy(value)
    if type(value)~='table' then return value end
    local out={};for key,item in pairs(value) do out[key]=copy(item) end;return out
end
local values={account={user_vid='123'},books={['900001']={book_id='900001'}}}
local settings={get=function(_self,key,default) return copy(values[key] or default) end,
    set=function(_self,key,value) values[key]=copy(value) end,flush=function() end}
local serial=0
local function new()
    return Dispatch:new{settings=settings,now=function() return 100 end,
        nonce=function() serial=serial+1;return string.format('%032x',serial) end}
end
local journal=new()
local point={book_id='900001',chapter_uid='11',chapter_offset=4000,basis='filtered_xhtml_utf16',upload_verified=false,
    file_id=string.rep('a',64),raw_sha256=string.rep('b',64),book_version=1,render_path='chapter.xhtml',summary='SOURCE_TEXT_CANARY'}
local wire={book_id='900001',chapter_uid='11',chapter_idx=0,chapter_offset=4000,percent=37,summary='SOURCE_TEXT_CANARY'}
local function begin(kind) return journal:begin('900001',wire,point,kind or 'position') end
expect(not journal:pending('900001'))
local first=assert(begin())
expect(journal:pending('900001') and journal:owns(first),'journal not durable before returning receipt')
expect(not begin(),'unresolved dispatch was replaced')
local record=values.books['900001'].source_dispatch
expect(record.schema==1 and record.kind=='position' and record.started_at==100)
expect(not record.position.summary and not record.source_position.summary and not record.cookies,'text or credentials entered journal')
journal=new()
expect(journal:pending('900001') and journal:owns(first),'fresh instance lost interrupted dispatch')
expect(journal:finish(first,{acknowledged=true}) and journal:pending('900001'),'ACK alone cleared uncertainty')
expect(journal:finish(first,nil) and journal:pending('900001'),'missing child result cleared uncertainty')
expect(journal:finish(first,{enter_attempted=true,report_attempted=false}) and journal:pending('900001'),'possible enter was treated as unsent')
expect(journal:finish(first,{acknowledged=true,position_confirmed=true}) and not journal:pending('900001'))
local second=assert(begin('time'))
expect(not journal:finish(first,{acknowledged=true,position_confirmed=true}) and journal:owns(second),'late ACK cleared newer dispatch')
expect(journal:finish(second,{enter_attempted=false,report_attempted=false}) and not journal:pending('900001'),'proven unsent dispatch stayed blocked')
second=assert(begin())
values.account.user_vid='456'
expect(not journal:owns(second) and not journal:resolve('900001'),'different account cleared journal')
local third=assert(begin())
values.account.user_vid='123'
expect(not journal:finish(second,{acknowledged=true,position_confirmed=true}),'old account receipt erased replacement')
values.account.user_vid='456'
expect(journal:owns(third) and journal:resolve('900001') and not journal:pending('900001'))
values.books['900001'].source_dispatch='corrupt'
expect(journal:pending('900001') and not begin(),'malformed journal silently enabled writes')
expect(journal:resolve('900001') and not journal:pending('900001'),'explicit comparison could not retire malformed journal')
settings.set=function() error('fixture storage unavailable') end
expect(not begin() and not journal:pending('900001'),'persistence failure returned a send receipt')
settings.set=function(_self,key,value) values[key]=copy(value) end
settings.flush=function() error('fixture flush failed') end
expect(not begin() and journal:pending('900001'),'failed flush neither blocked send nor retained uncertainty')
settings.flush=function() end
journal:resolve('900001')
settings.get_auth_scope=function() return {} end
settings.auth_scope_matches=function() return false end
expect(not begin(),'stale disk account dispatched')
local epoch=1
settings.get_auth_scope=function() return {epoch=epoch} end
settings.auth_scope_matches=function() return true end
local old_session=assert(begin());epoch=2
expect(not journal:finish(old_session,{acknowledged=true,position_confirmed=true}) and journal:pending('900001'),
    'same-account login accepted an earlier session receipt')
expect(journal:resolve('900001'),'new session could not explicitly resolve old uncertainty')
local imported=copy(point);imported.book_id='CB_Synthetic';imported.basis='raw_txt_utf16'
local imported_wire=copy(wire);imported_wire.book_id=imported.book_id
local raw_time=assert(journal:begin(imported.book_id,imported_wire,imported,'time'))
expect(journal:owns(raw_time) and journal:pending(imported.book_id),'raw TXT time was not journaled')
expect(journal:finish(raw_time,{enter_attempted=true,report_attempted=false}) and journal:pending(imported.book_id),
    'uncertain raw TXT time lost its journal')
expect(not journal:begin(imported.book_id,imported_wire,imported,'time'),'uncertain raw TXT time was sent again')
expect(journal:resolve(imported.book_id),'explicit TXT time resolution failed')
local raw=assert(journal:begin(imported.book_id,imported_wire,imported,'position'))
expect(journal:owns(raw) and journal:pending(imported.book_id),'raw TXT position was not journaled')
expect(journal:finish(raw,{enter_attempted=true,report_attempted=false}) and journal:pending(imported.book_id),
    'uncertain raw TXT write lost its journal')
expect(journal:finish(raw,{acknowledged=true,position_confirmed=true}) and not journal:pending(imported.book_id))
local numeric_raw=copy(point);numeric_raw.basis='raw_txt_utf16'
expect(not journal:begin('900001',wire,numeric_raw,'position'),'numeric raw TXT escaped its separate journal')

local race
settings.patch_reading_state=function(_self,id,patch,durable,expected)
    local interleave=race
    race=nil
    if interleave then interleave() end
    local book=values.books[id]
    assert(durable==true,'dispatch write did not request durability')
    if not expected or not expected(copy(book)) then return false,'reading state changed' end
    book.source_dispatch=patch.source_dispatch or nil
    if patch.unsent_local_position==false then book.unsent_local_position=nil end
    return true
end
local competitor=new()
local competing
race=function() competing=assert(competitor:begin('900001',wire,point,'position')) end
expect(not begin() and competitor:owns(competing),'a competing position reservation was overwritten')
race=function()
    assert(competitor:finish(competing,{enter_attempted=false,report_attempted=false}))
    competing=assert(competitor:begin('900001',wire,point,'position'))
end
expect(not journal:finish(competing,{acknowledged=true,position_confirmed=true}) and competitor:owns(competing),
    'a late finish cleared a newer durable reservation')
race=function()
    assert(competitor:finish(competing,{enter_attempted=false,report_attempted=false}))
    competing=assert(competitor:begin('900001',wire,point,'time'))
end
expect(not journal:resolve('900001') and competitor:owns(competing),'a stale resolution cleared a newer reading-time reservation')
expect(competitor:finish(competing,{enter_attempted=false,report_attempted=false}),'the current reservation could not be retired')
race=function() epoch=epoch+1 end
expect(not begin() and not journal:pending('900001'),'a same-account login changed during reservation')
local OfflineIntent=require('weread.lib.offline_position_intent')
for _,fixture in ipairs({point,{book_id=imported.book_id,basis=point.basis},imported}) do
    local book_id=fixture.book_id
    local source=copy(point);source.book_id,source.basis=book_id,fixture.basis
    local position=copy(wire);position.book_id=book_id;position.source_position=copy(source)
    local saved=values.books[book_id]
    local account=journal:_account()
    if source.basis=='raw_txt_utf16' then
        expect(not OfflineIntent.create(book_id,position,OfflineIntent.REASON,account),'estimated TXT was cancellable')
        position.source_view=assert(require('weread.lib.source_view').capture({page=5,pos=130,view_mode='page',
            xpointer='raw-text-fixture',rendering_hash=1234,pages=20,height=2000,viewport_height=800},account,source))
        expect(not OfflineIntent.create(book_id,position,OfflineIntent.REASON,string.rep('1',20)),
            'a TXT viewport was usable in the wrong account')
    end
    local intent=assert(OfflineIntent.create(book_id,position,OfflineIntent.REASON,account))
    for _,kind in ipairs({'position','time'}) do
        saved.unsent_local_position=intent
        race=function()
            saved.unsent_local_position=nil
            saved.cancelled_local_position={id=intent.id,page=intent.page}
        end
        expect(not journal:begin(book_id,position,source,kind) and not journal:pending(book_id),
            'concurrent cancellation lost to a stale dispatch: '..book_id..' '..kind)
        expect(not journal:begin(book_id,position,source,kind),'a cancelled page escaped its journal')
        saved.cancelled_local_position=nil
        saved.unsent_local_position=intent
        local dispatch=assert(journal:begin(book_id,position,source,kind))
        expect(not saved.unsent_local_position and journal:owns(dispatch),
            'dispatch left a previously-unsent position cancellable: '..book_id..' '..kind)
        expect(journal:finish(dispatch,{enter_attempted=true,report_attempted=false}) and journal:pending(book_id),
            'interrupted dispatch lost its uncertainty')
        expect(journal:resolve(book_id),'explicit resolution could not retire the uncertain dispatch')
    end
end
local xhtml=copy(imported);xhtml.basis='filtered_xhtml_utf16'
local xhtml_position=copy(imported_wire);xhtml_position.source_position=xhtml
local cancelled_xhtml=assert(OfflineIntent.create(imported.book_id,xhtml_position,OfflineIntent.REASON))
values.books[imported.book_id].cancelled_local_position={id=cancelled_xhtml.id,page=cancelled_xhtml.page}
expect(journal:begin(imported.book_id,imported_wire,imported,'time'),
    'XHTML cancellation interfered with a confirmed TXT basis at the same coarse point')
print(('source_dispatch_spec: %d checks'):format(checks))
