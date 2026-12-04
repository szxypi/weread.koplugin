-- Delete download material while retaining reading journals and native notes.
local Operation = require('weread.lib.book_operation')
local Content = require('weread.lib.content')
local M = { MAX_ENTRIES=16384, MAX_DEPTH=24, MAX_METADATA=2*1024*1024 }
local function fs() return require('libs/libkoreader-lfs') end
local function fail(reason) error('book_cleanup/'..reason,0) end
local function same(a,b)
    return a and b and a.mode==b.mode and a.dev==b.dev and a.ino==b.ino
end
local function unchanged(a,b)
    return same(a,b) and (a.mode=='directory' or a.size==b.size and a.modification==b.modification)
end
local function each_child(path,visit,checkpoint)
    local next_name,directory=fs().dir(path)
    local ok,reason=pcall(function()
        for name in next_name,directory do
            if name~='.' and name~='..' then
                if checkpoint then checkpoint() end
                visit(name)
            end
        end
    end)
    if not ok then
        if directory then directory:close() end
        error(reason,0)
    end
end
local function codec()
    local ok,json=pcall(require,'json');return ok and json or require('rapidjson')
end
function M.retained(name, directory)
    if directory then return name:match('%.sdr$') or name:match('^%.mp%-quarantine%-') end
    if name==Operation.NAME or name=='.mp-cleanup' then return true end
    -- A book title can contain ".lua" or ".json". Its final document
    -- extension still identifies a downloaded book rather than a record.
    if name:match('%.epub$') or name:match('%.html$') or name:match('%.xhtml$') then return false end
    if name:match('%.lua') or name:match('%.json') and name~='catalog.json' and name~='articles.json' then return true end
    return false
