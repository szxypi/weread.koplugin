-- Normal plugin selection with multiple real cached chapter files and a full
-- download. All traffic uses the isolated synthetic HTTP server.
require('setupkoenv')
local home,evidence=assert(os.getenv('KO_HOME')),assert(os.getenv('WEREAD_EVIDENCE'))
G_defaults=require('luadefaults'):open()
G_reader_settings=require('luasettings'):open(home..'/settings.reader.lua')
G_reader_settings:saveSetting('extra_plugin_paths',{home..'/plugins'})
G_reader_settings:saveSetting('language','zh_CN');G_reader_settings:saveSetting('color_rendering',false)
require('gettext').changeLang('zh_CN')
package.path=home..'/plugins/weread.koplugin/?.lua;'..package.path
local Device=require('device');require('document/canvascontext'):init(Device)
assert(require('weread.lib.mock_environment').save{enabled=true,host='127.0.0.1',port=tonumber(os.getenv('WEREAD_MOCK_PORT'))})
local settings=require('weread.lib.settings'):new();assert(settings.mock_endpoint)
local cb_resume=os.getenv('WEREAD_TEST_CB_RESUME')=='1'
local cb_edit=os.getenv('WEREAD_TEST_CB_HIGHLIGHT_EDIT')=='1'
local original_chapter=os.getenv('WEREAD_TEST_RESUME_ORIGINAL_CHAPTER')=='1'
local sync=settings:get('sync');sync.pull_on_open=false;sync.upload_on_close=false;sync.upload_interval_minutes=0;settings:set('sync',sync)
local cache=settings:get('cache');cache.auto_prefetch_next_chapter=false;cache.download_book_images=false;cache.download_underlines_and_thoughts=false;settings:set('cache',cache)
local config=settings:get('read_report');config.enabled=false;settings:set('read_report',config);settings:flush()
local offline=os.getenv('WEREAD_READING_REOPEN')=='1'
local retained_service_unavailable=os.getenv('WEREAD_TEST_RETAINED_SERVICE_UNAVAILABLE')=='1'
local Common=require('weread.ui.common')
Common.isNetworkOnline=function() return not offline or retained_service_unavailable end
Common.isNetworkConnected=Common.isNetworkOnline
local Client=require('weread.lib.client');local request=Client.request
function Client:request(options)
    assert(not offline or retained_service_unavailable,'offline HTTP attempted')
    return request(self,options)
