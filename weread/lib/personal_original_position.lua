-- Read the old KOReader position without moving or rewriting its sidecar.
local Data=require('weread.lib.mp_record_data')
local M={}

local function read(path,info,fs)
    local file=info.size>0 and info.size<=Data.MAX_BYTES and io.open(path,'rb')
    if not file then return end
    local raw=file:read(Data.MAX_BYTES+1)
    file:close()
    local now=fs.symlinkattributes(path)
    if not raw or #raw~=info.size or not now or now.mode~='file' or now.dev~=info.dev or now.ino~=info.ino
        or now.size~=info.size or now.modification~=info.modification or now.change~=info.change then return end
    local ok,record=pcall(Data.read,raw)
    return ok and record or nil
end

function M.capture(old,path,id,account)
    local fs=require('libs/libkoreader-lfs')
    -- If something else occupies the old path, its sidecar may no longer
    -- belong to the moved file, even when the paths have the same book name.
    local _,_,reason=fs.symlinkattributes(old)
    if reason~=2 then return end
    local md5=require('util').partialMD5(path)
    if not md5 then return end
    local Doc=require('docsettings')
    local candidates={}
    local function add(file)
        local info=fs.symlinkattributes(file)
        if info and info.mode=='file' then candidates[#candidates+1]={file=file,info=info,index=#candidates+1} end
    end
    local name=Doc.getSidecarFilename(old)
    for _,location in ipairs({'doc','dir'}) do
        local file=Doc:getSidecarDir(old,location)..'/'..name
        add(file);add(file..'.old')
    end
    table.sort(candidates,function(a,b)
        if a.info.modification==b.info.modification then return a.index<b.index end
        return a.info.modification>b.info.modification
    end)
    for _,candidate in ipairs(candidates) do
        local record=read(candidate.file,candidate.info,fs)
        if record then
            local hint=record.weread_local_original
            if record.doc_path~=old or type(hint)~='table' or hint.account~=account or hint.book_id~=id
                or (hint.content_md5 or record.partial_md5_checksum)~=md5 then return end
            local xpointer,page=record.last_xpointer,record.last_page
            if type(xpointer)=='string' and #xpointer>0 and #xpointer<=65536 and not xpointer:find('[%z%c]') then
                return {key='last_xpointer',value=xpointer,md5=md5}
            elseif type(page)=='number' and page%1==0 and page>=1 and page<2^31 then
                return {key='last_page',value=page,md5=md5}
            end
            return
        end
    end
end

function M.restore(prefs,path,position)
    if not prefs:readSetting('last_xpointer') and not prefs:readSetting('last_page')
        and require('util').partialMD5(path)==position.md5 then
        prefs:saveSetting(position.key,position.value)
    end
end

return M
