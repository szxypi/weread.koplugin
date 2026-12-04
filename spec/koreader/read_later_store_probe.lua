-- Run seed, mutate and reopen in three KOReader processes with one temporary KO_HOME.
require('setupkoenv')
local profile = assert(os.getenv('KO_HOME'))
local source = assert(arg[1])
local stage = assert(arg[2])
package.path = source..'/?.lua;'..package.path
G_defaults = require('luadefaults'):open()
G_reader_settings = require('luasettings'):open(profile..'/settings.reader.lua')
require('document/canvascontext'):init(require('device'))
local Store = require('weread.lib.read_later')
local Recent = require('weread.lib.device_epub_recent')
local File = require('weread.ui.cached_chapter_open')
local settings = {data_dir=profile}
local account = 'alpha'
local host = {settings=settings,library_db={accountKey=function() return account end}}
local sqlite = require('lua-ljsqlite3/init')
local path = profile..'/saved.epub'
local function write_file(name, text)
    local f = assert(io.open(name,'wb'))
    assert(f:write(text))
    assert(f:close())
end
local function add(id,title) return Store.add_book(host,account,{bookId=id,title=title,author='Author'}) end
local function reason(want, result, actual) assert(result == nil and actual == want, actual) end
if stage == 'seed' then
    assert(#Store.list(host)==0)
    local first = assert(add(42,'Alpha title'))
    assert(Store.contains(host,first) and #first.token==32)
    assert(add('42','Another title').token==first.token and #Store.list(host)==1)
    account='beta'
    assert(not Store.contains(host,first) and not Store.find_book(host,account,'42') and #Store.list(host)==0)
    local second = assert(add(42,'Beta title'))
    assert(first.token~=second.token and Store.list(host)[1].title=='Beta title')
    account=nil
    write_file(path,'Original file')
    local document = {file=path}
    host.ui={document=document,doc_props={title='Device title'}}
    host._device_epub_document=document
    Recent.remember(host,path,assert(File.stamp(path)))
    local history=assert(Recent.list(host)[1])
    local device = assert(Store.add_device(host,history))
    assert(Store.add_device(host,history).token==device.token)
    assert(Recent.forget_entry(host,history) and #Recent.list(host)==0 and Store.device_stamp(host,device))
    assert(#Store.list(host)==1 and Store.list(host)[1].kind=='device')
    account='alpha'
    local rows=assert(Store.list(host))
    assert(#rows==2 and rows[1].kind=='device' and rows[2].title=='Alpha title')
    write_file(profile..'/alpha-token', first.token)
elseif stage == 'mutate' then
    local first=assert(Store.find_book(host,account,'42'))
    local token=assert(io.open(profile..'/alpha-token','rb'))
    assert(first.token==token:read('*a') and token:close())
    local device=assert(Store.find_device(host,path))
    assert(#Recent.list(host)==0 and Store.device_stamp(host,device))
    write_file(path,'Replaced file')
    assert(Store.contains(host,device) and not Store.device_stamp(host,device))
    local lock=sqlite.open(profile..'/read-later.sqlite3')
    lock:exec('BEGIN IMMEDIATE')
    reason('storage',Store.remove(host,first))
    lock:exec('ROLLBACK');lock:close()
    assert(Store.contains(host,first) and Store.remove(host,first))
    local fresh=assert(add(42,'Alpha re-added'))
    assert(fresh.token~=first.token)
    reason('stale',Store.remove(host,first))
    assert(not Store.contains(host,first) and Store.contains(host,fresh))
    for n=1,Store.LIMIT-1 do assert(add('b'..n, 'Book '..n)) end
    reason('full',add('no-room','Full'))
    assert(#Store.list(host)==Store.LIMIT+1 and add(42,'Same').token==fresh.token)
    account='beta'
    assert(#Store.list(host)==2 and Store.find_book(host,account,'42').title=='Beta title')
    assert(Store.remove(host,device))
else
    assert(stage=='reopen' and #Store.list(host)==Store.LIMIT)
    assert(Store.find_book(host,account,42).title=='Alpha re-added')
    account='beta'
    assert(#Store.list(host)==1 and Store.list(host)[1].title=='Beta title')
    account=nil
    assert(#Store.list(host)==0)
end
print('PASS: indexed read-later '..stage..' in real SQLite')
