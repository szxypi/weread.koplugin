package.path='./?.lua;'..package.path
local History=require('weread.lib.downloaded_query_history')
local account,state,reads,writes='a',{},0,0
local db={}
function db:accountKey() return account end
function db:getProfileState(key)
    assert(key==History.KEY and key~='bookstore_recent_searches_v1')
    reads=reads+1
    return state[account]
end
function db:compareProfileState(key,before,after)
    assert(key==History.KEY)
    if state[account]~=before then return false end
    writes=writes+1
    state[account]=after
    return true
end

local function entries() return assert(History.read(db,account)) end
assert(#entries()==0)
for i=1,History.LIMIT+2 do assert(History.record(db,account,'搜索 '..i,false)) end
assert(#entries()==History.LIMIT and entries()[History.LIMIT].keyword=='搜索 3')
assert(History.record(db,account,'搜索 4',false))
assert(entries()[1].keyword=='搜索 4' and #entries()==History.LIMIT)
local count=writes
assert(History.record(db,account,'搜索 4',false) and writes==count)
assert(History.record(db,account,'搜索 4',true) and #entries()==History.LIMIT)
assert(entries()[1].ignore_case and not entries()[2].ignore_case)
local _,snapshot=History.read(db,account)
assert(History.remove(db,account,snapshot,1))
assert(not entries()[1].ignore_case and not History.remove(db,account,snapshot))
assert(not History.record(db,account,string.rep('a',161),false))
assert(not History.record(db,account,'\255',false))
assert(not History.record(db,account,'　 ',true))
local _,retained=History.read(db,account)
account='b'
assert(#entries()==0 and not History.remove(db,'a',retained))
assert(not History.record(db,'a','foreign',true) and not state.b)
account='a'
assert(History.remove(db,'a',retained) and #entries()==0)

-- A compare-and-set failure reloads another completed search without losing it.
local save=db.compareProfileState
function db:compareProfileState(key,before,after)
    db.compareProfileState=save
    assert(History.record(db,account,'concurrent',true))
    return save(self,key,before,after)
end
assert(History.record(db,account,'first',false))
assert(entries()[1].keyword=='first' and entries()[2].keyword=='concurrent')
state.a={schema=1,entries={{keyword='\n',ignore_case=false}}}
assert(not History.read(db,'a') and not History.record(db,'a','repair',false))
state.a=nil
function db:getProfileState() account='b';return state.a end
assert(not History.record(db,'a','wrong',false) and not state.b)
account=nil
local previous_reads=reads
assert(not History.available(db,nil) and not History.record(db,nil,'guest',true) and reads==previous_reads)
print('Downloaded search terms retain their case mode, account, order and size after conditional writes')
