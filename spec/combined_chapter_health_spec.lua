package.path='./?.lua;'..package.path
local Archive=require('weread.lib.source_archive')
local Health=require('weread.lib.combined_chapter_health')
local path='/cache/whole book\n.epub'
local proof={opf_hash=('a'):rep(64),order={'chapter_1','chapter_7','chapter_9'},
    rendered_paths={chapter_1='first',chapter_7='second'}}
local now=os.time()
local older='1:2:300:'..(now-10)..':'..(now-10)
local stamp=older
local function stamp_file(name) assert(name==path);return stamp end
local calls=0
local health={first=true,second=false}
Archive.epub_chapters_readable=function(name,members)
    assert(name==path and members==proof.rendered_paths)
    calls=calls+1
    return health
end

local unreadable,receipt=Health.check(path,proof,nil,stamp_file)
assert(calls==1 and unreadable.chapter_7 and not unreadable.chapter_1 and not unreadable.chapter_9)
assert(Health.accept(receipt,stamp_file)==receipt and receipt)
local repeated=assert(Health.check(path,proof,receipt,stamp_file))
assert(calls==1 and repeated.chapter_7 and not repeated.chapter_9,'an unchanged scan lost its per-member result')

stamp='1:3:300:'..(now-10)..':'..(now-10)
health.second=true
assert(not Health.accept(receipt,stamp_file),'a replaced inode accepted a previous verification')
unreadable,receipt=Health.check(path,proof,receipt,stamp_file)
assert(calls==2 and not next(unreadable) and receipt,'the replacement was not rescanned')
proof.opf_hash=('b'):rep(64)
assert(Health.check(path,proof,receipt,stamp_file) and calls==3,'a different OPF accepted the previous results')

stamp='1:3:300:'..now..':'..now
unreadable,receipt=Health.check(path,proof,nil,stamp_file)
assert(unreadable and not receipt,'a file written in the current timestamp interval was cached')
stamp=older
health.second=nil
unreadable,receipt=Health.check(path,proof,nil,stamp_file)
assert(unreadable and not receipt,'a partial ZIP probe was cached')
Archive.epub_chapters_readable=function() stamp=nil;return health end
assert(not Health.check(path,proof,nil,stamp_file),'a file removed during verification was marked available')
print('PASS: combined EPUB verification reuse, replacement, time granularity, and partial results')
