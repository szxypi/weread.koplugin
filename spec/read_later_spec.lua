-- Validate the public API before touching storage; require real SQLite in the runtime probe.
package.path = './?.lua;'..package.path
local S = require('weread.lib.read_later')
local mode, errno, reads = nil, 2, 0
package.preload['libs/libkoreader-lfs'] = function()
    return {symlinkattributes=function(path,field)
        assert(path == '/local/read-later.sqlite3' and field == 'mode')
        reads = reads + 1
        return mode,nil,errno
    end}
end
local host = {settings={data_dir='/local'},library_db={accountKey=function() return 'a' end}}
local function error_is(reason, value, actual)
    assert(not value and actual == reason, tostring(actual))
end
assert(S.account(host)=='a' and #assert(S.list(host))==0 and reads==1)
assert(not S.find_book(host,'a',{bookId=12}))
assert(not S.find_device(host,'/books/一.EPUB'))
local before = reads
error_is('invalid',S.find_book(host,nil,'12'))
error_is('invalid',S.find_book(host,'a',{bookId=12,book_id=13}))
error_is('invalid',S.find_book(host,'a','../other'))
error_is('invalid',S.find_book(host,'a','00042'))
error_is('stale',S.add_book(host,'a',{bookId=12,title='A',_official_profile='b'}))
error_is('stale',S.find_book(host,'b','12'))
error_is('invalid',S.find_device(host,'relative.epub'))
error_is('invalid',S.add_device(host,{path='/books/一.epub',title='一'}))
error_is('invalid',S.add_book(host,'a',{bookId=12,title=''}))
error_is('invalid',S.add_book(host,'a',{bookId=12,title='\0',author='x'}))
error_is('invalid',S.add_book(host,'a',{bookId=12,title='A',author={}}))
error_is('stale',S.remove(host,{kind='device',path='/books/一.EPUB'}))
assert(not S.contains(host,{kind='book',book_id='12'}))
assert(not S.device_stamp(host,{kind='book',book_id='12'}))
assert(reads==before)
mode,errno='link',nil
error_is('storage',S.list(host))
mode,errno=nil,13
error_is('storage',S.find_book(host,'a','12'))
host.library_db.forOfficialProfile=function() return {accountKey=function() return 'official' end} end
assert(S.account(host)=='official')
error_is('stale',S.add_book(host,'a',{bookId=12,title='A'}))
print('PASS: read-later identity, scope and read failure handling')
