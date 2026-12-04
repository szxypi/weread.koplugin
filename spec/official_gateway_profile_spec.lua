package.path='./?.lua;./?/init.lua;'..package.path
package.preload.datastorage=function() return {} end
package.preload.luasettings=function() return {} end

local Discovery=require('weread.lib.discovery_source')
local LibraryDB=require('weread.lib.library_db')
local NetworkLink=require('weread.lib.network_link')
local Profile=require('weread.lib.official_gateway_profile')
local Shelf=require('weread.lib.shelf_source')
local Statistics=require('weread.lib.statistics_source')
local VolatileShelf=require('weread.lib.volatile_shelf')

local path=os.tmpname()
local key='wrk-xxxxxxxx-existing-'..path:match('[^/]+$'):gsub('%W','_')
local key_reads=0
local settings={settings_file=path,data_dir=path:match('^(.+)/') or '/tmp'}
function settings:get(name,default)
    if name=='api_key' then key_reads=key_reads+1;return key end
    if name=='account' then return {user_vid='123'} end
    if name=='shelf' then return {source='native'} end
    if name=='cookies' then error('paused source read the Web cookie jar') end
    return default
end
function settings:get_auth_scope()
    error('paused source read legacy account authorization')
end
local calls=0
local function network()
    calls=calls+1
    error('protected request reached the network')
end
local client={settings=settings,request=network,get_web_shelf=network,get_public_book_search=network,
    get_gateway_shelf=network,get_gateway_discovery=network,get_gateway_read_stats=network}

local shelf_file
local function verify()
    local db=LibraryDB:new(settings)
    local host={settings=settings,library_db=db,isNetworkLinkAvailable=network}
    local legacy_path=assert(db:databasePath())
    local identity=assert(Profile.identity(settings))
    assert(not identity.key and identity.account:match('^skills%-'))
    assert(Profile.library(host)==db and db:databasePath()==legacy_path,
        'an old key hid the legacy bookshelf when it had no saved Skill database')
    shelf_file=settings.data_dir..'/library-'..identity.account..'.db'
    local file=assert(io.open(shelf_file,'wb'));assert(file:close())
    local saved=Profile.library(host)
    assert(saved~=db and saved:databasePath()==shelf_file and Profile.owns_cache(host,identity.account)
        and not shelf_file:find(key,1,true),'could not recover the existing key-bound cache')

    local before=key_reads
    assert(NetworkLink.protected(host) and not NetworkLink.available(host))
    local ready,reason=Shelf.ready(settings)
    assert(not ready and reason=='live_access_paused')
    assert(not Discovery.capture(settings) and not Statistics.capture(settings))
    for _,request in ipairs({
        {Shelf.fetch,'shelf_source/live_access_paused'},
        {Discovery.fetch,'discovery/live_access_paused',{kind='search',source_kind='public'}},
        {Discovery.fetch,'discovery/live_access_paused',{kind='category'}},
        {Discovery.fetch,'discovery/live_access_paused',{kind='search'},{api_key=key}},
        {Statistics.fetch,'statistics/live_access_paused','monthly',0,{api_key=key}},
    }) do
        local ok,err=pcall(request[1],client,unpack(request,3))
        assert(not ok and err==request[2],tostring(err))
    end
    assert(key_reads==before and calls==0,'paused sources inspected a key or attempted network work')
    assert(not VolatileShelf.remember(host,{books={},archives={}},{_official_profile=identity.account}),
        'a new live shelf entered protected mode')
    assert(not Profile.book_link({readerLink='https://weread.qq.com.example.invalid/reader'}),
        'official reader link accepted a lookalike host')

    local original_key=key
    key='wrk-xxxxxxxx-other-cache'
    assert(saved:databasePath()==nil and Profile.library(host)==db,
        'a different key reused the prior cache')
    key=original_key
    assert(Profile.library(host):databasePath()==shelf_file,'returning to a key lost its existing cache partition')
    key=''
    assert(Profile.library(host)==db and db:databasePath()==legacy_path and not Shelf.ready(settings),
        'clearing the old key hid the original library or enabled access')
end

local ok,err=pcall(verify)
if shelf_file then os.remove(shelf_file) end
os.remove(path)
assert(ok,err)
print('PASS protected production source admission and offline Skill/legacy partition recovery')
