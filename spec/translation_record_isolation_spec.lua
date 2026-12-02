package.path='./?.lua;'..package.path
local Isolation=require('weread.lib.translation_record_isolation')
local paths={}
local hashes={['/source.epub']='one',['/copy.epub']='two'}
local stats={}
local settings={getSidecarDir=function(_self,path,mode)
    return paths[path..':'..mode] or path..':'..mode
end}
local util={partialMD5=function(path) return hashes[path] end}
local lfs={attributes=function(path) return stats[path] end}
local checks=0
local function expect(value,message) checks=checks+1;assert(value,message) end
local function check() return Isolation.check('/source.epub','/copy.epub',settings,util,lfs) end
expect(check(),'independent records rejected')
hashes['/copy.epub']='one';expect(not check(),'equal sampled content hash accepted');hashes['/copy.epub']='two'
hashes['/copy.epub']=nil;expect(not check(),'unreadable copy hash accepted');hashes['/copy.epub']='two'
paths['/copy.epub:hash']='/source.epub:doc';expect(not check(),'cross-location record path accepted');paths={}
stats['/source.epub:dir']={dev=1,ino=9};stats['/copy.epub:doc']={dev=1,ino=9}
expect(not check(),'aliased sidecar directories accepted');stats={}
expect(not Isolation.check('/source.epub','/source.epub',settings,util,lfs),'same file path accepted')
local bad={getSidecarDir=function() error('unavailable') end}
expect(not Isolation.check('/source.epub','/copy.epub',bad,util,lfs),'sidecar lookup failure accepted')
local remembered=string.rep('a',32)
settings.getSidecarStorage=function() return '/hash' end
hashes['/source.epub']=nil
local function check_saved()
    return Isolation.check('/source.epub','/copy.epub',settings,util,lfs,remembered)
end
expect(not check() and check_saved(),'missing source was not bound to the saved hash')
local saved_sidecar='/hash/aa/'..remembered..'.sdr'
stats[saved_sidecar]={dev=1,ino=42};stats['/copy.epub:dir']={dev=1,ino=42}
expect(not check_saved(),'missing source’s historical hash sidecar could alias the copy')
stats={}
hashes['/copy.epub']=remembered
expect(not check_saved(),'missing source’s sampled hash could alias the copy')
print('translation_record_isolation_spec: '..checks..' checks')
