-- Packaged plugin, synthetic EPUB and mock service only.
return function(reader,host,book,id,pump,clean,set_offline)
    local Reader=require('apps/reader/readerui')
    local Content=require('weread.lib.content')
    local Identity=require('weread.lib.book_file_identity')
    local Dom=require('weread.lib.source_dom')
    local UI=require('ui/uimanager')
    local chapters=assert(host:ensureChaptersLoaded(book))
    local selected={chapters[1],chapters[2],chapters[4]}
    local present={[1]=true,[2]=true,[4]=true}
    assert(selected[2].title==selected[3].title,'synthetic chapter titles differ')
    local original_path=reader.document.file
    local original_point=reader.document:getXPointer()
    local copy={};for key,value in pairs(book) do copy[key]=value end
    local png=require('mime').unb64('iVBORw0KGgoAAAANSUhEUgAAAEAAAAAgCAIAAAAt/+nTAAAAXElEQVR4nO3PsQ0AQAzCwOy/9P8EKVIZJFNTnOctm2Vp/ziQATTIABpkAA06B7RAz2FpIANokAE0yAAatP5roC0gA2iQATTIABp0DmiBnsPSQAbQIANokAE0aPt/y1n0pl3lRNkAAAAASUVORK5CYII=')
    local text2='<p>'..string.rep('这是第二章的合成正文。',100)..'</p>'
    local resume_quote='第四章的离线续读应定位到这一处独立句子。'
    local text4='<p>'..string.rep('这是第四章的合成正文。',180)..'</p><p>'..resume_quote..'</p>'
    local Source=require('weread.lib.position_source')
    local source4={['4']=assert(Source.capture(copy,chapters[4],'<html><body>'..text4..'</body></html>','web_xhtml'))}
    local sources={['1']=assert(Source.capture(copy,chapters[1],'<html><body>'..text2..'</body></html>','web_xhtml')),
        ['2']=assert(Source.capture(copy,chapters[2],'<html><body>'..text2..'</body></html>','web_xhtml')),
        ['4']=source4['4']}
    local combined=Content.save_book_epub(host.settings,copy,selected,{['1']=text2,['2']=text2,['4']=text4},
        'synthetic-navigation',{},'',png,Identity.capture(copy),sources)
    -- A stale single-chapter mapping must not hide the verified combined EPUB.
    copy.cached_full_book=combined;copy.cached_file=combined
    copy.cached_chapters={['2']=combined,['4']=combined..'.missing'}
    copy.chapters=selected
    local function set_catalog(rows)
        assert(Content.save_catalog_cache(host.client,host.settings,book,rows))
        assert(host.library_db:putChapters(id,rows))
    end
    local saved=host.settings:get('books',{});saved[id]=copy;host.settings:set('books',saved);host.settings:flush()
    set_catalog(selected)
    pump(function() return host.progress_sync.current_book_id==id end)
    set_offline(true)
    local function press(button_id)
        UI:forceRePaint()
        local button=assert(UI:getTopmostVisibleWidget():getButtonById(button_id))
        assert(button.enabled~=false,button_id..' did not offer the adjacent catalog chapter')
        button:onTapSelectButton()
    end
    local function press_quick(button_id)
        clean(reader);assert(host:onShowWeReadQuickMenu())
        pump(function() return not host._cached_chapter_open end)
        press(button_id)
    end
    local function press_progress(button_id)
        press_quick('reader_progress')
        pump(function() return host._weread_reader_progress and host._weread_reader_progress.dialog end)
        press(button_id)
    end
    do
        local Archive=require('weread.lib.source_archive')
        local tr=require('weread.lib.plugin_util').tr
        local fixtures=assert(debug.getinfo(1,'S').source:match('^@(.*/)'))
        local damage=dofile(fixtures..'epub_member_damage.lua')
        local missing=combined..'.missing-chapter.epub'
        local damaged=combined..'.damaged-chapter.epub'
        local first,second,third='OEBPS/text/chapter-001.xhtml','OEBPS/text/chapter-002.xhtml','OEBPS/text/chapter-003.xhtml'
        damage(combined,missing,third,true)
        damage(missing,damaged,second,false)
        local readable=assert(Archive.epub_chapters_readable(damaged,{first,second,third}))
        assert(readable[first]==true and readable[second]==false and readable[third]==false,
            'one combined EPUB scan did not isolate a corrupt member and a missing member')
        local lfs=require('libs/libkoreader-lfs')
        local function stable()
            return os.time()>=assert(lfs.attributes(damaged)).change+2
        end
        pump(stable)
        local probe=Archive.epub_chapters_readable
        local meter=damaged..'.scan-count'
        Archive.epub_chapters_readable=function(path,...)
            if path==damaged then
                local file=assert(io.open(meter,'ab'));assert(file:write('x'));assert(file:close())
            end
            return probe(path,...)
        end
        local function scans() return assert(lfs.attributes(meter)).size end
        local broken={};for key,value in pairs(copy) do broken[key]=value end
        broken.cached_full_book=damaged;broken.cached_file=damaged
        broken.cached_chapters={['2']=damaged};broken.chapters=chapters
        saved=host.settings:get('books',{});saved[id]=broken;host.settings:set('books',saved);host.settings:flush()
        set_catalog(chapters)
        clean(reader);host:showChapterList(broken)
        pump(function() return host._chapter_list_view and not host._catalog_download_status end)
        local view=assert(host._chapter_list_view)
        local cached=tr('Cached')
        assert(view.chapters[1].status==cached and view.chapters[2].status~=cached and view.chapters[4].status~=cached,
            'the catalog advertised an unreadable combined chapter or hid the healthy one')
        view.on_select_download()
        local selection=assert(host._chapter_download_selection)
        pump(function() return not host._catalog_download_status end)
        local rows={}
        for _,item in ipairs(selection.item_table) do if item.chapter_index then rows[item.chapter_index]=item end end
        assert(rows[1].mandatory==cached and rows[2].mandatory~=cached and rows[4].mandatory~=cached,
            'download selection advertised an unreadable combined chapter')
        clean(reader)
        local detail=assert(host:showBookMenu(broken))
        host:showSavedChapters(id,detail)
        pump(function() return host._saved_chapter_menu~=nil end)
        local downloaded=assert(host._saved_chapter_menu)
        assert(#downloaded.item_table==1 and downloaded.item_table[1].chapter_id=='1',
            'the downloaded list did not retain only the readable chapter')
        assert(scans()==1,'switching between three views rescanned the same EPUB')
        UI:close(downloaded)
        local kept=damaged..'.backup'
        local replacement=damaged..'.new'
        local file=assert(io.open(combined,'rb'));local bytes=assert(file:read('*a'));assert(file:close())
        file=assert(io.open(replacement,'wb'));assert(file:write(bytes));assert(file:close())
        assert(os.rename(damaged,kept));assert(os.rename(replacement,damaged));pump(stable)
        for _=1,2 do
            host:showSavedChapters(id,detail)
            pump(function() return host._saved_chapter_menu~=nil end)
            local refreshed=assert(host._saved_chapter_menu)
            assert(#refreshed.item_table==3 and scans()==2,'the saved list reused stale data or rescanned the replacement')
            UI:close(refreshed)
        end
        Archive.epub_chapters_readable=probe
        assert(os.rename(kept,damaged))
        host:showSavedChapters(id,detail)
        pump(function() return host._saved_chapter_menu~=nil end)
        downloaded=assert(host._saved_chapter_menu)
        assert(#downloaded.item_table==1 and downloaded.item_table[1].chapter_id=='1')
        downloaded:onMenuSelect(downloaded.item_table[1])
        pump(function() return Reader.instance and Reader.instance.document.file==damaged end)
        reader=assert(Reader.instance);host=assert(reader.weread)
        local chapter_start=assert(Dom.chapter_start(reader.document,id,'1'))
        pump(function() return reader.document:isXPointerInCurrentPage(chapter_start) end)
        assert(host.settings:get_book(id).cached_full_book==damaged,'showing health status changed the cache record')
        -- The archive has the exact catalog spine, even though chapter two
        -- fails its CRC and chapter four is missing. Its native TOC can skip them.
        broken.chapters=selected
        saved=host.settings:get('books',{});saved[id]=broken;host.settings:set('books',saved);host.settings:flush()
        set_catalog(selected)
        local snapshot=require('weread.lib.cached_catalog_snapshot')
        local order=assert(snapshot.navigation(host,assert(host.settings:get_book(id)),
            require('weread.ui.cached_chapter_open').stamp))
        assert(require('weread.lib.chapter_cache_claim').complete(
            require('weread.lib.chapter_cache_claim').combined(broken,damaged),order))
        local page,point=reader:getCurrentPage(),reader.document:getXPointer()
        press_quick('next_chapter')
        pump(function() return host._saved_chapter_menu~=nil end)
        assert(Reader.instance==reader and reader:getCurrentPage()==page and reader.document:getXPointer()==point
            and not host.downloader._active_job,'the failed shortcut changed the page or started a download')
        local fallback=host._saved_chapter_menu
        assert(#fallback.item_table==1 and fallback.item_table[1].chapter_id=='1')
        clean(reader)
        local separate,staged=Content.save_chapter_epub(host.settings,broken,selected[2],text2,{},'',
            Identity.capture(broken),nil,nil,nil,true)
        assert(separate~=original_path and require('weread.lib.chapter_cache_path').publish_copy(staged))
        saved=host.settings:get('books',{});saved[id].cached_chapters={['2']=separate}
        host.settings:set('books',saved);host.settings:flush()
        press_progress('progress_next_chapter')
        pump(function() return Reader.instance and Reader.instance.document.file==separate end)
        reader=assert(Reader.instance);host=assert(reader.weread)
        assert(require('weread.lib.chapter_cache_claim').document_single(reader.document,id,'2'))
        saved=host.settings:get('books',{});saved[id]=copy;host.settings:set('books',saved);host.settings:flush()
        set_catalog(selected)
        print('PASS: three views shared one combined EPUB scan; replacing it caused one new scan')
        print('PASS: corrupted and missing combined EPUB members are omitted while a healthy chapter still opens offline')
        print('PASS: complete-spine chapter shortcuts retain the page on damaged content and open a verified alternate')
    end
    local function select_chapter(current,selected_book,index)
        clean(current.ui);current:showChapterList(selected_book)
        pump(function() return current._chapter_list_view~=nil end)
        local view=assert(current._chapter_list_view)
        local row=assert(view._chapter_rows[index]);row.callback()
    end
    select_chapter(host,copy,3)
    pump(function() return Reader.instance and Reader.instance~=reader and Reader.instance.document.file==combined end)
    reader=assert(Reader.instance);host=assert(reader.weread)
    local target=assert(Dom.chapter_start(reader.document,id,'4'))
    pump(function() return reader.document:isXPointerInCurrentPage(target) end)
    local member=assert(Dom.member(reader.document,target))
    assert(member.render_path=='OEBPS/text/chapter-003.xhtml','handoff selected the wrong member')
    local original_reader=reader
    local latest=assert(host.settings:get_book(id));latest.chapters=selected
    select_chapter(host,latest,2)
    local first=assert(Dom.chapter_start(reader.document,id,'2'))
    pump(function() return reader.document:isXPointerInCurrentPage(first) end)
    assert(Reader.instance==original_reader,'same-file chapter selection reopened the reader')
    local first_member=assert(Dom.member(reader.document,first))
    assert(first_member.render_path=='OEBPS/text/chapter-002.xhtml','same-file selection chose the wrong member')
    select_chapter(host,latest,3);pump(function() return reader.document:isXPointerInCurrentPage(target) end)
    assert(Reader.instance==original_reader,'return selection reopened the reader')
    press_quick('previous_chapter')
    pump(function() return reader.document:isXPointerInCurrentPage(first) end)
    press_progress('progress_next_chapter')
    pump(function() return reader.document:isXPointerInCurrentPage(target) end)
    assert(Reader.instance==original_reader,'complete EPUB chapter shortcuts reopened a healthy archive')
    reader.rolling:onGotoPage(1)
    local cover=assert(Dom.member(reader.document,reader.document:getPageXPointer(1)))
    assert(cover.render_path=='OEBPS/text/cover.xhtml')
    press_quick('next_chapter')
    local first_chapter=assert(Dom.chapter_start(reader.document,id,'1'))
    pump(function() return reader.document:isXPointerInCurrentPage(first_chapter) end)
    assert(Reader.instance==original_reader,'cover navigation reopened the archive')
    -- The same EPUB is only a subset of the real six-chapter
    -- catalog. Navigation must keep the old pending position and stop sync.
    local before=assert(host.settings:get_book(id))
    local pending={book_id=id,chapter_uid=4,chapter_idx=4,chapter_offset=10,percent=50}
    local account=assert(host.library_db:accountKey())
    assert(host.settings:patch_reading_state(id,{pending_upload_position=pending,pending_upload_account=account}))
    set_catalog(chapters);latest.chapters=chapters
    -- Only chapters actually present in the partial EPUB are available.
    clean(reader);host:showChapterList(latest)
    pump(function()
        return host._chapter_list_view~=nil and not host._catalog_download_status
    end)
    local catalog_view=assert(host._chapter_list_view)
    local cached=require('weread.lib.plugin_util').tr('Cached')
    for index,item in ipairs(catalog_view.chapters) do
        assert((item.status==cached)==(present[index]==true),'partial combined cache status was incorrect')
    end
    local Device=require('device')
    local Event,Key=require('ui/event'),require('device/key')
    local function press_key(key)
        UI:forceRePaint(); UI:sendEvent(Event:new('KeyPress',Key:new(key,{})))
    end
    local perpage=G_reader_settings:readSetting('items_per_page')
    G_reader_settings:saveSetting('items_per_page',4)
    if Device:hasDPad() then
        press_key('Up');press_key('Right')
        assert(catalog_view:getFocusItem()==catalog_view._toolbar_buttons[2])
        press_key('Press')
    else host:showChapterDownloadSelection(latest,chapters) end
    local menu=assert(UI:getTopmostVisibleWidget())
    pump(function() return not host._catalog_download_status end)
    local row_index=0
    for _,item in ipairs(menu.item_table) do
        if not item.separator then
            row_index=row_index+1
            assert((item.mandatory==cached)==(present[row_index]==true),
                'download selection cache status was incorrect')
        end
    end
    assert(row_index==#chapters,'download selection omitted a chapter')
    if Device:hasDPad() then
        local current_page,current_point=reader:getCurrentPage(),reader.document:getXPointer()
        local function focus(predicate)
            for _=1,#menu.layout do
                local widget=menu:getFocusItem()
                if widget.entry and predicate(widget.entry) then return widget end
                press_key('Down')
            end
            error('chapter selection action was unreachable')
        end
        local function toggle(index)
            local item=focus(function(entry) return entry.chapter_index==index end).entry
            press_key('Press')
            assert(menu:getFocusItem().entry==item,'toggling lost the chapter focus')
            return item
        end
        local tr=require('weread.lib.plugin_util').tr
        assert(toggle(2).mandatory==tr('Selected'))
        press_key('RPgFwd');assert(menu.page==2)
        press_key('LPgFwd');assert(menu.page==3)
        assert(toggle(5).mandatory==tr('Selected'))
        local before_search=menu:getFocusItem().entry
        local function search_input()
            press_key('Menu')
            return assert(menu._shelf_popup,'keyboard did not open the chapter filter')
        end
        local input=search_input()
        input:setInputText('unsubmitted filter')
        press_key('Back')
        assert(not menu._shelf_popup and UI:getTopmostVisibleWidget()==menu and menu.page==3
            and menu:getFocusItem().entry==before_search,'Back did not discard the unsubmitted filter')
        input=search_input();input:setInputText(chapters[2].title);input.buttons[1][2].callback()
        assert(toggle(4).mandatory==tr('Selected'))
        search_input().buttons[1][1].callback()
        local restored=menu:getFocusItem().entry
        assert(menu.page==3 and restored.chapter_index==5 and restored.mandatory==tr('Selected'),
            'clearing the filter reset the original chapter focus or selection')

        input=search_input();input:setInputText('no such chapter');input.buttons[1][2].callback()
        input=search_input();input:setInputText('４');input.buttons[2][1].callback()
        UI:forceRePaint()
        local jumped=assert(menu:getFocusItem()).entry
        assert(jumped.chapter_index==4 and jumped.mandatory==tr('Selected') and reader:getCurrentPage()==current_page,
            'ordinal jump from filtered download selection changed a checkmark, focus or reading position')
        local selected_indices={}
        for _,entry in ipairs(menu.item_table) do
            if entry.chapter_index and entry.mandatory==tr('Selected') then
                selected_indices[#selected_indices+1]=entry.chapter_index
            end
        end
        assert(table.concat(selected_indices,',')=='2,4,5','filter changed the selected chapters')
        focus(function(entry) return entry.download end);press_key('Press')
        local confirmation=assert(menu._shelf_popup)
        local task_text=tr('Save %1 selected chapters as a download task? Continue it from Unfinished downloads when connected.')
        assert(UI:getTopmostVisibleWidget()==confirmation and confirmation.ok_text==tr('Save download task')
            and confirmation.text==require('weread.lib.plugin_util').T(task_text,3),'offline download confirmation lost the selection')
        press_key('Back');assert(UI:getTopmostVisibleWidget()==menu and restored.mandatory==tr('Selected'))
        press_key('Back');assert(UI:getTopmostVisibleWidget()==catalog_view)
        assert(not host.downloader._active_job and reader:getCurrentPage()==current_page
            and reader.document:getXPointer()==current_point,'offline selection changed the reader or started a download')
        print('PASS: offline keypad chapter selection, search cancel, focus restore and download cancel')
    end
    G_reader_settings:saveSetting('items_per_page',perpage)
    select_chapter(host,latest,2);pump(function() return reader.document:isXPointerInCurrentPage(first) end)
    local beginning=assert(Dom.chapter_start(reader.document,id,'1'))
    press_quick('previous_chapter')
    pump(function() return reader.document:isXPointerInCurrentPage(beginning) end)
    press_progress('progress_next_chapter')
    pump(function() return reader.document:isXPointerInCurrentPage(first) end)
    assert(Reader.instance==original_reader,'contiguous navigation reopened the partial EPUB')
    local font_size=G_reader_settings:readSetting('items_font_size')
    G_reader_settings:saveSetting('items_per_page',1)
    G_reader_settings:saveSetting('items_font_size',20)
    press_progress('progress_next_chapter')
    pump(function() return host._saved_chapter_menu~=nil end)
    local missing=assert(host._saved_chapter_menu)
    assert(missing.subtitle==require('weread.lib.plugin_util').tr('Chapter unavailable offline')
        and Reader.instance==original_reader and reader.document:isXPointerInCurrentPage(first),
        'the progress panel skipped the missing chapter or replaced the reader')
    local tr=require('weread.lib.plugin_util').tr
    local suggested=assert(missing:getFocusItem()).entry
    assert(missing.page>1 and suggested.chapter_id=='4' and suggested.text:find(tr('Next saved chapter'),1,true)==1,
        'the ordinary saved chapter picker did not focus the next verified chapter')
    if os.getenv('WEREAD_TEST_ORDINARY_GAP_SHOT')=='1' then
        UI:forceRePaint()
        require('device').screen:shot(assert(os.getenv('WEREAD_EVIDENCE'))..'/ordinary-offline-gap.png')
    end
    local suggested_page,current_page=missing.page,reader:getCurrentPage()
    missing:onMenuSelect(suggested)
    assert(host._cached_chapter_open and host._cached_chapter_open.owner==missing)
    missing:onGotoPage(1);missing:onGotoPage(suggested_page)
    assert(not host._cached_chapter_open and reader:getCurrentPage()==current_page,
        'visiting another page of the saved picker kept the old selection alive')
    missing:onMenuSelect(suggested)
    pump(function() return reader.document:isXPointerInCurrentPage(target) end)
    assert(Reader.instance==reader and not host.downloader._active_job,
        'selecting the recommendation did not open the verified saved chapter')
    G_reader_settings:saveSetting('items_per_page',perpage)
    G_reader_settings:saveSetting('items_font_size',font_size)
    select_chapter(host,latest,2);pump(function() return reader.document:isXPointerInCurrentPage(first) end)
    clean(reader)
    local view_mode=reader.view.view_mode
    reader:handleEvent(Event:new('SetViewMode','scroll'))
    reader.rolling:onGotoXPointer(first)
    press_quick('previous_chapter')
    pump(function() return reader.document:isXPointerInCurrentPage(beginning) end)
    assert(Reader.instance==original_reader,'scroll navigation reopened the partial EPUB')
    reader:handleEvent(Event:new('SetViewMode',view_mode))
    reader.rolling:onGotoXPointer(first)
    assert(host.progress_sync.file_resume and host.progress_sync.file_resume.preserve_only,
        'partial combined file did not pause synchronization')
    assert(not host.progress_sync:checkpoint_local('synthetic_partial') and not host.progress_sync:sync_now(),
        'partial combined file allowed a whole-book progress update')
    local held=assert(host.settings:get_book(id))
    assert(held.pending_upload_position and tostring(held.pending_upload_position.chapter_uid)=='4'
        and held.pending_upload_position.chapter_offset==10 and held.pending_upload_account==account,
        'partial navigation changed the existing pending position')
    clean(reader)
    select_chapter(host,latest,4);pump(function() return reader.document:isXPointerInCurrentPage(target) end)
    assert(host.progress_sync.file_resume and host.progress_sync.file_resume.preserve_only)
    local page=reader:getCurrentPage()
    press_quick('previous_chapter')
    pump(function() return host._saved_chapter_menu~=nil end)
    local backwards=assert(host._saved_chapter_menu)
    local previous=assert(backwards:getFocusItem()).entry
    assert(Reader.instance==reader and reader:getCurrentPage()==page and previous.chapter_id=='2'
        and previous.text:find(tr('Previous saved chapter'),1,true)==1,
        'backward offline navigation did not focus the closest preceding saved chapter')
    print('PASS: ordinary EPUB skips no pages automatically and focuses the nearest saved chapter in both directions')
    clean(reader)
    local action=G_reader_settings:readSetting('end_document_action')
    local function turn_past_end(mode)
        G_reader_settings:saveSetting('end_document_action',mode)
        reader.rolling:onGotoPage(reader.document:getPageCount())
        reader.rolling:onGotoViewRel(1)
    end
    local function press_end_next()
        pump(function() return not host._cached_chapter_open end)
        local dialog=assert(UI:getTopmostVisibleWidget())
        local button=assert(dialog:getButtonById('next_chapter'))
        assert(button.enabled~=false,'the partial combined EPUB ended before the last book chapter')
        UI:forceRePaint();button:onTapSelectButton()
    end
    local function missing_successor()
        pump(function() return not host._cached_chapter_open and not host._saved_chapter_load end)
        local picker=assert(host._saved_chapter_menu,'missing successor did not open downloaded chapters')
        assert(Reader.instance==reader and UI:getTopmostVisibleWidget()==picker and not host.downloader._active_job,
            'missing successor replaced the current reader or started a download')
        assert(picker.subtitle==require('weread.lib.plugin_util').tr('Chapter unavailable offline'))
        assert(#picker.item_table==3 and picker.item_table[1].chapter_id=='1'
            and picker.item_table[2].chapter_id=='2' and picker.item_table[3].chapter_id=='4')
        return picker
    end
    turn_past_end('next_file')
    local picker=missing_successor()
    picker:onMenuSelect(picker.item_table[2])
    pump(function() return reader.document:isXPointerInCurrentPage(first) end)
    assert(Reader.instance==reader and host.progress_sync.file_resume.preserve_only)
    clean(reader)
    turn_past_end('pop-up');press_end_next()
    pump(function() return host._saved_chapter_menu~=nil end)
    missing_successor()
    clean(reader)
    local successor=Content.save_chapter_epub(host.settings,copy,chapters[5],
        '<p>这是第五章的合成正文。</p>',{},'',Identity.capture(copy))
    local saved_for_end=host.settings:get('books',{})
    saved_for_end[id].cached_chapters['5']=successor
    host.settings:set('books',saved_for_end);host.settings:flush()
    local function wait_for_successor()
        pump(function() return Reader.instance and Reader.instance.document.file==successor end)
        reader=assert(Reader.instance);host=assert(reader.weread)
        local after=assert(host.settings:get_book(id)).pending_upload_position
        assert(after and tostring(after.chapter_uid)=='4' and after.chapter_offset==10,
            'leaving a partial combined EPUB changed its protected pending position')
    end
    turn_past_end('pop-up');press_end_next();wait_for_successor()
    local combined_book=assert(host.settings:get_book(id));combined_book.chapters=chapters
    select_chapter(host,combined_book,4)
    pump(function() return Reader.instance and Reader.instance.document.file==combined end)
    reader=assert(Reader.instance);host=assert(reader.weread)
    clean(reader)
    turn_past_end('next_file');wait_for_successor()
    G_reader_settings:saveSetting('end_document_action',action)

    -- Keep a partially damaged new archive and a different readable older
    -- archive for the same book. No standalone mappings can cover the gap.
    clean(reader)
    local mixed={};for key,value in pairs(assert(host.settings:get_book(id))) do mixed[key]=value end
    assert(mixed.pending_upload_position and tostring(mixed.pending_upload_position.chapter_uid)=='4',
        'the test did not retain its previously recorded pending position')
    local backup=Content.save_book_epub(host.settings,mixed,{chapters[2],chapters[3],chapters[4]},
        {['2']=text2,['3']='<p>这是第三章的合成正文。</p>',['4']=text4},
        'synthetic-older-copy',{},'',png,Identity.capture(mixed),source4)
    assert(backup~=combined)
    mixed.cached_full_book=combined..'.damaged-chapter.epub'
    mixed.cached_file=backup
    mixed.cached_chapters={}
    mixed.chapters=chapters
    local copies=host.settings:get('books',{});copies[id]=mixed;host.settings:set('books',copies);host.settings:flush()
    host:showChapterList(mixed)
    pump(function() return host._chapter_list_view and not host._catalog_download_status end)
    local mixed_catalog=assert(host._chapter_list_view)
    assert(mixed_catalog.chapters[2].status==cached and mixed_catalog.chapters[3].status==cached
        and mixed_catalog.chapters[4].status==cached,
        'download status ignored the readable alternative combined EPUB')
    clean(reader)
    local detail=assert(host:showBookMenu(mixed))
    host:showSavedChapters(id,detail)
    pump(function() return host._saved_chapter_menu~=nil end)
    local list=assert(host._saved_chapter_menu)
    assert(#list.item_table==4 and list.item_table[1].chapter_id=='1' and list.item_table[2].chapter_id=='2'
        and list.item_table[3].chapter_id=='3' and list.item_table[4].chapter_id=='4',
        'saved chapters omitted entries from the alternative EPUB')
    list:onMenuSelect(list.item_table[1])
    pump(function() return Reader.instance and Reader.instance.document.file==mixed.cached_full_book end)
    reader=assert(Reader.instance);host=assert(reader.weread)
    local mixed_start=assert(Dom.chapter_start(reader.document,id,'1'))
    pump(function() return reader.document:isXPointerInCurrentPage(mixed_start) end)
    press_progress('progress_next_chapter')
    pump(function() return Reader.instance and Reader.instance.document.file==backup end)
    reader=assert(Reader.instance);host=assert(reader.weread)
    local mixed_target=assert(Dom.chapter_start(reader.document,id,'2'))
    pump(function() return reader.document:isXPointerInCurrentPage(mixed_target) end)
    press_progress('progress_next_chapter')
    local third=assert(Dom.chapter_start(reader.document,id,'3'))
    pump(function() return Reader.instance==reader and reader.document:isXPointerInCurrentPage(third) end)
    local retained=assert(host.settings:get_book(id)).pending_upload_position
    assert(retained and tostring(retained.chapter_uid)=='4' and retained.chapter_offset==10
        and not host.downloader._active_job,'alternative cache navigation changed pending progress or started a download')
    print('PASS: offline lists and next chapter use the verified alternative combined EPUB')

    local resume_index=assert(Dom.open(reader.document,id,'4'))
    local resume_offset=assert(resume_index.map:locate(resume_quote)).co
    local resume_pointer=assert(resume_index:locate(resume_offset)).xpointer
    assert(not reader.document:isXPointerInCurrentPage(resume_pointer))
    local original_source=assert(require('weread.lib.cached_book_search').snapshot(combined,id,'4')).record
    assert(original_source.file_id~=assert(Source.document_metadata(reader.document,id,'4')).identity.file_id)
    local source_position={book_id=id,chapter_uid='4',chapter_offset=resume_offset,
        basis=Source.coordinate_basis(original_source.format),upload_verified=false}
    for _,key in ipairs({'file_id','book_version','raw_sha256','render_path'}) do
        source_position[key]=original_source[key]
    end
    local function switch_to_successor()
        host:openFile(successor)
        pump(function() return Reader.instance and Reader.instance.document.file==successor end)
        reader=assert(Reader.instance);host=assert(reader.weread)
    end
    local function select_home_book()
        clean(reader);host:showHome()
        local home=assert(host.shelf_view)
        local recent
        for _,row in ipairs(home.books) do if tostring(row.book_id or row.bookId)==id then recent=row end end
        assert(recent and recent._cached,'missing downloaded book on home')
        home.on_select(recent,'books')
    end
    local function resume_from_home()
        select_home_book()
        pump(function() return Reader.instance and Reader.instance.document.file==backup end)
        reader=assert(Reader.instance);host=assert(reader.weread)
    end
    switch_to_successor()
    retained.source_position=source_position
    local owner=host.library_db:accountKey()
    assert(host.settings:patch_reading_state(id,{pending_upload_position=retained,pending_upload_account=owner,
        home_recent_at=os.time(),home_recent_account=owner,unindexed_resume=false}))
    resume_from_home()
    pump(function()
        local position=host.source_position:current()
        return position and position.chapter_uid=='4' and position.chapter_offset==resume_offset
    end)
    assert(reader.document:isXPointerInCurrentPage(resume_pointer)
        and assert(host.settings:get_book(id)).pending_upload_position.source_position.file_id==original_source.file_id,
        'home resume failed to recover the exact point without changing protected pending sync')
    local hint=assert(host.settings:get_book(id)).unindexed_resume
    assert(hint and hint.file_id==assert(host.source_position:current()).file_id,
        'did not record a local-only page hint for the alternate EPUB')
    local later_local_page=assert(Dom.chapter_start(reader.document,id,'4'))
    reader.rolling:onGotoXPointer(later_local_page)
    assert(reader.document:isXPointerInCurrentPage(later_local_page)
        and not reader.document:isXPointerInCurrentPage(resume_pointer))
    switch_to_successor()
    resume_from_home()
    pump(function() return host.progress_sync.file_resume and host.progress_sync.file_resume.local_only end)
    assert(reader.document:isXPointerInCurrentPage(later_local_page),'home ignored the alternate EPUB native page state')
    print('PASS: continue reading restores an exact source position and a saved page from the alternate EPUB')

    -- The combined EPUB is available, but its native saved page is in a
    -- different chapter than the nearest downloaded neighbor of chapter 5.
    local earlier_page=assert(Dom.chapter_start(reader.document,id,'2'))
    reader.rolling:onGotoXPointer(earlier_page)
    assert(reader.document:isXPointerInCurrentPage(earlier_page))
    local fallback_copies=host.settings:get('books',{})
    local fallback_book=assert(host.settings:get_book(id))
    fallback_book.cached_full_book,fallback_book.cached_file,fallback_book.cached_chapters=backup,backup,{}
    fallback_copies[id]=fallback_book
    host.settings:set('books',fallback_copies);host.settings:flush()
    assert(host.settings:patch_reading_state(id,{pending_upload_position={book_id=id,chapter_uid=5,chapter_idx=5,percent=80},
        pending_upload_account=owner,unindexed_resume=false}))
    select_home_book()
    pump(function() return host._missing_resume_confirmation~=nil end)
    host._missing_resume_confirmation.dialog.ok_callback()
    pump(function() return not host._cached_chapter_open end)
    reader=assert(Reader.instance);host=assert(reader.weread)
    assert(reader.document.file==backup and reader.document:isXPointerInCurrentPage(later_local_page),
        'confirmed offline fallback opened the combined EPUB at an unrelated chapter')
    local fallback_state=assert(host.settings:get_book(id))
    assert(fallback_state.pending_upload_position.chapter_uid==5 and fallback_state.pending_upload_position.percent==80
        and fallback_state.unindexed_resume and fallback_state.unindexed_resume.chapter_uid=='4',
        'confirmed combined fallback lost the pending position or failed to remember the local page')
    print('PASS: confirmed offline fallback selects the nearest chapter in a combined EPUB')

    local damaged_path=combined..'.damaged-chapter.epub'
    local chapter_two=assert(require('weread.lib.cached_book_search').snapshot(combined,id,'2')).record
    local local_page_hint=assert(require('weread.lib.unindexed_resume').make({
        book_id=id,chapter_uid='2',file_id=chapter_two.file_id,raw_sha256=chapter_two.raw_sha256,
        basis=Source.coordinate_basis(chapter_two.format),upload_verified=false,
    },id,owner,host.settings:get('auth_epoch',0)))
    local recovery_cases={
        {wanted=2,saved_uid='1',legacy=damaged_path,path=damaged_path},
        {wanted=5,saved_uid='4',legacy=backup,path=backup},
        {wanted=1,saved_uid='1',legacy=damaged_path,path=damaged_path,hint=local_page_hint},
    }
    for _,case in ipairs(recovery_cases) do
        switch_to_successor()
        local current_book=assert(host.settings:get_book(id))
        current_book.cached_full_book=damaged_path
        current_book.cached_file=case.legacy
        current_book.cached_chapters={}
        local all_books=host.settings:get('books',{})
        all_books[id]=current_book;host.settings:set('books',all_books);host.settings:flush()
        assert(host.settings:patch_reading_state(id,{unindexed_resume=case.hint or false,
            pending_upload_position={book_id=id,chapter_uid=case.wanted,chapter_idx=case.wanted,percent=61},
            pending_upload_account=owner}))
        select_home_book()
        pump(function() return host._missing_resume_confirmation~=nil end)
        host._missing_resume_confirmation.dialog.cancel_callback()
        assert(Reader.instance==reader and reader.document.file==successor
            and host.settings:get_book(id).pending_upload_position.chapter_uid==case.wanted,
            'cancelling recovery changed the open book or pending chapter')
        select_home_book()
        pump(function() return host._missing_resume_confirmation~=nil end)
        host._missing_resume_confirmation.dialog.ok_callback()
        pump(function() return Reader.instance and Reader.instance.document.file==case.path end)
        reader=assert(Reader.instance);host=assert(reader.weread)
        local wanted_page=assert(Dom.chapter_start(reader.document,id,case.saved_uid))
        pump(function() return reader.document:isXPointerInCurrentPage(wanted_page) end)
        local preserved=assert(host.settings:get_book(id))
        assert(preserved.pending_upload_position.chapter_uid==case.wanted
            and preserved.pending_upload_position.percent==61 and preserved.unindexed_resume.chapter_uid==case.saved_uid
            and preserved.cached_full_book==damaged_path and preserved.cached_file==case.legacy,
            'offline recovery did not preserve the pending position and original files')
    end
    print('PASS: offline home skips a damaged resume member and checks nearby chapters across registered EPUBs')

    assert(host.settings:patch_reading_state(id,{pending_upload_position=before.pending_upload_position or false,
        pending_upload_account=before.pending_upload_account or false,last_local_position=before.last_local_position or false,
        last_local_account=before.last_local_account or false,unindexed_resume=before.unindexed_resume or false}))
    local restore=host.settings:get('books',{});restore[id]=book;host.settings:set('books',restore);host.settings:flush()
    set_catalog(chapters)
    host:openFile(original_path,function(next_reader)
        if next_reader.document:isXPointerInDocument(original_point) then next_reader.rolling:onGotoXPointer(original_point) end
    end)
    pump(function() return Reader.instance and Reader.instance~=original_reader and Reader.instance.document.file==original_path end)
    reader=assert(Reader.instance);host=assert(reader.weread)
    pump(function() return host.progress_sync.current_book_id==id end)
    assert(reader.document:isXPointerInCurrentPage(original_point),'test return lost the original reading position')
    set_offline(false)
    return reader,host
end
