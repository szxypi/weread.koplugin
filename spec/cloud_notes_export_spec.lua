package.path='./?.lua;'..package.path
local Model=require('weread.lib.cloud_notes_export')
local checks=0
local function expect(value,label) checks=checks+1;assert(value,label) end
local null,array={},{}
local function rows(value) return setmetatable(value or {},array) end
local encoded={}
local codec={json_decode=function(_self,value) return value=='null' and null or rows() end,
    json_encode=function(_self,value) encoded[#encoded+1]=value;return '{}' end}
local marks={schema=1,book_id='CB_Synthetic',fetched_at=1000,chapters=rows{{chapterUid=2,title='Chapter <one>'}},
    updated=rows{{bookmarkId='secret-mark-id',type=1,chapterUid=2,markText='quote\r\nline [link](x)',abstract='other',
        range='1-2',style=2,colorStyle=3,createTime=900},{bookmarkId='secret-bookmark-id',type=0,chapterUid=2}}}
local thoughts={schema=1,book_id='CB_Synthetic',fetched_at=1001,reviews=rows{{reviewId='secret-review-id',chapterUid=2,
    content='Thought <script>',abstract='quoted\ntext',isPrivate=1,createTime=901}}}
local input={book_id='CB_Synthetic',book={title='Test <book>',author='Author'},now=0,marks=marks,thoughts=thoughts}
local function run(format,value,sink)
    local chunks={};encoded={}
    local result=Model.write(value or input,format,codec,sink or function(part) chunks[#chunks+1]=part;return true end)
    return table.concat(chunks),result,encoded
end
local json,result,values=run('json')
expect(json=='{"schema":1,"source":"WeRead","book":{},"snapshots":{},"marks":[{},{}],"thoughts":[{}]}\n'
    and result.count==3 and result.bytes==#json,'JSON sections or item count changed')
expect(values[2].marks.available and values[2].marks.fetched_at==1000 and values[2].thoughts.available,
    'saved snapshot status was lost')
expect(values[3].kind=='highlight' and values[3].text==marks.updated[1].markText and values[3].style==2
    and values[3].color_style==3 and values[4].kind=='bookmark','mark data or bookmark was lost')
expect(values[5].content=='Thought <script>' and values[5].visibility=='private' and values[5].chapter=='Chapter <one>',
    'thought, visibility or chapter mapping was lost')
for _i,item in ipairs(values) do
    expect(not item.book_id and not item.bookmarkId and not item.reviewId and not item.range,
        'account-bound identity or coordinates leaked into export')
end
local md=run('markdown')
expect(md:find('> quote\n> line',1,true) and md:find('&lt;script&gt;',1,true)
    and not md:find('<script>',1,true) and md:find('Private',1,true),'Markdown content was unsafe or incomplete')
local txt
txt,result=run('txt',{book_id=input.book_id,book={title='合成 <书籍>',author='合成作者'},
    marks=marks,thoughts=thoughts,now=0})
expect(txt:find('合成 <书籍>\n\nAuthor: 合成作者\n',1,true)==1 and result.count==3 and result.bytes==#txt,
    'TXT did not preserve UTF-8 metadata and item count')
expect(txt:find('1 · Highlight\n\nChapter: Chapter <one>\n\nquote\nline [link](x)\n\n',1,true)
    and txt:find('2 · Bookmark',1,true) and txt:find('Thought <script>',1,true) and txt:find('Private',1,true),
    'TXT lost literal punctuation, chapter, note type or visibility')
expect(not txt:find('secret-',1,true) and not txt:find(input.book_id,1,true) and not txt:find('1-2',1,true)
    and not txt:find('##',1,true) and not txt:find('\r',1,true),'TXT included identifiers, coordinates or Markdown framing')
local partial={book_id=input.book_id,book=input.book,marks=marks,now=0}
md,result=run('markdown',partial)
expect(result.count==2 and md:find('Not saved on this device',1,true),'missing thought snapshot was hidden')
txt,result=run('txt',partial)
expect(result.count==2 and txt:find('Thoughts\n\nNot saved on this device',1,true),'TXT hid the missing snapshot')
local partial_json,partial_result
partial_json,partial_result,values=run('json',partial)
expect(partial_json~='' and partial_result.count==2 and values[2].marks.available and not values[2].thoughts.available and values[2].thoughts.fetched_at==nil,
    'JSON hid the missing snapshot or invented its time')
local far_future={schema=1,book_id=input.book_id,fetched_at=5000000000,updated=marks.updated,chapters=marks.chapters}
local future_md=run('markdown',{book_id=input.book_id,marks=far_future,now=0})
expect(future_md:find('Time unavailable',1,true),'out-of-range timestamp was silently omitted')
local function fails(task) local ok=pcall(task);expect(not ok,'invalid export was accepted') end
fails(function() run('json',{book_id='CB_Other',marks=marks}) end)
fails(function() run('json',{book_id=input.book_id}) end)
fails(function() run('json',{book_id=input.book_id,marks=marks,thoughts=false}) end)
fails(function() run('json',{book_id=input.book_id,marks={schema=1,book_id=input.book_id,fetched_at=1,updated=rows(),chapters=rows()}}) end)
fails(function() run('html') end)
fails(function() run('json',input,function() return false end) end)
fails(function() run('txt',input,function() return false end) end)
local function collection(books)
    local index,chunks=0,{}
    local aggregate=Model.write_collection(function()
        index=index+1
        return books[index]
    end,codec,function(part) chunks[#chunks+1]=part;return true end)
    return table.concat(chunks),aggregate
end
local imported={book_id='42',book={title='合成普通书'},now=0,
    marks={schema=1,book_id='42',fetched_at=1,updated=rows{{bookmarkId='hidden-id',type=1,markText='另一册的划线'}}}}
local combined,total=collection({input,{},imported})
expect(total.count==4 and total.bytes==#combined and combined:find('合成普通书',1,true)
    and combined:find('另一册的划线',1,true) and not combined:find('hidden-id',1,true),
    'cross-book TXT did not keep separate notes without internal identities')
expect(combined:find('========================\n\n合成普通书',1,true),'books were not separated')
fails(function() collection({{}}) end)
local saved_limit=Model.MAX_OUTPUT_BYTES
Model.MAX_OUTPUT_BYTES=#assert(run('txt',input))+10
fails(function() collection({input,imported}) end)
Model.MAX_OUTPUT_BYTES=saved_limit
local maximum=Model.MAX_OUTPUT_BYTES;Model.MAX_OUTPUT_BYTES=8
fails(function() run('markdown') end);fails(function() run('txt') end);Model.MAX_OUTPUT_BYTES=maximum
print('cloud_notes_export_spec: '..checks..' checks')
