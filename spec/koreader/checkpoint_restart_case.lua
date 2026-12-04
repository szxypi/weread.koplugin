-- A fresh offline KOReader process must restore the last text from a paused job.
return function(host,book,pump,tick,close_reader,evidence)
    local Reader=require('apps/reader/readerui')
    local Json=require('json')
    local Access=require('weread.lib.read_access')
    local Resume=require('weread.ui.read_resume')
    local lfs=require('libs/libkoreader-lfs')
    local UI=require('ui/uimanager')
    local function read(path)
        local file=assert(io.open(path,'rb'))
        local bytes=assert(file:read('*a'));assert(file:close());return bytes
    end
    local function write(path,bytes)
        local file=assert(io.open(path,'wb'));assert(file:write(bytes));assert(file:close())
    end
    local fixture=Json.decode(read(evidence..'/checkpoint-restart-input.json'))
    local id,expected=fixture.book_id,fixture.position
    local scope=assert(host.settings:get_auth_scope())
    local store=require('weread.lib.native_direct_batch_plan'):new(host.library_db,scope,
        fixture.selected and 'selected' or 'standard')
    local function current() return true end
    local saved=assert(store:read(id,current,fixture.slot))
    assert(saved.revision==fixture.revision and saved.saved_only)
    assert(Resume.same_position(expected,Resume.from_book(book(host),host.library_db:accountKey())))
    assert(not lfs.symlinkattributes(fixture.path),'the original package is still available')
    local interrupted=fixture.interrupted_publish
    if interrupted then
        local Crypto=require('weread.lib.crypto')
        local style=assert(require('weread.lib.content').load_full_download_css({path=interrupted.workspace,
            offline_version=saved.version,checkpoint_scope=fixture.slot}))
        assert(Crypto.sha256_hex(style)==interrupted.style_hash and Crypto.sha256_hex(read(fixture.body))==interrupted.chapter_hash,
            'a fresh process lost the content saved before the interruption')
    end
    local receipt=read(fixture.target_receipt)
    local checked_order=false
    local checked_full_catalog=false
    local function chapter_list(detail)
        local tr=require('weread.lib.plugin_util').tr
        for _,button in ipairs(detail._footer_actions) do
            if button.text==tr('☷ Chapter list') then button.callback();return end
        end
        error('missing chapter list action')
    end
    local function check_catalog_order(menu)
        if not fixture.catalog_positions then return end
        local previous=0
        assert(#menu.item_table>=2,'the empty shared catalog hid saved chapters')
        for _,item in ipairs(menu.item_table) do
            local position=assert(fixture.catalog_positions[item.chapter_id])
            assert(item.chapter.position==position and position>previous,
                'offline chapters lost the positions from the saved catalog')
            previous=position
        end
        local Content=require('weread.lib.content')
        assert(not host.library_db:getChapters(id)
            and not lfs.symlinkattributes(Content.catalog_cache_path(host.settings,book(host))),
            'browsing offline replaced the regular catalog')
        checked_order=true
    end
    if fixture.catalog_positions then
        local tr=require('weread.lib.plugin_util').tr
        local detail=assert(host:showBookMenu(book(host)))
        chapter_list(detail)
        assert(host._catalog_request and not host._chapter_list_view)
        detail:onClose()
        assert(not host._catalog_request and not host._chapter_list_view,'closing details left a pending saved catalog')
        detail=assert(host:showBookMenu(book(host)))
        chapter_list(detail)
        pump(function() return host._chapter_list_view~=nil end)
        local view=host._chapter_list_view
        assert(view.subtitle==tr('Chapter list from saved download') and #view.chapters==6
            and #view._toolbar_buttons==2 and view.on_search and view.on_refresh)
        local saved_chapter,missing
        for index,row in ipairs(view.chapters) do
            local uid=tostring(row.source.chapterUid)
            assert(index==fixture.catalog_positions[uid],'the recovered full catalog lost its original order')
            if uid==expected.chapter_uid then saved_chapter=row end
            if index==6 then missing=row end
        end
        assert(saved_chapter and saved_chapter.status==tr('Saved text') and missing.status~=tr('Saved text'))
        local notice,show= nil,host.showInfo
        host.showInfo=function(_,why) notice=why end
        view.on_select(missing.source)
        pump(function() return notice~=nil end)
        host.showInfo=show
        assert(not Reader.instance and host._chapter_list_view==view
            and notice==tr('This chapter is not saved on this device. Connect to download it.'))
        assert(Resume.same_position(expected,Resume.from_book(book(host),host.library_db:accountKey())))
        host:closeWeReadUI()
        checked_full_catalog=true
    end
    if not fixture.selected then
        local Downloads=require('weread.ui.download_library')
        local function inventory(open)
            if open then open() else Downloads.show(host) end
            pump(function() return host.shelf_view and host.shelf_view._discovery_tab=='downloads' end)
            local view=host.shelf_view
            for _,row in ipairs(view.books) do if row.bookId==id then return view,row end end
            return view
        end
        local originals={}
        for _,path in ipairs(fixture.bodies) do
            originals[path]=read(path)
            write(path,originals[path]..'<!-- invalid saved text -->')
        end
        local _,damaged=inventory()
        assert(not damaged,'a damaged checkpoint was shown as readable')
        for path,original in pairs(originals) do write(path,original) end
        local tr=require('weread.lib.plugin_util').tr
        local view,row=inventory(function()
            host:showBookshelf(true)
            local shelf=assert(host.shelf_view)
            shelf:showOptions()
            for _,buttons in ipairs(assert(shelf._shelf_popup).buttons) do
                if buttons[1].text==tr('Downloaded books') then buttons[1].callback();return end
            end
            error('the bookshelf does not offer the offline inventory')
        end)
        assert(row and row._saved_text and not row._cached and not row._download_standard,
            'the inventory did not show the readable checkpoint as partial text')
        view.on_settings()
        local filter=assert(view._shelf_popup)
        for _,buttons in ipairs(filter.buttons) do
            if buttons[1].text==tr('Partial saved text') then buttons[1].callback();break end
        end
        pump(function() return host.shelf_view~=view and host.shelf_view.title==tr('Partial saved text') end)
        view=host.shelf_view
        assert(#view.books==1 and view.books[1].bookId==id and not host._download_library_job)
        view.on_select(view.books[1])
        pump(function() return host._saved_chapter_menu~=nil end)
        local menu=host._saved_chapter_menu
        check_catalog_order(menu)
        local offered=false
        for _,item in ipairs(menu.item_table) do
            if item.chapter_id==expected.chapter_uid and item.select_enabled then offered=true end
        end
        assert(offered and not Reader.instance,'partial text did not open the offline chapter picker')
        host:closeWeReadUI()
    end
    assert(host:openCachedHome())
    pump(function() return host.shelf_view and host.shelf_view._discovery_tab=='home' end)
    local function home_item()
        for _,row in ipairs(host.shelf_view.books) do
            if Access.display_book_id(row.bookId or row.book_id)==id then return row end
        end
    end
    local selected=home_item()
    assert(selected and (not not selected._cached)==fixture.selected,'home did not show the recent reading item')
    if fixture.selected then
        local original=read(fixture.body)
        write(fixture.body,original..'<!-- invalid saved text -->')
        host.shelf_view.on_select(selected,'books')
        pump(function() return host._saved_chapter_menu~=nil end)
        local menu=host._saved_chapter_menu
        check_catalog_order(menu)
        assert(#menu.item_table>0 and menu.item_table[1].select_enabled,'no alternative saved chapter was offered')
        for _,item in ipairs(menu.item_table) do
            assert(item.chapter_id~=expected.chapter_uid,'the damaged chapter was offered as downloaded')
        end
        assert(not Reader.instance and Resume.same_position(expected,Resume.from_book(book(host),host.library_db:accountKey())),
            'damaged saved text opened a different chapter')
        UI:close(menu)
        UI:close(assert(host._book_detail_view))
        write(fixture.body,original)
        tick()
        selected=assert(home_item())
    end
    -- Replace the exact package produced by the worker after the real plugin
    -- menus have closed. KOReader must never receive the substitute inode.
    local open_file,close_ui,show_info=host.openFile,host.closeWeReadUI,host.showInfo
    local target,original,notice
    function host:openFile(path,...)
        target=path
        return open_file(self,path,...)
    end
    function host:closeWeReadUI()
        close_ui(self)
        if not target or original then return end
        original=target..'.dispatch-original'
        assert(os.rename(target,original))
        write(target,read(original))
    end
    function host:showInfo(message) notice=message end
    host.shelf_view.on_select(selected,'books')
    pump(function() return Reader.instance or original and notice end)
    host.openFile,host.closeWeReadUI,host.showInfo=open_file,close_ui,show_info
    assert(original and not Reader.instance,'the replacement checkpoint EPUB reached the reader')
    assert(not host._read_resume_token and Resume.same_position(expected,Resume.from_book(book(host),
        host.library_db:accountKey())) and assert(store:read(id,current,fixture.slot)).revision==fixture.revision,
        'refusing a replacement changed the saved reading position or task')
    assert(os.remove(target) and os.remove(original))
    assert(host:openCachedHome())
    pump(function() return host.shelf_view and host.shelf_view._discovery_tab=='home' end)
    host.shelf_view.on_select(assert(home_item()),'books')
    pump(function()
        local reader=Reader.instance
        local sync=reader and reader.weread and reader.weread.progress_sync
        local held=sync and sync:current_source_target()
        return held and held.chapter_uid==expected.chapter_uid and held.chapter_offset==expected.chapter_offset
            and held.raw_sha256==expected.raw_sha256 and not reader.weread._read_resume_active
    end)
    local reader=Reader.instance
    local plugin=reader.weread
    assert(reader.document.file~=fixture.path and reader.document.file==book(plugin).cached_chapters[expected.chapter_uid])
    assert(reader.document:isXPointerInCurrentPage(assert(plugin.progress_sync.source_anchor).xpointer))
    assert(plugin.progress_sync:current_source_target().file_id==expected.file_id,'test did not recreate the same source package')
    assert(not plugin.progress_sync.verified and read(fixture.target_receipt)==receipt
        and assert(store:read(id,current,fixture.slot)).revision==fixture.revision)
    close_reader()
    if fixture.catalog_positions and not fixture.selected then
        host=assert(require('apps/filemanager/filemanager').instance.weread)
        local Content=require('weread.lib.content')
        assert(host.library_db:putChapters(id,{}) and os.remove(Content.catalog_cache_path(host.settings,book(host))))
        chapter_list(assert(host:showBookMenu(book(host))))
        pump(function() return host._chapter_list_view~=nil end)
        local view=host._chapter_list_view
        local chapter=assert(view.chapters[1].source)
        assert(tostring(chapter.chapterUid)~=expected.chapter_uid)
        view.on_select(chapter)
        pump(function()
            local opened=Reader.instance
            return opened and opened.document and require('weread.lib.position_source').read_document(
                opened.document,id,chapter.chapterUid)
        end)
        close_reader()
    end
    if fixture.kept_download then
        host=assert(require('apps/filemanager/filemanager').instance.weread)
        local kept=fixture.kept_download
        assert(not store:read(id,current,kept.discarded_slot) and book(host).cached_chapters[kept.uid]==kept.path)
        assert(require('weread.lib.crypto').sha256_hex(read(kept.path))==kept.sha256)
        host:openFile(kept.path)
        pump(function() return Reader.instance and Reader.instance.weread.progress_sync.current_book_id==id end)
        local opened=Reader.instance
        assert(opened.document.file==kept.path and opened.document:isXPointerInCurrentPage(kept.point))
        assert(opened.annotation.annotations[1] and opened.annotation.annotations[1].note==kept.note)
        close_reader()
    end
    write(evidence..'/checkpoint-restart-result.json',Json.encode({
        result='PASS',fresh_process=true,exact_source_offset=true,task_preserved=true,saved_outside_queue=true,
        replaced_dispatch_refused=true,
        discarded_task_epub_retained=fixture.kept_download~=nil,
        no_neighbor_available=not fixture.selected,damaged_target_preserved=fixture.selected,
        partial_inventory_verified=not fixture.selected,
        saved_catalog_order=checked_order,
        ordinary_catalog_offline=checked_full_catalog,
        interrupted_publish_preserved=interrupted~=nil,
    }))
end
