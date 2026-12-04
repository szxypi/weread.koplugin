-- Verify that a missing E-Ink continuation can reopen an earlier standard EPUB.
return function(mode,id,home,pump)
    local UI=require('ui/uimanager')
    local Reader=require('apps/reader/readerui')
    local FM=require('apps/filemanager/filemanager')
    local Content=require('weread.lib.content')
    local Identity=require('weread.lib.book_file_identity')
    local json=require('json')
    local tr=require('weread.lib.plugin_util').tr
    require('ui/network/manager').isConnected=function() return false end
    FM:showFiles(home)
    local host=assert(FM.instance.weread)
    local saved=assert(host.settings:get_book(id))
    local pointer=assert(saved.native_home_resume)
    local chapter={chapterUid='37',chapterIdx=1,title='Earlier standard chapter'}
    local note='Earlier standard copy note'
    local function unchanged(current)
        local book=assert(current.settings:get_book(id))
        assert(book.bookVersion==2 and book.native_home_resume and book.native_home_resume.at==pointer.at
            and book.native_home_resume.entry.file_id==pointer.entry.file_id and book.home_recent_at==pointer.at,
            'opening an earlier edition replaced the native continuation')
        assert(book.pending_upload_position.chapter_uid=='38' and book.pending_upload_position.chapter_offset==81
            and book.last_local_position.chapter_uid=='38' and book.last_local_position.chapter_offset==89,
            'the earlier edition changed the current position or pending sync')
    end
    local evidence=home..'/retained-standard-position'
    if mode=='retained_record' then
        local older={book_id=id,bookVersion=1,title=saved.title,author=saved.author,cache_dir=saved.cache_dir}
        local paragraphs={}
        for index=1,65 do
            paragraphs[index]=('<p>Earlier standard chapter, paragraph %02d. A local note belongs to this copy.</p>'):format(index)
        end
        local body='<html><body>'..table.concat(paragraphs)..'</body></html>'
        local path=assert(Content.save_chapter_epub(host.settings,older,chapter,body,{},nil,Identity.capture(older)))
        local books=host.settings:get('books',{})
        saved.bookVersion,saved._library_account_key=2,host.library_db:accountKey()
        saved.cached_file,saved.cached_full_book,saved.cached_chapters=nil,nil,{}
        Content.register_annotation_document(saved,path,{chapter})
        books[id]=saved
        host.settings:set('books',books);host.settings:flush()
        assert(host.settings:patch_reading_state(id,{
            pending_upload_account=host.library_db:accountKey(),
            pending_upload_position={book_id=id,chapter_uid='38',chapter_offset=81},
            last_local_position={book_id=id,chapter_uid='38',chapter_offset=89},
        }))
        Reader:showReader(path)
        pump(function() return Reader.instance and Reader.instance.weread:isRetainedChapter() end)
        local reader=Reader.instance
        assert(reader.document:getPageCount()>=2)
        reader.rolling:onGotoPage(2);UI:forceRePaint()
        local anchor=assert(reader.document:getXPointer())
        assert(reader.document:isXPointerInCurrentPage(anchor) and reader:getCurrentPage()==2)
        local last=assert(reader.document:getNextVisibleChar(anchor))
        reader.annotation:addItem{page=anchor,pos0=anchor,pos1=last,drawer='underscore',text=chapter.title,note=note,
            datetime='2026-11-29 12:00:00'}
        local proof=assert(io.open(evidence,'wb'))
        assert(proof:write(json.encode{path=path,anchor=anchor}));assert(proof:close())
        local plugin=reader.weread
        reader:onClose(false)
        unchanged(plugin)
        return
    end

    local proof=assert(io.open(evidence,'rb'))
    local expected=json.decode(assert(proof:read('*a')));assert(proof:close())
    assert(type(expected.path)=='string' and expected.path:sub(1,#home+1)==home..'/')
    unchanged(host)
    local message
    host.showInfo=function(_,notice) message=notice end
    local missing=mode=='retained_missing'
    local hidden=expected.path..'.hidden'
    if missing then assert(os.rename(expected.path,hidden)) end
    local owner
    if mode=='retained_detail' then
        owner=assert(host:showBookMenu(saved))
        UI:forceRePaint()
        local action
        for _,button in ipairs(owner._footer_actions) do
            if button.text==tr('▤ Continue reading') then action=button;break end
        end
        assert(action):onTapFooterAction()
    else
        host:showHome();owner=assert(host.shelf_view)
        local row
        for _,book in ipairs(owner.books) do if book.bookId==id then row=book;break end end
        owner.on_select(assert(row),'books')
    end
    if mode=='retained_menu' then
        pump(function() return message or host._native_direct_reading and host._native_direct_reading.menu end)
        local menu=assert(host._native_direct_reading and host._native_direct_reading.menu,message)
        assert(#menu.item_table==1 and not owner._shelf_popup and not Reader.instance,
            'earlier editions should remain a separate choice when another E-Ink copy is saved')
        menu:onLeftButtonTap()
        local action
        for _,row in ipairs(assert(menu._shelf_popup).buttons) do
            if row[1].text==tr('Earlier EPUB copies') then action=row[1].callback;break end
        end
        assert(action)()
    end
    pump(function() return message or owner._shelf_popup and owner._shelf_popup.title==tr('Earlier EPUB copies') end)
    assert(not Reader.instance and not host._native_direct_reading and not host.busy_message)
    unchanged(host)
    if missing then
        assert(message==tr('No usable saved E-Ink chapters for this book and account. Existing files are kept.')
            and not owner._shelf_popup,'missing earlier copies changed the empty result')
        assert(os.rename(hidden,expected.path))
        return
    end
    local choices=assert(owner._shelf_popup,message)
    assert(#choices.item_table==1 and choices.item_table[1].mandatory==require('weread.lib.plugin_util').T(tr('Version %1'),1))
    choices:onMenuSelect(choices.item_table[1])
    pump(function() return message or Reader.instance and Reader.instance.weread:isRetainedChapter() end)
    local reader=assert(Reader.instance,message)
    assert(reader.document.file==expected.path and reader:getCurrentPage()==2
        and reader.document:isXPointerInCurrentPage(expected.anchor)
        and reader.annotation.annotations[1] and reader.annotation.annotations[1].note==note,
        'explicit fallback lost the earlier edition page or note')
    local plugin=reader.weread
    reader:onClose(false)
    unchanged(plugin)
end
