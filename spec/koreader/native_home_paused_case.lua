-- Resume through the installed home screen after the saved E-Ink copy becomes unreadable.
return function(input,id,host,pump)
    local UI=require('ui/uimanager')
    local Reader=require('apps/reader/readerui')
    local Content=require('weread.lib.content')
    local Plan=require('weread.lib.native_direct_batch_plan')
    local tr=require('weread.lib.plugin_util').tr
    require('ui/network/manager').isConnected=function() return false end
    local selected=input.mode=='paused_home_selected'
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
    local kind=selected and 'selected' or 'standard'
    local store=Plan:new(host.library_db,scope,kind)
    local seed=assert(Plan.standard_catalog(id,version,selected and {chapter} or chapters))
    local function live() return host.settings:auth_scope_matches(scope) end
    local dir=Content.book_resolved_dir(host.settings,id,record)
    local lease=assert(require('weread.lib.book_operation').prepare(dir))
    local plan=assert(store:begin(seed,nil,nil,live,store:catalogSlot(seed)))
    local selection=selected and require('weread.lib.crypto').sha256_hex(store.account..':'..plan.digest)
    local workspace=assert(Content.open_full_download_workspace(host.settings,record,selection,nil,nil,plan.slot))
    workspace.checkpoint_scope=assert(store:checkpointScope(plan))
    assert(Content.save_download_catalog(workspace,chapters,true))
    assert(Content.save_full_download_css(workspace,''))
    local marker='Original saved text from a '..kind..' download'
    local body=assert(Content.save_full_download_chapter(workspace,chapter,1,'<p>'..marker..'</p>',version))
    local receipt=assert(Content.full_download_checkpoint_path(workspace,chapter,1))
    local function bytes(path)
        local file=assert(io.open(path,'rb'));local value=assert(file:read('*a'));assert(file:close());return value
    end
    if damaged then
        local file=assert(io.open(body,'ab'));assert(file:write('damaged'));assert(file:close())
    end
    local before,proof=bytes(body),bytes(receipt)
    lease:release()
    local pid=tonumber(require('ffi').C.getpid())
    local load=Content.load_completed_download_chapter
    Content.load_completed_download_chapter=function(...)
        assert(tonumber(require('ffi').C.getpid())~=pid,'resume inspected chapter text on the interface thread')
        return load(...)
    end
    local message
    host.showInfo=function(_,text) message=text end
    host:showHome()
    local view=assert(host.shelf_view)
    local row
    for _,book in ipairs(view.books) do if book.bookId==id then row=book end end
    assert(row,'recent book is missing from home')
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
        local button
        for _,buttons in ipairs(assert(menu._shelf_popup).buttons) do
            if buttons[1].text==tr('Downloaded chapters') then button=buttons[1] end
        end
        assert(button,'paused selection was missing from the E-Ink alternatives').callback()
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
    assert(bytes(body)==before and bytes(receipt)==proof)
    local latest=assert(store:read(id,live,plan.slot))
    assert(latest.revision==plan.revision and latest.digest==plan.digest)
    assert(store:remove(id,plan,live))
end
