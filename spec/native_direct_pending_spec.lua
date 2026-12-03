-- Exercise the real SQLite database, including account and transaction guards.
package.path='./?.lua;'..package.path
local helper=require('spec.helpers.annotation_test_store')
local Crypto=require('weread.lib.crypto')
local Store=require('weread.lib.native_direct_pending')
local scope={vid='123',epoch=1};local active=scope
local owner=require('weread.lib.native_position_contract').account_key(scope.vid)
local path=os.tmpname()
local library={accountKey=function() return owner end,open=function() return helper.connect(path) end,
    openRead=function() return helper.connect(path) end}
local settings={auth_scope_matches=function(_,value) return value==active end}
local entry={owner=Crypto.sha256_hex('native-direct-account\0'..scope.vid),book_id='42',chapter_uid='12',
    book_version=7,chapter_idx=1,title='Fixture',missing_images=0,text_digest=string.rep('b',64),
    source_sha256=string.rep('c',64),key=string.rep('d',64),copy=0,file_id=string.rep('a',64)}
local live=function() return true end
local function estimates(ids)
    local db=helper.connect(path)
    local values=Store.display_estimates(db,ids)
    db:close()
    return values
end
local function positions(account)
    local db=helper.connect(path)
    local values,partial=Store.saved_positions(db,account)
    db:close()
    return values,partial
