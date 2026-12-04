local Cache=require('weread.lib.native_book_reviews_cache')
local Data=require('weread.lib.native_book_reviews')
local Open=require('weread.ui.cached_chapter_open')
local Popup=require('weread.ui.shelf_popup')
local UI=require('ui/uimanager')
local Util=require('weread.lib.plugin_util')
local _,T=Util.tr,Util.T
local M={}

local function show(host,owner,result)
    if type(result)~='table' then host:showInfo(_('Could not load saved book reviews.'));return end
    if #result.items==0 then host:showInfo(_('No matching saved reviews.'));return end
    local rows={}
    for index,match in ipairs(result.items) do
        local title=match.title or T(_('Book ID: %1'),match.book_id)
        local author=match.author~='' and match.author or _('Anonymous')
        local preview=match.preview~='' and match.preview or _('No review content.')
        rows[index]={text=title..' · '..author..'\n'..preview,index=index,
            mandatory=_(not match.mode and 'E-Ink reviews'
                or match.mode=='latest' and 'Latest reviews' or 'Recommended reviews')}
    end

    local menu
    local review_owner={account=owner.account}
    local function current()
        return owner.current() and Popup.current(owner.menu,menu)
    end
    review_owner.saved_current=current
    local function close_attachments()
        require('weread.ui.review_images').cancel(host,review_owner)
        local replies=host._native_review_replies_owner
        if replies and replies.parent==review_owner then require('weread.ui.native_review_replies').cancel(host) end
    end
    local function open_row(row)
        if not row.index or host._cached_chapter_open or review_owner.detail then return end
        local page=menu.page
        local function visible()
            return current() and menu.page==page and menu.item_table[row.index]==row
                and menu:getPageNumber(row.index)==page and not review_owner.detail
        end
        if not visible() then return end
        local match=result.items[row.index]
        return Open.start(host,owner,visible,function()
            return {review=Cache.open_match(host.library_db,host.client,owner.account,match)}
        end,function(value)
            local review=value and value.review
            if not review then host:showInfo(_('This saved review changed. Search again.'));return end
            local book={book_id=match.book_id,title=match.title or T(_('Book ID: %1'),match.book_id)}
            local detail
            local function detail_current()
                return detail and current() and menu.page==page and review_owner.detail==detail
            end
            local can_reply=Data.book_id(match.book_id)
                and require('weread.lib.native_review_replies').review_id(review.review_id)
            detail=host:showBookReviewDetail(book,review,match.mode or 'latest',{
                on_image=function(index)
                    require('weread.ui.review_images').open(host,review_owner,book,review,index,detail,detail_current)
                end,
                on_replies=can_reply and function()
                    if not detail_current() then return end
                    close_attachments()
                    require('weread.ui.native_review_replies').open(host,review_owner,book,review,detail,detail_current)
                end or nil,
                on_close=function()
                    if review_owner.detail==detail then review_owner.detail=nil;close_attachments() end
                end,
            })
            review_owner.detail=detail
        end,{max_bytes=1024*1024,message=_('Loading saved book reviews...')})
    end
    menu=host:showList(_('Saved review search results'),rows,nil,{
        thought_text=true,on_choice=open_row,subtitle=_(result.limited
            and 'Showing only the first 100 matching saved reviews.' or 'Search covers reviews saved on this device.'),
    })
    if not menu then return end
    local goto_page=menu.onGotoPage
    menu.onGotoPage=function(widget,page,...)
        if widget.page~=page then Open.cancel(host,owner) end
        return goto_page(widget,page,...)
    end
    local on_close=menu.onCloseWidget
    menu.onCloseWidget=function(widget,...)
        Open.cancel(host,owner)
        close_attachments()
        local detail=review_owner.detail
        review_owner.detail=nil
        if detail then UI:close(detail) end
        if on_close then return on_close(widget,...) end
    end
    Popup.show(owner.menu,menu,function() end)
end

function M.start(host,owner,query)
    if host._cached_chapter_open then return false end
    return Open.start(host,owner,function() return owner.current() and not owner.menu._shelf_popup end,function()
        return Cache.search(host.library_db,host.client,owner.account,query)
    end,function(result) show(host,owner,result) end,{
        max_bytes=512*1024,message=_('Searching saved reviews…\nTap or press a key to cancel.'),
    })
end

return M
