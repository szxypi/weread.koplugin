-- Packaged plugin widgets and actual background worker, using a synthetic server.
require('jit').off();require('ffi').log=function() end;require('setupkoenv')
assert(os.getenv('WEREAD_SYNTHETIC')=='1')
local home=assert(os.getenv('KO_HOME'));assert(home:match('^/dev/shm/'))
package.path=home..'/plugins/weread.koplugin/?.lua;'..package.path
G_reader_settings=require('luasettings'):wrap({});G_defaults=require('luadefaults'):open()
local Device=require('device');require('document/canvascontext'):init(Device)
local json=require('json');local input=json.decode(assert(io.stdin:read('*a')))
local scope={vid=input.credentials.vid,epoch=1}
local settings={data_dir=home,cache_dir=home,mock_endpoint=input.mock_endpoint,
    get=function(_,_,default) return default end,get_auth_scope=function() return scope end,
    auth_scope_matches=function(_,value) return value==scope end}
local store={read=function() return input.credentials,1,nil,false end}
local Access=require('weread.lib.native_read_access');local capture=Access.capture
Access.capture=function(s,existing) return capture(s,existing or store) end
local UI=require('ui/uimanager');local socket=require('socket')
local Library=require('weread.ui.library')
local function pump(predicate)
    local deadline=socket.gettime()+100
    while not predicate() do
        assert(socket.gettime()<deadline,'native batch timeout')
        UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
    end
end
if input.mode:match('^queue_') then
    dofile(arg[1]..'/spec/koreader/native_direct_queue_case.lua')(home,scope,settings,pump,input)
    print('WEREAD_DIRECT_BATCH='..json.encode{ok=true,mode=input.mode});return
end
if input.mode=='offline_task_range' or input.mode=='offline_task_finish' then
    assert(dofile(assert(arg[1])..'/spec/koreader/offline_network_guard.lua')())
    dofile(arg[1]..'/spec/koreader/native_direct_task_range_case.lua')(
        home,scope,settings,pump,input.mode=='offline_task_finish')
    print('WEREAD_DIRECT_BATCH='..json.encode{ok=true,mode=input.mode,network_blocked=true});os.exit(0)
