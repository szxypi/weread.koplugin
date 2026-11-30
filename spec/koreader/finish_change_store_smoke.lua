require('setupkoenv');package.path=assert(arg[1])..'/?.lua;'..package.path
local root=assert(arg[2]);assert(root:match('^/dev/shm/'));assert(require('libs/libkoreader-lfs').mkdir(root))
local ffi,json=require('ffi'),require('json');require('ffi/posix_h')
pcall(ffi.cdef,'int fork(void); int waitpid(int, int *, int); void _exit(int); void *mmap(void *, unsigned long, int, int, int, long); int munmap(void *, unsigned long);')
local codec={json_encode=function(_self,v) return json.encode(v) end,json_decode=function(_self,v) return json.decode(v) end}
local account='900000';local library=require('weread.lib.library_db'):new{data_dir=root,get=function(_self,key,default) return key=='account' and {user_vid=account} or default end}
local Store=require('weread.lib.finish_change_store');local store=Store:new(library,codec)
local C=require('weread.lib.finish_change_contract');local metadata=C.make({books={{bookId='41',finishReading=0}}},
    {book={bookId='41',chapterUid=2,chapterIdx=2,chapterOffset=100,progress=37.5}},'41',true).metadata
local scope={vid='900000',epoch=1};local checks=0;local function expect(v,label) checks=checks+1;assert(v,label) end
expect(store:read().phase=='idle','new journal not empty')
local record=assert(store:begin(metadata,scope,0));expect(store:owns(record,'prepared'),'prepared intent not durable')
expect(not store:begin(metadata,scope,0),'prepared intent replaced')
expect(store:finish(record,'prepared') and not store:claim(record),'cancelled preparation dispatched late')
record=assert(store:begin(metadata,scope,store:read().revision))
local memory=ffi.C.mmap(nil,4096,3,0x21,-1,0);assert(memory~=ffi.cast('void *',-1));local counter=ffi.cast('int *',memory)
local function fork()
    local pid=tonumber(ffi.C.fork());assert(pid>=0)
    if pid==0 then
        while counter[0]==0 do require('socket').sleep(.001) end
        if store:claim(record) then counter[1]=counter[1]+1 end;ffi.C._exit(0)
    end
    return pid
end
local a,b=fork(),fork();counter[0]=1
for _i,pid in ipairs({a,b}) do local status=ffi.new('int[1]');assert(ffi.C.waitpid(pid,status,0)==pid);expect(status[0]==0,'claim child failed') end
expect(counter[1]==1 and store:read().phase=='pending','concurrent claim not exclusive')
local blocker=assert(library:open());blocker:exec('BEGIN IMMEDIATE')
local concurrent=store:read()
blocker:exec('ROLLBACK');blocker:close()
expect(concurrent and concurrent.phase=='pending','journal read failed while another connection held the write lock')
local reopened=Store:new(library,codec);expect(reopened:owns(record,'pending') and not reopened:claim(record),'restart replayed possible dispatch')
expect(not reopened:finish(record,'prepared'),'pending cleared as unsent')
local real_open,real_read=library.open,library.openRead
library.open=function() return nil end
library.openRead=function() return nil end
local owned,reason=store:owns(record,'pending')
library.open,library.openRead=real_open,real_read
expect(not owned and reason=='storage','journal ownership did not report an unreadable store')
account='900099';expect(store:read().phase=='idle' and not store:owns(record),'account intent leaked');account='900000'
local open=library.open
local full_checks=0
function library:open()
    local db=assert(open(self));return {exec=function(_self,sql) return db:exec(sql) end,prepare=function(_self,sql)
        full_checks=full_checks+1
        expect(tonumber(db:rowexec('PRAGMA synchronous'))==2,'SQLite not FULL');return db:prepare(sql)
    end,close=function() return db:close() end}
end
expect(not store:claim(record) and full_checks>0,'pending claim bypassed FULL write guard');library.open=open
expect(store:owns(record,'pending'),'read-only ownership check failed')
function library:open()
    local db=assert(open(self));return {exec=function(_self,sql) if sql=='COMMIT' then error('synthetic commit failure') end;return db:exec(sql) end,
        prepare=function(_self,sql) return db:prepare(sql) end,close=function() return db:close() end}
end
expect(not store:finish(record,'pending'),'failed commit reported success');library.open=open
expect(store:owns(record,'pending'),'rollback lost intent');expect(store:finish(record,'pending'),'verified state not finished')
local queue=require('weread.lib.finish_queue_store'):new(library)
local claim=assert(queue:transition(assert(queue:put('41',false,true)),'dispatching'))
record=assert(store:begin(metadata,scope,store:read().revision,claim))
expect(record.queue_token==claim.id,'prepared journal did not bind its queue claim')
function library:open()
    local db=assert(open(self));return {exec=function(_self,sql) if sql=='COMMIT' then error('synthetic commit failure') end;return db:exec(sql) end,
        prepare=function(_self,sql) return db:prepare(sql) end,close=function() return db:close() end}
end
expect(not store:finish(record,'prepared',true),'failed cancellation transaction reported success');library.open=open
expect(queue:get('41').id==claim.id and store:owns(record,'prepared'),'rollback lost one half of an unsent change')
expect(store:finish(record,'prepared',true) and not queue:get('41') and not store:claim(record),
    'offline cancellation did not retire both records before dispatch')

claim=assert(queue:transition(assert(queue:put('41',false,true)),'dispatching'))
record=assert(store:begin(metadata,scope,store:read().revision,claim))
counter[0],counter[1],counter[2]=0,0,0
local sender=fork()
local cancel=tonumber(ffi.C.fork());assert(cancel>=0)
if cancel==0 then
    while counter[0]==0 do require('socket').sleep(.001) end
    if store:finish(record,'prepared',true) then counter[2]=1 end
    ffi.C._exit(0)
end
counter[0]=1
for _,pid in ipairs({sender,cancel}) do
    local status=ffi.new('int[1]');assert(ffi.C.waitpid(pid,status,0)==pid and status[0]==0)
end
expect(counter[1]+counter[2]==1,'cancel and dispatch both won, or both lost')
if counter[1]==1 then
    expect(store:read().phase=='pending' and queue:get('41').id==claim.id,'cancellation retired a possibly sent claim')
    expect(not store:finish(store:read(),'pending',true),'possibly sent record accepted an offline cancellation')
    assert(store:finish(record,'pending') and queue:remove(claim))
else
    expect(store:read().phase=='idle' and not queue:get('41'),'cancellation did not finish both records')
end
local db=assert(library:open());db:exec("UPDATE finish_write_state SET payload='{}' WHERE id=1");db:close()
expect(not store:read() and not store:begin(metadata,scope,store:read() and 0),'corrupt intent replaced')
ffi.C.munmap(memory,4096)
print('PASS: finished-mark SQLite FULL, rollback and fork claim ('..checks..' checks)')
