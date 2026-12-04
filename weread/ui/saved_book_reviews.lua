local Cache=require('weread.lib.native_book_reviews_cache')
local Open=require('weread.ui.cached_chapter_open')
local PageScope=require('weread.ui.page_scope')
local Popup=require('weread.ui.shelf_popup')
local Query=require('weread.lib.search_query')
local Search=require('weread.lib.shelf_search')
local Text=require('weread.lib.utf8_text')
local UI=require('ui/uimanager')
local Util=require('weread.lib.plugin_util')
local _,T=Util.tr,Util.T
local M={}

local review_views={
    {'_native_reviews_owner','weread.ui.native_book_reviews'},
    {'_gateway_reviews_owner','weread.ui.gateway_book_reviews'},
}

local function close_reviews(host,owner)
    local selected=owner.selected
    owner.selected=nil
    if not selected then return end
    for _,view in ipairs(review_views) do
        local child=host[view[1]]
        if child and child.saved_current==selected then package.loaded[view[2]].cancel(host) end
    end
end

local function dispose(host,owner)
    if host._saved_reviews~=owner then return end
    host._saved_reviews=nil
    owner.menu._shelf_closed=true
    close_reviews(host,owner)
    Open.cancel(host,owner)
    Popup.close(owner.menu)
end

function M.cancel(host)
    local owner=host._saved_reviews
    if not owner then return end
    dispose(host,owner)
    UI:close(owner.menu)
end

