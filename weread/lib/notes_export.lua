-- Local KOReader text highlights, attached notes and optional page bookmarks. No network or reader API.
local Protocol=require('weread.lib.protocol')
local LocalExport=require('weread.lib.local_export')
local M={MAX_ITEMS=100000,MAX_TEXT_BYTES=65536,MAX_OUTPUT_BYTES=32*1024*1024}
local function fail(reason) error('notes_export/'..reason,0) end
local function text(value,limit)
    if value==nil then return '' end
    if type(value)~='string' or #value>limit or value:find('[%z\1-\8\11\12\14-\31\127]')
        or Protocol.utf8_substr(value,#value+1)~=value then fail('invalid_text') end
    return value:gsub('\r\n?','\n')
end
local function metadata(value)
    return text(value,4096):gsub('[\n\t]+',' '):match('^%s*(.-)%s*$')
end
function M.directory(settings)
    return LocalExport.directory(settings,'notes')
end
function M.is_export_path(settings,path)
    return LocalExport.kind(settings,path)=='notes'
end
function M.book(props,fallback,now)
    props=type(props)=='table' and props or {}
    local title=metadata(props.title)
    if title=='' then title=metadata(fallback or 'Untitled') end
    local author=metadata(props.authors or props.author)
    return {title=title,author=author,exported_at=os.date('!%Y-%m-%dT%H:%M:%SZ',now or os.time())}
end
local function page_number(value)
    return type(value)=='number' and value>=1 and value<=1e9 and value%1==0
end
local function recorded_page(row)
    if type(row.pageref)=='string' then
        local label=metadata(row.pageref)
        if label~='' and not label:match('^/') then return label end
    end
    if page_number(row.pageno) then return tostring(row.pageno) end
end
function M.item(row,include_bookmarks)
    if type(row)~='table' then return end
    local kind,page
    if row.drawer then
        kind='highlight'
    elseif include_bookmarks==true and row.drawer==nil and row.pos0==nil and row.pos1==nil then
        -- Native dogears store a PDF page number or CRE page XPointer, without a selection.
        -- Only the recorded page label/number is exportable, never the CRE pointer itself.
        local fixed=page_number(row.page)
        if not fixed and not (type(row.page)=='string' and row.page:match('^/body/')) then return end
        page=recorded_page(row) or (fixed and tostring(row.page))
        if not page then return end
        kind='bookmark'
    else return end
    local quote,note=text(row.text,M.MAX_TEXT_BYTES),text(row.note,M.MAX_TEXT_BYTES)
    if kind=='highlight' and not quote:find('%S') and not note:find('%S') then return end
    return {type=kind,text=quote,note=note,chapter=metadata(row.chapter),created_at=text(row.datetime,128),
        page=page or recorded_page(row)}
end
local function markdown(value)
    value=value:gsub('&','&amp;'):gsub('<','&lt;'):gsub('>','&gt;')
    return (value:gsub('([\\`*_{}%[%]()#+%.!|~%-])','\\%1'))
end
local function quote_lines(value)
    return '> '..markdown(value):gsub('\n','\n> ')..'\n\n'
end
function M.write(input,format,encode,sink,labels)
    local is_markdown=format=='markdown'
    if not is_markdown and format~='json' and format~='txt' then fail('invalid_format') end
    if type(input)~='table' or type(input.annotations)~='table' or #input.annotations>M.MAX_ITEMS then fail('too_many') end
    local book=M.book(input.book,input.fallback,input.now)
    labels=labels or {author='Author',note='Note',page='Recorded page',chapter='Chapter',date='Exported at'}
    local bytes,count=0,0
    local function heading(value) return is_markdown and markdown(value) or value end
    local function paragraph(value) return is_markdown and quote_lines(value) or value..'\n\n' end
    local function emit(value)
        if type(value)~='string' then fail('encoding_failed') end
        bytes=bytes+#value
        if bytes>M.MAX_OUTPUT_BYTES then fail('too_large') end
        if sink(value)~=true then fail('write_failed') end
    end
    if format=='json' then
        local schema=input.include_bookmarks==true and 2 or 1
        emit('{"schema":'..schema..',"source":"KOReader","book":'..encode(book)..',"annotations":[')
    else
        emit((is_markdown and '# ' or '')..heading(book.title)..'\n\n')
        if book.author~='' then emit(heading(labels.author)..': '..heading(book.author)..'\n\n') end
        emit(heading(labels.date)..': '..book.exported_at..'\n\n')
    end
    for _,row in ipairs(input.annotations) do
        local item=M.item(row,input.include_bookmarks)
        if item then
            count=count+1
            if format=='json' then
                if count>1 then emit(',') end
                emit(encode(item))
            else
                local title=is_markdown and '## '..count or count..'.'
                if item.type=='bookmark' then title=title..' '..heading(labels.bookmark or 'Page bookmark') end
                emit(title..'\n\n')
                if item.chapter~='' then emit(heading(labels.chapter)..': '..heading(item.chapter)..'\n\n') end
                if item.page then emit(heading(labels.page)..': '..heading(item.page)..'\n\n') end
                if item.text~='' then emit(paragraph(item.text)) end
                if item.note~='' then emit(heading(labels.note)..':\n\n'..paragraph(item.note)) end
                if is_markdown then emit('---\n\n') end
            end
        end
    end
    if count==0 then fail('no_notes') end
    if format=='json' then emit(']}\n') end
    return {ok=true,count=count,bytes=bytes}
end
function M.filename(title)
    local name=metadata(title):gsub('[/\\:*?"<>|]','_'):gsub('^%.+','')
    name=Protocol.utf8_substr(name,32)
    if name=='' then name='notes' end
    return name
end
return M
