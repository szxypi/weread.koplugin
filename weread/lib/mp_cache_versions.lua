-- Immutable article refreshes. A bounded selector changes only after publication.
-- Old HTML paths and their KOReader sidecars remain available for explicit opening.
local Identity=require('weread.lib.mp_cache_identity')
local Output=require('weread.lib.notes_export_file')
local Epub=require('weread.lib.mp_epub_records')
local M={MAX_VERSIONS=128,MAX_ENTRIES=1024}
local MAGIC='weread-mp-current-v1\n'
local function lfs() return require('libs/libkoreader-lfs') end
local function same(a,b)
    return not a and not b or a and b and a.mode==b.mode and a.dev==b.dev and a.ino==b.ino
        and a.size==b.size and a.modification==b.modification
end
local function directory(root,key)
    local base=Identity.path(root,key)
    if not base then return nil end
    local parent=base:match('^(.*)/[^/]+$')
    if lfs().symlinkattributes(root..'/mp-articles','mode')~='directory'
        or lfs().symlinkattributes(parent,'mode')~='directory' then return nil end
    return parent
end
local function name_ok(name)
    local nonce,ext
    if type(name)=='string' then nonce,ext=name:match('^article%-([a-f0-9]+)%.([a-z]+)$') end
    return nonce and #nonce==16 and (ext=='html' or ext=='epub')
