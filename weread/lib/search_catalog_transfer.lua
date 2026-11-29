-- Stream the catalog and local scan plan in bounded records so a valid large
-- catalog does not have to fit into one encoded worker message.
local MAX_ROWS=require('weread.lib.chapter_catalog').MAX_CHAPTERS
local MAX_LINE=128*1024
local M={}

function M.write(codec,result,send)
    local parts,size={},0
    local function append(line)
        if #line>MAX_LINE then return false end
        if size+#line>65536 and size>0 then
            if not send(table.concat(parts)) then return false end
            parts,size={},0
        end
        parts[#parts+1]=line;size=size+#line
        return true
    end
    local function record(tag,value) return append(tag..codec:json_encode(value)..'\n') end
    local chapters,entries=result.chapters,result.queue
    if not record('h',{chapters=chapters and #chapters,entries=entries and #entries,
        full=result.full,missing=result.missing,total=result.total,
        catalog_from_download=result.catalog_from_download}) then return false end
    local index_by_uid={}
    for index,chapter in ipairs(chapters or {}) do
        if not record('c',chapter) then return false end
        if entries then index_by_uid[chapter.chapterUid]=index end
    end
    for _,entry in ipairs(entries or {}) do
        -- A known catalog has already sent the titles.
        if not record('q',{uid=entry.uid,index=index_by_uid[entry.uid],
            title=not chapters and entry.title or nil,paths=entry.paths,checkpoint=entry.checkpoint}) then return false end
    end
    return append('end\n') and send(table.concat(parts))
end

local function count(value)
    return type(value)=='number' and value>=0 and value<=MAX_ROWS and value%1==0
end

function M.reader(codec)
    local tail,result,complete='',nil,false
    local chapters,entries
    local function read(line)
        if complete then return false end
        if line=='end' then
            complete=result~=nil and (not chapters or #result.chapters==chapters)
                and (not entries or #result.queue==entries)
            return complete
        end
        local tag=line:sub(1,1)
        local value=codec:json_decode(line:sub(2))
        if type(value)~='table' then return false end
        if not result and tag=='h' then
            chapters,entries=value.chapters,value.entries
            if chapters~=nil and not count(chapters) or entries~=nil and not count(entries) then return false end
            if value.catalog_from_download~=nil
                and (value.catalog_from_download~=true or not chapters or chapters==0) then return false end
            if entries and (not count(value.missing) or not count(value.total) or value.missing+entries~=value.total
                or value.full~=nil and type(value.full)~='string') then return false end
            result={chapters=chapters and {},queue=entries and {},titles=entries and {},full=value.full,
                missing=value.missing,total=value.total,catalog_from_download=value.catalog_from_download}
        elseif result and tag=='c' and chapters and #result.chapters<chapters then
            if type(value.chapterUid)~='string' or type(value.title)~='string' then return false end
            result.chapters[#result.chapters+1]=value
        elseif result and tag=='q' and entries and #result.queue<entries then
            if type(value.uid)~='string' or type(value.paths)~='table' or #value.paths>3
                or #value.paths<1 and not value.checkpoint or value.checkpoint~=nil
                    and not require('weread.lib.cached_book_search').valid_checkpoint(value.checkpoint) then return false end
            local chapter=chapters and result.chapters[value.index]
            local title=chapter and chapter.chapterUid==value.uid and chapter.title or not chapters and value.title
            if type(title)~='string' then return false end
            result.queue[#result.queue+1]={uid=value.uid,title=title,paths=value.paths,checkpoint=value.checkpoint}
            result.titles[value.uid]=title
        else return false end
        return true
    end
    local function receive(bytes)
        local data=tail..bytes
        local offset=1
        local function resume()
            for _=1,64 do
                local newline=data:find('\n',offset,true)
                if not newline then
                    tail=data:sub(offset)
                    return #tail<MAX_LINE and (not complete or tail=='')
                end
                if newline-offset>=MAX_LINE or not read(data:sub(offset,newline-1)) then return false end
                offset=newline+1
            end
            return resume
        end
        return resume()
    end
    return receive,function(ok) return ok and complete and tail=='' and result or nil end
end

return M
