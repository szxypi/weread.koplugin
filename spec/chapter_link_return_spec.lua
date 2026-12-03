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

local legacy=save('900001')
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
assert(Return.consume(host,scope,owner,legacy))
assert(not Return.read(host,'900001'))
assert(Return.current(host,other) and Return.read(host,'900003'))

local replacement=save('900002')
assert(other.revision~=replacement.revision,'an identical newer jump needs its own revision')
assert(not Return.consume(host,scope,owner,other),'a late completion consumed a newer return')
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
assert(#newest.previous==1 and newest.previous[1].arrival.path==first.arrival.path)
assert(not Return.remember(host,scope,owner,receipt(id,'3','4'),first),'stale handoff replaced the current history')
local function load(raw)
    return Return.load(host,{auth=scope,owner=owner,book_id=id,book_version=raw.version,
        path=raw.arrival.path,file_id=raw.arrival.file_id},raw)
end
assert(load(newest).origin.uid=='2')
newest.previous[1].catalog=string.rep('e',64)
assert(not load(newest),'unrelated catalog authorized a stored history')
newest.previous[1].catalog=newest.catalog
function library:compareProfileState(...)
    self.compareProfileState=compare
    save('900098')
    return compare(self,...)
end
assert(Return.consume(host,scope,owner,newest),'a concurrent update to another book lost a valid pop')
local popped=state()
assert(popped.origin.uid=='1' and popped.arrival.uid=='2' and not popped.previous and popped.revision>newest.revision)
assert(not Return.consume(host,scope,owner,first),'an old copy of a restored head consumed its new revision')
assert(Return.read(host,'900098'),'consuming one hop erased another book')
for uid=2,6 do
    assert(Return.remember(host,scope,owner,receipt(id,tostring(uid),tostring(uid+1)),state()))
end
local last=state()
assert(last.origin.uid=='6' and #last.previous==3 and last.previous[3].origin.uid=='3')
local disconnected=receipt(id,'7','8')
disconnected.origin.stamp='22:35:1024:200:199'
assert(Return.remember(host,scope,owner,disconnected,last))
assert(not state().previous,'an EPUB replacement linked to unrelated history')
print('PASS: offline Back history, migration, concurrent changes, file identity and storage limits')
