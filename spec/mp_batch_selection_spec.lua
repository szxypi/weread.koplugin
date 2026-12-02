package.path='./?.lua;'..package.path
local owner,state,held='first',{},{}
local library={}
function library:accountKey() return owner end
function library:databasePath() return '/profile/'..owner..'.db' end
function library:getProfileState(name) return state[owner..name] end
function library:compareProfileState(name,expected,value,durable)
    local key=owner..name
    assert(durable==true)
    if state[key]~=expected then return false end
    state[key]=value;return true
end
package.preload['weread.lib.file_lease']=function() return {open=function(path,options)
    assert(options.create and options.empty and path==library:databasePath()..'.mp-batch')
    if held[path] then return nil end
    local lease={}
    held[path]=lease
    function lease:owns() return held[path]==self end
    function lease:release() assert(self:owns());held[path]=nil end
    return lease
end} end
local Selection=require('weread.lib.mp_batch_selection')
local root='/profile/saved'
local channel='MP_WXS_900000'
local a,b=string.rep('a',64),string.rep('b',64)
local plan=assert(Selection.new(library,owner,channel,root))
assert(not Selection.new(library,owner,'CB_fixture',root))
local previous,readable=plan:read();assert(previous==nil and readable)
local lease=assert(plan:lock());assert(not plan:lock())
assert(not plan:replace(lease,nil,{a,a}) and not plan:replace(lease,nil,{[2]=a}))
local first=assert(plan:replace(lease,nil,{a,b}))
assert(first.revision==1 and first.keys[2]==b and first.target==plan.target and not first.path)
assert(not plan:replace(lease,nil,{b}))
lease:release()
assert(not plan:replace(lease,first,nil))
local fresh=assert(Selection.new(library,owner,channel,root))
assert(fresh:read()==first)
local elsewhere=assert(Selection.new(library,owner,'MP_WXS_900001',root))
assert(elsewhere:read()==nil)
local moved=assert(Selection.new(library,owner,channel,root..'-new'))
assert(moved:read()==first and moved.target~=first.target)
owner='second'
assert(not plan:lock() and select(2,plan:read())==false)
assert(Selection.new(library,owner,channel,root):read()==nil)
owner='first'
lease=assert(fresh:lock())
local second=assert(fresh:replace(lease,first,{b}))
assert(second.revision==2 and second.keys[1]==b and not fresh:replace(lease,first,nil))
local cleared=assert(fresh:replace(lease,second,nil))
assert(cleared.revision==3 and not cleared.keys and not cleared.target)
assert(not plan:replace(lease,nil,{a}) and not plan:replace(lease,first,{a}))
owner='second'
assert(not fresh:replace(lease,cleared,{a}))
owner='first';lease:release()
state[owner..plan.name]={schema=1,revision=4,keys={a},target=plan.target,raw_title='bad'}
assert(select(2,plan:read())==false)
print('PASS: per-account article selection guards identities, concurrent claims and stale changes')
