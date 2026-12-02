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
        for _,row in ipairs(view.books) do if row.bookId==id then return row end end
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
    local scope=assert(host.settings:get_auth_scope())
    assert(not Plan:new(host.library_db,scope,fixture.kind):read(id,function() return true end,fixture.slot))
    assert(not FS.symlinkattributes(fixture.catalog_backup))
    local saved=book(host)
    if not reopen then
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
    end
    local menu,choice=choose(only_old)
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
    close_reader(true)
    host=assert(require('apps/filemanager/filemanager').instance.weread)
    assert(host.library_db:getProfileState(Browse.KEY).copy_type=='standard')
    for _,path in ipairs(hidden) do assert(os.rename(path..'.hidden',path)) end
    local latest=book(host)
    assert(latest.bookVersion==8 and latest.cached_chapters[uid]==fixture.current_path
        and same(latest.pending_upload_position,saved.pending_upload_position)
        and same(latest.last_local_position,saved.last_local_position)
        and latest.home_recent_at==saved.home_recent_at
        and Crypto.sha256_hex(read(fixture.catalog))==fixture.catalog_hash
        and Crypto.sha256_hex(read(fixture.current_path))==fixture.current_hash)
    local result=reopen and Json.decode(read(report_path)) or {result='PASS',only_retained_library_entry=true,
        exact_old_page_and_note=true,standard_filter=true,mixed_hold_and_details=true,changed_copy_rejected=true,
        current_edition_preserved=true}
    if reopen then result.fresh_offline_process=true end
    write(report_path,Json.encode(result))
end
