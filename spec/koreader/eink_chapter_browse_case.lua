return function(host,UI,pump,stage)
    local cache=require('weread.lib.native_direct_cache')
    local crypto=require('weread.lib.crypto')
    local tr=require('weread.lib.plugin_util').tr
    local book={book_id='907081',bookId='907081',title='Offline catalog',author='Fixture'}
    local vid=host.settings:get_auth_scope().vid
    local first=stage=='eink-chapters'
    local marker=assert(os.getenv('KO_HOME'))..'/expected-eink-chapter-path'
    local function publish(n,version)
        local uid=tostring(700+n)
        local title=(n%2==0 and 'Even ' or 'Odd ')..n
        local body='<html><body><p>Cached chapter '..n..'</p></body></html>'
        local digest=crypto.sha256_hex('Catalog '..version)
        local copy=assert(cache.publish(host.settings,vid,book,{chapterUid=uid,chapterIdx=n,title=title},{
            book_id=book.bookId,chapter_uid=uid,book_version=version,missing_images=0,catalog_sha256=digest,
            reading_catalog_sha256=digest,source_sha256=crypto.sha256_hex(body),source_raw=body,xhtml=body,css='',
            assets={},source_channel='eink',coordinate_source_authoritative=false,
        },function() return true end))
        if n==20 then
            local file=assert(io.open(marker,'w'))
            assert(file:write(copy.path));assert(file:close())
        end
    end
    if first then
        for n=3,24 do publish(n,1) end
        assert(host.library_db:cacheShelf({book},{}))
    else publish(1,1); publish(2,1) end
    G_reader_settings:saveSetting('items_per_page',3)
    local detail=assert(host:showBookMenu(book,{read_saved_native=true}))
    local function open()
        local action
        pump(function()
            for _,button in ipairs(detail._action_buttons or {}) do
                if button.text==tr('Read saved E-Ink chapter') then action=button;return true end
            end
        end)
        action.callback()
        pump(function() return host._native_direct_reading and host._native_direct_reading.menu and not host._chapter_title_search end)
        return host._native_direct_reading.menu
    end
    local function choose_focus(menu,title)
        for i,item in ipairs(menu.item_table) do
            if item.text:find(title..'  ·',1,true) then
                require('weread.ui.chapter_search').focus_entry(menu,i)
                assert(menu:getFocusItem().entry==item)
                return
            end
        end
        error('missing '..title)
    end
    local function search(menu,query)
        menu:onLeftButtonTap()
        local input=assert(menu._shelf_popup)
        if not input.setInputText then
            input.buttons[1][1].callback()
            pump(function() return menu._shelf_popup and menu._shelf_popup.setInputText end)
            input=menu._shelf_popup
        end
        input:setInputText(query)
        input.buttons[1][2].callback()
        pump(function() return not host._chapter_title_search end)
    end
    local menu=open()
    if first then
        assert(#menu.item_table==22)
        choose_focus(menu,'Odd 15')
        search(menu,'Even')
        choose_focus(menu,'Even 18')
        UI:close(menu)
        menu=open()
        assert(#menu.item_table==11 and menu:getFocusItem().entry.text:find('Even 18  ·',1,true),'same-session saved E-Ink focus lost')
        choose_focus(menu,'Even 20')
        host:onSuspend()
        host:onResume()
    else
        assert(#menu.item_table==12 and menu:getFocusItem().entry.text:find('Even 20  ·',1,true),'restart lost the saved E-Ink copy')
        search(menu,'')
        assert(#menu.item_table==24 and menu:getFocusItem().entry.text:find('Odd 15  ·',1,true),'clearing did not restore the unfiltered copy')
        search(menu,'Even')
        UI:close(menu)
        publish(25,2)
        menu=open()
        assert(#menu.item_table==25 and not menu.subtitle:find('Even',1,true),'another edition reused the filter')
        search(menu,'Even')
        choose_focus(menu,'Even 20')
        UI:close(menu)
        menu=open()
        local selected=assert(menu:getFocusItem().entry)
        assert(selected.text:find('Even 20  ·',1,true))
        menu:onMenuSelect(selected)
        local Reader=require('apps/reader/readerui')
        pump(function() return Reader.instance and Reader.instance.document and not Reader.instance.postReaderReadyCallback end)
        local file=assert(io.open(marker,'r'))
        assert(Reader.instance.document.file==file:read('*a'),'restored focus opened a different EPUB')
        assert(file:close())
        Reader.instance:onClose(false)
    end
    print('PASS: '..stage..' preserves the verified E-Ink catalog search and exact focused copy')
end
