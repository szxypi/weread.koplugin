-- Actual installed plugin + ReaderUI, two isolated chapters, no network.
require('jit').off();require('ffi').log=function() end;require('setupkoenv')
assert(os.getenv('WEREAD_SYNTHETIC')=='1')
local home=assert(os.getenv('KO_HOME'));local plugin=home..'/plugins/weread.koplugin'
package.path=plugin..'/?.lua;'..package.path
assert(dofile(assert(arg[1])..'/spec/koreader/offline_network_guard.lua')())
G_reader_settings=require('luasettings'):open(home..'/settings.reader.lua');G_defaults=require('luadefaults'):open()
G_reader_settings:saveSetting('extra_plugin_paths',{home..'/plugins'})
local Device=require('device');require('document/canvascontext'):init(Device)
local json=require('json');local input=json.decode(assert(io.stdin:read('*a')))
local Settings=require('weread.lib.settings');local settings=Settings:new()
assert(settings.data_dir==home..'/weread')
settings:set('account',{user_vid='12345678',name='Synthetic',login_method='qr'})
settings:set('cookies',{wr_vid='12345678',wr_skey='synthetic'});settings:flush()
assert(settings:auth_scope_matches(settings:get_auth_scope()))
local catalog_link=false
if input.catalog_recovery or input.search_recovery then
    local Common=require('weread.ui.common')
    Common.isNetworkConnected=function() return catalog_link end
    Common.isNetworkOnline=Common.isNetworkConnected
