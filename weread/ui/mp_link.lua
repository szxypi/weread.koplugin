-- Link lookup uses the native worker; local imports remain account scoped.
local Model=require('weread.lib.mp_link')
local Store=require('weread.lib.mp_link_store')
local Access=require('weread.lib.read_access')
local Identity=require('weread.lib.mp_cache_identity')
local Network=require('weread.lib.network_link')
local Open=require('weread.ui.cached_chapter_open')
local Popup=require('weread.ui.shelf_popup')
local Query=require('weread.lib.search_query')
local Search=require('weread.lib.shelf_search')
local Text=require('weread.lib.utf8_text')
local UI=require('ui/uimanager')
local _=require('weread.lib.plugin_util').tr
local M={}
local function cancel_list(host)
    local job=host._mp_link_list_job;host._mp_link_list_job=nil
    if job then Open.cancel(host,job) end
end
function M.cancel(host)
    local job=host.mp_link_job;host.mp_link_job=nil
    if job and host.mp_link_worker then host.mp_link_worker:cancel() end
    if job and host.busy_message==job.busy then host:closeBusy() end
    cancel_list(host)
    local menu=host._mp_link_menu;host._mp_link_menu=nil
    if menu then UI:close(menu) end
end
local function text_error(host)
    host:showInfo(_('Could not import this article. Check the link, E-Ink login, network and storage, then try again.'))
end
local function cached_book(settings,id,account)
    local saved,conflict=Access.load_cached_book(settings,id)
    if saved and not (saved._library_account_key and saved._library_account_key~=account) then return saved end
    return nil,conflict
end

local function article_title(value)
    if value~='' and Model.title(value) then return value end
end

local function article_directory(saved)
    local articles=saved and saved.mp_articles
    if type(articles)=='table' and #articles<=Identity.MAX_CATALOG then return articles end
    return {}
end