end
local function read_metadata(root,id,checkpoint)
    local path=root..'/metadata.json';local info=fs().symlinkattributes(path)
    if not info or info.mode~='file' or info.size>M.MAX_METADATA then fail('unavailable') end
    local file=io.open(path,'rb');if not file then fail('unavailable') end
    local raw=file:read(M.MAX_METADATA+1);file:close()
    if not raw or #raw>M.MAX_METADATA or not unchanged(info,fs().symlinkattributes(path)) then fail('changed') end
    local ok,data=pcall(codec().decode,raw)
    if not ok or type(data)~='table' or tostring(data.book_id or data.bookId or '')~=tostring(id)
        or data.book_id and data.bookId and tostring(data.book_id)~=tostring(data.bookId) then fail('ownership') end
    local function inside(target)
        return type(target)=='string' and target:sub(1,#root+1)==root..'/' and Operation.path(target)
    end
    for _i,name in ipairs({'cached_file','cached_full_book'}) do
        local target=data[name]
        if target~=nil and not inside(target) then fail('ownership') end
    end
    if data.cached_chapters~=nil and type(data.cached_chapters)~='table'
        or data.annotation_documents~=nil and type(data.annotation_documents)~='table' then fail('ownership') end
    for _uid,target in pairs(data.cached_chapters or {}) do
        if checkpoint then checkpoint() end
        if not inside(target) then fail('ownership') end
    end
    for target in pairs(data.annotation_documents or {}) do
        if checkpoint then checkpoint() end
        if not inside(target) then fail('ownership') end
    end
    return raw,info,data
end
local function select_copy(plan,book)
    local path,uid=plan.selected_path,plan.chapter_uid
    if type(path)~='string' or path=='' then fail('ownership') end
    local Claims=require('weread.lib.chapter_cache_claim')
    if uid then
        if require('weread.lib.read_access').cached_chapter(book.cached_chapters,uid)~=path then fail('changed') end
        if Claims.shared(book,path) then return end
    elseif path~=book.cached_full_book and path~=book.cached_file then fail('changed') end
    local info=fs().symlinkattributes(path)
    if not info then return end
    if info.mode~='file' or not path:match('%.epub$') then fail('ownership') end
    local parent=path:match('^(.*)/[^/]+$')
    while parent~='' and parent~=plan.root do
        local attrs=fs().symlinkattributes(parent)
        if not attrs or attrs.mode~='directory' or M.retained(parent:match('[^/]+$'),true) then fail('ownership') end
        plan.directories[parent]=attrs
        parent=parent:match('^(.*)/[^/]+$') or ''
    end
    if parent~=plan.root then fail('ownership') end
    if uid then
        local proof=Claims.inspect(book,path,nil,true)
        if proof.kind~='single' or proof.uid~=uid then return end
    elseif not Claims.combined(book,path) then return end
    if not unchanged(info,fs().symlinkattributes(path)) then fail('changed') end
    plan.entries[1]={path=path,info=info}
    plan.files,plan.bytes=1,info.size
end
function M.scan(root,id,selected_path,chapter_uid,checkpoint)
    if not Operation.path(root) then fail('ownership') end
    root=root:gsub('/+$','')
    local basename=tostring(id):gsub('[^%w%._-]','_')
    if basename=='' or basename=='.' or basename=='..' or root:match('/([^/]+)$')~=basename then fail('ownership') end
    local owner=fs().symlinkattributes(root)
    if not owner or owner.mode~='directory' then fail('unavailable') end
    local metadata,meta_info,book=read_metadata(root,id,checkpoint)
    local plan={root=root,id=tostring(id),owner=owner,metadata=metadata,meta_info=meta_info,
        entries={},retained=0,files=0,bytes=0,directories={[root]=owner},selected_path=selected_path,chapter_uid=chapter_uid}
    if selected_path~=nil or chapter_uid~=nil then
        select_copy(plan,book)
        if not same(owner,fs().symlinkattributes(root)) then fail('changed') end
        return plan
    end
    -- Staged EPUB chapters belong to download recovery. Their saved catalog
    -- may be the only copy available when the database has no chapter list.
    local resume_paths={}
    for _,path in ipairs({Content.full_download_workspace_dir(root,false),Content.full_download_workspace_dir(root,true),
        Content.full_download_workspace_parent(root)}) do
        if fs().symlinkattributes(path,'mode')=='directory' then
            resume_paths[path]=true
            plan.resume_downloads=true
        end
    end
    if plan.resume_downloads then resume_paths[root..'/catalog.json']=true end
    local count=0
    local function walk(path,depth)
        if depth>M.MAX_DEPTH then fail('capacity') end
        local names={}
        each_child(path,function(name)
            count=count+1;if count>M.MAX_ENTRIES or name:find('[%z%c]') then fail('capacity') end
            names[#names+1]=name
        end,checkpoint)
        table.sort(names)
        for _i,name in ipairs(names) do
            if checkpoint then checkpoint() end
            local child=path..'/'..name;local info=fs().symlinkattributes(child)
            if not info or info.mode~='file' and info.mode~='directory' then fail('ownership') end
            if name:match('^%.mp%-pending%-') or name:match('^%.mp%-download%-') then fail('busy') end
            if resume_paths[child] or M.retained(name,info.mode=='directory') then plan.retained=plan.retained+1
            elseif info.mode=='directory' then
                plan.directories[child]=info
                local preserved=plan.retained;walk(child,depth+1)
                -- A retained descendant keeps its parent directory too.
                -- Keep MP item gates in stable parent directories, including
                -- when a gate is first created between preview and confirmation.
                if preserved==plan.retained and child~=root..'/mp-articles' and path~=root..'/mp-articles' then
                    plan.entries[#plan.entries+1]={path=child,info=info}
                end
            else
                plan.files=plan.files+1;plan.bytes=plan.bytes+(info.size or 0)
                plan.entries[#plan.entries+1]={path=child,info=info}
            end
        end
    end
    walk(root,0)
    if not same(owner,fs().symlinkattributes(root)) then fail('changed') end
    return plan
end
function M.acquire(root,id,selected_path,chapter_uid,checkpoint)
    if not Operation.path(root) then return nil,'ownership' end
    root=root:gsub('/+$','')
    local lease,reason=Operation.open(root,true)
    if not lease then return nil,reason end
    if selected_path~=nil or chapter_uid~=nil then
        local ok,plan=pcall(M.scan,root,id,selected_path,chapter_uid,checkpoint)
        if not ok then lease:release();return nil,'changed' end
        return lease,plan
    end
    local locks={lease}
    local ok=pcall(function()
        local parent=root..'/mp-articles';local info=fs().symlinkattributes(parent)
        if info then
            if info.mode~='directory' then fail('ownership')
            else
                M.scan(root,id,nil,nil,checkpoint)
                each_child(parent,function(key)
                    if #key~=64 or not key:match('^[a-f0-9]+$') then fail('ownership') end
                    local lock=require('weread.lib.mp_cache_cleanup').open_lock(root,key,true)
                    if not lock then fail('busy') end
                    locks[#locks+1]=lock
                end,checkpoint)
            end
        end
    end)
    local group={locks=locks,root=root}
    function group:release() for _i=#self.locks,1,-1 do self.locks[_i]:release() end;self.locks={} end
    function group:owns()
        for _i,lock in ipairs(self.locks) do if not lock:owns() then return false end end
        return #self.locks>0
    end
    if not ok then group:release();return nil,'busy' end
    -- Item gates may have been newly created. Take the authoritative snapshot
    -- only after all writers have been excluded.
    local plan
    ok,plan=pcall(M.scan,root,id,nil,nil,checkpoint)
    if not ok then group:release();return nil,'changed' end
    return group,plan
end
-- Bind the preview to the same file and directory attributes used by step().
-- The interface only needs the digest and counts until the user confirms.
function M.fingerprint(plan,checkpoint)
    local fields={}
    local function add(value)
        local kind=type(value)
        local encoded=kind=='number' and string.format('%.17g',value) or tostring(value)
        fields[#fields+1]=kind..#encoded..':'..encoded
    end
    local function attributes(info)
        add(info.mode);add(info.dev);add(info.ino)
        if info.mode~='directory' then add(info.size);add(info.modification) end
    end
    add(plan.root);add(plan.id);add(plan.metadata);add(plan.selected_path);add(plan.chapter_uid)
    add(plan.resume_downloads==true)
    attributes(plan.owner)
    local paths={}
    for path in pairs(plan.directories) do
        if checkpoint then checkpoint() end
        paths[#paths+1]=path
    end
    table.sort(paths)
    add(#paths)
    for _,path in ipairs(paths) do
        if checkpoint then checkpoint() end
        add(path);attributes(plan.directories[path])
    end
    add(#plan.entries)
    for _,entry in ipairs(plan.entries) do
        if checkpoint then checkpoint() end
        add(entry.path);attributes(entry.info)
    end
    return require('weread.lib.crypto').sha256_hex(table.concat(fields))
end

function M.same_plan(left,right)
    return left and right and M.fingerprint(left)==M.fingerprint(right) or false
end
function M.step(job,limit)
    local plan,lease=job.plan,job.lease
    if not lease:owns() or not same(plan.owner,fs().symlinkattributes(plan.root)) then return false,'changed' end
    local ok,metadata=pcall(read_metadata,plan.root,plan.id)
    if not ok or metadata~=plan.metadata then return false,'changed' end
    local stop=math.min(#plan.entries,(job.index or 1)+(limit or 32)-1)
    while (job.index or 1)<=stop do
        local index=job.index or 1;local entry=plan.entries[index]
        local parent=entry.path:match('^(.*)/[^/]+$')
        while parent and #parent>=#plan.root do
            if not same(plan.directories[parent],fs().symlinkattributes(parent)) then return false,'changed' end
            parent=parent:match('^(.*)/[^/]+$')
        end
        if not unchanged(entry.info,fs().symlinkattributes(entry.path)) then return false,'changed' end
        local removed
        if entry.info.mode=='directory' then removed=fs().rmdir(entry.path) else removed=os.remove(entry.path) end
        if not removed then return false,'remove_failed' end
        if entry.info.mode=='file' then job.files=(job.files or 0)+1;job.bytes=(job.bytes or 0)+(entry.info.size or 0) end
        job.index=index+1
    end
    return true,(job.index or 1)>#plan.entries and 'done' or 'continue'
end
return M
