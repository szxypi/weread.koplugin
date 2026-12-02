package.path='./?.lua;'..package.path
package.preload['weread.lib.logger']=function() return {info=function() end,warn=function() end} end
local Context=require('weread.lib.reader_context')
local Protocol=require('weread.lib.protocol')
local Content=require('weread.lib.content')
local checks=0
local function expect(value,label) checks=checks+1;assert(value,label) end
local function rejected(reason,task)
    local ok,err=pcall(task);expect(not ok and err=='reader_context/'..reason,'did not reject '..reason)
end
local root=Protocol.reader_url('900001')
local chapter_url=Protocol.reader_url('900001',2)
local book={book_id='900001',bookId=900001,reader_url='https://example.invalid/stale',title='Keep local title',chapter_offset=77,
    psvts='old',pclts='old',token='old',cached_file='/synthetic/kept.epub',pending_upload_position={percent=88}}
local initial
local html='window.__INITIAL_STATE__ = {};(function(){})();'
local function fixture()
    initial={reader={bookInfo={bookId='900001',title='Synthetic',author='Author'},psvts='synthetic-psvts',pclts=0,token='synthetic-token',
        currentChapter={chapterUid=2,chapterOffset=12},progress={book={bookId='900001',progress=10}}}}
end
fixture()
expect(Context.book_id(book)=='900001','equivalent ID aliases rejected')
for _,value in ipairs({{}, {book_id='42',bookId='43'}, {book_id=false}, {book_id='0'}, {book_id='../book'}, {book_id='MP_WXS_12'}}) do
    rejected('invalid_identity',function() Context.book_id(value) end)
end
expect(Context.identifier('abc012')=='abc012' and Context.identifier(0,true)=='0','opaque ID or chapter zero rejected')
for _,url in ipairs({'https://example.invalid',Protocol.reader_url('900002'),root..'/extra',root..'\n',
    'http://weread.qq.com/'..root,'https://weread.qq.com:443/'..root}) do
    expect(Context.url({book_id='900001',reader_url=url})==root,'stale or invalid URL was reused')
end
expect(Context.url({book_id='900001',reader_url=chapter_url..'?wvid=discard#discard'})==chapter_url,'selected chapter or sharing normalization wrong')
expect(Context.url({book_id='900001',reader_url=root},2)==chapter_url,'explicit chapter did not override cached URL')
expect(Context.url({book_id='900001',reader_url=root:gsub('https://weread.qq.com','HTTPS://WEREAD.QQ.COM')})==root,'case-insensitive origin rejected')
local function project() return Context.project(book,html,function() return initial end) end
local state=project()
expect(state.pclts==0 and state.book_id=='900001' and state.progress.progress==10,'valid zero/session/position lost')
initial.reader.bookInfo.bookVersion=7
expect(project().book_version==7,'same-book reader version was discarded')
for _,version in ipairs({0,-1,1.5,2147483648,'unknown',false}) do
    initial.reader.bookInfo.bookVersion=version
    expect(project().book_version==nil,'invalid reader version was used as evidence')
end
fixture()
initial.reader.bookInfo.bookId='900002';rejected('book_mismatch',project);fixture()
initial.reader.currentChapter.bookId='900002';rejected('book_mismatch',project);fixture()
initial.reader.progress.book.bookId='900002';rejected('book_mismatch',project);fixture()
for _,key in ipairs({'psvts','token','pclts'}) do
    initial.reader[key]={private='not a scalar'};rejected('invalid_session',project);fixture()
end
initial.reader.psvts=nil;rejected('invalid_session',project);fixture()
initial.reader.pclts=nil;initial.reader.token=nil
expect(project().pclts==nil and project().token==nil,'missing optional session fields were invented');fixture()
local loaded_json=package.loaded.json
local null=function() end
for _i,codec in ipairs({{util={null=null}},{null=null}}) do
    package.loaded.json=codec
    for _j,key in ipairs({'token','pclts'}) do
        fixture();initial.reader[key]=null
        local accepted,output=pcall(project)
        expect(accepted and output[key]==nil,'JSON null optional session was rejected or retained: '..key)
    end
    for _j,key in ipairs({'currentChapter','progress'}) do
        fixture();initial.reader[key]=null
        local accepted,output=pcall(project)
        local record=accepted and output[key=='currentChapter' and 'current_chapter' or 'progress']
        expect(type(record)=='table' and next(record)==nil,'JSON null optional record was not empty: '..key)
    end
    fixture();initial.reader.currentChapter.bookId=null;initial.reader.currentChapter.chapterUid=null
    initial.reader.progress.book.bookId=null;initial.reader.progress.book.chapterOffset=null
    local output=project()
    expect(output.current_chapter.bookId==nil and output.current_chapter.chapterUid==nil
        and output.progress.bookId==nil and output.progress.chapterOffset==nil,'JSON null leaked into position fields')
    fixture();initial.reader.psvts=null;rejected('invalid_session',project)
    fixture();initial.reader.bookInfo.bookId=null;rejected('invalid_identity',project)
    fixture();initial.reader.progress.book=null;rejected('invalid_response',project)
    fixture();initial.reader.token=function() end;rejected('invalid_session',project)
