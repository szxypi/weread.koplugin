local Return=require('weread.lib.chapter_link_return')
local owner=string.rep('a',20)
local scope={vid='900000',epoch=7}
local key='chapter_link_return_v1'
local library={accountKey=function() return owner end}
function library:getProfileState(name)
    assert(name==key)
    return self.state
end
function library:compareProfileState(name,expected,state,durable)
    assert(name==key and durable)
    if self.state~=expected then return false end
    self.state=state
    return true
end
local host={library_db=library,settings={auth_scope_matches=function(_,value) return value==scope end}}
local function receipt(book,origin,arrival)
    local function file(uid)
        return {path='/books/'..book..'-'..uid..'.epub',file_id=string.rep(uid,64),
            uid=uid,sha256=string.rep('c',64),stamp='22:34:1024:200:199'}
    end
    return {book_id=book,version=7,catalog=string.rep('d',64),catalog_kind='regular',
        origin=file(origin or '1'),arrival=file(arrival or '2'),location={xpointer='/body/p.0'}}
end
local function save(book)
    assert(Return.remember(host,scope,owner,receipt(book)))
    return assert(Return.read(host,book))
end

local legacy=save('900001').back[1]
legacy.revision=nil
library.state=legacy
local other=save('900002')
assert(Return.current(host,legacy) and Return.current(host,other),'legacy book did not survive migration')

-- A concurrent change to a different book must be retained when the
-- successful Back removes its own book's receipt.
local compare=library.compareProfileState
function library:compareProfileState(...)
    self.compareProfileState=compare
    save('900003')
    return compare(self,...)
end
assert(Return.move(host,scope,owner,legacy,'back'))
assert(not Return.read(host,'900001'))
assert(Return.current(host,other) and Return.read(host,'900003'))

local replacement=save('900002')
assert(other.revision~=replacement.revision,'an identical newer jump needs its own revision')
assert(not Return.move(host,scope,owner,other,'back'),'a late completion consumed a newer return')
assert(Return.current(host,replacement))

for index=4,20 do save(tostring(900000+index)) end
assert(#library.state.books==16 and Return.read(host,'900005') and not Return.read(host,'900004'))
save('900005')
save('900021')
assert(#library.state.books==16 and Return.read(host,'900005') and not Return.read(host,'900006'))

library.state.books[2]=library.state.books[1]
assert(not Return.read(host,'900021') and not Return.remember(host,scope,owner,receipt('900022')),
    'ambiguous stored receipts must not authorize a return or be overwritten')

library.state=nil
local id='900099'
local function state() return assert(Return.read(host,id)) end
local first=save(id)
local onward=receipt(id,'2','3')
onward.origin.stamp='22:34:1024:200:201'
assert(Return.remember(host,scope,owner,onward,first),'access-time update broke the connected history')
local newest=state()
assert(#newest.back==2 and newest.back[2].arrival.path==first.back[1].arrival.path)
assert(not Return.remember(host,scope,owner,receipt(id,'3','4'),first),'stale handoff replaced the current history')
local function load(raw,uid,direction)
    local current=receipt(id,'1',uid)
    return Return.load(host,{auth=scope,owner=owner,book_id=id,book_version=current.version,
        path=current.arrival.path,file_id=current.arrival.file_id},raw,direction)
end
assert(load(newest,'3').origin.uid=='2')
newest.back[2].catalog=string.rep('e',64)
assert(not load(newest,'3'),'unrelated catalog authorized a stored history')
newest.back[2].catalog=newest.back[1].catalog
function library:compareProfileState(...)
    self.compareProfileState=compare
    save('900098')
    return compare(self,...)
end
local reversed=receipt(id,'3','2')
reversed.location.xpointer='/body/p.3'
assert(Return.move(host,scope,owner,newest,'back',reversed),'a concurrent update to another book lost a valid move')
local popped=state()
assert(load(popped,'2').origin.uid=='1' and #popped.back==1 and popped.revision>newest.revision)
assert(load(popped,'2','forward').location.xpointer=='/body/p.3')
assert(not Return.move(host,scope,owner,first,'back'),'an old copy of a restored head consumed its new revision')
assert(Return.read(host,'900098'),'consuming one hop erased another book')
assert(Return.move(host,scope,owner,popped,'back',receipt(id,'2','1')))
local forward=state()
assert(#forward.back==0 and #forward.forward==2 and load(forward,'1','forward').origin.uid=='2')
assert(Return.move(host,scope,owner,forward,'forward',receipt(id,'1','2')))
local middle=state()
assert(load(middle,'2','forward').origin.uid=='3' and load(middle,'2').origin.uid=='1')
assert(not Return.move(host,scope,owner,popped,'forward',receipt(id,'2','3')),
    'an unchanged destination authorized an old revision')
assert(Return.move(host,scope,owner,middle,'forward',receipt(id,'2','3')))
assert(#state().back==2 and #state().forward==0)
for uid=3,6 do
    assert(Return.remember(host,scope,owner,receipt(id,tostring(uid),tostring(uid+1)),state()))
end
local last=state()
assert(last.back[1].origin.uid=='6' and #last.back==4 and last.back[4].origin.uid=='3')
for uid=7,4,-1 do
    assert(Return.move(host,scope,owner,state(),'back',receipt(id,tostring(uid),tostring(uid-1))))
end
assert(#state().forward==4 and #state().back==0)
assert(not load(state(),'7','forward'),'a different arrival authorized Forward')
assert(Return.remember(host,scope,owner,receipt(id,'3','8'),state()))
assert(#state().forward==0 and #state().back==1,'a new branch kept an old Forward destination')
local disconnected=receipt(id,'8','9')
disconnected.origin.stamp='22:35:1024:200:199'
assert(Return.remember(host,scope,owner,disconnected,state()))
assert(#state().back==1,'an EPUB replacement linked to unrelated history')
local after_replacement=state()
assert(Return.clear(host,scope,owner,after_replacement) and not Return.read(host,id))
print('PASS: offline chapter-link history, migration, concurrency, file identity and storage limits')
