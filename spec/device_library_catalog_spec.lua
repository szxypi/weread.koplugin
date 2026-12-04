-- Exercise incomplete scans and directory replacement without depending on host permissions.
local paths, children, errors, opened = {}, {}, {}, {}
local fs = {}
function fs.symlinkattributes(path) return paths[path] end
local closed = 0
local changed
function fs.dir(folder)
    if errors[folder] == 'open' then error('permission denied') end
    opened[folder] = (opened[folder] or 0) + 1
    local names, i = children[folder], 0
    local handle = {close=function() closed=closed+1 end}
    return function()
        i=i+1
        if errors[folder] == i then error('directory read error') end
        if not names[i] and changed then changed(folder) end
        return names[i]
    end,handle
end
package.loaded['libs/libkoreader-lfs']=fs
package.loaded['ffi/util']={realpath=function(path)
    local row=paths[path]
    return row and (row.target or path)
end}
package.loaded['ui/widget/filechooser']={show_dir=function(_,name) return name~='System Volume Information' end}
package.loaded['ui/uimanager']={}
package.loaded['weread.lib.plugin_util']={tr=function(s) return s end}
local Catalog = require('weread.lib.device_library_catalog')

local ino=0
local function add(path,mode,mtime,target)
    ino=ino+1
    paths[path]={mode=mode,dev=1,ino=ino,size=1,modification=mtime or ino,change=0,target=target}
    local parent,name=path:match('^(.*)/([^/]+)$')
    if parent and children[parent] then children[parent][#children[parent]+1]=name end
    if mode == 'directory' then children[path]={} end
end
local function rows(q)
    return assert(Catalog.scan('/ebooks','/ebooks',q)).rows
end
add('/ebooks','directory')
add('/ebooks/seven','directory')
add('/ebooks/seven/一.EPUB','file')
add('/ebooks/写作1.EPUB','file',4)
add('/ebooks/写作10.epub','file',100)
add('/ebooks/写作2.epub','file',70)
add('/ebooks/.hidden.epub','file')
add('/ebooks/note.SDR','directory')
add('/ebooks/note.SDR/错.epub','file')
add('/ebooks/外部','link',2,'/outside')
add('/ebooks/loop','link',3,'/ebooks')
add('/ebooks/Book.epub','link',2,'/outside/Book.epub')
add('/ebooks/System Volume Information','directory')
add('/ebooks/other.PDF','file')
local list=rows()
assert(#list==4 and list[1].name=='seven' and list[2].name=='写作1.EPUB' and
    list[3].name=='写作2.epub' and list[4].name=='写作10.epub')
assert(rows({sort='modified'})[2].name=='写作10.epub')
assert(not opened['/ebooks/seven'])
local results=rows({query='一'})
assert(#results==1 and results[1].path=='/ebooks/seven/一.EPUB')
assert(not opened['/ebooks/note.SDR'] and not opened['/ebooks/System Volume Information'] and not opened['/ebooks/loop'])
assert(Catalog.current('/ebooks',results[1]) and Catalog.current('/ebooks',list[1]))
paths[results[1].path].ino=123456
assert(not Catalog.current('/ebooks',results[1]))
assert(not Catalog.current('/ebook',list[2]))
assert(not Catalog.scan('/ebooks','/ebooks/note.SDR'))
assert(not Catalog.scan('/ebooks','/ebooks/seven/../other'))
assert(not Catalog.scan('/ebooks','/ebooks',{after={}}))
assert(not Catalog.scan('/ebooks','/ebooks',{query='\0'}))
assert(not Catalog.scan('/ebooks','/ebooks',{sort='unknown'}))
local empty,why=Catalog.scan('/','/',{query='entire disk'})
assert(not empty and why=='choose_folder')
errors['/ebooks/seven']='open'
local inaccessible=assert(Catalog.scan('/ebooks','/ebooks',{query='一'}))
assert(#inaccessible.rows==0 and inaccessible.partial)
errors['/ebooks']='open'
empty,why=Catalog.scan('/ebooks','/ebooks')
assert(not empty and why=='unavailable')
errors['/ebooks']=2
assert(Catalog.scan('/ebooks','/ebooks').partial and closed==1)
errors,changed={},function(dir)
    if dir=='/ebooks' then paths[dir].ino=800000 end
end
assert(not Catalog.scan('/ebooks','/ebooks'))
changed=nil

add('/many','directory')
for i=470,1,-1 do add('/many/卷'..i..'.epub','file',1000+i) end
local after,count=nil,0
repeat
    local page=assert(Catalog.scan('/many','/many',{after=after}))
    assert(not page.partial and #page.rows<=128)
    for _,row in ipairs(page.rows) do
        count=count+1
        assert(row.name=='卷'..count..'.epub' and type(row.stamp)=='string' and not row.key)
    end
    after=page.next_after
until not after
assert(count==470)
local first=assert(Catalog.scan('/many','/many',{sort='modified'}))
assert(first.rows[1].name=='卷470.epub' and first.next_after.name=='卷343.epub')
local second=assert(Catalog.scan('/many','/many',{sort='modified',after=first.next_after}))
assert(second.rows[1].name=='卷342.epub')

add('/huge','directory')
for i=1,25000 do add('/huge/book'..i..'.epub','file') end
local huge=assert(Catalog.scan('/huge','/huge'))
assert(huge.partial and #huge.rows==128 and huge.next_after)
assert(huge.rows[128].name=='book128.epub')
local misses=assert(Catalog.scan('/huge','/huge',{query='not in scope'}))
assert(misses.partial and #misses.rows==0 and not misses.next_after)

add('/nested','directory')
local folder='/nested'
for _=1,36 do
    folder=folder..'/x'
    add(folder,'directory')
end
add(folder..'/file.epub','file')
local depth=assert(Catalog.scan('/nested','/nested',{query='file'}))
assert(depth.partial and #depth.rows==0)
assert(#Catalog.scan('/nested',folder,{query='file'}).rows==1)
print('PASS: bounded local EPUB batches, stable ordering, folder scopes and partial scan reporting')
