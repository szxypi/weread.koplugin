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
local function receipt(book)
    local function file(uid)
        return {path='/books/'..book..'-'..uid..'.epub',file_id=string.rep(uid,64),
            uid=uid,sha256=string.rep('c',64),stamp='22:34:1024:200:199'}
    end
    return {book_id=book,version=7,catalog=string.rep('d',64),catalog_kind='regular',
        origin=file('1'),arrival=file('2'),location={xpointer='/body/p.0'}}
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
print('PASS: book-scoped offline Back migration, concurrent changes, stale completion and account limit')