end
package.loaded.json=loaded_json;fixture()
rejected('invalid_response',function() Context.project(book,'<script>{"bookId":"900001","psvts":"fake"}</script>',function() error('private parser input') end) end)
rejected('invalid_response',function() Context.project(book,string.rep('x',Context.MAX_HTML_BYTES+1),function() return initial end) end)
local requests={}
local client={json_decode=function() return initial end,
    get_text=function(_self,url,options) requests[#requests+1]={url=url,options=options};return html end,
    post_json=function(_self,url,body,options) requests[#requests+1]={url=url,body=body,options=options};return {{bookId='900001',updated={}}} end}
Content.ensure_reader_state(client,book)
expect(requests[1].url==root and requests[1].options.referer==root and requests[1].options.sensitive,'download used cached URL or unredacted diagnostics')
expect(book.reader_url==root and book.title=='Keep local title' and book.psvts=='synthetic-psvts' and book.pclts==0,'successful context merge wrong')
expect(book.cached_file=='/synthetic/kept.epub' and book.pending_upload_position.percent==88,'download state replaced')
Content.refresh_reader_state(client,book,{chapterUid=2})
expect(requests[#requests].url==chapter_url,'chapter refresh dropped the selected chapter')
initial.reader.pclts=nil;initial.reader.token=nil
Content.ensure_reader_state(client,book)
expect(book.pclts==nil and book.token==nil,'omitted fields retained old session values');fixture()
book.reader_url='https://example.invalid/stale';Content.fetch_catalog(client,book)
expect(requests[#requests].options.referer==root and requests[#requests].options.sensitive
    and requests[#requests].body.bookIds[1]=='900001','catalog retained foreign referer or changed book identity')
initial.reader.bookInfo.bookId='900002'
local old_offset=book.chapter_offset
local rejected_ok,rejected_error=pcall(Content.ensure_reader_state,client,book)
expect(not rejected_ok and rejected_error=='The reading page could not be verified for this book. Refresh the book details and try again.',
    'mismatched download context did not show fixed user guidance')
expect(book.psvts==nil and book.pclts==nil and book.token==nil and book.chapter_offset==old_offset
    and book.cached_file=='/synthetic/kept.epub','rejected response left session or changed current book');fixture()
client.get_text=function() error('sensitive_http_unavailable',0) end
book.psvts='old';book.pclts='old';book.token='old'
local ok,err=pcall(Content.ensure_reader_state,client,book)
expect(not ok and err=='Could not load this book’s reading page. Check your connection and login, then try again.' and book.psvts==nil and book.pclts==nil and book.token==nil,'network failure retained a usable old session')
client.get_text=function() error('download_read/rate_limited',0) end
book.psvts='old';book.pclts='old';book.token='old'
ok,err=pcall(Content.ensure_reader_state,client,book)
expect(not ok and err=='download_read/rate_limited' and book.psvts==nil and book.pclts==nil and book.token==nil,
    'reader rate limit was hidden or left an old session')
local limited_client={request=function() return 'private body',429 end,json_encode=function() return '{}' end}
ok,err=pcall(Content.fetch_chapter_shard,limited_client,{}, {book_id='900001',psvts='synthetic'},
    {chapterUid=2},'/web/book/chapter/e_0')
expect(not ok and err=='download_read/rate_limited','chapter rate limit was not safely propagated')
ok,err=pcall(Content.fetch_chapter_css,limited_client,{}, {book_id='900001',psvts='synthetic'}, {chapterUid=2})
expect(not ok and err=='download_read/rate_limited','style rate limit was incorrectly ignored')
client.book_reading_auth_classification=true
client.get_text=function() error('book_reading/web_expired',0) end
ok,err=pcall(Content.ensure_reader_state,client,book)
expect(not ok and err=='book_reading/web_expired','explicit reader 401 was hidden')
client.book_reading_auth_classification=nil
ok,err=pcall(Content.ensure_reader_state,client,book)
expect(not ok and err=='Could not load this book’s reading page. Check your connection and login, then try again.',
    'reader 401 classification escaped its explicit scope')
client.book_reading_auth_classification=true
client.post_json=function() error('book_reading/web_expired',0) end
ok,err=pcall(Content.fetch_catalog,client,book)
expect(not ok and err=='book_reading/web_expired','explicit catalog 401 was hidden')
client.post_json=function() error('download_read/rate_limited',0) end
ok,err=pcall(Content.fetch_catalog,client,book)
expect(not ok and err=='download_read/rate_limited','catalog rate limit was hidden')
do
    local reading={reading_fallback=true}
    local valid_rows={{chapterUid=1,title='Synthetic chapter',wordCount=10}}
    client.post_json=function() return {data={{bookId='900001',updated=valid_rows,bookVersion=8}}} end
    local fresh, version = Content.fetch_catalog(client,book,reading)
    expect(fresh[1]==valid_rows[1] and version==8,'reading catalog lost valid chapters or source version')
    for _, payload in ipairs({ {}, {data={}}, {data={{bookId='900001',updated={}}}},
        {data={{bookId='900001',updated='broken'}}}, {data={false}},
        {data={{bookId='900001',updated=valid_rows},false}},
        {data={{bookId='900001',updated={valid_rows[1],[3]=valid_rows[1]}}}},
        {data={{bookId='900001',updated={{wordCount='invalid'}}}}} }) do
        client.post_json=function() return payload end
        ok,err=pcall(Content.fetch_catalog,client,book,reading)
        expect(not ok and err=='book_reading/catalog_unavailable' and book.chapters==fresh,
            'unusable reading catalog replaced the last accepted catalog')
    end
    for _, payload in ipairs({{errCode=-1}, {errcode=-2}, {succ=0}, {data={errCode=-1}},
        {errCode=0,errcode=-1}, {code=403},
        {data={{bookId='900002',updated={}}}}, {data={{bookId='900001',book_id='900002',updated={}}}},
        {data={{bookId='900001',book={bookId='900002'},updated={}}}},
        {book={bookId='900002'},data={}},
        {data={{bookId='900001',updated=valid_rows},{bookId='900001',updated={}}}},
        {data={{bookId='900001',updated={{bookId='900002'}}}}} }) do
        client.post_json=function() return payload end
        ok,err=pcall(Content.fetch_catalog,client,book,reading)
        expect(not ok and err=='book_reading/catalog_rejected' and book.chapters==fresh,
            'explicit book or service errors were classified as ordinary catalog unavailability')
    end
    client.post_json=function() error('sensitive_json_invalid',0) end
    ok,err=pcall(Content.fetch_catalog,client,book,reading)
    expect(not ok and err=='book_reading/catalog_unavailable','malformed reading JSON could not offer a saved copy')
    ok,err=pcall(Content.fetch_catalog,client,book)
    expect(not ok and err=='Could not load this book’s chapter list. Check your connection and login, then try again.',
        'reading-specific catalog classification escaped ordinary catalog retrieval')
end
local expired_css={book_reading_auth_classification=true,
    request=function() error('book_reading/web_expired',0) end,json_encode=function() return '{}' end}
ok,err=pcall(Content.fetch_chapter_css,expired_css,{}, {book_id='900001',psvts='synthetic'}, {chapterUid=2})
expect(not ok and err=='book_reading/web_expired','style request 401 was incorrectly ignored')
client.book_reading_auth_classification=nil
local old_chapters={{chapterUid=7}}
book.chapters=old_chapters
client.post_json=function() error('private catalog body') end
ok,err=pcall(Content.fetch_catalog,client,book)
expect(not ok and err=='Could not load this book’s chapter list. Check your connection and login, then try again.'
    and book.chapters==old_chapters,'catalog failure exposed raw error or replaced cached chapters')
print('PASS: download Reader context ('..checks..' checks)')