local function make_rows(owner,value)
    local rows={}
    local query=Search.prepare(value)
    local terms=query and Search.terms(query)
    -- The cache worker returns up to MAX_BOOKS short titles from each source.
    for _book_index,book in ipairs(owner.books) do
        if Search.matches(book,query,terms,owner.fold) then
            rows[#rows+1]={text=book.title or T(_('Book ID: %1'),book.book_id),
                book=book,saved_review_index=#rows+1}
        end
    end
    if #rows==0 then
        rows[1]={text=_(query and 'No matching books.' or 'No books have saved reviews.'),select_enabled=false}
    end
    return rows
end

local function choose_source(host,owner,item)
    local menu,entry,index,visit=owner.menu,item.book,item.saved_review_index,owner.visit
    local function visible()
        return owner.current() and owner.visit==visit and menu.item_table[index]==item
            and menu:getPageNumber(index)==menu.page
    end
    if not index or menu._shelf_popup or not visible() then return end
    Open.cancel(host,owner)
    close_reviews(host,owner)
    local function open(skill)
        if not visible() then return end
        owner.selected=visible
        local reviews=require(skill and 'weread.ui.gateway_book_reviews' or 'weread.ui.native_book_reviews')
        reviews.open(host,{book_id=entry.book_id,title=item.text},nil,visible)
    end
    if not (entry.skill and entry.native) then return open(entry.skill) end

    local dialog
    local function select(skill)
        if not visible() or not Popup.current(menu,dialog) then return end
        Popup.close(menu)
        return open(skill)
    end
    dialog=require('ui/widget/buttondialog'):new{
        title=_('Saved review sources'),
        buttons={
            {{text=_('E-Ink reviews'),callback=function() select(false) end}},
            {{text=_('WeRead Skill reviews'),callback=function() select(true) end}},
            {{text=_('Cancel'),callback=function()
                if Popup.current(menu,dialog) then Popup.close(menu) end
            end}},
        },
    }
    return Popup.show(menu,dialog)
end

local function search(host,owner)
    if not owner.current() or owner.menu._shelf_popup or host._cached_chapter_open
        or not owner.books or #owner.books==0 then return end
    local dialog
    local function submit(value,review_text)
        if not owner.current() or not Popup.current(owner.menu,dialog) then return end
        local query=Query.trim(value)
        if not Text.valid(query,1024,true) then host:showInfo(_('Search text is too long or invalid.'));return end
        local menu=owner.menu
        if review_text then
            if query=='' then return end
            Popup.close(menu)
            close_reviews(host,owner)
            return require('weread.ui.saved_book_review_search').start(host,owner,query)
        end
        if query==owner.query then Popup.close(menu);return end
        local ok,rows=pcall(make_rows,owner,query)
        if not ok then host:showInfo(_('Could not load saved book reviews.'));return end
        if owner.query=='' then
            local focus=menu:getFocusItem()
            -- The unfiltered inventory stays in the same order for this menu.
            owner.unfiltered={first=menu:getFirstVisibleItemIndex(),focus=focus and focus.entry and focus.idx}
        end
        local position=query=='' and owner.unfiltered or nil
        if position then owner.unfiltered=nil end
        Popup.close(menu)
        close_reviews(host,owner)
        owner.visit=owner.visit+1
        owner.query=query
        menu.itemnumber=position and position.focus
        menu:switchItemTable(nil,rows,position and (position.focus or position.first),nil,query)
    end
    dialog=require('ui/widget/inputdialog'):new{title=_('Find books with saved reviews'),input=owner.query,
        input_type='text',buttons={{
            {text=_('Clear'),callback=function() submit('') end},
            {text=_('Search'),is_enter_default=true,callback=function() submit(dialog:getInputText()) end},
            {text=_('Cancel'),id='close',callback=function() if Popup.current(owner.menu,dialog) then Popup.close(owner.menu) end end},
        },{
            {text=_('Search saved review text or author'),callback=function() submit(dialog:getInputText(),true) end},
        }}}
    Popup.show(owner.menu,dialog,function(widget) host:showInputDialog(widget) end)
end

function M.show(host)
    local account=host.library_db:accountKey()
    local scope=host.settings:get_auth_scope()
    if not account or not scope or not host.settings:auth_scope_matches(scope) then
        host:showInfo(_('Sign in to view saved book reviews.'))
        return false
    end
    host:closeWeReadUI()
    if host._weread_suspended or not host.settings:auth_scope_matches(scope) then return false end
    local owner={query='',fold=Search.cached_fold(),visit=0,account=account}
    local source_current=PageScope.capture(host,host.shelf_view,nil,{allow_shelf_snapshot_change=true})
    owner.current=function()
        return host._saved_reviews==owner and not owner.menu._shelf_closed
            and not host._weread_suspended and source_current()
    end
    local menu=host:showList(_('Saved book reviews'),{{text=_('Loading saved book reviews...'),select_enabled=false}},nil,{
        left_icon='appbar.search',subtitle='',on_choice=function(item) return choose_source(host,owner,item) end,
    })
    if not menu then return false end
    owner.menu=menu
    host._saved_reviews=owner
    menu.onLeftButtonTap=function() return search(host,owner) end
    local goto_page=menu.onGotoPage
    menu.onGotoPage=function(widget,page,...)
        if widget.page~=page then
            owner.visit=owner.visit+1
            close_reviews(host,owner)
            Open.cancel(host,owner)
            Popup.close(widget)
        end
        return goto_page(widget,page,...)
    end
    local on_close=menu.onCloseWidget
    menu.onCloseWidget=function(widget,...)
        dispose(host,owner)
        if on_close then return on_close(widget,...) end
    end
    return Open.start(host,owner,owner.current,function()
        return Cache.list_books(host.library_db,host.client,account)
    end,function(books)
        if type(books)~='table' then
            menu:switchItemTable(nil,{{text=_('Could not load saved book reviews.'),select_enabled=false}})
            return
        end
        owner.books=books
        menu:switchItemTable(nil,make_rows(owner,''))
    end,{
        max_bytes=256*1024,message=_('Loading saved book reviews...'),
        on_cancel=function() if host._saved_reviews==owner then M.cancel(host) end end,
        on_stale=function() if host._saved_reviews==owner then M.cancel(host) end end,
    })
end

return M
