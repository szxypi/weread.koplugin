package.path='./?.lua;'..package.path
local files,stamps,serial={},{},0
local writable=true
package.preload['weread.lib.content']=function()
    return {
        book_resolved_dir=function(_,_,book) return book.cache_dir end,
        load_retained_link_catalog=function(path) return files[path] end,
        save_retained_link_catalog=function(path,value)
            if not writable then return false end
            serial=serial+1
            files[path],stamps[path]=value,tostring(serial)
            return true
        end,
    }
end
local Saved=require('weread.lib.retained_link_catalog')
local account=string.rep('a',20)
local host={settings={},library_db={accountKey=function() return account end}}
local book={book_id='10',bookVersion=8,cache_dir='/books/10'}
local function current() return true end
local function stamp(path) return stamps[path] end
local raw={
    {chapterUid='1',title='A title',files={'Text/./body.xhtml'}},
    {chapterId='2',href='Text/very%20old.xhtml#note'},
    {chapterUid='3',title='Another title',chapterIdx=3},
    {chapterUid='4',files={'Text/very old.xhtml'}},
}
local positions={
    {chapterUid='4',chapterIdx=4},{chapterUid='1',chapterIdx=1},
    {chapterUid='2'},{chapterUid='3',chapterIdx=3},
}
local path=assert(Saved.path(host,book,7))
assert(Saved.preserve(host,book,7,raw,nil,current))
local rows,digest,snapshot=Saved.snapshot(host,book,7,'1',stamp)
assert(#rows==4 and rows[1].files[1]=='Text/body.xhtml' and rows[2].files[1]=='Text/very old.xhtml'
    and #rows[3].files==0 and rows[4].files[1]==rows[2].files[1] and not rows[1].title and not rows[3].chapterIdx)
assert(digest and Saved.current(host,book,snapshot,stamp))
assert(not Saved.snapshot(host,book,7,'3',stamp))
assert(not Saved.order(host,book,7,stamp),'an old path-only file cannot prove chapter order')
assert(Saved.preserve(host,book,7,{raw[4],raw[2],raw[1],raw[3]},positions,current))
assert(not Saved.current(host,book,snapshot,stamp) and select(2,Saved.snapshot(host,book,7,'1',stamp))==digest)
local ordered,order_snapshot=Saved.order(host,book,7,stamp)
assert(#ordered==4 and ordered[1].chapterUid=='4' and ordered[2].chapterUid=='1'
    and ordered[2].chapterIdx==1 and ordered[3].chapterUid=='2' and ordered[3].chapterIdx==nil)
assert(order_snapshot.kind=='retained_order' and Saved.current(host,book,order_snapshot,stamp))
assert(not Saved.preserve(host,book,7,raw,positions,function() return false end)
    and Saved.current(host,book,order_snapshot,stamp))
book.bookVersion=7
assert(not Saved.snapshot(host,book,7,'1',stamp) and not Saved.order(host,book,7,stamp))
book.bookVersion=8
local another=string.rep('b',20)
account=another
local other_path=assert(Saved.path(host,book,7))
files[other_path],stamps[other_path]=files[path],stamps[path]
assert(not Saved.snapshot(host,book,7,'1',stamp) and not Saved.order(host,book,7,stamp))
account=string.rep('a',20)
files[path].order[2].chapterIdx=12
assert(not Saved.order(host,book,7,stamp) and Saved.snapshot(host,book,7,'1',stamp))
files[path].chapters[2].files[1]='Text/edited.xhtml'
assert(not Saved.snapshot(host,book,7,'1',stamp))
assert(Saved.preserve(host,book,7,raw,positions,current))
assert(Saved.snapshot(host,book,7,'1',stamp) and Saved.order(host,book,7,stamp))
writable=false
assert(not Saved.preserve(host,book,7,raw,positions,current))
writable=true

local order_only=assert(Saved.path(host,book,6))
assert(Saved.preserve(host,book,6,positions,positions,current))
assert(not files[order_only].chapters and Saved.order(host,book,6,stamp))
assert(Saved.preserve(host,book,6,raw,positions,current))
assert(Saved.snapshot(host,book,6,'1',stamp) and Saved.order(host,book,6,stamp))
assert(Saved.preserve(host,book,6,raw,{positions[2],positions[1],positions[3],positions[4]},current))
assert(files[order_only].order_conflict and not Saved.order(host,book,6,stamp) and Saved.snapshot(host,book,6,'1',stamp))
assert(Saved.preserve(host,book,6,raw,positions,current) and not Saved.order(host,book,6,stamp))

local different_members=assert(Saved.path(host,book,5))
assert(Saved.preserve(host,book,5,raw,nil,current))
assert(Saved.preserve(host,book,5,nil,{{chapterUid='1'}},current))
assert(files[different_members].conflict and files[different_members].order_conflict)

raw[2].href='Different/verified.xhtml'
assert(Saved.preserve(host,book,7,raw,positions,current))
assert(files[path].conflict and not Saved.snapshot(host,book,7,'1',stamp))
assert(Saved.preserve(host,book,7,raw,positions,current)
    and not Saved.snapshot(host,book,7,'1',stamp) and Saved.order(host,book,7,stamp))

local Catalog=require('weread.lib.cached_catalog_snapshot')
local Checkpoint={}
package.loaded['weread.ui.checkpoint_reading']=Checkpoint
Checkpoint.order_catalog=function() return nil,nil,true end
assert(not Catalog.navigation(host,book,stamp,7),'a mismatched active task must take precedence')
Checkpoint.order_catalog=function() end
local catalog,source=Catalog.navigation(host,book,stamp,7)
assert(catalog[1].chapterUid=='4' and Catalog.current(host,book,source,stamp))
print('PASS: retained paths and order bind the account, edition and verified catalog')
