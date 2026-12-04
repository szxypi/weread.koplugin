-- Open the same synthetic favorite through the plugin while reading an unrelated, unchanged EPUB.
return function(stage,path,host,Reader,FM,UI,pump,invoke_menu,tr)
    local store = require('weread.lib.favorite_thoughts')
    local function switch_account(id)
        assert(host.settings:update_auth{account={user_vid=id,name='Synthetic'},
            cookies={wr_vid = id, wr_skey = 'synthetic-session'}})
        host.settings:flush()
        return assert(store.account(host))
    end
    local content = '离线入口验证所收藏的公开想法'
    local function collection(plugin, empty)
        pump(function()
            local owner = plugin._favorite_thoughts
            local menu = owner and owner.menu
            local item = menu and menu.item_table[1]
            return item and UI:getTopmostVisibleWidget() == menu
                and (empty and item.text == tr('No favorite thoughts yet.') or not empty and item.match)
        end,'favorite list did not show the current account')
        return plugin._favorite_thoughts.menu
    end
    if stage == 'fav-entry-seed' then
        local account = switch_account('900000')
        local id, folder = '900001', assert(path:match('^(.*)/'))
        local book = {book_id=id,bookId=id,title='合成测试书',cache_dir=folder,cached_file=path,cached_full_book=path}
        host.settings:set('books',{[id]=book})
        host.settings:flush()
        assert(host.library_db:cacheShelf({book},{}))
        FM.instance:openFile(path)
        pump(function()
            local r = Reader.instance
            return r and r.weread and r.document and not r.postReaderReadyCallback
        end,'could not open the synthetic WeRead EPUB')
        local plugin = Reader.instance.weread
        assert(plugin:detectWeReadBook() == id)
        local db = assert(plugin:_ensureThoughtDB(id))
        local review = {reviewId='entry-review',bookId=id,chapterUid=7,type=1,
            author={name='合成读者'},content=content,chapterName='测试章节',isPrivate=0}
        assert(require('weread.lib.thought_db').putReviews(db,7,{{range='10-20',
            pageReviews={{reviewId=review.reviewId,review=review}}}},id))
        local href = '#wrthought-'..id..'-7-10-20'
        local pages = assert(plugin:_buildThoughtPagesFromHref(href))
        plugin:_queueThoughtPopup(pages,{href=href},require('ui/time').now())
        pump(function() return plugin._current_thought_popup end,'downloaded chapter did not display its thought')
        local popup = plugin._current_thought_popup
        popup:_showThoughtActionMenu(popup.items[1])
        local menu = assert(popup._thought_action_dialog)
        local choose = menu.buttons[#menu.buttons][1]
        assert(choose.text == tr('Favorite this thought…'))
        choose.callback()
        pump(function() return popup._thought_action_dialog and not plugin.busy_message end,'favorite confirmation did not appear')
        local add = popup._thought_action_dialog.buttons[1][1]
        assert(add.text == tr('Add to favorite thoughts'))
        add.callback()
        assert(store.find(plugin,account,id,review.reviewId).content == content)
        popup:onClose()
        Reader.instance:onClose(false)
        return
    end
    if stage == 'fav-entry-switch' then
        local original = assert(store.account(host))
        local other = switch_account('900001')
        assert(original ~= other)
        invoke_menu(host,'Favorite thoughts')
        collection(host,true):onClose()
        assert(switch_account('900000') == original)
        invoke_menu(host,'Favorite thoughts')
        assert(collection(host).item_table[1].match.review_id == 'entry-review')
        return
    end
    assert(stage == 'fav-entry-reader')
    FM.instance:openFile(path)
    pump(function()
        local r = Reader.instance
        return r and r.weread and r.document and r.document.file == path and not r.postReaderReadyCallback
    end,'could not open the supplied EPUB')
    local reader = Reader.instance
    local plugin, document = reader.weread, reader.document
    local start = reader:getCurrentPage()
    reader.rolling:onGotoViewRel(1)
    pump(function() return reader:getCurrentPage() > start end,'could not turn the EPUB page')
    local page, point = reader:getCurrentPage(), assert(reader.rolling.xpointer)
    local function same_page()
        pump(function() return UI:getTopmostVisibleWidget() == reader end,'favorite entry lost the reader')
        assert(reader.document == document and reader:getCurrentPage() == page and reader.rolling.xpointer == point)
    end
    local function read_and_close()
        local menu = collection(plugin)
        menu:onMenuSelect(menu.item_table[1])
        local viewer = assert(menu._shelf_popup)
        assert(viewer.text:find(content,1,true) and UI:getTopmostVisibleWidget() == viewer)
        viewer:onClose()
        assert(UI:getTopmostVisibleWidget() == menu)
        menu:onClose()
    end
    invoke_menu(plugin,'Favorite thoughts')
    read_and_close()
    same_page()
    require('dispatcher'):execute({weread_favorite_thoughts=true})
    read_and_close()
    same_page()

    invoke_menu(plugin,'My notebooks')
    local function notebook_entry()
        local menu = plugin._notebook_menu
        for _,item in ipairs(menu and menu.item_table or {}) do
            if item.text == tr('Favorite thoughts') then return item end
        end
    end
    pump(notebook_entry,'notebook missing favorites shortcut')
    local notebooks = plugin._notebook_menu
    notebooks:onMenuSelect(notebook_entry())
    read_and_close()
    assert(UI:getTopmostVisibleWidget() == notebooks)
    notebooks:onClose()
    same_page()

    local prefs = plugin:homePreferences()
    prefs.shortcuts = {'favorite_thoughts','settings'}
    plugin.settings:set('home',prefs)
    invoke_menu(plugin,'WeRead home')
    local function home_button()
        local view = plugin.shelf_view
        for _,button in ipairs(view and view._action_buttons or {}) do
            if button.text == tr('Favorite thoughts') then return button end
        end
    end
    pump(home_button,'home missing the configured favorites button')
    local home = plugin.shelf_view
    home_button():onTapSelectButton()
    read_and_close()
    assert(UI:getTopmostVisibleWidget() == home)
    home:onClose()
    same_page()
    reader:onClose(false)
end
