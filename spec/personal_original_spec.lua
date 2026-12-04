package.path='./?.lua;'..package.path
local files,account,profiles,fail_save,drop_save,changed,access_touched
local fingerprints,scans={},0
local supported={epub=true,pdf=true,mobi=true,txt=true,azw3=true}
package.preload['weread.lib.personal_upload']=function() return {
    accepts_name=function(name) return type(name)=='string' and supported[name:lower():match('%.(%w+)$')]==true end,
    original_name=function(path)
        local name=type(path)=='string' and path:match('^/.*/([^/]+)$')
        return name and supported[name:lower():match('%.(%w+)$')] and name or nil
    end,
    capture_original=function(path)
        local file=files[path]
        if not file or not (changed or access_touched) then return file end
        local info={};for k,v in pairs(file.identity) do info[k]=v end
        if changed then info.modification=info.modification+1 end
        info.change=info.change+1
        return {path=path,identity=info}
    end,
    matches=function(input)
        local file=files[input.path]
        return file and file.identity.ino==input.identity.ino and file.identity.change==input.identity.change and not changed or false
    end,
    fingerprint=function(input,current)
        assert(current());scans=scans+1;return fingerprints[input.path]
    end,
} end
package.preload['weread.lib.read_access']=function() return {display_book_id=function(id) return type(id)=='string' and id:match('^CB_%w+$') and id or nil end} end
package.preload['weread.lib.content']=function() return {book_resolved_dir=function(settings,id,book) return book.cache_dir or settings.cache_dir..'/'..id end} end
local M=require('weread.lib.personal_original')
local checks=0
local function expect(value,message) checks=checks+1;assert(value,message) end
local native={provider='crengine'}
local native_azw={provider=native,mimetype='application/vnd.amazon.mobi8-ebook',weight=90}
local providers={azw={{provider={provider='custom'}},native_azw}}
local registrations=0
package.preload['document/documentregistry']=function() return {
    getProviders=function(_,path) return providers[path:match('%.(%w+)$')] end,
    addProvider=function(_,ext,mime,provider,weight)
        expect(ext=='azw3' and mime==native_azw.mimetype and provider==native and weight==native_azw.weight,
            'AZW3 alias did not reuse the native AZW provider')
        registrations=registrations+1
        providers[ext]={{provider=provider}}
    end,
} end
M.register_reader_formats()
M.register_reader_formats()
expect(registrations==1,'AZW3 alias was registered more than once')
local existing_azw3={{provider={provider='azw3'}}};providers.azw3=existing_azw3
M.register_reader_formats()
expect(registrations==1 and providers.azw3==existing_azw3,'existing AZW3 provider was replaced')

local function fixture()
    account='one';profiles={one={},two={}};files={};fail_save=false;drop_save=false;changed=false;access_touched=false
    local host={settings={cache_dir='/cache',get=function(_self,key,default) if key=='books' then return {['7']={cache_dir='/custom/book',cached_file='/other/cached.pdf'}} end;return default end},
        library_db={accountKey=function() return account end,
            putProfileState=function(_self,key,value) if fail_save then error('private') end;if not drop_save then profiles[account][key]=value end;return true end,
            getProfileState=function(_self,key) return profiles[account][key] end,
            compareProfileState=function(_self,key,expected,updated)
                if profiles[account][key]~=expected or fail_save then return false end
                profiles[account][key]=updated;return true
            end,
            deleteProfileStateIf=function(_self,key,expected)
                local value=profiles[account][key]
                if not value or value.path~=expected.path or value.identity.ino~=expected.identity.ino then return false end
                profiles[account][key]=nil;return true
            end}}
    local info={mode='file',dev=3,ino=4,size=10,modification=100,change=100}
    local input={path='/documents/a.PDF',name='a.PDF',identity=info};files[input.path]=input
    return host,input
end
expect(M.arm('/documents/original.pdf') and M.take('/documents/original.pdf'),'local-only open intent not passed to reader')
expect(not M.take('/documents/original.pdf'),'local-only open intent reused')
expect(M.arm('/documents/original.pdf') and not M.take('/documents/other.pdf'),'open intent applied to a different file')
expect(M.take('/documents/original.pdf'),'unrelated reader discarded the intended local-only handoff')
expect(M.arm('/documents/original.pdf'),'cannot prepare cancellation');M.disarm('/documents/original.pdf')
expect(not M.take('/documents/original.pdf'),'cancelled open intent was reused')
local clock=os.time;rawset(os,'time',function() return 100 end);expect(M.arm('/documents/original.pdf'),'cannot prepare timeout')
rawset(os,'time',function() return 131 end);expect(not M.take('/documents/original.pdf'),'expired open intent was reused');rawset(os,'time',clock)
local host,input=fixture()
expect(M.remember(host,'CB_a',input),'confirmed PDF not associated')
expect(M.resolve(host,'CB_a')==input.path,'same-account original did not resolve')
local sidecar={}
host.ui={doc_settings={saveSetting=function(_,name,value) sidecar[name]=value end,
    readSetting=function(_,name) return sidecar[name] end}}
