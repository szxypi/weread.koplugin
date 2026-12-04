-- An on-screen estimate only: neither a source coordinate nor cloud progress.
local M={}
local MAX_CHAPTERS=require('weread.lib.chapter_catalog').MAX_CHAPTERS
local MAX_CHAPTER_WORDS=1000000000
local function finite(value)
    return type(value)=='number' and value==value and value~=math.huge and value~=-math.huge
end
local function id(value)
    if type(value)~='number' and type(value)~='string' then return nil end
    if type(value)=='number' and (not finite(value) or value%1~=0 or value<0 or value>9007199254740991) then return nil end
    local text=tostring(value)
    if text=='' or #text>256 or text:find('[%z%c]') then return nil end
    return text
end

function M.weights(chapters,index,uid)
    if type(chapters)~='table' or not finite(index) or index%1~=0 or index<1 then return nil end
    local count=#chapters
    local expected=id(uid)
    if count<1 or count>MAX_CHAPTERS or index>count or not expected then return nil end
    local keys=0
    for key in pairs(chapters) do
        if type(key)~='number' or key%1~=0 or key<1 or key>count then return nil end
        keys=keys+1
    end
    if keys~=count then return nil end
    local seen,total,before,current={},0,0,nil
    for i=1,count do
        local chapter=chapters[i]
        if type(chapter)~='table' then return nil end
        local chapter_id=id(chapter.chapterUid or chapter.chapterId)
        if chapter.chapterUid~=nil and chapter.chapterId~=nil
            and id(chapter.chapterUid)~=id(chapter.chapterId) then return nil end
        local raw_weight=chapter.wordCount
        if type(raw_weight)~='string' and type(raw_weight)~='number' then return nil end
        local weight=tonumber(raw_weight)
        if not chapter_id or seen[chapter_id] or not finite(weight)
            or weight%1~=0 or weight<=0 or weight>MAX_CHAPTER_WORDS then return nil end
        seen[chapter_id]=true
        total=total+weight
        if i<index then before=before+weight end
        if i==index then
            if chapter_id~=expected then return nil end
            current=weight
        end
    end
    return {before=before,chapter=current,total=total}
end

local function valid_percent(value)
    return finite(value) and value>=0 and value<=100
end

function M.estimate_from_weights(weights,percent)
    if not valid_percent(percent) or type(weights)~='table' then return nil end
    local before,chapter,total=weights.before,weights.chapter,weights.total
    if not finite(before) or before%1~=0 or before<0 or not finite(chapter) or chapter%1~=0
        or chapter<1 or chapter>MAX_CHAPTER_WORDS or not finite(total) or total%1~=0
        or total>MAX_CHAPTERS*MAX_CHAPTER_WORDS or before+chapter>total then return nil end
    return (before+chapter*percent/100)/total*100
end

function M.estimate(chapters,index,uid,percent)
    if not valid_percent(percent) then return nil end
    return M.estimate_from_weights(M.weights(chapters,index,uid),percent)
end

local function document_matches(document,book,uid)
    local book_id=type(book)=='table' and id(book.book_id or book.bookId)
    if not book_id or not id(uid) then return nil end
    local ok,source=pcall(require,'weread.lib.position_source')
    if not ok then return nil end
    local read_ok,metadata=pcall(source.document_metadata,document,book_id,uid)
    if not read_ok or type(metadata)~='table' or type(metadata.identity)~='table'
        or metadata.identity.chapter_count~=1 then return nil end
    local version=require('weread.lib.book_file_identity').version(book.bookVersion)
    local file_version=metadata.identity.book_version
    if not finite(file_version) or file_version<0 then return nil end
    if version>0 and file_version>0 and version~=file_version then return nil end
    return true
end

function M.for_document(document,book,chapters,index,uid,percent)
    if document_matches(document,book,uid) then return M.estimate(chapters,index,uid,percent) end
end

function M.for_document_weights(document,book,uid,weights,percent)
    local estimate=M.estimate_from_weights(weights,percent)
    if estimate and document_matches(document,book,uid) then return estimate end
end
return M
