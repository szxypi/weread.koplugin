-- Published earlier EPUBs remain discoverable without any workspace or plan.
return function(host,book,pump,tick,close_reader,evidence,fixture,reopen)
    local UI=require('ui/uimanager')
    local Reader=require('apps/reader/readerui')
    local Downloads=require('weread.ui.download_library')
    local Browse=require('weread.lib.download_browse')
    local Plan=require('weread.lib.native_direct_batch_plan')
    local Identity=require('weread.lib.book_file_identity')
    local Crypto=require('weread.lib.crypto')
    local FS=require('libs/libkoreader-lfs')
    local Json=require('json')
    local tr,T=require('weread.lib.plugin_util').tr,require('weread.lib.plugin_util').T
    local id,uid=fixture.id,fixture.uid
    local old_label=tr('Earlier EPUB copies')
    local report_path=evidence..'/retained-download-library-result.json'
    local function read(path)
        local file=assert(io.open(path,'rb'))
        local bytes=assert(file:read('*a'));assert(file:close());return bytes
    end
    local function write(path,bytes)
        local file=assert(io.open(path,'wb'));assert(file:write(bytes));assert(file:close())
    end
    local function same(a,b)
        if type(a)~='table' or type(b)~='table' then return a==b end
        for key,value in pairs(a) do if not same(value,b[key]) then return false end end
        for key in pairs(b) do if a[key]==nil then return false end end
        return true
    end
    local function inventory()
        Downloads.show(host)
        pump(function() return host.shelf_view and host.shelf_view._discovery_tab=='downloads' end)
        return host.shelf_view
    end
    local function row_for(view)
        for _,row in ipairs(view.books) do if tostring(row.bookId or row.book_id)==id then return row end end
    end
    local function picker(owner)
        pump(function()
            local menu=owner._shelf_popup
            return menu and menu.title==old_label and menu.item_table
        end)
        local menu=owner._shelf_popup
        for _,item in ipairs(menu.item_table) do
            if item.uid==uid and item.version==7 then
                assert(item.mandatory==T(tr('Version %1'),7))
                return menu,item
            end
        end
        error('the retained chapter was absent from the picker')
    end
    local function late_replacement(menu,item)
        local closing,info=host.closeWeReadUI,host.showInfo
        local path=item.path
        local backup=path..'.before-handoff'
        local replaced,message
        host.closeWeReadUI=function(self,...)
            closing(self,...)
            assert(not replaced and os.rename(path,backup))
            write(path,read(backup))
            assert(FS.attributes(path,'ino')~=FS.attributes(backup,'ino'))
            replaced=true
        end
        host.showInfo=function(_,value) message=value end
        menu:onMenuSelect(item)
        pump(function() return replaced and (message or Reader.instance) end)
        host.closeWeReadUI,host.showInfo=closing,info
        assert(os.rename(backup,path))
        assert(not Reader.instance and message==tr('The downloaded chapter is unavailable or could not be verified.'),
            'KOReader opened an unverified replacement after closing the earlier copy picker')
    end
    local function read_picker(owner,entry)
        pump(function()
            return not host._cached_chapter_open and not host.book_reading_context and not host.book_metadata_context
        end)
        assert(owner._shelf_popup and owner._shelf_popup.title==old_label and not Reader.instance,
            entry..' did not offer verified earlier copies')
        assert(owner._shelf_popup.subtitle==tr('Current edition unavailable. Choose a saved earlier copy.'))
        return picker(owner)
    end
    local function detail_picker(detail)
        for _,button in ipairs(detail._footer_actions) do
            if button.text==tr('▤ Read') then
                button.callback()
                return read_picker(detail,'Book details Read')
            end
        end
        error('Book details did not offer Read')
    end
    local function search_picker(menu,choice)
        assert(menu.title_bar_left_icon=='appbar.search','earlier EPUB copies did not offer a title search')
        menu.items_per_page=2
        menu:updateItems()
        local focus=math.min(#menu.item_table,4)
        assert(focus>menu.perpage)
        menu.itemnumber=focus;menu:onGotoPage(2);menu.itemnumber=nil
        local original_focus=assert(menu:getFocusItem())
        local original_entry,subtitle=original_focus.entry,menu.subtitle
        assert(original_focus.idx==focus)
        local function prompt()
            menu:onLeftButtonTap()
            local input=assert(menu._shelf_popup)
            assert(input.title==tr('Find chapter'))
            return input
        end
        local function find(query,expected)
            local input=prompt()
            input:setInputText(query)
            input.buttons[1][2].callback()
            pump(function() return not host._chapter_title_search end)
            assert(not menu._shelf_popup and #menu.item_table==expected
                and menu.subtitle==T(tr('Chapter filter: %1'),query))
        end
        find('SEPARATE retained',1)
        assert(menu.item_table[1].uid=='99' and menu.item_table[1].mandatory==T(tr('Version %1'),6))
        menu:onMenuSelect(choice);tick()
        assert(not host._cached_chapter_open and not Reader.instance,'a filtered-out EPUB row was still actionable')
        find('9',1)
        assert(menu.item_table[1].select_enabled==false and menu.item_table[1].text==tr('No matching chapters.'))
        find('99',1)
        assert(menu.item_table[1].uid=='99' and menu.item_table[1].version==6)
        local items=menu.item_table
        local input=prompt()
        input:setInputText('Abandoned search')
        input.buttons[1][3].callback()
        assert(not menu._shelf_popup and menu.item_table==items)
        prompt().buttons[1][1].callback()
        assert(menu.page==2 and menu.subtitle==subtitle and menu:getFocusItem().idx==focus
            and menu:getFocusItem().entry==original_entry,'clearing the retained copy search lost the original page or focus')
        local input_for_copy=prompt()
        input_for_copy:setInputText(choice.title)
        input_for_copy.buttons[1][2].callback()
        pump(function() return not host._chapter_title_search end)
        for index,copy in ipairs(menu.item_table) do
            if copy.path==choice.path then
                menu:onGotoPage(menu:getPageNumber(index))
                return copy
            end
        end
        error('search discarded the exact retained EPUB')
    end
    local function earlier_action(detail)
        pump(function() return not host._book_detail_cache_status end)
        assert(detail.data.status_line:find(old_label,1,true),'ordinary details omitted the earlier EPUB status')
        for _,action in ipairs(detail.data.actions) do
            if action.text==old_label then return action end
        end
        error('ordinary details did not offer the earlier EPUB picker')
    end
    local scope=assert(host.settings:get_auth_scope())
    assert(not Plan:new(host.library_db,scope,fixture.kind):read(id,function() return true end,fixture.slot))
    assert(not FS.symlinkattributes(fixture.catalog_backup))
    local saved=book(host)
    if not reopen then
        local Content=require('weread.lib.content')
        local change={}
        local function add_earlier(version,chapter)
            local older={book_id=id,bookVersion=version,title=saved.title,cache_dir=saved.cache_dir}
            local raw='<html><body><p>'..chapter.title..'</p></body></html>'
            local source=assert(require('weread.lib.position_source').capture(older,chapter,raw,'web_xhtml'))
            local _,reserved=Content.save_chapter_epub(host.settings,older,chapter,raw,{},nil,
                Identity.capture(older),source,nil,nil,true)
            assert(require('weread.lib.chapter_cache_path').publish_copy(reserved))
            Content.register_annotation_document(change,reserved.target,{chapter})
        end
        add_earlier(6,{chapterUid='99',chapterIdx=99,title='Chapter from a separate retained edition'})
        if fixture.kind=='selected' then
            add_earlier(7,{chapterUid='5',chapterIdx=5,title='A later retained chapter across a gap'})
        end
        assert(host.settings:record_download(id,saved,change))

        local view=inventory()
        local row=assert(row_for(view))
        assert(row._download_standard and row._retained_epub and not row._saved_text)
        view.on_hold(row)
        local dialog=assert(view._shelf_popup)
        assert(dialog.buttons[1][1].text==tr('Read downloaded copy'))
        for _,buttons in ipairs(dialog.buttons) do
            if buttons[1].text==old_label then buttons[1].callback();break end
        end
        local copies=picker(view)
        UI:close(copies)
        view.on_select(row)
        local detail=assert(host._book_detail_view)
        for _,action in ipairs(detail.data.actions) do if action.text==old_label then action.callback();break end end
        picker(detail)
        UI:close(detail)
        assert(not detail._shelf_popup,'closing book details left its earlier EPUB picker open')

        host:closeWeReadUI()
        host:showBookshelf()
        pump(function() return host.shelf_view end)
        local shelf=host.shelf_view
        local preference=host.settings:get('shelf')
        local previous_tap=preference.tap_to_read
        preference.tap_to_read=false
        host.settings:set('shelf',preference)
        shelf.on_select(assert(row_for(shelf)),'books')
        preference.tap_to_read=previous_tap
        host.settings:set('shelf',preference)
        pump(function() return host._book_detail_view and not host.book_metadata_context end)
        local ordinary=host._book_detail_view
        local action=earlier_action(ordinary)
        local downloaded
        for _,item in ipairs(ordinary.data.actions) do
            if item.text==tr('Downloaded chapters') then downloaded=item;break end
        end
        assert(downloaded,'ordinary details lost the current edition download')
        action.callback()
        picker(ordinary)
        UI:close(ordinary)
        action.callback()
        tick()
        assert(not ordinary._shelf_popup and not host._cached_chapter_open,
            'a closed ordinary detail could still open its earlier EPUB picker')
    end
    local hidden={}
    local function hide(path)
        if type(path)=='string' and FS.symlinkattributes(path,'mode')=='file' then
            assert(os.rename(path,path..'.hidden'))
            hidden[#hidden+1]=path
        end
    end
    hide(saved.cached_full_book);hide(saved.cached_file)
    for _,path in pairs(saved.cached_chapters or {}) do hide(path) end
    assert(#hidden>0 and Crypto.sha256_hex(read(fixture.old_path))==fixture.old_hash)
    local function restore_current()
        for _,path in ipairs(hidden) do assert(os.rename(path..'.hidden',path)) end
    end
    if os.getenv('WEREAD_TEST_RETAINED_SERVICE_UNAVAILABLE')=='1' then
        assert(reopen and host:isNetworkConnected())
        local detail=host:showBookMenu(saved)
        local menu,copy=detail_picker(detail)
        UI:close(detail)
        menu:onMenuSelect(copy);tick()
        assert(not detail._shelf_popup and not Reader.instance,'closing details retained an actionable fallback')
        restore_current()
        local latest=book(host)
        assert(latest.bookVersion==8 and same(latest.pending_upload_position,saved.pending_upload_position)
            and same(latest.last_local_position,saved.last_local_position) and latest.home_recent_at==saved.home_recent_at)
        local result=Json.decode(read(report_path))
        result.service_failure_offered_earlier_copies=true
        write(report_path,Json.encode(result))
        return
    end
    local only_old=inventory()
    local function choose(view)
        local row=assert(row_for(view),'Downloads lost the book with only retained EPUBs')
        assert(row._retained_epub and not row._download_standard and not row._saved_text)
        view.on_select(row)
        return picker(view)
    end
    if not reopen then
        only_old.on_settings()
        local filter=assert(only_old._shelf_popup)
        for _,buttons in ipairs(filter.buttons) do
            if buttons[1].text==tr('Standard downloads') then buttons[1].callback();break end
        end
        pump(function() return host.shelf_view~=only_old end)
        only_old=host.shelf_view
        assert(only_old.title:find(tr('Standard downloads'),1,true),'the saved query lost its standard-download filter')
        local menu,item=choose(only_old)
        local info,message=host.showInfo
        host.showInfo=function(_,text) message=text end
        local backup=fixture.old_path..'.original'
        assert(os.rename(fixture.old_path,backup))
        write(fixture.old_path,read(fixture.current_path..'.hidden'))
        menu:onMenuSelect(item)
        pump(function() return message~=nil end)
        assert(message==tr('The downloaded chapter is unavailable or could not be verified.') and not Reader.instance
            and only_old._shelf_popup==menu,'a changed earlier copy opened a different edition')
        host.showInfo=info
        assert(os.rename(backup,fixture.old_path))
        UI:close(menu);menu:onMenuSelect(item);tick()
        assert(not Reader.instance,'a closed copy picker could still open an EPUB')
        only_old=inventory()
        menu,item=choose(only_old)
        menu.items_per_page=2
        menu:updateItems()
        assert(#menu.item_table>menu.perpage,'the earlier copy fixture must span two pages')
        local row_page=menu:getPageNumber(item.idx)
        menu:onGotoPage(row_page)
        menu:onMenuSelect(item)
        assert(host._cached_chapter_open,'the selected earlier copy did not begin verification')
        menu:onGotoPage(row_page==1 and 2 or 1)
        menu:onGotoPage(row_page)
        assert(not host._cached_chapter_open and not Reader.instance,
            'leaving and returning to a page kept the earlier copy action alive')
        local browse=only_old:getBrowsePosition()
        late_replacement(menu,item)
        local recovered=assert(host.shelf_view,'late rejection lost the Downloads list')
        assert(recovered~=only_old and recovered._discovery_tab=='downloads'
            and recovered.title==only_old.title and same(recovered:getBrowsePosition(),browse),
            'the earlier copy refusal changed the Downloads filter or focus')
        only_old=recovered
    end
    local copies=choose(only_old)
    local retained_paths={}
    for _,copy in ipairs(copies.item_table) do retained_paths[#retained_paths+1]=copy.path end
    UI:close(copies)
    host:closeWeReadUI()
    host:showHome()
    local home=assert(host.shelf_view)
    home.on_select(assert(row_for(home)), 'books')
    copies=read_picker(home,'Home')
    UI:close(copies)
    assert(not host._book_detail_view)

    host:closeWeReadUI()
    host:showBookshelf()
    pump(function() return host.shelf_view end)
    local shelf=host.shelf_view
    local function set_filter(label)
        local previous=shelf
        previous.on_filter()
        local dialog=assert(previous._shelf_popup)
        for _,buttons in ipairs(dialog.buttons) do
            if buttons[1].text==tr(label) then buttons[1].callback();break end
        end
        pump(function() return host.shelf_view and host.shelf_view~=previous end)
        shelf=host.shelf_view
    end
    local function refresh_shelf()
        local previous=shelf
        previous.on_refresh()
        pump(function() return host.shelf_view and host.shelf_view~=previous end)
        shelf=host.shelf_view
        assert(host.shelf_filters.download=='downloaded','offline refresh cleared the download filter')
    end
    local downloaded='Only show downloaded books'
    if not reopen then
        set_filter(downloaded)
        assert(row_for(shelf) and row_for(shelf)._cached,'the downloaded filter hid a verified earlier EPUB')
        set_filter('Only show not-downloaded books')
        assert(not row_for(shelf),'the not-downloaded filter included an earlier EPUB')
        set_filter(downloaded)
        for _,path in ipairs(retained_paths) do assert(os.rename(path,path..'.filter-hidden')) end
        write(fixture.old_path,read(fixture.current_path..'.hidden'))
        refresh_shelf()
        assert(not row_for(shelf),'missing files or a replaced edition counted as a download')
        assert(os.remove(fixture.old_path))
        for _,path in ipairs(retained_paths) do assert(os.rename(path..'.filter-hidden',path)) end
        refresh_shelf()
    end
    assert(host.shelf_filters.download=='downloaded','the saved download filter was not restored')
    local book_row=assert(row_for(shelf))
    assert(book_row._cached,'earlier EPUB lost its download marker on the filtered shelf')
    local preference=host.settings:get('shelf')
    local previous_tap=preference.tap_to_read
    preference.tap_to_read=true
    host.settings:set('shelf',preference)
    shelf.on_select(book_row,'books')
    copies=read_picker(shelf,'Bookshelf direct reading')
    UI:close(copies)
    preference.tap_to_read=false
    host.settings:set('shelf',preference)
    shelf.on_select(book_row,'books')
    preference.tap_to_read=previous_tap
    host.settings:set('shelf',preference)
    pump(function() return host._book_detail_view and not host.book_metadata_context end)
    local detail=host._book_detail_view
    assert(book(host).bookVersion==8,'the stale shelf row downgraded the saved edition')
    earlier_action(detail)
    local menu,choice=detail_picker(detail)
    choice=search_picker(menu,choice)
    if not reopen then
        late_replacement(menu,choice)
        assert(host._book_detail_view and host._book_detail_view~=detail,
            'late rejection did not return to the selected book details')
        detail=host._book_detail_view
        menu,choice=detail_picker(detail)
        choice=search_picker(menu,choice)
        local original_close,original_info=host.closeWeReadUI,host.showInfo
        local account=host.settings:get('account')
        local account_key=host.library_db:accountKey()
        local switched,message
        host.closeWeReadUI=function(self,...)
            original_close(self,...)
            host.settings:set('account',{user_vid='901111'})
            assert(host.library_db:accountKey()~=account_key)
            switched=true
        end
        host.showInfo=function(_,value) message=value end
        menu:onMenuSelect(choice)
        pump(function() return switched and not host._cached_chapter_open end)
        host.closeWeReadUI,host.showInfo=original_close,original_info
        host.settings:set('account',account)
        host.settings:flush()
        assert(not Reader.instance and not message and not host._book_detail_view,
            'a different account inherited the old earlier copy action')
        detail=host:showBookMenu(saved)
        menu,choice=detail_picker(detail)
        choice=search_picker(menu,choice)
    end
    local show_info,open_file=host.showInfo,host.openFile
    local notice,dispatch
    host.showInfo=function(_,message) notice=message end
    host.openFile=function(self,path,...)
        dispatch=path
        return open_file(self,path,...)
    end
    menu:onMenuSelect(choice)
    local job=host._cached_chapter_open
    assert(job or notice or dispatch,'opening the retained EPUB did not start verification')
    pump(function() return notice or dispatch or host._cached_chapter_open~=job end)
    assert(dispatch==fixture.old_path,notice or 'verified retained copy was not opened')
    host.showInfo,host.openFile=show_info,open_file
    pump(function() return Reader.instance and Reader.instance.weread:isRetainedChapter() end)
    local opened=Reader.instance
    assert(opened.document.file==fixture.old_path and opened.document:getCurrentPage()==3
        and opened.document:isXPointerInCurrentPage(fixture.pointer)
        and Identity.read_document(opened.document,id).book_version==7)
    assert(opened.annotation.annotations[1] and opened.annotation.annotations[1].note=='Historical EPUB local note')
    restore_current()
    local chapter_ids=fixture.kind=='selected' and {'1','2','5'} or {'1','2','3'}
    local function quick_button(reader,name)
        local top=UI:getTopmostVisibleWidget()
        while top and top~=reader do UI:close(top);top=UI:getTopmostVisibleWidget() end
        local plugin=reader.weread
        assert(plugin:onShowWeReadQuickMenu())
        pump(function() return not plugin._cached_chapter_open end)
        local quick=assert(UI:getTopmostVisibleWidget())
        local button=assert(quick:getButtonById(name))
        assert(button.enabled~=false,'saved chapter order is missing from the quick menu: '..name)
        return button
    end
    local function saved_chapter_menu(reader)
        local choices=assert(reader.weread._saved_chapter_menu,'reader lost its retained chapters after deleting the task')
        assert(choices.title==tr('Read saved chapters · Earlier version') and Reader.instance==reader)
        assert(#choices.item_table==#chapter_ids,'picker included a different edition or omitted a retained chapter')
        for index,item in ipairs(choices.item_table) do
            assert(item.chapter_id==chapter_ids[index] and item.chapter.retained_stamp and not item.chapter.checkpoint)
        end
        return choices
    end
    local function reader_picker(reader)
        local chapters=quick_button(reader,'chapter_list')
        local plugin=reader.weread
        local original_info=plugin.showInfo
        local message
        plugin.showInfo=function(_,text) message=text end
        chapters.callback()
        pump(function() return plugin._saved_chapter_menu or message end)
        plugin.showInfo=original_info
        return saved_chapter_menu(reader)
    end
    local function chapter_item(choices,target)
        for _,item in ipairs(choices.item_table) do if item.chapter_id==target then return item end end
        error('the reader chapter picker omitted an available copy')
    end
    local function wait_for_chapter(target)
        pump(function()
            local active=Reader.instance
            return active and active.weread:isRetainedChapter()
                and Identity.read_document(active.document,id).book_version==7
                and require('weread.lib.chapter_cache_claim').document_single(active.document,id,target)
        end)
        return Reader.instance
    end
    local function select_chapter(choices,target)
        choices:onMenuSelect(chapter_item(choices,target))
        return wait_for_chapter(target)
    end
    local choices=reader_picker(opened)
    if not reopen then
        local document,plugin=opened.document,opened.weread
        local original_session=plugin._reader_session_gen
        choices:onMenuSelect(chapter_item(choices,uid))
        pump(function() return not plugin._cached_chapter_open end)
        assert(Reader.instance==opened and opened.document==document and plugin._reader_session_gen==original_session
            and opened.document:isXPointerInCurrentPage(fixture.pointer) and not plugin._saved_chapter_menu,
            'selecting the current earlier copy changed its reading session or page')

        local active_backup=fixture.old_path..'.active-before-replacement'
        assert(os.rename(fixture.old_path,active_backup))
        write(fixture.old_path,read(active_backup))
        choices=reader_picker(opened)
        local retained_info,changed_notice=plugin.showInfo
        plugin.showInfo=function(_,message) changed_notice=message end
        local replacement=chapter_item(choices,uid)
        choices:onMenuSelect(replacement)
        pump(function() return not plugin._cached_chapter_open end)
        plugin.showInfo=retained_info
        assert(os.rename(active_backup,fixture.old_path))
        assert(changed_notice==tr('The downloaded chapter is unavailable or could not be verified.')
            and Reader.instance==opened and opened.document==document and plugin._reader_session_gen==original_session
            and opened.document:isXPointerInCurrentPage(fixture.pointer) and choices==plugin._saved_chapter_menu
            and not replacement.text:find(tr('Current chapter')..' · ',1,true),
            'a new file at the active path was accepted as the already open earlier copy')
        choices=reader_picker(opened)
        local item=chapter_item(choices,'1')
        local path=assert(item.chapter.cached_path)
        local backup=path..'.previous'
        assert(os.rename(path,backup))
        write(path,read(fixture.current_path))
        local reader_info=plugin.showInfo
        local message
        plugin.showInfo=function(_,value) message=value end
        choices:onMenuSelect(item)
        pump(function() return message~=nil end)
        plugin.showInfo=reader_info
        assert(message==tr('The downloaded chapter is unavailable or could not be verified.')
            and Reader.instance==opened and choices==plugin._saved_chapter_menu and not item.select_enabled
            and opened.document:isXPointerInCurrentPage(fixture.pointer),'a replaced copy moved the reader')
        assert(os.rename(backup,path))
        choices=reader_picker(opened)
    end
    local first=select_chapter(choices,'1')
    local first_path=first.document.file
    local returned=select_chapter(reader_picker(first),uid)
    quick_button(returned,'previous_chapter').callback()
    local previous=wait_for_chapter('1')
    assert(previous.document.file==first_path,'previous chapter did not reuse its retained EPUB')
    local end_action=G_reader_settings:readSetting('end_document_action')
    G_reader_settings:saveSetting('end_document_action','next_file')
    assert(previous.weread:handleEndOfBook())
    returned=wait_for_chapter(uid)
    G_reader_settings:saveSetting('end_document_action',end_action)
    assert(returned.document.file==fixture.old_path and returned.document:getCurrentPage()==3
        and returned.document:isXPointerInCurrentPage(fixture.pointer))
    assert(returned.annotation.annotations[1] and returned.annotation.annotations[1].note=='Historical EPUB local note')
    quick_button(returned,'next_chapter').callback()
    if fixture.kind=='selected' then
        pump(function() return returned.weread._saved_chapter_menu end)
        choices=saved_chapter_menu(returned)
        assert(choices.subtitle==tr('Chapter unavailable offline') and returned.document:isXPointerInCurrentPage(fixture.pointer),
            'a missing adjacent chapter skipped to a later copy')
    else
        choices=reader_picker(wait_for_chapter('3'))
    end
    for _,item in ipairs(choices.item_table) do
        assert(item.chapter.position==tonumber(item.chapter_id),'saved chapter picker lost its original position')
    end
    close_reader(true)
    host=assert(require('apps/filemanager/filemanager').instance.weread)
    assert(host.library_db:getProfileState(Browse.KEY).copy_type=='standard')
    local latest=book(host)
    assert(latest.bookVersion==8 and latest.cached_chapters[uid]==fixture.current_path
        and same(latest.pending_upload_position,saved.pending_upload_position)
        and same(latest.last_local_position,saved.last_local_position)
        and latest.home_recent_at==saved.home_recent_at
        and Crypto.sha256_hex(read(fixture.catalog))==fixture.catalog_hash
        and Crypto.sha256_hex(read(fixture.current_path))==fixture.current_hash)
    local result=reopen and Json.decode(read(report_path)) or {result='PASS',only_retained_library_entry=true,
        exact_old_page_and_note=true,standard_filter=true,mixed_hold_and_details=true,changed_copy_rejected=true,
        current_edition_preserved=true,offline_reader_chapter_switch=true,other_version_filtered=true,
        replaced_reader_target_kept_page=true,original_chapter_order=true,offline_advance_at_end=true,
        missing_chapter_does_not_skip=fixture.kind=='selected' or nil,retained_home_shelf_and_details=true,
        retained_download_shelf_filter=true,retained_download_offline_refresh=true,ordinary_details_retained=true}
    if reopen then result.fresh_offline_process=true else
        result.replaced_dispatch_refused=true
        result.closed_selection_retired=true
        result.account_switch_refused=true
    end
    result.retained_chapter_search=true
    write(report_path,Json.encode(result))
end
