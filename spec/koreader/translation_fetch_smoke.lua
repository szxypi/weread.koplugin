require('setupkoenv')
local home,evidence=assert(os.getenv('KO_HOME')),assert(os.getenv('WEREAD_EVIDENCE'))
G_defaults=require('luadefaults'):open()
G_reader_settings=require('luasettings'):open(home..'/settings.reader.lua')
G_reader_settings:saveSetting('extra_plugin_paths',{home..'/plugins'})
if os.getenv('WEREAD_TRANSLATION_HASH_STORAGE')=='1' then
    G_reader_settings:saveSetting('document_metadata_folder','hash')
    require('docsettings').setIsHashLocationEnabled(true)
end
require('gettext').changeLang('zh_CN')
local Device=require('device');require('document/canvascontext'):init(Device)
local Loader=require('pluginloader');Loader.enabled_plugins,Loader.disabled_plugins,Loader.loaded_plugins={},{},{}
for _,entry in ipairs(Loader:_discover()) do if entry.name=='weread' then Loader:_load{entry} end end
assert(#Loader.enabled_plugins==1)
package.path=home..'/plugins/weread.koplugin/?.lua;'..package.path
local UIManager=require('ui/uimanager')
local Reader=require('apps/reader/readerui')
local Content=require('weread.lib.content')
local Source=require('weread.lib.position_source')
local Identity=require('weread.lib.book_file_identity')
local Fetch=require('weread.ui.translation_fetch')
local tr=require('weread.lib.i18n').tr
local settings=require('weread.lib.settings'):new()
local offline_process=os.getenv('WEREAD_TRANSLATION_FETCH_OFFLINE')=='1'
local chapter={chapterUid=1,chapterIdx=1,title='Chapter One',wordCount=1800}
local paragraphs={}
for i=1,12 do paragraphs[#paragraphs+1]='<p>Original paragraph '..i..'. '..string.rep('Unique source text for native translation refresh. ',8)..'</p>' end
local raw='<html><body><h1>Chapter One</h1>'..table.concat(paragraphs)..'</body></html>'
local book={book_id='900001',bookVersion=7,title='译文副本原生验证',author='Synthetic',chapters={chapter}}
local function bytes(file) local f=assert(io.open(file,'rb'));local value=f:read('*a');f:close();return value end
local path,original,copy,bookmark
local private_state=evidence..'/translation-fetch-synthetic-state.json'
if offline_process then
    local saved=require('json').decode(bytes(private_state))
    path,copy,bookmark=saved.original,saved.copy,saved.bookmark
    original=bytes(path);assert(require('weread.lib.crypto').sha256_hex(original)==saved.original_sha256)
else
    local source=assert(Source.capture(book,chapter,raw,'web_xhtml'))
    path=Content.save_chapter_epub(settings,book,chapter,raw,nil,nil,Identity.capture(book),source)
    book.cached_chapters={['1']=path};settings:set('books',{['900001']=book})
    settings:set('cookies',{wr_vid='900000',wr_skey='synthetic-cookie'});settings:set('account',{user_vid='900000'})
    settings:set('sync',{pull_on_open=false,upload_on_close=false});settings:set('read_report',{enabled=false})
    local cache=settings:get('cache');cache.auto_prefetch_next_chapter=false;cache.show_annotations=false;cache.download_book_images=false
    settings:set('cache',cache);settings:flush();original=bytes(path)
end
local socket,ffi=require('socket'),require('ffi');local parent=tonumber(ffi.C.getpid())
local reader,plugin,doc
UIManager:setRunForeverMode();UIManager:setInputTimeout(0)
local function pump(check,seconds)
    local deadline=socket.gettime()+(seconds or 60)
    repeat UIManager:handleInput();if check() then return end;assert(socket.gettime()<deadline,'translation fetch runtime deadline');socket.sleep(.01) until false
end
local function clean()
    while UIManager:getTopmostVisibleWidget() and UIManager:getTopmostVisibleWidget()~=reader do UIManager:close(UIManager:getTopmostVisibleWidget()) end
end
local function adopt(value) reader=value;plugin=assert(reader.weread);doc=reader.document;clean() end
local function open(file)
    local value=Reader:new{dimen=Device.screen:getSize(),document=require('document/documentregistry'):openDocument(file)}
    UIManager:show(value);adopt(value)
end
local function saved_translations(host)
    require('weread.ui.download_library').show(host)
    pump(function() return host.shelf_view and not host._download_library_job end)
    local view=assert(host.shelf_view)
    view.on_settings()
    local selected
    for _,buttons in ipairs(assert(view._shelf_popup).buttons) do
        for _,button in ipairs(buttons) do
            if button.text==tr('Downloaded translations') then selected=button end
        end
    end
    assert(selected,'downloaded translation settings entry is missing').callback()
    pump(function() return not host._cached_chapter_open end)
    return view._shelf_popup,view
end
if offline_process then
    open(copy)
    plugin.client.request=function() error('new offline process tried HTTP') end
    assert(reader.document:getPageCount()>3)
    reader.rolling:onGotoPage(reader.document:getPageCount()-1)
    local active_reader,active_document=reader,doc
    local active_page,active_session=doc:getCurrentPage(),plugin._reader_session_gen
    local active_chooser=assert(saved_translations(plugin))
    local active_choice=assert(active_chooser.item_table[1])
    local opened_account=plugin.library_db.accountKey
    plugin.library_db.accountKey=function() return 'different-test-account' end
    active_chooser:onMenuSelect(active_choice)
    assert(not plugin._cached_chapter_open and Reader.instance==active_reader,'an old account activated the reader shortcut')
    plugin.library_db.accountKey=opened_account
    active_chooser:onMenuSelect(active_choice)
    assert(plugin._cached_chapter_open,'active translation selection did not check the saved archive')
    pump(function() return not plugin._cached_chapter_open end)
    assert(Reader.instance==active_reader and Reader.instance.document==active_document
        and doc:getCurrentPage()==active_page and plugin._reader_session_gen==active_session
        and not plugin.shelf_view and UIManager:getTopmostVisibleWidget()==active_reader,
        'selecting the open translation restarted its reader or lost the active page')
    local function language_item(label)
        assert(plugin:showReadingLanguage())
        pump(function() return not plugin.translation_job end)
        local menu=assert(plugin._translation_menu)
        for _,item in ipairs(menu.item_table) do if item.text==tr(label) then return menu,item end end
        return menu
    end
    local function back()
        local menu,item=language_item('Return to original book')
        assert(item,'new process lost the original book shortcut on the copy')
        menu:onMenuSelect(item)
        pump(function() return not plugin._cached_chapter_open end)
    end
    local function verify_local_close()
        local sync=plugin.progress_sync
        local prepare=sync.prepare_close
        local closed=false
        sync.prepare_close=function(self,source_position,local_only)
            assert(local_only,'opening a saved file used the normal document close path')
            closed=true
            return prepare(self,source_position,local_only)
        end
        return function() assert(closed,'opening a saved file did not close the old reader') end
    end
    local previous=reader
    assert(reader.document:getPageCount()>3)
    reader.rolling:onGotoPage(reader.document:getPageCount()-1)
    local page=reader.document:getCurrentPage()
    local moved=path..'.fixture-original'
    assert(os.rename(path,moved))
    back()
    assert(Reader.instance==reader and reader.document:getCurrentPage()==page and UIManager:getTopmostVisibleWidget().text
        ==tr('The original book is unavailable or has changed.'),'missing original displaced the translated reader')
    clean()
    local substitute=assert(io.open(path,'wb'));assert(substitute:write(bytes(copy)));assert(substitute:close())
    back()
    assert(Reader.instance==reader and reader.document:getCurrentPage()==page and UIManager:getTopmostVisibleWidget().text
        ==tr('The original book is unavailable or has changed.'),'a substituted original displaced the translated reader')
    clean()
    assert(os.rename(moved,path))
    local account_key=plugin.library_db.accountKey
    local menu,item=language_item('Return to original book')
    plugin.library_db.accountKey=function() return 'different-test-account' end
    menu:onMenuSelect(assert(item))
    assert(not plugin._cached_chapter_open and Reader.instance==previous,'stale return switched accounts')
    local _,foreign=language_item('Return to original book')
    assert(not foreign,'another account saw the original book shortcut')
    plugin.library_db.accountKey=account_key
    back()
    local declined=UIManager:getTopmostVisibleWidget()
    assert(not declined or declined.text~=tr('The original book is unavailable or has changed.'),
        'return verification rejected the intact original')
    pump(function() return Reader.instance and Reader.instance~=previous and Reader.instance.document.file==path end,8)
    adopt(Reader.instance)
    assert(reader.annotation.annotations[1].page==bookmark,'returning lost the original bookmark')
    assert(reader.document:getCurrentPage()>1 and not plugin.progress_sync.verified,
        'the return did not restore a corresponding paragraph or granted sync authority')

    -- Exercise the download list from a real open reader with a verified local
    -- position and a saved intent. No write is allowed by this fixture.
    local sync=plugin.progress_sync
    plugin.settings:set('sync',{pull_on_open=false,upload_on_close=true});plugin.settings:flush()
    plugin.isNetworkConnected=function() return true end
    sync.current_book_id='900001'
    sync.local_position=assert(sync:capture_local())
    sync.verified,sync.dirty=true,true
    assert(sync:checkpoint_local('synthetic_saved_translation_transition'))
    local pending=assert(plugin.settings:get_book('900001').pending_upload_position)
    local attempts=0
    sync.freeze_close=function() attempts=attempts+1;return {} end
    sync._upload_snapshot=function() attempts=attempts+1;return false end
    local from_reader=assert(saved_translations(plugin), 'saved translations did not open from the reader')
    previous=reader
    sync.uploading=true
    from_reader:onMenuSelect(assert(from_reader.item_table[1]))
    pump(function() return not plugin._cached_chapter_open end)
    local busy=UIManager:getTopmostVisibleWidget()
    assert(Reader.instance==previous and busy.text==tr('The reader is busy. Please try again shortly.'),
        'opening a saved translation interrupted a running sync')
    UIManager:close(busy);sync.uploading=false
    local function assert_late_replacement(file,activate,job,reason)
        local close=plugin.closeWeReadUI
        local held=file..'.fixture-before-handoff'
        local intact=bytes(file)
        local before_handoff=doc:getCurrentPage()
        local replaced=false
        activate()
        assert(plugin[job],'late replacement fixture did not start verification')
        plugin.closeWeReadUI=function(host)
            close(host)
            assert(os.rename(file,held))
            local replacement=assert(io.open(file,'wb'))
            assert(replacement:write(intact));assert(replacement:close())
            replaced=true
        end
        pump(function() return not plugin[job] end)
        plugin.closeWeReadUI=close
        assert(replaced and os.rename(held,file))
        assert(Reader.instance==previous and reader.document==doc and doc:getCurrentPage()==before_handoff
            and reader.annotation.annotations[1].page==bookmark and attempts==0,reason)
        assert(UIManager:getTopmostVisibleWidget().text==tr('The saved translated copy is unavailable or has changed.'),
            'the changed archive or reading record did not show a refusal')
        clean()
    end
    local function download_choice() from_reader:onMenuSelect(assert(from_reader.item_table[1])) end
    assert_late_replacement(copy,download_choice,'_cached_chapter_open',
        'download list opened a different archive after closing the menu')
    from_reader=assert(saved_translations(plugin))
    assert_late_replacement(assert(require('docsettings'):findSidecarFile(copy)),download_choice,'_cached_chapter_open',
        'download list loaded a different reading record after closing the menu')
    from_reader=assert(saved_translations(plugin))
    local verified_close=verify_local_close()
    from_reader:onMenuSelect(assert(from_reader.item_table[1]))
    pump(function() return Reader.instance and Reader.instance~=previous and Reader.instance.document.file==copy end)
    verified_close()
    adopt(Reader.instance)
    assert(attempts==0,'opening saved translation from the reader prepared or attempted a close upload')
    local function check_pending()
        local persisted=plugin.settings:get_book('900001')
        local kept=assert(persisted.pending_upload_position)
        local check=require('weread.lib.progress_readback')
        assert(check.same_wire_position(kept,pending) and kept.percent==pending.percent
            and (not pending.source_position or check.same_intent(kept,pending))
            and persisted.pending_upload_account==plugin.library_db:accountKey(),
            'switching original and translated files lost the original pending position')
    end
    check_pending()

    verified_close=verify_local_close()
    previous=reader;back()
    pump(function() return Reader.instance and Reader.instance~=previous and Reader.instance.document.file==path end)
    verified_close()
    adopt(Reader.instance)
    check_pending()
    plugin.settings:set('sync',{pull_on_open=false,upload_on_close=false});plugin.settings:flush()

    local entry
    menu,entry=language_item('Open saved translated copy')
    assert(entry,'new process lost translated shortcut')
    previous=reader
    assert_late_replacement(copy,function() menu:onMenuSelect(entry) end,'translation_fetch_job',
        'the original reader opened a different translation after closing the menu')
    check_pending()
    menu,entry=language_item('Open saved translated copy')
    verified_close=verify_local_close()
    menu:onMenuSelect(assert(entry))
    pump(function() return Reader.instance and Reader.instance~=previous and Reader.instance.document.file==copy end)
    verified_close()
    adopt(Reader.instance);assert(plugin._translation_mode=='bilingual' and not plugin.progress_sync.verified)
    check_pending()
    assert(bytes(path)==original,'offline process changed original EPUB')
    reader.rolling:onGotoPage(3)
    local copy_page=doc:getCurrentPage()
    reader.bookmark:onToggleBookmark()
    local copy_bookmark=assert(reader.annotation.annotations[1]).page
    reader:onClose(false)
    local file_manager=require('apps/filemanager/filemanager')
    file_manager:showFiles(home)
    local shelf=assert(file_manager.instance.weread)
    shelf.isNetworkLinkAvailable=function() return false end
    local calls=0
    require('weread.lib.client').request=function() calls=calls+1;error('downloaded translation used HTTP') end
    local popup=require('weread.ui.shelf_popup')
    local chooser,view=saved_translations(shelf)
    assert(chooser and chooser.title==tr('Downloaded translations') and #chooser.item_table==1,
        'no registered saved translation after restart')
    local choice=chooser.item_table[1]
    local active_account=shelf.library_db.accountKey
    shelf.library_db.accountKey=function() return 'different-test-account' end
    chooser:onMenuSelect(choice)
    assert(not shelf._cached_chapter_open,'old translation list could open across accounts')
    popup.close(view)
    local foreign_list=saved_translations(shelf)
    assert(not foreign_list,'foreign account obtained the saved translation list')
    while UIManager:getTopmostVisibleWidget()~=file_manager.instance do
        UIManager:close(assert(UIManager:getTopmostVisibleWidget()))
    end
    shelf.library_db.accountKey=active_account
    local store=require('weread.lib.translation_saved_copies')
    local account=shelf.library_db:accountKey()
    local registered
    assert(store.visit(shelf.library_db,account,nil,copy,function(saved_entry) registered=saved_entry end))
    assert(registered)
    local archive=bytes(copy)
    local function register(name,title,contents)
        local fixture={}
        for key,value in pairs(registered) do fixture[key]=value end
        fixture.path=copy:match('^.+/')..name..'.epub'
        fixture.title=title
        fixture.archive_sha256=nil
        if contents then
            local file=assert(io.open(fixture.path,'wb'));assert(file:write(contents));assert(file:close())
        end
        assert(store.record(shelf.library_db,account,fixture))
        return fixture.path
    end
    for n=1,80 do register(('find-translation-%03d'):format(n),'资料 ＡＲＣＨ '..n,archive) end
    local missing_path=register('find-translation-missing','资料 ＡＲＣＨ 缺失')
    local corrupt_path=register('find-translation-corrupt','',('x'):rep(#archive))
    chooser,view=saved_translations(shelf)
    local function choose(index)
        local target_page=chooser:getPageNumber(index)
        if chooser.page~=target_page then chooser:onGotoPage(target_page) end
        chooser:onMenuSelect(assert(chooser.item_table[index]))
        pump(function() return not shelf._cached_chapter_open end)
    end
    local function prompt()
        chooser.title_bar.left_button.callback()
        return assert(chooser._shelf_popup,'downloaded translation search did not open')
    end
    local function search(value)
        local dialog=prompt()
        dialog:setInputText(value)
        dialog.buttons[1][2].callback()
    end
    local function focus(widget)
        chooser.itemnumber=assert(widget.entry.idx)
        chooser:updateItems(1,true)
        return assert(chooser:getFocusItem().entry.key)
    end
    local function check_unavailable(index,title,registered_path)
        local row=assert(chooser.item_table[index])
        local filename=registered_path:match('[^/]+$')
        assert(row.text==title and row.post_text==(filename~=title and filename or nil) and row.mandatory==tr('Unavailable')
            and row.unavailable and row.saved_path==registered_path and not row.copy,
            'missing or corrupt translation did not expose a separate unavailable row')
    end
    local function check_recovery(index,registered_path)
        choose(index)
        local details=assert(chooser._shelf_popup)
        local guidance=tr('Restore the translated EPUB at its saved location, or download its translation again from the original book.')
        assert(UIManager:getTopmostVisibleWidget()==details and details.title==chooser.item_table[index].text
            and details.text==registered_path..'\n\n'..guidance,'unavailable translation recovery did not show its own path')
        UIManager:close(details)
        assert(popup.current(view,chooser) and not chooser._shelf_popup and not shelf._cached_chapter_open,
            'recovery guidance replaced the list or started opening a file')
    end
    check_unavailable(1,'find-translation-corrupt.epub',corrupt_path)
    check_unavailable(2,'资料 ＡＲＣＨ 缺失',missing_path)
    shelf.library_db.accountKey=function() return 'different-test-account' end
    chooser:onMenuSelect(chooser.item_table[1])
    assert(not chooser._shelf_popup,'a retired account could view the recovery path')
    shelf.library_db.accountKey=active_account
    local batch=chooser.item_table
    check_recovery(1,corrupt_path)
    check_recovery(2,missing_path)
    assert(chooser.item_table==batch and not shelf._cached_chapter_open,'status opened an unavailable EPUB')
    chooser:onGotoPage(2)
    local hidden=assert(chooser.item_group[1].entry)
    assert(hidden.copy)
    chooser:onGotoPage(1)
    chooser:onMenuSelect(hidden)
    assert(not shelf._cached_chapter_open,'a previous-page translation could be opened')
    local visit=store.visit
    store.visit=function(...) while true do socket.sleep(.1) end end
    chooser:onMenuSelect(chooser.item_table[3])
    store.visit=visit
    local verifying=assert(shelf._cached_chapter_open)
    chooser:onGotoPage(2)
    assert(not shelf._cached_chapter_open and not verifying.worker.job and chooser.item_table==batch,
        'changing pages did not cancel the previous translation selection')
    assert(#chooser.item_table==61 and chooser.item_table[61].text==tr('More results'))
    choose(61)
    assert(#chooser.item_table==24 and chooser.item_table[1].text==tr('Previous results'),
        'unfiltered inventory did not span two batches')
    chooser:onGotoPage(2)
    local original_focus=focus(chooser.item_group[2])
    local original_list=chooser.item_table
    store.visit=function() while true do socket.sleep(.1) end end
    search('取消测试')
    store.visit=visit
    local waiting=assert(shelf._cached_chapter_open)
    pump(function() return shelf.busy_message end)
    shelf.busy_message:onTapClose()
    assert(not shelf._cached_chapter_open and not waiting.worker.job and chooser.item_table==original_list
        and chooser.page==2 and chooser:getFocusItem().entry.key==original_focus,'cancellation replaced the list or focus')

    search('　ａｒｃｈ FIND-TRANSLATION ９００００１　')
    pump(function() return not shelf._cached_chapter_open end)
    assert(popup.current(view,chooser) and chooser.page==1 and #chooser.item_table==61
        and chooser.item_table[61].text==tr('More results'),
        'title, filename and book ID did not combine')
    check_unavailable(1,'资料 ＡＲＣＨ 缺失',missing_path)
    chooser:onGotoPage(chooser:getPageNumber(61))
    local search_page=chooser.page
    local search_focus=focus(chooser.item_group[2])
    choose(61)
    assert(#chooser.item_table==22 and chooser.item_table[1].text==tr('Previous results'),
        'filtered pagination double counted unavailable copies or missed readable copies')
    choose(1)
    assert(chooser.page==search_page and chooser:getFocusItem().entry.key==search_focus,'returning lost search focus')
    search('缺失')
    pump(function() return not shelf._cached_chapter_open end)
    assert(#chooser.item_table==1 and popup.current(view,chooser),
        'a search with only unavailable matches was reported empty')
    check_unavailable(1,'资料 ＡＲＣＨ 缺失',missing_path)
    check_recovery(1,missing_path)
    search('find-translation-corrupt')
    pump(function() return not shelf._cached_chapter_open end)
    assert(#chooser.item_table==1,'an unavailable copy without a title was not searchable by filename')
    check_unavailable(1,'find-translation-corrupt.epub',corrupt_path)
    search('不存在的译文副本')
    pump(function() return not shelf._cached_chapter_open end)
    assert(#chooser.item_table==1 and chooser.item_table[1].text==tr('No matching books.')
        and chooser.item_table[1].select_enabled==false,'search did not keep the empty list')
    prompt().buttons[1][1].callback()
    pump(function() return not shelf._cached_chapter_open end)
    assert(#chooser.item_table==24 and chooser.page==2 and chooser:getFocusItem().entry.key==original_focus,
        'clearing did not restore the unfiltered batch, page and focus')
    local stale=chooser:getFocusItem().entry
    local filename=copy:match('[^/]+$')
    search(filename..' 900001')
    pump(function() return not shelf._cached_chapter_open end)
    choice=assert(chooser.item_table[1])
    assert(popup.current(view,chooser) and #chooser.item_table==1 and choice.copy.path==copy,
        'search failed to discover an older copy past the first unfiltered batch')
    chooser:onMenuSelect(stale)
    assert(not shelf._cached_chapter_open,'filtered-out copy remained selectable')
    local moved_copy=copy..'.fixture-copy'
    assert(os.rename(copy,moved_copy))
    chooser:onMenuSelect(choice)
    pump(function() return not shelf._cached_chapter_open end)
    assert(popup.current(view,chooser) and UIManager:getTopmostVisibleWidget().text
        ==tr('The saved translated copy is unavailable or has changed.'),'missing translated copy did not keep the list')
    UIManager:close(UIManager:getTopmostVisibleWidget())
    assert(os.rename(moved_copy,copy))
    popup.close(view)
    local restored=assert(io.open(missing_path,'wb'));assert(restored:write(archive));assert(restored:close())
    chooser,view=saved_translations(shelf)
    assert(chooser.item_table[2].copy.path==missing_path and not chooser.item_table[2].unavailable,
        'a restored, verified copy kept its unavailable status after reopening the list')
    check_unavailable(1,'find-translation-corrupt.epub',corrupt_path)
    popup.close(view)
    assert(os.rename(path,moved))
    chooser=saved_translations(shelf)
    search(filename..' 900001')
    pump(function() return not shelf._cached_chapter_open end)
    chooser:onMenuSelect(assert(chooser.item_table[1]))
    pump(function() return Reader.instance and Reader.instance.document.file==copy end)
    adopt(Reader.instance)
    assert(plugin._translation_mode=='bilingual' and doc:getCurrentPage()==copy_page
        and reader.annotation.annotations[1].page==copy_bookmark,'download list lost the copy’s page, notes or language')
    assert(calls==0,'downloaded translation unexpectedly used HTTP')
    assert(os.rename(moved,path))
    -- A byte-identical replacement still has a different file identity from
    -- the archive already rendered. It must go through the ordinary reopen.
    local held_copy=copy..'.fixture-active-reader'
    assert(os.rename(copy,held_copy))
    local replacement=assert(io.open(copy,'wb'));assert(replacement:write(archive));assert(replacement:close())
    active_reader=reader
    chooser=assert(saved_translations(plugin))
    search(filename..' 900001')
    pump(function() return not plugin._cached_chapter_open end)
    assert(#chooser.item_table==1 and chooser.item_table[1].copy.path==copy,'active replacement was not selectable')
    chooser:onMenuSelect(chooser.item_table[1])
    pump(function() return Reader.instance and Reader.instance~=active_reader and Reader.instance.document.file==copy end,8)
    adopt(Reader.instance)
    assert(doc:getCurrentPage()==copy_page and reader.annotation.annotations[1].page==copy_bookmark,
        'reopening a verified replacement lost its own saved position or bookmark')
    assert(os.remove(held_copy) and calls==0,'translation replacement requested HTTP or was not cleaned up')
    reader:onClose(false)
    file_manager:showFiles(home)
    shelf=assert(file_manager.instance.weread)
    shelf.isNetworkLinkAvailable=function() return false end
    local fs=require('libs/libkoreader-lfs')
    local Doc=require('docsettings')
    local old_sidecar=assert(Doc:findSidecarFile(copy))
    local old_record=bytes(old_sidecar)
    local folder=home..'/relocated-translations'
    assert(fs.mkdir(folder))
    local relocated,wrong,collision=folder..'/Moved.epub',folder..'/Changed.epub',folder..'/Existing.epub'
    local function write(file,contents)
        local output=assert(io.open(file,'wb'));assert(output:write(contents));assert(output:close())
    end
    assert(os.rename(copy,relocated))
    write(wrong,archive:sub(1,-2)..string.char((archive:byte(-1)+1)%256))
    write(collision,archive)
    local collision_pref=Doc:open(collision)
    collision_pref:saveSetting('last_xpointer','unrelated-position')
    assert(collision_pref:flush())
    local collision_sidecar=assert(Doc:findSidecarFile(collision))
    local collision_record=bytes(collision_sidecar)
    local relocated_sidecar=Doc:getSidecarDir(relocated,'doc')
    assert(fs.mkdir(relocated_sidecar))
    write(relocated_sidecar..'/'..Doc.getSidecarFilename(relocated),old_record)
    -- The original book can be absent even while the moved copy opens.
    assert(os.rename(path,moved))
    chooser,view=saved_translations(shelf)
    local function recover()
        search(filename..' 900001')
        pump(function() return not shelf._cached_chapter_open end)
        assert(#chooser.item_table==1 and chooser.item_table[1].recover)
        choose(1)
        local details=assert(chooser._shelf_popup)
        assert(details.text==copy..'\n\n'..tr('If you moved this copy, choose its new location.'))
        details.buttons_table[1][1].callback()
        local picker=assert(chooser._shelf_popup)
        picker:changeToPath(folder)
        return picker
    end
    local function pick(picker,target)
        for _,row in ipairs(picker.item_table) do
            if row.path==target then
                picker:onMenuHold(row)
                assert(picker.button_dialog).buttons[1][2].callback()
                return
            end
        end
        error('translated EPUB chooser did not list the requested fixture')
    end
    local picker=recover()
    UIManager:forceRePaint();Device.screen:shot(evidence..'/translation-fetch-moved-chooser.png')
    local stale_recovery=picker.onConfirm
    UIManager:close(picker);stale_recovery(relocated)
    pump(function() return not shelf._cached_chapter_open end)
    assert(popup.current(view,chooser),'a closed chooser moved the existing registration')
    for _,candidate in ipairs({wrong,collision}) do
        picker=recover();pick(picker,candidate)
        pump(function()
            local info=UIManager:getTopmostVisibleWidget()
            return info and info.text==tr('The selected file could not be verified as the moved translated copy.')
        end,8)
        UIManager:close(UIManager:getTopmostVisibleWidget())
        assert(popup.current(view,chooser),'a refused archive closed the saved list')
    end
    local moved_copy_still_registered
    assert(store.visit(shelf.library_db,account,nil,copy,function(row) moved_copy_still_registered=row end))
    assert(moved_copy_still_registered and moved_copy_still_registered.archive_sha256
        and bytes(collision_sidecar)==collision_record,'a refused relocation changed a registration or unrelated metadata')
    picker=recover();pick(picker,relocated)
    pump(function() return Reader.instance and Reader.instance.document.file==relocated end,8)
    adopt(Reader.instance)
    assert(plugin._translation_mode=='bilingual' and not plugin:detectWeReadBook() and doc:getCurrentPage()==copy_page
        and reader.annotation.annotations[1].page==copy_bookmark,'verified move lost its independent page or bookmark')
    local reading_language
    for _,menu_item in ipairs(plugin:getMainMenuItems()) do
        if menu_item.text==tr('Reading language') then reading_language=menu_item end
    end
    assert(reading_language,'relocated copy has no reading language entry in the plugin menu')
    local moved_registration
    assert(store.visit(plugin.library_db,account,nil,relocated,function(row) moved_registration=row end))
    assert(store.visit(plugin.library_db,account,nil,copy,function() error('old registration survived the move') end))
    assert(moved_registration and moved_registration.row==moved_copy_still_registered.row and moved_registration.relocated
        and bytes(old_sidecar)==old_record,'the move duplicated a row or rewrote the former sidecar')
    back()
    assert(reader.document.file==relocated and doc:getCurrentPage()==copy_page and calls==0,
        'relocated copy could not retain its page while source was absent')
    clean()
    assert(os.rename(moved,path))
    previous=reader;back()
    pump(function() return Reader.instance and Reader.instance~=previous and Reader.instance.document.file==path end,8)
    adopt(Reader.instance)
    assert(reader.annotation.annotations[1].page==bookmark and bytes(path)==original and calls==0,
        'returning from a relocated copy changed the original or used the network')
    local original_page=doc:getCurrentPage()
    local shortcut_menu,open_relocated=language_item('Open saved translated copy')
    assert(open_relocated,'the original reader lost the shortcut to the relocated translation')
    local saved_relocated=relocated..'.fixture-relocated'
    assert(os.rename(relocated,saved_relocated))
    write(relocated,archive:sub(1,-2)..string.char((archive:byte(-1)+1)%256))
    previous=reader;shortcut_menu:onMenuSelect(open_relocated)
    pump(function() return not plugin._cached_chapter_open end)
    assert(Reader.instance==previous and doc:getCurrentPage()==original_page
        and UIManager:getTopmostVisibleWidget().text==tr('The saved translated copy is unavailable or has changed.'),
        'the original reader used altered bytes from the relocated path')
    assert(os.rename(saved_relocated,relocated))
    clean()
    -- An unrelated file later occupying the old path must not shadow the move.
    write(copy,bytes(wrong))
    local ambiguous_path=folder..'/Duplicate.epub'
    local function edit_registration(sql)
        local db=assert(plugin.library_db:open())
        local stmt=db:prepare(sql)
        stmt:bind(ambiguous_path,relocated):step()
        stmt:close();db:close()
    end
    edit_registration([[INSERT INTO saved_translation_copies
        (path,source,book_id,chapter_uid,file_id,source_file_id,source_hash,bytes,title,archive_sha256,relocated)
        SELECT ?,source,book_id,chapter_uid,file_id,source_file_id,source_hash,bytes,title,archive_sha256,relocated
        FROM saved_translation_copies WHERE path=?]])
    local _,ambiguous_shortcut=language_item('Open saved translated copy')
    assert(not ambiguous_shortcut and Reader.instance==previous and doc:getCurrentPage()==original_page,
        'an ambiguous registration silently became an original-book shortcut')
    clean()
    edit_registration('DELETE FROM saved_translation_copies WHERE path=? AND path<>?')
    shortcut_menu,open_relocated=language_item('Open saved translated copy')
    shortcut_menu:onMenuSelect(assert(open_relocated))
    pump(function() return Reader.instance and Reader.instance~=previous and Reader.instance.document.file==relocated end,8)
    adopt(Reader.instance)
    assert(plugin._translation_mode=='bilingual' and doc:getCurrentPage()==copy_page
        and reader.annotation.annotations[1].page==copy_bookmark and bytes(path)==original and bytes(copy)==bytes(wrong) and calls==0,
        'reopening a moved translation from the original lost its own page, bookmark or language')
    local original_notes=assert(Doc:findSidecarFile(path))
    local original_notes_bytes=bytes(original_notes)
    local crypto=require('weread.lib.crypto')
    local function sibling_registration(file)
        local match
        assert(store.visit(plugin.library_db,account,nil,file,function(value) match=value end))
        return assert(match)
    end
    local function register_sibling(name,source_digest,prior_path)
        local registration={}
        for key,value in pairs(moved_registration) do registration[key]=value end
        registration.path=copy:match('^.+/')..name..'.epub'
        registration.relocated=false
        registration.source_archive_sha256=source_digest
        registration.title=name
        -- A valid ZIP comment makes this a different archive, with the same rendered text.
        assert(archive:sub(-2)=='\0\0')
        local contents=archive:sub(1,-3)..string.char(#name,0)..name
        registration.archive_sha256,registration.bytes=crypto.sha256_hex(contents),#contents
        write(registration.path,contents)
        local notes=Doc:open(registration.path)
        notes:saveSetting('weread_translation_original',reader.doc_settings:readSetting('weread_translation_original'))
        notes:saveSetting('weread_translation',reader.doc_settings:readSetting('weread_translation'))
        assert(notes:flush())
        assert(store.record(plugin.library_db,account,registration))
        if prior_path then
            local db=assert(plugin.library_db:open())
            local stmt=db:prepare('UPDATE saved_translation_copies SET source_alias=? WHERE path=?')
            stmt:bind(prior_path,registration.path):step()
            stmt:close();db:close()
        end
        return registration.path
    end
    local source_digest=assert(moved_registration.source_archive_sha256)
    local independent=folder..'/Independently linked original.epub'
    write(independent,original)
    local sibling=register_sibling('Sibling translation',source_digest)
    local other_source=register_sibling('Other source digest',string.rep('f',64))
    local other_alias=register_sibling('Different original location',source_digest,independent)
    local legacy=register_sibling('Legacy translation without digest',nil)
    local moved_original=folder..'/Original moved.epub'
    local modified_original=folder..'/Original changed.epub'
    local occupied_original=folder..'/Original conflicting notes.epub'
    local original_folder=Doc:getSidecarDir(moved_original,'doc')
    assert(fs.mkdir(original_folder))
    write(original_folder..'/'..Doc.getSidecarFilename(moved_original),original_notes_bytes)
    write(modified_original,original:sub(1,-2)..string.char((original:byte(-1)+1)%256))
    write(occupied_original,original)
    local occupied_records=Doc:open(occupied_original)
    occupied_records:saveSetting('last_xpointer','a different local reading record')
    assert(occupied_records:flush())
    local occupied_sidecar=assert(Doc:findSidecarFile(occupied_original))
    local occupied_bytes=bytes(occupied_sidecar)
    assert(os.rename(path,moved_original))
    local function original_picker()
        back()
        local missing_prompt=assert(UIManager:getTopmostVisibleWidget())
        assert(missing_prompt.text==tr('The original book is unavailable or has changed.') and type(missing_prompt.ok_callback)=='function',
            'a missing original with full proof had no recovery option')
        missing_prompt.ok_callback()
        local original_chooser=assert(UIManager:getTopmostVisibleWidget())
        original_chooser:changeToPath(folder)
        return original_chooser
    end
    picker=original_picker()
    UIManager:forceRePaint();Device.screen:shot(evidence..'/translation-fetch-moved-original-chooser.png')
    local original_confirm=picker.onConfirm
    UIManager:close(picker);original_confirm(moved_original)
    pump(function() return not plugin._cached_chapter_open end)
    assert(reader==Reader.instance and doc:getCurrentPage()==copy_page,'a closed chooser opened the moved original')
    for _,candidate in ipairs({modified_original,occupied_original}) do
        picker=original_picker();pick(picker,candidate)
        pump(function()
            local info=UIManager:getTopmostVisibleWidget()
            return info and info.text==tr('The selected file could not be verified as the moved original.')
        end,8)
        assert(reader==Reader.instance and doc:getCurrentPage()==copy_page and bytes(occupied_sidecar)==occupied_bytes)
        assert(not sibling_registration(sibling).source_alias,'an unverified move updated a sibling translation')
        clean()
    end
    picker=original_picker();pick(picker,moved_original)
    pump(function() return Reader.instance and Reader.instance.document.file==moved_original end,8)
    adopt(Reader.instance)
    assert(require('weread.lib.local_export').in_local_resume(plugin) and doc:getCurrentPage()>1
        and reader.annotation.annotations[1].page==bookmark and bytes(moved_original)==original
        and bytes(original_notes)==original_notes_bytes and calls==0,'moved original lost its bookmark or local-only state')
    assert(sibling_registration(sibling).source_alias==moved_original,
        'the verified original move was not shared with another saved translation of the same EPUB')
    assert(not sibling_registration(other_source).source_alias and not sibling_registration(legacy).source_alias
        and sibling_registration(other_alias).source_alias==independent,'the move changed an unproved or separately linked original')
    reader:onClose(false)
    open(sibling)
    assert(plugin._translation_mode=='bilingual' and doc.file==sibling)
    back()
    pump(function() return Reader.instance and Reader.instance.document.file==moved_original end,8)
    adopt(Reader.instance)
    assert(reader.annotation.annotations[1].page==bookmark and calls==0,
        'another saved translation could not return to the verified moved original')
    reader:onClose(false)
    open(relocated)
    assert(plugin._translation_mode=='bilingual' and reader.annotation.annotations[1].page==copy_bookmark,
        'opening the original modified the translation or its reading records')
    back()
    pump(function() return Reader.instance and Reader.instance.document.file==moved_original end,8)
    adopt(Reader.instance)
    assert(reader.annotation.annotations[1].page==bookmark and calls==0,'reopening the translation lost its new original path')
    reader:onClose(false)
    local moved_again=folder..'/Original moved again.epub'
    assert(os.rename(moved_original,moved_again))
    assert(os.rename(original_folder,Doc:getSidecarDir(moved_again,'doc')))
    open(sibling)
    picker=original_picker();pick(picker,moved_again)
    pump(function() return Reader.instance and Reader.instance.document.file==moved_again end,8)
    adopt(Reader.instance)
    assert(reader.annotation.annotations[1].page==bookmark and calls==0)
    assert(sibling_registration(sibling).source_alias==moved_again and sibling_registration(relocated).source_alias==moved_again
        and sibling_registration(other_alias).source_alias==independent and not sibling_registration(other_source).source_alias,
        'a second move did not update the matching group while preserving independent paths')
    reader:onClose(false)
    open(relocated);back()
    pump(function() return Reader.instance and Reader.instance.document.file==moved_again end,8)
    adopt(Reader.instance)
    assert(reader.annotation.annotations[1].page==bookmark and bytes(moved_again)==original and calls==0)
    local out=assert(io.open(evidence..'/translation-fetch-offline.json','w'));out:write(require('json').encode{result='PASS',new_process=true,
        original_bookmark_preserved=true,translated_copy_opened=true,bilingual_mode_retained=true,network_requests=0,
        return_from_copy=true,missing_or_changed_original_preserved_page=true,foreign_account_excluded=true,
        downloaded_translation_selection=true,downloaded_translation_search=true,copy_read_without_original=true,
        unavailable_translation_status=true,unavailable_translation_details=true,restored_copy_rechecked=true,
        hidden_and_inflight_selection_cancelled=true,
        local_handoffs=true,original_pending_position_preserved=true,close_upload_attempts=attempts,busy_sync_preserved=true,
        active_copy_reader_preserved=true,replacement_reopened=true,moved_copy_relinked=true,
        original_shortcut_reopened_moved_copy=true,
        original_shortcut_refused_altered_and_ambiguous_copy=true,
        moved_original_relinked=true,moved_original_refused_altered_and_foreign_records=true,
        moved_original_shared_with_matching_translations=true,moved_original_group_relinked_twice=true});out:close()
    reader:onClose(false);print('PASS: new-process offline translation return, same-reader reuse, replacement, bookmark, and account guard');return
end
open(path)
assert(plugin.library_db:putChapters('900001',{chapter}))
reader.bookmark:onToggleBookmark();bookmark=assert(reader.annotation.annotations[1]).page
local native_read=doc.getDocumentFileContent
doc.getDocumentFileContent=function(self,name) assert(tonumber(ffi.C.getpid())==parent,'translation child used inherited reader');return native_read(self,name) end
plugin:showReadingLanguage();pump(function() return not plugin.translation_job end)
local menu=assert(plugin._translation_menu);local download
for _,item in ipairs(menu.item_table) do if item.text==tr('Download existing translation') then download=item end end
assert(download,'existing translation entry absent')
menu:onMenuSelect(download)
assert(plugin.translation_fetch_job and plugin.translation_fetch_worker.job,'download did not use actual background worker')
local heartbeat=false;UIManager:scheduleIn(.05,function() heartbeat=true end)
pump(function() return not plugin.translation_fetch_job and heartbeat end)
local dialog=assert(plugin._translation_fetch_result,'translated result absent')
if os.getenv('WEREAD_TRANSLATION_RENEWAL')=='1' then
    assert(plugin.web_renewal.store:read().phase=='done'
        and plugin.settings:get('cookies').wr_skey=='XXXrenewed-native','translation did not verify and save renewed credentials')
end
UIManager:forceRePaint();Device.screen:shot(evidence..'/translation-fetch-result.png')
local record=assert(reader.doc_settings:readSetting('weread_translation_copies')['1'])
copy=record.path
local registered
assert(require('weread.lib.translation_saved_copies').visit(plugin.library_db,plugin.library_db:accountKey(),nil,copy,function(entry)
    registered=entry
end))
assert(registered and registered.file_id==record.file_id and registered.source==path
    and registered.archive_sha256==require('weread.lib.crypto').sha256_hex(bytes(copy)),
    'successful publication did not register the copy before opening')
assert(copy~=path and bytes(path)==original and reader.annotation.annotations[1].page==bookmark,'download changed original file/bookmark')
assert(plugin.settings:get_book('900001').cached_chapters['1']==path,'download replaced normal cached chapter')
local accepted_copy=bytes(copy)
assert(record.blocks==12 and record.file_id~=Identity.read_document(doc,'900001').file_id,'new copy has no independent identity')
local old_reader=reader;dialog.ok_callback()
pump(function() return Reader.instance and Reader.instance~=old_reader and Reader.instance.document.file==copy end)
adopt(Reader.instance)
assert(plugin._translation_mode=='bilingual' and not plugin.progress_sync.verified,'copy did not open bilingually/unverified')
assert(plugin.settings:get_book('900001').cached_chapters['1']==path,'copy open replaced normal cached chapter')
local text=doc:getTextFromPositions({x=1,y=1},{x=Device.screen:getWidth()-2,y=Device.screen:getHeight()-2},true)
assert(text and text.text:find('Original',1,true) and text.text:find('译文',1,true),'native bilingual copy text missing')
UIManager:forceRePaint();Device.screen:shot(evidence..'/translation-fetch-bilingual.png')
reader:onClose(false);open(path)
assert(reader.annotation.annotations[1].page==bookmark and bytes(path)==original,'ordinary original reopen lost bookmark/file')
assert(Fetch.start(plugin))
local interrupted_path=assert(plugin.translation_fetch_job).output.path
local interrupted_pid=plugin.translation_fetch_worker.job.pid
plugin.isNetworkLinkAvailable=function() return false end
plugin:onNetworkDisconnected()
assert(not plugin.translation_fetch_job and not require('libs/libkoreader-lfs').attributes(interrupted_path)
    and bytes(copy)==accepted_copy,'disconnect lost the existing copy or left an unfinished file')
pump(function() return require('ffi/util').isSubProcessDone(interrupted_pid) end)
local offline=assert(plugin._translation_fetch_result,'disconnect did not offer the saved copy')
assert(offline.ok_text==tr('Open saved translated copy'),'wrong disconnect action')
plugin.client.request=function() error('offline copy tried HTTP') end
old_reader=reader;offline.ok_callback()
local verify=assert(plugin.translation_fetch_job)
plugin:onNetworkDisconnected()
assert(plugin.translation_fetch_job==verify,'disconnect canceled local copy verification')
pump(function() return Reader.instance and Reader.instance~=old_reader and Reader.instance.document.file==copy end)
adopt(Reader.instance);assert(plugin._translation_mode=='bilingual','offline copy lost mode')
reader:onClose(false);open(path)
assert(Fetch.start(plugin));local job=assert(plugin.translation_fetch_job);local partial=job.output.path;local pid=plugin.translation_fetch_worker.job.pid
plugin.busy_message:onTapClose()
assert(not plugin.translation_fetch_job and not require('libs/libkoreader-lfs').attributes(partial),'cancel retained partial output')
pump(function() return require('ffi/util').isSubProcessDone(pid) end)
assert(Fetch.start(plugin));job=assert(plugin.translation_fetch_job);partial=job.output.path
reader.rolling:onGotoPage(2);plugin:onPageUpdate()
assert(not plugin.translation_fetch_job and not require('libs/libkoreader-lfs').attributes(partial),'page movement retained download')
assert(bytes(path)==original and bytes(copy)~='','original or accepted copy lost')
-- Only the real worker child gets a kernel file-size limit. The libarchive
-- writer must fail, and its unaccepted output must be removed by the parent.
local core=require('weread.lib.translation_fetch');local run=core.run
core.run=function(...)
    assert(tonumber(ffi.C.getpid())~=parent,'file limit reached the UI process')
    ffi.cdef[[struct wr_fetch_rlimit { unsigned long current; unsigned long maximum; };
        int setrlimit(int, const struct wr_fetch_rlimit *);
        typedef void (*wr_fetch_handler)(int); wr_fetch_handler signal(int,wr_fetch_handler);]]
    ffi.C.signal(25,ffi.cast('wr_fetch_handler',1))
    assert(ffi.C.setrlimit(1,ffi.new('struct wr_fetch_rlimit',{512,512}))==0)
    local ok,reason=pcall(run,...)
    assert(not ok and tostring(reason)=='translation_fetch/package_failed','kernel archive write did not fail as expected')
    return {ok=false,kernel_limit_observed=true}
end
local worker=plugin.translation_fetch_worker;local start=worker.start;local kernel_limit=false
worker.start=function(self,task,callback) return start(self,task,function(value)
    kernel_limit=type(value)=='table' and value.kernel_limit_observed==true;callback(value)
end) end
reader.rolling:onGotoPage(1);assert(Fetch.start(plugin));partial=plugin.translation_fetch_job.output.path
pump(function() return not plugin.translation_fetch_job end)
assert(kernel_limit and not require('libs/libkoreader-lfs').attributes(partial),'kernel-limited worker left partial output')
assert(bytes(path)==original and bytes(copy)==accepted_copy,'failed publication changed accepted files')
core.run=run;worker.start=start;clean()
local result={result='PASS',synthetic_only=true,existing_translation_blocks=12,independent_worker=true,
    parent_archive_not_used_by_child=true,ui_heartbeat=true,original_epub_unchanged=true,original_bookmark_preserved=true,
    distinct_epub_identity=true,bilingual_copy_opened=true,offline_shortcut_reopened=true,offline_http=0,
    cancel_partial_removed=true,page_movement_cancelled=true,cloud_upload_permission_granted=false,account_data_posts=0,
    generation_requests=0,translation_mode_requests=0,kernel_archive_limit_cleaned=true}
local out=assert(io.open(evidence..'/translation-fetch.json','w'));out:write(require('json').encode(result));out:close()
out=assert(io.open(private_state,'w'));out:write(require('json').encode{original=path,copy=copy,bookmark=bookmark,
    original_sha256=require('weread.lib.crypto').sha256_hex(original)});out:close()
reader:onClose(false)
print('PASS: native existing-translation copy download, independent archive/worker, bilingual open, offline shortcut and cancellation')
