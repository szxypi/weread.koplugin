-- Resume paused ordinary downloads from home or alongside the saved E-Ink format.
return function(input,id,host,pump)
    local UI=require('ui/uimanager')
    local Reader=require('apps/reader/readerui')
    local Content=require('weread.lib.content')
    local Plan=require('weread.lib.native_direct_batch_plan')
    local tr=require('weread.lib.plugin_util').tr
    require('ui/network/manager').isConnected=function() return false end
    local mixed=input.mode=='paused_downloads_mixed'
    local selected=input.mode=='paused_home_selected' or mixed
    local damaged=input.mode=='paused_home_damaged'
    local scope=assert(host.settings:get_auth_scope())
    local record=assert(host.settings:get_book(id))
    local pointer=assert(record.native_home_resume)
    local uid='37'
    assert(pointer.entry.chapter_uid==uid)
    local chapter={chapterUid=uid,chapterIdx=1,title='Chapter from a paused download'}
    local second={chapterUid='38',chapterIdx=2,title='Second chapter'}
    local chapters={chapter,second}
    local version=pointer.entry.book_version
    record.bookVersion=version
    record.cached_chapters={}
    record.cached_full_book,record.cached_file,record.chapters=nil,nil,nil
    local books=host.settings:get('books',{})
    books[id]=record
    host.settings:set('books',books);assert(host.settings:flush())
    local function live() return host.settings:auth_scope_matches(scope) end
    local dir=Content.book_resolved_dir(host.settings,id,record)
    local lease=assert(require('weread.lib.book_operation').prepare(dir))
    local function bytes(path)
        local file=assert(io.open(path,'rb'));local value=assert(file:read('*a'));assert(file:close());return value
    end
    local function seed(kind,corrupt)
        local store=Plan:new(host.library_db,scope,kind)
        local catalog=assert(Plan.standard_catalog(id,version,kind=='selected' and {chapter} or chapters))
        local plan=assert(store:begin(catalog,nil,nil,live,store:catalogSlot(catalog)))
        local selection=kind=='selected' and require('weread.lib.crypto').sha256_hex(store.account..':'..plan.digest)
        local workspace=assert(Content.open_full_download_workspace(host.settings,record,selection,nil,nil,plan.slot))
        workspace.checkpoint_scope=assert(store:checkpointScope(plan))
        assert(Content.save_download_catalog(workspace,chapters,true))
        assert(Content.save_full_download_css(workspace,''))
        local marker='Original saved text from a '..kind..' download'
        local body=assert(Content.save_full_download_chapter(workspace,chapter,1,'<p>'..marker..'</p>',version))
        local receipt=assert(Content.full_download_checkpoint_path(workspace,chapter,1))
        if corrupt then
            local file=assert(io.open(body,'ab'));assert(file:write('damaged'));assert(file:close())
        end
        local before,proof=bytes(body),bytes(receipt)
        return marker,function()
            assert(bytes(body)==before and bytes(receipt)==proof)
            local latest=assert(store:read(id,live,plan.slot))
            assert(latest.revision==plan.revision and latest.digest==plan.digest)
            assert(store:remove(id,plan,live))
        end
    end
    local marker,verify=seed(selected and 'selected' or 'standard',damaged)
    local verify_damaged
    if mixed then local _;_,verify_damaged=seed('standard',true) end
    lease:release()
    local pid=tonumber(require('ffi').C.getpid())
    local load=Content.load_completed_download_chapter
    Content.load_completed_download_chapter=function(...)
        assert(tonumber(require('ffi').C.getpid())~=pid,'resume inspected chapter text on the interface thread')
        return load(...)
    end
    local message
    host.showInfo=function(_,text) message=text end
    local function downloaded_chapters(popup)
        local button
        for _,buttons in ipairs(popup.buttons) do
            if buttons[1].text==tr('Downloaded chapters') then button=buttons[1] end
        end
        return button
    end
    local function book_row(view)
        for _,book in ipairs(view.books) do if book.bookId==id then return book end end
    end
    if mixed then
        require('weread.ui.download_library').show(host)
        pump(function() return host.shelf_view and host.shelf_view._discovery_tab=='downloads' end)
        local view=host.shelf_view
        local row=assert(book_row(view))
        assert(row._download_eink and row._saved_text and not row._download_standard,
            'a saved E-Ink copy hid the ordinary download checkpoint')
        view.on_hold(row)
        local popup=assert(view._shelf_popup)
        assert(popup.buttons[1][1].text==tr('Read downloaded copy'),'the checkpoint displaced the native reading action')
        assert(downloaded_chapters(popup),'Downloads did not offer the saved chapters').callback()
    else
        host:showHome()
        local view=assert(host.shelf_view)
        local row=assert(book_row(view),'recent book is missing from home')
        local function start()
            view.on_select(row)
            pump(function()
                local job=host._native_direct_reading
                return message or Reader.instance or job and (job.menu or job.confirm)
            end)
            assert(not Reader.instance,'resume bypassed the alternative confirmation')
            return host._native_direct_reading
        end
        local ctx=start()
        if damaged then
            assert(message and not ctx,'a damaged paused chapter was offered')
        elseif not selected then
            local dialog=assert(ctx and ctx.confirm,message or 'paused standard download was not offered')
            assert(dialog.ok_text==tr('Downloaded chapters'))
            UI:close(dialog);dialog.ok_callback()
            assert(not Reader.instance and host.shelf_view==view and not host._native_direct_reading)
            assert(host.settings:get_book(id).native_home_resume.entry.file_id==pointer.entry.file_id)
            ctx=start();assert(ctx and ctx.confirm).ok_callback()
        else
            local menu=assert(ctx and ctx.menu,message or 'missing remaining E-Ink chapter')
            assert(#menu.item_table==1)
            menu:onLeftButtonTap()
            assert(downloaded_chapters(assert(menu._shelf_popup)),'paused selection was missing from the E-Ink alternatives').callback()
        end
    end
    if not damaged then
        pump(function() return host._saved_chapter_menu or Reader.instance or message end)
        if not Reader.instance then
            local menu=assert(host._saved_chapter_menu,message)
            local item
            for _,candidate in ipairs(menu.item_table) do
                if candidate.text:find(chapter.title,1,true) then item=candidate end
            end
            menu:onMenuSelect(assert(item,'verified paused chapter is missing from list'))
            pump(function() return Reader.instance or message end)
        end
        local reader=assert(Reader.instance,message)
        assert(reader.document.file~=input.path and reader.document.file~=input.alternative)
        assert(#assert(reader.document:findAllText(marker,false,0,4,false,0))==1)
        reader:onClose(false)
    end
    verify()
    if verify_damaged then verify_damaged() end
end