end
M.name_ok=name_ok
local function selector(parent)
    local path=parent..'/current';local info=lfs().symlinkattributes(path)
    if not info then return {path=path} end
    if info.mode~='file' or info.size>128 then return nil end
    local file=io.open(path,'rb');if not file then return nil end
    local raw=file:read(129);file:close()
    local name=raw and raw:sub(1,#MAGIC)==MAGIC and raw:sub(#MAGIC+1):match('^([^\n]+)\n$')
    if not name_ok(name) then return nil end
    return {path=path,info=info,raw=raw,name=name}
end
local function verified_info(path,key)
    local epub=path:match('%.epub$')~=nil
    local info=lfs().symlinkattributes(path)
    if not info or info.mode~='file' or info.size<1 or info.size>(epub and Epub.MAX_ARCHIVE or 4*1024*1024) then return end
    local file=io.open(path,'rb');if not file then return end
    local head=file:read(4096) or '';file:close()
    if epub then
        if Epub.header(head,key,path:match('article%-([a-f0-9]+)%.epub$')) then return info end
    elseif head:find(Identity.marker(key),1,true) then return info end
end
function M.valid(path,key)
    return verified_info(path,key)~=nil
end
local function managed_name(parent,path)
    if not parent or type(path)~='string' or path:sub(1,#parent+1)~=parent..'/' then return end
    local name=path:sub(#parent+2)
    if name=='article.html' or name_ok(name) then return name end
end
function M.contains(root,key,path)
    return managed_name(directory(root,key),path) and M.valid(path,key) or false
end
function M.resolve(root,key)
    local parent=directory(root,key)
    if not parent then return nil,'none' end
    local state=selector(parent)
    if not state then return nil,'invalid' end
    if not state.name then return nil,'none' end
    local path=parent..'/'..state.name
    local info=verified_info(path,key)
    if not info then return nil,'invalid' end
    return path,'current',info
end
function M.capture(root,key)
    local parent=directory(root,key);if not parent then return nil end
    local state=selector(parent);if not state then return nil end
    local path=parent..'/'..(state.name or 'article.html')
    local info=lfs().symlinkattributes(path)
    if info and info.mode~='file' or state.name and not M.valid(path,key) then return nil end
    return {root=root,key=key,parent=parent,parent_info=lfs().symlinkattributes(parent),selector=state,path=path,info=info}
end
function M.matches(snapshot)
    local parent=directory(snapshot.root,snapshot.key)
    local info=parent and lfs().symlinkattributes(parent)
    if not info or info.dev~=snapshot.parent_info.dev or info.ino~=snapshot.parent_info.ino then return false end
    local state=selector(parent)
    return state and state.raw==snapshot.selector.raw and same(state.info,snapshot.selector.info)
        and same(lfs().symlinkattributes(snapshot.path),snapshot.info)
end
function M.points_to(root,key,name)
    local parent=directory(root,key);local state=parent and selector(parent)
    return state and state.name==name
end
function M.publish(snapshot,name)
    if not name_ok(name) or not M.valid(snapshot.parent..'/'..name,snapshot.key) or not M.matches(snapshot) then return false end
    local raw=MAGIC..name..'\n';local output
    local ok,result=pcall(function()
        output=Output.create(snapshot.parent,'current','json')
        if not output or not output:write(raw) or not output:sync() or not output:accept(#raw) or not M.matches(snapshot) then return false end
        if not os.rename(output.path,snapshot.selector.path) then return false end
        local state=selector(snapshot.parent)
        return state and state.raw==raw and M.valid(snapshot.parent..'/'..name,snapshot.key)
    end)
    if output then output:abort() end
    return ok and result==true
end
function M.list(root,key)
    local snapshot=M.capture(root,key);if not snapshot then return nil end
    local entries,count={},0
    for name in lfs().dir(snapshot.parent) do
        count=count+1;if count>M.MAX_ENTRIES then return nil end
        if name=='article.html' or name_ok(name) then
            local path=snapshot.parent..'/'..name
            if M.valid(path,key) then
                if #entries>=M.MAX_VERSIONS then return nil end
                entries[#entries+1]={path=path,info=lfs().symlinkattributes(path),current=path==snapshot.path}
            end
        end
    end
    table.sort(entries,function(a,b)
        if a.current~=b.current then return a.current end
        if a.info.modification~=b.info.modification then return a.info.modification>b.info.modification end
        return a.path<b.path
    end)
    return entries
end

-- Independent reads prove the exact managed file and its own metadata ID.
-- They never authorize replacing the current selector or copying records.
local function readable(path,key,name,info,allow_unstamped)
    local epub=name:match('%.epub$')~=nil
    if not info or info.mode~='file' or info.size<1 or info.size>(epub and Epub.MAX_ARCHIVE or 4*1024*1024) then return false end
    local file=require('weread.lib.personal_upload_file').open{path=path,identity=info}
    if not file then return false end
    local ok,verified=pcall(function()
        local head=file:read(4096) or ''
        local revision=name:match('^article%-([a-f0-9]+)%.')
        if epub then
            local bytes=math.min(info.size,65557)
            if not Epub.header(head,key,revision) or not file:seek('set',info.size-bytes) then return false end
            local tail=file:read(math.min(bytes,65536)) or ''
            if bytes>65536 then tail=tail..(file:read(bytes-65536) or '') end
            return #tail==bytes and Epub.valid_trailer(tail,info.size)
        end
        if not head:find(Identity.marker(key),1,true) then return false end
        local stamp=head:match('<meta name="weread%-mp%-cache%-revision" content="([a-f0-9]+)"/>')
        if stamp and (#stamp~=16 or revision and stamp~=revision) or not stamp and not allow_unstamped then return false end
        if not file:seek('set',math.max(0,info.size-128)) then return false end
        local tail=file:read(128) or ''
        return tail:match('</body>%s*</html>%s*$')~=nil
    end)
    file:close()
    return ok and verified and (not epub or allow_unstamped or require('weread.lib.source_archive').epub_container_readable(path)==true)
end

function M.current_readable(root,key,path)
    local name=managed_name(directory(root,key),path)
    if not name then return true end -- Legacy caches retain their existing route.
    local fs=lfs()
    local info=fs.symlinkattributes(path)
    if not readable(path,key,name,info,true) then return false end
    local now=fs.symlinkattributes(path)
    return now and same(info,now) and info.change==now.change
end

function M.may_have_versions(root,key)
    return directory(root,key)~=nil
end

local function same_directory(a,b)
    return a and b and a.mode=='directory' and b.mode=='directory' and a.dev==b.dev and a.ino==b.ino
end

function M.matches_independent(snapshot)
    local fs=lfs()
    local actual=fs.symlinkattributes(snapshot.path)
    return actual and same_directory(snapshot.root_info,fs.symlinkattributes(snapshot.root))
        and same_directory(snapshot.container_info,fs.symlinkattributes(snapshot.root..'/mp-articles'))
        and same_directory(snapshot.parent_info,fs.symlinkattributes(snapshot.parent))
        and same(snapshot.info,actual) and snapshot.info.change==actual.change and (not actual.nlink or actual.nlink==1)
end

function M.capture_independent(root,key,path)
    if type(root)~='string' or root:sub(1,1)~='/' or root:find('[%z%c]') then return end
    root=root:gsub('/+$','')
    if root:find('//',1,true) or (root..'/'):find('/%.%./') or (root..'/'):find('/%./') then return end
    local parent=directory(root,key)
    local name=managed_name(parent,path)
    if not name then return end
    local fs=lfs()
    local root_info=fs.symlinkattributes(root)
    if not root_info or root_info.mode~='directory' then return end
    local snapshot={root=root,key=key,path=path,parent=parent,root_info=root_info,
        container_info=fs.symlinkattributes(root..'/mp-articles'),parent_info=fs.symlinkattributes(parent),
        info=fs.symlinkattributes(path),epub=name:match('%.epub$')~=nil}
    if readable(path,key,name,snapshot.info) and M.matches_independent(snapshot) then return snapshot end
end

function M.list_independent(root,key)
    local parent=directory(root,key)
    if not parent then return end
    local entries,count={},0
    for name in lfs().dir(parent) do
        count=count+1;if count>M.MAX_ENTRIES then return end
        if name=='article.html' or name_ok(name) then
            local entry=M.capture_independent(root,key,parent..'/'..name)
            if entry then
                if #entries>=M.MAX_VERSIONS then return end
                entries[#entries+1]=entry
            end
        end
    end
    table.sort(entries,function(a,b)
        if a.info.modification~=b.info.modification then return a.info.modification>b.info.modification end
        return a.path<b.path
    end)
    return entries
end
M.same=same
return M
