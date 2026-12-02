-- Export only independently validated, already-cached personal notes.
-- This formatter performs no network, persistence or account mutation.
local Marks=require('weread.lib.my_cloud_marks')
local Thoughts=require('weread.lib.my_cloud_thoughts')
local Notes=require('weread.lib.notes_export')
local M={MAX_ITEMS=Marks.MAX_ROWS+Thoughts.MAX_ROWS,MAX_OUTPUT_BYTES=32*1024*1024}
local function fail(reason) error('cloud_notes_export/'..reason,0) end
local function markdown(value)
    value=value:gsub('&','&amp;'):gsub('<','&lt;'):gsub('>','&gt;')
    return (value:gsub('([\\`*_{}%[%]()#+%.!|~%-])','\\%1'))
end
local function literal(value) return value end
local function stamp(value) return {available=value~=nil,fetched_at=value and value.fetched_at or nil} end
local function saved_at(value,labels,escape,unreadable)
    if not value then
        local message=unreadable and (labels.unreadable or 'Saved snapshot unreadable') or labels.missing
        return escape(message)..'\n\n'
    end
    if value.fetched_at<=4102444800 then
        local ok,date=pcall(os.date,'!%Y-%m-%dT%H:%M:%SZ',value.fetched_at)
        if ok and type(date)=='string' then return escape(labels.saved)..': '..date..'\n\n' end
    end
    return escape(labels.saved)..': '..escape(labels.time_unknown)..'\n\n'
end
function M.write(input,format,codec,sink,labels)
    if type(input)~='table' or not Marks.display_id(input.book_id) or not codec or type(sink)~='function'
        or format~='json' and format~='markdown' and format~='txt'
        or input.marks~=nil and type(input.marks)~='table'
        or input.thoughts~=nil and type(input.thoughts)~='table' then fail('invalid') end
    local marks=input.marks and Marks.validate(codec,input.marks,input.book_id)
    local thoughts=input.thoughts and Thoughts.validate(codec,input.thoughts,input.book_id)
    if not marks and not thoughts then fail('unavailable') end
    local book=Notes.book(input.book,input.fallback or 'WeRead notes',input.now)
    local count,bytes=0,0
    local function emit(value)
        if type(value)~='string' then fail('encoding') end
        bytes=bytes+#value;if bytes>M.MAX_OUTPUT_BYTES then fail('too_large') end
        if sink(value)~=true then fail('write') end
    end
    local function encode(value)
        local ok,result=pcall(codec.json_encode,codec,value)
        if not ok or type(result)~='string' then fail('encoding') end
        return result
    end
    local titles={}
    for _i,row in ipairs(marks and marks.chapters or {}) do titles[row.chapterUid]=row.title end
    labels=labels or {author='Author',date='Exported at',marks='Cloud marks',thoughts='Thoughts',
        missing='Not saved on this device',saved='Saved at',time_unknown='Time unavailable',chapter='Chapter',quoted='Quoted text',note='Thought',
        highlight='Highlight',bookmark='Bookmark',mark='Cloud mark',private='Private',public='Public',unknown='Visibility unknown'}
    local markdown_output=format=='markdown'
    local escape=markdown_output and markdown or literal
    local section_prefix=markdown_output and '## ' or ''
    local function quote(value)
        value=escape(value:gsub('\r\n?','\n'))
        if markdown_output then value='> '..value:gsub('\n','\n> ') end
        return value..'\n\n'
    end
    if format=='json' then
        emit('{"schema":1,"source":"WeRead","book":'..encode(book)..',"snapshots":'..
            encode({marks=stamp(marks),thoughts=stamp(thoughts)})..',"marks":[')
    else
        emit((markdown_output and '# ' or '')..escape(book.title)..'\n\n')
        if book.author~='' then emit(escape(labels.author)..': '..escape(book.author)..'\n\n') end
        emit(escape(labels.date)..': '..book.exported_at..'\n\n'..section_prefix..escape(labels.marks)..'\n\n')
        emit(saved_at(marks,labels,escape,input.unreadable_marks))
    end
    local function record(value,index,section)
        count=count+1;if count>M.MAX_ITEMS then fail('too_many') end
        if format=='json' then
            if index>1 then emit(',') end
            emit(encode(value));return
        end
        local name=section=='marks' and labels[value.kind] or labels.note
        emit((markdown_output and '### ' or '')..index..' · '..escape(name)..'\n\n')
        if value.chapter and value.chapter~='' then emit(escape(labels.chapter)..': '..escape(value.chapter:gsub('[\r\n\t]+',' '))..'\n\n') end
        if value.visibility then emit(escape(labels[value.visibility])..'\n\n') end
        if value.text and value.text~='' then emit(quote(value.text)) end
        if value.abstract and value.abstract~='' and value.abstract~=value.text then
            emit(escape(labels.quoted)..':\n\n'..quote(value.abstract))
        end
        if value.content and value.content~='' then emit(quote(value.content)) end
        if markdown_output then emit('---\n\n') end
    end
    for index,row in ipairs(marks and marks.updated or {}) do
        local item={kind=row.type==1 and 'highlight' or row.type==0 and 'bookmark' or 'mark',
            text=row.markText,abstract=row.abstract,chapter=titles[row.chapterUid],created_at=row.createTime,
            style=row.style,color_style=row.colorStyle}
        record(item,index,'marks')
    end
    if format=='json' then emit('],"thoughts":[') else
        emit(section_prefix..escape(labels.thoughts)..'\n\n')
        emit(saved_at(thoughts,labels,escape,input.unreadable_thoughts))
    end
    for index,row in ipairs(thoughts and thoughts.reviews or {}) do
        local item={content=row.content,abstract=row.abstract,chapter=row.chapterName or titles[row.chapterUid],created_at=row.createTime,
            visibility=row.isPrivate==1 and 'private' or row.isPrivate==0 and 'public' or 'unknown'}
        record(item,index,'thoughts')
    end
    if count==0 then fail('empty') end
    if format=='json' then emit(']}\n') end
    return {ok=true,count=count,bytes=bytes}
end

-- Each call to next_book reads one book from the caller's pinned snapshot.
function M.write_collection(next_book,codec,sink,labels)
    local count,bytes=0,0
    local function emit(value)
        bytes=bytes+#value
        if bytes>M.MAX_OUTPUT_BYTES then fail('too_large') end
        if sink(value)~=true then fail('write') end
        return true
    end
    for book in next_book do
        if (book.marks and #book.marks.updated or 0)+(book.thoughts and #book.thoughts.reviews or 0)>0 then
            if count>0 then emit('========================\n\n') end
            local result=M.write(book,'txt',codec,emit,labels)
            count=count+result.count
        end
    end
    if count==0 then fail('empty') end
    return {ok=true,count=count,bytes=bytes}
end
return M
