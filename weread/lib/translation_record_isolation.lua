-- KOReader may locate EPUB sidecars by path or sampled file hash. Refuse to
-- open a translated copy if any possible record location aliases its source.
local M={}

function M.epub_directory(path)
    if type(path)=='string' and #path<=4096 and path:sub(1,1)=='/' and path:lower():match('%.epub$')
        and not path:find('[%z%c]') and not path:find('//',1,true)
        and not path:find('/%.%.?/') then return path:match('^(.+)/[^/]+$') end
end

function M.matches_link(entry,copy,account)
    return type(entry)=='table' and entry.schema==1 and entry.account==account and entry.book_id==copy.book_id
        and entry.path==copy.source and entry.file_id==copy.source_file_id and entry.chapter_uid==copy.chapter_uid
        and entry.copy_file_id==copy.file_id
end

-- KOReader can load and clean up several generations of sidecar records on
-- open. Examine all candidates without invoking DocSettings:open or touching
-- them; then let the UI recheck their identities before opening the moved book.
local function inspect_records(path,expected,matches)
    local ok,result=pcall(function()
        local Doc=require('docsettings')
        local Data=require('weread.lib.mp_record_data')
        local fs=require('libs/libkoreader-lfs')
        local filename=Doc.getSidecarFilename(path)
        local history=Doc:getHistoryPath(path)
        local candidates={history,history..'.old',path..'.kpdfview.lua'}
        for _,mode in ipairs({'doc','dir','hash'}) do
            local parent=Doc:getSidecarDir(path,mode)
            local attrs,_,err=fs.symlinkattributes(parent)
            assert(attrs and attrs.mode=='directory' or not attrs and err==2)
            local primary=parent..'/'..filename
            candidates[#candidates+1]=primary;candidates[#candidates+1]=primary..'.old'
            if mode=='doc' then candidates[#candidates+1]=parent..'/'..path:match('[^/]+$')..'.lua' end
        end
        local function stamp(info)
            return info and ('%.0f:%.0f:%.0f:%.0f:%.0f'):format(info.dev,info.ino,info.size,info.modification,info.change)
        end
        local records={}
        for _,candidate in ipairs(candidates) do
            local info,_,err=fs.symlinkattributes(candidate)
            assert(info and info.mode=='file' and info.nlink==1 and info.size>0 and info.size<=Data.MAX_BYTES or not info and err==2)
            local identity=stamp(info) or false
            if expected then
                if identity~=expected[candidate] then return end
            elseif info and matches and not records[candidate] then
                local file=assert(io.open(candidate,'rb'))
                local raw=file:read(Data.MAX_BYTES+1)
                file:close()
                assert(raw and #raw==info.size and stamp(fs.symlinkattributes(candidate))==identity)
                assert(matches(Data.read(raw)))
            end
            records[candidate]=identity
        end
        return records
    end)
    return ok and result or nil
end

function M.destination_records(copy,account,expected)
    -- Existing paths can have KOReader records from before we wrote the
    -- translation link. A moved path also needs proof of record ownership.
    local function owned(record)
        return M.matches_link(record.weread_translation_original,copy,account)
    end
    return inspect_records(copy.path,expected,copy.relocated and owned or nil)
end

function M.original_record(copy,account)
    return {schema=1,account=account,book_id=copy.book_id,source_file_id=copy.source_file_id,
        source_archive_sha256=copy.source_archive_sha256}
end

function M.original_records(copy,account,path,expected)
    return inspect_records(path,expected,function(record)
        local recorded_path=record.doc_path
        if type(recorded_path)~='string'
            or recorded_path~=copy.source and recorded_path~=copy.source_alias and recorded_path~=path then return false end
        if record.weread_translation_original then return false end
        local mark=record.weread_translation_source
        if type(mark)=='table' and mark.schema==1 and mark.account==account and mark.book_id==copy.book_id
            and mark.source_file_id==copy.source_file_id and mark.source_archive_sha256==copy.source_archive_sha256 then return true end
        local copies=record.weread_translation_copies
        if type(copies)~='table' then return false end
        for _,entry in pairs(copies) do
            if type(entry)=='table' and entry.schema==1 and entry.account==account and entry.book_id==copy.book_id
                and entry.source_file_id==copy.source_file_id and entry.file_id==copy.file_id then return true end
        end
        return false
    end)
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
