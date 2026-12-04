-- Use a real combined EPUB; changing only the downloaded subset keeps the SQLite catalog revision.
return function(host, UI, pump, stage)
    local id='907071'
    local first=stage=='saved-chapters'
    local settings, db = host.settings,host.library_db
    local account=assert(db:accountKey())
    local rows,bodies,downloaded={},{},{}
    for i=1,30 do
        local uid=tostring(i)
        rows[i]={chapterUid=uid,chapterIdx=i,title=(i%2==0 and 'Matching ' or 'Other ')..uid}
        bodies[uid]='<p>Fixture chapter '..uid..'</p>'
        if first or i>4 then downloaded[#downloaded+1]=rows[i] end
    end
    local book={book_id=id,bookId=id,title='Offline catalog',bookVersion=1,_library_account_key=account}
    local Content=require('weread.lib.content')
    book.cached_full_book=Content.save_book_epub(settings,book,downloaded,bodies,'browse-fixture',{},'',nil,
        require('weread.lib.book_file_identity').capture(book))
    book.cached_file=book.cached_full_book
    settings:set('books',{[id]=book})
    settings:flush()
    if first then
        assert(db:cacheShelf({book},{}))
        assert(db:putChapters(id,rows))
    end
    G_reader_settings:saveSetting('items_per_page',3)
    local detail=assert(host:showBookMenu(assert(settings:get_book(id))))
    local tr=require('weread.lib.plugin_util').tr
    local function open()
        local button
        pump(function()
            for _,item in ipairs(detail._action_buttons or {}) do
                if item.text==tr('Downloaded chapters') and item.enabled~=false then button=item;return true end
            end
        end)
        button.callback()
        pump(function() return host._saved_chapter_menu and not host._chapter_title_search end)
        return host._saved_chapter_menu
    end
    local function focus(menu,uid)
        for index,entry in ipairs(menu.item_table) do
            if entry.chapter_id==uid then
                require('weread.ui.chapter_search').focus_entry(menu,index)
                assert(menu:getFocusItem().entry==entry)
                return
            end
        end
        error('missing chapter '..uid)
    end
    local function search(menu,query)
        menu:onLeftButtonTap()
        local input=assert(menu._shelf_popup)
        input:setInputText(query)
        input.buttons[1][2].callback()
        pump(function() return not host._chapter_title_search end)
    end
    local menu=open()
    if first then
        focus(menu,'16');search(menu,'Matching');focus(menu,'24')
        assert(#menu.item_table==15)
        host:onFlushSettings()
        UI:close(menu)
        menu=open()
        assert(menu.subtitle:find('Matching',1,true) and menu:getFocusItem().entry.chapter_id=='24',
            'same-session reopen lost the filtered chapter')
        local tapped
        for _,button in ipairs(menu.item_group) do
            if button.entry.chapter_id=='22' then tapped=button.entry end
        end
        menu:onMenuSelect(assert(tapped,'second chapter missing from the restored page'))
        local Reader=require('apps/reader/readerui')
        pump(function() return Reader.instance and Reader.instance.document and not Reader.instance.postReaderReadyCallback end)
        local document=Reader.instance.document
        assert(document.file==book.cached_full_book)
        local start=assert(require('weread.lib.source_dom').chapter_start(document,id,'22'))
        pump(function() return document:isXPointerInCurrentPage(start) end)
        Reader.instance:onClose(false)
    else
        assert(menu.subtitle:find('Matching',1,true) and #menu.item_table==13
            and menu:getFocusItem().entry.chapter_id=='22','restart lost the search or restored a row index')
        search(menu,'')
        assert(#menu.item_table==26 and menu:getFocusItem().entry.chapter_id=='16',
            'clearing restored search lost the unfiltered chapter')
        search(menu,'Matching')
        assert(db:putChapters(id,rows))
        UI:close(menu)
        menu=open()
        assert(not menu.subtitle:find('Matching',1,true) and #menu.item_table==26,'new catalog inherited the old search')
        UI:close(menu)
        -- A book may keep its catalog after every standard chapter has been removed.
        assert(os.remove(book.cached_full_book))
        local fallback=false
        host:showSavedChapters(id,detail,nil,function() fallback=true end)
        pump(function() return fallback end)
        assert(not host._saved_chapter_menu,'an empty catalog masked the offline fallback')
    end
    print('PASS: '..stage..' preserves downloaded-chapter search and exact focus only for the same catalog')
end
