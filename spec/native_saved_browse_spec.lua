package.path='./?.lua;./?/init.lua;'..package.path
local Browse=require('weread.lib.native_saved_browse')
local function row(key,copy,version,catalog)
    return {key=key,copy=copy,book_version=version,source_catalog_sha256=catalog}
end
local hash=('a'):rep(64)
local a,b=row(('1'):rep(64),0,1,hash),row(('2'):rep(64),0,1,hash)
local c=row(a.key,1,1,hash)
local old=row(('3'):rep(64),0,0,nil)
assert(Browse.copy_id(a)~=Browse.copy_id(c))
assert(Browse.edition({a,b})==Browse.edition({a,c}) and Browse.edition({})==nil)
local mixed=Browse.edition({a,old})
assert(mixed==Browse.edition({old,a}) and mixed~=Browse.edition({old,c}) and mixed~=Browse.edition({a,b}))
local conflict=row(('4'):rep(64),0,1,hash)
conflict.catalog_sha256=('b'):rep(64)
assert(Browse.edition({conflict})~=Browse.edition({a}))
assert(Browse.manual({cached=true,from_reader=true,anchor=a,reader_current=function() end}))
for _,key in ipairs({'saved_direction','unavailable_link_target','resume_fallback','saved_plan','saved_chapter_uid','offline_notice'}) do
    assert(not Browse.manual({cached=true,[key]=true}),key)
end
local db={owner='A',values={}}
function db:accountKey() return self.owner end
function db:getProfileState(key) return self.values[self.owner..key] end
function db:compareProfileState(key,prior,next_value)
    if self:getProfileState(key)~=prior then return false end
    self.values[self.owner..key]=next_value
    return true
end
local ctx={account='A',book={book_id='123'},scope={epoch=1}}
local function open(anchor) return Browse.open(db,ctx,mixed,anchor) end
local state,write=open()
assert(not state)
local _,stale=open()
write('title',{focus=Browse.copy_id(a)},{focus=Browse.copy_id(old)})
stale('stale',{}, {})
assert(open().query=='title' and open().base.focus==Browse.copy_id(a))
local _,reader_write=open(a)
reader_write('reader search',{first=Browse.copy_id(c)})
assert(open(a).query=='reader search' and not open(c) and open().query=='title')
ctx.scope.epoch=2
assert(not open())
ctx.scope.epoch=1
db.owner='B'
write('another account',{})
assert(not open())
db.owner='A'
assert(open().query=='title')
print('PASS: saved E-Ink browsing is scoped to manual requests, the account, login, verified edition and exact copy')