end
if input.mode=='offline_saved_search' then
    assert(dofile(assert(arg[1])..'/spec/koreader/offline_network_guard.lua')())
    local Cache=require('weread.lib.native_direct_cache')
    local Crypto=require('weread.lib.crypto')
    local Common=require('weread.ui.common')
    local Reading=require('weread.ui.native_direct_reading')
    local Util=require('weread.lib.plugin_util')
    local tr,T=Util.tr,Util.T
    local id,first_uid,second_uid='76','90071992547409930','90071992547409931'
    local catalog=Crypto.sha256_hex('saved search without catalog order')
    local book={book_id=id,title='Synthetic saved book',author='Fixture'}
    local function current() return true end
    local function publish(uid,title,body)
        local chapter={chapterUid=uid,title=title}
        local raw='<html><body><p>'..body..'</p></body></html>'
        return assert(Cache.publish(settings,scope.vid,book,chapter,{
            book_id=id,chapter_uid=uid,book_version=1,missing_images=0,catalog_sha256=catalog,
            reading_catalog_sha256=catalog,source_sha256=Crypto.sha256_hex(raw),source_raw=raw,
            source_channel='eink',coordinate_source_authoritative=false,xhtml=raw,css='',assets={},
        },current))
    end
    local first=publish(first_uid,'Repeated title','First saved copy')
    local first_copy=publish(first_uid,'Repeated title','Separate saved copy')
    local second=publish(second_uid,'Repeated title','Separate chapter with the same title')
    publish('97','Unique title','Standalone saved chapter')
    local rows=assert(Cache.list(settings,scope.vid,id,current))
    assert(#rows==4 and first.path~=first_copy.path)
    for _,row in ipairs(rows) do assert(not row.catalog_order) end
    settings.get=function(_,key,default) if key=='account' then return {user_vid=scope.vid} end return default end
    local host={settings=settings,client=require('weread.lib.client'):new(settings),_book_detail_view={},
        showBusy=Common.showBusy,closeBusy=Common.closeBusy,showList=Common.showList,refreshUI=function() end,
        showInputDialog=Common.showInputDialog,showInfo=function(self,message) self.notice=message end,
        isNetworkConnected=function() return false end,openFile=function(self,path) self.opened=path end}
    G_reader_settings:saveSetting('items_per_page',1)
    assert(Reading.start(host,book,host._book_detail_view,{cached=true}))
    pump(function() return host.notice or host._native_direct_reading and host._native_direct_reading.menu end)
    local menu=assert(host._native_direct_reading.menu,host.notice)
    assert(menu.title==tr('Saved E-Ink chapters') and menu.title_bar.left_icon=='appbar.search')
    assert(menu.item_table[4].text:find('Unique title',1,true)
        and not menu.item_table[4].text:find(T(tr('Chapter ID %1'),'97'),1,true),'unique title got an ID label')
    menu:onGotoPage(3)
    local previous_page=menu.page
    local previous=menu.item_table[3]
    local function search(query)
        menu:onLeftButtonTap()
        local dialog=assert(menu._shelf_popup)
        if query=='' then dialog.buttons[1][1].callback()
        else dialog:setInputText(query);dialog.buttons[1][2].callback() end
        assert(not menu._shelf_popup)
    end
    search('ＴＩＴＬＥ repeated')
    assert(#menu.item_table==3 and menu.page==1 and menu.subtitle:find('ＴＩＴＬＥ repeated',1,true))
    local first_id,second_id=T(tr('Chapter ID %1'),first_uid),T(tr('Chapter ID %1'),second_uid)
    assert(menu.item_table[1].text:find(first_id,1,true) and menu.item_table[2].text:find(first_id,1,true)
        and menu.item_table[3].text:find(second_id,1,true),'the unnumbered, same-title chapters are indistinguishable')
    assert(menu.item_table[1].text:find(T(tr('Copy %1'),'1'),1,true)
        and menu.item_table[2].text:find(T(tr('Copy %1'),'2'),1,true),'the copies lost their individual labels')
    menu:onMenuChoice(previous)
    assert(not host.opened and not host._native_direct_worker.job,'a stale search row opened a copy')
    search('Title unavailable in this list')
    assert(#menu.item_table==1 and menu.item_table[1].text==tr('No matching chapters.')
        and menu.item_table[1].select_enabled==false)
    search('')
    assert(menu.page==previous_page and #menu.item_table==4,'clearing the filter lost the previous page')
    search(second_uid)
    assert(#menu.item_table==1 and menu.item_table[1].text:find(second_id,1,true))
    local file=assert(io.open(second.path,'ab'));assert(file:write('deliberate fixture corruption'));assert(file:close())
    menu:onMenuSelect(menu.item_table[1])
    pump(function() return host.notice or host.opened end)
    assert(not host.opened and host.notice==tr('The saved E-Ink chapter is damaged or has changed. The file was kept.'))
    assert(require('libs/libkoreader-lfs').attributes(second.path,'mode')=='file','the failed selection removed its file')
    host.notice=nil
    search('Repeated title')
    local function path_for_row(index)
        return assert(Cache.open(settings,scope.vid,id,rows[index],current)).path
    end
    local target=path_for_row(2)
    assert(target==first.path or target==first_copy.path)
    menu:onGotoPage(2);menu:onMenuSelect(menu.item_table[2])
    pump(function() return host.notice or host.opened end)
    assert(host.opened==target,'filtered selection opened the wrong saved copy')
    print('WEREAD_DIRECT_BATCH='..json.encode{ok=true,mode=input.mode,network_blocked=true});os.exit(0)
end
if input.mode=='publication_sync' then
    assert(dofile(assert(arg[1])..'/spec/koreader/offline_network_guard.lua')())
    local cache,crypto=require('weread.lib.native_direct_cache'),require('weread.lib.crypto')
    local lfs,util=require('libs/libkoreader-lfs'),require('ffi/util')
    local id,uid='73','37'
    local digest=crypto.sha256_hex('synthetic catalog')
    local raw='<html><body><p>Synthetic saved chapter.</p></body></html>'
    local book={book_id=id,title='Synthetic',author='Fixture'}
    local chapter={chapterUid=uid,title='Fixture chapter',chapterIdx=1,catalog_order=1,catalog_count=1}
    local content={book_id=id,chapter_uid=uid,book_version=1,missing_images=0,
        catalog_sha256=digest,reading_catalog_sha256=digest,source_sha256=crypto.sha256_hex(raw),source_raw=raw,
        source_channel='eink',coordinate_source_authoritative=false,xhtml=raw,css='',assets={}}
    local function current() return true end
    local function publish() return cache.publish(settings,scope.vid,book,chapter,content,current) end
    local open,flush_file,flush_directory=io.open,util.fsyncOpenedFile,util.fsyncDirectory
    local files,synced,directories={},{},{}
    local stopped,ordered
    rawset(io,'open',function(path,mode)
        local fd,err,code=open(path,mode)
        if fd then files[fd]=path end
        return fd,err,code
    end)
    util.fsyncOpenedFile=function(file,...)
        local ok=flush_file(file,...)
        if ok and files[file] then synced[files[file]]=true end
        return ok
    end
    util.fsyncDirectory=function(dir)
        if lfs.symlinkattributes(dir..'/entry.txt','mode')=='file' then
            stopped=dir
            local archive=dir..'/wr-chapter-'..crypto.sha256_hex(id..'\0'..uid)..'.epub'
            ordered=synced[archive] and synced[dir..'/receipt.txt.part'] and synced[dir..'/catalog.txt.part']
                and synced[dir..'/entry.txt.part'] and directories[dir] and directories[dir:match('^(.*)/')]
                and directories[home..'/native-reader-v1'] and directories[home]
            return false
        end
        local ok=flush_directory(dir)
        if ok then directories[dir]=true end
        return ok
    end
    local saved,reason=publish()
    rawset(io,'open',open);util.fsyncOpenedFile,util.fsyncDirectory=flush_file,flush_directory
    assert(not saved and reason=='storage' and stopped and ordered,'archive and sidecars were not synchronized in order')
    assert(not lfs.symlinkattributes(stopped..'/entry.txt') and #assert(cache.list(settings,scope.vid,id,current))==0,
        'an unfinished chapter was exposed after the failure')
    local recovered=assert(publish())
    assert(recovered.reused and recovered.path:match('^(.*)/')==stopped,'the same verified EPUB was not reused on retry')
    local rows=assert(cache.list(settings,scope.vid,id,current))
    assert(#rows==1 and rows[1].catalog_sha256==digest and cache.open(settings,scope.vid,id,rows[1],current))
    assert(cache.read_raw_source(recovered.path,rows[1])==raw,'the offline source for notes was lost')
    print('WEREAD_DIRECT_BATCH='..json.encode{ok=true,mode=input.mode,network_blocked=true});os.exit(0)
end
if input.mode=='cleanup_ui_cancel' or input.mode=='cleanup_ui_stale' or input.mode=='cleanup_ui_run'
    or input.mode=='cleanup_ui_cancel_during'
    or input.mode=='cleanup_ui_pending' or input.mode=='cleanup_ui_active' or input.mode=='cleanup_ui_corrupt' then
    assert(dofile(assert(arg[1])..'/spec/koreader/offline_network_guard.lua')())
    local cache=require('weread.lib.native_direct_cache')
    local book={book_id='42',title='Synthetic',author='Fixture',chapters={}}
    settings=require('weread.lib.settings'):new()
    settings.data_dir=home;settings.cache_dir=home..'/book-cache'
    assert(require('util').makePath(settings.cache_dir))
    settings:set('account',{user_vid='12345678',name='Synthetic',login_method='qr'})
    settings:set('cookies',{wr_vid='12345678',wr_skey='synthetic'})
    settings:set('books',{['42']=book});settings:flush()
    scope=assert(settings:get_auth_scope())
    local client=require('weread.lib.client'):new(settings)
    local library=require('weread.lib.library_db'):new(settings)
    local coverage=require('weread.lib.readtime_coverage'):new(home);assert(coverage:initialize())
    local host={settings=settings,client=client,library_db=library,readtime_coverage=coverage,
        offline_time={store=require('weread.lib.offline_time_store'):new(home)},ui={},
        discovery_epoch=1,_reader_session_gen=1,isNetworkConnected=function() return true end,
        showBusy=function(self,label,cancel)
            self.busy_message=require('ui/widget/infomessage'):new{text=label,callback=cancel};UI:show(self.busy_message)
        end,
        closeBusy=function(self) UI:close(self.busy_message);self.busy_message=nil end,
        showInfo=function(self,message) self.message=message end,
        showList=require('weread.ui.common').showList,showBookMenu=Library.showBookMenu,
        cancelSavedChapterLoad=Library.cancelSavedChapterLoad,
        getFullBookCachePath=function() return home..'/missing.epub' end,bookRecordHasDownload=function() return false end,
        safeCallback=function(_,_,callback) return callback end,refreshShelfCacheIndicators=function() end,
        cancelBookMetadata=function() end,cancelBookReading=function() end}
    host:showBookMenu(book)
    local action
    for _,button in ipairs(host._book_detail_view._action_buttons) do
        if button.text==require('weread.lib.plugin_util').tr('Clear unused E-Ink chapters') then action=button end
    end
    assert(action,'cleanup action missing')
    local state_path,state_backup
    if input.mode=='cleanup_ui_active' then
        local rows=assert(cache.list(settings,scope.vid,'42',function() return true end))
        host.ui.document={file=assert(cache.open(settings,scope.vid,'42',rows[3],function() return true end)).path}
    elseif input.mode=='cleanup_ui_pending' then
        package.loaded['weread.lib.native_position_store']={new=function() return {read=function() return {phase='pending'} end} end}
    elseif input.mode=='cleanup_ui_corrupt' then
        state_path=assert(settings:get_book('42')).cache_dir..'/.weread-accounts/'..library:accountKey()..'/reading_state.json'
        local state=assert(io.open(state_path,'rb'));state_backup=assert(state:read('*a'));assert(state:close())
        state=assert(io.open(state_path,'wb'));assert(state:write('corrupt'));assert(state:close())
    elseif input.mode=='cleanup_ui_cancel_during' then
        local model=require('weread.lib.native_direct_cleanup');local step=model.step
        model.step=function(...)
            local ok,reason=step(...)
            if ok then
                local hit=assert(io.open(home..'/cleanup-hit','wb'));assert(hit:write('done'));assert(hit:close())
                while true do socket.sleep(.1) end
            end
            return ok,reason
        end
    end
    action.callback()
    if input.mode=='cleanup_ui_active' or input.mode=='cleanup_ui_pending' or input.mode=='cleanup_ui_corrupt' then
        pump(function() return host.message~=nil end)
        assert(not host._native_cleanup and not host.busy_message,'unsafe cleanup was offered')
        assert(#assert(cache.list(settings,scope.vid,'42',function() return true end))==3)
        if state_path then
            local state=assert(io.open(state_path,'wb'));assert(state:write(state_backup));assert(state:close())
        end
        print('WEREAD_DIRECT_BATCH='..json.encode{ok=true,mode=input.mode,network_blocked=true});os.exit(0)
    end
    pump(function() return host._native_cleanup and host._native_cleanup.dialog or host.message end)
    assert(not host.message,host.message)
    local dialog=assert(host._native_cleanup.dialog)
    if input.mode=='cleanup_ui_cancel' then dialog.cancel_callback();UI:close(dialog)
    elseif input.mode=='cleanup_ui_stale' then
        settings:set('account',{user_vid='87654321'});settings:flush()
        dialog.ok_callback();UI:close(dialog)
    elseif input.mode=='cleanup_ui_cancel_during' then
        dialog.ok_callback();UI:close(dialog)
        pump(function() local file=io.open(home..'/cleanup-hit','rb');if file then file:close();return true end end)
        require('weread.ui.native_direct_cleanup').cancel(host)
    else
        dialog.ok_callback();UI:close(dialog)
        pump(function() return host.message~=nil end)
        assert(host.message==require('weread.lib.plugin_util').T(
            require('weread.lib.plugin_util').tr('Cleared %1 unused E-Ink chapters.'),'1'),host.message)
    end
    assert(not host._native_cleanup and not host.busy_message)
    local saved=assert(cache.list(settings,'12345678','42',function() return true end))
    assert(#saved==((input.mode=='cleanup_ui_run' or input.mode=='cleanup_ui_cancel_during') and 2 or 3),
        'unexpected number of saved chapters')
    assert(cache.present(settings,'12345678','42'),'remaining saved chapters lost their indicator')
    print('WEREAD_DIRECT_BATCH='..json.encode{ok=true,mode=input.mode,network_blocked=true});os.exit(0)
end
if input.mode=='cleanup_start' or input.mode=='cleanup_recover' or input.mode=='cleanup_corrupt' then
    assert(dofile(assert(arg[1])..'/spec/koreader/offline_network_guard.lua')())
    local cache=require('weread.lib.native_direct_cache')
    local cleanup=require('weread.lib.native_direct_cleanup')
    local ledger=require('weread.lib.offline_time_store'):new(home)
    local owner=require('weread.lib.native_position_contract').account_key(scope.vid)
    local codec=require('weread.lib.client'):new(settings)
    local current=function() return true end
    local rows=assert(cache.list(settings,scope.vid,'42',current))
    if input.mode=='cleanup_start' then
        assert(#rows==3)
        local first=assert(cache.open(settings,scope.vid,'42',rows[1],current))
        local second=assert(cache.open(settings,scope.vid,'42',rows[2],current))
        local sidecar=require('docsettings'):getSidecarDir(first.path,'doc')
        assert(require('util').makePath(sidecar))
        local note=assert(io.open(sidecar..'/metadata.epub.lua','wb'));assert(note:write('synthetic note'));assert(note:close())
        assert(ledger:begin(owner,{book_id='42',stats_book=1,start_time=100,time_zone='+08:00',
            book_version=second.book_version,file_id=second.file_id,version_source='native_direct'}))
    else assert(#rows==2,'interrupted copy was exposed to the reader') end
    local lease=assert(cache.acquire(settings,scope.vid,'42'))
    local plan=assert(cleanup.scan(settings,scope.vid,'42',owner,codec,current,lease))
    if input.mode=='cleanup_corrupt' then
        assert(#plan.items==0 and plan.protected==3,'corrupt recovery record was trusted')
        lease:release()
        print('WEREAD_DIRECT_BATCH='..json.encode{ok=true,mode=input.mode,network_blocked=true});os.exit(0)
    end
    assert(#plan.items==1 and plan.protected==2,'protected chapters were selected')
    local again=assert(cleanup.scan(settings,scope.vid,'42',owner,codec,current,lease))
    assert(cleanup.same_plan(plan,again),'stable cleanup plan changed')
    if input.mode=='cleanup_start' then
        local item=plan.items[1];assert(not item.staged and item.record.files['catalog.txt'])
        local lfs=require('libs/libkoreader-lfs');local stat=lfs.symlinkattributes
        local target=plan.root..'/'..item.folder..'/wr-chapter-'
            ..require('weread.lib.crypto').sha256_hex('42\0'..item.record.chapter)..'.epub'
        rawset(lfs,'symlinkattributes',function(path,...)
            local attr,err,number=stat(path,...)
            if path==target and type(attr)=='table' then attr.ino=1e18 end
            return attr,err,number
        end)
        local large_inode=assert(cleanup.scan(settings,scope.vid,'42',owner,codec,current,lease))
        rawset(lfs,'symlinkattributes',stat)
        assert(#large_inode.items==1,'large filesystem inode was rejected')
        local pinned=rows[3]
        pinned.file_id=assert(cache.open(settings,scope.vid,'42',pinned,current)).file_id
        local database=require('lua-ljsqlite3/init').open(home..'/library-'..owner..'.db')
        database:exec([[CREATE TABLE native_direct_mark_source (
            cache_key TEXT PRIMARY KEY,book_id TEXT NOT NULL,chapter_uid TEXT NOT NULL,file_id TEXT NOT NULL,
            source_hash TEXT NOT NULL,body TEXT NOT NULL,serial INTEGER NOT NULL)]])
        local statement=database:prepare('INSERT INTO native_direct_mark_source VALUES(?,?,?,?,?,?,?)')
        statement:bind(pinned.key,'42',pinned.chapter_uid,pinned.file_id,pinned.source_sha256,'synthetic',1):step()
        statement:close();database:close()
        local marked=assert(cleanup.scan(settings,scope.vid,'42',owner,codec,current,lease))
        assert(#marked.items==0 and marked.protected==3,'cached mark source was selected')
        assert(not cleanup.step(settings,codec,plan,lease,1,current),'new cached mark source did not invalidate cleanup')
        database=require('lua-ljsqlite3/init').open(home..'/library-'..owner..'.db')
        database:exec('DELETE FROM native_direct_mark_source');database:close()
        -- A retained selection draft protects its chapter even if the
        -- verified raw-source cache has since been evicted.
        database=require('lua-ljsqlite3/init').open(home..'/library-'..owner..'.db')
        database:exec('CREATE TABLE thought_drafts (book_id TEXT,operation TEXT,reference_id TEXT)')
        statement=database:prepare('INSERT INTO thought_drafts VALUES(?,?,?)')
        statement:bind('42','create','selection:'..pinned.chapter_uid..':1-2:'..pinned.source_sha256):step()
        statement:close();database:close()
        local draft_plan=assert(cleanup.scan(settings,scope.vid,'42',owner,codec,current,lease))
        assert(#draft_plan.items==0 and draft_plan.protected==3,'draft chapter was selected after source eviction')
        assert(not cleanup.step(settings,codec,plan,lease,1,current),'new thought draft did not invalidate cleanup')
        database=require('lua-ljsqlite3/init').open(home..'/library-'..owner..'.db')
        database:exec("UPDATE thought_drafts SET reference_id='selection:invalid'");database:close()
        local invalid_draft=assert(cleanup.scan(settings,scope.vid,'42',owner,codec,current,lease))
        assert(#invalid_draft.items==0 and invalid_draft.protected==3,'unverifiable draft allowed cleanup')
        database=require('lua-ljsqlite3/init').open(home..'/library-'..owner..'.db')
        database:exec('DROP TABLE thought_drafts');database:close()
        local library={accountKey=function() return owner end,
            open=function() return require('lua-ljsqlite3/init').open(home..'/library-'..owner..'.db') end}
        assert(require('weread.lib.native_direct_pending').save(library,settings,scope,pinned,'/synthetic.1',current))
        local pending_plan=assert(cleanup.scan(settings,scope.vid,'42',owner,codec,current,lease))
        assert(#pending_plan.items==0 and pending_plan.protected==3,'pending offline page was selected')
        assert(not cleanup.step(settings,codec,plan,lease,1,current),'new offline reminder did not invalidate cleanup')
        database=require('lua-ljsqlite3/init').open(home..'/library-'..owner..'.db')
        database:exec('DELETE FROM native_direct_offline_pending');database:close()
        settings.get_book=function() return {native_home_resume={entry=pinned}} end
        local referenced=assert(cleanup.scan(settings,scope.vid,'42',owner,codec,current,lease))
        assert(#referenced.items==0 and referenced.protected==3,'home resume chapter was selected')
        assert(not cleanup.step(settings,codec,plan,lease,1,current),'new home resume did not invalidate cleanup')
        settings.get_book=function() return {last_local_position={file_id=pinned.file_id}} end
        referenced=assert(cleanup.scan(settings,scope.vid,'42',owner,codec,current,lease))
        assert(#referenced.items==0 and referenced.protected==3,'saved position source was selected')
        settings.get_book=function() return {pending_upload_position={file_id='invalid'}} end
        referenced=assert(cleanup.scan(settings,scope.vid,'42',owner,codec,current,lease))
        assert(#referenced.items==0 and referenced.protected==3,'unverified position source was ignored')
        settings.get_book=function() return {book_id='43'} end
        referenced=assert(cleanup.scan(settings,scope.vid,'42',owner,codec,current,lease))
        assert(#referenced.items==0 and referenced.protected==3,'mismatched book metadata was ignored')
        settings.get_book=nil
        local legacy_dir=home..'/legacy-book';assert(require('libs/libkoreader-lfs').mkdir(legacy_dir))
        local state=assert(io.open(legacy_dir..'/reading_state.json','wb'));assert(state:write('corrupt'));assert(state:close())
        settings.get_book_indexes=function() return {['42']={cache_dir=legacy_dir}} end
        referenced=assert(cleanup.scan(settings,scope.vid,'42',owner,codec,current,lease))
        assert(#referenced.items==0 and referenced.protected==3,'corrupt reading state was ignored')
        assert(os.remove(legacy_dir..'/reading_state.json'));assert(require('libs/libkoreader-lfs').rmdir(legacy_dir))
        settings.get_book_indexes=nil
        local unknown=plan.root..'/'..item.folder..'/unexpected.txt'
        local extra=assert(io.open(unknown,'wb'));assert(extra:write('do not delete'));assert(extra:close())
        local changed=assert(cleanup.scan(settings,scope.vid,'42',owner,codec,current,lease))
        assert(#changed.items==0 and not cleanup.same_plan(plan,changed),'unexpected file did not invalidate preview')
        assert(not cleanup.step(settings,codec,plan,lease,1,current),'stale plan removed files')
        assert(os.remove(unknown))
        local old_remove=os.remove
        rawset(os,'remove',function(path) if path:match('/catalog%.txt$') then return nil end return old_remove(path) end)
        local ok=cleanup.step(settings,codec,plan,lease,1,current)
        rawset(os,'remove',old_remove)
        assert(not ok,'injected interruption did not stop cleanup')
        local dir=plan.root..'/'..item.folder
        assert(require('libs/libkoreader-lfs').symlinkattributes(dir..'/'..cache.RETIRING),'missing recovery record')
        assert(not require('libs/libkoreader-lfs').symlinkattributes(dir..'/wr-chapter-'
            ..require('weread.lib.crypto').sha256_hex('42\0'..item.record.chapter)..'.epub'))
        assert(not cache.open(settings,scope.vid,'42',rows[3],current),'partially cleaned copy was opened')
    else
        assert(plan.items[1].staged,'new process did not find interrupted deletion')
        local ok,why=cleanup.step(settings,codec,plan,lease,1,current)
        assert(ok and why=='done','recovery did not finish')
        assert(not require('libs/libkoreader-lfs').symlinkattributes(plan.root..'/'..plan.items[1].folder))
        assert(#assert(cache.list(settings,scope.vid,'42',current))==2)
    end
    lease:release()
    print('WEREAD_DIRECT_BATCH='..json.encode{ok=true,mode=input.mode,network_blocked=true});os.exit(0)
end
if input.mode=='presence_repair' or input.mode=='presence_unwritable' then
    assert(dofile(assert(arg[1])..'/spec/koreader/offline_network_guard.lua')())
    local cache=require('weread.lib.native_direct_cache')
    local function current() return true end
    assert(not cache.present(settings,scope.vid,'42'),'invalid presence marker was accepted')
    local old_output
    if input.mode=='presence_unwritable' then
        old_output=package.loaded['weread.lib.notes_export_file']
        package.loaded['weread.lib.notes_export_file']={create=function() return nil end}
        local old_limit=cache.MAX_ENTRIES
        cache.MAX_ENTRIES=2
        assert(not cache.present(settings,scope.vid,'42',current),'overfull directory was scanned')
        cache.MAX_ENTRIES=old_limit
        local checks=0
        assert(not cache.present(settings,scope.vid,'42',function()
            checks=checks+1;return checks<2
        end) and not cache.present(settings,scope.vid,'42'),'stale scan returned a hint')
    end
    local open,entry_reads,catalog_reads=io.open,0,0
    rawset(io,'open',function(path,...)
        if path:match('/entry%.txt$') then entry_reads=entry_reads+1 end
        if path:match('/catalog%.txt$') then catalog_reads=catalog_reads+1 end
        return open(path,...)
    end)
    local available=cache.present(settings,scope.vid,'42',current)
    rawset(io,'open',open)
    assert(available and catalog_reads==0,'repair failed or read catalog records')
    if input.mode=='presence_unwritable' then
        assert(entry_reads==1,'repair kept reading entries after finding a valid copy')
        assert(not cache.present(settings,scope.vid,'42'),'failed index write claimed success')
        package.loaded['weread.lib.notes_export_file']=old_output
    end
    local rows=assert(cache.list(settings,scope.vid,'42',current))
    assert(#rows==(input.expected_rows or 3),'listing did not return all saved chapters')
    assert(cache.present(settings,scope.vid,'42',function() error('valid marker started a scan') end),
        'saved chapters did not repair the presence marker')
    local checks=0
    assert(not cache.present(settings,scope.vid,'999999',nil,function() checks=checks+1;return true end) and checks==0,
        'missing directory consulted the marker read guard')
    local marker_reads=0
    rawset(io,'open',function(path,...)
        if path:match('/%.native%-presence%-') then marker_reads=marker_reads+1 end
        return open(path,...)
    end)
    assert(not cache.present(settings,scope.vid,'42',nil,function() checks=checks+1;return false end) and checks==1,
        'existing marker bypassed the read guard')
    assert(marker_reads==0,'denied marker was read before checking authorization')
    assert(cache.present(settings,scope.vid,'42',nil,function() return true end) and marker_reads==1,
        'authorized marker was lost')
    rawset(io,'open',open)
    assert(not cache.present(settings,'87654321','42',current),'presence escaped its account')
    print('WEREAD_DIRECT_BATCH='..json.encode{ok=true,mode=input.mode,network_blocked=true});os.exit(0)
end
if input.mode=='offline' or input.mode=='offline_locked' or input.mode=='offline_partial' or input.mode=='offline_range'
    or input.mode=='offline_retry' then
    assert(dofile(assert(arg[1])..'/spec/koreader/offline_network_guard.lua')())
    local cache=require('weread.lib.native_direct_cache')
    local rows=assert(cache.list(settings,scope.vid,'42',function() return true end))
    local single=input.mode=='offline_partial' or input.mode=='offline_range'
    assert(#rows==(single and 1 or (input.mode=='offline_locked' or input.mode=='offline_retry') and 2 or 3))
    assert(cache.present(settings,scope.vid,'42'),'verified chapters missing shelf presence')
    if input.mode=='offline_partial' then
        local lease=assert(cache.acquire(settings,scope.vid,'42'),'cancelled worker kept the book lease')
        lease:release()
    end
    local seen={};local cache_dir,anchor
    for _,row in ipairs(rows) do
        local saved,checked=cache.open(settings,scope.vid,'42',row,function() return true end,true)
        assert(saved and checked and checked.file_id==saved.file_id and checked.key==row.key and checked.copy==row.copy
            and checked.catalog_sha256==row.catalog_sha256 and checked.catalog_order==row.catalog_order and not row.file_id,
            'opened file did not return its verified identity and catalog')
        if input.without_catalog_records then
            assert(not checked.catalog_sha256 and checked.source_catalog_sha256,'offline outline fixture needs missing chapter records')
            if checked.chapter_uid=='38' then anchor=checked end
        end
        cache_dir=assert(saved.path:match('^(.*)/[^/]+/[^/]+$'))
        local doc=assert(require('document/documentregistry'):openDocument(saved.path))
        assert(doc:loadDocument());doc:setFontFace('Noto Sans');doc:setFontSize(Device.screen:scaleBySize(24));doc:render()
        local hits=assert(doc:findAllText('Chapter '..row.chapter_uid..', synthetic paragraph',false,0,8,false,0))
        assert(hits[1],'saved chapter content did not render');doc:close();seen[row.chapter_uid]=true
    end
    if input.mode=='offline_range' or input.mode=='offline_locked' then
        settings.get=function(_,key,default) if key=='account' then return {user_vid=scope.vid} end return default end
        local common=require('weread.ui.common')
        local host={settings=settings,client=require('weread.lib.client'):new(settings),
            library_db=require('weread.lib.library_db'):new(settings),_book_detail_view={},
            showBusy=common.showBusy,closeBusy=common.closeBusy,showList=common.showList,
            refreshUI=function() end,
            showInfo=function(_,message) error(message) end,
            isNetworkConnected=function() error('offline catalog checked the network') end,
            openFile=function(self,path) self.opened=path end}
        local reading=require('weread.ui.native_direct_reading')
        G_reader_settings:saveSetting('items_per_page',1)
        if input.without_catalog_records then
            assert(reading.start(host,{book_id='42',title='Synthetic'},host._book_detail_view,{cached=true}))
            pump(function() return host._native_direct_reading and host._native_direct_reading.menu end)
            local saved=assert(host._native_direct_reading.menu)
            assert(saved.page==1 and saved.item_table[1].bold and saved.item_table[2].indent,
                'the saved list could not recover its outline without a current copy')
            reading.cancel(host)
        end
        assert(reading.start(host,{book_id='42',title='Synthetic'},host._book_detail_view,{cached=true,anchor=anchor}))
        pump(function() return host._native_direct_reading and host._native_direct_reading.menu end)
        local menu=assert(host._native_direct_reading.menu)
        local child=menu.item_table[#rows]
        assert(#menu.item_table==#rows and menu.title_bar.left_icon=='appbar.menu' and child.indent
            and child.text:find('Chapter 38',1,true),'saved chapter lost its section')
        if not single then
            assert(menu.item_table[1].bold and menu.item_table[1].text:find('Chapter 37',1,true))
            if input.without_catalog_records then
                assert(anchor and menu.page==#rows and child.text:find(require('weread.lib.plugin_util').tr('Current chapter'),1,true)==1,
                    'the recovered outline did not focus the current copy')
            end
            menu:onGotoPage(2)
        end
        menu:onLeftButtonTap()
        local actions=assert(menu._shelf_popup)
        actions.buttons[2][1].callback()
        pump(function() return menu._shelf_popup and menu._shelf_popup~=actions end)
        local sections=menu._shelf_popup
        assert(#sections.item_table==1 and sections.item_table[1].text=='1. Chapter 37',
            'section navigation did not reuse its saved title')
        sections:onMenuSelect(sections.item_table[1])
        assert(menu.page==1 and not host._native_direct_worker.job and not host.opened,
            'selecting a section opened a chapter instead of moving to the first saved item')
        menu:onGotoPage(#rows);menu:onMenuSelect(child)
        pump(function() return host.opened end)
        assert(host.opened==assert(cache.open(settings,scope.vid,'42',rows[#rows],function() return true end)).path,
            'selecting the indented row did not open the local chapter')
    end
    if input.mode=='offline_range' then
        assert(seen['38'] and rows[1].catalog_order==2 and rows[1].catalog_count==3
            and rows[1].catalog_prev=='37' and rows[1].catalog_next=='39','range lost its full catalog position')
        local function current() return true end
        local opened=assert(cache.open(settings,scope.vid,'42',rows[1],current))
        local dir=assert(opened.path:match('^(.*)/[^/]+$'))
        local reads={[dir..'/entry.txt']=0,[dir..'/catalog.txt']=0,[dir..'/receipt.txt']=0,[opened.path]=0}
        local open=io.open
        rawset(io,'open',function(path,operation)
            if operation=='rb' and reads[path]~=nil then reads[path]=reads[path]+1 end
            return open(path,operation)
        end)
        local entry=cache.identify(settings,scope.vid,opened.path,current)
        rawset(io,'open',open)
        assert(entry and entry.file_id==opened.file_id and entry.catalog_prev=='37' and entry.catalog_next=='39')
        for _,count in pairs(reads) do assert(count==1,'identification repeated a file read') end
        assert(not cache.identify(settings,'87654321',opened.path,current),'identification crossed accounts')

        local ref=dir..'/catalog.txt'
        assert(os.rename(ref,ref..'.fixture'))
        assert(not cache.open(settings,scope.vid,'42',entry,current),'open accepted an absent catalog reference')
        local legacy=assert(cache.identify(settings,scope.vid,opened.path,current))
        assert(legacy.file_id==opened.file_id and not legacy.catalog_sha256,'older cache lost its local reading identity')
        assert(os.rename(ref..'.fixture',ref))

        -- Change a ZIP header timestamp without changing the archive size.
        local epub=assert(io.open(opened.path,'r+b'))
        assert(epub:seek('set',10));local original=assert(epub:read(1))
        assert(epub:seek('set',10) and epub:write(string.char(require('bit').bxor(original:byte(),1))) and epub:close())
        assert(not cache.identify(settings,scope.vid,opened.path,current),'same-size modified EPUB passed identification')
        epub=assert(io.open(opened.path,'r+b'))
        assert(epub:seek('set',10) and epub:write(original) and epub:close())
        assert(cache.identify(settings,scope.vid,opened.path,current),'restored EPUB failed verification')
    else
        assert(seen['37'] and (seen['38']~=nil)==(input.mode~='offline_partial')
            and (seen['39']~=nil)==(input.mode=='offline'))
    end
    if input.mode=='offline' then
        -- A future cache cleanup and chapter publishing must never overlap.
        local held=assert(cache.acquire(settings,scope.vid,'42'))
        local blocked,reason=cache.acquire(settings,scope.vid,'42')
        assert(not blocked and reason=='busy','concurrent cache operation was not excluded')
        local digest=string.rep('a',64)
        local saved,why=cache.publish(settings,scope.vid,{book_id='42',title='Synthetic',author='Fixture'},
            {chapterUid='51',title='Fixture'},{book_id='42',chapter_uid='51',book_version=1,missing_images=0,
                catalog_sha256=digest,reading_catalog_sha256=digest,source_sha256=digest,source_channel='eink',
                coordinate_source_authoritative=false,xhtml='<p>synthetic</p>',css='',assets={}},function() return true end)
        assert(not saved and why=='storage','publishing ignored an existing cache operation')
        assert(#assert(cache.list(settings,scope.vid,'42',function() return true end))==3,'blocked publisher changed chapters')
        held:release();local resumed=assert(cache.acquire(settings,scope.vid,'42'));resumed:release()

        local function save_capacity_fixture(id,uid,reservation)
            return cache.publish(settings,scope.vid,{book_id=id,title='Synthetic',author='Fixture'},
                {chapterUid=uid,title='Fixture'},{book_id=id,chapter_uid=uid,book_version=1,missing_images=0,
                    catalog_sha256=digest,reading_catalog_sha256=digest,source_sha256=digest,source_channel='eink',
                    coordinate_source_authoritative=false,xhtml='<p>synthetic</p>',css='',assets={}},
                function() return true end,reservation)
        end
        assert(save_capacity_fixture('51','1'))
        local lfs=require('libs/libkoreader-lfs')
        local list_dir,scans=lfs.dir,0
        local dir=assert(cache.book_directory(settings,scope.vid,'51'))
        rawset(lfs,'dir',function(path,...)
            if path==dir then scans=scans+1 end
            return list_dir(path,...)
        end)
        local old_limit=cache.MAX_ENTRIES
        cache.MAX_ENTRIES=2
        local function current() return true end
        local reservation=assert(cache.begin_capacity(settings,scope.vid,'51',current))
        assert(cache.remaining(settings,scope.vid,'51',current,reservation)==1)
        blocked,reason=cache.acquire(settings,scope.vid,'51')
        assert(not blocked and reason=='busy','reservation allowed a concurrent book operation')
        local wrong=save_capacity_fixture('52','1',reservation)
        assert(not wrong and not cache.book_directory(settings,scope.vid,'52'),'reservation crossed book directories')
        local reused=assert(save_capacity_fixture('51','1',reservation))
        assert(reused.reused and cache.remaining(settings,scope.vid,'51',current,reservation)==1)
        local fresh=assert(save_capacity_fixture('51','2',reservation))
        assert(not fresh.reused and cache.remaining(settings,scope.vid,'51',current,reservation)==0)
        assert(not save_capacity_fixture('51','3',reservation),'full reservation allocated another slot')
        reservation.lease:release()
        assert(cache.remaining(settings,scope.vid,'51',current,reservation)==nil and scans==1,
            'reservation rescanned or remained usable after release')
        rawset(lfs,'dir',list_dir)
        assert(cache.remaining(settings,scope.vid,'51',current)==0)
        cache.MAX_ENTRIES=old_limit
        local acquired=assert(cache.acquire(settings,scope.vid,'51'));acquired:release()

        -- The cleanup planner must retain sources referenced by all local time
        -- windows, including unknown legacy records, without creating a DB.
        local Ledger=require('weread.lib.offline_time_store')
        local ledger=Ledger:new(home);local owner=string.rep('a',20);local path=assert(ledger:path(owner))
        local absent=assert(ledger:source_references(owner,'42'))
        assert(not absent.unverified and not next(absent.files) and not io.open(path,'rb'))
        local journal=assert(io.open(path..'-wal','wb'));assert(journal:write('synthetic'));assert(journal:close())
        assert(not ledger:source_references(owner,'42'),'orphaned ledger journal was ignored')
        assert(os.remove(path..'-wal'))
        assert(not ledger:source_references(owner,'042'),'invalid book id was accepted')
        local file_id=string.rep('b',64)
        assert(ledger:begin(owner,{book_id='42',stats_book=1,start_time=100,time_zone='+08:00',
            book_version=1,file_id=file_id,version_source='native_direct'}))
        assert(ledger:begin(owner,{book_id='43',stats_book=2,start_time=100,time_zone='+08:00'}))
        local references=assert(ledger:source_references(owner,'42'))
        assert(references.files[file_id] and not references.unverified,'verified source was not protected')
        references=assert(ledger:source_references(owner,'43'))
        assert(references.unverified,'unverified legacy source was treated as safe')
        local invalid=Ledger:new(home..'/missing-parent')
        assert(not invalid:source_references(owner,'42'),'missing storage was treated as an empty ledger')
        local linked=assert(ledger:path(string.rep('c',20)))
        assert(lfs.link(path,linked,true))
        assert(not ledger:source_references(string.rep('c',20),'42'),'linked ledger was treated as safe')
        assert(os.remove(linked))
        local broken=assert(ledger:path(string.rep('d',20)))
        local old=assert(io.open(broken,'wb'));assert(old:write('not a database'));assert(old:close())
        assert(not ledger:source_references(string.rep('d',20),'42'),'unreadable ledger was treated as safe')

        local protection=require('weread.lib.native_direct_protection')
        local saved_chapter=assert(cache.open(settings,scope.vid,'42',rows[1],function() return true end)).path
        assert(protection.no_sidecars(saved_chapter),'unused chapter incorrectly protected')
        local short_path=home..'/protection.epub'
        local fixture=assert(io.open(short_path,'wb'));assert(fixture:write('synthetic'));assert(fixture:close())
        local docsettings=require('docsettings')
        for _,location in ipairs({'doc','dir','hash'}) do
            local sidecar=docsettings:getSidecarDir(short_path,location)
            assert(require('util').makePath(sidecar))
            assert(protection.no_sidecars(short_path)==false,'sidecar was missed: '..location)
            assert(lfs.rmdir(sidecar))
        end
        local history=docsettings:getHistoryPath(short_path)
        assert(require('util').makePath(assert(history:match('^(.*)/[^/]+$'))))
        for _,sidecar in ipairs({history,history..'.old',short_path..'.kpdfview.lua'}) do
            local file=assert(io.open(sidecar,'wb'));assert(file:write('synthetic'));assert(file:close())
            assert(protection.no_sidecars(short_path)==false,'legacy sidecar was missed')
            assert(os.remove(sidecar))
        end
        assert(protection.no_sidecars(short_path),'removed fixture sidecars were not cleared')
        assert(not protection.no_sidecars(home..'/missing.epub'),'missing chapter was treated as safe')
    end
    local lfs=require('libs/libkoreader-lfs')
    if input.mode=='offline' then
        local remaining_before=assert(cache.remaining(settings,scope.vid,'42',function() return true end))
        local fake_entries={}
        for index=1,138 do
            local path=cache_dir..'/capacity-fixture-'..index
            assert(lfs.mkdir(path));fake_entries[index]=path
        end
        local calls=0
        local function counted()
            calls=calls+1;return true
        end
        local room=cache.remaining(settings,scope.vid,'42',counted)
        assert(room==remaining_before-#fake_entries,'capacity scan ignored directory entries')
        assert(calls==2+math.floor((cache.MAX_ENTRIES-room)/32),'capacity scan repeated authorization checks')
        for _,expired_at in ipairs({1,3,calls}) do
            local checked=0
            local cancelled=cache.remaining(settings,scope.vid,'42',function()
                checked=checked+1;return checked<expired_at
            end)
            assert(cancelled==nil and checked==expired_at,'capacity scan accepted a changed account')
        end
        calls=0
        local listed=assert(cache.list(settings,scope.vid,'42',counted))
        assert(#listed==#rows,'metadata scan included non-chapter entries')
        for index,entry in ipairs(listed) do
            local expected=rows[index]
            assert(entry.key==expected.key and entry.copy==expected.copy
                and entry.catalog_sha256==expected.catalog_sha256,'metadata scan changed chapter order or catalog')
        end
        -- The shared scan checks at EOF, and the listing rechecks after sorting.
        assert(calls==3+math.floor((cache.MAX_ENTRIES-room)/32),'metadata scan repeated authorization checks')
        for _,expired_at in ipairs({1,3,calls-1,calls}) do
            local checked=0
            local cancelled=cache.list(settings,scope.vid,'42',function()
                checked=checked+1;return checked<expired_at
            end)
            assert(cancelled==nil and checked==expired_at,'metadata scan returned rows for a changed account')
        end
        local function current() return true end
        assert(rows[1].chapter_uid=='37' and rows[2].chapter_uid=='38')
        local source=assert(cache.open(settings,scope.vid,'42',rows[1],current))
        local target=assert(cache.open(settings,scope.vid,'42',rows[2],current))
        local source_dir=assert(source.path:match('^(.*)/[^/]+$'))
        local unrelated=source_dir..assert(target.path:match('(/[^/]+)$'))
        local file=assert(io.open(unrelated,'wb'));assert(file:write('synthetic'));assert(file:close())
        local selected=assert(cache.list(settings,scope.vid,'42',current,'38'))
        assert(#selected==1 and selected[1].key==rows[2].key and selected[1].copy==rows[2].copy
            and selected[1].catalog_sha256==rows[2].catalog_sha256,'chapter lookup trusted the filename over metadata')
        assert(os.remove(unrelated))
        local open,catalog_reads=io.open,0
        rawset(io,'open',function(path,...)
            if path:match('/catalog%.txt$') then catalog_reads=catalog_reads+1 end
            return open(path,...)
        end)
        local subset=cache.list(settings,scope.vid,'42',current,{['37']=true,['39']=true})
        rawset(io,'open',open)
        assert(catalog_reads==2,'range lookup read unrelated catalog records')
        assert(subset and #subset==2 and subset[1].key==rows[1].key and subset[2].key==rows[3].key
            and subset[2].catalog_sha256==rows[3].catalog_sha256,'range lookup returned the wrong copies or order')
        local function read(path)
            local handle=assert(io.open(path,'rb'));local bytes=assert(handle:read('*a'));assert(handle:close())
            return bytes
        end
        local function write(path,bytes)
            local handle=assert(io.open(path,'wb'));assert(handle:write(bytes));assert(handle:close())
        end
        local entry_path,recovery_path=source_dir..'/entry.txt',source_dir..'/'..cache.RECOVERY
        local bytes,recovery=read(entry_path),read(recovery_path)
        local corrupt=bytes:gsub('title=','title=Changed ',1)
        local chapter_set={['37']=true,['39']=true}
        write(entry_path,corrupt);write(recovery_path,'damaged recovery fixture')
        local checked=cache.list(settings,scope.vid,'42',current,chapter_set)
        assert(checked and #checked==1 and checked[1].key==rows[3].key and read(entry_path)==corrupt,
            'range lookup accepted or rewrote a changed entry without recovery proof')
        write(recovery_path,recovery)
        local recovered=cache.list(settings,scope.vid,'42',current,chapter_set)
        local backup=source_dir..'/entry-corrupt-1.txt'
        assert(recovered and #recovered==2 and recovered[1].key==rows[1].key and recovered[2].key==rows[3].key
            and read(entry_path)==bytes and read(backup)==corrupt,
            'range lookup did not restore the original entry from verified recovery proof')
        assert(os.remove(backup))
        assert(#assert(cache.list(settings,scope.vid,'42',current,{}))==0,'empty selection returned cached chapters')
        assert(#assert(cache.list(settings,scope.vid,'42',current,'99'))==0,'missing chapter found a copy')
        assert(cache.list(settings,scope.vid,'42',current,'../38')==nil,'invalid chapter selector was accepted')
        assert(cache.list(settings,scope.vid,'42',function() return false end,'38')==nil,
            'chapter lookup returned rows for a changed account')
        for _,path in ipairs(fake_entries) do assert(lfs.rmdir(path)) end
    end
    cache.MAX_ENTRIES=3
    local added={}
    for index=1,4-#rows do
        local path=cache_dir..'/synthetic-damaged-'..index
        assert(lfs.mkdir(path));added[#added+1]=path
        local remaining=cache.remaining(settings,scope.vid,'42',function() return true end)
        if index==4-#rows then
            assert(remaining==nil,'overfull cache accepted')
            assert(cache.list(settings,scope.vid,'42',function() return true end)==nil,'overfull metadata list accepted')
            assert(cache.list(settings,scope.vid,'42',function() return true end,rows[1].chapter_uid)==nil,
                'targeted lookup ignored the metadata scan limit')
            assert(cache.list(settings,scope.vid,'42',function() return true end,{[rows[1].chapter_uid]=true})==nil,
                'range lookup ignored the metadata scan limit')
        else assert(remaining==3-#rows-index,'incorrect cache capacity') end
    end
    for _,path in ipairs(added) do assert(lfs.rmdir(path)) end
    print('WEREAD_DIRECT_BATCH='..json.encode{ok=true,mode=input.mode,network_blocked=true});os.exit(0)
end
local function check_repair_copies(final)
    local cache=require('weread.lib.native_direct_cache')
    local DocSettings=require('docsettings')
    local function current() return true end
    local counts,hashes={},{}
    for _,entry in ipairs(assert(cache.list(settings,scope.vid,'42',current))) do
        local uid=entry.chapter_uid
        assert(uid=='37' or uid=='38','repair downloaded an unsaved chapter')
        local copy=assert(cache.open(settings,scope.vid,'42',entry,current))
        hashes[uid]=hashes[uid] or copy.source_sha256
        assert(hashes[uid]==copy.source_sha256,'repair changed chapter source')
        local id=uid..':'..entry.missing_images
        counts[id]=(counts[id] or 0)+1
        if entry.missing_images==1 then
            local local_settings=DocSettings:open(copy.path)
            local position='/body/p[3]/text().'..uid
            if final then assert(local_settings:readSetting('last_xpointer')==position,'old reading position was lost')
            else local_settings:saveSetting('last_xpointer',position);assert(local_settings:flush()) end
        end
    end
    for _,uid in ipairs({'37','38'}) do
        assert(counts[uid..':1']==1 and counts[uid..':0']==(final and 1 or nil),'image copies were missing or duplicated')
    end
end
if input.mode=='offline_repaired' then
    assert(dofile(assert(arg[1])..'/spec/koreader/offline_network_guard.lua')())
    check_repair_copies(true)
    print('WEREAD_DIRECT_BATCH='..json.encode{ok=true,mode=input.mode,network_blocked=true});return
end
local client=require('weread.lib.client'):new(settings)
local connected=true
local host={settings=settings,client=client,discovery_epoch=1,_reader_session_gen=1,
    library_db={accountKey=function() return 'synthetic' end,getChapters=function() return {} end},ui={},
    isNetworkConnected=function() return connected end,
    showBusy=function(self,label,cancel)
        self.busy_message=require('ui/widget/infomessage'):new{text=label,callback=cancel};UI:show(self.busy_message)
    end,
    closeBusy=function(self) UI:close(self.busy_message);self.busy_message=nil end,
    showInfo=function(self,message) self.message=message end,
    showOffline=function() error('unexpected offline') end,
    showList=require('weread.ui.common').showList,showBookMenu=Library.showBookMenu,
    cancelSavedChapterLoad=Library.cancelSavedChapterLoad,
    getFullBookCachePath=function() return home..'/missing.epub' end,bookRecordHasDownload=function() return false end,
    cancelBookMetadata=function() end,cancelBookReading=function() end,
    safeCallback=function(_,_,callback) return callback end,openFile=function() error('batch unexpectedly opened reader') end}
local range_retry=input.mode=='range_retry'
local range_read_saved=input.mode=='range_read_saved'
local range_crash=input.mode=='range_crash'
local range_interrupted=input.mode=='range_interrupted' or range_crash
local range_reopen=input.mode=='range_reopen'
local range_copies=input.mode=='range_copies' or input.mode=='range_damaged_copy'
local repair_mode=input.mode=='repair_cancel' or input.mode=='repair_retry' or input.mode=='repair_repeat'
local repair_seed=input.mode=='repair_seed'
if input.mode=='catalog_capture' or input.mode=='locked' or input.mode=='range' or input.mode=='range_repeat'
    or range_retry or range_read_saved or range_interrupted or range_reopen or repair_seed or repair_mode then
    settings.get=function(_,key,default) if key=='account' then return {user_vid=scope.vid} end return default end
    host.library_db=require('weread.lib.library_db'):new(settings)
end
local function pending_plan()
    return require('weread.lib.native_direct_batch_plan'):new(host.library_db,scope):read('42',function() return true end)
end
if range_reopen and input.keep_plan_after_resume then
    host.library_db.deleteProfileStateIf=function() return false end
end
host:showBookMenu({book_id='42',title='Synthetic',author='Fixture',chapters={}})
local view=assert(host._book_detail_view);local action
local util=require('weread.lib.plugin_util')
local label=util.tr(repair_mode and 'Recover missing images in downloaded chapters' or '⇩ E-Ink download')
for _,button in ipairs(repair_mode and view._action_buttons or view._footer_actions) do
    if button.text==label then action=button end
end
assert(action)
if repair_mode then action.callback()
else UI:forceRePaint();action:onTapFooterAction() end
pump(function() return host._native_direct_reading and host._native_direct_reading.confirm end)
local confirm=host._native_direct_reading.confirm
if repair_mode then
    local ctx=host._native_direct_reading
    assert(confirm.ok_text==util.tr('Recover images') and not pending_plan() and not host._native_direct_worker.job)
    if input.mode=='repair_cancel' then
        confirm.cancel_callback();UI:close(confirm)
    else
        confirm.ok_callback();UI:close(confirm)
        if input.mode=='repair_retry' then
            pump(function() return ctx.confirm or host.message end)
            local retry=assert(ctx.confirm)
            assert(retry.text:find(util.tr('Retry recovering missing chapter images?'),1,true) and not pending_plan())
            assert(assert(io.open(home..'/resume','wb')):close());retry.choice2_callback();UI:close(retry)
        end
        pump(function() return host.message end)
        local expected=util.T(util.tr('Images recovered in %1 chapters. %2 chapters still have missing images. %3 could not be verified.'),
            input.mode=='repair_retry' and 1 or 0,0,0)
        assert(host.message==expected,host.message)
    end
    assert(not host._native_direct_reading and not host.busy_message and not pending_plan())
    print('WEREAD_DIRECT_BATCH='..json.encode{ok=true,mode=input.mode});return
end
if range_reopen then
    local retry_prompt=util.tr('Retry loading the chapter list?')
    local function retry_catalog(message)
        assert(confirm.text==util.tr(message)..'\n\n'..retry_prompt
            and not host.busy_message and not host._native_direct_worker.job and pending_plan(),
            'catalog error lost the saved range or started a download')
        local previous=confirm
        assert(confirm.choice1_text==util.tr('Saved E-Ink chapters') and confirm.choice2_text==util.tr('Retry'))
        confirm.choice2_callback();UI:close(previous)
        pump(function() return host._native_direct_reading and host._native_direct_reading.confirm end)
        confirm=host._native_direct_reading.confirm
        assert(confirm~=previous,'catalog retry reused an old prompt')
    end
    connected=false
    local transport='Could not load the E-Ink chapter list. Check the connection and try again.'
    retry_catalog(transport)
    connected=true
    retry_catalog(transport)
    retry_catalog(transport)
    retry_catalog('WeRead is limiting requests. Please try again later.')
end
local first_range=range_retry or range_read_saved or range_interrupted or repair_seed
local range_mode=input.mode=='range' or input.mode=='range_repeat' or input.mode=='range_cancel' or first_range or range_copies
if range_copies then
    local ctx=host._native_direct_reading
    local cache=require('weread.lib.native_direct_cache')
    local function current() return true end
    local chapter=ctx.catalog.chapters[2]
    assert(chapter.chapterUid=='38')
    local copies=assert(cache.list(settings,scope.vid,'42',current,chapter.chapterUid))
    local complete
    for _,entry in ipairs(copies) do
        if entry.missing_images==0 then complete=entry end
    end
    local source=assert(cache.open(settings,scope.vid,'42',assert(complete),current))
    if input.mode=='range_copies' then
        assert(#copies==1)
        local partial=assert(cache.publish(settings,scope.vid,ctx.book,chapter,{
            book_id='42',chapter_uid=chapter.chapterUid,book_version=ctx.catalog.version,
            catalog_sha256=ctx.catalog.reading_digest,reading_catalog_sha256=ctx.catalog.reading_digest,
            source_sha256=source.source_sha256,source_raw=assert(cache.read_raw_source(source.path,complete)),
            source_channel='eink',coordinate_source_authoritative=false,missing_images=1,
            xhtml='<p>Synthetic cached copy with an image placeholder.</p>',css='',assets={},
        },current))
        assert(partial.path~=source.path and #assert(cache.list(settings,scope.vid,'42',current,chapter.chapterUid))==2)
    else
        assert(#copies==2,'repeating the batch replaced or deleted a saved copy')
        local damaged=assert(io.open(source.path,'ab'))
        assert(damaged:write('synthetic damage'));assert(damaged:close())
        assert(not cache.open(settings,scope.vid,'42',complete,current))
    end
end
if range_mode then
    G_reader_settings:saveSetting('items_per_page',2)
    local ctx=host._native_direct_reading
    confirm.choice1_callback();UI:close(confirm)
    local start=assert(ctx.menu)
    assert(start.page_num==2 and start.item_table[3].select_enabled)
    if not first_range then
        assert(start.title_bar.left_icon=='appbar.menu' and start.item_table[2].indent,
            'range selection lost the catalog hierarchy')
        start:onGotoPage(2)
        start:onLeftButtonTap()
        local actions=assert(start._shelf_popup)
        actions.buttons[2][1].callback()
        pump(function() return start._shelf_popup and start._shelf_popup~=actions end)
        local sections=start._shelf_popup
        sections:onMenuSelect(sections.item_table[1])
        assert(start.page==1 and not start._shelf_popup and not host._native_direct_worker.job,
            'section navigation started a download instead of moving the range picker')
    end
    local page=first_range and 1 or 2
    start:onGotoPage(page);UI:forceRePaint();start:onMenuSelect(start.item_table[first_range and 1 or 3])
    local ending=assert(ctx.menu)
    assert(ending~=start and ending.page==page)
    ending:onGotoPage(1);UI:forceRePaint();ending:onMenuSelect(ending.item_table[2])
    confirm=assert(ctx.confirm)
    assert(not host._native_direct_worker.job and ctx.phase=='catalog')
end
if input.mode=='catalog_capture' then
    local cache=require('weread.lib.native_direct_cache')
    local rows=assert(cache.list(settings,scope.vid,'42',function() return true end));assert(#rows==3)
    local entry=rows[1];entry.file_id=assert(cache.open(settings,scope.vid,'42',entry,function() return true end)).file_id
    local catalog_store=require('weread.lib.native_direct_catalog_store')
    local saved=assert(catalog_store.read(host.library_db,settings,client,scope,entry,function() return true end))
    assert(catalog_store.estimate(saved,entry,50)>0,
        'production chapter catalog was not saved for local progress')
    local old_scope=scope;scope={vid='87654321',epoch=2}
    assert(not catalog_store.read(host.library_db,settings,client,scope,entry,function() return true end),
        'another account read this catalog')
    scope=old_scope
    local original=host._native_direct_reading.catalog
    local changed={book_id=original.book_id,version=original.version,reading_digest=original.reading_digest,chapters={}}
    for index,row in ipairs(original.chapters) do
        changed.chapters[index]={};for key,value in pairs(row) do changed.chapters[index][key]=value end
    end
    changed.chapters[1].wordCount=changed.chapters[1].wordCount+1
    local checks=0
    assert(not catalog_store.save(host.library_db,settings,client,scope,changed,function()
        checks=checks+1;return checks<3
    end),'stale catalog was committed')
    local restored=assert(catalog_store.read(host.library_db,settings,client,scope,entry,function() return true end))
    assert(restored.chapters[1].words==saved.chapters[1].words,'failed save changed the stored catalog')
    confirm.cancel_callback();UI:close(confirm)
    assert(not host._native_direct_reading and not host.busy_message)
elseif input.mode=='cancel' or input.mode=='range_cancel' then
    confirm.cancel_callback();UI:close(confirm)
    assert(not host._native_direct_reading and not host.busy_message)
elseif input.mode=='stale' then
    scope={vid='87654321',epoch=2}
    confirm.choice2_callback();UI:close(confirm)
    assert(not host._native_direct_reading and not host.busy_message,'old confirmation started after account change')
else
    if range_reopen then
        local text=util.T(util.tr('Continue downloading chapters %1–%2? Completed chapters will be reused.'),1,2)
        assert(confirm.text==text and confirm.choice1_text==util.tr('Continue download')
            and not host._native_direct_worker.job,'reopening did not offer the saved range before downloading')
        confirm.choice1_callback()
    elseif range_mode then confirm.ok_callback()
    else confirm.choice2_callback() end
    UI:close(confirm)
    if input.mode=='cancel_running' or range_interrupted then
        pump(function()
            local ctx=host._native_direct_reading;local file=io.open(home..'/hold','rb')
            if file then file:close() end
            return ctx and (ctx.batch_progress or -1)>=33 and file~=nil
        end)
        local ctx=host._native_direct_reading
        local lease,reason=require('weread.lib.native_direct_cache').acquire(settings,scope.vid,'42')
        assert(not lease and reason=='busy','running batch did not retain its capacity lease')
        if range_interrupted then
            local record=assert(pending_plan(),'range was still in memory when the chapter request started')
            assert(record.first==1 and record.last==2)
            if range_crash then
                local cache=require('weread.lib.native_direct_cache')
                local function current() return true end
                local rows=assert(cache.list(settings,scope.vid,'42',current))
                assert(#rows==1 and rows[1].chapter_uid=='37' and cache.open(settings,scope.vid,'42',rows[1],current))
                assert(assert(io.open(home..'/kill-ready','wb')):close())
                while true do socket.sleep(1) end
            end
            view:onClose()
            assert(not host._book_detail_view and pending_plan().revision==record.revision)
        else
            ctx.busy.buttons[1][1].callback()
        end
        assert(not host._native_direct_reading and not host.busy_message)
        print('WEREAD_DIRECT_BATCH='..json.encode{ok=true,mode=input.mode});os.exit(0)
    end
    if input.mode=='fail' or range_retry or range_read_saved then
        local ctx=host._native_direct_reading
        pump(function() return ctx.confirm or host.message end)
        local retry=assert(ctx.confirm,host.message)
        local headline=util.tr((range_retry or range_read_saved)
            and 'The download connection was interrupted. Completed chapters were kept. Try again later.'
            or 'WeRead is limiting requests. Completed chapters were kept; try again later.')
        assert(retry.text:find(headline,1,true) and not host.busy_message and UI:getTopmostVisibleWidget()==retry
            and retry.choice1_text==util.tr('Saved E-Ink chapters') and retry.choice2_text==util.tr('Retry'))
        if range_read_saved then
            assert(dofile(assert(arg[1])..'/spec/koreader/offline_network_guard.lua')())
            local record=assert(pending_plan())
            local opened
            host.openFile=function(_,path) opened=path end
            retry.choice1_callback();UI:close(retry)
            pump(function() return host._native_direct_reading and host._native_direct_reading.menu end)
            local saved=host._native_direct_reading.menu
            assert(connected and saved.title==util.tr('Saved E-Ink chapters') and #saved.item_table==1)
            saved:onMenuSelect(saved.item_table[1])
            pump(function() return opened end)
            local current=function() return true end
            local cache=require('weread.lib.native_direct_cache')
            local entry=assert(cache.identify(settings,scope.vid,opened,current))
            assert(entry.chapter_uid=='37' and pending_plan().revision==record.revision)
            local doc=assert(require('document/documentregistry'):openDocument(opened))
            assert(doc:loadDocument());doc:setFontFace('Noto Sans');doc:render()
            assert(assert(doc:findAllText('Chapter 37, synthetic paragraph',false,0,8,false,0))[1]);doc:close()
            print('WEREAD_DIRECT_BATCH='..json.encode{ok=true,mode=input.mode,network_blocked=true});return
        elseif range_retry then
            local rows=assert(require('weread.lib.native_direct_cache').list(settings,scope.vid,'42',function() return true end))
            assert(#rows==1 and rows[1].chapter_uid=='37' and retry.text:find(util.T(util.tr('Retry chapters %1–%2?'),1,2),1,true))
            retry.choice2_callback()
        else
            retry.cancel_callback()
        end
        UI:close(retry)
    end
    if input.mode~='fail' then
        pump(function() return host.message~=nil end)
        local text=host.message
        local T=require('weread.lib.plugin_util').T;local tr=require('weread.lib.plugin_util').tr
        local template=tr('E-Ink chapters ready: %1 downloaded, %2 already saved, %3 unavailable. %4 chapters have missing images.')
        local downloaded=input.mode=='resume' and '2' or input.mode=='locked' and '2'
            or (input.mode=='cleanup_redownload' or input.mode=='range' or range_retry or range_reopen) and '1' or '0'
        local saved=(input.mode=='resume' or input.mode=='range_repeat' or range_retry or range_reopen or range_copies) and '1'
            or (input.mode=='locked' or input.mode=='range') and '0' or input.mode=='cleanup_redownload' and '2' or '3'
        local unavailable=(input.mode=='locked' or range_mode and not range_retry) and '1' or '0'
        local missing=input.mode=='range_damaged_copy' and '1' or '0'
        if range_reopen and input.keep_plan_after_resume then
            assert(text==tr('E-Ink chapters were saved. Open Downloads to read them or retry closing the unfinished task.')
                and pending_plan().downloadable=='11',text)
        elseif repair_seed then
            assert(text==T(template,2,0,0,2),text)
            check_repair_copies(false)
        else assert(text==T(template,downloaded,saved,unavailable,missing),text) end
        if range_retry or range_reopen and not input.keep_plan_after_resume then
            assert(not pending_plan(),'completed batch left a resume offer')
        end
    end
    assert(not host._native_direct_reading and not host.busy_message)
end
print('WEREAD_DIRECT_BATCH='..json.encode{ok=true,mode=input.mode})
