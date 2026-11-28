-- Fixed-width rows let the reader look up one chapter without decoding every
-- chapter into a Lua table. The ordinary index covers legacy values.
local MAX_CHAPTERS=require('weread.lib.chapter_catalog').MAX_CHAPTERS
local MAX_ID_BYTES=64
local MAX_INTEGER=9007199254740991
local M={}

local function integer(value,min,max)
    return type(value)=='number' and value>=min and value<=max and value%1==0
end

local function digits(value)
    return #('%.0f'):format(value)
end

function M.pack(index)
    local total=index.total_words
    if not integer(total,1,MAX_INTEGER) then return nil end
    local keys,key_width,idx_max,words_max={},1,0,0
    for key,row in pairs(index.by_uid) do
        if #keys>=MAX_CHAPTERS or #key>MAX_ID_BYTES or not key:match('^[%w_.%-]+$')
            or type(row.uid)=='number' and not integer(row.uid,0,MAX_INTEGER)
            or not integer(row.chapter_idx,0,MAX_INTEGER) or not integer(row.words,0,total)
            or not integer(row.before,0,total-row.words) then return nil end
        keys[#keys+1]=key
        key_width=math.max(key_width,#key)
        idx_max=math.max(idx_max,row.chapter_idx+0)
        words_max=math.max(words_max,row.words+0)
    end
    local idx_width,words_width,before_width=digits(idx_max),digits(words_max),digits(total)
    local fmt='%-'..key_width..'s%s%0'..idx_width..'.0f%0'..words_width..'.0f%0'..before_width..'.0f'
    table.sort(keys)
    local rows={}
    for i,key in ipairs(keys) do
        local row=index.by_uid[key]
        rows[i]=fmt:format(key,type(row.uid)=='number' and 'n' or 's',row.chapter_idx+0,row.words+0,row.before+0)
    end
    return {total_words=('%.0f'):format(total),key_width=key_width,idx_width=idx_width,words_width=words_width,
        before_width=before_width,records=table.concat(rows)}
end

function M.find(index,key)
    if type(index)~='table' then return nil end
    if type(index.by_uid)=='table' then return index.by_uid[key] end
    local records,total=index.records,tonumber(index.total_words)
    local key_width,idx_width,words_width,before_width=index.key_width,index.idx_width,index.words_width,index.before_width
    if type(records)~='string' or type(key)~='string' or not integer(total,1,MAX_INTEGER)
        or not integer(key_width,1,MAX_ID_BYTES) or #key>key_width or not integer(idx_width,1,16)
        or not integer(words_width,1,16) or not integer(before_width,1,16) then return nil end
    local stride=key_width+1+idx_width+words_width+before_width
    local count=#records/stride
    if not integer(count,1,MAX_CHAPTERS) then return nil end
    local low,high=1,count
    while low<=high do
        local mid=math.floor((low+high)/2)
        local first=(mid-1)*stride+1
        local id=records:sub(first,first+key_width-1):gsub(' +$','')
        if id<key then low=mid+1
        elseif key<id then high=mid-1
        else
            local flag=records:sub(first+key_width,first+key_width)
            local start=first+key_width+1
            local idx=tonumber(records:sub(start,start+idx_width-1))
            start=start+idx_width
            local words=tonumber(records:sub(start,start+words_width-1))
            start=start+words_width
            local before=tonumber(records:sub(start,start+before_width-1))
            local uid
            if flag=='s' then uid=key
            elseif flag=='n' then uid=tonumber(key) end
            if not uid or tostring(uid)~=key or not integer(idx,0,MAX_INTEGER)
                or not integer(words,0,total) or not integer(before,0,total-words) then return nil end
            return {uid=uid,chapter_idx=idx,words=words,before=before}
        end
    end
end

return M
