-- Run with an isolated KO_HOME from the KOReader runtime. All files are synthetic.
require('setupkoenv')
local home, source = assert(os.getenv('KO_HOME')), assert(arg[1])
package.path = source..'/?.lua;'..package.path
G_defaults = require('luadefaults'):open()
G_reader_settings = require('luasettings'):open(home..'/settings.reader.lua')
require('document/canvascontext'):init(require('device'))
local lfs = require('libs/libkoreader-lfs')
local clock = require('socket').gettime
local library = require('weread.lib.device_library_catalog')
local root, other = home..'/books', home..'/outside'
local function dir(path) assert(lfs.mkdir(path)) end
local function file(path)
    local handle = assert(io.open(path,'wb'))
    assert(handle:write('synthetic unresolved file'))
    assert(handle:close())
end
dir(root)
dir(other)
local copies = root..'/copies'
dir(copies)
dir(root..'/backup.SDR')
dir(root..'/.trash')
file(copies..'/同名.epub')
file(root..'/同名.epub')
file(root..'/ＡＢＣ Ｃｈ２ 中文.EPUB')
file(root..'/.trash/不可见.epub')
file(root..'/backup.SDR/不可见.epub')
file(other..'/不可见.epub')
assert(lfs.link(root,copies..'/loop',true))
assert(lfs.link(other,root..'/external',true))
assert(lfs.link(other..'/不可见.epub',root..'/alias.epub',true))
for i=2000,1,-1 do file(root..'/title'..i..'.epub') end
local handles = io.open
rawset(io,'open',function() error('catalog parsed an EPUB, sidecar or image') end)
local paired=assert(library.scan(root,root,{query='同名'}))
assert(#paired.rows==2 and not paired.partial and paired.rows[1].path~=paired.rows[2].path)
assert(library.current(root,paired.rows[1]) and library.current(root,paired.rows[2]))
local hidden=assert(library.scan(root,root,{query='不可见'}))
assert(#hidden.rows==0 and not hidden.partial)
local folded=assert(library.scan(root,root,{query='abc ch2 中文'}))
assert(#folded.rows==1 and folded.rows[1].name=='ＡＢＣ Ｃｈ２ 中文.EPUB' and library.current(root,folded.rows[1]))
assert(not library.current(other,folded.rows[1]))
local times={}
for n=1,7 do
    collectgarbage()
    local start=clock()
    local batch=assert(library.scan(root,root,{query='title'}))
    times[n]=1000*(clock()-start)
    assert(#batch.rows==128 and batch.rows[1].name=='title1.epub' and batch.rows[128].name=='title128.epub')
    assert(batch.next_after and not batch.partial)
end
local count, after=0,nil
repeat
    local page=assert(library.scan(root,root,{query='title',after=after}))
    for _,row in ipairs(page.rows) do
        count=count+1
        assert(row.name=='title'..count..'.epub')
    end
    after=page.next_after
until not after
assert(count==2000)
rawset(io,'open',handles)
local saved=folded.rows[1]
assert(os.rename(saved.path,saved.path..'.old'))
file(saved.path)
assert(not library.current(root,saved))
table.sort(times)
print(('PASS: 2,000 matching EPUBs paged exactly once; first 128 from recursive search in %.1f ms median (7 runs); no file-body reads'):format(times[4]))
