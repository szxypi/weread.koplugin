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
    local id,uid=fixture.id,fixture.uid
    local function current() return true end
    local function task()
        local scope=assert(host.settings:get_auth_scope())
        return assert(Plan:new(host.library_db,scope,fixture.kind):read(id,current,fixture.slot))
    end
    local plan=task()
    local function inventory()
        require('weread.ui.download_library').show(host)
        pump(function() return host.shelf_view and host.shelf_view._discovery_tab=='downloads' end)
        return host.shelf_view
    end
    local function book_row(view)
        for _,row in ipairs(view.books) do if row.bookId==id then return row end end
    end
    local function open_task_picker()
        local view=inventory()
        local label=T(tr(plan.saved_only and 'Saved partial downloads · %1' or 'Unfinished downloads · %1'),1)
        local action
        for _,button in ipairs(view._action_buttons) do if button.text==label then action=button;break end end
        UI:forceRePaint();assert(action):onTapSelectButton()
        pump(function() return view._shelf_popup and view._shelf_popup.item_table end)
        local menu=view._shelf_popup
        assert(#menu.item_table==1)
        menu:onMenuSelect(menu.item_table[1])
        local dialog=assert(menu._shelf_popup)
        for _,row in ipairs(dialog.buttons) do
            if row[1].text==tr('Read saved chapters') then row[1].callback();return menu end
        end
        error('download task lacked its saved chapter action')
    end
    if setup then
        local latest=book(host)
        local entry={kind=fixture.kind,book={bookId=id,title=latest.title},record=plan}
        local snapshot=read(fixture.catalog_backup)
        assert(plan.version==7 and fixture.slot)
        latest.bookVersion=8
        local catalog=assert(Content.load_catalog_cache(host.client,host.settings,latest))
        local chapter
        for _,row in ipairs(catalog) do
            row.title='New edition: '..row.title
            if tostring(row.chapterUid)==uid then chapter=row end
        end
        assert(chapter)
        local body='<html><body><p>This chapter is the current synthetic edition.</p></body></html>'
        local _,copy=Content.save_chapter_epub(host.settings,latest,chapter,body,{},nil,Identity.capture(latest),nil,nil,nil,true)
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
        fixture.latest_position=latest.last_local_position
        fixture.pending=latest.pending_upload_position
        fixture.home_recent=latest.home_recent_at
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
        assert(not book_row(inventory()),'the inventory offered an earlier task with a damaged catalog')
        write(fixture.catalog_backup,catalog)
    end
    local view=inventory()
    local download=assert(book_row(view),'the inventory did not offer the verified earlier partial download')
    assert(download._saved_text and not download._download_standard and not download._download_eink)
    view.on_search()
    local search=assert(view._shelf_popup)
    search:setInputText(setup and download.title or id)
    search.buttons[1][2].callback()
    pump(function() return host.shelf_view~=view end)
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
    local row
    for _,item in ipairs(picker.item_table) do if item.uid==uid then row=item;break end end
    picker:onMenuSelect(assert(row))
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
        write(evidence..'/checkpoint-previous-version-result.json',Json.encode({
            result='PASS',earlier_epub=true,current_edition_preserved=true,native_page_and_note_restored=true,
            offline_download_search=true,download_hold_action=true,
        }))
    end
end
