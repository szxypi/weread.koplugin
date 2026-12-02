-- KOReader may locate EPUB sidecars by path or sampled file hash. Refuse to
-- open a translated copy if any possible record location aliases its source.
local M={}

function M.epub_directory(path)
    if type(path)=='string' and #path<=4096 and path:sub(1,1)=='/' and path:lower():match('%.epub$')
        and not path:find('[%z%c]') and not path:find('/%.%.?/') then return path:match('^(.+)/[^/]+$') end
end

function M.check(source,target,settings,util,lfs,source_hash)
    local ok,result,first_hash=pcall(function()
        if type(source)~='string' or type(target)~='string' or source==target
            or source:find('[%z%c]') or target:find('[%z%c]') then return false end
        settings=settings or require('docsettings')
        util=util or require('util')
        lfs=lfs or require('libs/libkoreader-lfs')
        local first,second=util.partialMD5(source),util.partialMD5(target)
        if source_hash and (type(source_hash)~='string' or #source_hash~=32 or not source_hash:match('^[a-f0-9]+$')) then return false end
        if (type(first)~='string' or first=='') and not source_hash or type(second)~='string' or second==''
            or first==second or source_hash==second then return false end
        local originals,copies={},{}
        for _,mode in ipairs({'doc','dir','hash'}) do
            local a,b=settings:getSidecarDir(source,mode),settings:getSidecarDir(target,mode)
            if type(a)~='string' or a=='' or type(b)~='string' or b=='' then return false end
            originals[#originals+1]=a;copies[#copies+1]=b
        end
        if source_hash and source_hash~=first then
            local storage=settings.getSidecarStorage('hash')
            if type(storage)~='string' or storage=='' then return false end
            originals[#originals+1]=storage..'/'..source_hash:sub(1,2)..'/'..source_hash..'.sdr'
        end
        for _,a in ipairs(originals) do
            local info_a=lfs.attributes(a)
            for _,b in ipairs(copies) do
                if a==b then return false end
                local info_b=lfs.attributes(b)
                if info_a and info_b and info_a.dev~=nil and info_a.ino~=nil
                    and info_a.dev==info_b.dev and info_a.ino==info_b.ino then return false end
            end
        end
        return true,first
    end)
    return ok and result==true,first_hash
end
return M
