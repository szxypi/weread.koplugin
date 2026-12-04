-- The download page only offers saved public articles associated with the active library.
local Access=require('weread.lib.read_access')
local Accounts=require('weread.lib.shelf_membership_write')
local Identity=require('weread.lib.mp_cache_identity')
local Downloads=require('weread.lib.mp_saved_article_store')
local Search=require('weread.lib.shelf_search')
local Text=require('weread.lib.utf8_text')
local Query=require('weread.lib.search_query')
local Saved=require('weread.ui.mp_reader_saved')
local Open=require('weread.ui.cached_chapter_open')
local Popup=require('weread.ui.shelf_popup')
local Scope=require('weread.ui.page_scope')
local UI=require('ui/uimanager')
local Util=require('weread.lib.plugin_util')
local _,T=Util.tr,Util.T
local M={}
local SEARCH_RESULTS_PER_BATCH=60
local ARTICLE_BODIES_PER_BATCH=12
local ARTICLE_CANDIDATES_PER_BATCH=120

local function title(value)
    if Text.valid(value,4096) then return value end
end

local function inspect(host,account,id,registered,first,wanted,query)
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
    local function verify(article,allow_legacy,key)
        if not key or seen[key] or wanted and wanted.key~=key then return end
        local ok,copy=pcall(Saved.cached_copy,host.settings,book,article,#articles+1,key,wanted and wanted.exact and wanted.path)
        if not ok or not copy or not allow_legacy and copy.reason=='legacy' then return end
        if wanted and (copy.path~=wanted.path or copy.stamp~=wanted.stamp) then return end
        copy.exact=wanted and wanted.exact or nil
        seen[key]=true
        if query and query.read_body then
            query.copies=query.copies+1
            local text=query.read_body(copy,Open.stamp)
            if text==nil then return end
            query.checked=query.checked+1
            if not Search.matches({title=text},query.needle,query.terms,query.normalize) then return end
        end
        articles[#articles+1]={copy=copy,article={reviewId=article.reviewId,originalId=article.originalId,
            bookId=article.bookId,title=title(article.title),createTime=tonumber(article.createTime)}}
        return first or wanted or query and #articles>=query.limit
    end
    local function walk(visitor)
        if type(catalog)=='table' and #catalog<=Identity.MAX_CATALOG then
            for _,article in ipairs(catalog) do
                if visitor(article,true,Identity.key(book,article)) then return end
            end
        end
        for _,article in ipairs(registered and registered.articles or {}) do
            if visitor(article,false,Identity.key(book,article)) then return end
        end
    end
    if query then
        local candidates={}
        walk(function(article,allow_legacy,key)
            if key and (not query.after or key>query.after)
                and (query.read_body or Search.matches({title=title(article.title) or _('Article'),author=label},
                    query.needle,query.terms,query.normalize)) then
                candidates[#candidates+1]={article=article,allow_legacy=allow_legacy,key=key,order=#candidates+1}
            end
        end)
        -- The key is the cursor, independent of title or catalog order changes.
        table.sort(candidates,function(a,b)
            return a.key<b.key or a.key==b.key and a.order<b.order
        end)
        if query.read_body then
            local previous,tried
            for _,candidate in ipairs(candidates) do
                local key=candidate.key
                if key~=previous then
                    if query.copies==ARTICLE_BODIES_PER_BATCH or query.visited==ARTICLE_CANDIDATES_PER_BATCH then
                        query.more=query.cursor
                        break
                    end
                    query.visited=query.visited+1
                    query.cursor={id=id,key=key}
                    previous,tried=key,{}
                end
                -- Try at most one catalog and one registered row per identity.
                local allow_legacy=candidate.allow_legacy
                if not seen[key] and not tried[allow_legacy] then
                    tried[allow_legacy]=true
                    verify(candidate.article,allow_legacy,key)
                end
            end
        else
            for _,candidate in ipairs(candidates) do
                if verify(candidate.article,candidate.allow_legacy,candidate.key) then break end
            end
        end
    else
        walk(verify)
    end
    if #articles==0 then return end
    return {book={book_id=id,title=label,cache_dir=book.cache_dir},articles=articles}
end

local function account_ids(host,registered)
    local ids={}
    for id in pairs(host.settings:get_book_indexes() or {}) do
        if Accounts.is_account(id) then ids[id]=true end
    end
    for id in pairs(registered) do ids[id]=true end
    return ids
end

local function inspect_receipt(host,account,registered,receipt)
    registered=registered or Downloads.candidates(host.library_db,account,receipt.book_id,receipt.key)
    if not registered then return end
    local wanted={key=receipt.key,path=receipt.path,stamp=receipt.stamp,exact=true}
    return inspect(host,account,receipt.book_id,registered[receipt.book_id],true,wanted)
end

local function readable_receipt(host,account,receipt)
    local exact=inspect_receipt(host,account,nil,receipt)
    if exact then
        local root=require('weread.lib.content').book_resolved_dir(host.settings,receipt.book_id,exact.book)
        if require('weread.lib.mp_cache_versions').current_readable(root,receipt.key,receipt.path) then
            return exact
        end
    end
end

local function registered_resume(host,account,receipt)
    -- A receipt can identify the failed open, but only an account-owned
    -- download registration can authorize looking for a separate version.
    local groups=Downloads.list(host.library_db,account,receipt.book_id,receipt.key)
    local group=groups and groups[receipt.book_id]
    if not group or #group.articles~=1 then return end
    local book,conflict=Access.load_cached_book(host.settings,receipt.book_id)
    if conflict then return end
    return {receipt=receipt,book={book_id=receipt.book_id,title=title(group.title) or _('Public Account'),
        cache_dir=book and book.cache_dir},article=group.articles[1]}
end

local function inspect_recent(host,account,registered,id)
    local receipt=Downloads.recent(host.library_db,account,id)
    if not receipt then return end
    local exact=inspect_receipt(host,account,registered,receipt)
    if exact then return {receipt=receipt,book=exact.book,article=exact.articles[1].article} end
    local candidate=registered_resume(host,account,receipt)
    if not candidate then return end
    local root=require('weread.lib.content').book_resolved_dir(host.settings,receipt.book_id,candidate.book)
    if require('weread.lib.mp_cache_versions').may_have_versions(root,receipt.key) then return candidate end
end

local function inspect_home_resume(host,account)
    local receipt=Downloads.recent(host.library_db,account)
    if not receipt then return end
    local exact=readable_receipt(host,account,receipt)
    if exact then return {exact=exact} end
    return registered_resume(host,account,receipt)
end

local function matches_latest(library,account,id,proof)
    local recent=Downloads.recent(library,account)
    return recent and recent.book_id==id and recent.key==proof.key
        and recent.path==proof.path and recent.stamp==proof.stamp
end

local function account_scope(host)
    local library,settings=host.library_db,host.settings
    local account=library:accountKey()
    local scope,root=settings:get_auth_scope(),settings.cache_dir
    return account,function()
        return account and scope and host.library_db==library and host.settings==settings and settings.cache_dir==root
            and not host._weread_suspended and library:accountKey()==account and settings:auth_scope_matches(scope)
    end
end

local function recent_unavailable(host)
    host:showInfo(_('The last downloaded article is unavailable. Choose an article from Downloaded articles.'))
    return false
end

function M.resume_recent(host)
    local view=host.shelf_view
    if not view or view._discovery_tab~='home' or host.busy_message or host._cached_chapter_open then return false end
    local account,account_current=account_scope(host)
    local page_current=Scope.capture(host,view)
    local ui,session=host.ui,host._reader_session_gen
    local document=ui and ui.document
    local function owner_current()
        return account_current() and host.ui==ui and (ui and ui.document)==document
            and host._reader_session_gen==session
    end
    local function current()
        local top,job=UI:getTopmostVisibleWidget(),host._cached_chapter_open
        return page_current() and not view._shelf_popup
            and (top==view or job and job.owner==view and top==job.busy)
    end
    if not current() then return false end
    if not account_current() then return recent_unavailable(host) end
    local fs=require('libs/libkoreader-lfs')
    local function stamp(path)
        if fs.symlinkattributes(path,'mode')=='file' then return Open.stamp(path) end
    end
    return Open.start(host,view,function() return account_current() and current() end,function()
        return inspect_home_resume(host,account)
    end,function(result)
        if not result or not (result.exact or result.receipt) then return recent_unavailable(host) end
        if result.receipt then
            local receipt=result.receipt
            local function context_valid(closed)
                return owner_current() and matches_latest(host.library_db,account,receipt.book_id,receipt)
                    and (closed and not host.shelf_view or not closed and page_current())
            end
            if not context_valid() then return false end
            return require('weread.ui.mp_article_actions').saved_versions(host,result.book,result.article,{
                view=view,receipt=receipt,context_valid=context_valid,
                subtitle=_('Last read version unavailable. Choose a saved copy.'),
                on_unavailable=function() return recent_unavailable(host) end,
                on_closed_failure=function() host:showHome(nil,nil,nil,true) end,
            })
        end
        local exact=result.exact
        local row=exact.articles[1]
        local id,copy=exact.book.book_id,row.copy
        local function verified()
            return owner_current() and stamp(copy.path)==copy.stamp
                and matches_latest(host.library_db,account,id,copy)
        end
        if not verified() then return recent_unavailable(host) end
        return require('weread.ui.mp_record_recovery').open(host,exact.book,row.article,copy.path,{
            -- A legacy recovery can deliberately close Home. Its own job tracks
            -- that transition while the exact original receipt stays current.
            context_valid=verified,
            open_file=function(selected)
                local expected=selected==copy.path and copy.stamp or stamp(selected)
                if not expected then return recent_unavailable(host) end
                local opening_from_home=host.shelf_view==view and current()
                local epoch=host.discovery_epoch or 0
                return Saved.open_and_remember(host,exact.book,row.article,selected,function(closed)
                    if verified() and stamp(selected)==expected then return true end
                    if owner_current() then
                        if closed and opening_from_home and not host.shelf_view and host.discovery_epoch==epoch+1 then
                            host:showHome(nil,nil,nil,true)
                        end
                        return recent_unavailable(host)
                    end
                    return false
                end)
            end,
        })
    end,{shelf_owner=view,max_bytes=65536,message=_('Checking downloaded articles…\nTap or press a key to cancel.')})
end

local function groups(host,account)
    local registered=Downloads.candidates(host.library_db,account)
    if not registered then return end
    local entries={}
    for id in pairs(account_ids(host,registered)) do
        local row=inspect(host,account,id,registered[id],true) or inspect_recent(host,account,registered,id)
        if row then entries[#entries+1]=row.book end
    end
    local folded={}
    for _,entry in ipairs(entries) do folded[entry]=Search.prepare(entry.title) or entry.book_id end
    table.sort(entries,function(a,b)
        if folded[a]==folded[b] then return a.book_id<b.book_id end
        return folded[a]<folded[b]
    end)
    return {entries=entries,resume=inspect_recent(host,account,registered)}
end

local function search(host,account,keyword,cursor,body)
    local registered=Downloads.candidates(host.library_db,account)
    if not registered then return end
    local ids={}
    for id in pairs(account_ids(host,registered)) do
        if not cursor or id>=cursor.id then ids[#ids+1]=id end
    end
    table.sort(ids)
    local needle=Search.prepare(keyword)
    local query={needle=needle,terms=Search.terms(needle),normalize=Search.cached_fold()}
    if body then
        query.read_body=require('weread.lib.mp_article_text').read
        query.visited,query.copies,query.checked=0,0,0
    end
    local matches={}
    for _,id in ipairs(ids) do
        query.after=cursor and id==cursor.id and cursor.key or nil
        query.limit=SEARCH_RESULTS_PER_BATCH+1-#matches
        local result=inspect(host,account,id,registered[id],false,nil,query)
        for _,row in ipairs(result and result.articles or {}) do
            if #matches==SEARCH_RESULTS_PER_BATCH then
                local last=matches[#matches]
                return {matches=matches,after={id=last.id,key=last.proof.key}}
            end
            matches[#matches+1]={id=id,label=result.book.title,title=row.article.title,proof=row.copy}
        end
        if query.more then break end
    end
    return {matches=matches,after=query.more,checked=query.checked,skipped=body and query.copies-query.checked or nil}
end

local function changed(host)
    host:showInfo(_('The saved article changed or is unavailable. Reopen its article list and try again.'))
end

local function page_scope(menu,current)
    local page,items,revision=menu.page,menu.item_table,menu._mp_page_revision
    return function()
        return not menu._shelf_closed and menu.page==page and menu.item_table==items
            and menu._mp_page_revision==revision and current()
    end
end

local function watch_page(host,menu)
    local function visible_action(action)
        return function(widget,row,...)
            local index=row and row.idx
            if index and row.select_enabled~=false and not widget._shelf_closed and not widget._shelf_popup
                and widget.item_table[index]==row and widget:getPageNumber(index)==widget.page then
                return action(widget,row,...)
            end
            return true
        end
    end
    menu.onMenuChoice=visible_action(menu.onMenuChoice)
    menu.onMenuHold=visible_action(menu.onMenuHold)
    local goto_page=menu.onGotoPage
    menu.onGotoPage=function(widget,page,...)
        if widget.page~=page then
            -- Coming back to the same page cannot revive the previous request.
            widget._mp_page_revision=(widget._mp_page_revision or 0)+1
            Open.cancel(host,widget)
            if widget._shelf_popup and widget._shelf_popup==host._mp_versions_menu then Popup.close(widget) end
        end
        return goto_page(widget,page,...)
    end
end

local function add_search(host,chooser,picker_current,run_search,open_verified,export_verified,search_state)
    local prompt, find
    local function current(source)
        return picker_current() and (source==chooser or Popup.current(chooser,source))
    end
    local function show_results(state,batch,result)
        local menu
        local keyword,body=state.keyword,state.body
        local next_batch=batch+1
        local previous_cursor,after=state.cursors[next_batch],result.after
        if previous_cursor and (not after or previous_cursor.id~=after.id or previous_cursor.key~=after.key) then
            -- Later positions belong to the old continuation when a boundary changes.
            local index=next_batch
            while state.cursors[index] do
                state.cursors[index],state.positions[index]=nil,nil
                index=index+1
            end
        end
        state.cursors[next_batch]=after
        local function ready() return current(menu) end
        local function turn(target)
            local focus=menu:getFocusItem()
            state.positions[batch]={page=menu.page,key=focus and focus.entry and focus.entry.position_key}
            return find(menu,state,target)
        end
        local items={}
        if batch>1 then
            items[1]={text=_('Previous results'),position_key='previous',callback=function() turn(batch-1) end}
        end
        if body then
            items[#items+1]={text=T(_('Article bodies searched: %1. Copies skipped: %2.'),result.checked,result.skipped),
                select_enabled=false}
        end
        if #result.matches==0 then
            items[#items+1]={text=_(body and 'No matching articles in this batch.' or 'No matching articles.'),
                select_enabled=false}
        end
        for _,match in ipairs(result.matches) do
            local proof=match.proof
            items[#items+1]={text=match.title or _('Article'),mandatory=match.label,
                position_key=proof.key..'\0'..proof.path..'\0'..proof.stamp,
                callback=function() open_verified(match.id,proof,menu,ready) end,
                export=function() export_verified(match.id,proof,menu,ready) end}
        end
        if after then
            items[#items+1]={text=_(body and 'Continue searching article text' or 'More results'),
                position_key='next',callback=function() turn(next_batch) end}
        end
        local subtitle=body and T(_('Article text: %1'),keyword) or keyword
        menu=host:showList(_('Search results'),items,nil,{left_icon='appbar.search',subtitle=subtitle})
        if not menu then return end
        local position=state.positions[batch]
        if position then
            local page=math.min(position.page,menu.page_num)
            if position.key then
                for index,item in ipairs(items) do
                    if item.position_key==position.key then
                        menu.itemnumber=index
                        page=menu:getPageNumber(index)
                        break
                    end
                end
            end
            menu:onGotoPage(page)
        end
        menu.onMenuHold=function(_,row)
            if row and row.export then row.export() end
            return true
        end
        watch_page(host,menu)
        menu.onLeftButtonTap=function() return prompt(menu,keyword,body,state) end
        local closed=menu.onCloseWidget
        menu.onCloseWidget=function(widget,...)
            widget._shelf_closed=true
            Open.cancel(host,widget);Popup.close(widget)
            if closed then return closed(widget,...) end
        end
        Popup.show(chooser,menu,function() end)
    end
    find=function(source,state,batch)
        local ready=page_scope(source,function() return current(source) and not source._shelf_popup end)
        if not ready() or host.busy_message then return end
        local cursor=state.cursors[batch]
        if batch>1 and not cursor then return end
        return run_search(source,ready,state.keyword,cursor,state.body,function(result)
            if not result then return host:showInfo(_('Could not check downloaded articles. Try again.')) end
            search_state.query,search_state.body=state.keyword,state.body
            show_results(state,batch,result)
        end)
    end
    prompt=function(source,keyword,body,state)
        if not current(source) or source._shelf_popup or host.busy_message then return true end
        Open.cancel(host,source)
        local page_current=page_scope(source,function() return current(source) end)
        local dialog
        local function submit(search_body)
            if not page_current() or not Popup.current(source,dialog) then return end
            local query=Query.trim(dialog:getInputText())
            if not Text.valid(query,1024,true) then host:showInfo(_('Search text is too long or invalid.'));return end
            Popup.close(source)
            if query=='' or state and query==keyword and search_body==body then return end
            find(source,{keyword=query,body=search_body,cursors={},positions={}},1)
        end
        dialog=require('ui/widget/inputdialog'):new{
            title=_('Find downloaded articles'),input=keyword,input_type='text',
            buttons={{
                {text=_('Cancel'),id='close',callback=function()
                    if Popup.current(source,dialog) then Popup.close(source) end
                end},
                {text=_('Search'),is_enter_default=not body,callback=function() submit(false) end},
            },{{text=_('Search article text'),is_enter_default=body,callback=function() submit(true) end}}},
        }
        Popup.show(source,dialog,function(widget) host:showInputDialog(widget) end)
        return true
    end
    chooser.onLeftButtonTap=function() return prompt(chooser,search_state.query,search_state.body) end
end

local function menu_position(menu)
    local focus=menu:getFocusItem()
    return {first=menu:getFirstVisibleItemIndex(),focus=focus and focus.entry and focus.idx}
end

function M.open(host,view,current,restore)
    local account,account_current=account_scope(host)
    local function active() return current() and account_current() end
    if not active() then host:showInfo(_('No public accounts have downloaded articles.'));return false end
    local function scan(owner,valid,task,done)
        return Open.start(host,owner,valid,task,done,{
            shelf_owner=view,message=_('Checking downloaded articles…\nTap or press a key to cancel.'),
        })
    end
    local function check(id,first,wanted)
        local registered=Downloads.candidates(host.library_db,account,id)
        if registered then return inspect(host,account,id,registered[id],first,wanted) end
    end
    local chooser
    local chooser_result
    local search_state=restore and restore.search or {query='',body=false}
    local function picker_current() return active() and Popup.current(view,chooser) and chooser~=nil end
    local function use_verified(id,proof,source,select_current,action)
        local page_current=page_scope(source,select_current)
        local function ready() return page_current() and not source._shelf_popup end
        if not ready() or host.busy_message then return end
        return scan(source,ready,function()
            return check(id,true,proof)
        end,function(fresh)
            if not fresh or Open.stamp(proof.path)~=proof.stamp then return changed(host) end
            return action(fresh.book,fresh.articles[1].article,page_current)
        end)
    end
    local function open_verified(id,proof,source,select_current)
        return use_verified(id,proof,source,select_current,function(book,article)
            return require('weread.ui.mp_record_recovery').open(host,book,article,proof.path,{
                context_valid=function()
                    return account_current()
                end,
            })
        end)
    end
    local function export_verified(id,proof,source,select_current)
        return use_verified(id,proof,source,select_current,function(book,article,page_current)
            return require('weread.ui.mp_export').show(host,book,article,nil,{
                menu=source,path=proof.path,current=page_current,
                verify=function() return check(id,true,proof)~=nil end,
            })
        end)
    end
    local function open_recent(resume,id,source,select_current,group_restore)
        local page_current=page_scope(source,select_current)
        local function ready() return page_current() and not source._shelf_popup end
        if not ready() or host.busy_message then return end
        local receipt=resume.receipt
        local function reaffirm()
            if id then return Downloads.is_recent(host.library_db,account,id,receipt) end
            return matches_latest(host.library_db,account,receipt.book_id,receipt)
        end
        local ui,session,epoch=host.ui,host._reader_session_gen,host.discovery_epoch or 0
        local document=ui and ui.document
        local function owner_current()
            return account_current() and host.ui==ui and (ui and ui.document)==document
                and host._reader_session_gen==session
        end
        local downloads_return=view._capture_download_return and view:_capture_download_return()
        local browse={result=chooser_result,position=menu_position(chooser),search=search_state,group=group_restore}
        local function closed_current()
            return owner_current() and not host.shelf_view and not host._mp_article_list_view
                and host.discovery_epoch==epoch+1
        end
        local function restore_closed()
            if not downloads_return or not closed_current() then return end
            downloads_return()
            local restored=host.shelf_view
            if restored and restored._discovery_tab=='downloads' then
                return M.open(host,restored,Scope.capture(host,restored),browse)
            end
        end
        return scan(source,ready,function()
            if not reaffirm() then return end
            local exact=readable_receipt(host,account,receipt)
            return exact and {exact=exact} or registered_resume(host,account,receipt)
        end,function(result)
            if not result or not reaffirm() then return changed(host) end
            if result.receipt then
                return require('weread.ui.mp_article_actions').saved_versions(host,result.book,result.article,{
                    view=source,receipt=receipt,
                    context_valid=function(closed)
                        if not closed then return page_current() and reaffirm() end
                        if not closed_current() then return false end
                        if reaffirm() then return true end
                        restore_closed()
                        return changed(host)
                    end,
                    subtitle=_('Last read version unavailable. Choose a saved copy.'),
                    on_closed_failure=restore_closed,
                })
            end
            local exact=result.exact
            local row=exact.articles[1]
            local function verified()
                return owner_current() and reaffirm() and Open.stamp(receipt.path)==receipt.stamp
            end
            if not verified() then return changed(host) end
            return require('weread.ui.mp_record_recovery').open(host,exact.book,row.article,receipt.path,{
                context_valid=verified,
                open_file=function(path)
                    local expected=path==receipt.path and receipt.stamp or Open.stamp(path)
                    return Saved.open_and_remember(host,exact.book,row.article,path,function(closed)
                        if expected and verified() and Open.stamp(path)==expected then return true end
                        if closed then restore_closed() end
                        if owner_current() then changed(host) end
                        return false
                    end)
                end,
            })
        end)
    end

    local function show_group_result(id,result,page_current,browse)
        local articles,proofs={},{}
        for _,row in ipairs(result.articles) do
            articles[#articles+1]=row.article;proofs[row.article]=row.copy
        end
        local menu
        local function article_current() return page_current() and Popup.current(chooser,menu) end
        local function selected(source) return article_current() and host._mp_article_list_view==source end
        local resume=result.resume
        local shortcut=resume and {title=resume.article.title,open=function(source,article_browse)
            return open_recent(resume,id,source,function() return selected(source) end,{
                id=id,result=result,browse=article_browse,
            })
        end}
        menu=host:showMPArticleList(result.book,articles,{
            current=article_current,saved=proofs,resume=shortcut,open=function(proof,source)
                return open_verified(id,proof,source,function() return selected(source) end)
            end,
            export=function(proof,source,select_current)
                return export_verified(id,proof,source,select_current)
            end,
        },browse)
        if menu then
            watch_page(host,menu)
            Popup.show(chooser,menu,function() end)
        end
    end

    local function show_group(id)
        local page_current=page_scope(chooser,picker_current)
        local function ready() return page_current() and not chooser._shelf_popup end
        if not ready() or host.busy_message then return end
        return scan(chooser,ready,function()
            local registered=Downloads.candidates(host.library_db,account,id)
            local result=registered and inspect(host,account,id,registered[id])
            local resume=registered and inspect_recent(host,account,registered,id)
            if resume then
                result=result or {book=resume.book,articles={}}
                result.resume=resume
            end
            return result
        end,function(result)
            if not result then return changed(host) end
            show_group_result(id,result,page_current)
        end)
    end
    local function show_chooser(result)
        if not result then return host:showInfo(_('Could not check downloaded articles. Try again.')) end
        chooser_result=result
        local items={}
        local resume=result.resume
        if resume then
            items[1]={text=_('Continue the last downloaded article'),mandatory=resume.article.title or _('Article'),
                callback=function()
                    return open_recent(resume,nil,chooser,picker_current)
                end}
        end
        for _,book in ipairs(result.entries) do
            items[#items+1]={text=book.title,callback=function() show_group(book.book_id) end}
        end
        chooser=host:showList(_('Downloaded articles'),items,_('No public accounts have downloaded articles.'),{left_icon='appbar.search'})
        if not chooser then return end
        local position=restore and restore.position
        if position then
            chooser.itemnumber=position.focus
            chooser:switchItemTable(nil,nil,position.focus or position.first)
            chooser.itemnumber=nil
        end
        watch_page(host,chooser)
        local closed=chooser.onCloseWidget
        chooser.onCloseWidget=function(widget,...)
            widget._shelf_closed=true
            Open.cancel(host,widget);Popup.close(widget)
            if closed then return closed(widget,...) end
        end
        add_search(host,chooser,picker_current,function(source,ready,keyword,cursor,body,done)
            return scan(source,ready,function() return search(host,account,keyword,cursor,body) end,done)
        end,open_verified,export_verified,search_state)
        Popup.show(view,chooser,function() end)
        local group=restore and restore.group
        if group then show_group_result(group.id,group.result,page_scope(chooser,picker_current),group.browse) end
    end
    if restore then return show_chooser(restore.result) end
    return scan(view,function() return active() and not view._shelf_popup end,function()
        return groups(host,account)
    end,show_chooser)
end

return M