local function read_articles(settings,library,account)
    local rows=Store.list_saved(library,account)
    if not rows then return end
    local groups,ids={},{}
    for _,row in ipairs(rows) do
        local group=groups[row.book_id]
        if not group then
            group={};groups[row.book_id]=group;ids[#ids+1]=row.book_id
        end
        group[row.review_id]=row
    end
    local titles={}
    for first=1,#ids,20 do
        local batch={unpack(ids,first,math.min(first+19,#ids))}
        for id,name in pairs(library:getBookTitles(batch)) do
            if Text.valid(name,1024) then titles[id]=name end
        end
    end
    for _,id in ipairs(ids) do
        local group=groups[id]
        local saved=cached_book(settings,id,account)
        local name=titles[id] or saved and Text.valid(saved.title,1024) and saved.title
        local remaining=0
        for _,row in pairs(group) do row.account_title=name or nil;remaining=remaining+1 end
        for _,article in ipairs(article_directory(saved)) do
            local row=type(article)=='table' and group[article.reviewId]
            local title=row and article_title(article.title)
            if title then
                row.title=title;group[article.reviewId]=nil
                remaining=remaining-1
                if remaining==0 then break end
            end
        end
    end
    return rows
end

local function start_list_task(host,owner,current,task,done,message)
    local job={}
    host._mp_link_list_job=job
    local function active() return host._mp_link_list_job==job and current() end
    local function finish() if host._mp_link_list_job==job then host._mp_link_list_job=nil end end
    local started=Open.start(host,job,active,task,function(value)
        finish()
        done(value)
    end,{shelf_owner=owner,message=_(message),on_cancel=finish,on_stale=finish})
    if not started then finish() end
    return started
end

function M.list(host,owner,current)
    if not current() or host._weread_suspended or host.busy_message then return false end
    M.cancel(host)
    local settings,library=host.settings,host.library_db
    local account=library and library:accountKey()
    local root=settings.cache_dir
    local menu
    local function active()
        return account and not host._weread_suspended and current() and host.settings==settings
            and settings.cache_dir==root and host.library_db==library and library:accountKey()==account
            and host._mp_link_menu==menu and (not menu and not owner._shelf_popup or Popup.current(owner,menu))
    end
    if not account then host:showInfo(_('No imported articles.'));return false end
    local function show(rows)
        if not rows then host:showInfo(_('Could not read imported articles.'));return end
        if #rows==0 then host:showInfo(_('No imported articles.'));return end
        local items,unfiltered,fold
        local query=''
        local function ready()
            return active() and not menu._shelf_popup and not host._mp_link_list_job and not host.busy_message
        end
        local function select_article(row,label)
            start_list_task(host,owner,active,function()
                local saved,conflict=cached_book(settings,row.book_id,account)
                if conflict then return end
                local book={book_id=row.book_id,title=label,cache_dir=saved and saved.cache_dir}
                local article={reviewId=row.review_id,bookId=row.book_id,title=row.title}
                book.mp_articles=article_directory(saved)
                for _,entry in ipairs(book.mp_articles) do
                    if type(entry)=='table' and entry.reviewId==row.review_id and article_title(entry.title) then
                        article.title=entry.title;break
                    end
                end
                local path,reason=require('weread.lib.content').mp_article_cached_path(settings,book,article)
                return {article=article,cache_dir=book.cache_dir,path=path,stamp=Open.stamp(path),reason=reason}
            end,function(copy)
                if not copy or copy.path and (not copy.stamp or copy.stamp~=Open.stamp(copy.path)) then
                    host:showInfo(_('Could not check downloaded articles. Try again.'));return
                end
                local book={book_id=row.book_id,title=label,cache_dir=copy.cache_dir}
                if copy.path then
                    require('weread.ui.mp_record_recovery').open(host,book,copy.article,copy.path,{context_valid=active})
                elseif not Network.available(host) then
                    host:showInfo(_(copy.reason and 'Could not check downloaded articles. Try again.'
                        or 'This article is not saved on this device. Connect to download it.'))
                else
                    host:downloadMPArticleAndRead(book,copy.article)
                end
            end,'Checking downloaded articles…\nTap or press a key to cancel.')
        end
        local function build()
            local result={}
            local needle=Search.prepare(query)
            local terms=needle and Search.terms(needle)
            if needle and not fold then fold=Search.cached_fold() end
            for index,row in ipairs(rows) do
                local name=row.account_title or _('Public Account')
                local title=row.title~='' and row.title or _('Article')..' '..tostring(#rows-index+1)
                if not needle or Search.matches({title=title,author=name,book_id=row.review_id},needle,terms,fold) then
                    result[#result+1]={text=title,post_text=name,callback=function()
                        if items==result and ready() then select_article(row,name) end
                    end}
                end
            end
            if #result==0 then result[1]={text=_('No matching articles.'),select_enabled=false} end
            return result
        end
        items=build()
        menu=host:showList(_('Imported articles'),items,nil,{left_icon='appbar.search'})
        if not menu then return end
        host._mp_link_menu=menu
        local function prompt()
            if not ready() then return true end
            local dialog
            local function submit(value)
                if not active() or not Popup.current(menu,dialog) then return end
                local next_query=Query.trim(value)
                if not Text.valid(next_query,1024,true) then host:showInfo(_('Search text is too long or invalid.'));return end
                Popup.close(menu)
                if query==next_query then return end
                if query=='' then
                    local focus=menu:getFocusItem()
                    unfiltered={first=menu:getFirstVisibleItemIndex(),focus=focus and focus.entry and focus.idx}
                end
                query=next_query
                local position=query=='' and unfiltered or nil
                items=build()
                menu.itemnumber=position and position.focus or nil
                menu:switchItemTable(nil,items,position and (position.focus or position.first),nil,query)
                menu.itemnumber=nil
            end
            dialog=require('ui/widget/inputdialog'):new{title=_('Find imported articles'),input=query,input_type='text',buttons={{
                {text=_('Clear'),callback=function() submit('') end},
                {text=_('Search'),is_enter_default=true,callback=function() submit(dialog:getInputText()) end},
                {text=_('Cancel'),id='close',callback=function() if Popup.current(menu,dialog) then Popup.close(menu) end end},
            }}}
            Popup.show(menu,dialog,function(widget) host:showInputDialog(widget) end)
            return true
        end
        menu.onLeftButtonTap=prompt
        menu.onImportedArticleSearch=prompt
        if menu.key_events then
            menu.key_events.LeftButtonTap=nil
            menu.key_events.ImportedArticleSearch={{'Menu'}}
        end
        local closed=menu.onCloseWidget
        menu.onCloseWidget=function(instance,...)
            instance._shelf_closed=true
            Popup.close(instance)
            if host._mp_link_menu==instance then host._mp_link_menu=nil;cancel_list(host) end
            if closed then return closed(instance,...) end
        end
        Popup.show(owner,menu,function() end)
    end
    return start_list_task(host,owner,active,function() return read_articles(settings,library,account) end,show,
        'Loading articles…\nTap or press a key to cancel.')
end
function M.accounts(host,owner,current)
    if not current() then return end
    M.cancel(host)
    local account=host.library_db and host.library_db:accountKey()
    local rows=Store.list(host.library_db,account)
    if not rows then text_error(host);return end
    local selected,entries={},{}
    local function add(id,title,detail)
        if not require('weread.lib.shelf_membership_write').is_account(id) or selected[id] then return end
        selected[id]=true;entries[#entries+1]={id=id,title=title,detail=detail}
    end
    for _i,book in ipairs(host.shelf_mp or {}) do
        if type(book)=='table' then add(book.book_id or book.bookId,book.title or _('Public Account'),'') end
    end
    for _i,row in ipairs(rows) do
        local saved=host.settings:get('books',{})[row.book_id]
        local title=type(saved)=='table' and type(saved.title)=='string' and saved.title~='' and saved.title
            or _('Public account from imported article')
        add(row.book_id,title,row.title)
    end
    if #entries==0 then host:showInfo(_('No public accounts to manage.'));return end
    local items,menu={}
    for _,entry in ipairs(entries) do
        items[#items+1]={text=entry.title,post_text=entry.detail,callback=function()
            if not current() or host._mp_link_menu~=menu or host.library_db:accountKey()~=account then return end
            require('weread.ui.shelf_state').show(host,entry.id)
        end}
    end
    if host._mp_link_menu then UI:close(host._mp_link_menu) end
    menu=host:showList(_('Manage public account subscriptions'),items,_('No public accounts to manage.'))
    host._mp_link_menu=menu
    if menu then
        local previous=menu.onCloseWidget
        menu.onCloseWidget=function(instance,...)
            if host._mp_link_menu==instance then host._mp_link_menu=nil end
            if previous then return previous(instance,...) end
        end
    end
end
function M.start(host,owner,current,url)
    if not current() then return false end
    M.cancel(host)
    if not host:isNetworkConnected() then host:showOffline(_('Import article link'));return false end
    local account=host.library_db and host.library_db:accountKey()
    local ok,input=pcall(Model.capture,host.settings,url)
    if not account or not ok or not input then text_error(host);return false end
    local job={account=account,input=input,started=os.time()};host.mp_link_job=job
    local function active()
        local age=os.time()-job.started
        return host.mp_link_job==job and current() and host.library_db:accountKey()==account
            and age>=0 and age<=120 and Model.matches(host.settings,input)
    end
    host:showBusy(_('Resolving article link…\nTap or press a key to cancel.'),function()
        if host.mp_link_job==job then M.cancel(host) end
    end)
    job.busy=host.busy_message
    if not host.mp_link_worker then
        local made,worker=pcall(function() return require('weread.lib.memory_worker'):new{scheduler=UI,codec=host.client,max_bytes=Model.MAX_RESULT} end)
        if not made then M.cancel(host);text_error(host);return false end
        host.mp_link_worker=worker
    end
    local started,accepted=pcall(host.mp_link_worker.start,host.mp_link_worker,
        function() return Model.read(host.client,host.settings,input) end,function(result)
            if not active() then if host.mp_link_job==job then M.cancel(host) end;return end
            M.cancel(host)
            if type(result)~='table' or result.ok~=true or not Store.identity(result.book_id,result.review_id) or not Model.title(result.title) then
                text_error(host);return
            end
            if not Store.add(host.library_db,account,result.book_id,result.review_id,result.title) then text_error(host);return end
            M.list(host,owner,current)
        end)
    if not started or not accepted then M.cancel(host);text_error(host);return false end
    return true
end
function M.dialog(host,owner,current)
    if not current() then return end
    local dialog
    dialog=require('ui/widget/inputdialog'):new{
        title=_('Import article link'),input='',input_type='text',buttons={{
            {text=_('Cancel'),callback=function() if Popup.current(owner,dialog) then Popup.close(owner) end end},
            {text=_('Import'),is_enter_default=true,callback=function()
                if not current() or not Popup.current(owner,dialog) then return end
                local value=dialog:getInputText();Popup.close(owner);M.start(host,owner,current,value)
            end},
        }},
    }
    Popup.show(owner,dialog,function(widget) host:showInputDialog(widget) end)
end
return M