end
local PluginLoader=require('pluginloader')
PluginLoader.enabled_plugins,PluginLoader.disabled_plugins,PluginLoader.loaded_plugins={},{},{}
for _,entry in ipairs(PluginLoader:_discover()) do if entry.name=='weread' then PluginLoader:_load{entry} end end
assert(#PluginLoader.enabled_plugins==1,'candidate plugin was not loaded')
package.path=plugin..'/?.lua;'..package.path
local UI=require('ui/uimanager');local socket=require('socket');local Reader=require('apps/reader/readerui')
local function pump(predicate,stage)
    local deadline=socket.gettime()+90
    while not predicate() do
        assert(socket.gettime()<deadline,'installed reader navigation timeout'..(stage and ' during '..stage or ''))
        UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
    end
end
local function quick(active,id)
    assert(active:onShowWeReadQuickMenu())
    pump(function()
        local top=UI:getTopmostVisibleWidget()
        return top and type(top.getButtonById)=='function' and top:getButtonById(id)~=nil
    end,id)
    UI:forceRePaint();local button=assert(UI:getTopmostVisibleWidget():getButtonById(id))
    assert(button.enabled~=false);button:onTapSelectButton()
end
Reader:showReader(input.first)
pump(function() return Reader.instance and Reader.instance.document and Reader.instance.weread end)
local first=Reader.instance;local host=first.weread
assert(first.document.file==input.first and host.settings.data_dir==settings.data_dir)
assert(not host:detectWeReadBook() and not host._current_weread_book_id)
local report_id,_,reason=host.read_report:resolve_target();assert(not report_id and reason=='native_direct_local_only')
assert(first.document:getPageCount()>2 and first.rolling)
if input.search_return or input.search_return_reopen then
    local tr=require('weread.lib.plugin_util').tr
    local Pending=require('weread.lib.native_direct_pending')
    local scope=host.settings:get_auth_scope()
    local old_note={revision=28}
    local requests=0
    require('weread.lib.client').request=function()
        requests=requests+1;error('offline search return attempted HTTP')
    end
    local function menu_item(reader_plugin,label)
        for _,row in ipairs(reader_plugin:getMainMenuItems()) do if row.text==tr(label) then return row end end
    end
    local label='Return to page before search'
    local function local_pending(reader_plugin,origin)
        local function valid() return reader_plugin.settings:auth_scope_matches(scope) end
        return Pending.read(reader_plugin.library_db,reader_plugin.settings,scope,origin.entry,valid)
    end
    if input.search_return_reopen then
        local origin=input.search_return_reopen
        local proof=assert(host.library_db:getProfileState('search_navigation_return_v1'))
        assert(not menu_item(host,'Return to page before note'))
        assert(menu_item(host,label),'search return unavailable after reopening the exact destination').callback()
        pump(function() return Reader.instance and Reader.instance~=first end,'return to the original EPUB')
        local returned=Reader.instance
        local pending=local_pending(returned.weread,origin)
        assert(returned.document.file==origin.path and returned.rolling.xpointer==origin.xpointer
            and returned.bookmark:isPageBookmarked() and pending and pending.xpointer==origin.xpointer,
            'search return lost the original text anchor, bookmark, or pending offline position')
        assert(returned.view.view_mode==origin.mode)
        if origin.mode=='scroll' then
            assert(returned.document:getCurrentPos()==origin.pos,'search return lost the original scroll offset: '..json.encode{
                before=origin.pos,stored=proof.point.viewport,
                returned=require('weread.lib.chapter_link_position').capture(returned).viewport})
        else assert(returned.document:getCurrentPage()==origin.page,'search return opened the wrong page') end
        local active=returned.weread
        local used=assert(active.library_db:getProfileState('search_navigation_return_v1'))
        assert(not used.point and active.library_db:getProfileState('mark_navigation_return_v1').revision==old_note.revision)
        assert(require('weread.lib.local_export').in_local_resume(active) and requests==0)
        print('WEREAD_DIRECT_SEARCH_RETURN='..json.encode{reopened=true,requests=requests})
        os.exit(0)
    end
    first.rolling:onGotoPage(3);UI:forceRePaint()
    if input.scroll then
        first.document.configurable.view_mode=1
        first:handleEvent(require('ui/event'):new('SetViewMode','scroll'))
        first.rolling:_gotoPos(first.document:getCurrentPos()+71)
        first.rolling.xpointer=first.document:getXPointer()
        assert(first.view.view_mode=='scroll')
    end
    local function valid() return host.settings:auth_scope_matches(scope) end
    local entry=assert(require('weread.lib.native_direct_cache').identify(host.settings,scope.vid,input.first,valid))
    local origin={path=input.first,mode=first.view.view_mode,entry=entry,xpointer=first.rolling.xpointer,
        page=first.document:getCurrentPage(),pos=first.document:getCurrentPos()}
    assert(Pending.save(host.library_db,host.settings,scope,entry,origin.xpointer,valid,local_pending(host,origin)))
    assert(host.library_db:putProfileState('mark_navigation_return_v1',old_note))
    if not first.bookmark:isPageBookmarked() then first.bookmark:toggleBookmark() end

    quick(host,'search_cached')
    pump(function() return host._native_direct_search and host._native_direct_search.input end,'search input')
    local owner=host._native_direct_search
    owner.input:setInputText('Chapter 38 native marker, paragraph 50');owner.input.buttons[1][2].callback()
    pump(function() return owner.finished and not owner.job end,'search results')
    local hit=assert(owner.value[1])
    local item
    for _,row in ipairs(owner.menu.item_table) do
        if row.text==hit.title..' · '..hit.hit.context then item=row;break end
    end
    owner.menu:onMenuSelect(assert(item))
    assert(host.busy_message):onTapClose()
    assert(Reader.instance==first and not menu_item(host,label),'a cancelled search created a return')
    owner.menu:onMenuSelect(item)
    pump(function() return Reader.instance and Reader.instance~=first end,'open the found chapter')
    local destination=Reader.instance
    local active=destination.weread
    pump(function() return destination.document.file==input.second and not active._native_direct_search_incoming
        and not active._native_direct_search_open end,'apply the verified result')
    local back=assert(menu_item(active,label),'the verified search result did not expose the return action')
    assert(not menu_item(active,'Return to page before note'))
    pump(function()
        local receipt=active.library_db:getProfileState('search_navigation_return_v1')
        return receipt and receipt.arrival and receipt.arrival.path==input.second
    end,'save the independently verified search return')
    local before=destination.rolling.xpointer
    active.settings:set('auth_epoch',scope.epoch+1);assert(active.settings:flush())
    back.callback()
    assert(Reader.instance==destination and not menu_item(active,label),'new authorization inherited the old return')
    active.settings:set('auth_epoch',scope.epoch);assert(active.settings:flush())
    local path=input.scroll and input.second or input.first
    local close=active.closeWeReadUI
    active.closeWeReadUI=function(closing,...)
        close(closing,...);closing.closeWeReadUI=close
        local old=assert(io.open(path,'rb'))
        local bytes=assert(old:read('*a'));assert(old:close())
        assert(os.rename(path,path..'.original'))
        local replace=assert(io.open(path,'wb'));assert(replace:write(bytes));assert(replace:close())
    end
    back.callback()
    assert(Reader.instance==destination and destination.rolling.xpointer==before,
        'search return accepted a late archive replacement')
    assert(os.rename(path..'.original',path))
    local notice=UI:getTopmostVisibleWidget()
    assert(notice and notice.text==tr('The original reading position is unavailable or has changed.'))
    UI:close(notice)
    -- Renaming back can advance ctime. The fresh process must verify the bytes.
    destination:onClose(false)
    assert(requests==0)
    print('WEREAD_DIRECT_SEARCH_RETURN='..json.encode{replacement_refused=true,scope_refused=true,requests=requests,origin=origin})
    os.exit(0)
end
first.rolling:onGotoPage(2);UI:forceRePaint();local anchor=assert(first.document:getXPointer())
if input.adjacent_recovery then
    local Cache=require('weread.lib.native_direct_cache')
    local lfs=require('libs/libkoreader-lfs')
    local sha256=require('weread.lib.crypto').sha256_hex
    local tr=require('weread.lib.plugin_util').tr
    local live=function() return true end
    local original=assert(Cache.identify(settings,'12345678',input.first,live))
    local target=assert(Cache.identify(settings,'12345678',input.second,live))
    assert(original.catalog_next==target.chapter_uid and original.catalog_sha256==target.catalog_sha256)
    local function directory(path) return assert(path:match('^(.+)/[^/]+$')) end
    local function write(path,bytes)
        local file=assert(io.open(path,'wb'));assert(file:write(bytes));assert(file:close())
    end
    local function read(path)
        local file=assert(io.open(path,'rb'));local bytes=assert(file:read('*a'));assert(file:close());return bytes
    end
    local target_dir=directory(input.second)
    local book_dir=directory(target_dir)
    local excluded,names={},{}
    local foreign_catalog=sha256('Synthetic other adjacent catalog')
    for index=1,32 do
        local edition=index<=11 and target.book_version+1 or target.book_version
        local catalog=index>11 and index<=22 and foreign_catalog or target.catalog_sha256
        local predecessor=index>22 and '777' or target.catalog_prev
        local xhtml='<html><body><p>Alternate adjacent chapter fixture '..index..'</p></body></html>'
        local copy=assert(Cache.publish(settings,'12345678',{book_id=target.book_id,title='Fixture',author='Fixture'},
            {chapterUid=target.chapter_uid,chapterIdx=2,title='Alternate',catalog_order=target.catalog_order,
                catalog_count=target.catalog_count,catalog_prev=predecessor,catalog_next=target.catalog_next},
            {book_id=target.book_id,chapter_uid=target.chapter_uid,book_version=edition,source_sha256=sha256(xhtml),
                catalog_sha256=catalog,reading_catalog_sha256=catalog,missing_images=0,xhtml=xhtml,assets={},css='',
                source_channel='eink',coordinate_source_authoritative=false},live))
        local dir=directory(copy.path)
        assert(dir~=target_dir and os.remove(dir..'/entry.txt'))
        local name=assert(dir:match('/([^/]+)$'))
        assert(not excluded[name]);excluded[name]=true;names[#names+1]=name
    end
    local corrupt='truncated adjacent chapter index'
    write(target_dir..'/entry.txt',corrupt)
    local list_directory=lfs.dir
    lfs.dir=function(path)
        if path~=book_dir then return list_directory(path) end
        local ordered={}
        for _,name in ipairs(names) do ordered[#ordered+1]=name end
        for name in list_directory(path) do if not excluded[name] then ordered[#ordered+1]=name end end
        local index=0
        return function() index=index+1;return ordered[index] end
    end
    host.isNetworkConnected=function() return false end
    quick(host,'next_chapter')
    pump(function()
        local actual=Reader.instance
        return actual~=first and actual.document and actual.weread
            or host._native_direct_reading and host._native_direct_reading.menu
    end,'recover adjacent chapter')
    lfs.dir=list_directory
    local second=Reader.instance
    assert(second~=first and second.document.file==input.second,
        'unsuitable recoverable copies used up the adjacent chapter repair budget')
    for _,name in ipairs(names) do
        assert(not lfs.symlinkattributes(book_dir..'/'..name..'/entry.txt'),
            'the adjacent chapter repaired a copy with a different edition or reciprocal order')
    end
    assert(read(target_dir..'/entry-corrupt-1.txt')==corrupt and read(target_dir..'/entry.txt')~=corrupt)

    local original_dir=directory(input.first)
    assert(os.remove(original_dir..'/entry.txt') and os.remove(original_dir..'/catalog.txt'))
    local second_host=second.weread
    second_host.isNetworkConnected=function() return false end
    second.rolling:onGotoPage(2);UI:forceRePaint()
    local second_anchor=assert(second.document:getXPointer())
    local close,switched,closed=second_host.closeWeReadUI,false,false
    local switch=second.switchDocument
    local backup=input.first..'.original-before-dispatch'
    function second_host:closeWeReadUI(...)
        close(self,...)
        assert(not closed);closed=true
        assert(os.rename(input.first,backup));write(input.first,read(backup))
    end
    function second:switchDocument(...)
        switched=true
        return switch(self,...)
    end
    quick(second_host,'previous_chapter')
    pump(function() return closed end,'recheck adjacent EPUB after closing menus')
    local popup=UI:getTopmostVisibleWidget()
    assert(not switched and Reader.instance==second and second.document:getXPointer()==second_anchor
        and popup and popup.text==tr('The saved chapter changed or could not be verified. Existing files were kept.'),
        'a same-byte replacement passed the adjacent chapter handoff')
    UI:close(popup)
    second_host.closeWeReadUI=close;second.switchDocument=switch
    assert(os.rename(backup,input.first))
    quick(second_host,'previous_chapter')
    pump(function()
        local actual=Reader.instance
        return actual~=second and actual.document and actual.weread
    end,'reopen the original adjacent EPUB')
    assert(Reader.instance.document.file==input.first and Reader.instance.document:getXPointer()==anchor
        and lfs.symlinkattributes(original_dir..'/entry.txt','mode')=='file',
        'the repaired earlier chapter did not keep its native page')
    print('WEREAD_DIRECT_ADJACENT_RECOVERY='..json.encode{
        ok=true,network_blocked=true,roundtrip=true,replacement_refused=true})
    os.exit(0)
end
if input.saved_picker then
    local tr=require('weread.lib.plugin_util').tr
    local shots=os.getenv('WEREAD_NATIVE_NAV_SHOTS')
    if shots then G_reader_settings:saveSetting('language','zh_CN') end
    local ffi=require('ffi')
    ffi.cdef[[void *mmap(void *, size_t, int, int, int, long);]]
    local shared=ffi.C.mmap(nil,4096,3,0x21,-1,0)
    assert(shared~=ffi.cast('void *',-1))
    local requests=ffi.cast('unsigned int *',shared)
    require('weread.lib.client').request=function()
        requests[0]=requests[0]+1
        error('saved chapter picker attempted HTTP')
    end
    G_reader_settings:saveSetting('items_per_page',1)
    G_reader_settings:saveSetting('items_font_size',20)
    host.isNetworkConnected=function() return false end
    local prefix=tr('Current chapter')..' · '
    local function picker(current)
        quick(host,'saved_chapters')
        pump(function() return host._native_direct_reading and host._native_direct_reading.menu end,'saved chapter picker')
        local ctx=host._native_direct_reading
        local menu=ctx.menu
        assert(ctx.offline and #menu.item_table==3)
        assert(not menu.item_table[1].text:find(prefix,1,true))
        if current then
            assert(menu.page==2 and menu.item_table[2].text:find(prefix,1,true)==1
                and menu:getFocusItem().entry==menu.item_table[2],
                'the retained copy must be marked instead of its identical sibling')
        else
            assert(not menu.item_table[2].text:find(prefix,1,true),
                'a same-path replacement was marked as the current rendered chapter')
        end
        return menu
    end
    local opened,open_file=0,host.openFile
    function host:openFile(path,...)
        opened=opened+1
        if path~=input.first then return open_file(self,path,...) end
    end
    local menu=picker(true)
    menu:onMenuSelect(menu.item_table[2])
    pump(function() return not host._native_direct_reading end,'return to the reading page')
    assert(opened==0 and Reader.instance==first and first.document:getXPointer()==anchor
        and UI:getTopmostVisibleWidget()==first and not host.busy_message,'the exact current copy was reopened')
    menu=picker(true)
    local backup=input.first..'.original-open-copy'
    assert(os.rename(input.first,backup))
    local contents=assert(io.open(backup,'rb'))
    local replacement=assert(io.open(input.first,'wb'))
    assert(replacement:write(assert(contents:read('*a'))))
    assert(contents:close() and replacement:close())
    local document,session,page=first.document,host._reader_session_gen,first:getCurrentPage()
    local changed=tr('The saved E-Ink chapter is damaged or has changed. The file was kept.')
    local function reject_replacement(expected,shot)
        expected:onGotoPage(2)
        local row=expected.item_table[2]
        expected:onMenuSelect(row)
        pump(function() return not host._native_direct_worker.job end,'refuse the replacement EPUB')
        local message=UI:getTopmostVisibleWidget()
        assert(opened==0 and not host.busy_message and message and message.text==changed and row.select_enabled==false
            and not row.text:find(prefix,1,true)
            and host._native_direct_reading and host._native_direct_reading.menu==expected
            and expected.page==2 and Reader.instance==first and first.document==document
            and host._reader_session_gen==session and first:getCurrentPage()==page and document:getXPointer()==anchor,
            'the saved E-Ink picker accepted a replacement at the active EPUB path')
        if shots and shot then
            UI:forceRePaint()
            Device.screen:shot(shots..'/native-saved-chapter-replacement-'..Device.screen:getWidth()..'.png')
        end
        UI:close(message)
        expected:onClose()
    end
    reject_replacement(menu)
    reject_replacement(picker(false),true)
    assert(os.rename(backup,input.first))
    menu=picker(true)
    local current_row=menu.item_table[2]
    menu:onLeftButtonTap()
    local search=assert(menu._shelf_popup)
    search:setInputText('３８');search.buttons[1][2].callback()
    assert(#menu.item_table==1 and menu.item_table[1].chapter_index==3)
    menu:onMenuSelect(current_row)
    assert(not host._native_direct_worker.job,'a retired row began verification')
    menu:onLeftButtonTap()
    assert(menu._shelf_popup).buttons[1][1].callback()
    assert(menu.page==2 and menu:getFocusItem().entry==menu.item_table[2],
        'clearing search did not restore focus to the current copy')
    current_row=menu.item_table[2]
    menu:onGotoPage(1);menu:onMenuSelect(current_row)
    assert(not host._native_direct_worker.job and opened==0,'a hidden row began verification')
    menu:onMenuSelect(menu.item_table[1])
    assert(host._native_direct_worker.job)
    menu:onGotoPage(2);menu:onGotoPage(1)
    assert(not host._native_direct_worker.job and not host.busy_message and opened==0,
        'turning away from the selected list page did not cancel verification')
    first.rolling:onGotoPage(3);host:onPageUpdate()
    assert(not host._native_direct_reading and Reader.instance==first and opened==0)
    menu:onMenuSelect(current_row)
    assert(not host._native_direct_worker.job)
    first.rolling:onGotoPage(2)
    local close,switch=host.closeWeReadUI,first.switchDocument
    local function select_during_close(change)
        local selected=picker(true)
        local selection_closed,selection_switched=false,false
        function host:closeWeReadUI(...)
            close(self,...)
            assert(not selection_closed);selection_closed=true
            change()
        end
        function first:switchDocument(...)
            selection_switched=true
            return switch(self,...)
        end
        selected:onGotoPage(1);selected:onMenuSelect(selected.item_table[1])
        pump(function() return selection_closed end,'recheck the selected EPUB after closing menus')
        host.closeWeReadUI=close;first.switchDocument=switch
        return selection_switched
    end
    local other_backup=input.duplicate..'.original-before-picker-dispatch'
    local replacement_switched=select_during_close(function()
        assert(os.rename(input.duplicate,other_backup))
        local saved=assert(io.open(other_backup,'rb'))
        local changed_file=assert(io.open(input.duplicate,'wb'))
        assert(changed_file:write(assert(saved:read('*a'))))
        assert(saved:close() and changed_file:close())
    end)
    local late_message=UI:getTopmostVisibleWidget()
    assert(not replacement_switched and opened==1 and Reader.instance==first and first.document==document
        and first.document:getXPointer()==anchor and not host.busy_message and late_message and late_message.text==changed,
        'the saved E-Ink picker handed a same-byte replacement to KOReader after closing menus')
    UI:close(late_message)
    assert(os.rename(other_backup,input.duplicate))
    local previous_scope=host.settings:get_auth_scope()
    local scope_switched=select_during_close(function()
        host.settings:_advance_auth_epoch();host.settings:flush()
        assert(not host.settings:auth_scope_matches(previous_scope))
    end)
    assert(not scope_switched and opened==2 and Reader.instance==first and first.document==document
        and first.document:getXPointer()==anchor and not host.busy_message,
        'the saved E-Ink picker opened a chapter after its account session changed')
    menu=picker(true)
    menu:onGotoPage(1);menu:onMenuSelect(menu.item_table[1])
    pump(function() return Reader.instance and Reader.instance~=first and Reader.instance.document.file==input.duplicate end,
        'open the separate retained copy')
    assert(opened==3 and not host._native_direct_reading,'the separate identical copy could not be opened after retry')
    assert(requests[0]==0,'saved chapter picker attempted HTTP')
    print('WEREAD_DIRECT_SAVED_PICKER='..json.encode{ok=true,network_blocked=true,
        replacement_refused=true,late_replacement_refused=true,late_scope_refused=true,requests=tonumber(requests[0])})
    os.exit(0)
end
if input.search_recovery then
    local function catalog_path(path) return assert(path:match('^(.+)/[^/]+$'))..'/catalog.txt' end
    local function read(path)
        local file=assert(io.open(path,'rb'));local data=assert(file:read('*a'));assert(file:close());return data
    end
    local function write(path,data)
        local file=assert(io.open(path,'wb'));assert(file:write(data));assert(file:close())
    end
    local cache=require('weread.lib.native_direct_cache')
    local function live() return true end
    local function identify(path) return assert(cache.identify(settings,'12345678',path,live)) end
    local source,other=identify(input.first),identify(input.other_catalog)
    assert(source.book_version==other.book_version and source.source_catalog_sha256~=other.source_catalog_sha256)
    local duplicate_catalog=catalog_path(input.duplicate)
    local raw_catalog=read(duplicate_catalog)
    assert(os.remove(catalog_path(input.first)) and os.remove(duplicate_catalog))
    local candidate=identify(input.duplicate)
    assert(not candidate.catalog_sha256 and candidate.source_catalog_sha256==source.source_catalog_sha256)
    local bad_catalog=assert(raw_catalog:match('^(.-)catalog_digest='))
    bad_catalog=bad_catalog:gsub('\ncatalog=[a-f0-9]+\n','\ncatalog='..other.source_catalog_sha256..'\n')
    write(duplicate_catalog,bad_catalog..'catalog_digest='..require('weread.lib.crypto').sha256_hex(bad_catalog)..'\n')
    assert(identify(input.duplicate).catalog_sha256==other.source_catalog_sha256)
    assert(not cache.open_search(settings,'12345678',candidate,live),'a conflicting catalog installed after enumeration was searched')
    assert(os.remove(duplicate_catalog))
    local Search=require('weread.ui.native_direct_search')
    local tr=require('weread.lib.plugin_util').tr
    local function search(keyword)
        quick(host,'search_cached')
        pump(function() return host._native_direct_search and host._native_direct_search.input end,'input')
        local owner=assert(host._native_direct_search)
        owner.input:setInputText(keyword);owner.input.buttons[1][2].callback()
        return owner
    end
    local function find_item(menu,text)
        for _,row in ipairs(menu.item_table) do if row.text==text then return row end end
    end
    local original_bytes=read(input.second)
    write(input.second,original_bytes..'corrupt')
    local lfs=require('libs/libkoreader-lfs')
    local function copy_directory(path) return assert(path:match('^(.+)/[^/]+$')) end
    local book_directory=assert(copy_directory(input.first):match('^(.+)/[^/]+$'))
    local excluded,excluded_dirs={},{}
    local sha256=require('weread.lib.crypto').sha256_hex
    local xhtml='<html><body><p>Synthetic recovery candidate in another edition.</p></body></html>'
    for index=1,33 do
        local uid=tostring(100+index)
        local edition=source.book_version+(index<=16 and 1 or 0)
        local catalog=index==33 and source.source_catalog_sha256 or other.source_catalog_sha256
        local published=assert(cache.publish(settings,'12345678',{book_id=source.book_id,title='Fixture',author='Fixture'},
            {chapterUid=uid,chapterIdx=100+index,title='Recovery candidate'},
            {book_id=source.book_id,chapter_uid=uid,book_version=edition,source_sha256=sha256(xhtml),
                catalog_sha256=catalog,reading_catalog_sha256=catalog,missing_images=0,xhtml=xhtml,assets={},css='',
                source_channel='eink',coordinate_source_authoritative=false},live))
        local dir=copy_directory(published.path)
        assert(os.remove(dir..'/entry.txt'))
        if index==33 then -- Matching catalog, but no valid recovery proof.
            write(dir..'/entry-recovery.txt','truncated')
        end
        local name=assert(dir:match('/([^/]+)$'))
        excluded[#excluded+1]=name;excluded_dirs[name]=true
    end
    local target_index=copy_directory(input.duplicate)..'/entry.txt'
    write(target_index,'truncated')
    -- Exercise the worst traversal order without relying on filesystem hashing.
    local original_dir=lfs.dir
    lfs.dir=function(path)
        if path~=book_directory then return original_dir(path) end
        local names={}
        for _,name in ipairs(excluded) do names[#names+1]=name end
        for name in original_dir(path) do if not excluded_dirs[name] then names[#names+1]=name end end
        local index=0
        return function() index=index+1;return names[index] end
    end
    local list=cache.list
    cache.list=function(...)
        local rows,present,incomplete=list(...)
        if rows then
            for i=1,math.floor(#rows/2) do rows[i],rows[#rows-i+1]=rows[#rows-i+1],rows[i] end
        end
        return rows,present,incomplete
    end
    local owner=search('paragraph 50')
    pump(function() return owner.finished and not owner.job end,'offline search')
    cache.list=list
    lfs.dir=original_dir
    assert(owner.checked==2 and owner.unavailable==0 and #owner.value==2
        and first.document:isXPointerInCurrentPage(anchor),
        'unsuitable recoverable copies used up the budget before the current edition was searched')
    assert(read(target_index)~='truncated' and read(copy_directory(input.duplicate)..'/entry-corrupt-1.txt')=='truncated')
    assert(find_item(owner.menu,tr('Some saved E-Ink chapter indexes could not be recovered. Results may be incomplete.')),
        'unverifiable material was omitted without reporting incomplete search coverage')
    local parked=home..'/excluded-index-copies';assert(lfs.mkdir(parked))
    for _,name in ipairs(excluded) do
        local dir=book_directory..'/'..name
        assert(not lfs.attributes(dir..'/entry.txt'),'search rebuilt an index outside the edition or without proof')
        assert(os.rename(dir,parked..'/'..name))
    end
    assert(source.copy>0 and owner.value[1].entry.chapter_uid==source.chapter_uid and owner.value[1].entry.copy==source.copy,
        'same-chapter search chose a different copy from the one in the reader')
    assert(owner.value[2].entry.chapter_uid=='38' and owner.value[2].entry.copy==candidate.copy,
        'search did not use the intact duplicate')
    local format=require('ffi/util').template
    local coverage=tr('Indexed downloads cover %1 of %2 chapters in the saved catalog, with %3 still unindexed.')
    local unavailable=tr('Chapter list unavailable; only indexed downloads were searched.')
    assert(find_item(owner.menu,format(coverage,2,3,1)) and not find_item(owner.menu,unavailable),
        'saved catalog did not report unique chapters and the missing download')
    local same_chapter=owner.value[1]
    local same_chapter_row=assert(find_item(owner.menu,same_chapter.title..' · '..same_chapter.hit.context))
    dofile(assert(arg[1])..'/spec/koreader/native_direct_search_identity_probe.lua')(
        first,owner,same_chapter_row,pump)
    local refine=dofile(assert(arg[1])..'/spec/koreader/refine_downloaded_search_probe.lua')
    refine(host,'_native_direct_search',pump)
    Search.cancel(host)
    local db=assert(host.library_db:open())
    db:exec("UPDATE native_direct_catalog_estimate SET payload='{}'")
    db:close()
    assert(os.remove(target_index))
    local fallback=search('paragraph 50')
    pump(function() return fallback.finished and not fallback.job end,'search without a valid saved catalog')
    assert(fallback.checked==2 and #fallback.value==2 and find_item(fallback.menu,unavailable)
        and not find_item(fallback.menu,format(coverage,2,3,1)),
        'corrupt catalog hid saved text or claimed unverified coverage')
    assert(read(target_index)~='truncated' and not find_item(fallback.menu,
        tr('Some saved E-Ink chapter indexes could not be recovered. Results may be incomplete.')),
        'a missing index with a verified receipt was not recovered cleanly')
    Search.cancel(host)
    write(input.second,original_bytes)
    local search_limit=Search.MAX_RESULTS;Search.MAX_RESULTS=2
    local keyword='Chapter 38 native marker'
    local library=require('weread.lib.native_direct_search')
    local expected=library.scan(settings,'12345678',candidate,keyword,1,false,live,{max_hits=4})
    assert(expected.hits and #expected.hits==4 and expected.render_sha256)
    local paged=search(keyword)
    pump(function() return paged.limit and not paged.job end,'first result batch')
    local first_batch=paged.value
    assert(#first_batch==2 and first_batch[1].entry.copy==0 and first_batch[2].hit.byte==expected.hits[2].byte
        and first_batch[2].hit.render_sha256==expected.render_sha256 and paged.render_sha256==expected.render_sha256,
        'first batch did not pin the rendered search position')
    write(input.second,original_bytes..'corrupt')
    local continuation=find_item(paged.menu,tr('Search next batch (keeps only the previous batch)'))
    paged.menu:onMenuSelect(assert(continuation))
    pump(function() return paged.batch==2 and paged.limit and not paged.job end,'resumed result batch')
    assert(paged.previous==first_batch and paged.unavailable==0 and #paged.value==2 and paged.value[1].entry.copy==candidate.copy
        and paged.value[1].hit.byte==expected.hits[3].byte and paged.value[2].hit.byte==expected.hits[4].byte,
        'switching copies during the search repeated or skipped a result')
    local resumed=paged.value[1]
    local resolved=library.find_hit(settings,'12345678',resumed.entry,keyword,resumed.hit,false,live)
    assert(resolved.path==input.duplicate and resolved.hit.anchor.co==expected.hits[3].anchor.co,
        'the continued result could not be located in the working copy')
    Search.MAX_RESULTS=search_limit
    paged.menu:onMenuSelect(assert(find_item(paged.menu,tr('Show previous result batch'))))
    pump(function() return paged.show_previous end,'previous result batch')
    local hit=first_batch[2]
    local item=assert(find_item(paged.menu,hit.title..' · '..hit.hit.context))
    local duplicate_bytes=read(input.duplicate)
    write(input.duplicate,duplicate_bytes..'corrupt')
    paged.menu:onMenuSelect(item)
    pump(function() return not host._native_direct_search_open end,'unavailable result')
    local notice=assert(UI:getTopmostVisibleWidget())
    assert(notice.text==tr('Could not locate this downloaded search result. The cached chapter may have changed.')
        and host._native_direct_search==paged and paged.previous==first_batch and paged.show_previous and not paged.navigation
        and Reader.instance==first and first.document:isXPointerInCurrentPage(anchor),
        'losing both copies moved the reader or discarded the previous batch')
    UI:close(notice)
    write(input.duplicate,duplicate_bytes)
    paged.menu:onMenuSelect(item)
    pump(function() return Reader.instance and Reader.instance~=first and Reader.instance.document.file==input.duplicate end,'open result')
    local active=assert(Reader.instance);local active_host=assert(active.weread)
    pump(function() return not active_host._native_direct_search_incoming and not active_host._native_direct_search_open end,'locate result')
    local identity=require('weread.lib.book_file_identity').read_document(active.document,candidate.book_id)
    local index=assert(require('weread.lib.source_dom').open_direct_prepared(active.document,candidate.book_id,candidate.chapter_uid,
        identity,{is_current=live}))
    local target=assert(index:locate_anchor(hit.hit.anchor))
    assert(active.document:isXPointerInCurrentPage(target.xpointer) and not active_host:detectWeReadBook(),
        'search did not open the matched page or granted Web position authority')
    print('WEREAD_DIRECT_SEARCH_RECOVERY='..json.encode{ok=true,network_blocked=true,catalog_scoped=true,
        duplicate_opened=true,paged_resume=true,previous_hit_recovered=true,list_preserved=true,open_file_preserved=true})
    os.exit(0)
end
if input.catalog_recovery then
    local function catalog_path(path) return assert(path:match('^(.+)/[^/]+$'))..'/catalog.txt' end
    local source_ref,target_ref=catalog_path(input.first),catalog_path(input.second)
    local cache=require('weread.lib.native_direct_cache')
    local function identify(path) return assert(cache.identify(settings,'12345678',path,function() return true end)) end
    local source,target=identify(input.first),identify(input.second)
    assert(source.source_catalog_sha256==source.catalog_sha256 and target.source_catalog_sha256==source.catalog_sha256,
        'test copies have no independent reading catalog digest')
    local sha256=require('weread.lib.crypto').sha256_hex
    local other_digest=sha256('Synthetic competing reading catalog')
    local function write_catalog(path,digest)
        local file=assert(io.open(path,'rb'))
        local before=assert(file:read('*a'));assert(file:close())
        local payload=assert(before:match('^(.-)catalog_digest='))
        local changed,count=payload:gsub('\ncatalog=[0-9a-f]+\n','\ncatalog='..digest..'\n')
        assert(count==1)
        local bytes=changed..'catalog_digest='..sha256(changed)..'\n'
        file=assert(io.open(path,'wb'));assert(file:write(bytes));assert(file:close())
        return bytes
    end
    local unrelated='<html><body><p>Synthetic chapter from a different catalog.</p></body></html>'
    local foreign=assert(cache.publish(settings,'12345678',{book_id=target.book_id,title='Different edition',author='Fixture'},
        {chapterUid=target.chapter_uid,chapterIdx=target.chapter_idx,title='Different chapter',catalog_order=target.catalog_order,
            catalog_count=target.catalog_count,catalog_prev=target.catalog_prev,catalog_next=target.catalog_next},
        {book_id=target.book_id,chapter_uid=target.chapter_uid,book_version=target.book_version,source_sha256=sha256(unrelated),
            catalog_sha256=other_digest,reading_catalog_sha256=other_digest,missing_images=0,xhtml=unrelated,assets={},css='',
            source_channel='eink',coordinate_source_authoritative=false},function() return true end))
    write_catalog(catalog_path(foreign.path),source.source_catalog_sha256)
    local foreign_entry=identify(foreign.path)
    assert(foreign_entry.catalog_sha256==source.source_catalog_sha256 and foreign_entry.source_catalog_sha256==other_digest,
        'the competing copy does not have a conflicting chapter record')
    local function change_chapter(id,path)
        local active=assert(Reader.instance)
        assert(active.weread:isNetworkConnected()==catalog_link,'reader did not see the configured link state')
        quick(active.weread,id)
        pump(function() return Reader.instance~=active and Reader.instance and Reader.instance.document.file==path end,id..' reopen')
        assert(not Reader.instance.weread:detectWeReadBook(),'catalog recovery granted Web position authority')
    end
    local function show_progress(number)
        local active=assert(Reader.instance).weread
        quick(active,'reader_progress')
        pump(function() return active._weread_reader_progress end,'progress panel')
        local progress=active._weread_reader_progress
        local util=require('weread.lib.plugin_util')
        local caption=util.T(util.tr('Chapter %1 / %2'),tostring(number or 2),'3')
        local labeled=progress.dialog.title:find(caption,1,true)~=nil
        assert(labeled==(number~=nil),'wrong chapter number after an offline progress lookup')
        if number and input.weighted_catalog then
            assert(progress.whole_estimate and math.abs(progress.whole_estimate-(100*(number-1)+progress.snapshot.percent)/3)<1e-7,
                'offline progress did not restore the whole-book estimate')
        else
            assert(not progress.whole_estimate,'an incomplete catalog produced an estimate')
        end
        return progress.dialog
    end
    assert(os.remove(target_ref))
    change_chapter('next_chapter',input.second)
    assert(not identify(input.second).catalog_sha256,'opening the target rewrote its catalog reference')
    local second=assert(Reader.instance)
    local second_host=second.weread
    pump(function()
        local ctx=second_host._native_direct_reconnect
        return ctx and ctx.entry and ctx.reminder_loaded
    end,'offline progress ready')
    second.rolling:onGotoPage(3);second_host:onPageUpdate()
    local viewport=assert(require('weread.lib.reader_progress_context').capture(second_host))
    assert(require('weread.ui.native_direct_reconnect').checkpoint(second_host,false,true))
    local _,estimates=second_host.library_db:getShelfProgress({'42'},true)
    local estimate=estimates and estimates['42']
    if input.weighted_catalog then
        assert(estimate and math.abs(estimate-(100+viewport.percent)/3)<1e-7,
            'offline reminder did not save the recovered estimate')
    else
        assert(not estimate,'offline reminder saved an unverified estimate')
    end
    local progress=show_progress(2)
    local previous=assert(progress:getButtonById('progress_previous_chapter'))
    assert(previous.enabled~=false);previous:onTapSelectButton()
    pump(function() return Reader.instance~=second and Reader.instance and Reader.instance.document.file==input.first end,
        'previous chapter from progress')
    assert(Reader.instance.document:isXPointerInCurrentPage(anchor),'catalog recovery lost the current saved page')
    local conflicted=write_catalog(source_ref,other_digest)
    assert(identify(input.first).catalog_sha256==other_digest)
    progress=show_progress(1)
    assert(progress:getButtonById('progress_previous_chapter').enabled==false)
    UI:close(progress)
    catalog_link=true
    change_chapter('next_chapter',input.second)
    catalog_link=false
    assert(not io.open(target_ref,'rb'),'catalog recovery repaired the sidecar in place')
    local unchanged=assert(io.open(source_ref,'rb'));assert(unchanged:read('*a')==conflicted);unchanged:close()
    local active=Reader.instance
    local db=assert(active.weread.library_db:open())
    db:exec('DELETE FROM native_direct_catalog_estimate');db:close()
    UI:close(show_progress())
    quick(active.weread,'previous_chapter')
    pump(function() return active.weread._native_direct_reading and active.weread._native_direct_reading.menu end,'saved-list fallback')
    local menu=assert(active.weread._native_direct_reading.menu)
    assert(Reader.instance==active and menu.subtitle==require('weread.lib.plugin_util').tr('Chapter order is unavailable offline'),
        'missing matching catalog did not leave the current chapter open with a saved-list fallback')
    print('WEREAD_DIRECT_CATALOG_RECOVERY='..json.encode{ok=true,network_blocked=true,roundtrip=true,list_fallback=true,
        progress_recovered=true,conflicting_reference_recovered=true,weighted_estimate=input.weighted_catalog==true})
    os.exit(0)
end
-- Exercise the installed plugin's reconnect reminder without allowing any
-- network request or account write. The position entry is still resolved by
-- the actual cache worker before the separately tested position flow starts.
local old_sync=host.settings:get('sync',{})
host.settings:set('sync',{pull_on_open=true})
local online=true
host.isNetworkConnected=function() return online end
host.isNetworkOnline=function() return online end
pump(function()
    local ctx=host._native_direct_reconnect
    return ctx and ctx.entry and ctx.reminder_loaded
end,'verified cached chapter')
local reconnect=assert(host._native_direct_reconnect)
local position=require('weread.ui.native_direct_position');local old_start=position.start;local selected
position.start=function(_,entry,options) selected={entry=entry,options=options};return true end
for index,action in ipairs({'cloud','upload'}) do
    online=false;host:onNetworkDisconnected()
    first.rolling:onGotoPage(index==1 and 3 or 2);host:onPageUpdate()
    online=true;host:onNetworkConnected()
    pump(function() return reconnect.dialog end,'saved reconnect choice')
    local saved=assert(require('weread.lib.native_direct_pending').read(host.library_db,host.settings,
        reconnect.scope,reconnect.entry,function() return host._native_direct_reconnect==reconnect end))
    assert(first.document:isXPointerInCurrentPage(saved.xpointer),'reconnect offered a choice before saving the current page')
    local dialog=reconnect.dialog
    UI:forceRePaint();assert(dialog:getContentSize().h<=Device.screen:getHeight(),'reconnect prompt exceeded screen')
    local button=assert(dialog:getButtonById('reconnect_'..action));button:onTapSelectButton()
    pump(function() return selected~=nil end)
    assert(selected.entry.book_id=='42' and selected.entry.chapter_uid=='37' and selected.options[action]==true,
        'reconnect choice did not reach verified native chapter')
    selected=nil
end
position.start=old_start;host.settings:set('sync',old_sync)
first.rolling:onGotoPage(2);UI:forceRePaint();assert(first.document:isXPointerInCurrentPage(anchor))
-- Search the real cached EPUB without network and independently resolve the
-- result in CREngine. Search coordinates remain local, not upload authority.
local cache=require('weread.lib.native_direct_cache')
local current=function() return Reader.instance==first and first.document.file==input.first end
local entry=assert(cache.identify(host.settings,'12345678',input.first,current))
local found=require('weread.lib.native_direct_search').scan(host.settings,'12345678',entry,'paragraph 50',1,false,current)
assert(found.complete and #found.hits==1 and found.hits[1].chapter_uid==entry.chapter_uid)
local identity=require('weread.lib.book_file_identity').read_document(first.document,entry.book_id)
local index=assert(require('weread.lib.source_dom').open_direct_prepared(first.document,entry.book_id,entry.chapter_uid,
    identity,{is_current=current}))
local point=assert(index:locate_anchor(found.hits[1].anchor))
assert(point.file_id==entry.file_id and point.chapter_uid==entry.chapter_uid and point.xpointer)
assert(first.document:isXPointerInCurrentPage(anchor),'search moved the page')
quick(host,'reader_display')
pump(function() return host._weread_reader_display~=nil end)
local display=assert(host._weread_reader_display).dialog
UI:forceRePaint();assert(display:getContentSize().h<=Device.screen:getHeight(),'native display panel exceeded the screen')
assert(display:getButtonById('display_frontlight'),'native chapter omitted frontlight controls')
assert(display:getButtonById('display_full_refresh')):onTapSelectButton()
UI:forceRePaint()
assert(not host._weread_reader_display and first.document:isXPointerInCurrentPage(anchor),
    'native display refresh did not return to the same chapter page')
do
    local connected=host.isNetworkConnected
    host.isNetworkConnected=function() return false end
    local saved_books,saved_groups=host.library_db:getShelf()
    assert(host.library_db:cacheShelf({{bookId=entry.book_id,title='Synthetic',finishReading=0}},{}))
    local Finished=require('weread.ui.finish_offline')
    local labels=require('weread.lib.plugin_util').tr
    local function row(label)
        for _,item in ipairs(assert(host._shelf_state_menu).item_table) do
            if item.text==labels(label) then return item end
        end
        error('missing reader shelf status row '..label)
    end
    quick(host,'shelf_status')
    pump(function() return host._shelf_state_menu~=nil end)
    assert(not host._native_direct_navigation and not host._book_detail_view
        and row('Finished reading').mandatory==labels('No'),'native reader opened the wrong shelf entry')
    row('Change finished mark').callback()
    assert(host._finish_offline_dialog).ok_callback()
    local queued=assert(Finished.get(host,entry.book_id))
    assert(queued.phase=='queued' and queued.desired and row('Finished reading').mandatory:find(labels('Pending sync'),1,true),
        'native reader did not save the pending offline mark')
    assert(host.library_db:getShelfStatus(entry.book_id).book.finishReading==0,
        'offline change overwrote the saved cloud flag')
    UI:close(UI:getTopmostVisibleWidget())
    row('Change finished mark').callback()
    assert(host._finish_offline_dialog).ok_callback()
    assert(not Finished.get(host,entry.book_id),'cancelling the pending change left a record')
    UI:close(UI:getTopmostVisibleWidget());host:cancelShelfState()
    assert(UI:getTopmostVisibleWidget()==first and first.document:isXPointerInCurrentPage(anchor),
        'offline status change lost the native book page')
    assert(host.library_db:cacheShelf(saved_books or {},saved_groups or {}))
    host.isNetworkConnected=connected
end
quick(host,'reader_progress')
pump(function() return host._weread_reader_progress~=nil end)
local progress=assert(host._weread_reader_progress)
UI:forceRePaint()
local util=require('weread.lib.plugin_util')
assert(progress.dialog.title:find(util.tr('Current chapter file'),1,true)
    and progress.dialog.title:find(util.T(util.tr('Chapter %1 / %2'),'1','3'),1,true),
    'native chapter progress was mislabeled')
assert(progress.whole_estimate and math.abs(progress.whole_estimate-progress.snapshot.percent/3)<1e-7,
    'saved native catalog did not provide the correct estimate')
assert(progress.dialog:getContentSize().h<=Device.screen:getHeight(),'native progress panel exceeded the screen')
assert(progress.dialog:getButtonById('progress_previous_chapter').enabled==false)
local next_button=assert(progress.dialog:getButtonById('progress_next_chapter'))
assert(next_button.enabled~=false);next_button:onTapSelectButton()
pump(function() return Reader.instance and Reader.instance~=first and Reader.instance.document.file==input.second end)
local second=Reader.instance;host=assert(second.weread)
assert(not host:detectWeReadBook() and not host._current_weread_book_id)
do
    local perpage=G_reader_settings:readSetting('items_per_page')
    local font_size=G_reader_settings:readSetting('items_font_size')
    local connected=host.isNetworkConnected
    local access=require('weread.lib.native_read_access')
    local capture=access.capture
    local second_point=assert(second.document:getXPointer())
    G_reader_settings:saveSetting('items_per_page',1)
    G_reader_settings:saveSetting('items_font_size',20)
    -- The saved-only route must not depend on the network status or E-Ink grant.
    host.isNetworkConnected=function() return true end
    access.capture=function() error('saved-only chapter list read the online grant') end
    quick(host,'saved_chapters')
    pump(function()
        return host._native_direct_reading and host._native_direct_reading.menu
    end)
    local ctx=host._native_direct_reading
    local menu=ctx.menu
    local prefix=util.tr('Current chapter')..' · '
    assert(ctx.offline and menu.page==2 and menu.item_table[2].text:find(prefix,1,true)==1
        and not menu.item_table[1].text:find(prefix,1,true) and second.document.file==input.second,
        'offline reader did not open the catalog at its current chapter file')
    menu:onGotoPage(1)
    menu:onLeftButtonTap()
    local input_dialog=assert(menu._shelf_popup)
    input_dialog:setInputText('３８')
    input_dialog.buttons[1][2].callback()
    assert(#menu.item_table==1 and menu.item_table[1].chapter_index==2
        and menu.item_table[1].text:find(prefix,1,true)==1,'chapter ID search did not find the same chapter')
    menu:onLeftButtonTap()
    input_dialog=assert(menu._shelf_popup)
    input_dialog:setInputText('no matching synthetic chapter')
    input_dialog.buttons[1][2].callback()
    assert(menu.page==1 and not menu.item_table[1].select_enabled)
    menu:onLeftButtonTap()
    assert(menu._shelf_popup).buttons[1][1].callback()
    assert(menu.page==1 and menu.item_table[2].text:find(prefix,1,true)==1,
        'clearing offline chapter search did not restore the page before searching')
    menu:onClose()
    assert(not host._book_detail_view and not host._native_direct_reading and not host.busy_message
        and UI:getTopmostVisibleWidget()==second and second.document:isXPointerInCurrentPage(second_point),
        'closing the offline catalog did not return directly to the same reading page')
    host.isNetworkConnected=function() return false end
    quick(host,'chapter_list')
    pump(function() return host._native_direct_reading and host._native_direct_reading.menu end)
    ctx=host._native_direct_reading
    assert(ctx.offline and ctx.menu.page==2 and ctx.menu.item_table[2].text:find(prefix,1,true)==1,
        'the regular chapter list no longer opens the saved catalog offline')
    ctx.menu:onClose()
    access.capture=capture
    host.isNetworkConnected=connected
    G_reader_settings:saveSetting('items_per_page',perpage)
    G_reader_settings:saveSetting('items_font_size',font_size)
end
quick(host,'reader_progress')
pump(function() return host._weread_reader_progress~=nil end)
progress=assert(host._weread_reader_progress)
assert(progress.whole_estimate and math.abs(progress.whole_estimate-(100+progress.snapshot.percent)/3)<1e-7,
    'second chapter estimate did not follow catalog weights')
UI:close(progress.dialog)
local db=assert(host.library_db:open())
local original_catalogs={}
local catalog_stmt=db:prepare('SELECT rowid,payload FROM native_direct_catalog_estimate')
while true do
    local row=catalog_stmt:step();if not row then break end
    original_catalogs[#original_catalogs+1]=row
end
catalog_stmt:close()
db:exec("UPDATE native_direct_catalog_estimate SET payload='corrupt'");db:close()
quick(host,'reader_progress')
pump(function() return host._weread_reader_progress~=nil end)
progress=assert(host._weread_reader_progress)
assert(not progress.whole_estimate and progress.dialog.title:find(util.tr('Whole-book estimate unavailable.'),1,true),
    'corrupt catalog was used for a progress estimate')
db=assert(host.library_db:open())
catalog_stmt=db:prepare('UPDATE native_direct_catalog_estimate SET payload=? WHERE rowid=?')
for _,row in ipairs(original_catalogs) do catalog_stmt:reset():bind(row[2],row[1]):step() end
catalog_stmt:close();db:close()
local previous=assert(progress.dialog:getButtonById('progress_previous_chapter'))
assert(previous.enabled~=false);previous:onTapSelectButton()
pump(function() return Reader.instance and Reader.instance~=second and Reader.instance.document.file==input.first
    and Reader.instance.weread and (Reader.instance.weread._reader_session_gen or 0)>0 end)
local reopened=Reader.instance;host=assert(reopened.weread);UI:forceRePaint()
assert(reopened.document:isXPointerInCurrentPage(anchor),'local page was not restored after chapter return')
assert(not host:detectWeReadBook() and not host._current_weread_book_id)
G_reader_settings:saveSetting('end_document_action','next_file')
assert(host:handleEndOfBook({}))
pump(function() return Reader.instance and Reader.instance~=reopened and Reader.instance.document.file==input.second end)
local before_search=Reader.instance;host=assert(before_search.weread)
assert(not host:detectWeReadBook())
do
    local current_point=assert(before_search.document:getXPointer())
    local is_connected=host.isNetworkConnected
    host.isNetworkConnected=function() return false end
    local function cancel_saved_fallback()
        pump(function() return host._native_direct_reading and host._native_direct_reading.menu end)
        local ctx=host._native_direct_reading
        assert(Reader.instance==before_search and before_search.document:getXPointer()==current_point
            and ctx.offline and #ctx.menu.item_table==2 and ctx.menu.subtitle==util.tr('Chapter unavailable offline'),
            'missing next chapter did not preserve the open native reader')
        ctx.menu:onClose()
        assert(not host._native_direct_reading and not host.busy_message and UI:getTopmostVisibleWidget()==before_search)
    end
    quick(host,'reader_progress')
    pump(function() return host._weread_reader_progress~=nil end)
    local next_saved=assert(host._weread_reader_progress.dialog:getButtonById('progress_next_chapter'))
    UI:forceRePaint();assert(next_saved.enabled~=false);next_saved:onTapSelectButton()
    cancel_saved_fallback()
    assert(host:handleEndOfBook({}))
    cancel_saved_fallback()
    host.isNetworkConnected=is_connected
end
do
    local search_ui=require('weread.ui.native_direct_search')
    local limit=search_ui.MAX_RESULTS
    local function query(keyword,batch_size)
        search_ui.MAX_RESULTS=batch_size
        quick(host,'search_cached')
        pump(function() return host._native_direct_search and host._native_direct_search.input end)
        local search_owner=host._native_direct_search
        search_owner.input:setInputText(keyword);search_owner.input.buttons[1][2].callback()
        pump(function() return not search_owner.job and (search_owner.finished or search_owner.limit) end)
        return search_owner
    end
    local function next_batch(search_owner)
        local label=util.tr('Search next batch (keeps only the previous batch)')
        for _,row in ipairs(search_owner.menu.item_table) do
            if row.text==label then search_owner.menu:onMenuSelect(row);return end
        end
        error('next result batch action missing')
    end
    local function check_hits(values,first_paragraph)
        assert(#values==17,'native result batch exceeded or fell short of its capacity')
        for offset,value in ipairs(values) do
            local marker='native marker, paragraph '..tostring(first_paragraph+offset-1)..'.'
            assert(value.entry.chapter_uid=='37' and value.hit.context:find(marker,1,true),
                'the continued result batch omitted or repeated a paragraph')
        end
    end
    local paged=query('native marker',17)
    local first_batch=paged.value
    check_hits(first_batch,1)
    next_batch(paged)
    assert(paged.value==first_batch,'starting a continuation hid the current results')
    pump(function() return not paged.job and paged.limit and paged.batch==2 end)
    assert(paged.previous==first_batch)
    check_hits(paged.value,18)
    search_ui.cancel(host)
    local last=query('Chapter 37 native marker, paragraph 50.',1)
    assert(last.limit and #last.value==1)
    first_batch=last.value
    next_batch(last)
    pump(function() return not last.job and last.finished end)
    assert(last.value==first_batch and last.batch==1 and not last.previous and not last.limit,
        'a later chapter without matches created an empty batch')
    search_ui.cancel(host)
    search_ui.MAX_RESULTS=limit
end
quick(host,'search_cached')
pump(function() return host._native_direct_search and host._native_direct_search.input end)
local owner=host._native_direct_search
owner.input:setInputText('paragraph 50');owner.input.buttons[1][2].callback()
pump(function() return owner.finished and not owner.job end)
assert(owner.checked==2 and owner.unavailable==0 and #owner.value==2,'saved chapters were not searched')
local wanted
for _,value in ipairs(owner.value) do if value.entry.chapter_uid=='37' then wanted=value end end
assert(wanted)
local item
for _,row in ipairs(owner.menu.item_table) do
    if row.text==wanted.title..' · '..wanted.hit.context then item=row end
end
assert(item,'search result missing from reader menu')
local function replace_before_navigation(host_instance,target,final_check)
    local Worker=require('weread.lib.memory_worker')
    local start=Worker.start
    local replaced=false
    Worker.start=function(worker,task,callback,...)
        local ctx=host_instance._native_direct_search_open
        if ctx and ctx.worker==worker then
            return start(worker,task,function(value)
                if value and value.file and (value.hit==nil)==final_check then
                    assert(value.file.open_snapshot and value.file.archive_digest)
                    local original=assert(io.open(target,'rb'))
                    local bytes=assert(original:read('*a'));assert(original:close())
                    local replacement=assert(io.open(target..'.replacement','wb'))
                    assert(replacement:write(bytes));assert(replacement:close())
                    assert(os.rename(target..'.replacement',target))
                    replaced=true;Worker.start=start
                end
                callback(value)
            end,...)
        end
        return start(worker,task,callback,...)
    end
    return function()
        Worker.start=start
        assert(replaced,'the cache was not replaced after the expected worker check')
    end
end
local function close_search_notice()
    local notice=assert(UI:getTopmostVisibleWidget())
    assert(notice.text==util.tr('Could not locate this downloaded search result. The cached chapter may have changed.'))
    UI:close(notice)
end
do
    local menu,items,menu_page=owner.menu,owner.menu.item_table,owner.menu.page
    local current_point=assert(before_search.document:getXPointer())
    local file=assert(io.open(input.first,'rb'));local original_bytes=assert(file:read('*a'));assert(file:close())
    file=assert(io.open(input.first,'ab'));assert(file:write('corrupt'));assert(file:close())
    local function results_preserved()
        assert(host._native_direct_search==owner and owner.menu==menu and menu.item_table==items and menu.page==menu_page
            and not owner.navigation and Reader.instance==before_search and before_search.document:getXPointer()==current_point,
            'opening or cancelling a stale search hit changed the reader or lost the results')
    end
    menu:onMenuSelect(item)
    assert(host._native_direct_search_open,'changed result did not reach the cache check')
    pump(function() return not host._native_direct_search_open end)
    results_preserved()
    close_search_notice()
    file=assert(io.open(input.first,'wb'));assert(file:write(original_bytes));assert(file:close())
    local did_replace=replace_before_navigation(host,input.first,false)
    menu:onMenuSelect(item)
    pump(function() return not host._native_direct_search_open end)
    did_replace()
    results_preserved()
    close_search_notice()
    menu:onMenuSelect(item)
    assert(host.busy_message):onTapClose()
    results_preserved()

    local saved=input.first..'.verified'
    local close=host.closeWeReadUI
    local replaced_at_dispatch=false
    function host:closeWeReadUI(...)
        self.closeWeReadUI=close
        close(self,...)
        assert(os.rename(input.first,saved))
        local substitute=assert(io.open(input.first,'wb'))
        assert(substitute:write(original_bytes));assert(substitute:close())
        replaced_at_dispatch=true
    end
    menu:onMenuSelect(item)
    pump(function() return replaced_at_dispatch and not host._native_direct_search_open end)
    results_preserved()
    close_search_notice()
    assert(os.rename(saved,input.first))
end
owner.menu:onMenuSelect(item)
pump(function() return Reader.instance and Reader.instance~=before_search and Reader.instance.document.file==input.first end)
local searched=Reader.instance;local search_host=assert(searched.weread)
pump(function() return not search_host._native_direct_search_incoming and not search_host._native_direct_search_open end)
local check=function() return Reader.instance==searched and searched.document.file==input.first end
local verified_entry=assert(cache.identify(search_host.settings,'12345678',input.first,check))
local verified_identity=require('weread.lib.book_file_identity').read_document(searched.document,verified_entry.book_id)
local verified_index=assert(require('weread.lib.source_dom').open_direct_prepared(searched.document,verified_entry.book_id,
    verified_entry.chapter_uid,verified_identity,{is_current=check}))
local target=assert(verified_index:locate_anchor(wanted.hit.anchor))
assert(searched.document:isXPointerInCurrentPage(target.xpointer),'cross-chapter search opened the wrong page')
quick(search_host,'search_cached')
pump(function() return search_host._native_direct_search and search_host._native_direct_search.input end)
local cancelled=search_host._native_direct_search
cancelled.input:setInputText('paragraph');cancelled.input.buttons[1][2].callback()
searched.rolling:onGotoPage(1)
pump(function() return not search_host._native_direct_search end)
assert(Reader.instance==searched and searched.document.file==input.first,'search cancellation changed chapter')
quick(search_host,'search_cached')
pump(function() return search_host._native_direct_search and search_host._native_direct_search.input end)
local same=search_host._native_direct_search
same.input:setInputText('paragraph 80');same.input.buttons[1][2].callback()
pump(function() return same.finished and not same.job end)
local same_hit
for _,value in ipairs(same.value) do if value.entry.chapter_uid=='37' then same_hit=value end end
assert(same_hit)
local same_item
for _,row in ipairs(same.menu.item_table) do
    if row.text==same_hit.title..' · '..same_hit.hit.context then same_item=row end
end
assert(same_item)
local same_origin=assert(searched.document:getXPointer())
local receipt=assert(input.first:match('^(.+)/[^/]+$'))..'/receipt.txt'
local replaced=replace_before_navigation(search_host,receipt,true)
same.menu:onMenuSelect(same_item)
pump(function() return not search_host._native_direct_search_open end)
replaced()
assert(search_host._native_direct_search==same and not same.navigation and Reader.instance==searched
    and searched.document:getXPointer()==same_origin,'a replaced receipt moved the reader or lost its search results')
close_search_notice()
local backend=require('weread.lib.native_direct_search')
local find_hit=backend.find_hit
local markers=home..'/native-search-match-runs'
backend.find_hit=function(...)
    local log=assert(io.open(markers,'ab'));assert(log:write('match\n'));assert(log:close())
    return find_hit(...)
end
same.menu:onMenuSelect(same_item)
pump(function() return not search_host._native_direct_search_open end)
backend.find_hit=find_hit
local match_log=assert(io.open(markers,'rb'))
assert(match_log:read('*a')=='match\n' and match_log:close(),'same-chapter navigation parsed the match more than once')
assert(Reader.instance==searched,'same-chapter result reopened the file')
local same_point=assert(verified_index:locate_anchor(same_hit.hit.anchor))
assert(searched.document:isXPointerInCurrentPage(same_point.xpointer),'same-chapter search opened the wrong page')
print('WEREAD_DIRECT_FULL_READER='..json.encode{ok=true,network_blocked=true,plugin_loaded=true,roundtrip=true,
    native_page_restored=true,end_of_book=true,web_coordinates=false,offline_search=true,search_cancel=true,same_chapter=true})
