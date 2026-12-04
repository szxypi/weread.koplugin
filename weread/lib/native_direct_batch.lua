-- Save readable E-Ink chapters independently. A cancelled or failed batch
-- leaves completed chapters usable; a later batch verifies and skips them.
local Cache=require('weread.lib.native_direct_cache')
local Catalog=require('weread.lib.native_direct_catalog_store')
local Plan=require('weread.lib.native_direct_batch_plan')
local Path=require('weread.lib.native_direct_path')
local Protocol=require('weread.lib.native_position_protocol')
local M={}

local function fewer_missing(a,b)
    return a.missing_images<b.missing_images
end

local function valid_job(book,catalog,selected,current,progress)
    return type(book)=='table' and type(catalog)=='table' and catalog.book_id==book.book_id
        and type(selected)=='table' and type(selected.scope)=='table'
        and type(current)=='function' and current()==true and type(progress)=='function'
        and type(catalog.chapters)=='table' and #catalog.chapters>=1 and #catalog.chapters<=20000
end

local function group_copies(rows,catalog,require_matching_index)
    local by_chapter={}
    local by_uid
    for _,entry in ipairs(rows) do
        local chapter=catalog.chapters[entry.catalog_order]
        if not entry.catalog_sha256 and entry.source_catalog_sha256==catalog.reading_digest then
            if not by_uid then
                by_uid={}
                for _,row in ipairs(catalog.chapters) do by_uid[row.chapterUid]=row end
            end
            chapter=by_uid[entry.chapter_uid]
        end
        if chapter and chapter.downloadable and (not require_matching_index or entry.chapter_idx==chapter.chapterIdx)
            and Catalog.matches_chapter(entry,chapter,catalog) then
            local group=by_chapter[entry.chapter_uid] or {};by_chapter[entry.chapter_uid]=group
            group[#group+1]=entry
        end
    end
    return by_chapter
end

local function best_saved(settings,account,id,copies,current,matches)
    if not copies then return end
    if #copies>1 then table.sort(copies,fewer_missing) end
    for _,entry in ipairs(copies) do
        local saved,pinned=Cache.open(settings,account,id,entry,current,true)
        if saved and pinned and matches(pinned) then return saved,pinned end
    end
end

function M.finish_offline(settings,account,store,record,current,progress,lookup)
    local id=record.book_id
    local latest=store:read(id,current)
    if not latest or latest.revision~=record.revision then return {error='changed'} end
    if not latest.downloadable then return {error='verification'} end
    local total=select(2,latest.downloadable:gsub('1',''))
    local lease,reason=Cache.acquire(settings,account,id)
    if not lease then
        if reason=='absent' then return {error='missing',missing=total} end
        return {error=reason=='busy' and 'busy' or 'storage'}
    end
    local function working() return current() and lease:owns() end
    local function required(order)
        local offset=order-latest.first+1
        return latest.downloadable:sub(offset,offset)=='1'
    end
    local ok,result=pcall(function()
        local orders={}
        local function order_of(entry) return Plan.saved_chapter_order(latest,entry,lookup) end
        local rows=Cache.list(settings,account,id,working,nil,function(entry)
            local order=order_of(entry)
            if order and required(order) then orders[entry]=order;return true end
        end)
        if not rows then return {error='storage'} end
        local copies,available={},0
        for _,entry in ipairs(rows) do
            local order=orders[entry]
            local group=copies[order]
            if not group then
                group={}
                copies[order]=group
                available=available+1
            end
            group[#group+1]=entry
        end
        -- The inventory already checks for matching receipts and file sizes.
        -- Skip ZIP and digest reads if any required chapter lacks a candidate.
        if available<total then return {error='missing',missing=total-available} end
        local checked=0
        for order=latest.first,latest.last do
            if required(order) then
                if not best_saved(settings,account,id,copies[order],working,function(entry)
                    return order_of(entry)==order
                end) then
                    return {error='incomplete',chapter=order}
                end
                checked=checked+1
                if progress then progress(checked) end
            end
        end
        if working() and store:remove(id,latest,working) then return {ok=true} end
        return {error='changed'}
    end)
    lease:release()
    return ok and result or {error='storage'}
end

function M.run(client,settings,book,catalog,selected,current,progress,range)
    if not valid_job(book,catalog,selected,current,progress) then return {error='invalid'} end
    local total=#catalog.chapters
    if range~=nil and (type(range)~='table' or not Protocol.integer(range.first,1,total)
        or not Protocol.integer(range.last,range.first,total)) then return {error='invalid'} end
    local first,last,selection=1,total
    if range then
        first,last=range.first,range.last
        local chapters={}
        for index=first,last do
            local chapter=catalog.chapters[index]
            if chapter.downloadable then chapters[chapter.chapterUid]=true end
        end
        local uid=next(chapters)
        selection=chapters
        if uid and not next(chapters,uid) then selection=uid end
    end
    local rows=Cache.list(settings,selected.scope.vid,book.book_id,current,selection)
    if not rows then return {error='storage'} end
    local by_chapter=group_copies(rows,catalog)
    local account=selected.scope.vid
    local capacity,scan_each_time
    local ok,value=pcall(function()
        local result={ok=true,downloaded=0,saved=0,unavailable=0,missing=0}
        for index=first,last do
            local chapter=catalog.chapters[index]
            if current()~=true then return {error='session_changed'} end
            if not chapter.downloadable then result.unavailable=result.unavailable+1
            else
                local found=best_saved(settings,account,book.book_id,by_chapter[chapter.chapterUid],current,function(entry)
                    return Catalog.matches_chapter(entry,chapter,catalog)
                end)
                if found then result.saved=result.saved+1
                else
                    if not capacity and not scan_each_time then
                        local reason
                        capacity,reason=Cache.begin_capacity(settings,account,book.book_id,current)
                        -- A new book gets its directory on its first save.
                        if reason=='unsupported' then scan_each_time=true
                        elseif not capacity and reason~='absent' then
                            result.ok=false;result.error='storage';return result
                        end
                    end
                    local room=Cache.remaining(settings,account,book.book_id,current,capacity)
                    if not room or room<1 then result.ok=false;result.error='storage';return result end
                    local expected={book_id=book.book_id,chapter_uid=chapter.chapterUid,book_version=catalog.version,
                        reading_catalog_sha256=catalog.reading_digest,access_fingerprint=selected.fingerprint}
                    local made,why=require('weread.lib.native_direct_reader').build(client,settings,book,chapter,expected,
                        {is_current=current,allow_missing_images=true,capacity=capacity})
                    if not made then result.ok=false;result.error=why or 'unavailable';return result end
                    if not Path.contains(settings,made.path) or made.book_version~=catalog.version
                        or not Protocol.integer(made.missing_images,0,64) then
                        result.ok=false;result.error='invalid';return result
                    end
                    found=made;result.downloaded=result.downloaded+1
                end
                if found.missing_images>0 then result.missing=result.missing+1 end
            end
            progress(math.min(99,math.floor((index-first+1)*100/(last-first+1))))
        end
        return result
    end)
    if capacity then capacity.lease:release() end
    if not ok then error(value,0) end
    return value
end

function M.repair(client,settings,book,catalog,selected,current,progress)
    if not valid_job(book,catalog,selected,current,progress) then return {error='invalid'} end
    local account,id=selected.scope.vid,book.book_id
    local rows=Cache.list(settings,account,id,current)
    if not rows then return {error='storage'} end
    local by_chapter=group_copies(rows,catalog,true)
    local targets,empty={},{}
    for _,chapter in ipairs(catalog.chapters) do
        for _,entry in ipairs(by_chapter[chapter.chapterUid] or empty) do
            if entry.missing_images>0 then
                targets[#targets+1]=chapter
                break
            end
        end
    end
    local capacity,scan_each_time
    local ok,value=pcall(function()
        local result={ok=true,improved=0,remaining=0,unverified=0}
        local refresh=require('weread.lib.native_direct_image_refresh')
        for index,chapter in ipairs(targets) do
            if current()~=true then return {error='session_changed'} end
            local function matches(entry)
                return entry.chapter_idx==chapter.chapterIdx and Catalog.matches_chapter(entry,chapter,catalog)
            end
            local saved,entry=best_saved(settings,account,id,by_chapter[chapter.chapterUid],current,matches)
            if not saved then
                result.unverified=result.unverified+1
            elseif saved.missing_images>0 then
                local prepared,reason=refresh.prepare(client,settings,selected,entry,current)
                if prepared then
                    if not capacity and not scan_each_time then
                        capacity,reason=Cache.begin_capacity(settings,account,id,current)
                        if reason=='unsupported' then scan_each_time=true
                        elseif not capacity then return {error='storage'} end
                    end
                    local room=Cache.remaining(settings,account,id,current,capacity)
                    if not room or room<1 then return {error='storage'} end
                    local original,pinned=Cache.open(settings,account,id,entry,current,true)
                    if not original or original.file_id~=saved.file_id or not pinned or not matches(pinned) then
                        return {error='changed'}
                    end
                    local made,why=Cache.publish(settings,account,book,chapter,prepared,current,capacity)
                    if not made then return {error=why or 'storage'} end
                    result.improved=result.improved+1
                    if made.missing_images>0 then result.remaining=result.remaining+1 end
                elseif reason=='unchanged' then
                    result.remaining=result.remaining+1
                else
                    return {error=reason}
                end
            end
            progress(math.min(99,math.floor(index*100/#targets)))
        end
        return result
    end)
    if capacity then capacity.lease:release() end
    if not ok then error(value,0) end
    return value
end
return M
