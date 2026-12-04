-- Reopen a previously linked original from the normal downloads settings.
require('setupkoenv')
local home=assert(os.getenv('KO_HOME'))
G_defaults=require('luadefaults'):open()
G_reader_settings=require('luasettings'):open(home..'/settings.reader.lua')
G_reader_settings:saveSetting('extra_plugin_paths',{home..'/plugins'})
G_reader_settings:saveSetting('language','zh_CN')
require('gettext').changeLang('zh_CN')
package.path=home..'/plugins/weread.koplugin/?.lua;'..package.path
require('document/canvascontext'):init(require('device'))
local Loader=require('pluginloader')
Loader.enabled_plugins,Loader.disabled_plugins,Loader.loaded_plugins={},{},{}
for _,entry in ipairs(Loader:_discover()) do if entry.name=='weread' then Loader:_load{entry} end end
assert(#Loader.enabled_plugins==1)

local UI=require('ui/uimanager')
UI:setRunForeverMode()
UI:setInputTimeout(0)
local FM=require('apps/filemanager/filemanager')
FM:showFiles(home)
local host=assert(FM.instance.weread)
local library=host.library_db
local Original=require('weread.lib.personal_original')
local Upload=require('weread.lib.personal_upload')
local tr=require('weread.lib.i18n').tr
local socket=require('socket')
local function pump(test,problem)
    local deadline=socket.gettime()+15
    repeat
        UI:shiftScheduledTasksBy(-1e9)
        UI:setInputTimeout(0)
        UI:handleInput()
        if test() then return end
        assert(socket.gettime()<deadline,problem or 'downloaded originals probe deadline')
        socket.sleep(.01)
    until false
end
local function requests()
    local body,status=require('socket.http').request(host.settings.mock_endpoint..'/__state')
    assert(status==200)
    local total=0
    for _,row in ipairs(host.client:json_decode(body).totals) do
        if row.path~='/__state' then total=total+row.count end
    end
    return total
end

host.isNetworkConnected=function() return false end
host.isNetworkOnline=host.isNetworkConnected
local count=requests()
local path=home..'/LocalOriginal.epub'
local id='CB_originalfixture'
assert(Original.resolve(host,id)==path,'previous local association was not preserved')
assert(library:putBook{book_id=id,title='合成原文件本机书名'})
-- These have no cloud copy. Reuse a local file for independently linked rows
-- so the test checks the page bound without producing many EPUBs.
for index=1,24 do
    assert(Original.remember(host,('CB_Batch%02d'):format(index),assert(Upload.capture_original(path))))
end
local missing=home..'/MissingOriginal.txt'
local stale=home..'/StaleOriginal.txt'
local function text_file(file,bytes)
    local f=assert(io.open(file,'wb'));assert(f:write(bytes));assert(f:close())
end
local function copy_file(source,destination,alter)
    local from=assert(io.open(source,'rb'));local to=assert(io.open(destination,'wb'))
    if alter then
        local first=assert(from:read(1))
        assert(to:write(string.char((first:byte()+1)%256)))
    end
    while true do
        local chunk=from:read(65536)
        if not chunk then break end
        assert(to:write(chunk))
    end
    assert(from:close());assert(to:close())
end
text_file(missing,'fixture');text_file(stale,'fixture')
assert(Original.remember(host,'CB_AMissing',assert(Upload.capture(missing))))
assert(Original.remember(host,'CB_AStale',assert(Upload.capture(stale))))
local unsafe=Original.snapshot(host,'CB_AMissing')
unsafe.path=home..'/../MissingOriginal.txt'
assert(library:putProfileState('personal_original_pdf:CB_AUnsafe',unsafe))
assert(os.remove(missing))

local view,menu
local function browse()
    require('weread.ui.download_library').show(host)
    pump(function() return host.shelf_view and host.shelf_view._discovery_tab=='downloads' and not host._download_library_job end)
    view=host.shelf_view
    for _,book in ipairs(view.books) do
        assert(book.bookId~=id and book.book_id~=id,'local-only original was counted as a cloud download')
    end
    view.on_settings()
    local preferences=assert(view._shelf_popup)
    local open_list
    for _,row in ipairs(preferences.buttons) do
        if row[1].text==tr('Linked local originals') then open_list=row[1].callback;break end
    end
    assert(open_list,'download settings did not expose the local originals list');open_list()
    pump(function() return view._shelf_popup and view._shelf_popup~=preferences and not host._cached_chapter_open end)
    menu=assert(view._shelf_popup)
end
browse()
assert(menu.title==tr('Linked local originals') and #menu.item_table==21,'first batch did not contain 20 associations')
local function item(accept)
    for index,row in ipairs(menu.item_table) do if accept(row) then return row,index end end
end
local function select(row,index)
    assert(row and index)
    local page=menu:getPageNumber(index)
    if menu.page~=page then menu:onGotoPage(page) end
    menu:onMenuSelect(row)
    pump(function() return not host._cached_chapter_open end)
end
local unavailable,missing_index=item(function(row) return row.entry and row.entry.book_id=='CB_AMissing' end)
assert(unavailable and unavailable.text=='MissingOriginal.txt' and unavailable.mandatory==tr('Unavailable'),
    'the missing original did not show its saved name and status')
assert(not item(function(row) return row.entry and row.entry.book_id=='CB_AUnsafe' end),'an invalid path entered the original list')
local function close_recovery(pathname)
    local recovery=assert(menu._shelf_popup,'missing file opened without recovery guidance')
    assert(not host.ui.document and view._shelf_popup==menu and recovery.text:find(pathname,1,true),
        'recovery did not display the stored location in the original list')
    UI:close(recovery)
end
select(unavailable,missing_index)
close_recovery(missing)
local replaced,index=item(function(row) return row.entry and row.entry.book_id=='CB_AStale' end)
assert(replaced and os.rename(stale,stale..'.fixture'))
text_file(stale,'fixture')
select(replaced,index)
close_recovery(stale)
assert(Original.snapshot(host,'CB_AStale').path==stale and not Original.resolve(host,'CB_AStale'),
    'showing recovery guidance rebound the modified original')
select(item(function(row) return row.text==tr('More results') end))
local open=item(function(row) return row.entry and row.entry.book_id==id end)
assert(open and open.text=='合成原文件本机书名','second batch did not read the locally saved title')
select(item(function(row) return row.text==tr('Previous results') end))
assert(not item(function(row) return row.entry and row.entry.book_id==id end),'return did not restore the first batch')
select(item(function(row) return row.text==tr('More results') end))
local target
open,target=item(function(row) return row.entry and row.entry.book_id==id end)
local account=assert(host.settings:get('account'))
local owner=library:accountKey()
host.settings:set('account',{user_vid='901111'})
assert(library:accountKey()~=owner and not Original.list(host,owner),'different account could read the prior inventory')
select(open,target)
assert(not host.ui.document and view._shelf_popup==menu,'account switch authorized an old row')
host.settings:set('account',account)
host.settings:flush()
select(open,target)
assert(not host.ui.document,'returning to the account authorized an old row')
browse()
local changed_row=item(function(row) return row.entry and row.entry.book_id=='CB_AStale' end)
assert(changed_row and changed_row.mandatory==tr('Unavailable'),'a new scan did not mark the replaced file unavailable')
select(item(function(row) return row.text==tr('More results') end))
local Reader=require('apps/reader/readerui')
-- Replace the verified original only after the real menu has closed, so the
-- worker and the row's own file check both see the original archive.
local function during_dispatch(change,action)
    local close,show=host.closeWeReadUI,host.showInfo
    local changed,notice
    host.closeWeReadUI=function(self,...)
        close(self,...)
        if not changed then changed=true;change() end
    end
    host.showInfo=function(_,message) notice=message end
    action()
    host.closeWeReadUI,host.showInfo=close,show
    assert(changed and not (Reader.instance and Reader.instance.document),
        'KOReader opened a different local original after menu closure')
    assert(not Original.take(path),'refused original left a pending local-reader claim')
    return notice
end
local previous=assert(Original.snapshot(host,id))
local backup=path..'.dispatch-backup'
local function select_original()
    select(item(function(row) return row.entry and row.entry.book_id==id end))
end
local notice=during_dispatch(function()
    assert(os.rename(path,backup))
    copy_file(backup,path)
end,select_original)
assert(not Original.resolve(host,id) and Original.matches_record(host,id,previous)
    and notice==tr('The local original file is unavailable or has changed.'),
    'refusing the replaced file modified the saved association or omitted the warning')
assert(os.remove(path) and os.rename(backup,path))
assert(Original.resolve(host,id)==path and count==requests())
browse()
select(item(function(row) return row.text==tr('More results') end))
during_dispatch(function()
    host.settings:set('account',{user_vid='901111'})
end,select_original)
assert(library:accountKey()~=owner,'the race did not change the authorization scope')
host.settings:set('account',account)
host.settings:flush()
assert(Original.resolve(host,id)==path and count==requests())
browse()
select(item(function(row) return row.text==tr('More results') end))
select_original()
pump(function() return Reader.instance and Reader.instance.weread and Reader.instance.document.file==path end)
local reader=Reader.instance
assert(reader.document:getCurrentPage()==3,'offline downloads entry lost the previous reading page')
assert(reader.weread._personal_original_local_only==path and not reader.weread:detectWeReadBook(),
    'linked original gained a cloud book identity')
assert(count==requests(),'local downloads entry made a network request')
host=reader.weread
host.isNetworkConnected=function() return false end
host.isNetworkOnline=host.isNetworkConnected
local document=reader.document
local session=host._reader_session_gen
browse()
select(item(function(row) return row.text==tr('More results') end))
select(item(function(row) return row.entry and row.entry.book_id==id end))
pump(function() return Reader.instance and Reader.instance.document.file==path end)
assert(Reader.instance==reader and reader.document==document and host._reader_session_gen==session
    and reader.document:getCurrentPage()==3 and not host.shelf_view,
    'choosing the current linked original restarted its reader instead of returning to the page')
assert(count==requests(),'returning to the current linked original made a network request')
reader:onClose()
print('PASS: linked originals from downloads; refused replacement and account change during menu closure; exact resume and same active reader; no requests')

FM:showFiles(home)
host=assert(FM.instance.weread)
host.isNetworkConnected=function() return false end
host.isNetworkOnline=host.isNetworkConnected
local book={book_id=id,title='合成原文件本机书名',chapters={}}
local function try_read()
    host:showBookMenu(book)
    local detail=assert(host._book_detail_view)
    local read
    for _,action in ipairs(detail.data.bottom_actions) do
        if action.text==tr('▤ Read') then read=action.callback;break end
    end
    assert(read,'regular book details did not offer Read')
    assert(Original.resolve(host,id)==path,'linked original was not available in the file manager')
    assert(not detail._shelf_popup,'detail opened with an unexpected popup')
    read()
    pump(function() return detail._shelf_popup and not host._cached_chapter_open end,'ordinary Read did not offer a local confirmation')
    local prompt=detail._shelf_popup
    assert(prompt.ok_text==tr('Read original file') and prompt.text:find('LocalOriginal.epub',1,true),
        'regular Read did not offer the linked original')
    return prompt,detail
end
local prompt,detail=try_read()
UI:close(prompt)
prompt.ok_callback()
assert(not host.ui.document and host._book_detail_view==detail,'a retired confirmation displaced the current view')
prompt=try_read()
assert(os.rename(path,path..'.waiting'))
text_file(path,'synthetic replacement')
local previous_info=host.showInfo
notice=nil
host.showInfo=function(_,value) notice=value end
prompt.ok_callback()
host.showInfo=previous_info
assert(not host.ui.document and notice==tr('The local original file is unavailable or has changed.'),
    'Read accepted a replaced local original after confirmation opened')
assert(os.remove(path) and os.rename(path..'.waiting',path))
prompt=try_read()
local previous_record=assert(Original.snapshot(host,id))
notice=during_dispatch(function()
    assert(Original.forget(host,id,previous_record),'the race did not remove the association')
end,prompt.ok_callback)
assert(not Original.snapshot(host,id) and notice==tr('The local original file is unavailable or has changed.'),
    'refusing the former association changed local state or omitted the warning')
assert(Original.remember(host,id,assert(Upload.capture_original(path)),previous_record.content_sha256))
prompt=try_read()
prompt.ok_callback()
pump(function() return Reader.instance and Reader.instance.weread and Reader.instance.document.file==path end)
reader=Reader.instance
assert(reader.document:getCurrentPage()==3 and reader.weread._personal_original_local_only==path
    and not reader.weread:detectWeReadBook(),'regular Read did not restore the independent local page')
assert(count==requests(),'offline Read fallback made a network request')
reader:onClose()
print('PASS: regular Read uses a confirmed local original offline; stale files and late unlink rejected; no requests')

FM:showFiles(home)
host=assert(FM.instance.weread)
host.isNetworkConnected=function() return false end
host.isNetworkOnline=host.isNetworkConnected
assert(host.library_db:cacheShelf({book},{}))
local shelf_settings=host.settings:get('shelf')
shelf_settings.tap_to_read=true
host.settings:set('shelf',shelf_settings)
host:showBookshelf(false)
local shelf=assert(host.shelf_view)
local selected=assert(shelf.books[1])
assert((selected.book_id or selected.bookId)==id)
shelf.on_select(selected,'books')
pump(function() return shelf._shelf_popup and not host._cached_chapter_open end,'shelf Read did not offer a local confirmation')
prompt=shelf._shelf_popup
assert(prompt.ok_text==tr('Read original file'))
prompt.ok_callback()
pump(function() return Reader.instance and Reader.instance.weread and Reader.instance.document.file==path end)
reader=Reader.instance
assert(reader.document:getCurrentPage()==3 and reader.weread._personal_original_local_only==path,
    'tap-to-read in the shelf did not recover the local original page')
assert(count==requests(),'offline shelf Read fallback made a network request')
reader:onClose()
print('PASS: tap-to-read from the offline shelf resumes the linked local original; no requests')

local Doc=require('docsettings')
local function saved_position(file)
    assert(Doc:findSidecarFile(file),'saved original has no sidecar')
    return assert(Doc:open(file):readSetting('last_xpointer'),'saved original has no position')
end
local former_position=saved_position(path)
local renamed=home..'/MovedOriginal.epub'
local unrelated=home..'/Unrelated.epub'
assert(os.rename(path,renamed))
text_file(unrelated,'unrelated file with a supported extension')

local function find_moved(shot)
    if not FM.instance then FM:showFiles(home) end
    host=assert(FM.instance.weread)
    host.isNetworkConnected=function() return false end
    host.isNetworkOnline=host.isNetworkConnected
    browse()
    select(item(function(row) return row.text==tr('More results') end))
    local row,row_index=item(function(entry) return entry.entry and entry.entry.book_id==id end)
    assert(row and row.mandatory==tr('Unavailable'),'moved original did not show up as unavailable')
    select(row,row_index)
    local recovery=assert(menu._shelf_popup)
    local action=assert(recovery.button_table:getButtonById('find_moved_original'),
        'recovery omitted the moved-original action')
    if shot and os.getenv('WEREAD_MOVED_ORIGINAL_SYNTHETIC_SHOT')=='1' then
        UI:forceRePaint()
        require('device').screen:shot(assert(os.getenv('WEREAD_EVIDENCE'))..'/moved-original-recovery.png')
    end
    action:onTapSelectButton()
    return assert(menu._shelf_popup,'moved-original action did not open the native file chooser')
end
local function choose(chooser,destination)
    for _,row in ipairs(chooser.item_table) do
        if row.path==destination then
            chooser:onMenuHold(row)
            local dialog=assert(chooser.button_dialog,'native file chooser did not confirm the selected path')
            dialog.buttons[1][2].callback()
            return
        end
    end
    error('native file chooser did not show the selected file')
end

local chooser=find_moved(true)
local stale_choice=chooser.onConfirm
UI:close(chooser)
stale_choice(renamed)
pump(function() return not host._cached_chapter_open end)
assert(Original.snapshot(host,id).path==path,'retired native chooser changed the association')

chooser=find_moved()
local original_show_info,info=host.showInfo
host.showInfo=function(_,message) info=message end
choose(chooser,unrelated)
pump(function() return info~=nil end,'wrong file did not get a refusal')
host.showInfo=original_show_info
assert(info==tr('The selected file could not be verified as the moved original.')
    and Original.snapshot(host,id).path==path,'wrong file changed the existing association')

chooser=find_moved()
choose(chooser,renamed)
pump(function() return Reader.instance and Reader.instance.weread and Reader.instance.document.file==renamed end,
    'relocating a verified original did not open it')
reader=Reader.instance
assert(reader.document:getCurrentPage()==3 and reader.weread._personal_original_local_only==renamed
    and Original.resolve(reader.weread,id)==renamed and not reader.weread:detectWeReadBook(),
    'verified relocation did not recover the old saved page without a cloud link')
reader.rolling:onGotoPage(4)
assert(reader.document:getCurrentPage()==4,'fixture could not turn a page at the new location')
reader:onClose()
assert(saved_position(path)==former_position,'verified relocation rewrote the old sidecar')
assert(saved_position(renamed)~=former_position,'the new path did not save its own reading record')

assert(os.rename(renamed,path))
chooser=find_moved()
choose(chooser,path)
pump(function() return Reader.instance and Reader.instance.weread and Reader.instance.document.file==path end,
    'moving back to the old path did not open the original')
reader=Reader.instance
assert(reader.document:getCurrentPage()==3 and Original.resolve(reader.weread,id)==path,
    'relocation overwrote a destination with its own saved reader page')
assert(count==requests(),'recovering a moved original made a network request')
reader:onClose()
print('PASS: offline native chooser relinked the moved original and restored page 3; verified wrong-file and destination-state protection; no requests')

local portable_dir=os.getenv('WEREAD_PORTABLE_ORIGINAL_DIR')
if portable_dir then
    local fs=require('libs/libkoreader-lfs')
    local foreign=portable_dir..'/CopiedOriginal.epub'
    local wrong=portable_dir..'/WrongOriginal.epub'
    local local_digest=assert(Original.snapshot(host,id).content_sha256)
    copy_file(path,foreign)
    copy_file(path,wrong,true)
    local before,after=fs.attributes(path),fs.attributes(foreign)
    assert(before.size==after.size and (before.ino~=after.ino or before.dev~=after.dev))
    assert(fs.attributes(wrong).size==after.size and os.remove(path))
    chooser=find_moved();chooser:changeToPath(portable_dir)
    original_show_info,info=host.showInfo,nil
    host.showInfo=function(_,message) info=message end
    choose(chooser,wrong)
    pump(function() return info~=nil end,'same-size copy with changed bytes did not get a refusal')
    host.showInfo=original_show_info
    assert(info==tr('The selected file could not be verified as the moved original.')
        and Original.snapshot(host,id).path==path,'changed bytes updated the association')
    chooser=find_moved();chooser:changeToPath(portable_dir)
    choose(chooser,foreign)
    pump(function() return Reader.instance and Reader.instance.weread and Reader.instance.document.file==foreign end,
        'portable relocation did not open the verified copy')
    reader=Reader.instance
    local portable_record=assert(Original.snapshot(reader.weread,id))
    assert(reader.document:getCurrentPage()==3 and portable_record.path==foreign and portable_record.content_sha256==local_digest
        and not reader.weread:detectWeReadBook(),'portable relocation lost its verified digest or local reading position')
    reader.rolling:onGotoPage(4)
    assert(reader.document:getCurrentPage()==4)
    reader:onClose()
    if not FM.instance then FM:showFiles(home) end
    host=assert(FM.instance.weread)
    host.isNetworkConnected=function() return false end
    host.isNetworkOnline=host.isNetworkConnected
    host:openFile(foreign)
    pump(function() return Reader.instance and Reader.instance.weread and Reader.instance.document.file==foreign end,
        'the portable copy could not reopen in the native reader')
    reader=Reader.instance
    assert(reader.document:getCurrentPage()==4 and reader.weread._personal_original_local_only==foreign
        and not reader.weread:detectWeReadBook(),'reopen lost the portable association or its independently saved page')
    reader:onClose()
    copy_file(foreign,path)
    assert(os.remove(foreign))
    chooser=find_moved();chooser:changeToPath(home)
    choose(chooser,path)
    pump(function() return Reader.instance and Reader.instance.weread and Reader.instance.document.file==path end,
        'relinking the copied original to its initial location failed')
    reader=Reader.instance
    assert(reader.document:getCurrentPage()==3 and Original.resolve(reader.weread,id)==path)
    assert(count==requests(),'portable relocation made a network request')
    reader:onClose()
    print('PASS: offline native chooser verified a portable copy after device/inode change; same-size changed bytes rejected; pages 3 and 4 kept; no requests; different device='..tostring(before.dev~=after.dev))
end
