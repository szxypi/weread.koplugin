local Store = require('weread.lib.favorite_thoughts')
local account = 'alpha'
local host = {settings={data_dir='/test'},library_db={accountKey=function() return account end}}
local function reason(expected, value, err)
    assert(value == nil and err == expected, tostring(err))
end
local function projection(fields)
    local row = {book_id='42',review_id='review-a',content='Public note'}
    for key,value in pairs(fields) do row[key]=value end
    return row
end
local missing_errno = 2
package.loaded['libs/libkoreader-lfs'] = {symlinkattributes=function() return nil,'failed',missing_errno end}
assert(Store.account(host)=='alpha')
reason('invalid',Store.add(host,account,projection{isPrivate=1}))
reason('invalid',Store.add(host,account,projection{book_id='../42'}))
reason('invalid',Store.add(host,account,projection{review_id='a b'}))
reason('invalid',Store.add(host,account,projection{content=' '}))
reason('invalid',Store.add(host,account,projection{content='x\0y'}))
reason('invalid',Store.add(host,account,projection{range='1-2'}))
reason('invalid',Store.add(host,account,projection{chapter_uid=1,range='bad'}))
reason('invalid',Store.add(host,account,projection{chapter_uid=2^55}))
reason('invalid',Store.add(host,account,projection{content=string.rep('x',131073)}))
reason('invalid',Store.list(host,account,{limit=33}))
reason('invalid',Store.list(host,account,{query=string.rep('字',55)}))
reason('invalid',Store.list(host,account,{after=1.5}))
reason('invalid',Store.list(host,account,{book_id='../../file'}))
assert(not Store.find(host,account,'CB_abc123','r') and not Store.peek(host,account,'42','r'))
assert(#Store.list(host,account).rows==0)
reason('stale',Store.list(host,'other'))
reason('stale',Store.remove(host,{account=account,book_id='42',review_id='r'}))
missing_errno=13
reason('storage',Store.list(host,account))
reason('storage',Store.peek(host,account,'42','r'))
account=nil
reason('invalid',Store.list(host,account))
print('PASS: local public thought favorites validate projected text, identities, scope and safe reads')
