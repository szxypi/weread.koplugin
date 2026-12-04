-- Fresh KOReader process. Reopen the verified online target and return offline.
require('jit').off();require('ffi').log=function() end;require('setupkoenv')
local source,home=assert(arg[1]),assert(os.getenv('KO_HOME'))
assert(dofile(source..'/spec/koreader/offline_network_guard.lua')())
local json=require('json')
local origin=json.decode(assert(io.stdin:read('*a')))
package.path=home..'/plugins/weread.koplugin/?.lua;'..package.path
G_reader_settings=require('luasettings'):open(home..'/settings.reader.lua')
G_defaults=require('luadefaults'):open()
G_reader_settings:saveSetting('extra_plugin_paths',{home..'/plugins'})
local Device=require('device');require('document/canvascontext'):init(Device)
local Network=require('ui/network/manager')
Network.isConnected=function() return false end
Network.isOnline=Network.isConnected
local Loader=require('pluginloader')
Loader.enabled_plugins,Loader.disabled_plugins,Loader.loaded_plugins={},{},{}
for _,entry in ipairs(Loader:_discover()) do if entry.name=='weread' then Loader:_load{entry} end end
assert(#Loader.enabled_plugins==1)
local ffi=require('ffi')
pcall(ffi.cdef,'void *mmap(void *, unsigned long, int, int, int, long);')
local memory=ffi.C.mmap(nil,4096,3,0x21,-1,0);assert(memory~=ffi.cast('void *',-1))
local requests=ffi.cast('int *',memory);requests[0]=0
require('weread.lib.client').request=function() requests[0]=requests[0]+1;error('search return attempted HTTP') end
local UI=require('ui/uimanager');local Reader=require('apps/reader/readerui')
local socket=require('socket')
local function wait(predicate)
    local deadline=socket.gettime()+45
    while not predicate() do
        UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
        assert(socket.gettime()<deadline,'offline search return timed out')
    end
end
local fixture=dofile(source..'/spec/koreader/online_search_return_fixture.lua')
Reader:showReader(origin.target)
wait(function() return Reader.instance and Reader.instance.weread end)
local destination=Reader.instance
local host=destination.weread
local back=assert(fixture.action(host),'search return was not restored in a fresh offline process')
if origin.pending_book then
    origin.pending_position,origin.pending_reason,origin.pending_owner=fixture.pending(host,origin.pending_book)
end

local archive=origin.path
local original=archive..'.original'
local close=host.closeWeReadUI
local notice
host.showInfo=function(_,message) notice=message end
host.closeWeReadUI=function(active,...)
    close(active,...);active.closeWeReadUI=close
    local file=assert(io.open(archive,'rb'));local bytes=assert(file:read('*a'));assert(file:close())
    assert(os.rename(archive,original))
    local replacement=assert(io.open(archive,'wb'))
    assert(replacement:write(bytes));assert(replacement:close())
end
local target_position=destination.rolling.xpointer
back()
wait(function() return notice or Reader.instance~=destination end)
assert(notice==require('weread.lib.i18n').tr('The original reading position is unavailable or has changed.')
    and Reader.instance==destination and destination.rolling.xpointer==target_position,
    'a late replacement was accepted or moved the reader')
assert(os.rename(original,archive))

back()
wait(function() return Reader.instance and Reader.instance~=destination end)
fixture.returned(Reader.instance,origin)
assert(requests[0]==0)
print('WEREAD_ONLINE_SEARCH_RETURN='..json.encode{reopened=true,replacement_refused=true,requests=tonumber(requests[0])})
