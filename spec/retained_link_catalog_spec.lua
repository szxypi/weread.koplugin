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
local path=assert(Saved.path(host,book,7))
assert(Saved.preserve(host,book,7,raw,current))
local rows,digest,snapshot=Saved.snapshot(host,book,7,'1',stamp)
assert(#rows==4 and rows[1].files[1]=='Text/body.xhtml' and rows[2].files[1]=='Text/very old.xhtml'
    and #rows[3].files==0 and rows[4].files[1]==rows[2].files[1] and not rows[1].title and not rows[3].chapterIdx)
assert(digest and Saved.current(host,book,snapshot,stamp))
assert(not Saved.snapshot(host,book,7,'3',stamp))
assert(Saved.preserve(host,book,7,{raw[4],raw[2],raw[1],raw[3]},current))
assert(not Saved.current(host,book,snapshot,stamp) and select(2,Saved.snapshot(host,book,7,'1',stamp))==digest)
book.bookVersion=7
assert(not Saved.snapshot(host,book,7,'1',stamp))
book.bookVersion=8
local another=string.rep('b',20)
account=another
local other_path=assert(Saved.path(host,book,7))
files[other_path],stamps[other_path]=files[path],stamps[path]
assert(not Saved.snapshot(host,book,7,'1',stamp))
account=string.rep('a',20)
files[path].chapters[2].files[1]='Text/edited.xhtml'
assert(not Saved.snapshot(host,book,7,'1',stamp))
assert(Saved.preserve(host,book,7,raw,current))
assert(Saved.snapshot(host,book,7,'1',stamp))
writable=false
assert(not Saved.preserve(host,book,7,raw,current))
writable=true
raw[2].href='Different/verified.xhtml'
assert(Saved.preserve(host,book,7,raw,current))
assert(files[path].conflict and not Saved.snapshot(host,book,7,'1',stamp))
assert(Saved.preserve(host,book,7,raw,current) and not Saved.snapshot(host,book,7,'1',stamp))
assert(Saved.preserve(host,book,6,{{chapterUid='1',chapterIdx=1}},current) and not files[Saved.path(host,book,6)])
print('PASS: retained original paths bind version, account and compatible catalog evidence')