end
local Loader=require('pluginloader');Loader.enabled_plugins,Loader.disabled_plugins,Loader.loaded_plugins={},{},{}
for _i,entry in ipairs(Loader:_discover()) do if entry.name=='weread' then Loader:_load{entry} end end
assert(#Loader.enabled_plugins==1)
package.path=home..'/plugins/weread.koplugin/?.lua;'..package.path
local UI=require('ui/uimanager');UI:setRunForeverMode();UI:setInputTimeout(0)
local socket,json=require('socket'),require('json')
local FM,Reader=require('apps/filemanager/filemanager'),require('apps/reader/readerui')
local Source,Dom=require('weread.lib.position_source'),require('weread.lib.source_dom')
local tr=require('weread.lib.plugin_util').tr
local id=cb_resume and 'CB_SyntheticResume' or (os.getenv('WEREAD_TEST_LARGE_BOOK_ID')=='1' and '9007199254740993' or '900001')
local format=os.getenv('WEREAD_TEST_CONTENT_FORMAT')=='txt' and 'web_txt' or 'web_xhtml'
local accept_download_prompt,accept_read_prompt=true,true
local function tick()
    UI:setInputTimeout(0);UI:handleInput()
    local dialog=UI:getTopmostVisibleWidget()
    if dialog and dialog.ok_callback and (accept_download_prompt and dialog.ok_text==tr('Download')
        or accept_read_prompt and dialog.ok_text==tr('Read now')) then
        dialog.ok_callback();UI:close(dialog)
    end
end
local function pump(predicate)
    local deadline=socket.gettime()+65
    while not predicate() do assert(socket.gettime()<deadline,'cached resume deadline');tick();socket.sleep(.01) end
end
local function clean(reader)
    while UI:getTopmostVisibleWidget() and UI:getTopmostVisibleWidget()~=reader do UI:close(UI:getTopmostVisibleWidget()) end
end
local function shot(name) UI:forceRePaint();Device.screen:shot(evidence..'/'..name..'.png') end
local function close_reader(allow_retained)
    local reader=assert(Reader.instance)
    pump(function()
        local progress=reader.weread.progress_sync
        return progress.current_book_id==id or allow_retained and reader.weread:isRetainedChapter() and progress.state=='unverified'
    end)
    clean(reader)
    reader.weread:onFlushSettings();reader:onClose(false)
    assert(not Reader.instance)
    if not FM.instance then FM:showFiles(home) end
end
local function press(view,label)
    for _i,buttons in ipairs({view._action_buttons or {},view._footer_actions or {}}) do
        for _j,button in ipairs(buttons) do if button.text==tr(label) then assert(button.enabled~=false);button.callback();return end end
    end
    error('missing cached reading action',0)
end
local function fallback_warning(accept)
    local dialog
    pump(function()
        dialog=UI:getTopmostVisibleWidget()
        return dialog and dialog.ok_text==tr('Read cached copy') and dialog.ok_callback and dialog.cancel_callback
    end)
    if not accept then UI:forceRePaint();Device.screen:shot(evidence..'/resume-warning.png') end
    if accept then dialog.ok_callback() else dialog.cancel_callback() end
    tick()
end
local function book(host) return assert(host.settings:get_book(id)) end
local function replace_with_identical_file(path)
    local original=path..'.original'
    assert(os.rename(path,original))
    local input=assert(io.open(original,'rb'))
    local output=assert(io.open(path,'wb'))
    assert(output:write(assert(input:read('*a'))));assert(output:close());assert(input:close())
    return original
end
local function patch(host,values)
    local books=host.settings:get('books',{});local latest=book(host)
    for key,value in pairs(values) do if value==false then latest[key]=nil else latest[key]=value end end
    books[id]=latest;host.settings:set('books',books);host.settings:flush()
end
local function detail()
    if not FM.instance then FM:showFiles(home) end
    local host=assert(FM.instance.weread)
    host:closeWeReadUI();host:showBookshelf()
    local view=assert(host.shelf_view);local selected
    if cb_resume then
        for index,row in ipairs(view.books) do
            if tostring(row.bookId or row.book_id)==id then
                local page=math.floor((index-1)/view.page_size)+1
                if view.page~=page then host:showShelfView('books',nil,nil,{page=page});view=assert(host.shelf_view) end
                break
            end
        end
    end
    for _i,row in ipairs(view:getVisibleBooks()) do if tostring(row.bookId or row.book_id)==id then selected=row end end
    assert(selected);UI:forceRePaint();view.on_select(selected,'books')
    pump(function() return host._book_detail_view and not host.book_metadata_context end)
    return host,host._book_detail_view
end
local function read_from_shelf(expected,before_read)
    local selected_host,detail_view=detail()
    if before_read then before_read(selected_host) end
    press(detail_view,'▤ Read')
    pump(function() return Reader.instance and Reader.instance.document and (not expected or Reader.instance.document.file==expected) end)
    return Reader.instance,Reader.instance.weread
end
local function ready(reader)
    pump(function() return reader.weread.source_position:current()~=nil end)
    return assert(reader.weread.source_position:current())
end
local function filter_chapters(current, view, query)
    local button=assert(view._toolbar_buttons[3])
    assert(button.text==tr('Find chapter'))
    UI:forceRePaint()
    button:onTapSelectButton()
    local dialog=assert(view._shelf_popup)
    dialog:setInputText(query)
    dialog.buttons[1][2].callback()
    local filtered=assert(current._chapter_list_view)
    assert(filtered~=view and not view._shelf_popup)
    UI:forceRePaint()
    return filtered
end
local function check_full_chapter_status(current)
    local chapters=assert(current:ensureChaptersLoaded(book(current)))
    local manifest={}
    for _,chapter in ipairs(chapters) do manifest[#manifest+1]={chapter_uid=tostring(chapter.chapterUid or chapter.chapterId)} end
    assert(#manifest>1,'full-book catalog was empty')
    assert(dofile(debug.getinfo(1,'S').source:match('^@(.*/)')..'owner_full_cache_status_case.lua')(
        {book_id=id,full_manifest=manifest},current,current.ui,pump))
end
local function check_saved_chapter_picker(reader, with_standalone)
    local full,current=reader.document.file,reader.weread
    local before_page=reader:getCurrentPage()
    local long_catalog=assert(current.library_db:getChapters(id))
    local original_count=#long_catalog
    for index=original_count+1,5000 do
        long_catalog[index]={chapterUid=tostring(10000+index),title='Synthetic uncached chapter '..index}
    end
    assert(current.library_db:putChapters(id,long_catalog))
    local ffi=require('ffi')
    local pid=tonumber(ffi.C.getpid())
    local read_catalog=current.library_db.getChapterTitlePositions
    local blocked_detail=assert(current:showBookMenu(book(current)))
    current.library_db.getChapterTitlePositions=function(self,book_id,ids)
        assert(tonumber(ffi.C.getpid())~=pid,'saved chapter catalog was read on the interface')
        socket.sleep(.9)
        return read_catalog(self,book_id,ids)
    end
    press(blocked_detail,'Downloaded chapters')
    assert(current._saved_chapter_load and not current._saved_chapter_menu and not current.busy_message)
    local heartbeat=false
    UI:scheduleIn(.1,function() heartbeat=true end)
    pump(function() return heartbeat end)
    assert(current._saved_chapter_load and not current._saved_chapter_menu and reader:getCurrentPage()==before_page)
    pump(function() return current.busy_message~=nil end)
    assert(current._saved_chapter_load)
    current.busy_message:onTapClose()
    assert(not current._saved_chapter_load and not current._saved_chapter_menu and current._book_detail_view==blocked_detail)
    press(blocked_detail,'Downloaded chapters')
    UI:close(blocked_detail)
    assert(not current._saved_chapter_load and not current._saved_chapter_menu)
    current.library_db.getChapterTitlePositions=read_catalog
    assert(reader:getCurrentPage()==before_page)
    local function picker(from_catalog)
        clean(reader)
        local detail_view=assert(current:showBookMenu(book(current)))
        press(detail_view,from_catalog and '☷ Chapter list' or 'Downloaded chapters')
        pump(function() return current._saved_chapter_menu and not current._saved_chapter_load end)
        local menu=assert(current._saved_chapter_menu)
        assert(menu.title==tr('Downloaded chapters'))
        if from_catalog then
            assert(current._book_detail_view==detail_view and not current._chapter_list_view and Reader.instance==reader,
                'the missing catalog did not return the saved list over the same detail')
        end
        local has_separate_copy=false
        for _,item in ipairs(menu.item_table) do
            if item.chapter and item.chapter.cached_path then has_separate_copy=true;break end
        end
        assert((menu.subtitle==tr('Hold a separately downloaded chapter to remove its copy'))==has_separate_copy,
            'saved chapter details did not show the appropriate local removal hint')
        return menu
    end
    -- Keep long legacy titles off the first page. The actual pipe must carry
    -- more than 8 MiB from a single background scan without publishing a
    -- partial list, even while the reader is handling input.
    local list_size=G_reader_settings:readSetting('items_per_page')
    G_reader_settings:saveSetting('items_per_page',3)
    local long_title=('合成旧标题\n'):rep(200000)
    assert((original_count-3)*#long_title>8*1024*1024)
    current.library_db.getChapterTitlePositions=function(self,book_id,ids)
        assert(tonumber(ffi.C.getpid())~=pid,'oversized catalog rescanned in the interface')
        local titles,positions=read_catalog(self,book_id,ids)
        for uid,position in pairs(positions) do
            if position>3 then titles[uid]=long_title..uid end
        end
        return titles,positions
    end
    local Transfer=require('weread.lib.saved_chapter_transfer')
    local transfer_write=Transfer.write
    Transfer.write=function(result,send)
        local first=true
        return transfer_write(result,function(bytes)
            local sent=send(bytes)
            if first and sent then first=false;socket.sleep(.65) end
            return sent
        end)
    end
    clean(reader)
    local transfer_detail=assert(current:showBookMenu(book(current)))
    press(transfer_detail,'Downloaded chapters')
    local worker=assert(current._saved_chapter_load).worker
    local worker_pid=assert(worker.job).pid
    local bytes_read, read=0, worker.runner.read
    worker.runner.read=function(fd)
        local bytes=read(fd)
        if bytes then bytes_read=bytes_read+#bytes end
        return bytes
    end
    pump(function() return bytes_read>0 end)
    heartbeat=false
    UI:scheduleIn(.1,function() heartbeat=true end)
    pump(function() return heartbeat and current.busy_message~=nil end)
    assert(current._saved_chapter_load and not current._saved_chapter_menu and reader:getCurrentPage()==before_page)
    current.busy_message:onTapClose()
    pump(function() return worker.runner.done(worker_pid) end)
    assert(not current._saved_chapter_load and not current._saved_chapter_menu
        and current._book_detail_view==transfer_detail,'cancelling a partial transfer changed the current view')
    Transfer.write=transfer_write
    local large_menu=picker()
    local last_entry=large_menu.item_table[original_count]
    assert(#large_menu.item_table==original_count and last_entry.text==long_title..last_entry.chapter_id,
        'large legacy projection lost downloaded chapters or title bytes')
    clean(reader)
    current.library_db.getChapterTitlePositions=read_catalog
    local jump_menu=picker()
    local target_id=jump_menu.item_table[original_count].chapter_id
    jump_menu:onLeftButtonTap()
    local jump_dialog=assert(jump_menu._shelf_popup)
    jump_dialog:setInputText('no such saved chapter')
    jump_dialog.buttons[1][2].callback()
    assert(#jump_menu.item_table==1 and not jump_menu.item_table[1].select_enabled)
    jump_menu:onLeftButtonTap()
    jump_dialog=assert(jump_menu._shelf_popup)
    jump_dialog:setInputText(tostring(original_count))
    jump_dialog.buttons[2][1].callback()
    UI:forceRePaint()
    local focused=assert(jump_menu:getFocusItem())
    assert(focused.entry.chapter_id==target_id and jump_menu.page==jump_menu:getPageNumber(original_count)
        and #jump_menu.item_table==original_count and reader:getCurrentPage()==before_page,
        'saved catalog jump missed its entry or changed reading position')
    clean(reader)
    if list_size then G_reader_settings:saveSetting('items_per_page',list_size)
    else G_reader_settings:delSetting('items_per_page') end
    local function turn_past_end(action)
        clean(reader)
        local previous=G_reader_settings:readSetting('end_document_action')
        G_reader_settings:saveSetting('end_document_action',action)
        reader.rolling:onGotoPage(reader.document:getPageCount())
        reader.rolling:onGotoViewRel(1)
        if previous then G_reader_settings:saveSetting('end_document_action',previous)
        else G_reader_settings:delSetting('end_document_action') end
    end
    local function check_replaced_reader_file(chapter_id)
        clean(reader)
        local document=reader.document
        local path,session=document.file,current._reader_session_gen
        local page,point=reader:getCurrentPage(),document:getXPointer()
        local backup=path..'.opened-before-replacement'
        local Context=require('weread.lib.reader_progress_context')
        local viewport=assert(Context.capture(current))
        local function choose_current_row()
            current:showSavedChapters(id,nil,{file=path,current_chapter=chapter_id,
                is_current=function() return Context.current(current,viewport) end,
                load_book=function() return book(current) end})
            pump(function() return current._saved_chapter_menu and not current._saved_chapter_load end)
            local saved_menu=assert(current._saved_chapter_menu)
            for index,row in ipairs(saved_menu.item_table) do
                if row.chapter_id==chapter_id then
                    saved_menu:onGotoPage(saved_menu:getPageNumber(index));return saved_menu,row
                end
            end
        end
        local old_menu,old_selection=choose_current_row()
        local current_label=tr('Current chapter')..' · '
        assert(old_selection and old_selection.text:find(current_label,1,true)==1)
        assert(os.rename(path,backup))
        local input,output=assert(io.open(backup,'rb')),assert(io.open(path,'wb'))
        assert(output:write(input:read('*a')));assert(input:close());assert(output:close())
        local info,notice=current.showInfo
        current.showInfo=function(_,message) notice=message end
        local unavailable=tr('The downloaded chapter is unavailable or could not be verified.')
        old_menu:onMenuSelect(old_selection)
        local stale_selection_refused=notice==unavailable and current._saved_chapter_menu==old_menu
        if current._saved_chapter_menu==old_menu then UI:close(old_menu) end
        notice=nil
        local menu,selection=choose_current_row()
        menu:onMenuSelect(assert(selection))
        pump(function() return not current._cached_chapter_open end)
        local marked=selection.text:find(current_label,1,true)
        current.showInfo=info
        assert(os.rename(backup,path))
        assert(stale_selection_refused and not marked and notice==unavailable
            and Reader.instance==reader and reader.document==document and current._reader_session_gen==session
            and reader:getCurrentPage()==page and document:getXPointer()==point and current._saved_chapter_menu==menu,
            'the saved chapter picker accepted a replacement at the active EPUB path')
        UI:close(menu)
    end
    local menu,standalone_next
    if with_standalone then
        local saved=book(current)
        local single=assert(saved.cached_chapters['2'])
        standalone_next=assert(saved.cached_chapters['4'])
        patch(current,{cached_full_book=false,cached_file=false,cached_chapters={['2']=single,['4']=single..'.missing'}})
        menu=picker()
        assert(#menu.item_table==1 and menu.item_table[1].text=='合成重复章节','offline picker included a missing chapter')
        menu:onMenuSelect(menu.item_table[1])
        pump(function() return Reader.instance and Reader.instance.document.file==single end)
        reader=assert(Reader.instance);current=assert(reader.weread)
        assert(Source.read_document(reader.document,id,2),'saved chapter opened a different EPUB')
        -- A stale mapping has valid EPUB bytes for another chapter.
        patch(current,{cached_chapters={['2']=single,['3']=standalone_next}})
        clean(reader);assert(current:onShowWeReadQuickMenu())
        pump(function() return not current._cached_chapter_open end)
        local quick=assert(UI:getTopmostVisibleWidget());UI:forceRePaint()
        assert(quick:getButtonById('reader_progress')):onTapSelectButton()
        pump(function() return current._weread_reader_progress~=nil end)
        local progress=current._weread_reader_progress.dialog;UI:forceRePaint()
        local next_button=assert(progress:getButtonById('progress_next_chapter'))
        assert(next_button.enabled~=false);next_button:onTapSelectButton()
        pump(function() return current._saved_chapter_menu~=nil end)
        menu=assert(current._saved_chapter_menu)
        assert(Reader.instance==reader and menu.subtitle==tr('Chapter unavailable offline')
            and #menu.item_table==1 and menu.item_table[1].chapter_id=='2'
            and menu.item_table[1].text:find(tr('Current chapter'),1,true)==1,
            'progress panel offered or opened a stale chapter copy')
        clean(reader)
        patch(current,{cached_chapters={['2']=single,['4']=single..'.missing'}})
    end
    assert(current.library_db:putChapters(id,{}))
    local catalog_path=assert(require('weread.lib.content').catalog_cache_path(current.settings,book(current)))
    assert(os.remove(catalog_path))
    if with_standalone then
        local without_open_chapter,open_chapter={}
        for i=1,original_count do
            local chapter=long_catalog[i]
            if tostring(chapter.chapterUid)=='2' then
                open_chapter=chapter
            else
                without_open_chapter[#without_open_chapter+1]=chapter
            end
        end
        local open_path=reader.document.file
        patch(current,{chapters=false,cached_chapters={['2']=open_path,['4']=standalone_next}})
        assert(current.library_db:putChapters(id,without_open_chapter))
        turn_past_end('next_file')
        local end_page=reader:getCurrentPage()
        pump(function() return not current._cached_chapter_open and not current._saved_chapter_load end)
        menu=assert(current._saved_chapter_menu,'a catalog missing the open chapter suppressed the saved picker')
        assert(Reader.instance==reader and reader.document.file==open_path and reader:getCurrentPage()==end_page
            and menu.subtitle==tr('Chapter order is unavailable offline') and #menu.item_table==2,
            'unverified chapter order changed the open file, page, or list')
        assert(menu:getFocusItem().entry.chapter_id=='2' and menu.item_table[2].text:find(tr('Current chapter'),1,true)==1,
            'an incomplete catalog lost the verified current chapter')
        clean(reader)
        local link_available=current.isNetworkLinkAvailable
        current.isNetworkLinkAvailable=function() return true end
        -- The device reports a link, while this fresh process cannot use HTTP.
        turn_past_end('next_file')
        pump(function() return not current._cached_chapter_open and not current._saved_chapter_load end)
        menu=assert(current._saved_chapter_menu,'a connected link suppressed the picker for an incomplete catalog')
        assert(Reader.instance==reader and reader.document.file==open_path and reader:getCurrentPage()==end_page
            and menu.subtitle==tr('Could not verify the saved chapter order') and #menu.item_table==2,
            'a connected link changed the open file, page, or saved list')
        assert(menu:getFocusItem().entry.chapter_id=='2','a connected link lost the verified current chapter')
        assert(current.library_db:putChapters(id,{assert(open_chapter)}))
        local show_info,notice=current.showInfo
        current.showInfo=function(_,message) notice=message end
        turn_past_end('next_file')
        pump(function() return not current._cached_chapter_open end)
        assert(not current._saved_chapter_menu and notice==tr('You have reached the last chapter.')
            and reader.document.file==open_path and reader:getCurrentPage()==end_page,
            'a connected link failed to report a confirmed last chapter')
        current.showInfo=show_info
        current.isNetworkLinkAvailable=link_available
        clean(reader)
        assert(current.library_db:putChapters(id,{}))
        patch(current,{cached_chapters={['2']=open_path,['4']=open_path..'.missing'}})
        menu=picker()
        pump(function() return menu.item_table[1].text=='合成重复章节' end)
        assert(#menu.item_table==1 and menu.item_table[1].chapter_id=='2',
            'catalog-free single EPUB did not restore its own title')
        patch(current,{cached_chapters={['5']=open_path,['4']=standalone_next}})
        turn_past_end('next_file')
        pump(function() return not current._cached_chapter_open and not current._saved_chapter_load end)
        menu=assert(current._saved_chapter_menu)
        assert(#menu.item_table==1 and menu.item_table[1].chapter_id=='4'
            and not menu.item_table[1].text:find(tr('Current chapter'),1,true)
            and Reader.instance==reader and reader:getCurrentPage()==end_page,
            'an invalid current-file mapping marked another chapter or moved the reader')
        patch(current,{cached_chapters={['2']=reader.document.file,['4']=standalone_next}})
        clean(reader);assert(current:onShowWeReadQuickMenu())
        pump(function() return not current._cached_chapter_open end)
        local shortcuts=assert(UI:getTopmostVisibleWidget());UI:forceRePaint()
        assert(shortcuts:getButtonById('chapter_list')):onTapSelectButton()
        pump(function() return current._saved_chapter_menu~=nil end)
        menu=assert(current._saved_chapter_menu)
        assert(menu:getFocusItem().entry.chapter_id=='2'
            and menu.item_table[1].text:find(tr('Current chapter'),1,true)==1,
            'catalog-free single EPUB shortcuts lost the current chapter')
        check_replaced_reader_file('2')
        turn_past_end('next_file')
        pump(function() return not current._cached_chapter_open and not current._saved_chapter_load end)
        menu=assert(current._saved_chapter_menu,'automatic advance did not show the offline chapter picker')
        assert(Reader.instance==reader and UI:getTopmostVisibleWidget()==menu and #menu.item_table==2,
            'automatic advance left the current reader or missed the other saved chapter')
        assert(menu:getFocusItem().entry.chapter_id=='2','catalog-free automatic advance lost the current chapter')
        local chosen=menu.item_table[2]
        assert(chosen.chapter_id=='4')
        menu:onMenuSelect(chosen)
        pump(function() return Reader.instance and Reader.instance.document.file==standalone_next end)
        reader=assert(Reader.instance);current=assert(reader.weread)
        assert(Source.read_document(reader.document,id,4),'automatic fallback opened the wrong standalone source')
    end
    patch(current,{cached_full_book=full,cached_file=full,cached_chapters={}})
    local previous_size=G_reader_settings:readSetting('items_per_page')
    G_reader_settings:saveSetting('items_per_page',3)
    if with_standalone then
        clean(reader)
        local Context=require('weread.lib.reader_progress_context')
        local viewport=assert(Context.capture(current))
        current:showSavedChapters(id,nil,{is_current=function() return Context.current(current,viewport) end,
            load_book=function() return book(current) end,current_chapter='4'})
        pump(function() return not current._saved_chapter_load end)
        local anchored=assert(current._saved_chapter_menu)
        assert(anchored.page==anchored:getPageNumber(4) and anchored.page>1
            and anchored:getFocusItem().entry.chapter_id=='4'
            and anchored.item_table[4].text:find(tr('Current chapter'),1,true)==1,
            'saved picker did not restore the opening chapter on its own page')
        local page,pointer=reader:getCurrentPage(),reader.document:getXPointer()
        anchored:onMenuSelect(anchored.item_table[4])
        assert(not current._saved_chapter_menu and not current._cached_chapter_open and Reader.instance==reader
            and reader:getCurrentPage()==page and reader.document:getXPointer()==pointer,
            'selecting the reading chapter did not return to the original viewport')
        local ChapterSearch=require('weread.ui.chapter_search')
        local label,labels=ChapterSearch.label,0
        ChapterSearch.label=function(...) labels=labels+1;return label(...) end
        menu=picker(true)
        ChapterSearch.label=label
        assert(labels==menu.perpage and labels<#menu.item_table,
            'opening downloaded chapters formatted labels outside its visible page')
    else
        turn_past_end('next_file')
        local end_page=reader:getCurrentPage()
        pump(function() return not current._cached_chapter_open and not current._saved_chapter_load end)
        local automatic=assert(current._saved_chapter_menu)
        assert(automatic.page==automatic:getPageNumber(6) and automatic.page>1
            and automatic:getFocusItem().entry.chapter_id=='6'
            and automatic.item_table[6].text:find(tr('Current chapter'),1,true)==1
            and Reader.instance==reader and reader:getCurrentPage()==end_page,
            'automatic advance lost the combined EPUB chapter or moved the reader')
        turn_past_end('pop-up')
        pump(function() return not current._cached_chapter_open end)
        local quick=assert(UI:getTopmostVisibleWidget())
        local downloaded=assert(quick:getButtonById('chapter_list'))
        assert(downloaded.text==tr('Downloaded chapters') and downloaded.enabled~=false)
        assert(quick:getButtonById('next_chapter').enabled==false)
        UI:forceRePaint()
        downloaded:onTapSelectButton()
        pump(function() return current._saved_chapter_menu~=nil end)
        menu=assert(current._saved_chapter_menu)
        assert(menu.page==menu:getPageNumber(6) and menu.page>1 and menu:getFocusItem().entry.chapter_id=='6'
            and menu.item_table[6].text:find(tr('Current chapter'),1,true)==1,
            'catalog-free combined EPUB shortcuts lost the current chapter')
        local combined_page,combined_point=reader:getCurrentPage(),reader.document:getXPointer()
        menu:onMenuSelect(menu.item_table[6])
        assert(not current._saved_chapter_menu and not current._cached_chapter_open and Reader.instance==reader
            and reader:getCurrentPage()==combined_page and reader.document:getXPointer()==combined_point,
            'selecting the current combined chapter did not keep the exact reading viewport')
        check_replaced_reader_file('6')
        clean(reader);assert(current:onShowWeReadQuickMenu())
        pump(function() return not current._cached_chapter_open end)
        quick=assert(UI:getTopmostVisibleWidget());UI:forceRePaint()
        assert(quick:getButtonById('reader_progress')):onTapSelectButton()
        pump(function() return current._weread_reader_progress~=nil end)
        local progress=current._weread_reader_progress.dialog;UI:forceRePaint()
        local page=reader:getCurrentPage()
        assert(progress:getButtonById('progress_saved_chapters')):onTapSelectButton()
        pump(function() return current._saved_chapter_menu~=nil end)
        menu=assert(current._saved_chapter_menu)
        assert(menu.page==menu:getPageNumber(6) and menu:getFocusItem().entry.chapter_id=='6'
            and reader:getCurrentPage()==page and Reader.instance==reader,
            'catalog-free progress panel lost the current chapter or moved the reader')
    end
    pump(function() return menu.item_table[4].text=='4. 合成重复章节' end)
    assert(#menu.item_table==6 and menu.item_table[2].text=='2. 合成重复章节',
        'the combined file did not supply ordered titles without the catalog')
    local last=menu:getPageNumber(5)
    assert(last>1)
    menu:onGotoPage(last)
    for y,row in ipairs(menu.layout) do
        if row[1] and row[1].entry and row[1].entry.chapter_id=='5' then
            menu:moveFocusTo(1,y,require('ui/widget/focusmanager').FORCED_FOCUS)
            break
        end
    end
    assert(menu:getFocusItem().entry.chapter_id=='5')
    local function query(value)
        UI:forceRePaint()
        assert(menu.title_bar.left_button).callback()
        local search=assert(menu._shelf_popup)
        search:setInputText(value);search.buttons[1][2].callback()
    end
    local stale=menu.item_table[5]
    query('合成重复章节')
    assert(#menu.item_table==2 and menu.item_table[1].chapter_id=='2' and menu.item_table[2].chapter_id=='4')
    menu:onMenuSelect(stale)
    assert(not current._cached_chapter_open,'a chapter from the previous result list could still be opened')
    UI:forceRePaint()
    assert(menu.title_bar.left_button).callback()
    assert(menu._shelf_popup).buttons[1][1].callback()
    assert(menu.page==last and menu:getFocusItem().entry.chapter_id=='5',
        'clearing downloaded search lost the original page or focus')
    query('４')
    assert(#menu.item_table==1 and menu.item_table[1].chapter_id=='4','chapter ID no longer matches after title recovery')
    if previous_size then G_reader_settings:saveSetting('items_per_page',previous_size)
    else G_reader_settings:delSetting('items_per_page') end
    shot('downloaded-chapter-picker')
    local original_reader=reader
    menu:onMenuSelect(menu.item_table[1])
    pump(function() return Reader.instance and Reader.instance.document.file==full end)
    reader=assert(Reader.instance)
    local target=assert(Dom.chapter_start(reader.document,id,'4'))
    pump(function() return reader.document:isXPointerInCurrentPage(target) end)
    assert(with_standalone or reader==original_reader,'same-file chapter choice reopened the reader')
    assert(reader.weread.progress_sync.file_resume and reader.weread.progress_sync.file_resume.preserve_only,
        'unindexed whole-book position must not replace pending progress')
    print(with_standalone and 'PASS: downloaded chapter picker, offline single and catalog-free combined'
        or 'PASS: downloaded chapter picker, catalog-free combined after cache cleanup')
end
local function check_cb_notes(reader,current,seed)
    local Cache=require('weread.lib.my_cloud_marks_store')
    if seed then
        assert(Cache:new(current.library_db,current.client):write{schema=1,book_id=id,fetched_at=1000,
            updated={{bookmarkId='synthetic-highlight',type=1,chapterUid=2,markText='合成导入书划线',range='10-18'},
                {bookmarkId='synthetic-bookmark',type=0,chapterUid=2,range='25'}},chapters={{chapterUid=2,title='合成章节'}}})
        assert(Cache:new(current.library_db,current.client,'thoughts'):write{schema=1,book_id=id,fetched_at=1000,
            reviews={{reviewId='synthetic-thought',content='合成导入书想法',abstract='合成引用',isPrivate=1,type=1,chapterUid=2,range='10-18'}}})
    end
    local entries={}
    for _i,item in ipairs(current:getMainMenuItems()) do if item.text then entries[item.text]=item end end
    assert(entries[tr('Save cloud bookmark')], 'imported book bookmark entry is missing')
    for _i,case in ipairs({{'My cloud highlights','synthetic-highlight'},
        {'My cloud bookmarks','synthetic-bookmark'},{'My cloud thoughts','synthetic-thought'}}) do
        local item=assert(entries[tr(case[1])]);item.callback()
        local done_by=socket.gettime()+10
        while current._my_marks_loading_source do
            assert(socket.gettime()<done_by,'saved notes did not open');tick()
        end
        local owner=assert(current._my_marks_owner);assert(owner.value and not owner.writable and not owner.context)
        local selected
        for _j,row in ipairs(owner.menu.item_table) do if row.my_note_id==case[2] then selected=row end end
        assert(selected);selected.callback()
        local popup=assert(owner.menu._shelf_popup)
        local buttons=popup.button_table
        if case[2]=='synthetic-bookmark' then
            assert(buttons and buttons:getButtonById('delete_bookmark') and not buttons:getButtonById('open_bookmark'),
                'imported bookmark missing deletion or exposed navigation without a preview')
        else
            assert(buttons and buttons:getButtonById(case[2]=='synthetic-highlight' and 'open_highlight' or 'open_thought_quote'),
                'imported book did not expose source-verified navigation')
        end
        if buttons then
            if case[2]=='synthetic-highlight' then assert(buttons:getButtonById('delete_highlight'),
                'imported highlight deletion missing') end
            for _j,name in ipairs({'change_highlight_style','change_highlight_color'}) do
                assert(not buttons:getButtonById(name),'imported book exposed editing')
            end
        end
        current:cancelMyCloudMarks();clean(reader)
    end
end
FM:showFiles(home)
local host=assert(FM.instance.weread)
local restart=os.getenv('WEREAD_TEST_DOWNLOAD_INTERRUPTION')
local unweighted=os.getenv('WEREAD_TEST_COMBINED_UNWEIGHTED')
local function unweighted_case()
    local fixtures=assert(debug.getinfo(1,'S').source:match('^@(.*/)'))
    return dofile(fixtures..'unweighted_combined_case.lua')
end
if offline and unweighted then
    unweighted_case().reopen(host,id,evidence,read_from_shelf,pump,close_reader)
    os.exit(0)
end
if offline and restart=='offline-build-crash' then
    local file=assert(io.open(evidence..'/download-cleanup-crash.json','rb'))
    local expected=assert(json.decode(file:read('*a')));file:close()
    local store=require('weread.lib.native_direct_batch_plan'):new(host.library_db,host.settings:get_auth_scope(),'standard')
    local function current() return true end
    local fs=require('libs/libkoreader-lfs')
    assert(book(host).cached_full_book==expected.epub and fs.symlinkattributes(expected.workspace,'mode')=='directory')
    assert(store:read(id,current,expected.slot).completed and #assert(store:list(current))==0)
    require('weread.ui.download_library').show(host)
    pump(function() return host.shelf_view and host.shelf_view._discovery_tab=='downloads' end)
    assert(not fs.symlinkattributes(expected.workspace,'mode') and not store:read(id,current,expected.slot),
        'opening Downloads did not finish the interrupted cleanup')
    local available=false
    for _,row in ipairs(host.shelf_view:getVisibleBooks()) do
        if row.bookId==id then available=true end
    end
    assert(available,'the completed EPUB is missing from Downloads')
    host:openFile(expected.epub,nil,book(host))
    pump(function() return Reader.instance and Reader.instance.document.file==expected.epub end)
    shot('download-cleanup-offline')
    file=assert(io.open(evidence..'/download-cleanup-offline.json','wb'))
    assert(file:write(json.encode({completed_epub_opened=true,temporary_workspace_removed=true,unfinished_tasks=0})))
    assert(file:close())
    os.exit(0)
end
if offline and (restart=='previous-version' or restart=='previous-version-selection') then
    local fixtures=assert(debug.getinfo(1,'S').source:match('^@(.*/)'))
    dofile(fixtures..'checkpoint_previous_version_case.lua')(host,book,pump,tick,close_reader,evidence)
    os.exit(0)
end
if offline and (restart=='restart' or restart=='restart-selection' or restart=='selection-isolation'
    or restart=='discard-selection' or restart=='discard-archived-selection') then
    local fixtures=assert(debug.getinfo(1,'S').source:match('^@(.*/)'))
    dofile(fixtures..'checkpoint_restart_case.lua')(host,book,pump,tick,close_reader,evidence)
    os.exit(0)
end
if offline then
    local file=assert(io.open(evidence..'/cached-resume-checkpoint.json','rb'));local expected=json.decode(file:read('*a'));file:close()
    if os.getenv('WEREAD_TEST_ONLY_CHAPTER_COPY')=='1' then
        local path=assert(book(host).cached_chapters[expected.chapter_uid])
        assert(path~=expected.file and expected.file:sub(1,#home+1)==home..'/')
        local hidden=expected.file..'.unavailable'
        assert(os.rename(expected.file,hidden))
        local reader=read_from_shelf(path)
        local recovered=ready(reader)
        local point=expected.source
        assert(recovered.file_id~=point.file_id and recovered.chapter_uid==point.chapter_uid
            and recovered.chapter_offset==point.chapter_offset and recovered.raw_sha256==point.raw_sha256
            and recovered.basis==point.basis and recovered.upload_verified==false and not reader.weread.progress_sync.verified,
            'the standalone copy lost the exact original chapter or offset')
        local anchor=assert(reader.weread.progress_sync.source_anchor)
        assert(reader.document:isXPointerInCurrentPage(anchor.xpointer))
        close_reader()
        assert(os.rename(hidden,expected.file))
        file=assert(io.open(evidence..'/cached-resume-original-chapter.json','wb'))
        assert(file:write(json.encode({chapter_uid=recovered.chapter_uid,exact_offset=true,standalone=true})));assert(file:close())
        print('PASS: missing full EPUB resumes the original chapter and text offset in the standalone copy; zero HTTP')
        os.exit(0)
    end
    local without_page_data=os.getenv('WEREAD_TEST_DROP_PAGE_DATA')=='1'
    if without_page_data then
        local saved=assert(require('weread.ui.read_resume').from_book(book(host),host.library_db:accountKey()))
        assert(expected.page>1 and require('weread.ui.read_resume').same_position(saved,expected.source),
            'fixture has no saved source position away from the first page')
        local DocSettings=require('docsettings')
        local prefs=DocSettings:open(expected.file)
        assert(prefs:readSetting('last_xpointer'),'fixture has no saved KOReader page to remove')
        assert(expected.file:sub(1,#home+1)==home..'/','page fixture escaped its isolated profile')
        prefs:purge(nil,{doc_settings=true})
        local cleared=DocSettings:open(expected.file)
        assert(not cleared:readSetting('last_xpointer') and not cleared:readSetting('last_percent'),
            'the test could not remove the saved KOReader page')
    end
    local reader=read_from_shelf(expected.file)
    if without_page_data then
        assert(not reader.doc_settings:readSetting('last_xpointer') and not reader.doc_settings:readSetting('last_percent'),
            'the reader loaded a saved KOReader page')
        pump(function() return not reader.weread._read_resume_active end)
        assert(reader.document:isXPointerInCurrentPage(expected.xpointer) and reader:getCurrentPage()==expected.page,
            'removing the KOReader page lost the cached book’s last text position')
        assert(require('weread.ui.read_resume').same_position(ready(reader),expected.source),
            'recovered page lost the exact original text offset')
        close_reader()
        assert(require('docsettings'):open(expected.file):readSetting('last_xpointer'),'the recovered page was not saved')
        file=assert(io.open(evidence..'/cached-resume-no-page-data.json','wb'))
        assert(file:write(json.encode({exact_offset=true,page=expected.page,native_page_saved=true})));assert(file:close())
        print('PASS: cached EPUB restores the original text position without KOReader page data; zero HTTP')
        os.exit(0)
    end
    local crash_stage=os.getenv('WEREAD_OFFLINE_CHECKPOINT_STAGE')
    if crash_stage then
        dofile(debug.getinfo(1,'S').source:match('^@(.*/)')..'offline_reading_checkpoint_smoke.lua')(
            reader,reader.weread,crash_stage,evidence,function(connected) offline=not connected end)
        os.exit(0)
    end
    assert(reader.document:isXPointerInCurrentPage(expected.xpointer) and reader:getCurrentPage()==expected.page)
    local position=ready(reader);assert(position.chapter_uid==expected.chapter_uid and position.basis==Source.coordinate_basis(format))
    local current=reader.weread
    if os.getenv('WEREAD_TEST_DUPLICATE_CHAPTER_TITLES')=='1' then
        local candidate=book(current)
        assert(candidate.cached_full_book==reader.document.file)
        local preferences=current.settings:get('cache')
        local ensure, get_book=current.ensureChaptersLoaded,current.settings.get_book
        local old_prefetch=preferences.auto_prefetch_next_chapter
        preferences.auto_prefetch_next_chapter=true
        current.settings:set('cache',preferences)
        current.ensureChaptersLoaded=function() error('combined EPUB read a catalog for prefetch') end
        assert(not current:maybePrefetchNextChapter(id))
        current.settings.get_book=function(self,book_id,...)
            local result=get_book(self,book_id,...)
            if book_id==id then result.cached_chapters={['2']=expected.file,['4']=expected.file} end
            return result
        end
        assert(not current:maybePrefetchNextChapter(id),'shared combined copy queued a prefetch')
        current.ensureChaptersLoaded,current.settings.get_book=ensure,get_book
        preferences.auto_prefetch_next_chapter=old_prefetch
        current.settings:set('cache',preferences)
    end
    current:showChapterList(book(current))
    pump(function() return current._chapter_list_view end)
    local view=assert(current._chapter_list_view)
    local title=assert(view._chapter_rows[1]).text
    view=filter_chapters(current,view,title)
    assert(#view._chapter_rows>=1 and view.chapters[1].source.title==title)
    local empty=filter_chapters(current,view,'unmatched synthetic chapter')
    assert(#empty._chapter_rows==0 and empty.empty_text==tr('No matching chapters.'))
    shot('chapter-filter-empty')
    empty:onClose();pump(function() return current._chapter_list_view==nil end)
    if os.getenv('WEREAD_TEST_DUPLICATE_CHAPTER_TITLES')=='1' then check_full_chapter_status(reader.weread) end
    if os.getenv('WEREAD_TEST_READER_TYPOGRAPHY')=='1' then
        dofile(debug.getinfo(1,'S').source:match('^@(.*/)')..'reader_typography_smoke.lua')(
            reader,reader.weread,pump,shot,clean,true,evidence)
    end
    if os.getenv('WEREAD_TEST_READER_MARGINS')=='1' then
        dofile(debug.getinfo(1,'S').source:match('^@(.*/)')..'reader_margins_smoke.lua')(
            reader,reader.weread,pump,shot,clean,true,evidence)
    end
    if cb_edit then dofile('/source/spec/koreader/cb_highlight_edit_smoke.lua')(reader,reader.weread,pump,clean,true)
    elseif cb_resume then check_cb_notes(reader,reader.weread,false) end
    UI:forceRePaint();Device.screen:shot(evidence..'/cached-resume-offline.png')
    if os.getenv('WEREAD_TEST_DUPLICATE_CHAPTER_TITLES')=='1' then
        -- The cleanup scenario downloads only a new full copy before restarting.
        check_saved_chapter_picker(reader, os.getenv('WEREAD_TEST_CACHE_CLEANUP')~='1')
    end
    close_reader()
    print('PASS: fresh offline plugin selection -> full cached EPUB -> saved page and chapter; zero HTTP')
    os.exit(0)
end
local loaded=false;host:refreshBookshelf(nil,{on_loaded=function(ok) loaded=ok end})
pump(function() return not host.shelf_refreshing end);assert(loaded)
local reader,current=read_from_shelf()
if cb_edit then
    dofile('/source/spec/koreader/cb_highlight_edit_smoke.lua')(reader,current,pump,clean,false)
    local position=ready(reader)
    local file=assert(io.open(evidence..'/cached-resume-checkpoint.json','wb'))
    file:write(json.encode{file=reader.document.file,page=reader:getCurrentPage(),xpointer=reader.document:getXPointer(),chapter_uid=position.chapter_uid});file:close()
    close_reader();print('PASS: imported highlight editing and offline checkpoint');os.exit(0)
end
if cb_resume then check_cb_notes(reader,current,true) end
local first=book(current).cached_chapters['2'];assert(first==reader.document.file)
if os.getenv('WEREAD_TEST_DUPLICATE_CHAPTER_TITLES')=='1' then
    assert(Source.read_document(reader.document,id,2),'first duplicate-title chapter has wrong source')
    reader,current=dofile(debug.getinfo(1,'S').source:match('^@(.*/)')..'chapter_cache_identity_smoke.lua')(
        reader,current,book(current),id,pump,clean,function(value) offline=value end)
    assert(reader.document.file==first,'combined navigation test did not restore the original reader')
end
local typography=os.getenv('WEREAD_TEST_READER_TYPOGRAPHY')=='1'
local margins=os.getenv('WEREAD_TEST_READER_MARGINS')=='1'
if typography then
    dofile(debug.getinfo(1,'S').source:match('^@(.*/)')..'reader_typography_smoke.lua')(
        reader,current,pump,shot,clean,false,evidence)
end
if margins then
    dofile(debug.getinfo(1,'S').source:match('^@(.*/)')..'reader_margins_smoke.lua')(
        reader,current,pump,shot,clean,false,evidence)
end
if os.getenv('WEREAD_TEST_READER_PROGRESS')=='1' or typography or margins then
    local function inspect_previous(previous,previous_host)
        if typography then
            dofile(debug.getinfo(1,'S').source:match('^@(.*/)')..'reader_typography_smoke.lua')(
                previous,previous_host,pump,shot,clean,true,evidence)
        end
        if margins then
            dofile(debug.getinfo(1,'S').source:match('^@(.*/)')..'reader_margins_smoke.lua')(
                previous,previous_host,pump,shot,clean,true,evidence)
        end
    end
    local function set_offline(value) offline=value end
    reader,current=dofile(debug.getinfo(1,'S').source:match('^@(.*/)')..'reader_progress_chapter_smoke.lua')(
        reader,current,pump,clean,id,inspect_previous,os.getenv('WEREAD_TEST_READER_PROGRESS')=='1' and set_offline)
    assert(reader.document.file==first)
end
if os.getenv('WEREAD_TEST_PREFETCH_CONDITION') then
    local fixtures=assert(debug.getinfo(1,'S').source:match('^@(.*/)'))
    local _,updated=dofile(fixtures..'prefetch_condition_case.lua')(reader,current,book(current),id,evidence)
    current=updated
end
local manual_kind=os.getenv('WEREAD_TEST_MANUAL_AUTH_RECOVERY')
local manual_case
if manual_kind then
    local fixtures=assert(debug.getinfo(1,'S').source:match('^@(.*/)'))
    manual_case=dofile(fixtures..'manual_auth_recovery_case.lua')(current,manual_kind,pump,tick)
    if manual_kind=='selected' then
        manual_case.selected(book(current),first)
        current=Reader.instance.weread
    end
end
current:showChapterList(book(current))
pump(function() return current._chapter_list_view~=nil end)
local view=assert(current._chapter_list_view);assert(view._chapter_rows[4])
if manual_case and manual_kind~='selected' then manual_case.arm_single(view) end
if manual_case then
    view._chapter_rows[4].callback()
else
    local title=view._chapter_rows[4].text
    local duplicates=os.getenv('WEREAD_TEST_DUPLICATE_CHAPTER_TITLES')=='1'
    if duplicates then
        view:moveFocusTo(1,4,require('ui/widget/focusmanager').FORCED_FOCUS)
        view=filter_chapters(current,view,title)
        view=filter_chapters(current,view,'')
        assert(view:getFocusItem()==view._chapter_rows[3] and view._chapter_rows[3].frame.invert,
            'clearing the chapter filter lost the original focus')
    end
    view=filter_chapters(current,view,'　'..title..'　')
    local index=duplicates and 2 or 1
    assert(#view._chapter_rows==index and view._chapter_rows[index].text==(duplicates and '4. '..title or title))
    if duplicates then assert(view._chapter_rows[1].text=='2. '..title) end
    shot('chapter-filter-result')
    if duplicates then accept_read_prompt=false end
    view._chapter_rows[index]:onTapChapterRow()
    if duplicates then
        pump(function()
            local dialog=UI:getTopmostVisibleWidget()
            return dialog and dialog.ok_text==tr('Read now') and view._chapter_rows[index].status==tr('Cached')
        end)
        assert(current._chapter_list_view==view and view.subtitle and view._chapter_rows[1].text=='2. '..title,
            'downloading from a filtered list reset the catalog')
        accept_read_prompt=true
    end
end
if manual_case and manual_kind=='single-repeat' then manual_case.recover_single(view) end
pump(function()
    local active=Reader.instance
    return active and active.document and active.document.file~=first and active.weread.settings:get_book(id).cached_chapters['4']==active.document.file
end)
reader,current=Reader.instance,Reader.instance.weread
if manual_case and manual_kind~='selected' then manual_case.check_single() end
local second=reader.document.file
if os.getenv('WEREAD_TEST_DUPLICATE_CHAPTER_TITLES')=='1' then
    assert(first~=second and Source.read_document(reader.document,id,4),'duplicate-title chapters shared a file or source')
    local saved=book(current)
    local member='OEBPS/text/chapter.xhtml'
    local damaged=second..'.repair-test.epub'
    local fixtures=assert(debug.getinfo(1,'S').source:match('^@(.*/)'))
    dofile(fixtures..'epub_member_damage.lua')(second,damaged,member,false)
    local Archive=require('weread.lib.source_archive')
    assert(Archive.epub_container_readable(damaged) and Archive.epub_chapter_readable(damaged,member)==false)
    patch(current,{cached_chapters={['2']=first,['4']=damaged}})
    clean(reader);current:showChapterList(book(current))
    pump(function() return current._chapter_list_view and not current._catalog_download_status end)
    local catalog=assert(current._chapter_list_view)
    assert(catalog.chapters[2].status==tr('Cached') and catalog.chapters[4].status~=tr('Cached'),
        'a broken chapter body was shown as cached in the catalog')
    local ffi=require('ffi')
    local pid=tonumber(ffi.C.getpid())
    local check_body=Archive.epub_chapter_readable
    Archive.epub_chapter_readable=function(path,...)
        if path==damaged then
            assert(tonumber(ffi.C.getpid())~=pid,'the selection checked a chapter on the interface')
            socket.sleep(.4)
        end
        return check_body(path,...)
    end
    catalog.on_select_download()
    local selection=assert(current._chapter_download_selection)
    local heartbeat=false
    UI:scheduleIn(.1,function() heartbeat=true end)
    pump(function() return heartbeat end)
    assert(current._catalog_download_status and UI:getTopmostVisibleWidget()==selection,
        'opening download selection did not leave the interface available during the EPUB check')
    pump(function() return not current._catalog_download_status end)
    Archive.epub_chapter_readable=check_body
    local rows={}
    for _,row in ipairs(selection.item_table) do if row.chapter_index then rows[row.chapter_index]=row end end
    assert(rows[2].mandatory==tr('Cached') and rows[4].mandatory~=tr('Cached'),
        'a broken chapter body was shown as cached while selecting chapters')
    selection:onGotoPage(selection:getPageNumber(rows[4].idx))
    selection:onMenuSelect(rows[4])
    accept_read_prompt=false
    selection:onMenuSelect(selection.item_table[selection:getFirstVisibleItemIndex()])
    pump(function()
        local completion=UI:getTopmostVisibleWidget()
        return not current._chapter_download_selection and not current._catalog_download_status
            and completion and completion.ok_text==tr('Read now') and catalog.chapters[4].status==tr('Cached')
    end)
    accept_read_prompt=true
    local repaired=assert(book(current).cached_chapters['4'])
    assert(repaired~=second and Archive.epub_chapter_readable(repaired,member))
    UI:close(UI:getTopmostVisibleWidget())
    offline=true
    catalog._chapter_rows[4].callback()
    pump(function() return Reader.instance and Reader.instance.document.file==repaired end)
    reader,current=Reader.instance,Reader.instance.weread
    assert(Source.read_document(reader.document,id,4),'repaired chapter could not be opened offline')
    patch(current,{cached_chapters=saved.cached_chapters,cached_file=saved.cached_file or false})
    current:openFile(second,nil,book(current))
    pump(function() return Reader.instance and Reader.instance.document.file==second end)
    reader,current=Reader.instance,Reader.instance.weread
    offline=false
    print('PASS: both chapter lists rejected a damaged EPUB body; selected repair restored its offline chapter')
end
local chapter_recovery=os.getenv('WEREAD_TEST_READER_CHAPTER_RECOVERY')
if chapter_recovery then
    local fixtures=assert(debug.getinfo(1,'S').source:match('^@(.*/)'))
    local check=dofile(fixtures..'reader_chapter_recovery_smoke.lua')
    local previous=reader.document.file
    check(reader,current,id,first,format,chapter_recovery,pump,clean,function(value) offline=value end,
        function(value) accept_download_prompt=value end)
    reader=assert(Reader.instance);current=assert(reader.weread)
    current:openFile(previous)
    pump(function() return Reader.instance and Reader.instance.document.file==previous end)
    reader=assert(Reader.instance);current=assert(reader.weread)
end
local second_checkpoint={page=reader:getCurrentPage(),xpointer=reader.document:getXPointer()}
if os.getenv('WEREAD_TEST_READER_PROGRESS')=='1' then
    local Chapters=require('weread.lib.reader_progress_chapter')
    local Archive=require('weread.lib.source_archive')
    local lfs,ffi=require('libs/libkoreader-lfs'),require('ffi')
    -- Other fixtures can download chapter three. This test needs a cache miss.
    local adjacent=require('weread.lib.read_access').cached_chapter(book(current).cached_chapters,'3')
    local parked=adjacent and lfs.attributes(adjacent,'mode')=='file' and adjacent..'.order-test'
    if parked then assert(os.rename(adjacent,parked)) end
    local pid=tonumber(ffi.C.getpid())
    local function touch(path) assert(assert(io.open(path,'wb')):close()) end
    local function hold(label)
        local reached,release=home..'/'..label..'-reached',home..'/'..label..'-release'
        return function()
            assert(tonumber(ffi.C.getpid())~=pid,'chapter check blocked the UI')
            touch(reached)
            local deadline=socket.gettime()+10
            while not lfs.attributes(release) do assert(socket.gettime()<deadline);socket.sleep(.01) end
        end,function()
            pump(function() return lfs.attributes(reached)~=nil end)
            offline=true
            current:onNetworkDisconnected()
            touch(release)
        end
    end
    current.isNetworkLinkAvailable=function() return not offline end
    local transport=Client.request
    Client.request=function()
        touch(home..'/chapter-switch-request')
        error('unexpected chapter switch request',0)
    end
    assert(current:onShowWeReadQuickMenu())
    pump(function() return not current._cached_chapter_open end)
    local menu=assert(UI:getTopmostVisibleWidget())
    local wait,disconnect=hold('chapter-order')
    local prepare=Chapters.prepare_adjacent
    Chapters.prepare_adjacent=function(...) wait();return prepare(...) end
    UI:forceRePaint()
    assert(menu:getButtonById('previous_chapter')):onTapSelectButton()
    disconnect()
    pump(function() return current._saved_chapter_menu~=nil end)
    Chapters.prepare_adjacent=prepare
    menu=current._saved_chapter_menu
    assert(menu.subtitle==tr('Chapter unavailable offline') and Reader.instance==reader
        and reader.document.file==second and reader:getCurrentPage()==second_checkpoint.page
        and reader.document:isXPointerInCurrentPage(second_checkpoint.xpointer),'disconnect lost the current chapter')
    local next_saved
    for _,entry in ipairs(menu.item_table) do if entry.chapter_id=='2' then next_saved=entry;break end end
    assert(next_saved,'the other saved chapter is unavailable after disconnection')
    wait,disconnect=hold('chapter-epub')
    local readable=Archive.epub_container_readable
    Archive.epub_container_readable=function(path) if path==first then wait() end;return readable(path) end
    offline=false
    menu:onMenuSelect(next_saved)
    disconnect()
    pump(function() return Reader.instance and Reader.instance.document.file==first end)
    Archive.epub_container_readable=readable
    assert(not lfs.attributes(home..'/chapter-switch-request'),'local switch tried to use the network')
    if parked then assert(os.rename(parked,adjacent)) end
    Client.request=transport
    offline=false
    print('PASS: disconnection during chapter order and EPUB checks preserved the offline action')
else
    current:showChapterList(book(current))
    pump(function() return current._chapter_list_view end)
    view=assert(current._chapter_list_view);view._chapter_rows[2].callback()
end
pump(function() return Reader.instance and Reader.instance.document.file==first end)
reader,current=Reader.instance,Reader.instance.weread
pump(function() return current.progress_sync.current_book_id==id end)
reader.rolling:onGotoPage(math.min(3,reader.document:getPageCount()));tick();ready(reader)
local expected={page=reader:getCurrentPage(),xpointer=reader.document:getXPointer()}
close_reader();host=assert(FM.instance.weread)
local saved=book(host);assert(tostring(saved.pending_upload_position.chapter_uid)=='2')
local local_pending=json.decode(json.encode(saved.pending_upload_position))
local last_local=json.decode(json.encode(saved.last_local_position))
local catalog=assert(host.library_db:getChapters(id))
local report={result='PASS',synthetic_only=true,content_format=format,chapter_files=2,full_chapters=6,
    pending_priority=false,last_local_priority=false,foreign_owner_ignored=false,native_position_restored=false,
    missing_catalog_uid=false,ambiguous_index_uses_last_local=false,
    explicit_cached_copy=false,missing_resume_chapter_downloaded=false,
    offline_missing_target_fallback=false,home_missing_target_downloaded=false,fallback_warning_cancel_preserved=false,
    full_download=false,full_source_records=false,full_native_navigation=false}
if cb_resume then report.cb_reading=true end
for _i,mode in ipairs({'pending','last_local','foreign_owner','no_catalog','duplicate_index'}) do
    host=assert(FM.instance.weread)
    local values={chapter_uid=4,chapter_idx=4,progress=70,pending_upload_position=local_pending,
        last_local_position=last_local,recent_read_account=saved.pending_upload_account,
        pending_upload_account=mode=='foreign_owner' and 'other-synthetic-owner' or saved.pending_upload_account}
    if mode=='last_local' then values.pending_upload_position=false end
    if mode=='foreign_owner' then
        values.pending_upload_position={book_id=id,chapter_uid=4,chapter_idx=4,percent=70}
    end
    if mode=='no_catalog' then
        values.chapters={};values.chapter_uid=2;values.chapter_idx=2
        values.pending_upload_position={book_id=id,chapter_uid=4,percent=70}
    end
    if mode=='duplicate_index' then
        values.chapters=false
        values.pending_upload_position={book_id=id,chapter_idx=0,percent=70}
    end
    patch(host,values)
    if mode=='no_catalog' then
        assert(host.library_db:putChapters(id,{}))
        local path=require('weread.lib.content').catalog_cache_path(host.settings,book(host))
        assert(path:sub(1,#home)==home);os.remove(path)
    end
    if mode=='last_local' then assert(not book(host).pending_upload_position) end
    reader,current=read_from_shelf(mode=='no_catalog' and second or first,function(selected_host)
        local snapshot=book(selected_host)
        if mode=='no_catalog' then assert(snapshot.chapters==nil and not selected_host.library_db:getChapters(id)) end
        if mode=='foreign_owner' then
            assert(snapshot.pending_upload_position and snapshot.pending_upload_position.chapter_uid==4
                and snapshot.pending_upload_account=='other-synthetic-owner')
        end
        if mode=='duplicate_index' then
            local duplicate=json.decode(json.encode(catalog))
            duplicate[2].chapterIdx=0;duplicate[4].chapterIdx=0
            assert(selected_host.library_db:putChapters(id,duplicate))
        end
    end)
    local checkpoint=mode=='no_catalog' and second_checkpoint or expected
    assert(reader:getCurrentPage()==checkpoint.page and reader.document:isXPointerInCurrentPage(checkpoint.xpointer))
    assert(book(current).cached_chapters['4']==second)
    report[mode=='pending' and 'pending_priority' or mode=='last_local' and 'last_local_priority'
        or mode=='no_catalog' and 'missing_catalog_uid' or mode=='duplicate_index' and 'ambiguous_index_uses_last_local'
        or 'foreign_owner_ignored']=true
    report.native_position_restored=true
    UI:forceRePaint()
    if mode=='pending' then Device.screen:shot(evidence..'/cached-resume-pending.png') end
    close_reader()
end
host=assert(FM.instance.weread);assert(host.library_db:putChapters(id,catalog))
if os.getenv('WEREAD_TEST_NUMERIC_CACHE_KEYS')=='1' then
    patch(host,{chapters=catalog,chapter_uid=2,chapter_idx=2,
        pending_upload_position={book_id=id,chapter_uid=4,chapter_idx=4,percent=70},
        pending_upload_account=saved.pending_upload_account,last_local_position=last_local,
        recent_read_account=saved.pending_upload_account,cached_chapters={['2']=first,['4']=second}})
    offline=true
    for _,mappings in ipairs({{[2]=first,[4]=second},{['4']=first,[4]=second}}) do
        host,view=detail()
        -- Persisted JSON normalizes keys to strings. Inject a legacy book
        -- record, including a case where one mapping contains chapter 2.
        local original_get_book=host.settings.get_book
        host.settings.get_book=function(store,requested)
            local value=original_get_book(store,requested)
            if value and tostring(requested)==id then value.cached_chapters=mappings end
            return value
        end
        assert(book(host).cached_chapters[4]==second,'fixture did not retain numeric cache keys')
        press(view,'Read cached copy')
        -- Keep the legacy snapshot in place for the worker's final recheck.
        pump(function() return Reader.instance and not host._cached_chapter_open end)
        host.settings.get_book=original_get_book
        assert(Reader.instance.document.file==second and Source.read_document(Reader.instance.document,id,4),
            'offline resume opened a different chapter from a legacy mapping')
        assert(book(Reader.instance.weread).pending_upload_position.chapter_uid==4,
            'opening the exact cached chapter changed the pending position')
        close_reader()
    end
    print('\nWEREAD_NUMERIC_CACHE_RESUME='..json.encode({result='PASS',exact_chapter=true,pending_preserved=true}))
    offline=false;host=assert(FM.instance.weread)
    patch(host,{cached_chapters={['2']=first,['4']=second}})
end
if not cb_resume then
    host,view=detail()
    patch(host,{chapter_uid=4,chapter_idx=4,pending_upload_position={book_id=id,chapter_uid=4,chapter_idx=4,percent=70},
        pending_upload_account=saved.pending_upload_account,cached_chapters={['2']=first,['4']=second}})
    offline=true
    local Archive=require('weread.lib.source_archive')
    local lfs,ffi=require('libs/libkoreader-lfs'),require('ffi')
    local pid=tonumber(ffi.C.getpid())
    local original=Archive.epub_container_readable
    local function touch(path) assert(assert(io.open(path,'wb')):close()) end
    local function hold_check(label)
        local reached,release=home..'/resume-'..label..'-reached',home..'/resume-'..label..'-release'
        Archive.epub_container_readable=function(path)
            if path~=second then return original(path) end
            assert(tonumber(ffi.C.getpid())~=pid,'offline EPUB verification ran on the interface')
            local readable=original(path)
            touch(reached)
            local deadline=socket.gettime()+10
            while not lfs.attributes(release) do
                assert(socket.gettime()<deadline,'offline EPUB worker was not released');socket.sleep(.01)
            end
            return readable
        end
        press(view,'▤ Read')
        assert(host._cached_chapter_open and not Reader.instance,'offline Read did not dispatch a worker')
        pump(function() return lfs.attributes(reached)~=nil end)
        return release
    end
    hold_check('cancel')
    local heartbeat=false
    UI:scheduleIn(.05,function() heartbeat=true end)
    pump(function() return heartbeat and host.busy_message~=nil end)
    assert(host._cached_chapter_open and not Reader.instance and book(host).pending_upload_position.chapter_uid==4)
    host.busy_message:onTapClose()
    assert(not host._cached_chapter_open and UI:getTopmostVisibleWidget()==view)
    hold_check('close')
    UI:close(view)
    assert(not host._cached_chapter_open and not host._book_detail_view and not Reader.instance)
    host,view=detail()
    local release=hold_check('replace')
    local original_path=replace_with_identical_file(second)
    touch(release)
    pump(function() return not host._cached_chapter_open end)
    local notice=UI:getTopmostVisibleWidget()
    assert(not Reader.instance and notice and notice~=view
        and notice.text==tr('Reading position or cache changed. Please try again.'),
        'a replaced EPUB was dispatched after verification')
    assert(book(host).pending_upload_position.chapter_uid==4)
    UI:close(notice)
    assert(os.rename(original_path,second))
    local transport=Client.request
    Client.request=function()
        touch(home..'/cached-book-switch-request')
        error('unexpected request while opening the saved copy',0)
    end
    offline=false
    host.isNetworkLinkAvailable=function() return not offline end
    local complete=hold_check('online-disconnect')
    local online_heartbeat=false
    UI:scheduleIn(.05,function() online_heartbeat=true end)
    pump(function() return online_heartbeat end)
    offline=true
    host:onNetworkDisconnected()
    touch(complete)
    Archive.epub_container_readable=original
    pump(function() return Reader.instance and Reader.instance.document.file==second end)
    assert(Reader.instance:getCurrentPage()==second_checkpoint.page
        and Reader.instance.document:isXPointerInCurrentPage(second_checkpoint.xpointer))
    assert(not lfs.attributes(home..'/cached-book-switch-request'),'opening the saved book used the network')
    Client.request=transport
    close_reader();offline=false
    report.offline_cached_check_responsive=true
    report.offline_cached_check_cancelled=true
    report.offline_cached_check_replaced_refused=true
    report.cached_book_open_after_disconnect=true
    print('PASS: offline EPUB checks kept the UI responsive, cancelled safely and refused a changed file')
end
local function omit_target()
    patch(assert(FM.instance.weread),{chapters=false,chapter_uid=4,chapter_idx=4,
        pending_upload_position={book_id=id,chapter_uid=4,chapter_idx=4,percent=70},
        pending_upload_account=saved.pending_upload_account,last_local_position=last_local,
        recent_read_account=saved.pending_upload_account,cached_chapters={['2']=first}})
end
omit_target()
host,view=detail();press(view,'Read cached copy');fallback_warning(true)
pump(function() return Reader.instance and Reader.instance.document and Reader.instance.document.file==first end)
report.explicit_cached_copy=true;close_reader()
do
    local HTTP,LTN=require('socket.http'),require('ltn12')
    local function mock(path,data)
        local endpoint=assert(host.settings.mock_endpoint)
        local chunks,raw={},data and json.encode(data)
        local _,code=HTTP.request{url=endpoint..path,proxy=endpoint,method=raw and 'POST' or 'GET',
            source=raw and LTN.source.string(raw),sink=LTN.sink.table(chunks),
            headers=raw and {['Content-Type']='application/json',['Content-Length']=tostring(#raw)} or {}}
        assert(code==200);return json.decode(table.concat(chunks))
    end
    local catalog_path,body_path,renewal_path='/web/book/chapterInfos','/web/book/chapter/','/web/login/renewal'
    local function count(rows,prefix)
        local total=0
        for _,row in ipairs(rows) do
            if row.path:sub(1,#prefix)==prefix then total=total+row.count end
        end
        return total
    end
    local function active_request(path)
        for target in pairs(mock('/__state').active_requests) do
            if target:find(path,1,true) then return true end
        end
        return false
    end
    for _,path in ipairs({catalog_path,body_path}) do
        omit_target()
        host,view=detail()
        assert(not offline)
        local shelf,selected
        if path==catalog_path then
            UI:close(view)
            shelf=assert(host.shelf_view)
            for _,row in ipairs(shelf:getVisibleBooks()) do
                if tostring(row.bookId or row.book_id)==id then selected=row;break end
            end
            assert(selected and not host._book_detail_view)
        end
        local before=mock('/__state').totals
        mock('/__control',{match=path,times=-1,status=503})
        local dns_checks=0
        local online_check=Common.isNetworkOnline
        Common.isNetworkOnline=function(...) dns_checks=dns_checks+1;return online_check(...) end
        if shelf then
            local shelf_options=host.settings:get('shelf')
            local tap_to_read=shelf_options.tap_to_read
            shelf_options.tap_to_read=true;host.settings:set('shelf',shelf_options)
            shelf.on_select(selected,'books')
            shelf_options.tap_to_read=tap_to_read;host.settings:set('shelf',shelf_options)
        else
            press(view,'▤ Read')
        end
        pump(function() return not host._cached_chapter_open end)
        assert(host.book_reading_context)
        pump(function() return not host.book_reading_context end)
        Common.isNetworkOnline=online_check
        assert(not Reader.instance and not host.downloader._active_job and host._missing_resume_confirmation,
            'connected but unavailable service did not offer the downloaded chapter')
        assert(dns_checks==0,'retrying the reading chapter performed a UI network probe')
        local after=mock('/__state').totals
        assert(count(after,path)==count(before,path)+1,'unavailable service was retried')
        assert(count(after,renewal_path)==count(before,renewal_path),'unavailable service triggered authorization renewal')
        mock('/__control',{match='',times=0})
        fallback_warning(path==body_path)
        if path==body_path then
            pump(function() return Reader.instance and Reader.instance.document.file==first end)
            close_reader()
        else
            local kept=book(host)
            assert(not Reader.instance and kept.pending_upload_position.chapter_uid==4
                and kept.last_local_position.chapter_uid==last_local.chapter_uid)
        end
    end
    for _,failure in ipairs({'empty','malformed','storage','foreign','forbidden','service_error'}) do
        omit_target()
        host,view=detail()
        local before=mock('/__state').totals
        local send_request,put,show=host.client.request,host.library_db.putChapters,host.showInfo
        local notice
        host.showInfo=function(_,message) notice=message end
        if failure=='storage' then
            host.library_db.putChapters=function() return false end
        elseif failure=='forbidden' then
            mock('/__control',{match=catalog_path,times=1,status=403})
        else
            local payloads={
                empty=json.encode({data={{bookId=id,updated={}}}}),
                malformed='{',
                foreign=json.encode({data={{bookId='900099',updated={}}}}),
                service_error=json.encode({errCode=-2012}),
            }
            host.client.request=function(self,options)
                local data,code,headers,status=send_request(self,options)
                if code==200 and options.url=='https://weread.qq.com'..catalog_path then data=payloads[failure] end
                return data,code,headers,status
            end
        end
        press(view,'▤ Read')
        pump(function() return not host._cached_chapter_open and not host.book_reading_context end)
        host.client.request,host.library_db.putChapters,host.showInfo=send_request,put,show
        assert(not Reader.instance and not host.downloader._active_job,'failed catalog started a chapter download')
        if failure=='foreign' or failure=='forbidden' or failure=='service_error' then
            assert(not host._missing_resume_confirmation and notice
                and notice==tr('Could not prepare this book for reading. Check your connection and login, then try again.'),
                'an explicit identity or authorization error did not keep the original notice: '..failure)
        else
            assert(host._missing_resume_confirmation and not notice,'failed catalog did not offer the saved copy: '..failure)
            fallback_warning(failure=='empty')
            if failure=='empty' then
                pump(function() return Reader.instance and Reader.instance.document.file==first end)
                close_reader()
            end
        end
        if failure~='empty' then
            local kept=book(host)
            assert(not Reader.instance and kept.pending_upload_position.chapter_uid==4
                and kept.pending_upload_position.percent==70 and kept.last_local_position.chapter_uid==last_local.chapter_uid,
                'failed catalog changed the local reading position: '..failure)
        end
        local after=mock('/__state').totals
        assert(count(after,catalog_path)==count(before,catalog_path)+1
            and count(after,body_path)==count(before,body_path)
            and count(after,renewal_path)==count(before,renewal_path),
            'failed catalog retried the request, downloaded a chapter, or renewed the session: '..failure)
        if failure=='forbidden' then mock('/__control',{match='',times=0}) end
    end
    report.unusable_catalog_kept_cached_reading=true
    print('PASS: unusable catalog offered the verified cache and kept explicit service or book errors visible')
    omit_target()
    host,view=detail()
    local launch_download=host.downloader.run_online_task
    host.downloader.run_online_task=function(...)
        offline=true
        return launch_download(...)
    end
    local prior_body=count(mock('/__state').totals,body_path)
    press(view,'▤ Read')
    pump(function() return not host._cached_chapter_open and not host.book_reading_context end)
    host.downloader.run_online_task=launch_download
    assert(offline and not Reader.instance and not host.downloader._active_job and host._missing_resume_confirmation,
        'disconnecting before chapter download did not offer the downloaded chapter')
    fallback_warning(false)
    assert(book(host).pending_upload_position.chapter_uid==4)
    assert(count(mock('/__state').totals,body_path)==prior_body,'disconnect attempted a chapter request')
    offline=false
    report.unavailable_online_resume_fallback=true
    if os.getenv('WEREAD_TEST_RESUME_NETWORK_DISCONNECT')=='1' then
        for _,entry in ipairs({'home','shelf'}) do
            omit_target()
            host,view=detail()
            if entry=='home' then
                host:closeWeReadUI()
                host:showHome()
            else UI:close(view) end
            local owner=assert(host.shelf_view)
            local selected
            for _,row in ipairs(owner.books) do
                if tostring(row.bookId or row.book_id)==id then selected=row;break end
            end
            assert(selected and selected._cached and not host._book_detail_view)
            local before=mock('/__state').totals
            local auth=require('weread.lib.web_authorization')
            local previous=assert(auth.capture(host.settings))
            local path=entry=='home' and catalog_path or renewal_path
            local worker,launch
            if entry=='home' then
                mock('/__control',{match=path,times=1,status=503,delay=8})
            else
                mock('/__control',{match=catalog_path,times=1,status=401,web_renewal_mode='reject'})
                local renewal=require('weread.ui.web_renewal').service(host)
                worker=renewal.worker or require('weread.lib.memory_worker'):new{scheduler=UI,codec=host.client}
                renewal.worker=worker
                launch=worker.start
                worker.start=function(self,...)
                    mock('/__control',{match=path,times=1,status=503,delay=8})
                    return launch(self,...)
                end
                local shelf_options=host.settings:get('shelf')
                local tap_to_read=shelf_options.tap_to_read
                shelf_options.tap_to_read=true
                host.settings:set('shelf',shelf_options)
                owner.on_select(selected,'books')
                shelf_options.tap_to_read=tap_to_read
                host.settings:set('shelf',shelf_options)
            end
            if entry=='home' then owner.on_select(selected,'books') end
            pump(function() return host.book_reading_context and active_request(path) end)
            offline=true
            host:onNetworkDisconnected()
            assert(not host.book_reading_context and not host.book_reading_worker.job and not host._web_renewal_request
                and not Reader.instance and host._missing_resume_confirmation and active_request(path),
                'disconnect did not immediately reclaim the reading worker and offer a downloaded chapter')
            if worker then
                worker.start=launch
                assert(not worker.job and auth.capture(host.settings).revision==previous.revision
                    and require('weread.lib.web_renewal_store'):new(host.settings,host.client):read().phase=='pending',
                    'disconnect lost the pending renewal or changed the active login')
            end
            mock('/__control',{match='',times=0,delay=0,web_renewal_mode='plain'})
            fallback_warning(entry=='home')
            if entry=='home' then
                pump(function() return Reader.instance and Reader.instance.document.file==first end)
                close_reader()
            else
                local kept=book(host)
                assert(not Reader.instance and kept.pending_upload_position.chapter_uid==4
                    and kept.pending_upload_position.percent==70,'cancelling changed the offline reading position')
            end
            pump(function() return not active_request(path) end)
            local after=mock('/__state').totals
            assert(count(after,catalog_path)==count(before,catalog_path)+1
                and count(after,renewal_path)==count(before,renewal_path)+(entry=='shelf' and 1 or 0)
                and count(after,body_path)==count(before,body_path),
                'disconnect retried a request or downloaded a different chapter')
            offline=false
            report['disconnected_'..entry..'_resume']=true
            print('PASS: disconnected '..entry..' resume immediately offered a downloaded chapter')
        end
    end
    if os.getenv('WEREAD_TEST_RESUME_SERVICE_RECOVERY')=='1' then
        local function active_catalog() return active_request(catalog_path) end
        omit_target()
        host,view=detail()
        local before=mock('/__state').totals
        mock('/__control',{match=catalog_path,times=1,status=503,delay=5})
        press(view,'▤ Read')
        pump(function() return not host._cached_chapter_open and host.book_reading_context end)
        local worker=assert(host.book_reading_worker)
        local deadline=worker.timeout
        pump(active_catalog)
        worker.timeout=1
        local responsive=false
        UI:nextTick(function() responsive=true end)
        pump(function() return not host.book_reading_context end)
        worker.timeout=deadline
        assert(responsive and active_catalog() and not worker.job and not Reader.instance
            and not host.downloader._active_job and host._missing_resume_confirmation,
            'catalog deadline did not release the reader and offer the saved chapter')
        mock('/__control',{match='',times=0,delay=0})
        fallback_warning(true)
        pump(function() return Reader.instance and Reader.instance.document.file==first end)
        close_reader()
        pump(function() return not active_catalog() end)
        local after=mock('/__state').totals
        assert(count(after,catalog_path)==count(before,catalog_path)+1
            and count(after,renewal_path)==count(before,renewal_path),
            'the stalled catalog was retried or triggered authorization renewal')
        report.stalled_catalog_opened_cache=true

        omit_target()
        host,view=detail()
        local auth=require('weread.lib.web_authorization')
        local previous=assert(auth.capture(host.settings))
        before=mock('/__state').totals
        mock('/__control',{match=catalog_path,times=-1,status=401,web_renewal_mode='reject'})
        local dns_checks=0
        local online_check=Common.isNetworkOnline
        Common.isNetworkOnline=function(...) dns_checks=dns_checks+1;return online_check(...) end
        press(view,'▤ Read')
        pump(function() return not host._cached_chapter_open and not host.book_reading_context end)
        Common.isNetworkOnline=online_check
        assert(not Reader.instance and not host.downloader._active_job and not host._web_renewal_request
            and host._missing_resume_confirmation and dns_checks==0,
            'failed renewal did not release the reader and offer the saved chapter')
        after=mock('/__state').totals
        assert(count(after,catalog_path)==count(before,catalog_path)+1
            and count(after,renewal_path)==count(before,renewal_path)+1,
            'failed renewal retried the catalog or login')
        assert(auth.capture(host.settings).revision==previous.revision
            and require('weread.lib.web_renewal_store'):new(host.settings,host.client):read().phase=='pending',
            'failed renewal changed the active login or lost its pending receipt')
        fallback_warning(false)
        assert(not Reader.instance and book(host).pending_upload_position.chapter_uid==4,
            'cancelling the local fallback modified pending progress')
        mock('/__control',{match='',times=0,web_renewal_mode='plain'})
        report.failed_renewal_kept_local_choice=true
        print('PASS: delayed catalog and failed renewal offer the cached chapter without retrying the request')
    end
end
omit_target()
host,view=detail();offline=true;press(view,'▤ Read');fallback_warning(false)
local after_cancel=book(host)
assert(not Reader.instance and after_cancel.pending_upload_position.book_id==id
    and after_cancel.pending_upload_position.chapter_uid==4 and after_cancel.pending_upload_position.chapter_idx==4
    and after_cancel.pending_upload_position.percent==70 and after_cancel.pending_upload_account==saved.pending_upload_account
    and after_cancel.last_local_position.chapter_uid==last_local.chapter_uid)
report.fallback_warning_cancel_preserved=true
press(view,'▤ Read');fallback_warning(true)
pump(function() return Reader.instance and Reader.instance.document and Reader.instance.document.file==first end)
report.offline_missing_target_fallback=true;close_reader();offline=false
if os.getenv('WEREAD_TEST_DUPLICATE_CHAPTER_TITLES')=='1' then
    omit_target()
    host=assert(FM.instance.weread)
    local damaged=home..'/synthetic-damaged-resume.epub'
    local fixtures=assert(debug.getinfo(1,'S').source:match('^@(.*/)'))
    dofile(fixtures..'epub_member_damage.lua')(second,damaged,'OEBPS/text/chapter.xhtml',false)
    local input=assert(io.open(damaged,'rb'))
    local damaged_bytes=assert(input:read('*a'));assert(input:close())
    patch(host,{cached_chapters={['2']=first,['4']=damaged}})
    host,view=detail();offline=true
    local pending=book(host).pending_upload_position
    press(view,'▤ Read');fallback_warning(false)
    local kept=book(host).pending_upload_position
    assert(not Reader.instance and kept.chapter_uid==pending.chapter_uid
        and kept.chapter_idx==pending.chapter_idx and kept.percent==pending.percent,
        'cancelling a damaged resume changed the pending position')
    press(view,'▤ Read');fallback_warning(true)
    pump(function() return Reader.instance and Reader.instance.document.file==first end)
    input=assert(io.open(damaged,'rb'));assert(input:read('*a')==damaged_bytes);assert(input:close())
    report.damaged_resume_fallback=true
    close_reader();offline=false
    print('PASS: corrupt rendered chapter prompted before opening a different chapter in ReaderUI')
end
omit_target()
host=assert(FM.instance.weread)
require('weread.ui.download_library').show(host)
pump(function() return host.shelf_view and host.shelf_view._discovery_tab=='downloads' end)
local downloads=host.shelf_view
local cached
for _,row in ipairs(downloads.books) do if row.bookId==id then cached=row end end
assert(cached,'partial download missing from the downloads list')
local function choose_local_copy()
    downloads.on_hold(cached)
    local button=assert(downloads._shelf_popup).buttons[1][1]
    assert(button.text==tr('Read downloaded copy'))
    button.callback()
    pump(function() return host._missing_resume_confirmation or Reader.instance end)
    assert(not Reader.instance,'shortcut skipped the missing-chapter confirmation')
end
choose_local_copy();fallback_warning(false)
assert(not Reader.instance and book(host).pending_upload_position.chapter_uid==4,'cancelled shortcut changed the pending chapter')
choose_local_copy();fallback_warning(true)
pump(function() return Reader.instance and Reader.instance.document.file==first end)
report.downloads_missing_target_fallback=true;close_reader()
omit_target()
current=select(2,read_from_shelf(second))
assert(book(current).cached_chapters['4']==second,'missing target chapter was not added to the cache')
report.missing_resume_chapter_downloaded=true;close_reader()
omit_target()
host=assert(FM.instance.weread);host:closeWeReadUI();host:showHome()
local home_view=assert(host.shelf_view);local recent
for _i,row in ipairs(home_view.books) do if tostring(row.bookId or row.book_id)==id then recent=row end end
assert(recent and recent._cached,'missing cached book on home')
home_view.on_select(recent,'books')
pump(function() return Reader.instance and Reader.instance.document and Reader.instance.document.file==second end)
assert(book(Reader.instance.weread).cached_chapters['4']==second,'home did not download the missing chapter')
report.home_missing_target_downloaded=true;close_reader()
local handoff_position
if os.getenv('WEREAD_TEST_RESUME_HANDOFF')=='1' then
    current=select(2,read_from_shelf())
    current:showChapterList(book(current))
    pump(function() return current._chapter_list_view end)
    view=assert(current._chapter_list_view);view._chapter_rows[2].callback()
    pump(function() return Reader.instance and Reader.instance.document.file==first end)
    reader,current=Reader.instance,Reader.instance.weread
    pump(function() return current.progress_sync.current_book_id==id end)
    local chapter_index=assert(Dom.open(reader.document,id,2))
    local quote=format=='web_txt' and '这是第2章的第8段。窗外的风穿过树梢' or '这是第2章的第8段。我们沿着小路慢慢前行'
    local point=assert(chapter_index.map:locate(quote))
    local original=assert(Source.read_document(reader.document,id,2))
    local target={book_id=id,chapter_uid='2',chapter_offset=point.co,basis=Source.coordinate_basis(format),upload_verified=false}
    for _i,key in ipairs({'file_id','book_version','raw_sha256','render_path'}) do target[key]=original[key] end
    local applied;assert(current:openSourcePosition(target,function(result) applied=result or false end))
    pump(function() return applied~=nil end);assert(applied)
    close_reader()
    handoff_position=assert(book(assert(FM.instance.weread)).last_local_position.source_position)
    assert(handoff_position.chapter_uid=='2' and handoff_position.chapter_offset==point.co)
end
if os.getenv('WEREAD_TEST_CATALOG_AUTH_RECOVERY') and os.getenv('WEREAD_TEST_CATALOG_AUTH_RECOVERY')~='refresh' then
    host=assert(FM.instance.weread)
    patch(host,{chapters=false})
    local saved_book=book(host)
    assert(host.library_db:putBook(saved_book) and host.library_db:putChapters(id,{}))
    os.remove(assert(require('weread.lib.content').catalog_cache_path(host.settings,saved_book)))
end
host,view=detail()
local rate_check
if os.getenv('WEREAD_TEST_CATALOG_AUTH_RECOVERY') then
    local fixtures=assert(debug.getinfo(1,'S').source:match('^@(.*/)'))
    rate_check=dofile(fixtures..'catalog_auth_recovery_case.lua')(host,view,book,pump,tick,press)
elseif os.getenv('WEREAD_TEST_DOWNLOAD_AUTH_RENEWAL') then
    local fixtures=assert(debug.getinfo(1,'S').source:match('^@(.*/)'))
    rate_check=dofile(fixtures..'download_auth_recovery_case.lua')(host,view,book,pump,tick,press)
elseif os.getenv('WEREAD_TEST_DOWNLOAD_RATE_LIMIT')=='1' or os.getenv('WEREAD_TEST_DOWNLOAD_AUTH_EXPIRY')=='1'
    or os.getenv('WEREAD_TEST_DOWNLOAD_INTERRUPTION') then
    local fixtures=assert(debug.getinfo(1,'S').source:match('^@(.*/)'))
    local restarted_host
    rate_check,restarted_host=dofile(fixtures..'download_rate_limit_case.lua')(host,view,book,pump,tick,press,
        function(value) offline=value end,close_reader,detail)
    host=restarted_host or host
else press(view,'⇩ Download full book') end
pump(function() return book(host).cached_full_book~=nil and not host.downloader._active_job end)
if rate_check then
    if os.getenv('WEREAD_TEST_CATALOG_AUTH_RECOVERY') then report.catalog_auth=rate_check()
    elseif os.getenv('WEREAD_TEST_DOWNLOAD_AUTH_RENEWAL') then report.auth_renewal=rate_check()
    elseif os.getenv('WEREAD_TEST_DOWNLOAD_AUTH_EXPIRY')=='1' then report.auth_expiry=rate_check()
    elseif os.getenv('WEREAD_TEST_DOWNLOAD_INTERRUPTION') then report.download_interruption=rate_check()
    else report.rate_limit=rate_check() end
end
local full=assert(book(host).cached_full_book)
pump(function() return Reader.instance and Reader.instance.document.file==full end)
reader,current=Reader.instance,Reader.instance.weread;report.full_download=true
if unweighted then
    unweighted_case().select(reader,id,first,evidence,unweighted,pump,clean,close_reader,function() offline=true end)
    os.exit(0)
end
if os.getenv('WEREAD_TEST_DUPLICATE_CHAPTER_TITLES')=='1' then check_full_chapter_status(current) end
if handoff_position then
    local deadline=socket.gettime()+12
    while not current.progress_sync:current_source_target() and socket.gettime()<deadline do tick();socket.sleep(.01) end
    local retained=assert(current.progress_sync:current_source_target(),'single-chapter position was not restored in the full EPUB')
    assert(retained.chapter_uid==handoff_position.chapter_uid and retained.chapter_offset==handoff_position.chapter_offset
        and retained.raw_sha256==handoff_position.raw_sha256 and retained.file_id~=handoff_position.file_id
        and retained.upload_verified==false and current.progress_sync.verified==false)
    report.single_to_full_handoff=true
end
if os.getenv('WEREAD_TEST_READER_PROGRESS')=='1' then
    dofile(debug.getinfo(1,'S').source:match('^@(.*/)')..'reader_progress_smoke.lua')(
        reader,current,pump,shot,clean,true)
    local starting_point=reader.document:getXPointer()
    local chapter_two=assert(Dom.chapter_start(reader.document,id,'2'))
    local chapter_three=assert(Dom.chapter_start(reader.document,id,'3'))
    local function press_quick(button_id)
        clean(reader)
        assert(current:onShowWeReadQuickMenu())
        pump(function() return not current._cached_chapter_open end)
        local menu=assert(UI:getTopmostVisibleWidget())
        local button=assert(menu:getButtonById(button_id));assert(button.enabled~=false)
        UI:forceRePaint();button:onTapSelectButton()
    end
    offline=true
    reader.rolling:onGotoXPointer(chapter_two)
    press_quick('next_chapter')
    pump(function() return reader.document:isXPointerInCurrentPage(chapter_three) end)
    assert(Reader.instance==reader,'native next reopened the entire EPUB')
    press_quick('previous_chapter')
    pump(function() return reader.document:isXPointerInCurrentPage(chapter_two) end)
    assert(Reader.instance==reader,'native previous reopened the entire EPUB')
    press_quick('next_chapter')
    local fourth=assert(Dom.chapter_start(reader.document,id,'4'))
    reader.rolling:onGotoXPointer(fourth)
    local settled=false;UI:scheduleIn(.3,function() settled=true end)
    pump(function() return settled end)
    assert(reader.document:isXPointerInCurrentPage(fourth),'deferred chapter action moved the new page')
    reader.rolling:onGotoXPointer(chapter_two)
    press_quick('next_chapter')
    current:onSuspend();current:onResume()
    settled=false;UI:scheduleIn(.3,function() settled=true end)
    pump(function() return settled end)
    assert(reader.document:isXPointerInCurrentPage(chapter_two),'quick action survived a suspend and resume')
    reader.rolling:onGotoXPointer(starting_point)
    offline=false
    report.native_quick_chapters=true
end
for uid=1,6 do
    local original=assert(Source.read_document(reader.document,id,uid));assert(original.format==format)
end
report.full_source_records=true
if handoff_position then
    local live_index=assert(Dom.open(reader.document,id,2))
    local quote=format=='web_txt' and '这是第2章的第12段。窗外的风穿过树梢' or '这是第2章的第12段。我们沿着小路慢慢前行'
    local point=assert(live_index.map:locate(quote))
    local located=assert(live_index:locate(point.co))
    local Task=require('weread.lib.source_position_worker')
    local capture=Task.capture
    Task.capture=function(input) socket.sleep(.8);return capture(input) end
    reader.rolling:onGotoXPointer(located.xpointer)
    current.source_position:on_view_changed(true)
    -- The chapter list navigates inside an open combined EPUB. Open the
    -- separate cached copy explicitly to exercise the handoff between files.
    assert(current:openFile(first,nil,book(current)))
    assert(Reader.instance==reader and current._read_resume_token and not current._read_resume_token.dispatched)
    pump(function() return current.source_position.worker and current.source_position.worker.job~=nil end)
    local pid=current.source_position.worker.job.pid
    clean(reader);reader.rolling:onGotoPage(reader:getCurrentPage()+1)
    Task.capture=capture
    pump(function() return require('ffi/util').isSubProcessDone(pid) end)
    assert(Reader.instance==reader and reader.document.file==full and not current._read_resume_token)
    report.cancelled_live_file_open=true

    do
        local was_offline=offline;offline=true
        Task.capture=function(input) socket.sleep(.8);return capture(input) end
        reader.rolling:onGotoXPointer(located.xpointer)
        current.source_position:on_view_changed(true)
        assert(current:openFile(first,nil,book(current)))
        pump(function() return current.source_position.worker and current.source_position.worker.job~=nil end)
        local page=reader:getCurrentPage()
        local navigation=current.progress_sync.navigation_generation
        local original=replace_with_identical_file(first)
        Task.capture=capture
        pump(function() return not current._read_resume_token end)
        local notice=UI:getTopmostVisibleWidget()
        assert(Reader.instance==reader and reader.document.file==full and reader:getCurrentPage()==page
            and current.progress_sync.navigation_generation==navigation
            and notice.text==tr('Reading position or cache changed. Please try again.'),
            'a file replaced during source preparation changed the active reader or its position')
        UI:close(notice)
        assert(os.rename(original,first))
        offline=was_offline
        report.replaced_file_during_live_open_rejected=true
    end

    reader.rolling:onGotoXPointer(located.xpointer)
    current.source_position:on_view_changed(true)
    local location=assert(require('weread.lib.source_context').location(reader.document,reader.view.view_mode))
    local live_expected=assert(live_index:capture(location.xpointer)).co
    assert(not current.source_position:current())
    clean(reader)
    Task.capture=function(input) socket.sleep(.8);return capture(input) end
    assert(current:openFile(first,nil,book(current),function() return UI:getTopmostVisibleWidget()==reader end))
    assert(Reader.instance==reader and current._read_resume_token and not current._read_resume_token.dispatched)
    local was_offline=offline
    offline=true
    local navigation=current.progress_sync.navigation_generation
    current:onNetworkDisconnected()
    assert(current.progress_sync.navigation_generation==navigation+1,'network event did not invalidate cloud navigation')
    Task.capture=capture
    pump(function() return Reader.instance and Reader.instance.document.file==first
        and Reader.instance.weread.progress_sync:current_source_target()~=nil end)
    offline=was_offline
    current=Reader.instance.weread
    local retained=assert(current.progress_sync:current_source_target())
    assert(retained.chapter_uid=='2' and retained.chapter_offset==live_expected and retained.file_id==handoff_position.file_id)
    report.full_to_single_handoff=true;report.live_source_preparation=true
    report.live_source_preparation_after_disconnect=true
    current:showBookMenu(book(current))
    pump(function() return current._book_detail_view and not current.book_metadata_context end)
    press(current._book_detail_view,'▤ Read')
    pump(function() return Reader.instance and Reader.instance.document.file==full
        and Reader.instance.weread.progress_sync:current_source_target()~=nil end)
    reader,current=Reader.instance,Reader.instance.weread
    retained=assert(current.progress_sync:current_source_target())
    assert(retained.chapter_uid=='2' and retained.chapter_offset==live_expected and retained.file_id~=handoff_position.file_id)
    report.live_single_to_full_handoff=true
end
local index,why=Dom.open(reader.document,id,4);assert(index,why)
local quote=format=='web_txt' and '这是第4章的第8段。窗外的风穿过树梢' or '这是第4章的第8段。我们沿着小路慢慢前行'
local point=assert(index.map:locate(quote))
local original=assert(Source.read_document(reader.document,id,4))
local target={book_id=id,chapter_uid='4',chapter_offset=point.co,basis=Source.coordinate_basis(format),upload_verified=false}
for _i,key in ipairs({'file_id','book_version','raw_sha256','render_path'}) do target[key]=original[key] end
local applied;assert(current:openSourcePosition(target,function(result) applied=result or false end))
pump(function() return applied~=nil end);assert(applied and applied.chapter_uid=='4')
local bound=assert(current.progress_sync.source_anchor)
assert(assert(index:capture(bound.xpointer)).co==point.co and reader.document:isXPointerInCurrentPage(bound.xpointer))
assert(assert(current.source_position:current()).chapter_offset==point.co)
report.full_native_navigation=true
if os.getenv('WEREAD_TEST_DOWNLOAD_PACING')=='1' then
    local fixtures=assert(debug.getinfo(1,'S').source:match('^@(.*/)'))
    dofile(fixtures..'download_pacing_case.lua')(current,reader,id,report,pump,tick,press,evidence)
end
if os.getenv('WEREAD_TEST_CACHE_CLEANUP')=='1' then
    local fixtures=assert(debug.getinfo(1,'S').source:match('^@(.*/)'))
    local restored_xpointer
    reader,current,restored_xpointer=dofile(fixtures..'book_cache_cleanup_smoke.lua')(reader,current,id,report,pump,tick,press,evidence,detail,close_reader)
    full=reader.document.file;bound={xpointer=restored_xpointer}
end
UI:forceRePaint();Device.screen:shot(evidence..'/cached-resume-full.png')
local checkpoint={file=full,page=reader:getCurrentPage(),xpointer=bound.xpointer,chapter_uid='4'}
if os.getenv('WEREAD_TEST_RESUME_WITHOUT_PAGE_DATA')=='1' then
    pump(function() return current.progress_sync.local_position and not current.progress_sync.file_resume end)
    offline=true
    reader.rolling:onGotoViewRel(original_chapter and 1 or -1)
    assert(reader:getCurrentPage()~=checkpoint.page,'the offline page turn did not move')
    checkpoint.page,checkpoint.xpointer=reader:getCurrentPage(),reader.document:getXPointer()
    checkpoint.source=ready(reader)
    checkpoint.chapter_uid=checkpoint.source.chapter_uid
end
local file=assert(io.open(evidence..'/cached-resume-checkpoint.json','wb'));assert(file:write(json.encode(checkpoint)));file:close()
close_reader()
if checkpoint.source then
    local fresh=assert(FM.instance.weread)
    local Resume=require('weread.ui.read_resume')
    local saved_book=book(fresh)
    if original_chapter then
        local pending=assert(saved_book.pending_upload_position)
        assert(pending.is_full_book and tostring(pending.chapter_uid)~=checkpoint.chapter_uid
            and pending.source_view and Resume.same_position(pending.source_position,checkpoint.source),
            'fixture did not persist a catalog estimate different from its original chapter')
    end
    assert(Resume.same_position(Resume.from_book(saved_book,fresh.library_db:accountKey()),checkpoint.source),
        'closing after an offline page turn did not save its original text position')
end
file=assert(io.open(evidence..'/cached-resume-result.json','wb'));assert(file:write(json.encode(report)));file:close()
print('PASS: plugin cached chapter selection prefers local intent; six-chapter full download -> bound native navigation')