local document={file=input.path}
expect(M.arm(input.path,'CB_a','one') and M.reader_path(host,document)==input.path,'linked reader did not initialize')
expect(M.reader_path(host,document)==input.path,'existing linked document lost local identity when reopened')
expect(not M.reader_path(host,{file='/documents/other.pdf'}),'copied sidecar classified an unrelated document')
account='two';expect(not M.resolve(host,'CB_a'),'different account saw original')
expect(not M.reader_path(host,document),'foreign account inherited a local-only association')
account='one';changed=true;expect(not M.resolve(host,'CB_a'),'changed file accepted');changed=false
access_touched=true;expect(M.resolve(host,'CB_a')==input.path,'KOReader last-read timestamp invalidated unchanged original');access_touched=false
files[input.path]=nil;expect(not M.resolve(host,'CB_a'),'missing file accepted');files[input.path]=input
expect(not M.remember(host,'invalid-id',input),'invalid identity accepted')
for _,path in ipairs({'/cache/a.pdf','/custom/book/a.pdf','/other/cached.pdf'}) do
    local bad={path=path,name='a.pdf',identity=input.identity};files[path]=bad
    expect(not M.remember(host,'CB_bad',bad),'WeRead cache path accepted')
end
local invalid={path='/documents/a.exe',name='a.exe',identity=input.identity};files[invalid.path]=invalid
expect(not M.remember(host,'CB_invalid',invalid),'unsupported file format accepted')
local epub={path='/documents/a.epub',name='a.epub',identity=input.identity};files[epub.path]=epub
local pdf=M.snapshot(host,'CB_a')
expect(M.remember(host,'CB_a',epub) and M.resolve(host,'CB_a')==epub.path,'EPUB did not replace the legacy PDF association')
expect(not M.resolve(host,'CB_a',pdf) and not M.forget(host,'CB_a',pdf),'stale PDF action used the replacement')
for _,format in ipairs({'mobi','txt','azw3'}) do
    local item={path='/documents/a.'..format,name='a.'..format,identity=input.identity};files[item.path]=item
    expect(M.remember(host,'CB_a',item) and M.resolve(host,'CB_a')==item.path,'supported local format did not resolve')
end
expect(M.remember(host,'CB_a',input),'PDF could not replace EPUB using the same association')
fail_save=true;expect(not M.remember(host,'CB_save',input),'failed metadata write claimed success')
fail_save=false;drop_save=true;expect(not M.remember(host,'CB_lost',input),'missing readback claimed a saved association')
local old=M.snapshot(host,'CB_a');expect(old and old.path==input.path,'association snapshot unavailable')
profiles.one['personal_original_pdf:CB_a']={path='/documents/new.pdf',identity={ino=9}}
expect(not M.forget(host,'CB_a',old) and profiles.one['personal_original_pdf:CB_a'].path=='/documents/new.pdf','stale removal deleted changed association')
local latest=M.snapshot(host,'CB_a');expect(M.forget(host,'CB_a',latest) and not M.snapshot(host,'CB_a') and files[input.path],'unlink did not keep local file')
expect(not M.reader_path(host,document),'old sidecar kept a removed association active')
profiles.one['personal_original_pdf:CB_corrupt']={path='/documents/other.pdf',identity={}}
expect(not M.resolve(host,'CB_corrupt'),'damaged association opened')

host,input=fixture()
expect(M.remember(host,'CB_same',input),'current file association could not be saved')
sidecar={}
document={file=input.path}
host.ui={document=document,doc_settings={saveSetting=function(_,name,value) sidecar[name]=value end,
    readSetting=function(_,name) return sidecar[name] end}}
expect(M.arm(input.path,'CB_same','one'),'current file could not be opened')
host._personal_original_local_only=M.reader_path(host,document)
M.record_home_recent(host,input.path)
local closed,reopened=0,0
host.closeWeReadUI=function()
    closed=closed+1
    host.discovery_epoch=(host.discovery_epoch or 0)+1
end
host.openFile=function(self,path,_,_,_,options)
    if not options.dispatch_guard(false) then return false end
    expect(not M.take(path),'the local-reader claim was available before menu closure')
    self:closeWeReadUI()
    if not options.dispatch_guard(true) then return false end
    expect(path==input.path,'wrong file opened');reopened=reopened+1
end
local function reopen(id)
    local record=assert(M.snapshot(host,id))
    return M.open(host,id,record,assert(M.open_proof(host,id,record)))
