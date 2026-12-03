-- Fresh KOReader process: choose a saved chapter without credentials or network.
require('jit').off();require('ffi').log=function() end;require('setupkoenv')
assert(os.getenv('WEREAD_SYNTHETIC')=='1')
package.path=(os.getenv('WEREAD_TEST_NATIVE_DIRECT_PLUGIN') or assert(arg[1]))..'/?.lua;'..package.path
assert(dofile(arg[1]..'/spec/koreader/offline_network_guard.lua')())
G_reader_settings=require('luasettings'):wrap({});G_defaults=require('luadefaults'):open()
local Device=require('device');require('document/canvascontext'):init(Device)
local UI=require('ui/uimanager');local socket=require('socket');local home=assert(os.getenv('KO_HOME'))
local test=assert(arg[2]);local path=assert(arg[3])
local foreign=test=='other' or test=='other-missing-index' or test=='index-reader-foreign'
local scope={vid=foreign and '87654321' or '12345678',epoch=1}
local settings={data_dir=home,cache_dir=home,get=function(_,_,default) return default end,
    get_auth_scope=function() return scope end,auth_scope_matches=function(_,value) return value==scope end}
local Access=require('weread.lib.native_read_access')
Access.capture=function() return nil end
local client=require('weread.lib.client'):new(settings)
client.request=function() error('offline lookup attempted a network request') end
local Cache=require('weread.lib.native_direct_cache')
local json=require('json')
if test=='corrupt-index-retry' or test=='corrupt-index-concurrent' then
    local slot=assert(path:match('^(.*)/[^/]+$'))
    local index=slot..'/entry.txt'
    local staged=false
    local rename=os.rename
    local function find()
        return Cache.list(settings,scope.vid,'42',function() return true end)
    end
    if test=='corrupt-index-retry' then
        rawset(os,'rename',function(src,dst,...)
            if dst==index then staged=true;return nil,'synthetic index replacement failure' end
            return rename(src,dst,...)
        end)
        assert(#assert(find())==0 and staged,'index publication did not exercise the simulated failure')
        rawset(os,'rename',rename)
        assert(#assert(find())==1,'the damaged index could not be recovered after retry')
    else
        local util=require('ffi/util')
        local sync=util.fsyncDirectory
        util.fsyncDirectory=function(dir,...)
            if dir==slot and not staged then
                local backup=io.open(slot..'/entry-corrupt-1.txt','rb')
                if backup then
                    assert(backup:close())
                    staged=true
                    local file=assert(io.open(index..'.transfer','wb'))
                    assert(file:write('changed during staging\n') and file:close())
                    assert(rename(index..'.transfer',index))
                end
            end
            return sync(dir,...)
        end
        assert(#assert(find())==0 and staged,'a stale repair replaced a competing index')
        util.fsyncDirectory=sync
    end
    print('WEREAD_DIRECT_CACHED_UI='..json.encode{ok=true,case=test,network_blocked=true})
    return
end
if test:match('^index%-') then
    assert(dofile(arg[1]..'/spec/koreader/native_direct_index_shelf_case.lua')(home,path,test,scope.vid))
    print('WEREAD_DIRECT_CACHED_UI='..json.encode{ok=true,case=test,network_blocked=true})
    return
end
local recent_path=home..'/synthetic-native-index-recent.json'
if test=='capture-index-recent' then
    local entry=assert(Cache.identify(settings,scope.vid,path,function() return true end))
    local current=os.time()
    local file=assert(io.open(recent_path,'wb'))
    assert(file:write(json.encode{book_id=entry.book_id,home_recent_at=current,
        home_recent_account=require('weread.lib.crypto').sha256_hex('weread-library:'..scope.vid):sub(1,20),
        native_home_resume={at=current,entry=entry}}) and file:close())
    print('WEREAD_DIRECT_CACHED_UI='..json.encode{ok=true,case=test,network_blocked=true})
    return
elseif test=='legacy-index-recent' or test=='legacy-index-wrong-account' then
    local file=assert(io.open(recent_path,'rb'))
    local record=json.decode(assert(file:read('*a')));assert(file:close())
    if test=='legacy-index-wrong-account' then record.home_recent_account=string.rep('0',20) end
    settings.get_book=function(_,id) if id==record.book_id then return record end end
elseif test=='missing-index-library' then
    local rows,complete=Cache.list_books(settings,scope.vid,nil,function() return true end)
    assert(complete and #rows==1 and rows[1].book_id=='42','Downloaded books did not recover the missing index')
end
local Common=require('weread.ui.common')
local host={settings=settings,client=client,discovery_epoch=1,_reader_session_gen=1,
    library_db={accountKey=function() return scope.vid end},ui={},isNetworkConnected=function() return false end,
    showBusy=Common.showBusy,closeBusy=Common.closeBusy,refreshUI=function() end,
    showInfo=function(self,message) self.message=message end,showOffline=function() error('unexpected offline error') end,
    showInputDialog=Common.showInputDialog,showList=Common.showList,showBookMenu=require('weread.ui.library').showBookMenu,
    getFullBookCachePath=function() return home..'/missing.epub' end,bookRecordHasDownload=function() return false end,
    safeCallback=function(_,_,callback) return callback end,openFile=function(self,file) self.opened=file end}
local function wait(predicate)
    local deadline=socket.gettime()+90
    while not predicate() do
        assert(socket.gettime()<deadline,'offline chapter UI timeout')
        UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
    end
end
host:showBookMenu({book_id='42',title='Synthetic native book',author='Fixture',chapters={}})
Access.capture=function() error('offline lookup requested credentials') end
local detail=assert(host._book_detail_view);local action
local tr=require('weread.lib.plugin_util').tr
local damage_message=tr('The saved E-Ink chapter is damaged or has changed. The file was kept.')
local label=test=='normal' and 'Read E-Ink chapter' or 'Read saved E-Ink chapter'
for _,button in ipairs(detail._action_buttons) do if button.text==tr(label) then action=button end end
assert(action and action.enabled~=false);action.callback()
wait(function() return host.message or host._native_direct_reading and host._native_direct_reading.menu end)
if test=='other' or test=='bad-entry' or test=='other-missing-index' or test=='missing-index-bad-recovery'
    or test=='missing-index-bad-receipt' or test=='missing-index-bad-archive'
    or test=='legacy-index-no-proof' or test=='legacy-index-wrong-account' then
    assert(host.message==tr('No usable saved E-Ink chapters for this book and account. Existing files are kept.') and not host.opened)
else
    local ctx=assert(host._native_direct_reading)
    local menu=assert(ctx.menu)
    if arg[4] then
        local marker=arg[4]=='1' and tr('%1 images unavailable'):gsub('%%1','1') or tr('No missing images')
        for _,item in ipairs(menu.item_table) do assert(item.text:find(marker,1,true),'missing image state not shown') end
    end
    if test=='copies' then
        assert(#menu.item_table==2 and menu.item_table[1].text~=menu.item_table[2].text)
        local first,second=menu.item_table[1].text,menu.item_table[2].text
        assert(menu.title_bar.left_button).callback()
        local search=assert(menu._shelf_popup)
        search:setInputText(assert(first:match('^(.-)  ·  ')));search.buttons[1][2].callback()
        assert(#menu.item_table==2 and menu.item_table[1].chapter_index==1 and menu.item_table[2].chapter_index==2)
        assert(menu.item_table[1].text:sub(-#first)==first and menu.item_table[2].text:sub(-#second)==second,
            'filter changed the saved copy labels')
        local items,subtitle,page=menu.item_table,menu.subtitle,menu.page
        menu:onMenuSelect(items[1])
        wait(function() return host.opened or host.message end)
        assert(not host.opened and host.message==damage_message and not host.busy_message)
        assert(ctx.menu==menu and menu.item_table==items and menu.subtitle==subtitle and menu.page==page,
            'failed copy lost the active filtered chapter list')
        assert(items[1].select_enabled==false and items[1].mandatory==tr('Unavailable offline'),
            'failed native copy remained selectable')
        host.message=nil
        menu:onMenuSelect(items[1])
        assert(not host.message and not host._native_direct_worker.job,'disabled native copy was checked again')
        assert(menu.title_bar.left_button).callback()
        assert(menu._shelf_popup).buttons[1][1].callback()
        assert(menu.item_table[1].select_enabled==false and menu.item_table[2].select_enabled,
            'clearing a filter did not keep the unavailable status on the failed copy only')
    else assert(#menu.item_table==1) end
    if test=='damage' then local file=assert(io.open(path,'ab'));assert(file:write('corrupt'));assert(file:close()) end
    if test=='switch' then scope={vid='87654321',epoch=2} end
    if test=='cancel' then
        menu:onMenuSelect(menu.item_table[1])
        assert(host._native_direct_worker.job,'file check did not start')
        assert(host.busy_message):onTapClose()
        assert(not host.opened and not host.busy_message and not host._native_direct_worker.job
            and host._native_direct_reading==ctx and ctx.menu==menu,'cancel did not restore the saved list')
    end
    if test=='replaced' then
        local worker=host._native_direct_worker
        local start=worker.start
        worker.start=function(self,task,done,...)
            return start(self,task,function(value)
                assert(value.path==path and value.open_snapshot,'worker did not verify the original EPUB')
                local file=assert(io.open(path,'rb'));local bytes=assert(file:read('*a'));assert(file:close())
                local replacement=assert(io.open(path..'.replacement','wb'))
                assert(replacement:write(bytes));assert(replacement:close())
                assert(os.rename(path..'.replacement',path))
                done(value)
            end,...)
        end
    end
    menu:onMenuSelect(menu.item_table[test=='copies' and 2 or 1])
    if test=='switch' then
        assert(not host.opened and not host._native_direct_worker.job)
    else
        wait(function() return host.opened or host.message end)
        if test=='damage' or test=='bad-receipt' or test=='replaced' then
            assert(not host.opened and host.message==damage_message and ctx.menu==menu and not host.busy_message)
            assert(menu.item_table[1].select_enabled==false and menu.item_table[1].mandatory==tr('Unavailable offline'),
                'damaged native chapter remained selectable')
            assert(require('libs/libkoreader-lfs').attributes(path))
        else assert(host.opened==path and not host._native_direct_reading and not host.busy_message) end
    end
end
print('WEREAD_DIRECT_CACHED_UI='..require('json').encode{ok=true,case=test,network_blocked=true})
