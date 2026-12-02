-- Stream catalogs and scan plans in bounded batches. Archive discovery can
-- refer back to the previous plan for titles, paths and checkpoint metadata.
local MAX_ROWS=require('weread.lib.chapter_catalog').MAX_CHAPTERS
local Access=require('weread.lib.read_access')
local Identity=require('weread.lib.book_file_identity')
local Search=require('weread.lib.cached_book_search')
local MAX_LINE=128*1024
local MAX_BATCH_LINE=16*1024
local MAX_BATCH_ROWS=32
local ROWS_PER_STEP=64
local M={MAX_BATCH_LINE=MAX_BATCH_LINE,MAX_BATCH_ROWS=MAX_BATCH_ROWS}

local function queue_key(uid,version)
    return version and uid..':'..version or uid
end

function M.write(codec,result,send,previous_queue)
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
    local batch={}
    local function emit(tag,batch_tag,first,last)
        if first==last then return record(tag,batch[first]) end
        local rows=batch
        if first~=1 or last~=#batch then
            rows={}
            for index=first,last do rows[#rows+1]=batch[index] end
        end
        local line=batch_tag..codec:json_encode(rows)..'\n'
        if #line<=MAX_BATCH_LINE then return append(line) end
        -- Very long titles or paths still use the original single-row limit.
        local middle=math.floor((first+last)/2)
        return emit(tag,batch_tag,first,middle) and emit(tag,batch_tag,middle+1,last)
    end
    local function flush(tag,batch_tag)
        if #batch==0 then return true end
        local sent=emit(tag,batch_tag,1,#batch)
        batch={}
        return sent
    end
    local function add(tag,batch_tag,value)
        batch[#batch+1]=value
        return #batch<MAX_BATCH_ROWS or flush(tag,batch_tag)
    end
    local chapters,entries=result.chapters,result.queue
    local shared_paths=not previous_queue and result.shared_paths
    if not record('h',{chapters=chapters and #chapters,entries=entries and #entries,
        full=result.full,alternate_full=result.alternate_full,
        shared_paths=shared_paths and true or nil,
        full_stamp=result.full_stamp,alternate_stamp=result.alternate_stamp,missing=result.missing,total=result.total,
        missing_catalog=result.missing_catalog~=result.missing and result.missing_catalog or nil,
        catalog_from_download=result.catalog_from_download,discovered=result.discovered,
        discovery_incomplete=result.discovery_incomplete}) then return false end
    local index_by_uid={}
    for index,chapter in ipairs(chapters or {}) do
        if not add('c','C',chapter) then return false end
        if entries then index_by_uid[chapter.chapterUid]=index end
    end
    if not flush('c','C') then return false end
    local previous_by_uid={}
    for index,entry in ipairs(previous_queue or {}) do
        previous_by_uid[queue_key(entry.uid,entry.previous_version)]=index
    end
    for _,entry in ipairs(entries or {}) do
        -- A known catalog has already sent the chapter UID and title.
        local earlier=entry.previous_version
        local index=not earlier and index_by_uid[entry.uid] or nil
        local row={index=index,uid=not index and entry.uid or nil,title=not index and entry.title or nil}
        if previous_queue then
            row.prior,row.archive=previous_by_uid[queue_key(entry.uid,earlier)],entry.archive
            row.skip_full,row.skip_alternate=entry.skip_full,entry.skip_alternate
            if row.prior and previous_queue[row.prior].title==row.title then row.title=nil end
        else
            if not shared_paths or entry.paths~=shared_paths then row.paths=entry.paths end
            row.checkpoint,row.previous_version=entry.checkpoint,earlier
        end
        if not add('q','Q',row) then return false end
    end
    return flush('q','Q') and append('end\n') and send(table.concat(parts))
end

local function count(value)
    return type(value)=='number' and value>=0 and value<=MAX_ROWS and value%1==0
end

local function stamp(value)
    return type(value)=='string' and #value<=128 and value:match('^%-?%d+:%-?%d+:%-?%d+:%-?%d+:%-?%d+$')~=nil
end

function M.reader(codec,previous_queue,validate_chapter)
    local tail,result,complete,failed='',nil,false,false
    local chapters,entries,full_paths,shared_paths,catalog_uids
    local previous_editions={}
    local function accept_row(tag,value)
        if not result or type(value)~='table' then return false end
        if tag=='c' and chapters and #result.chapters<chapters then
            if validate_chapter then
                if not validate_chapter(value) then return false end
            elseif type(value.chapterUid)~='string' or type(value.title)~='string' then return false end
            result.chapters[#result.chapters+1]=value
        elseif tag=='q' and entries and #result.queue<entries and (not chapters or #result.chapters==chapters) then
            local uid,title=value.uid,value.title
            local outside_catalog
            if chapters then
                if value.index~=nil then
                    local chapter=result.chapters[value.index]
                    if not chapter or uid~=nil and uid~=chapter.chapterUid then return false end
                    uid,title=chapter.chapterUid,chapter.title
                else
                    if type(uid)~='string' or not Access.book_id(uid) then return false end
                    if not catalog_uids then
                        catalog_uids={}
                        for _,chapter in ipairs(result.chapters) do catalog_uids[chapter.chapterUid]=true end
                    end
                    if catalog_uids[uid] and value.previous_version==nil then
                        return false
                    end
                    outside_catalog=true
                end
            end
            if type(uid)~='string' then return false end
            local paths,checkpoint,earlier=value.paths,value.checkpoint,value.previous_version
            if previous_queue then
                local previous=previous_queue[value.prior]
                if earlier~=nil or value.prior~=nil and (not previous or previous.uid~=uid)
                    or value.archive~=nil and (type(value.archive)~='table' or value.archive.uid~=uid)
                    or value.archive and value.archive.copy~=nil
                        and (value.archive.copy~=2 or not result.alternate_full)
                    or not previous and not value.archive then return false end
                local move_alternate=value.archive and value.archive.copy==2
                if value.skip_full~=nil and (value.skip_full~=true or not result.full_stamp or value.archive and not move_alternate)
                    or value.skip_alternate~=nil and (value.skip_alternate~=true or not result.alternate_stamp or move_alternate) then
                    return false
                end
                title=title or previous and previous.title
                paths=previous and previous.paths or full_paths
                checkpoint=previous and previous.checkpoint
                earlier=previous and previous.previous_version
                outside_catalog=previous and previous.outside_catalog or not previous or nil
                if move_alternate or value.skip_full or value.skip_alternate then
                    -- Keep mapped copies. Prefer an indexed alternate and skip
                    -- copies whose complete index did not contain the chapter.
                    local reordered={}
                    for _,path in ipairs(paths) do
                        if path==result.full and move_alternate then reordered[#reordered+1]=result.alternate_full end
                        local excluded=value.skip_full and path==result.full
                            or (move_alternate or value.skip_alternate) and path==result.alternate_full
                        if not excluded then reordered[#reordered+1]=path end
                    end
                    if #reordered==0 and not checkpoint then return false end
                    paths=reordered
                end
            else
                if value.archive~=nil or value.skip_full~=nil or value.skip_alternate~=nil
                    or checkpoint~=nil and not Search.valid_checkpoint(checkpoint) then return false end
                if shared_paths and paths==nil then
                    paths=full_paths
                else
                    if type(paths)~='table' or #paths>Search.MAX_PATHS or #paths<1 and not checkpoint then return false end
                    local paths_seen=0
                    for index,path in pairs(paths) do
                        if not count(index) or index<1 or index>#paths or not Search.valid_path(path) then return false end
                        paths_seen=paths_seen+1
                    end
                    if paths_seen~=#paths then return false end
                end
            end
            if type(title)~='string' then return false end
            if checkpoint and checkpoint.previous_version~=earlier then return false end
            if earlier~=nil then
                if type(earlier)~='number' or Identity.version(earlier)==0 then return false end
                local key=queue_key(uid,earlier)
                if previous_editions[key] or value.index~=nil or value.archive~=nil
                    or value.skip_full~=nil or value.skip_alternate~=nil then return false end
                for _,path in ipairs(paths) do
                    if path==result.full or path==result.alternate_full then return false end
                end
                previous_editions[key]=true
                outside_catalog=true
            else
                if result.titles[uid]~=nil then return false end
                result.titles[uid]=title
            end
            result.queue[#result.queue+1]={uid=uid,title=title,paths=paths,checkpoint=checkpoint,archive=value.archive,
                outside_catalog=outside_catalog,previous_version=earlier}
        else return false end
        return true
    end
    local function read(line)
        if complete then return nil end
        if line=='end' then
            complete=result~=nil and (not chapters or #result.chapters==chapters)
                and (not entries or #result.queue==entries)
            return complete and 1 or nil
        end
        local tag=line:sub(1,1)
        local batch=tag=='C' or tag=='Q'
        if batch and #line>=MAX_BATCH_LINE then return nil end
        local value=codec:json_decode(line:sub(2))
        if type(value)~='table' then return nil end
        if batch then
            local rows=#value
            if rows<1 or rows>MAX_BATCH_ROWS then return nil end
            for index in pairs(value) do
                if not count(index) or index<1 or index>rows then return nil end
            end
            local row_tag=tag=='C' and 'c' or 'q'
            for index=1,rows do
                if not accept_row(row_tag,value[index]) then return nil end
            end
            return rows
        end
        if result or tag~='h' then return accept_row(tag,value) and 1 or nil end
        chapters,entries=value.chapters,value.entries
        if chapters~=nil and not count(chapters) or entries~=nil and not count(entries) then return nil end
        if value.catalog_from_download~=nil
            and (value.catalog_from_download~=true or not chapters or chapters==0) then return nil end
        if previous_queue and (chapters~=nil or not entries or not Search.valid_path(value.full)
            or type(value.discovered)~='boolean' or type(value.discovery_incomplete)~='boolean') then return nil end
        if value.alternate_full~=nil and (not Search.valid_path(value.full)
            or not Search.valid_path(value.alternate_full) or value.alternate_full==value.full) then return nil end
        if value.full_stamp~=nil and (not previous_queue or not stamp(value.full_stamp))
            or value.alternate_stamp~=nil and (not previous_queue or not value.alternate_full or not stamp(value.alternate_stamp)) then return nil end
        shared_paths=value.shared_paths
        if shared_paths~=nil and (shared_paths~=true or previous_queue or not entries or not Search.valid_path(value.full)) then
            return nil
        end
        if previous_queue or shared_paths then full_paths={value.full,value.alternate_full} end
        if entries and (not count(value.missing) or not count(value.total) or value.missing+entries~=value.total
            or value.full~=nil and not Search.valid_path(value.full)) then return nil end
        if value.missing_catalog~=nil and (not entries or not count(value.missing_catalog)
            or value.missing_catalog>value.missing) then return nil end
        result={chapters=chapters and {},queue=entries and {},titles=entries and {},
            full=value.full,alternate_full=value.alternate_full,
            full_stamp=value.full_stamp,alternate_stamp=value.alternate_stamp,
            missing=value.missing,missing_catalog=value.missing_catalog or value.missing,
            total=value.total,catalog_from_download=value.catalog_from_download,
            discovered=value.discovered,discovery_incomplete=value.discovery_incomplete}
        return 1
    end
    local function reject()
        failed=true
        return false
    end
    local function receive(bytes)
        if failed then return false end
        local data=tail..bytes
        local offset=1
        local function resume()
            local processed=0
            while processed<ROWS_PER_STEP do
                local newline=data:find('\n',offset,true)
                if not newline then
                    tail=data:sub(offset)
                    if #tail>=MAX_LINE or complete and tail~='' then return reject() end
                    return true
                end
                if newline-offset>=MAX_LINE then return reject() end
                local rows=read(data:sub(offset,newline-1))
                if not rows then return reject() end
                processed=processed+rows
                offset=newline+1
            end
            return resume
        end
        return resume()
    end
    return receive,function(ok) return ok and complete and not failed and tail=='' and result or nil end
end

return M
