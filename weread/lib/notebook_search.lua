-- Search validated account-local notebook snapshots without network or writes.
local Marks=require('weread.lib.my_cloud_marks')
local Search=require('weread.lib.shelf_search')
local Crypto=require('weread.lib.crypto')
local Protocol=require('weread.lib.protocol')
local M={MAX_RESULTS=200}
local PREVIEW_CHARS=80
local FILTERS={all=true,marks=true,thoughts=true}

local function render_preview(text,has_before,has_after)
    return (has_before and '…' or '')..text:gsub('[%z%c]',' ')..(has_after and '…' or '')
end

local function direct_preview(value,needle,hit,folded)
    -- Lowercasing ASCII bytes preserves source positions. Other folds can
    -- expand characters or combine them and need the boundary search below.
    if folded~=value and (#folded~=#value or folded~=value:lower()) then return nil end
    local lead=value:byte(hit)
    if not lead or lead>=0x80 and lead<0xc0 then return nil end
    local head=Protocol.utf8_substr(value,PREVIEW_CHARS)
    if #head==#value then return render_preview(head,false,false) end
    local start=hit
    for _=1,3 do
        if start==1 then break end
        start=start-1
        while start>1 do
            local byte=value:byte(start)
            if byte<0x80 or byte>=0xc0 then break end
            start=start-1
        end
    end
    local text=Protocol.utf8_substr(value:sub(start,start+4*PREVIEW_CHARS-1),PREVIEW_CHARS)
    if Search.contains(text,needle) then
        return render_preview(text,start>1,start+#text<=#value)
    end
end

local function preview(value,needle,hit,folded)
    local snippet=direct_preview(value,needle,hit,folded)
    if snippet then return snippet end
    -- Keep enough context before the match to understand it, even when the
    -- saved note is much longer than a menu row. Offsets are UTF-8 boundaries.
    local offsets={}
    for pos in value:gmatch('()[^\128-\191]') do offsets[#offsets+1]=pos end
    local count=#offsets
    offsets[count+1]=#value+1
    local first=1
    if count>PREVIEW_CHARS then
        -- Only use bytewise matching for ASCII text. A combining character
        -- can change the normalized meaning of an otherwise identical byte.
        local direct=not value:find('[\128-\255]') and string.lower(value):find(needle,1,true)
        if direct then
            local lo,hi=1,count
            while lo<hi do
                local mid=math.floor((lo+hi+1)/2)
                if offsets[mid]<=direct then lo=mid else hi=mid-1 end
            end
            first=lo
        else
            -- The match may involve case folding, compatibility characters or
            -- combining marks. Locate it with the same normalizer as search.
            local lo,hi=1,count
            while lo<hi do
                local mid=math.floor((lo+hi)/2)
                if Search.contains(value:sub(1,offsets[mid+1]-1),needle) then hi=mid else lo=mid+1 end
            end
            local ending=offsets[lo+1]-1
            lo,hi=1,lo
            while lo<hi do
                local mid=math.floor((lo+hi+1)/2)
                if Search.contains(value:sub(offsets[mid],ending),needle) then lo=mid else hi=mid-1 end
            end
            if Search.contains(value:sub(offsets[lo],ending),needle) then first=lo end
        end
    end
    local start=math.max(1,first-3)
    local ending=math.min(count,start+PREVIEW_CHARS-1)
    if count>PREVIEW_CHARS and not Search.contains(value:sub(offsets[start],offsets[ending+1]-1),needle) then
        -- Prefix normalization can transiently match a base character before
        -- its combining mark arrives. Fall back to a verified suffix of the
        -- full source, so a later real match is preferred over that fragment.
        local lo,hi=1,count
        while lo<hi do
            local mid=math.floor((lo+hi+1)/2)
            if Search.contains(value:sub(offsets[mid]),needle) then lo=mid else hi=mid-1 end
        end
        local candidate=math.max(1,lo-3)
        local candidate_end=math.min(count,candidate+PREVIEW_CHARS-1)
        if Search.contains(value:sub(offsets[candidate],offsets[candidate_end+1]-1),needle) then
            start,ending=candidate,candidate_end
        end
    end
    return render_preview(value:sub(offsets[start] or 1,offsets[ending+1]-1),start>1,ending<count)
end

local function valid_digest(digest)
    return type(digest)=='string' and #digest==64 and digest:match('^[0-9a-f]+$')
end

local function fingerprint_part(source,digest,chapter_digest)
    if not valid_digest(digest) or source.chapter_store and not valid_digest(chapter_digest) then return nil end
    return #source.id..':'..source.id..source.kind..digest..(chapter_digest or '')
end

local function prefix_fingerprint(parts,seed,cursor,point)
    return Crypto.sha256_hex(seed..cursor.offset..':'..cursor.digest
        ..point.source..':'..point.row..':'..point.failed..':'..table.concat(parts))
end

local function restore_prefix(sources,seed,cursor)
    local point=cursor and cursor.resume
    local function integer(value,min,max)
        return type(value)=='number' and value>=min and value<=max and value%1==0
    end
    if type(point)~='table' or not integer(point.source,1,#sources)
        or not integer(point.row,1,Marks.MAX_ROWS) or not integer(point.failed,0,point.source-1)
        or type(point.fingerprint)~='string' or #point.fingerprint~=64 then return nil end
    local parts={}
    local snapshot
    for index=1,point.source do
        local source=sources[index]
        if type(source.store.fingerprint)~='function' then return nil end
        local digest
        if index==point.source then
            snapshot,digest=source.store:read(source.id,true)
            local rows=snapshot and (source.kind=='marks' and snapshot.updated or snapshot.reviews)
            if not rows or not rows[point.row] then return nil end
        else
            digest=source.store:fingerprint(source.id)
        end
        local chapter_digest
        if source.chapter_store then
            if type(source.chapter_store.fingerprint)~='function' then return nil end
            chapter_digest=source.chapter_store:fingerprint(source.id)
        end
        local part=fingerprint_part(source,digest,chapter_digest)
        if not part then return nil end
        parts[index]=part
    end
    if prefix_fingerprint(parts,seed,cursor,point)==point.fingerprint then return parts,snapshot end
end

local function chapter_titles(snapshot)
    local titles={}
    for _,chapter in ipairs(snapshot and snapshot.chapters or {}) do titles[chapter.chapterUid]=chapter.title end
    return titles
end

function M.search(catalog,marks,thoughts,query,cursor,filter)
    assert(type(catalog)=='table' and type(marks)=='table' and type(thoughts)=='table', 'notebook_search/input')
    filter=filter or 'all'
    assert(FILTERS[filter],'notebook_search/filter')
    local needle=assert(Search.prepare(query),'notebook_search/query')
    local seed=Crypto.sha256_hex(#needle..':'..needle..filter)
    local normalize=Search.cached_fold()
    local offset=0
    if cursor~=nil then
        assert(type(cursor)=='table' and type(cursor.offset)=='number' and cursor.offset>0
            and cursor.offset%M.MAX_RESULTS==0 and cursor.offset<=50000000
            and valid_digest(cursor.digest),
            'notebook_search/cursor')
        if cursor.filter~=filter then return {changed=true} end
        offset=cursor.offset
    end
    local include_marks=filter~='thoughts'
    local include_thoughts=filter~='marks'
    -- A thought may get its chapter title from the mark snapshot for that
    -- book. If this auxiliary cache is unreadable, still search thought text.
    local mark_ids
    if include_marks then
        mark_ids=assert(marks:list_ids(),'notebook_search/store')
    else
        local ok,ids=pcall(marks.list_ids,marks)
        mark_ids=ok and ids or {}
    end
    local thought_ids=include_thoughts and assert(thoughts:list_ids(),'notebook_search/store') or {}
    local marked,reviewed={},{}
    for _,id in ipairs(mark_ids) do marked[id]=true end
    for _,id in ipairs(thought_ids) do reviewed[id]=true end
    local books,seen,not_cached={}, {}, 0
    for _,book in ipairs(catalog) do
        local id=type(book)=='table' and book.bookId
        if Marks.display_id(id) and not seen[id] then
            seen[id]=true
            if include_marks and not marked[id] then not_cached=not_cached+1 end
            if include_thoughts and not reviewed[id] then not_cached=not_cached+1 end
            if include_marks and marked[id] or reviewed[id] then books[#books+1]=id end
        end
    end
    local extras={}
    for _,ids in ipairs({include_marks and mark_ids or {},thought_ids}) do
        for _,id in ipairs(ids) do if not seen[id] then seen[id]=true;extras[#extras+1]=id end end
    end
    table.sort(extras);for _,id in ipairs(extras) do books[#books+1]=id end
    local sources={}
    for _,id in ipairs(books) do
        if include_marks and marked[id] then sources[#sources+1]={id=id,kind='marks',store=marks} end
        if reviewed[id] then
            sources[#sources+1]={id=id,kind='thoughts',store=thoughts,
                chapter_store=not include_marks and marked[id] and marks or nil}
        end
    end
    local out={items={},filter=filter,available=#sources,checked=0,failed=0,not_cached=not_cached,truncated=false}
    local parts,resumed_snapshot=restore_prefix(sources,seed,cursor)
    local point=parts and cursor.resume
    parts=parts or {}
    local first=point and point.source or 1
    out.checked,out.failed=first-1,point and point.failed or 0
    -- Continue the digest only after authenticating the exact input prefix.
    -- A changed snapshot falls through to the original ordered-match check.
    local matched_count,digest,block=point and offset or 0,point and cursor.digest or seed,{}
    local previous_id,chapters
    if point then
        local active=sources[first]
        if include_marks and active.kind=='thoughts' and marked[active.id] then
            previous_id,chapters=active.id,chapter_titles(marks:read(active.id))
        end
    end
    for index=first,#sources do
        local source=sources[index]
        local id,kind=source.id,source.kind
        if previous_id~=id then previous_id,chapters=id,{} end
        out.checked=out.checked+1
        local chapter_digest
        if source.chapter_store then
            local chapter_snapshot
            chapter_snapshot,chapter_digest=source.chapter_store:read(id,parts and type(source.chapter_store.fingerprint)=='function')
            chapters=chapter_titles(chapter_snapshot)
        end
        local snapshot,fingerprint
        if point and index==first then
            snapshot=resumed_snapshot
            resumed_snapshot=nil
        else
            snapshot,fingerprint=source.store:read(id,parts and type(source.store.fingerprint)=='function')
            if parts then
                parts[index]=fingerprint_part(source,fingerprint,chapter_digest)
                if not parts[index] then parts=nil end
            end
        end
        if not snapshot then
            out.failed=out.failed+1
        else
            if kind=='marks' then chapters=chapter_titles(snapshot) end
            local rows=kind=='marks' and snapshot.updated or snapshot.reviews
            local start=point and index==first and point.row or 1
            for row_index=start,#rows do
                local row=rows[row_index]
                if not row then break end
                local chapter=row.chapterName
                if not chapter or chapter=='' then chapter=chapters[row.chapterUid] end
                local matched,hit,folded
                for _,value in ipairs({row.content or '',row.markText or '',row.abstract or '',chapter or ''}) do
                    if value~='' then
                        hit,folded=Search.find(value,needle,normalize)
                        if hit then matched=value;break end
                    end
                end
                if matched then
                    if #out.items>=M.MAX_RESULTS then
                        local next_cursor={offset=matched_count,digest=digest,filter=filter}
                        if parts then
                            local resume={source=index,row=row_index,failed=out.failed}
                            resume.fingerprint=prefix_fingerprint(parts,seed,next_cursor,resume)
                            next_cursor.resume=resume
                        end
                        out.truncated,out.next_cursor=true,next_cursor
                        return out
                    end
                    local item_id=kind=='marks' and row.bookmarkId or row.reviewId
                    matched_count=matched_count+1
                    block[#block+1]=#id..':'..id..#kind..':'..kind..#item_id..':'..item_id
                    if matched_count%M.MAX_RESULTS==0 then
                        digest=Crypto.sha256_hex(digest..table.concat(block));block={}
                        if matched_count==offset and digest~=cursor.digest then return {changed=true} end
                    end
                    if matched_count>offset then
                        local mark_type=kind=='marks' and (row.type==0 or row.type==1) and row.type or nil
                        out.items[#out.items+1]={book_id=id,kind=kind,item_id=item_id,mark_type=mark_type,
                            preview=preview(matched,needle,hit,folded)}
                    end
                end
            end
        end
    end
    if matched_count<offset then return {changed=true} end
    return out
end
return M
