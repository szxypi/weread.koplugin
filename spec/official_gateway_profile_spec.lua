package.path='./?.lua;./?/init.lua;'..package.path
package.preload.datastorage=function() return {} end
package.preload.luasettings=function() return {} end

local Discovery=require('weread.lib.discovery_source')
local LibraryDB=require('weread.lib.library_db')
local Profile=require('weread.lib.official_gateway_profile')
local Shelf=require('weread.lib.shelf_source')
local VolatileShelf=require('weread.lib.volatile_shelf')

local path=os.tmpname()
local first_key='wrk-xxxxxxxx-first'
local second_key='wrk-xxxxxxxx-second'
local key,account=first_key,{}
local function save(value)
    local file=assert(io.open(path,'w'))
    assert(file:write(('return {api_key=%q,auth_epoch=2}\n'):format(value)))
    assert(file:close())
end
local settings={settings_file=path,data_dir='/tmp/weread-official-test'}
function settings:get(name,default)
    if name=='api_key' then return key end
    if name=='auth_epoch' then return 2 end
    if name=='account' then return account end
    if name=='shelf' then return {source='native'} end
    if name=='cookies' then error('the live profile read the Web cookie jar') end
    return default
end
function settings:get_auth_scope()
    error('the live profile read legacy account authorization')
end
local fallback_attempts,reads=0,0
local function legacy()
    fallback_attempts=fallback_attempts+1
    error('unofficial request')
end
local client={settings=settings,request=legacy,get_web_shelf=legacy,get_public_book_search=legacy}
function client:get_gateway_shelf()
    reads=reads+1
    return {books={{bookId=42,title='Example',readerLink='https://weread.qq.com/web/reader/example',
        version=10,cached_file='/must/not/be/trusted.epub'}},archive={}},200,{}
end

local function verify()
    save(first_key)
    local db=LibraryDB:new(settings)
    local host={settings=settings,library_db=db}
    assert(db:databasePath()==nil,'key only exposed a legacy database')
    local first_db=Profile.library(host)
    local first_path=assert(first_db:databasePath())
    assert(first_db~=db and not first_path:find(first_key,1,true),'cache disclosed key')
    local ready=Shelf.ready(settings)
    assert(ready and Shelf.mode(settings)=='gateway','a key alone cannot open the official shelf')
    local result=Shelf.fetch(client)
    local book=result.books[1]
    assert(result._official_profile==first_db:accountKey() and book._official_profile==first_db:accountKey()
        and book.bookId=='42' and book.readerLink=='https://weread.qq.com/web/reader/example'
        and not book.cached_file and not book._native_version and reads==1 and fallback_attempts==0,
        'shelf did not retain one safe, key-bound result')
    assert(not Profile.book_link({readerLink='https://weread.qq.com.example.invalid/reader'}),
        'official reader link accepted a lookalike host')
    local snapshot={books=result.books,archives=result.archive}
    assert(VolatileShelf.remember(host,snapshot,result) and VolatileShelf.get(host)==snapshot,
        'key-only bookshelf could not survive an unavailable cache')

    account={user_vid='123'}
    local legacy_path=db:databasePath()
    assert(legacy_path~=nil and legacy_path~=first_path and Profile.library(host):databasePath()==first_path,
        'an unrelated legacy account changed the official shelf partition')
    function client:get_gateway_discovery(kind,query,api_key)
        reads=reads+1
        assert(kind=='search' and query.keyword=='Fixture' and api_key==first_key)
        return {results={{scope=17,books={{searchIdx=1,
            bookInfo={bookId='42',title='Fixture',readerLink='https://weread.qq.com/web/reader/example'}}}}},hasMore=0}
    end
    local selected=assert(Discovery.capture(settings))
    local request={kind='search',keyword='Fixture',cursor=0}
    result=Discovery.fetch(client,request,selected)
    assert(result.source_kind=='gateway' and result.books[1].bookId=='42' and reads==2,
        'discovery search depended on a Web login')

    function client:get_gateway_discovery()
        error('discovery/gateway_recoverable',0)
    end
    local passed,error_code=pcall(Discovery.fetch,client,request,selected)
    assert(not passed and error_code=='discovery/gateway_unavailable' and fallback_attempts==0,
        'gateway failure fell back to an unofficial search')

    local get_gateway_shelf=client.get_gateway_shelf
    function client:get_gateway_shelf()
        save(second_key)
        return get_gateway_shelf(self)
    end
    passed,error_code=pcall(Shelf.fetch,client)
    assert(not passed and error_code=='shelf_source/session_changed' and not VolatileShelf.get(host),
        'a completed refresh survived a key replacement on disk')
    assert(not Shelf.ready(settings) and not Discovery.capture(settings),'stale settings can dispatch a Skill request')
    key=second_key
    local second_db=Profile.library(host)
    assert(first_db:databasePath()==nil and second_db:databasePath()~=first_path and db:databasePath()==legacy_path,
        'a different key reused the prior shelf or migrated the legacy database')
    save(first_key)
    key=first_key
    assert(Profile.library(host):databasePath()==first_path,'returning to a key lost the saved shelf partition')
    key=''
    assert(Profile.library(host)==db and db:databasePath()==legacy_path and not Shelf.ready(settings)
        and fallback_attempts==0,'disabling the key hid the existing offline library or reenabled unofficial access')
end

local ok,err=pcall(verify)
os.remove(path)
assert(ok,err)
print('PASS official key-only shelf and search, account isolation, and stale key rejection')