end
expect(reopen('CB_same') and closed==1 and reopened==0,'the verified active file was reopened')
expect(M.remember(host,'CB_other',input),'second association could not be saved')
reopen('CB_other')
expect(closed==2 and reopened==1 and M.take(input.path),'a different association reused the active reader')
local updated={path=input.path,name=input.name,identity={mode='file',dev=3,ino=12,size=10,modification=100,change=100}}
files[input.path]=updated
expect(M.remember(host,'CB_same',updated),'new file could not be linked at the same path')
M.record_home_recent(host,input.path)
reopen('CB_same')
expect(closed==3 and reopened==2 and M.take(input.path),'a replacement file reused an older active reader')
local open_file=host.openFile
host.openFile=function(self,path,_,_,_,options)
    return open_file(self,path,nil,nil,nil,options) or false
end
expect(reopen('CB_same')==false and not M.take(input.path),'a refusal kept its own local-reader claim')
host.openFile=function(self,path,_,_,_,options)
    open_file(self,path,nil,nil,nil,options)
    assert(M.arm(path,'CB_other','one'))
    return false
end
local refused=reopen('CB_same')
local armed,claim_id=M.take(input.path)
expect(refused==false and armed and claim_id=='CB_other','a previous refusal removed a newer local-reader claim')

host,input=fixture()
expect(M.remember(host,'CB_move',input),'source association could not be saved')
local path='/documents/renamed.pdf'
local target={path=path,name='renamed.pdf',identity={mode='file',dev=3,ino=4,size=10,modification=100,change=101}}
files[path]=target
old=M.snapshot(host,'CB_move')
expect(not M.relocation_candidate(host,'CB_move',old,path),'an existing original was treated as missing')
files[input.path]=nil
local copy={path='/documents/other.pdf',name='other.pdf',identity={mode='file',dev=3,ino=10,size=10,modification=100,change=101}}
files[copy.path]=copy
expect(not M.relocation_candidate(host,'CB_move',old,copy.path),'different file with matching size and time was accepted')
copy.identity.ino=4
copy.identity.dev=12
expect(not M.relocation_candidate(host,'CB_move',old,copy.path),'cross-device file was accepted')
copy.identity.dev=3
copy.identity.modification=105
expect(not M.relocation_candidate(host,'CB_move',old,copy.path),'edited file was accepted')
local proof=assert(M.relocation_candidate(host,'CB_move',old,path))
expect(not M.relocate(host,'CB_move',old,path,proof,'two'),'a different account could change the association')
fail_save=true
expect(not M.relocate(host,'CB_move',old,path,proof,'one') and M.snapshot(host,'CB_move')==old,
    'failed compare-and-set changed the prior association')
fail_save=false
expect(M.relocate(host,'CB_move',old,path,proof,'one') and M.resolve(host,'CB_move')==path,'verified move was not reopened')
expect(not M.relocate(host,'CB_move',old,path,proof,'one'),'retired list row overwrote the association')

host,input=fixture()
local sha256=string.rep('a',64)
expect(M.remember(host,'CB_portable',input,sha256,false),'new association did not store its digest')
old=M.snapshot(host,'CB_portable')
expect(old.content_sha256==sha256 and M.resolve(host,'CB_portable')==input.path and scans==0,
    'routine resolution read the complete file or lost its stored digest')
expect(not M.remember(host,'CB_portable',input,sha256,false),'a delayed association overwrote a newly stored entry')
path='/storage/portable.pdf'
target={path=path,name='portable.pdf',identity={mode='file',dev=17,ino=819,size=10,modification=200,change=200}}
files[path]=target;fingerprints[path]=sha256
local function locate() return M.relocation_candidate(host,'CB_portable',old,path,function() return true end) end
expect(not locate() and scans==0,'a recorded original still at its saved path was treated as missing')
files[input.path]=nil
fingerprints[path]=string.rep('b',64)
expect(not locate() and scans==1,'a different complete digest was accepted')
fingerprints[path]=sha256
proof=assert(locate())
target.identity.change=201
expect(not M.relocate(host,'CB_portable',old,path,proof,'one') and scans==2,'changed destination was accepted after verification')
proof=assert(locate())
expect(M.relocate(host,'CB_portable',old,path,proof,'one') and M.resolve(host,'CB_portable')==path and scans==3,
    'identical file on a different device did not relink or hashed again on the UI thread')
old=M.snapshot(host,'CB_portable')
files[path]={path=path,name='portable.pdf',identity={mode='file',dev=18,ino=815,size=10,modification=200,change=201}}
expect(not M.resolve(host,'CB_portable'),'remounted path retained an unverified identity')
proof=assert(locate())
expect(M.relocate(host,'CB_portable',old,path,proof,'one') and M.resolve(host,'CB_portable')==path and scans==4,
    'deliberate recovery at the same pathname after a remount did not work')
print('PASS: local original association ('..checks..' checks)')
