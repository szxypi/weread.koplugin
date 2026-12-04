package.path='./?.lua;'..package.path
local waits=0;package.preload.socket=function() return {sleep=function() waits=waits+1 end} end
local Task=require('weread.lib.shelf_membership_write')
local Access=require('weread.lib.native_read_access')
local Auth=require('weread.lib.native_authorization')
local checks=0
local function expect(value,label) checks=checks+1;assert(value,label) end
local function shelf(...)
    local books={};for _i,id in ipairs({...}) do books[#books+1]={bookId=id,title='Synthetic '..id} end
    return {books=books,archive={}}
end
local function fixture(queue,operation)
    local f={queue=queue,requests={},bodies={},valid=true,revision=1}
    local grant={vid='900000',accessToken='synthetic-access'}
    local store={read=function() return grant,f.revision,nil,false end}
    local settings={get_auth_scope=function() return {vid='900000',epoch=1} end,auth_scope_matches=function() return f.valid end}
    local response,empty={},{}
    local client={json_encode=function(_self,body) if body==empty then return '[]' end;f.bodies[#f.bodies+1]=body;return 'encoded' end,
        json_decode=function(_self,value) if value=='[]' then return empty end;if response.invalid then error('private JSON') end;return response.data or response end,
        request=function(_self,options)
            expect(options.skip_cookie and options.persist_response_cookies==false and options.sensitive,'membership request leaked shared Web state')
            expect(options.headers.vid=='900000' and options.headers.accessToken=='synthetic-access' and not options.headers.Cookie,'captured owner/grant lost')
            f.requests[#f.requests+1]=options;response=assert(table.remove(f.queue,1),'missing fixture response')
            if response.raise then error(response.raise==true and 'private transport' or response.raise,0) end
            if response.timeout then return nil,'timeout' end
            if response.stream then options.sink(response.stream) end
            return response.raw or 'fixture',response.status or 200,{}
        end}
    f.selected=Access.capture(settings,store);f.client,f.settings=client,settings
    local base=shelf('41');local members=Task.members(base)
    f.plan={book_id='42',operation=operation or 'add',before=false,members=members,members_digest=Task.digest(members)}
    if operation=='remove' then
        base=shelf('41','42');f.plan.before=true;f.plan.members=Task.members(base);f.plan.members_digest=Task.digest(f.plan.members)
    end
    function f.run(owns) return Task.run(client,settings,f.selected,f.plan,owns or function() return true end) end
    return f
end
local f=fixture({shelf('41'),{succ=1},shelf('41','42')});local r=f.run()
expect(r.kind=='confirmed' and r.confirmed and r.attempted and #f.requests==3,'confirmed add did not use one preflight, POST and GET')
expect(f.requests[2].url=='https://i.weread.qq.com/shelf/add' and f.requests[2].method=='POST'
    and #f.bodies[1].bookIds==1 and f.bodies[1].bookIds[1]=='42','wrong native add body')
f=fixture({shelf('41','42'),{succ=true},shelf('41')},'remove');r=f.run()
expect(r.confirmed and f.requests[2].url=='https://i.weread.qq.com/shelf/delete','remove protocol differs from validated Python')
f=fixture({shelf('41','42')});r=f.run();expect(r.kind=='noop' and not r.attempted and #f.requests==1,'already-desired membership posted again')
f=fixture({shelf('41','43')});r=f.run();expect(r.kind=='changed' and not r.attempted and #f.requests==1,'unrelated preflight change was overwritten')
f=fixture({shelf('41')});r=f.run(function() return false end);expect(not r.attempted and r.kind=='unavailable','revoked journal allowed POST')
for _i,reply in ipairs({{}, {succ=0}, {succ='1'}, {success=true}, {succ=1,success=false}, {succ=1,errcode=0,errCode=-1}, {raise=true}, {status=401}, {status=429}}) do
    f=fixture({shelf('41'),reply,shelf('41','42')});r=f.run()
    expect(r.attempted and not r.confirmed and r.kind=='unconfirmed' and #f.requests==3,'unknown/rejected write was accepted or replayed')
end
f=fixture({shelf('41'),{succ=1},shelf('41'),shelf('41'),shelf('41')});r=f.run()
expect(not r.confirmed and #f.requests==5 and waits>=2,'stale readback was unbounded or treated as success')
f=fixture({shelf('41'),{succ=1},shelf('41','42','43')});r=f.run()
expect(not r.confirmed and r.acknowledged and #f.requests==3,'unrelated post-write membership change was silently confirmed')
for _i,reply in ipairs({{books={{bookId='41',title='One'},{bookId='41',title='Duplicate'}}},{books={},archive={}},
    {status=401},{status=429},{status=503},{timeout=true},{invalid=true},{raw=string.rep('x',4*1024*1024+1)}}) do
    f=fixture({reply});r=f.run()
    if reply.books and #reply.books==0 then expect(r.kind=='changed' and not r.attempted,'empty shelf was not a changed preflight')
    else
        local reason=({[401]='login',[429]='rate_limited',[503]='temporary'})[reply.status]
        expect(r.kind==(reason or reply.timeout and 'temporary' or 'unavailable') and not r.attempted and #f.requests==1,
        'invalid/preflight rejection attempted a write') end
end
f=fixture({{books={{bookId='41',title='Synthetic'}}}});r=f.run()
expect(r.kind=='unavailable' and not r.attempted and #f.requests==1,'missing group data authorized a membership write')
f=fixture({shelf('41'),{succ=1},{books={{bookId='41',title='Synthetic'},{bookId='42',title='Synthetic'}}},
    {books={{bookId='41',title='Synthetic'},{bookId='42',title='Synthetic'}}},
    {books={{bookId='41',title='Synthetic'},{bookId='42',title='Synthetic'}}}});r=f.run()
expect(r.attempted and not r.confirmed and r.kind=='unconfirmed' and #f.requests==5,
    'missing groups after a write were treated as a complete readback')
for _i,reply in ipairs({{status=401},{status=403},{status=429},{raise='native_auth/shelf/http_401'},
    {errcode=401},{status=401,raw=string.rep('x',4*1024*1024+1)},
    {status=401,stream=string.rep('x',4*1024*1024+1)}}) do
    f=fixture({reply});local preview=Task.preview(f.client,f.settings,f.selected)
    expect(not preview.snapshot and (preview.read_error=='login')==(reply.status==401 and not reply.raw and not reply.stream),
        'only a bounded, explicit HTTP401 may request native recovery')
end
f=fixture({shelf('41'),{succ=1},{status=401},{status=401},{status=401}});r=f.run()
expect(r.attempted and r.kind=='unconfirmed' and #f.requests==5,'post-write401 requested renewal or discarded uncertainty')
f=fixture({})
local auth=Auth:new(f.client,{expected_vid='900000'})
for _i,id in ipairs({'MP_1','0','42/other',string.rep('1',21)}) do
    expect(not pcall(auth.write_shelf_membership,auth,f.selected.credentials,id,'add') and #f.requests==0,'nonordinary target reached HTTP')
end
expect(not pcall(auth.write_shelf_membership,auth,f.selected.credentials,'42','finish') and #f.requests==0,'unverified markstatus API was exposed')
local target='MP_WXS_42'
f=fixture({shelf('41'),{succ=1},shelf('41',target)})
f.plan.book_id=target;f.plan.protected_digest=Task.protected(shelf('41'),target)
r=f.run();expect(r.confirmed and f.requests[2].url=='https://i.weread.qq.com/shelf/add','account subscription not confirmed')
expect(f.bodies[1].bookIds[1]==target and #f.bodies[1].albumIds==0 and #f.bodies[1].archiveIds==0,'account request lost verified arrays')
f=fixture({shelf('41',target),{succ=1},shelf('41')},'remove')
f.plan.book_id=target;f.plan.members=Task.members(shelf('41',target));f.plan.members_digest=Task.digest(f.plan.members)
f.plan.protected_digest=Task.protected(shelf('41',target),target)
r=f.run();expect(r.confirmed and f.requests[2].url=='https://i.weread.qq.com/shelf/delete','account unsubscribe failed')
local altered=shelf('41',target);altered.books[1].secret=1
f=fixture({shelf('41'),{succ=1},altered});f.plan.book_id=target;f.plan.protected_digest=Task.protected(shelf('41'),target)
r=f.run();expect(r.attempted and not r.confirmed and r.kind=='unconfirmed','unrelated flag change was confirmed')
f=fixture({shelf('41'),{},shelf('41',target)});f.plan.book_id=target;f.plan.protected_digest=Task.protected(shelf('41'),target)
r=f.run();expect(r.attempted and not r.confirmed and r.kind=='unconfirmed' and #f.requests==3,'unknown account receipt was replayed or confirmed')
f=fixture({shelf('41')});f.plan.book_id=target;f.plan.protected_digest=string.rep('0',64)
r=f.run();expect(not r.attempted and #f.requests==1,'changed protected snapshot reached HTTP')
for _,id in ipairs({'MP_WXS_0','MP_WXS_42/extra','MP_WXS_'..string.rep('9',21)}) do
    expect(not Task.book_id(id),'invalid public account accepted')
end
f=fixture({});f.client.json_decode=function() return {} end;f.client.json_encode=function() return '{}' end
auth=Auth:new(f.client,{expected_vid='900000'})
expect(not pcall(auth.write_shelf_membership,auth,f.selected.credentials,target,'add') and #f.requests==0,'untyped empty arrays reached transport')
print(('shelf_membership_write_spec: %d checks'):format(checks))
