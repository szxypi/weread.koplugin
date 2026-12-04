-- Open this probe three times with one isolated KO_HOME: seed, mutate, reopen.
require('setupkoenv')
local home = assert(os.getenv('KO_HOME'))
local source, stage = assert(arg[1]), assert(arg[2])
package.path=source..'/?.lua;'..package.path
local Store = require('weread.lib.favorite_thoughts')
local account='alpha'
local host={settings={data_dir=home},library_db={accountKey=function() return account end}}
local path=home..'/favorite-thoughts.sqlite3'
local sqlite=require('lua-ljsqlite3/init')
local function add(n,book)
    return Store.add(host,account,{
        book_id=book or '42', review_id='review-'..n, book_title='原书',
        chapter_uid=1, chapter_title='第一章', range='3-9', abstract='原文摘录',
        author='Ａｌｉｃｅ', content='唯一正文 '..n..'\n第二行\tß。',
        cookie='omitted cookie', apiKey='omitted api key', endpoint='omitted URL'})
end
local function reason(expected, value, err) assert(value==nil and err==expected,tostring(err)) end
if stage=='seed' then
    assert(#Store.list(host,account).rows==0 and not io.open(path,'rb'))
    for n=1,18 do assert(add(n)) end
    local first=assert(Store.peek(host,account,42,'review-1'))
    assert(not first.content and first.chapter_uid=='1' and first.preview:find('唯一正文',1,true))
    local saved=assert(Store.get(host,first))
    assert(saved.content=='唯一正文 1\n第二行\tß。' and saved.range=='3-9' and saved.abstract=='原文摘录')
    assert(not saved.apiKey and not saved.cookie and not saved.endpoint)
    assert(Store.add(host,account,{book_id='42',review_id='review-1',content='changed'}).token==first.token)
    assert(Store.get(host,first).content==saved.content)
    assert(add(1,'CB_abc').token~=first.token)
    local file=assert(io.open(home..'/token','w'));assert(file:write(first.token));assert(file:close())
    local db=sqlite.open(path,'ro')
    assert(db:rowexec('SELECT count(*) FROM favorite_thought')==19)
    assert(db:rowexec('SELECT count(*) FROM favorite_thought_text')==19)
    db:close()
elseif stage=='mutate' then
    local first=assert(Store.peek(host,account,'42','review-1'))
    local file=assert(io.open(home..'/token','r'));assert(first.token==file:read('*a'));assert(file:close())
    local page=assert(Store.list(host,account,{limit=8,book_id='42'}))
    assert(#page.rows==8 and page.rows[1].review_id=='review-18' and page.next_after==page.rows[8].id)
    assert(not page.rows[1].content and not page.rows[1].abstract and not page.rows[1].range)
    assert(add(19))
    local next_page=assert(Store.list(host,account,{after=page.next_after,limit=8,book_id='42'}))
    assert(#next_page.rows==8 and next_page.rows[1].review_id=='review-10')
    local last=assert(Store.list(host,account,{after=next_page.next_after,limit=8,book_id='42'}))
    assert(#last.rows==2 and last.rows[2].review_id=='review-1' and not last.next_after)
    local found=assert(Store.list(host,account,{query='alice 第二行 原文摘录 第一章 唯一正文',limit=32}))
    assert(#found.rows==20 and not found.next_after)
    assert(#Store.list(host,account,{query='%_'}).rows==0)
    account='beta'
    assert(not Store.find(host,account,'42','review-1') and #Store.list(host,account).rows==0)
    reason('stale',Store.remove(host,first))
    local beta=assert(add(1));account='alpha'
    reason('stale',Store.get(host,beta))
    local db=sqlite.open(path);db:exec('BEGIN IMMEDIATE')
    reason('storage',Store.remove(host,first))
    db:exec('ROLLBACK')
    db:rowexec([[CREATE TRIGGER fail_text BEFORE INSERT ON favorite_thought_text
        BEGIN SELECT RAISE(FAIL,'interrupted'); END]])
    reason('storage',add(99))
    assert(not Store.peek(host,account,'42','review-99'))
    db:exec('DROP TRIGGER fail_text')
    assert(Store.get(host,first) and Store.remove(host,first))
    assert(not Store.find(host,account,'42','review-1') and add(1).token~=first.token)
    reason('stale',Store.remove(host,first))
    reason('stale',Store.get(host,first))
    Store.LIMIT=20
    reason('full',add(21))
    assert(add(1) and #Store.list(host,account,{limit=32}).rows==20)
    Store.LIMIT,Store.BYTE_LIMIT=2000,8
    reason('full',add(22))
    assert(db:rowexec('SELECT count(*) FROM favorite_thought')==21)
    assert(db:rowexec('SELECT count(*) FROM favorite_thought_text')==21)
    db:close()
else
    assert(stage=='reopen')
    assert(Store.find(host,account,'CB_abc','review-1').content=='唯一正文 1\n第二行\tß。')
    account='beta';assert(#Store.list(host,account).rows==1 and add(1))
    assert(Store.remove(host,assert(Store.find(host,account,'42','review-1'))))
    account='alpha';assert(#Store.list(host,account,{limit=32}).rows==20)
end
print('PASS: offline thought favorites '..stage..' in real SQLite')
