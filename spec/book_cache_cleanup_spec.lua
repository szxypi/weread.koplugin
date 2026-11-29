-- Adversarial cache snapshots and retained opaque reading records.
package.path='./?.lua;'..package.path
local files,serial,tokens={},0,{}
local function put(path,data,mode)
    serial=serial+1;files[path]={mode=mode or 'file',data=data,size=data and #data or 0,dev=1,ino=serial,modification=serial}
end
local function info(path,key)
    local value=files[path];if not value then return nil end
    if key then return value[key] end
    local result={};for k,v in pairs(value) do if k~='data' then result[k]=v end end;return result
end
local function names(parent)
    local result={};for path in pairs(files) do
        if path:sub(1,#parent+1)==parent..'/' then
            local name=path:sub(#parent+2);if not name:find('/',1,true) then result[#result+1]=name end
        end
    end
    table.sort(result);return result
end
local held,remove_failed,open_directories={},false,0
package.preload['libs/libkoreader-lfs']=function() return {symlinkattributes=info,dir=function(path)
    local rows=names(path);local i=0
    open_directories=open_directories+1
    local handle={close=function() open_directories=open_directories-1 end}
    return function()
        i=i+1
        if not rows[i] then handle:close() end
        return rows[i]
    end,handle
end,rmdir=function(path) if #names(path)>0 then return nil end;files[path]=nil;return true end} end
package.preload['weread.lib.book_operation']=function() return {NAME='.weread-book-operation',
    path=function(path) return type(path)=='string' and path:sub(1,1)=='/' and not path:find('..',1,true) and path..'/.weread-book-operation' or nil end,
    open=function(root)
        if held[root] then return nil,'busy' end
        held[root]=true
        return {owns=function() return held[root] end,release=function() held[root]=false end}
    end} end
package.preload['weread.lib.mp_cache_cleanup']=function() return {open_lock=function(root,key)
    local path=root..'/mp-articles/'..key..'/.mp-cleanup'
    if held[path] then return nil,'busy' end
    put(path,'');held[path]=true
    return {owns=function() return held[path] end,release=function() held[path]=false end}
end} end
local open,remove=io.open,os.remove
rawset(io,'open',function(path)
    local entry=files[path];if not entry or entry.mode~='file' then return nil end
    return {read=function(_self,n) return type(n)=='number' and entry.data:sub(1,n) or entry.data end,close=function() end}
end)
rawset(os,'remove',function(path)
    if remove_failed then return nil end
    files[path]=nil;return true
end)
package.preload.json=function() return {decode=function(raw) return assert(tokens[raw]) end} end
package.preload['weread.lib.chapter_cache_claim']=function() return {
    combined=function(_book,path) return files[path] and files[path].data=='full' end,
    shared=function(book,path) return book.cached_full_book==path or (book.cached_chapters or {})['3']==path end,
    inspect=function(_book,path)
        if files[path] and files[path].data=='chapter' then return {kind='single',uid='2'} end
        return {kind='unknown'}
    end,
} end
local Model=require('weread.lib.book_cache_cleanup')
local root='/cache/900001'
local checks=0
local function expect(value,message) checks=checks+1;assert(value,message) end
local function fixture()
    files={};held={};remove_failed=false;open_directories=0
    put(root,nil,'directory')
    put(root..'/metadata.json','valid')
    tokens.valid={book_id='900001',cached_full_book=root..'/full.epub',cached_chapters={['2']=root..'/chapter.epub'}}
    put(root..'/reading_state.json','opaque dispatch journal and pending positions')
    put(root..'/reading_state.json.tmp','opaque concurrent checkpoint')
    put(root..'/full.sdr',nil,'directory');put(root..'/full.sdr/metadata.epub.lua','opaque native notes')
    put(root..'/full.epub','full');put(root..'/chapter.epub','chapter')
    put(root..'/catalog.json','catalog');put(root..'/articles.json','articles')
    put(root..'/resources',nil,'directory');put(root..'/resources/image.png','image')
    return Model.scan(root,'900001')
end
local function begin(plan)
    local lease,fresh=Model.acquire(root,'900001',plan.selected_path,plan.chapter_uid);assert(lease)
    expect(Model.same_plan(plan,fresh),'unchanged preview rejected')
    return {plan=fresh,lease=lease,files=0,bytes=0}
end
expect(not Model.retained('Synthetic.lua.epub',false) and not Model.retained('Synthetic.json.html',false),'book title mistaken for reading records')
local plan=fixture();expect(plan.files==5 and plan.bytes==31,'download accounting included reading records')
local job=begin(plan);local ok,reason=Model.step(job,2)
expect(ok and reason=='continue' and job.files==2,'cleanup did not yield after the bounded step')
while ok and reason~='done' do ok,reason=Model.step(job,2) end;job.lease:release()
expect(ok and reason=='done' and job.files==5 and not files[root..'/full.epub'],'download deletion incomplete')
expect(files[root..'/reading_state.json'].data=='opaque dispatch journal and pending positions'
    and files[root..'/reading_state.json.tmp'] and files[root..'/full.sdr/metadata.epub.lua'],'reading journal or native notes erased')
expect(Model.scan(root,'900001').files==0,'record-only book counted as downloaded content')
fixture()
local full_resume=root..'/.weread-download-resume-full'
local selected_resume=root..'/.weread-download-resume-selected'
local scoped_parent=root..'/.weread-download-resume'
local scoped_resume=scoped_parent..'/'..string.rep('a',64)
put(scoped_parent,nil,'directory')
for _,workspace in ipairs({full_resume,selected_resume,scoped_resume}) do
    put(workspace,nil,'directory')
    put(workspace..'/text',nil,'directory')
    put(workspace..'/text/chapter.xhtml','saved chapter')
    put(workspace..'/catalog.json','saved catalog')
end
plan=Model.scan(root,'900001')
expect(plan.files==4 and plan.resume_downloads,'cleanup preview included a paused EPUB download or its catalog')
job=begin(plan);ok,reason=Model.step(job);job.lease:release()
expect(ok and reason=='done' and not files[root..'/full.epub'] and files[root..'/catalog.json']
    and files[full_resume..'/text/chapter.xhtml'] and files[selected_resume..'/text/chapter.xhtml']
    and files[scoped_resume..'/text/chapter.xhtml'] and files[scoped_resume..'/catalog.json'],
    'cache cleanup removed paused chapters or their catalog')
for _,change in ipairs({'id','conflict','paths','chapter_type','annotation_type','outside_annotation','root_name','link','pending','download','capacity'}) do
    fixture();local scanroot=root
    if change=='id' then tokens.valid.book_id='900002'
    elseif change=='conflict' then tokens.valid.bookId='900002'
    elseif change=='paths' then tokens.valid.cached_full_book='/elsewhere/book.epub'
    elseif change=='chapter_type' then tokens.valid.cached_chapters='bad'
    elseif change=='annotation_type' then tokens.valid.annotation_documents=42
    elseif change=='outside_annotation' then tokens.valid.annotation_documents={['/elsewhere/book.epub']={}}
    elseif change=='root_name' then scanroot='/cache'
    elseif change=='link' then put(root..'/resources/linked','outside','link')
    elseif change=='pending' then put(root..'/.mp-pending-test',nil,'directory')
    elseif change=='download' then put(root..'/.mp-download-test','live ownership record')
    else Model.MAX_ENTRIES=1 end
    expect(not pcall(Model.scan,scanroot,'900001'),'unsafe cache accepted: '..change)
    Model.MAX_ENTRIES=16384
end
for _,change in ipairs({'root','directory','content','metadata','new_file'}) do
    plan=fixture()
    if change=='root' then put(root,nil,'directory')
    elseif change=='directory' then put(root..'/resources',nil,'directory')
    elseif change=='content' then put(root..'/full.epub','new full')
    elseif change=='metadata' then put(root..'/metadata.json','other');tokens.other=tokens.valid
    else put(root..'/new.epub','new') end
    local lease,fresh=Model.acquire(root,'900001');assert(lease)
    expect(not Model.same_plan(plan,fresh),'stale preview authorized deletion: '..change);lease:release()
end
plan=fixture();job=begin(plan);put(root..'/reading_state.json','new journal while cleanup is pending')
ok,reason=Model.step(job);job.lease:release()
expect(ok and reason=='done' and files[root..'/reading_state.json'].data=='new journal while cleanup is pending','concurrent journal update was lost')
plan=fixture();job=begin(plan);job.lease:release()
expect(not Model.step(job) and files[root..'/full.epub'],'released lease allowed deletion')
plan=fixture();job=begin(plan);put(root..'/resources',nil,'directory')
expect(not Model.step(job) and files[root..'/resources/image.png'],'replaced parent directory allowed deletion');job.lease:release()
plan=fixture();job=begin(plan);put(root..'/metadata.json','other');tokens.other=tokens.valid
expect(not Model.step(job) and files[root..'/full.epub'],'changed metadata allowed deletion');job.lease:release()
plan=fixture();job=begin(plan);remove_failed=true
expect(not Model.step(job) and job.files==0 and files[root..'/full.epub'],'storage failure was reported as success');job.lease:release()
plan=fixture();job=begin(plan);ok=Model.step(job,1);remove_failed=true
expect(ok and not Model.step(job) and job.files==1 and files[root..'/reading_state.json'],'partial failure lost records or accounting');job.lease:release()
fixture();held[root]=true
expect(not Model.acquire(root,'900001') and files[root..'/full.epub'],'concurrent book writer ignored')
fixture();local key=string.rep('a',64);local parent=root..'/mp-articles/'..key
put(root..'/mp-articles',nil,'directory');put(parent,nil,'directory');put(parent..'/article.html','article')
plan=Model.scan(root,'900001');local lease,fresh=Model.acquire(root,'900001')
expect(lease and Model.same_plan(plan,fresh),'new MP item gate invalidated an unchanged preview');lease:release()
held[parent..'/.mp-cleanup']=true
expect(not Model.acquire(root,'900001') and not held[root],'busy MP article did not release book gate')
held[parent..'/.mp-cleanup']=false
local second_parent=root..'/mp-articles/'..string.rep('b',64)
put(second_parent,nil,'directory');put(second_parent..'/article.html','second article')
local running=coroutine.create(function()
    return Model.acquire(root,'900001',nil,nil,function()
        if held[parent..'/.mp-cleanup'] and not coroutine.yield() then error('cancelled') end
    end)
end)
expect(coroutine.resume(running) and coroutine.status(running)=='suspended' and held[root] and open_directories==1,
    'article gate preparation could not pause inside the open directory')
local resumed,cancelled=coroutine.resume(running,false)
expect(resumed and not cancelled and not held[root] and not held[parent..'/.mp-cleanup'] and open_directories==0,
    'aborting preparation leaked a book gate, article gate or directory')
expect(files[parent..'/article.html'] and files[second_parent..'/article.html'],'aborting preparation removed an article')
fixture();put(root..'/.mp-quarantine-test',nil,'directory');put(root..'/.mp-quarantine-test/unknown','protected')
plan=Model.scan(root,'900001');job=begin(plan);ok=Model.step(job);job.lease:release()
expect(ok and files[root..'/.mp-quarantine-test/unknown'],'quarantined recovery data erased')

fixture()
local full=root..'/full.epub'
plan=Model.scan(root,'900001',full)
expect(plan.files==1 and plan.bytes==4 and plan.entries[1].path==full,'preview included other files')
expect(not Model.same_plan(plan,Model.scan(root,'900001')),'selective preview matched full cache cleanup')
job=begin(plan)
expect(not Model.acquire(root,'900001',full),'selective cleanup did not hold the book lease')
ok,reason=Model.step(job);job.lease:release()
expect(ok and reason=='done' and not files[full] and files[root..'/chapter.epub'] and files[root..'/catalog.json']
    and files[root..'/resources/image.png'] and files[root..'/full.sdr/metadata.epub.lua']
    and files[root..'/reading_state.json'].data=='opaque dispatch journal and pending positions',
    'selective cleanup failed to retain other downloads or reading records')
fixture();tokens.valid.cached_full_book=nil;tokens.valid.cached_file=full
expect(Model.scan(root,'900001',full).files==1,'verified legacy full copy was not selectable')
tokens.valid.cached_file=root..'/chapter.epub'
expect(Model.scan(root,'900001',tokens.valid.cached_file).files==0,'single legacy chapter was selectable as a full copy')
expect(not pcall(Model.scan,root,'900001',full),'stale metadata path was selectable')
for _,directory in ipairs({'resources','full.sdr'}) do
    fixture();local path=root..'/'..directory..'/full.epub'
    if directory=='resources' then put(root..'/resources',nil,'link') end
    put(path,'full');tokens.valid.cached_full_book=path
    expect(not pcall(Model.scan,root,'900001',path),'linked or retained parent was selectable')
end
fixture();plan=Model.scan(root,'900001',full);put(full,'full')
lease,fresh=Model.acquire(root,'900001',full)
expect(lease and not Model.same_plan(plan,fresh),'replacement copy matched the original preview');lease:release()
fixture();job=begin(Model.scan(root,'900001',full));put(full,'full')
expect(not Model.step(job) and files[full],'replacement copy was removed after confirmation');job.lease:release()

local chapter=root..'/chapter.epub'
fixture();plan=Model.scan(root,'900001',chapter,'2')
expect(plan.files==1 and plan.bytes==7 and plan.entries[1].path==chapter,'chapter preview included other downloads')
expect(not pcall(Model.scan,root,'900001',nil,'2') and not Model.acquire(root,'900001',nil,'2') and not held[root],
    'missing selected path fell back to clearing the whole book or leaked the lease')
job=begin(plan);ok,reason=Model.step(job);job.lease:release()
expect(ok and reason=='done' and not files[chapter] and files[full] and files[root..'/catalog.json']
    and files[root..'/reading_state.json'],'chapter cleanup failed to retain the full copy or records')
fixture();tokens.valid.cached_chapters['3']=chapter
expect(Model.scan(root,'900001',chapter,'2').files==0,'chapter shared by two mappings was selectable')
fixture();tokens.valid.cached_chapters['2']=full
expect(Model.scan(root,'900001',full,'2').files==0,'whole-book file was selectable by chapter')
fixture();tokens.valid.cached_chapters={['3']=chapter}
expect(not pcall(Model.scan,root,'900001',chapter,'2'),'reassigned chapter was selectable from a stale menu')
tokens.valid.cached_chapters={['2']=chapter};put(chapter,'unverified epub')
expect(Model.scan(root,'900001',chapter,'2').files==0,'unverified source was selectable by chapter')
rawset(io,'open',open);rawset(os,'remove',remove)
print(('book_cache_cleanup_spec: %d checks'):format(checks))
