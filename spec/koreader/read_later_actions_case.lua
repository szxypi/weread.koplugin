-- Select real book widgets and verify that local membership changed in the current partition.
return function(host, hold, detail, origin, book)
    local tr = require('weread.lib.plugin_util').tr
    book = book or host.shelf_view.books[1]
    local function button(label)
        for _, item in ipairs(detail._action_buttons) do
            if item.text == tr(label) then return item end
        end
        error('detail missing '..label)
    end
    local add = detail and button('Add to Read later')
    local Store = require('weread.lib.read_later')
    local account = assert(Store.account(host))
    assert(not Store.find_book(host,account,book))
    if add then
        local old = add.callback
        add:onTapSelectButton()
        assert(Store.find_book(host,account,book))
        old()
        assert(Store.find_book(host,account,book), 'duplicate tap removed a new entry')
        local remove = assert(button('Remove from Read later'))
        assert(remove == add, 'detail rebuilt actions after a local toggle')
        remove:onTapSelectButton()
        assert(button('Add to Read later') == add)
    else
        local before = host.shelf_view
        hold('Add to Read later')
        assert(Store.find_book(host,account,book) and host.shelf_view==before)
        hold('Remove from Read later')
        assert(host.shelf_view==before)
    end
    assert(not Store.find_book(host,account,book))
    if origin=='bookshelf' then
        -- A legacy library and a saved Skill cache can coexist. Use the actual
        -- detail popup and database, with synthetic account identities.
        local ui=require('ui/uimanager')
        local active='skills-readlater-fixture'
        local official={official_profile=active,accountKey=function() return active end}
        local library={accountKey=function() return account end,forOfficialProfile=function() return official end}
        local scoped=setmetatable({library_db=library},{__index=host})
        local owner=scoped.shelf_view
        local source={bookId=book.bookId or book.book_id,title=book.title,_official_profile=active}
        scoped:showBookRecord(source)
        local popup=assert(owner._shelf_popup)
        assert(popup.ok_text==tr('Add to Read later'))
        popup.ok_callback()
        assert(Store.find_book(scoped,active,source) and not Store.find_book(host,account,book))
        local message=ui:getTopmostVisibleWidget()
        if message~=owner then ui:close(message) end
        scoped:showBookRecord(source)
        popup=assert(owner._shelf_popup)
        assert(popup.ok_text==tr('Remove from Read later'))
        local old=active
        active='another-fixture'
        popup.ok_callback()
        active=old
        assert(Store.find_book(scoped,active,source), 'a switch allowed an old official action')
        scoped:showBookRecord(source)
        assert(owner._shelf_popup).ok_callback()
        assert(not Store.find_book(scoped,active,source))
        message=ui:getTopmostVisibleWidget()
        if message~=owner then ui:close(message) end
    end
    print('PASS: Read later added and removed through '..origin)
end