end
assert(not Store.read(library,settings,scope,entry,live))
assert(next(estimates({'42'}))==nil,'an old database required an estimate table')
assert(#positions()==0,'a missing reminder table projected a saved position')
assert(Store.save(library,settings,scope,entry,'/body/p.2',live,nil,23.5))
local first=assert(Store.read(library,settings,scope,entry,live));assert(first.xpointer=='/body/p.2')
assert(estimates({'42'})['42']==23.5 and next(estimates({'43'}))==nil,'estimate was shown for the wrong book')
local view=positions()
assert(#view==1 and view[1].book_id=='42' and view[1].chapter_uid=='12' and view[1].percent==23.5
    and not view[1].xpointer and not view[1].file_id, 'inventory did not project the exact reminder and hide its source')
local selected=positions(owner)[1]
selected.kind='reminder'
assert(#selected.resume_stamp==64 and not selected.xpointer and not selected.file_id)
assert(Store.resume_position(library,settings,scope,selected,live).xpointer==first.xpointer)
local foreign=positions('another-account')[1]
foreign.kind='reminder'
assert(not Store.resume_position(library,settings,scope,foreign,live),'foreign account could load a reminder')
assert(not Store.resume_position(library,settings,scope,selected,function() return false end),'obsolete action could load a reminder')
local cache=require('weread.lib.native_direct_cache');local original_open=cache.open
cache.open=function() return {file_id=entry.file_id} end
local listed={entry};assert(Store.mark(library,settings,scope,'42',listed,live) and entry.pending_offline==true,
    'verified saved chapter did not show its offline reminder')
entry.pending_offline=nil;cache.open=function() return {file_id=string.rep('e',64)} end
assert(Store.mark(library,settings,scope,'42',listed,live) and not entry.pending_offline,
    'changed saved file was given a reminder')
cache.open=original_open
assert(Store.save(library,settings,scope,entry,'/body/p.4',live,first))
assert(not Store.resume_position(library,settings,scope,selected,live),'old list row selected a newer reminder')
assert(next(estimates({'42'}))==nil,'a replacement without a catalog kept the old estimate')
assert(not positions()[1].percent,'inventory exposed a stale estimate')
local replaced=assert(Store.read(library,settings,scope,entry,live))
assert(Store.save(library,settings,scope,entry,'/body/p.5',live,replaced,25))
assert(not Store.save(library,settings,scope,entry,'/body/stale',live,first),
    'stale reminder overwrote a newer position')
assert(not Store.save(library,settings,scope,entry,'/body/unobserved',live),
    'unobserved existing reminder was overwritten')
local mismatched={};for key,value in pairs(first) do mismatched[key]=value end;mismatched.book_id='43';mismatched.xpointer='/body/p.5'
assert(not Store.save(library,settings,scope,entry,'/body/wrong-book',live,mismatched),
    'snapshot from another book overwrote the reminder')
assert(not Store.remove(library,settings,scope,entry,first,live),'old reminder deleted a newer one')
assert(estimates({'42'})['42']==25,'a stale update changed the displayed estimate')
assert(assert(Store.read(library,settings,scope,entry,live)).xpointer=='/body/p.5')
local calls=0
local latest=assert(Store.read(library,settings,scope,entry,live))
assert(not Store.save(library,settings,scope,entry,'/body/p.6',function() calls=calls+1;return calls<3 end,latest),
    'changed session committed a reminder')
assert(assert(Store.read(library,settings,scope,entry,live)).xpointer=='/body/p.5')
active={vid='456',epoch=2}
assert(not Store.read(library,settings,scope,entry,live) and not Store.save(library,settings,scope,entry,'x',live),
    'changed account accessed a reminder')
active=scope
local db=helper.connect(path);db:exec('BEGIN IMMEDIATE')
assert(not Store.save(library,settings,scope,entry,'x',live,latest),'concurrent writer was ignored')
db:exec('ROLLBACK');db:close()
local duplicate={};for key,value in pairs(entry) do duplicate[key]=value end;duplicate.copy=1
assert(not Store.rebind_copy(library,settings,scope,entry,duplicate,first,live),'an old snapshot moved a newer reminder')
calls=0
assert(not Store.rebind_copy(library,settings,scope,entry,duplicate,latest,function() calls=calls+1;return calls<3 end),
    'account or viewer change did not roll back the copy binding')
assert(assert(Store.read(library,settings,scope,entry,live)).xpointer==latest.xpointer)
local rebound=assert(Store.rebind_copy(library,settings,scope,entry,duplicate,latest,live))
assert(rebound.copy==1 and rebound.xpointer==latest.xpointer and estimates({'42'})['42']==25)
assert(not Store.read(library,settings,scope,entry,live) and Store.read(library,settings,scope,duplicate,live),
    'copy binding did not move with the preserved reminder')
assert(Store.rebind_copy(library,settings,scope,duplicate,entry,rebound,live))
local new=assert(Store.read(library,settings,scope,entry,live));assert(Store.remove(library,settings,scope,entry,new,live))
assert(not Store.read(library,settings,scope,entry,live),'confirmed reminder not removed')
assert(next(estimates({'42'}))==nil,'removing the reminder kept its estimate')
do
    local other_copy={};for key,value in pairs(duplicate) do other_copy[key]=value end
    other_copy.file_id=string.rep('f',64)
    assert(Store.save(library,settings,scope,entry,'/former',live,nil,26))
    local function projected(raw)
        for _,row in ipairs(positions(owner)) do
            row.kind='reminder'
            local record=Store.resume_position(library,settings,scope,row,live)
            if record and record.file_id==raw.file_id then return row end
        end
    end
    local stale=assert(projected(entry))
    local current=assert(Store.read(library,settings,scope,entry,live))
    assert(Store.save(library,settings,scope,entry,'/updated',live,current,27))
    assert(Store.save(library,settings,scope,other_copy,'/different-copy',live,nil,48))
    local row=assert(projected(entry))
    assert(not Store.remove_saved_position(library,settings,scope,stale,live),'old list row deleted a newer reminder')
    assert(not Store.remove_saved_position(library,settings,scope,foreign,live),'foreign list row removed a reminder')
    for _,kind in ipairs({'pending','review','unsent'}) do
        row.kind=kind
        assert(not Store.remove_saved_position(library,settings,scope,row,live),'non-reminder allowed removal')
    end
    row.kind='reminder'
    active={vid=scope.vid,epoch=scope.epoch+1}
    assert(not Store.remove_saved_position(library,settings,scope,row,live),'old sign-in could remove a reminder')
    active=scope
    local acquire=cache.acquire
    cache.acquire=function(_,account,book_id)
        assert(account==scope.vid and book_id==entry.book_id,'lease attempted against the wrong account or book')
        return nil,'busy'
    end
    assert(not Store.remove_saved_position(library,settings,scope,row,live),'a busy book did not retain its reminder')
    local owned,released=true,false
    cache.acquire=function()
        return {owns=function() return owned end,release=function() released=true end}
    end
    calls=0
    assert(not Store.remove_saved_position(library,settings,scope,row,function()
        calls=calls+1
        if calls==4 then owned=false end
        return true
    end) and released,'lost lease did not roll the removal back and release its descriptor')
    cache.acquire=acquire
    assert(assert(Store.read(library,settings,scope,entry,live)).xpointer=='/updated')
    local competing=helper.connect(path);competing:exec('BEGIN IMMEDIATE')
    assert(not Store.remove_saved_position(library,settings,scope,row,live),'concurrent database writer was ignored')
    competing:exec('ROLLBACK');competing:close()
    assert(Store.remove_saved_position(library,settings,scope,row,live),'missing cache prevented an exact removal')
    assert(not Store.read(library,settings,scope,entry,live) and Store.read(library,settings,scope,other_copy,live))
    assert(estimates({'42'})['42']==48,'removing a reminder deleted the other copy estimate')
    assert(not Store.remove_saved_position(library,settings,scope,row,live),'duplicate callback removed another record')
    assert(Store.remove_saved_position(library,settings,scope,assert(projected(other_copy)),live))
    assert(#positions(owner)==0 and next(estimates({'42'}))==nil,'removed reminder remained in the inventory')
end
assert(not Store.save(library,settings,scope,entry,'bad\nanchor',live),'invalid pointer saved')
assert(Store.save(library,settings,scope,entry,'/valid',live))
db=helper.connect(path)
local insert=db:prepare('INSERT INTO native_direct_offline_pending VALUES(?,?,?,?,?,?,?,?)')
for i=1,Store.MAX_RECORDS-1 do
    insert:bind(string.format('%064x',i),'42','12',7,entry.source_sha256,entry.key,0,'/valid'):step();insert:reset()
end
insert:close();db:close()
local another={};for key,value in pairs(entry) do another[key]=value end;another.file_id=string.rep('e',64)
assert(not Store.save(library,settings,scope,another,'/new',live),'full quota silently evicted an offline reminder')
latest=assert(Store.read(library,settings,scope,entry,live))
assert(Store.save(library,settings,scope,entry,'/updated',live,latest),'full quota prevented updating the same reminder')
db=helper.connect(path);db:exec("UPDATE native_direct_offline_pending SET chapter_uid='99'");db:close()
assert(not Store.read(library,settings,scope,entry,live) and not Store.save(library,settings,scope,entry,'/other',live),
    'different identity was accepted or overwritten')
do
    local reader=helper.connect(path)
    reader:exec('BEGIN;DELETE FROM native_direct_offline_pending;DELETE FROM native_direct_offline_display;')
    local pending=reader:prepare('INSERT INTO native_direct_offline_pending VALUES(?,?,?,?,?,?,?,?)')
    local display=reader:prepare('INSERT INTO native_direct_offline_display VALUES(?,?,?,?)')
    local ids={}
    for index=1,Store.MAX_RECORDS do
        local book_id=tostring(900000+index)
        local file_id=string.format('%064x',index)
        pending:reset():bind(file_id,index==3 and '1' or book_id,'12',7,entry.source_sha256,entry.key,0,'/p'):step()
        display:reset():bind(book_id,file_id,index==2 and '/past-page' or '/p',index==4 and 101 or 25):step()
        ids[index]=book_id
    end
    pending:close();display:close();reader:exec('COMMIT')
    local seen=0
    local prepare=reader.prepare
    function reader:prepare(sql)
        local stmt=prepare(self,sql)
        if sql:find('JOIN native_direct_offline_pending',1,true) then
            local step=stmt.step
            stmt.step=function(statement)
                local row=step(statement)
                if row then seen=seen+1 end
                return row
            end
        end
        return stmt
    end
    local page={'900001','900002','900003','900004','900005','900110','missing','900110'}
    local visible=Store.display_estimates(reader,page)
    assert(seen==4,'visible lookup read unrelated database rows or repeated a requested book')
    assert(visible['900001']==25 and visible['900005']==25 and visible['900110']==25
        and not visible['900002'] and not visible['900003'] and not visible['900004'],
        'visible lookup accepted a stale pointer, the wrong book or an invalid percent')
    local all=Store.display_estimates(reader,ids)
    for _,id in ipairs(page) do assert(all[id]==visible[id],'page estimate differed from the full shelf result') end
    assert(all['900256']==25 and Store.display_estimates(reader,{})['900256']==nil)
    reader:close()
end
do
    local reader=helper.connect(path)
    reader:exec('DELETE FROM native_direct_offline_pending')
    reader:close()
    local digest=string.rep('e',64)
    assert(Store.save(library,settings,scope,entry,'/remembered',live))
    local legacy=assert(Store.read(library,settings,scope,entry,live))
    local unverified=assert(positions(owner)[1]);unverified.kind='reminder'
    assert(not legacy.render_sha256,'the legacy record invented a rendered digest')
    assert(not Store.save(library,settings,scope,entry,'/remembered',live,legacy,nil,nil,'bad'))
    assert(Store.save(library,settings,scope,entry,'/remembered',live,legacy,31,nil,digest))
    assert(not Store.resume_position(library,settings,scope,unverified,live),
        'an old list selection ignored the changed render proof')
    local row=assert(positions(owner)[1]);row.kind='reminder'
    local exact=assert(Store.resume_position(library,settings,scope,row,live))
    assert(exact.render_sha256==digest and row.percent==31 and not row.render_sha256,
        'the proof disappeared or was exposed in the inventory')
    assert(not Store.save(library,settings,scope,entry,'/newer',live,legacy),
        'a legacy snapshot overwrote the proven reminder')
    assert(not Store.save(library,settings,scope,duplicate,'/newer',live,exact),
        'an unproven copy advanced a reminder')
    assert(not Store.save(library,settings,scope,duplicate,'/newer',live,exact,nil,nil,string.rep('f',64)),
        'different rendered XHTML advanced a reminder')
    assert(not Store.save(library,settings,scope,duplicate,exact.xpointer,live,exact,nil,nil,digest),
        'opening the same location changed the copy binding')
    assert(Store.save(library,settings,scope,entry,'/newer',live,exact,32,nil,digest))
    assert(not Store.save(library,settings,scope,duplicate,'/advanced',live,exact,nil,nil,digest),
        'a stale snapshot advanced a newer reminder')
    local previous=assert(Store.read(library,settings,scope,entry,live))
    local guarded=0
    assert(not Store.save(library,settings,scope,duplicate,'/advanced',function()
        guarded=guarded+1;return guarded<3
    end,previous,nil,nil,digest),'changed session moved the copy binding')
    assert(assert(Store.read(library,settings,scope,entry,live)).xpointer==previous.xpointer)
    assert(Store.save(library,settings,scope,duplicate,'/advanced',live,previous,37,nil,digest))
    local advanced=assert(Store.read(library,settings,scope,duplicate,live))
    assert(advanced.copy==duplicate.copy and advanced.xpointer=='/advanced' and advanced.render_sha256==digest
        and not Store.read(library,settings,scope,entry,live) and estimates({'42'})['42']==37,
        'position, copy binding and estimate did not move together')
    local moved=assert(Store.rebind_copy(library,settings,scope,duplicate,entry,advanced,live))
    assert(moved.render_sha256==digest and moved.xpointer==advanced.xpointer)
    assert(Store.save(library,settings,scope,entry,'/different',live,moved))
    assert(not assert(Store.read(library,settings,scope,entry,live)).render_sha256,
        'an unverified update inherited a render digest')
end
os.remove(path);os.remove(path..'-wal');os.remove(path..'-shm')
print('PASS: native offline reminders preserve account, identity, transaction and newer-position guards')
