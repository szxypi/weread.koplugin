-- Exercise earlier EPUB copies through the actual download picker and ReaderUI.
return function(host,book,pump,tick,close_reader,evidence,setup)
    local UI=require('ui/uimanager')
    local Reader=require('apps/reader/readerui')
    local Json=require('json')
    local Content=require('weread.lib.content')
    local Identity=require('weread.lib.book_file_identity')
    local Plan=require('weread.lib.native_direct_batch_plan')
    local Crypto=require('weread.lib.crypto')
    local tr,T=require('weread.lib.plugin_util').tr,require('weread.lib.plugin_util').T
    local function read(path)
        local file=assert(io.open(path,'rb'))
        local content=assert(file:read('*a'));assert(file:close());return content
    end
    local function write(path,content)
        local file=assert(io.open(path,'wb'));assert(file:write(content));assert(file:close())
    end
    local function same(left,right)
        if type(left)~='table' or type(right)~='table' then return left==right end
        for key,value in pairs(left) do if not same(value,right[key]) then return false end end
        for key in pairs(right) do if left[key]==nil then return false end end
        return true
    end
    local input=evidence..'/checkpoint-previous-version-input.json'
    local fixture=setup or Json.decode(read(input))
    local function retained_inventory(reopen)
        local fixtures=assert(debug.getinfo(1,'S').source:match('^@(.*/)'))
        return dofile(fixtures..'retained_download_library_case.lua')(host,book,pump,tick,close_reader,evidence,fixture,reopen)
    end
    if not setup and os.getenv('WEREAD_TEST_RETAINED_LIBRARY_REOPEN')=='1' then return retained_inventory(true) end
    local id,uid=fixture.id,fixture.uid
    local function current() return true end
    local function task()
        local scope=assert(host.settings:get_auth_scope())
        return assert(Plan:new(host.library_db,scope,fixture.kind):read(id,current,fixture.slot))
    end
    local plan=task()
    local function quick_button(reader,name)
        local top=UI:getTopmostVisibleWidget()
        while top and top~=reader do UI:close(top);top=UI:getTopmostVisibleWidget() end
        assert(reader.weread:detectWeReadBook()==id and reader.weread:onShowWeReadQuickMenu())
        pump(function() return not reader.weread._cached_chapter_open end)
        local quick=assert(UI:getTopmostVisibleWidget())
        assert(type(quick.getButtonById)=='function','reader quick menu did not open')
        local button=assert(quick:getButtonById(name))
        assert(button.enabled~=false)
        return button
    end
    local function inventory()
        require('weread.ui.download_library').show(host)
        pump(function() return host.shelf_view and host.shelf_view._discovery_tab=='downloads' end)
        return host.shelf_view
    end
    local function book_row(view)
        for _,row in ipairs(view.books) do if row.bookId==id then return row end end
    end
    local function task_action(label)
        local view=inventory()
        local count_label=T(tr(plan.saved_only and 'Saved partial downloads · %1' or 'Unfinished downloads · %1'),1)
        local action
        for _,button in ipairs(view._action_buttons) do if button.text==count_label then action=button;break end end
        UI:forceRePaint();assert(action):onTapSelectButton()
        pump(function() return view._shelf_popup and view._shelf_popup.item_table end)
        local menu=view._shelf_popup
        assert(#menu.item_table==1)
        menu:onMenuSelect(menu.item_table[1])
        local dialog=assert(menu._shelf_popup)
        for _,row in ipairs(dialog.buttons) do
            if row[1].text==tr(label) then row[1].callback();return menu,dialog end
        end
        error('download task lacked '..label)
    end
    local function open_task_picker()
        local menu=task_action('Read saved chapters')
        return menu
    end
    if setup then
        local latest=book(host)
        local entry={kind=fixture.kind,book={bookId=id,title=latest.title},record=plan}
        local snapshot=read(fixture.catalog_backup)
        assert(plan.version==7 and fixture.slot)
        latest.bookVersion=8
        local catalog=assert(Content.load_catalog_cache(host.client,host.settings,latest))
        catalog[1],catalog[3]=catalog[3],catalog[1]
        local chapter
        for index,row in ipairs(catalog) do
            row.title='New edition: '..row.title
            row.chapterIdx=index
            if tostring(row.chapterUid)==uid then chapter=row end
        end
        assert(chapter)
        local body='<html><body><p>This chapter is the current synthetic edition.</p></body></html>'
        local source=assert(require('weread.lib.position_source').capture(latest,chapter,body,'web_xhtml'))
        local _,copy=Content.save_chapter_epub(host.settings,latest,chapter,body,{},nil,Identity.capture(latest),source,nil,nil,true)
        assert(require('weread.lib.chapter_cache_path').publish_copy(copy))
        latest.cached_chapters[uid]=copy.target
        Content.register_annotation_document(latest,copy.target,{chapter})
        latest.last_local_position={book_id=id,chapter_uid=uid,chapter_offset=4321}
        latest.pending_upload_position={book_id=id,chapter_uid=uid,chapter_offset=8765}
        latest.pending_upload_account=host.library_db:accountKey()
        latest.home_recent_at=1730000000
        latest.home_recent_account=host.library_db:accountKey()
        local books=host.settings:get('books',{})
        books[id]=latest
        host.settings:set('books',books);host.settings:flush()
        assert(Content.save_catalog_cache(host.client,host.settings,latest,catalog))
        assert(host.library_db:putChapters(id,catalog))
        fixture.current_path=copy.target
        fixture.current_hash=Crypto.sha256_hex(read(copy.target))
        fixture.catalog=assert(Content.catalog_cache_path(host.settings,latest))
        fixture.catalog_hash=Crypto.sha256_hex(read(fixture.catalog))
        fixture.current_first_title=catalog[1].title
        fixture.pending=latest.pending_upload_position
        fixture.revision=plan.revision
        assert(not require('weread.ui.download_recovery').cachedTargets(host,entry,current))
        local show=host.showInfo
        local info
        host.showInfo=function(_,message) info=message end
        write(fixture.catalog_backup,'damaged catalog')
        open_task_picker()
        pump(function() return info~=nil end)
        assert(info==tr('The saved download needs verification. Connect to continue.') and not Reader.instance)
        write(fixture.catalog_backup,snapshot)
        host.showInfo=show

        local current_reader
        host:openFile(fixture.current_path,function(reader) current_reader=reader end)
        pump(function()
            return current_reader and Reader.instance==current_reader
                and current_reader.weread.progress_sync.current_book_id==id
        end)
        local plugin=current_reader.weread
        local current_snapshot=assert(require('weread.lib.cached_book_search').snapshot(fixture.current_path,id,uid))
        quick_button(current_reader,'search_cached').callback()
        pump(function() return plugin._cached_book_search_owner and plugin._cached_book_search_owner.input end)
        local owner=assert(plugin._cached_book_search_owner)
        owner.input:setInputText('这是第'..uid..'章的第12段')
        owner.input.buttons[1][2].callback()
        pump(function() return owner.finished and not owner.job end)
        local hit=assert(owner.value[1],'search omitted the earlier download when a current EPUB had the same chapter ID')
        assert(#owner.value==1 and hit.chapter_uid==uid and hit.checkpoint.previous_version==7)
        local result
        for _,item in ipairs(owner.menu.item_table) do
            if item.text:find(hit.context,1,true) then result=item;break end
        end
        assert(result and result.text:find(tr('Earlier version'),1,true))
        UI:forceRePaint()
        current_reader:saveSettings()
        plugin:onFlushSettings()
        local current_state=book(plugin)
        local current_position=assert(current_state.last_local_position)
        local current_pointer=assert(current_reader.doc_settings:readSetting('last_xpointer'))
        fixture.home_recent=current_state.home_recent_at
        assert(same(current_state.pending_upload_position,fixture.pending))
        owner.menu:onMenuSelect(result)
        pump(function()
            local reader=Reader.instance
            local sync=reader and reader.weread and reader.weread.progress_sync
            local position=sync and sync:current_source_target()
            return reader~=current_reader and position and position.chapter_uid==uid and position.chapter_offset==hit.offset
        end)
        local reader=Reader.instance
        assert(reader.weread:isRetainedChapter() and Identity.read_document(reader.document,id).book_version==7
            and reader.document:isXPointerInCurrentPage(reader.weread.progress_sync.source_anchor.xpointer))
        -- The current reader normally checkpoints on close. Its saved page
        -- and position must still describe the current edition after the jump.
        local after_jump=book(reader.weread)
        fixture.latest_position=assert(after_jump.last_local_position)
        local saved_source=fixture.latest_position.source_position
        assert(require('weread.lib.progress_readback').same_wire_position(current_position,fixture.latest_position),
            'the jump changed the current progress coordinates')
        assert(not saved_source or saved_source.book_version==8 and saved_source.raw_sha256==current_snapshot.record.raw_sha256,
            'the jump stored a source position for the wrong edition')
        assert(current_reader.doc_settings:readSetting('last_xpointer')==current_pointer,
            'the jump changed the current native page')
        assert(same(after_jump.pending_upload_position,fixture.pending) and after_jump.home_recent_at==fixture.home_recent,
            'the jump changed current reading recency or pending sync')
        fixture.search_path=reader.document.file
        close_reader(true)
        host=assert(require('apps/filemanager/filemanager').instance.weread)
        setup.check_offline()
        local preferences=host.settings:get('sync')
        preferences.pull_on_open=true
        host.settings:set('sync',preferences);host.settings:flush()
    end
    local regular_view=inventory()
    local regular=book_row(regular_view)
    assert(regular and regular._download_standard and regular._saved_text_plan==plan.revision,
        'both the current EPUB and earlier saved chapters must remain available')
    regular_view.on_hold(regular)
    local mixed=assert(regular_view._shelf_popup)
    assert(mixed.buttons[1][1].text==tr('Read downloaded copy'),'earlier saved text displaced the current EPUB action')
    local earlier
    for _,buttons in ipairs(mixed.buttons) do
        if buttons[1].text==tr('Read saved chapters · Earlier version') then earlier=buttons[1] end
    end
    assert(earlier,'the mixed download did not offer the earlier chapters').callback()
    pump(function()
        local picker=regular_view._shelf_popup
        return picker and picker.title==tr('Read saved chapters · Earlier version')
    end)
    UI:close(regular_view._shelf_popup)
    assert(host.shelf_view==regular_view and not Reader.instance)
    local hidden={}
    local current_book=book(host)
    local fs=require('libs/libkoreader-lfs')
    local function hide(path)
        if type(path)=='string' and fs.attributes(path,'mode')=='file' then
            assert(os.rename(path,path..'.hidden'))
            hidden[#hidden+1]=path
        end
    end
    hide(current_book.cached_full_book)
    hide(current_book.cached_file)
    for _,path in pairs(current_book.cached_chapters) do hide(path) end
    assert(#hidden>0)
    if setup then
        local catalog=read(fixture.catalog_backup)
        write(fixture.catalog_backup,'damaged catalog')
        local remaining=assert(book_row(inventory()),'a damaged task hid the independently retained EPUB')
        assert(not remaining._saved_text and remaining._retained_epub,
            'the inventory offered an earlier task with a damaged catalog')
        write(fixture.catalog_backup,catalog)
    end
    local function open_picker()
        local view=inventory()
        local download=assert(book_row(view),'the inventory did not offer the verified earlier partial download')
        assert(download._saved_text and not download._download_standard and not download._download_eink)
        view.on_search()
        local search=assert(view._shelf_popup)
        local query=setup and download.title or id
        local same_query=search:getInputText()==query
        search:setInputText(query)
        search.buttons[1][2].callback()
        if not same_query then pump(function() return host.shelf_view~=view end) end
        local menu=host.shelf_view
        assert(#menu.books==1 and menu.books[1].bookId==id,'offline search did not find the earlier partial download')
        if setup then
            menu.on_select(menu.books[1])
        else
            menu.on_hold(menu.books[1])
            local action=assert(menu._shelf_popup).buttons[1][1]
            assert(action.text==tr('Downloaded chapters'))
            action.callback()
        end
        pump(function()
            local picker=menu._shelf_popup
            return picker and picker.title==tr('Read saved chapters · Earlier version')
        end)
        local picker=menu._shelf_popup
        assert(picker.subtitle==tr('Reading position is saved for this copy.') and #picker.item_table==3)
        for _,item in ipairs(picker.item_table) do
            if item.uid==uid then
                picker:onGotoPage(picker:getPageNumber(item.row))
                return picker,item
            end
        end
        error('the earlier picker lost the saved chapter')
    end
    local picker,row=open_picker()
    if setup then
        picker.items_per_page=2
        picker:updateItems()
        assert(#picker.item_table>picker.perpage)
        local page=picker:getPageNumber(row.row)
        picker:onGotoPage(page)
        picker:onMenuSelect(row)
        assert(host._cached_chapter_open,'earlier chapter verification did not start')
        picker:onGotoPage(page==1 and 2 or 1)
        picker:onGotoPage(page)
        assert(not Reader.instance and not host._cached_chapter_open,'leaving a page kept its earlier chapter selection alive')
    end
    for _,changed in ipairs(setup and {'catalog','plan'} or {}) do
        local close_ui,show_info=host.closeWeReadUI,host.showInfo
        local catalog,notice=fixture.catalog_backup
        local original=catalog..'.dispatch-original'
        local replaced=false
        function host:closeWeReadUI()
            close_ui(self)
            if replaced then return end
            if changed=='catalog' then
                assert(os.rename(catalog,original))
                write(catalog,read(original))
            else
                local scope=assert(self.settings:get_auth_scope())
                local store=Plan:new(self.library_db,scope,fixture.kind)
                assert(store:setSavedOnly(id,plan,not plan.saved_only,current))
            end
            replaced=true
        end
        function host:showInfo(message) notice=message end
        picker:onMenuSelect(row)
        pump(function() return Reader.instance or replaced and notice end)
        host.closeWeReadUI,host.showInfo=close_ui,show_info
        assert(replaced and not Reader.instance,'the earlier chapter opened after its '..changed..' was replaced')
        if changed=='catalog' then
            assert(os.rename(original,catalog))
        else
            local key=(fixture.kind=='selected' and 'standard_selected_v1:' or 'standard_full_v1:')..id..':'..fixture.slot
            assert(host.library_db:compareProfileState(key,task(),plan))
        end
        assert(task().revision==fixture.revision and same(book(host).pending_upload_position,fixture.pending))
        picker,row=open_picker()
    end
    picker:onMenuSelect(row)
    pump(function() return Reader.instance and Reader.instance.weread:isRetainedChapter() end)
    for _,path in ipairs(hidden) do assert(os.rename(path..'.hidden',path)) end
    local reader=Reader.instance
    local plugin,document=reader.weread,reader.document
    local function preserved()
        local latest=book(plugin)
        assert(latest.bookVersion==8 and latest.cached_chapters[uid]==fixture.current_path
            and Crypto.sha256_hex(read(fixture.current_path))==fixture.current_hash
            and Crypto.sha256_hex(read(fixture.catalog))==fixture.catalog_hash
            and same(latest.last_local_position,fixture.latest_position)
            and same(latest.pending_upload_position,fixture.pending)
            and latest.home_recent_at==fixture.home_recent,'earlier copy changed current reading state')
        assert(task().revision==fixture.revision)
        assert(plugin.library_db:getChapters(id)[1].title==fixture.current_first_title)
    end
    assert(document.file~=fixture.current_path and Identity.read_document(document,id).book_version==7)
    assert(document.file==fixture.search_path,'the saved chapter did not reuse the verified search copy')
    assert(document:getDocumentFileContent('OEBPS/text/chapter.xhtml'):find('current synthetic edition',1,true)==nil)
    if setup then
        assert(reader.document:getPageCount()>2)
        reader.rolling:onGotoPage(3)
        tick()
        fixture.old_path=document.file
        fixture.old_hash=Crypto.sha256_hex(read(document.file))
        fixture.pointer=document:getXPointer()
        local last=assert(document:getNextVisibleChar(fixture.pointer))
        reader.annotation:addItem{page=fixture.pointer,pos0=fixture.pointer,pos1=last,drawer='underscore',
            text='Historical EPUB local selection',note='Historical EPUB local note',datetime='2026-11-29 12:00:00'}
        reader.annotation:onSaveSettings()
        local Claims=require('weread.lib.chapter_cache_claim')
        local function wait_earlier(before,target)
            pump(function()
                local next_reader=Reader.instance
                return next_reader and next_reader~=before and next_reader.weread:isRetainedChapter()
                    and Identity.read_document(next_reader.document,id).book_version==7
                    and Claims.document_single(next_reader.document,id,target)
            end)
            return Reader.instance
        end
        local function saved_choices(from,ids)
            pump(function() return from.weread._saved_chapter_menu end)
            local choices=from.weread._saved_chapter_menu
            assert(Reader.instance==from and choices.title==tr('Read saved chapters · Earlier version'))
            assert(#choices.item_table==#ids)
            for i,target in ipairs(ids) do assert(choices.item_table[i].chapter_id==target) end
            return choices
        end
        -- The current catalog's predecessor is chapter 3. The earlier EPUB
        -- still leads to its real predecessor, chapter 1.
        local open_regular=plugin.openReaderChapter
        plugin.openReaderChapter=function() error('earlier chapter navigation used the current edition') end
        quick_button(reader,'previous_chapter').callback()
        local first=wait_earlier(reader,'1')
        local first_path=first.document.file
        fixture.first_path=first_path
        plugin.openReaderChapter=open_regular
        local end_action=G_reader_settings:readSetting('end_document_action')
        G_reader_settings:saveSetting('end_document_action','next_file')
        assert(first.weread:handleEndOfBook())
        local again=wait_earlier(first,uid)
        G_reader_settings:saveSetting('end_document_action',end_action)
        assert(again.document.file==fixture.old_path and again.document:isXPointerInCurrentPage(fixture.pointer))
        assert(again.annotation.annotations[1] and again.annotation.annotations[1].note=='Historical EPUB local note')
        local Recovery=require('weread.ui.download_recovery')
        local entry={kind=fixture.kind,book={bookId=id,title=book(again.weread).title},record=plan}
        local old=assert(Recovery.cachedTargets(again.weread,entry,current,true))
        local workspace=assert(Recovery.checkpointWorkspace(again.weread,entry,old))
        local body
        for index,chapter in ipairs(old.chapters) do
            if chapter.chapterUid=='1' then body=Content.full_download_chapter_path(workspace,chapter,index);break end
        end
        assert(body and os.rename(body,body..'.hidden'))
        quick_button(again,'previous_chapter').callback()
        local from_copy=wait_earlier(again,'1')
        assert(from_copy.document.file==first_path,'adjacent chapter did not reuse its retained EPUB')
        assert(os.rename(body..'.hidden',body))
        quick_button(from_copy,'next_chapter').callback()
        again=wait_earlier(from_copy,uid)
        assert(again.document.file==fixture.old_path and again.document:isXPointerInCurrentPage(fixture.pointer))
        quick_button(again,'next_chapter').callback()
        local choices,from
        if fixture.kind=='selected' then
            -- The old selection saved chapter 5, but its next chapter is 3.
            -- Missing chapters must not be skipped implicitly.
            from=again
            choices=saved_choices(from,{'1','2','5'})
            assert(choices.item_table[3].chapter.checkpoint,'a staged-only chapter was lost from the mixed list')
        else
            from=wait_earlier(again,'3')
            quick_button(from,'next_chapter').callback()
            choices=saved_choices(from,{'1','2','3'})
        end
        choices:onMenuSelect(choices.item_table[2])
        if fixture.kind=='selected' then
            pump(function() return not from.weread._saved_chapter_menu end)
            assert(Reader.instance==from,'choosing the current retained chapter reopened the reader')
            reader=from
        else reader=wait_earlier(from,uid) end
        plugin,document=reader.weread,reader.document
        assert(document.file==fixture.old_path and document:isXPointerInCurrentPage(fixture.pointer))
        assert(reader.annotation.annotations[1] and reader.annotation.annotations[1].note=='Historical EPUB local note')
        local expected=fixture.kind=='selected' and {'1','2','5'} or {'1','2','3'}
        quick_button(reader,'chapter_list').callback()
        UI:close(saved_choices(reader,expected))

        local stale=quick_button(reader,'next_chapter')
        local snapshot=read(fixture.catalog_backup)
        write(fixture.catalog_backup,'damaged catalog')
        stale.callback()
        local manual=saved_choices(reader,fixture.kind=='selected' and {'1','2'} or {'1','2','3'})
        assert(manual.subtitle==tr('Chapter order is unavailable offline') and document:isXPointerInCurrentPage(fixture.pointer),
            'an invalid earlier catalog moved the reader or reused its order')
        for _,item in ipairs(manual.item_table) do assert(item.chapter.retained_stamp and not item.chapter.checkpoint) end
        UI:close(manual)
        write(fixture.catalog_backup,snapshot)
        setup.check_offline()
        setup.reconnect()
        plugin:onNetworkConnected()
        assert(not plugin.progress_sync:sync_now())
        setup.disconnect()
    else
        assert(document.file==fixture.old_path and Crypto.sha256_hex(read(document.file))==fixture.old_hash)
        assert(document:isXPointerInCurrentPage(fixture.pointer) and document:getCurrentPage()==3)
        assert(reader.annotation.annotations[1] and reader.annotation.annotations[1].note=='Historical EPUB local note')
    end
    preserved()
    close_reader(true)
    host=assert(require('apps/filemanager/filemanager').instance.weread)
    preserved()
    if setup then
        setup.check_offline()
        fixture.check_offline,fixture.reconnect,fixture.disconnect=nil,nil,nil
        write(input,Json.encode(fixture))
    else
        local search_retained=os.getenv('WEREAD_TEST_RETAINED_DOWNLOAD_SEARCH')=='1'
        local browse_retained=os.getenv('WEREAD_TEST_RETAINED_DOWNLOAD_LIBRARY')=='1'
        if search_retained or browse_retained then
            local discard='Delete unfinished download'
            local discard_menu,actions=task_action(discard)
            pump(function() return discard_menu._shelf_popup and discard_menu._shelf_popup~=actions end)
            local confirmation=discard_menu._shelf_popup
            assert(confirmation.ok_text==tr(discard))
            local discard_view=host.shelf_view
            confirmation.ok_callback()
            pump(function() return host.shelf_view~=discard_view and host.shelf_view._discovery_tab=='downloads' end)
            local scope=assert(host.settings:get_auth_scope())
            assert(not Plan:new(host.library_db,scope,fixture.kind):read(id,current,fixture.slot))
            assert(not fs.symlinkattributes(fixture.catalog_backup) and Crypto.sha256_hex(read(fixture.old_path))==fixture.old_hash)
        end
        if search_retained then
            host:openFile(fixture.current_path)
            pump(function() return Reader.instance and Reader.instance.document.file==fixture.current_path end)
            local current_reader=Reader.instance
            local current_plugin=current_reader.weread
            current_reader:saveSettings()
            current_plugin:onFlushSettings()
            local before_search=book(current_plugin)
            local current_pointer=assert(current_reader.doc_settings:readSetting('last_xpointer'))
            quick_button(current_reader,'search_cached').callback()
            pump(function() return current_plugin._cached_book_search_owner and current_plugin._cached_book_search_owner.input end)
            local owner=current_plugin._cached_book_search_owner
            owner.input:setInputText('这是第'..uid..'章的第12段')
            owner.input.buttons[1][2].callback()
            pump(function() return owner.finished and not owner.job end)
            local hit=assert(owner.value[1],'search lost the retained chapter after its task was discarded')
            assert(#owner.value==1 and hit.chapter_uid==uid and not hit.checkpoint
                and hit.retained.path==fixture.old_path and hit.retained.version==7)
            local result
            for _,item in ipairs(owner.menu.item_table) do
                if item.text:find(hit.context,1,true) then result=item;break end
            end
            assert(result and result.text:find(tr('Earlier version'),1,true))

            local message
            local show_info=current_plugin.showInfo
            current_plugin.showInfo=function(_,text) message=text end
            local backup=fixture.old_path..'.backup'
            assert(os.rename(fixture.old_path,backup))
            write(fixture.old_path,read(fixture.current_path))
            owner.menu:onMenuSelect(result)
            pump(function() return message~=nil end)
            assert(message==tr('Could not locate this downloaded search result. The cached chapter may have changed.')
                and Reader.instance==current_reader and current_reader.document:isXPointerInCurrentPage(current_pointer),
                'replacing the retained EPUB moved the reader')
            current_plugin.showInfo=show_info
            assert(os.rename(backup,fixture.old_path))

            owner.menu:onMenuSelect(result)
            pump(function()
                local target=Reader.instance
                local sync=target and target.weread.progress_sync
                local position=sync and sync:current_source_target()
                return target~=current_reader and position and position.chapter_uid==uid and position.chapter_offset==hit.offset
            end)
            local target=Reader.instance
            assert(target.document.file==fixture.old_path and target.weread:isRetainedChapter()
                and Identity.read_document(target.document,id).book_version==7)
            assert(target.annotation.annotations[1] and target.annotation.annotations[1].note=='Historical EPUB local note')
            local function search_earlier(keyword)
                quick_button(target,'search_cached').callback()
                local earlier_plugin=target.weread
                pump(function() return earlier_plugin._cached_book_search_owner and earlier_plugin._cached_book_search_owner.input end)
                local scoped_search=earlier_plugin._cached_book_search_owner
                scoped_search.input:setInputText(keyword)
                scoped_search.input.buttons[1][2].callback()
                pump(function() return scoped_search.finished and not scoped_search.job end)
                return scoped_search
            end
            local newer=search_earlier('current synthetic edition')
            assert(#newer.value==0,'downloaded search from an earlier EPUB found text in the newer edition')
            local saved=search_earlier('这是第'..uid..'章的第12段')
            assert(#saved.value==1 and saved.value[1].retained.version==7
                and saved.value[1].retained.path==fixture.old_path,'the earlier edition search missed the original EPUB')
            for _,item in ipairs(saved.menu.item_table) do
                assert(item.text~=tr('Fetch chapter list for this search')
                    and item.text~=tr('Download full book and search again'),'earlier edition offered to change editions')
            end
            if browse_retained then target.rolling:onGotoPage(3);tick() end
            close_reader(true)
            host=assert(require('apps/filemanager/filemanager').instance.weread)
            local latest=book(host)
            assert(latest.bookVersion==8 and latest.cached_chapters[uid]==fixture.current_path
                and same(latest.pending_upload_position,fixture.pending)
                and Crypto.sha256_hex(read(fixture.catalog))==fixture.catalog_hash
                and Crypto.sha256_hex(read(fixture.current_path))==fixture.current_hash
                and latest.home_recent_at==before_search.home_recent_at
                and require('weread.lib.progress_readback').same_wire_position(
                    before_search.last_local_position,latest.last_local_position)
                and current_reader.doc_settings:readSetting('last_xpointer')==current_pointer)
            -- A catalog update can leave the older EPUB in both cache mappings.
            local before=book(host)
            local function map_copy(path,cached_file,first_copy)
                local records=host.settings:get('books',{})
                local selected=assert(records[id])
                selected.cached_chapters[uid],selected.cached_file=path,cached_file
                selected.cached_chapters['1']=first_copy
                host.settings:set('books',records);host.settings:flush()
            end
            map_copy(fixture.old_path,fixture.old_path,fixture.first_path)
            local mapped_reader
            host:openFile(fixture.old_path,function(opened) mapped_reader=opened end)
            pump(function() return mapped_reader and Reader.instance==mapped_reader end)
            local mapped=mapped_reader.weread
            assert(mapped:isRetainedChapter() and Identity.read_document(mapped_reader.document,id).book_version==7,
                'opening an older mapped EPUB initialized ordinary reading state')
            assert(mapped_reader.document:getPageCount()>2)
            local page=mapped_reader.document:getCurrentPage()
            mapped_reader.rolling:onGotoPage(page==3 and 2 or 3);tick()
            local Location=require('weread.lib.native_account_location')
            Location.schedule_checkpoint(mapped)
            local checkpoint=assert(mapped._native_account_location.checkpoint_task)
            UI:unschedule(checkpoint);checkpoint()
            local location=assert(mapped_reader.doc_settings:readSetting('weread_account_locations'))
            local pointer=assert(location.entries[mapped.library_db:accountKey()]).xpointer
            assert(mapped_reader.document:isXPointerInCurrentPage(pointer),'the still-mapped older EPUB lost its copy-local page')

            quick_button(mapped_reader,'search_cached').callback()
            pump(function() return mapped._cached_book_search_owner and mapped._cached_book_search_owner.input end)
            local mapped_search=mapped._cached_book_search_owner
            mapped_search.input:setInputText('这是第'..uid..'章的第12段')
            mapped_search.input.buttons[1][2].callback()
            pump(function() return mapped_search.finished and not mapped_search.job end)
            local mapped_hit=assert(mapped_search.value[1],'earlier-edition search missed the still-mapped older EPUB')
            assert(#mapped_search.value==1 and mapped_hit.retained.path==fixture.old_path and mapped_hit.retained.version==7)
            local mapped_item
            for _,item in ipairs(mapped_search.menu.item_table) do
                if item.text:find(mapped_hit.context,1,true) then mapped_item=item;break end
            end
            mapped_search.menu:onMenuSelect(assert(mapped_item))
            pump(function()
                local active=Reader.instance
                local progress=active and active.weread.progress_sync
                local position=progress and progress:current_source_target()
                return active and active.document.file==fixture.old_path and position
                    and position.chapter_uid==uid and position.chapter_offset==mapped_hit.offset
            end)
            Reader.instance.rolling:onGotoPage(page);tick()

            quick_button(mapped_reader,'chapter_list').callback()
            pump(function() return mapped._saved_chapter_menu end)
            local mapped_choices=assert(mapped._saved_chapter_menu)
            local mapped_first
            for _,item in ipairs(mapped_choices.item_table) do
                if item.chapter_id=='1' then mapped_first=item end
            end
            assert(mapped_first and mapped_first.chapter.cached_path==fixture.first_path,
                'the old edition picker omitted an available chapter still in the cache mapping')
            mapped_choices:onMenuSelect(mapped_first)
            pump(function() return Reader.instance and Reader.instance.document.file==fixture.first_path end)
            local mapped_first_reader=Reader.instance
            assert(mapped_first_reader.weread:isRetainedChapter())
            quick_button(mapped_first_reader,'next_chapter').callback()
            pump(function() return Reader.instance and Reader.instance.document.file==fixture.old_path end)
            close_reader(true)
            host=assert(require('apps/filemanager/filemanager').instance.weread)
            local after_mapped=book(host)
            assert(same(after_mapped.last_local_position,before.last_local_position)
                and same(after_mapped.pending_upload_position,before.pending_upload_position)
                and after_mapped.home_recent_at==before.home_recent_at,
                'reading a still-mapped older EPUB changed the current edition position or recency')
            map_copy(fixture.current_path,before.cached_file,before.cached_chapters['1'])
            write(evidence..'/retained-download-search-result.json',Json.encode({result='PASS',
                discarded_task=true,earlier_source_search=true,exact_epub_and_note=true,current_edition_preserved=true,
                replaced_target_kept_current_page=true,search_limited_to_open_edition=true,
                mapped_earlier_page_and_search_isolated=true,mapped_earlier_picker_and_adjacent=true}))
        end
        if browse_retained then retained_inventory() end
        write(evidence..'/checkpoint-previous-version-result.json',Json.encode({
            result='PASS',earlier_epub=true,current_edition_preserved=true,native_page_and_note_restored=true,
            offline_download_search=true,download_hold_action=true,offline_earlier_source_search=true,
            offline_earlier_navigation=true,replaced_catalog_refused=true,replaced_plan_refused=true,stale_page_refused=true,
        }))
    end
end
