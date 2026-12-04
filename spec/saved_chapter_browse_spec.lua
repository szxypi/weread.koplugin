package.path='./?.lua;./?/init.lua;'..package.path
local Browse=require('weread.lib.saved_chapter_browse')
local db={owner='test-owner',states={},revision=('F'):rep(32)}
function db:accountKey() return self.owner end
function db:getChapterCatalogRevision() return self.revision end
function db:getProfileState(key) return self.states[self.owner..key] end
function db:compareProfileState(key,raw,next_state)
    if raw~=self:getProfileState(key) then return false end
    self.states[self.owner..key]=next_state
    return true
end
local host={library_db=db,settings={epoch=1}}
function host.settings:get_auth_scope() return {epoch=self.epoch} end
function host.settings:auth_scope_matches(auth) return self.epoch==auth.epoch end
local source={book_id='9000000000000001',current=function() return true end}
local rows={{chapter_id='first'}, {chapter_id='second'}, {chapter_id='third'}}
local base=Browse.position(rows,{first=1,focus=2})
local filtered={first='third',focus='third'}
assert(base.first=='first' and base.focus=='second')
local function open() return Browse.open(host,source,db.revision) end
local previous,save=open()
local _,concurrent=open()
assert(not previous)
save('chapter',base,filtered)
concurrent('stale',base,filtered)
assert(open().query=='chapter','second stale menu replaced the current preference')
local indices=Browse.resolve({rows[3],rows[2]},open().base)
assert(not indices.first and indices.focus==2)
assert(Browse.resolve({rows[1]},base).first==1 and not Browse.resolve({rows[3]},base))
source.reader={current_chapter='3',exact_version=2}
local reader,save_reader=Browse.open(host,source,db.revision,{uid='3'},2)
assert(not reader)
save_reader('reader',base,filtered)
assert(Browse.open(host,source,db.revision,{uid='3'},2).query=='reader')
assert(not Browse.open(host,source,db.revision,{uid='4'},2))
source.reader.exact_version=3
assert(not Browse.open(host,source,db.revision,{uid='3'},2))
for _,reader_hint in ipairs({{earlier_version=1}, {adjacent={direction=1}}, {unavailable_chapter='3'}}) do
    source.reader=reader_hint
    assert(select('#',open())==0)
end
source.reader=nil
assert(not Browse.open(host,source,db.revision,nil,7),'another downloaded edition inherited the search')
source.book_id='9000000000000002'
assert(not open())
source.book_id='9000000000000001'
db.owner='other-owner'
save('other',base,filtered)
assert(not open())
db.owner='test-owner'
host.settings.epoch=2
save('expired',base,filtered)
assert(not open())
host.settings.epoch=1
db.revision=('A'):rep(32)
save('wrong revision',base,filtered)
assert(not open())
db.revision=('F'):rep(32)
assert(open().query=='chapter')
assert(not Browse.open(host,source,'legacy'))
print('PASS: downloaded-chapter searches are bound to catalog, reader context and account')
