-- The download page only offers saved public articles associated with the active library.
local Access=require('weread.lib.read_access')
local Accounts=require('weread.lib.shelf_membership_write')
local Identity=require('weread.lib.mp_cache_identity')
local Imports=require('weread.lib.mp_link_store')
local Downloads=require('weread.lib.mp_saved_article_store')
local Search=require('weread.lib.shelf_search')
local Saved=require('weread.ui.mp_reader_saved')
local Open=require('weread.ui.cached_chapter_open')
local Popup=require('weread.ui.shelf_popup')
local _=require('weread.lib.plugin_util').tr
local M={}

local function registered_by_book(host,account,id)
    local result=Downloads.list(host.library_db,account,id)
    local imports=Imports.list_saved(host.library_db,account)
    if not result or not imports then return end
    for _,row in ipairs(imports) do
        if not id or id==row.book_id then
            local group=result[row.book_id] or {articles={}}
            result[row.book_id]=group
            local articles=group.articles
            articles[#articles+1]={bookId=row.book_id,reviewId=row.review_id,title=row.title}
        end
    end
    return result
end

local function title(value)
    if type(value)=='string' and value~='' and #value<=4096 and not value:find('[%z%c]') then return value end
end

local function inspect(host,account,id,registered,first,wanted)
    local book,conflict=Access.load_cached_book(host.settings,id)
    if conflict then return end
    local saved=book and (book._library_account_key==account or book._library_account_key==nil
        and (book.home_recent_account==account or book.recent_read_account==account))
    if not saved and not registered then return end
    local current_book=host.library_db:getBook(id)
    local catalog=saved and book.mp_articles
    local articles,seen={},{}
    book=book or {book_id=id}
    local label=title(current_book and current_book.title) or title(registered and registered.title)
        or saved and title(book.title) or _('Public Account')
    local function visit(article,allow_legacy)
        local key=Identity.key(book,article)
        if not key or seen[key] or wanted and wanted.key~=key then return end
        local ok,copy=pcall(Saved.cached_copy,host.settings,book,article,#articles+1,key)
        if not ok or not copy or not allow_legacy and copy.reason=='legacy' then return end
        if wanted and (copy.path~=wanted.path or copy.stamp~=wanted.stamp) then return end
        seen[key]=true
        articles[#articles+1]={copy=copy,article={reviewId=article.reviewId,originalId=article.originalId,
            bookId=article.bookId,title=title(article.title),createTime=tonumber(article.createTime)}}
        return first or wanted
    end
    if type(catalog)=='table' and #catalog<=Identity.MAX_CATALOG then
        for _,article in ipairs(catalog) do
            if visit(article,true) then break end
        end
    end
    if not ((first or wanted) and #articles>0) then
        for _,article in ipairs(registered and registered.articles or {}) do
            if visit(article,false) then break end
        end
    end
    if #articles==0 then return end
    return {book={book_id=id,title=label,cache_dir=book.cache_dir},articles=articles}
end

local function groups(host,account)
    local registered=registered_by_book(host,account)
    if not registered then return end
    local ids={}
    for id in pairs(host.settings:get_book_indexes() or {}) do
        if Accounts.is_account(id) then ids[id]=true end
    end
    for id in pairs(registered) do ids[id]=true end
    local entries={}
    for id in pairs(ids) do
        local row=inspect(host,account,id,registered[id],true)
        if row then entries[#entries+1]=row.book end
    end
    local folded={}
    for _,entry in ipairs(entries) do folded[entry]=Search.prepare(entry.title) or entry.book_id end
    table.sort(entries,function(a,b)
        if folded[a]==folded[b] then return a.book_id<b.book_id end
        return folded[a]<folded[b]
    end)
    return entries
end

local function changed(host)
    host:showInfo(_('The saved article changed or is unavailable. Reopen its article list and try again.'))
end

function M.open(host,view,current)
    local account=host.library_db:accountKey()
    local settings=host.settings
    local scope=settings:get_auth_scope()
    local root=settings.cache_dir
    local function account_current()
        return account and scope and host.settings==settings and settings.cache_dir==root
            and not host._weread_suspended and host.library_db:accountKey()==account and settings:auth_scope_matches(scope)
    end
    local function active() return current() and account_current() end
    if not active() then host:showInfo(_('No public accounts have downloaded articles.'));return false end
    local function scan(owner,valid,task,done)
        return Open.start(host,owner,valid,task,done,{
            shelf_owner=view,message=_('Checking downloaded articles…\nTap or press a key to cancel.'),
        })
    end
    local function check(id,first,wanted)
        local registered=registered_by_book(host,account,id)
        if registered then return inspect(host,account,id,registered[id],first,wanted) end
    end
    local chooser
    local function picker_current() return active() and Popup.current(view,chooser) and chooser~=nil end
    local function show_group(id)
        local function ready() return picker_current() and not chooser._shelf_popup end
        if not ready() or host.busy_message then return end
        return scan(chooser,ready,function() return check(id) end,function(result)
            if not result then return changed(host) end
            local articles,proofs={},{}
            for _,row in ipairs(result.articles) do
                articles[#articles+1]=row.article;proofs[row.article]=row.copy
            end
            local menu
            local function article_current() return picker_current() and Popup.current(chooser,menu) end
            menu=host:showMPArticleList(result.book,articles,{
                current=article_current,saved=proofs,open=function(proof,source)
                    local function select_current()
                        return article_current() and host._mp_article_list_view==source and not source._shelf_popup
                    end
                    if not select_current() or host.busy_message then return end
                    return scan(source,select_current,function() return check(id,true,proof) end,function(fresh)
                        if not fresh or Open.stamp(proof.path)~=proof.stamp then return changed(host) end
                        return require('weread.ui.mp_record_recovery').open(host,fresh.book,fresh.articles[1].article,proof.path,{
                            context_valid=account_current,
                        })
                    end)
                end,
            })
            if menu then Popup.show(chooser,menu,function() end) end
        end)
    end
    return scan(view,function() return active() and not view._shelf_popup end,function()
        return groups(host,account)
    end,function(entries)
        if not entries then return host:showInfo(_('Could not check downloaded articles. Try again.')) end
        local items={}
        for _,book in ipairs(entries) do
            items[#items+1]={text=book.title,callback=function() show_group(book.book_id) end}
        end
        chooser=host:showList(_('Downloaded articles'),items,_('No public accounts have downloaded articles.'))
        if not chooser then return end
        local closed=chooser.onCloseWidget
        chooser.onCloseWidget=function(widget,...)
            widget._shelf_closed=true
            Popup.close(widget)
            if closed then return closed(widget,...) end
        end
        Popup.show(view,chooser,function() end)
    end)
end

return M
