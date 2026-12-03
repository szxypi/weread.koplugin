-- A source article list owns its selection, cache check and paced downloads.
local CacheOpen=require('weread.ui.cached_chapter_open')
local ChapterSearch=require('weread.ui.chapter_search')
local Content=require('weread.lib.content')
local Download=require('weread.ui.mp_download')
local Identity=require('weread.lib.mp_cache_identity')
local Link=require('weread.lib.network_link')
local Popup=require('weread.ui.shelf_popup')
local Query=require('weread.lib.search_query')
local Saved=require('weread.ui.mp_reader_saved')
local Selection=require('weread.lib.mp_batch_selection')
local Store=require('weread.lib.mp_saved_article_store')
local UI=require('ui/uimanager')
local Util=require('weread.lib.plugin_util')
local _,T=Util.tr,Util.T
local M={MAX_SELECTED=Selection.MAX_SELECTED}

local function selection_error(host)
    host:showInfo(_('Could not update the saved article selection. Reopen the list and try again.'))
end

local function record_selection(book,entries,current,plan)
    local keys={}
    for index,entry in ipairs(entries) do
        if Identity.key(book,entry.article)~=entry.key then return end
        keys[index]=entry.key
    end
    local lease=plan.readable and plan.store:lock()
    local recorded=lease and current() and plan.store:replace(lease,plan.state,keys)
    if not recorded then
        if lease then lease:release() end
        return
    end
    plan.state=recorded
    return lease
end

local function saved_selection_current(plan)
    local current,readable=plan.store:read()
    local expected=plan.state
    if not readable or not current or current.revision~=expected.revision or current.target~=expected.target
        or #current.keys~=#expected.keys then return false end
    for index,key in ipairs(expected.keys) do if current.keys[index]~=key then return false end end
    return true
end

local function start(host,source,picker,book,entries,current,updated,interrupted,plan)
    if not current() or picker._shelf_popup or host.busy_message or host._mp_batch_download then return false end
    if not Link.available(host) then host:showOffline(_('Save articles for offline reading'));return false end
    local settings,library=host.settings,host.library_db
    local scope,account=settings:get_auth_scope(),library:accountKey()
    if not scope or not account or not settings:is_cookie_configured() then
        host:showInfo(Download.error_text('login'));return false
    end
    local lease=record_selection(book,entries,current,plan)
    if not lease then selection_error(host);return false end
    local recorded=plan.state
    local total,ready=#entries,0
    local dialog,keep_picker
    local batch={source=source}
    local function title() return T(_('Saving articles: %1/%2'),ready,total) end
    function batch.current()
        return host._mp_batch_download==batch and current() and Popup.current(picker,dialog) and lease:owns()
    end
    function batch.cancel()
        if host._mp_batch_download~=batch then return end
        host._mp_batch_download=nil
        if batch.next then UI:unschedule(batch.next) end
        CacheOpen.cancel(host,batch)
        if host.busy_message==dialog then host.busy_message=nil end
        if Popup.current(picker,dialog) then Popup.close(picker) end
        if not keep_picker and Popup.current(source,picker) then Popup.close(source) end
        lease:release()
    end
    function batch.finish(reason)
        if host._mp_batch_download~=batch then return end
        local live=batch.current()
        if live and not reason then
            local cleared=plan.store:replace(lease,recorded,nil)
            if cleared then plan.state=cleared else reason='selection_storage' end
        end
        keep_picker=live and reason~=nil
        Download.cancel(host)
        if not live then return end
        updated()
        if keep_picker and current() then interrupted() end
        local message=T(_(reason and 'Article saving stopped. Confirmed %1/%2 articles for offline reading.'
            or 'Articles available offline: %1/%2.'),ready,total)
        if reason=='selection_storage' then
            message=message..'\n\n'.._('Could not update the saved article selection. Reopen the list and try again.')
        elseif reason and reason~='cancelled' and reason~='offline' then
            message=message..'\n\n'..Download.error_text(reason)
        end
        host:showInfo(message)
    end
    dialog=require('weread.ui.download_dialog'):new{
        title=title(),progress_max=total,buttons={{{text=_('Cancel'),callback=function() batch.finish('cancelled') end}}},
    }
    function dialog:onClose()
        if host._mp_batch_download==batch then batch.finish('cancelled') end
        return true
    end
    dialog.key_events={Close={{'Back'}}}
    local close=dialog.onCloseWidget
    dialog.onCloseWidget=function(widget,...)
        if host._mp_batch_download==batch then Download.cancel(host) end
        if close then return close(widget,...) end
    end
    host._mp_batch_download=batch
    host.busy_message=dialog
    if not Popup.show(picker,dialog,function(widget) widget:show() end) then Download.cancel(host);return false end

    local cached,launch
    function batch.saved()
        if not batch.current() then Download.cancel(host);return end
        ready=ready+1
        dialog:reportProgress(ready,title())
        if ready==total then batch.finish();return end
        batch.next=function() batch.next=nil;launch() end
        UI:scheduleIn(.35,batch.next)
    end
    launch=function()
        if not batch.current() then Download.cancel(host);return end
        if not Link.available(host) then batch.finish('offline');return end
        local entry=entries[ready+1]
        if Identity.key(book,entry.article)~=entry.key then batch.finish('failed');return end
        local proof=cached[ready+1]
        if proof then
            if CacheOpen.stamp(proof.path)~=proof.stamp then batch.finish('failed');return end
            if proof.reason~='legacy' then
                local ok,saved=pcall(Store.record,library,account,book,entry.article,entry.key)
                if not ok or not saved then batch.finish('library');return end
            end
            batch.saved()
            return
        end
        if not Download.start(host,book,entry.article,{source=source,batch=batch}) and host._mp_batch_download==batch then
            batch.finish('failed')
        end
    end
    return CacheOpen.start(host,batch,batch.current,function()
        local copies={}
        for index,entry in ipairs(entries) do
            copies[index]=Saved.cached_copy(settings,book,entry.article,index,entry.key) or false
        end
        return {copies=copies}
    end,function(result)
        cached=type(result)=='table' and result.copies
        if type(cached)~='table' or #cached~=total then batch.finish('failed');return end
        launch()
    end,{on_stale=function() if host._mp_batch_download==batch then Download.cancel(host) end end})
end

function M.choose(host,source,book,articles,current,updated,query)
    if not current() or source._shelf_popup or host.busy_message then return false end
    local settings,library=host.settings,host.library_db
    local scope=settings:get_auth_scope()
    local account=library:accountKey()
    local id=book.book_id or book.bookId
    local root=Content.book_resolved_dir(settings,id,book)
    local catalog=root..'/articles.json'
    local plan={store=Selection.new(library,account,id,root)}
    if plan.store then plan.state,plan.readable=plan.store:read() end
    local entries,rows,selected={}, {},0
    local duplicated={}
    local first,discard,menu={},nil,nil
    local matches,unfiltered_position
    query=query or ''
    local function pending() return plan.state and plan.state.keys end
    local function same_selection(previous)
        if not previous or plan.state.target~=plan.store.target or #previous~=selected then return false end
        for _,key in ipairs(previous) do
            if duplicated[key] or not (rows[key] and rows[key].selected) then return false end
        end
        return true
    end
    local function caption()
        local previous=pending()
        local count=selected==0 and previous and #previous or selected
        first.text=T(_((same_selection(previous) or selected==0 and previous) and 'Continue saving selected articles (%1)'
            or not Link.available(host) and 'Save article selection for later (%1)'
            or 'Save selected articles (%1)'),count)
        first.dim=count==0
    end
    local function limit() return T(_('Choose up to %1 articles.'),M.MAX_SELECTED) end
    local function subtitle()
        return query=='' and limit() or T(_('Search: %1'),query)
    end
    local function items()
        local list={first}
        if discard then list[#list+1]=discard end
        if matches and #matches==0 then
            list[#list+1]={text=_('No matching articles.'),select_enabled=false}
        else
            for number=1,matches and #matches or #entries do
                list[#list+1]=entries[matches and matches[number] or number]
            end
        end
        return list
    end
    local function picker_current()
        return current() and Popup.current(source,menu) and not host._weread_suspended
            and host.settings==settings and host.library_db==library
    end
    local function target_current()
        if not picker_current() or (book.book_id or book.bookId)~=id or library:accountKey()~=account then return false end
        if scope and not settings:auth_scope_matches(scope) or not scope and settings:get_auth_scope() then return false end
        local index=(settings:get_book_indexes() or {})[id]
        return (type(index)~='table' or Content.book_resolved_dir(settings,id,index)==root)
            and Content.book_resolved_dir(settings,id,book)==root
    end
    local function redraw(index)
        menu.itemnumber=index
        menu:updateItems(nil,true)
        menu.itemnumber=nil
    end
    local function interrupted()
        caption()
        if menu.page==1 then
            local focus=menu:getFocusItem()
            redraw(focus and focus.entry and focus.idx)
        end
    end
    local function show_rows(position)
        local list=items()
        local focus,first_visible
        if position then
            for index,item in ipairs(list) do
                if item==position.focus then focus=index end
                if item==position.first then first_visible=index end
            end
        end
        menu.subtitle=subtitle()
        menu.itemnumber=focus
        menu:switchItemTable(nil,list,focus or first_visible,nil,menu.subtitle)
        menu.itemnumber=nil
    end
    local function ensure_discard()
        if pending() and not discard then discard={text=_('Discard previous article selection')} end
    end
    local function discard_previous()
        if not target_current() or not pending() or menu._shelf_popup or host.busy_message then return end
        local dialog
        dialog=require('ui/widget/confirmbox'):new{
            text=_('Discard the previous article selection?'),keep_dialog_open=true,
            ok_text=_('Discard previous article selection'),cancel_text=_('Cancel'),
            ok_callback=function()
                if not target_current() or not Popup.current(menu,dialog) then return end
                Popup.close(menu)
                local lease=plan.store:lock()
                local cleared=lease and plan.store:replace(lease,plan.state,nil)
                if lease then lease:release() end
                if not cleared then return selection_error(host) end
                plan.state,selected=cleared,0
                for _,row in pairs(rows) do row.selected=nil;row.mandatory='' end
                discard=nil
                caption();show_rows()
            end,
        }
        return Popup.show(menu,dialog)
    end
    local function confirm()
        if not picker_current() or menu._shelf_popup or host.busy_message then return true end
        local previous=pending()
        if selected==0 then
            if previous then
                host:showInfo(_('Previous selection could not be restored. Refresh the article list or discard the selection.'))
            end
            return true
        end
        local targets={}
        local continuing=same_selection(previous)
        if continuing then
            for index,key in ipairs(previous) do targets[index]={article=rows[key].article,key=key} end
        else
            for _,item in ipairs(entries) do
                if item.selected then targets[#targets+1]={article=item.article,key=item.key} end
            end
        end
        local local_only=not Link.available(host)
        local replacing=previous and not continuing
        local prompt
        if local_only then
            prompt=replacing and 'Replace the previous selection and save %1 articles for later?'
                or 'Save %1 selected articles for later?'
        else
            prompt=replacing and 'Replace the previous article selection and save %1 articles for offline reading?'
                or 'Save %1 selected articles for offline reading?'
        end
        local catalog_stamp,page,item_table=CacheOpen.stamp(catalog),menu.page,menu.item_table
        local function confirmation_current()
            return target_current() and menu.page==page and menu.item_table==item_table
                and CacheOpen.stamp(catalog)==catalog_stamp
        end
        local dialog
        dialog=require('ui/widget/confirmbox'):new{
            text=T(_(prompt),#targets),keep_dialog_open=true,
            ok_text=_(local_only and 'Save selection' or 'Save'),cancel_text=_('Cancel'),
            ok_callback=function()
                if not picker_current() or not Popup.current(menu,dialog) then return end
                Popup.close(menu)
                if not target_current() then return end
                if not confirmation_current() then return selection_error(host) end
                if not local_only then return start(host,source,menu,book,targets,target_current,updated,interrupted,plan) end
                if not scope or not account then return host:showInfo(Download.error_text('login')) end
                if continuing then
                    if not saved_selection_current(plan) then return selection_error(host) end
                    return host:showInfo(_('Article selection saved. Reopen this list and continue when connected.'))
                end
                local lease=record_selection(book,targets,confirmation_current,plan)
                if not lease then return selection_error(host) end
                lease:release()
                local focus=menu:getFocusItem()
                local position={focus=focus and focus.entry,first=menu.item_table[menu:getFirstVisibleItemIndex()]}
                ensure_discard()
                caption()
                show_rows(position)
                host:showInfo(_('Article selection saved. Reopen this list and continue when connected.'))
            end,
            cancel_callback=function() if Popup.current(menu,dialog) then Popup.close(menu) end end,
        }
        return Popup.show(menu,dialog)
    end
    ensure_discard()
    for _i,article in ipairs(articles) do
        local key=Identity.key(book,article)
        if key then
            if rows[key] then
                duplicated[key]=true
                rows[key].select_enabled=false
            else
                local title=type(article.title)=='string' and article.title~='' and article.title or _('Article')
                local row={key=key,article=article,title=title,text=title}
                rows[key]=row;entries[#entries+1]=row
            end
        end
    end
    if #entries==0 and not discard then host:showInfo(_('No articles.'));return false end
    local previous=pending()
    if previous and plan.state.target==plan.store.target then
        local recoverable=true
        for _,key in ipairs(previous) do
            if not rows[key] or duplicated[key] then recoverable=false;break end
        end
        if recoverable then
            local label=_('Selected')
            for _,key in ipairs(previous) do rows[key].selected=true;rows[key].mandatory=label end
            selected=#previous
        end
    end
    local filter=ChapterSearch.title_filter(entries)
    matches=filter(query)
    local function apply_filter(text)
        if text==query then return end
        if query=='' then
            local focus=menu:getFocusItem()
            unfiltered_position={focus=focus and focus.entry,first=menu.item_table[menu:getFirstVisibleItemIndex()]}
        end
        query=text;matches=filter(query)
        show_rows(query=='' and unfiltered_position)
    end
    local function find_titles()
        local dialog
        local function submit(value)
            if not picker_current() or not Popup.current(menu,dialog) then return end
            local text=Query.trim(value)
            if #text>1024 then host:showInfo(_('Search text is too long.'));return end
            Popup.close(menu)
            apply_filter(text)
        end
        dialog=require('ui/widget/inputdialog'):new{
            title=_('Find article titles'),input=query,input_type='text',
            buttons={{
                {text=_('Cancel'),id='close',callback=function()
                    if Popup.current(menu,dialog) then Popup.close(menu) end
                end},
                {text=_('Clear'),enabled=query~='',callback=function() submit('') end},
                {text=_('Search'),is_enter_default=true,callback=function() submit(dialog:getInputText()) end},
            }},
        }
        return Popup.show(menu,dialog,function(widget) host:showInputDialog(widget) end)
    end
    caption()
    menu=host:showList(_('Save articles for offline reading'),items(),nil,{
        left_icon='appbar.settings',subtitle=subtitle(),on_choice=function(item)
        if not picker_current() or menu._shelf_popup or not item.idx or menu.item_table[item.idx]~=item then return end
        if item==first then return confirm() end
        if item==discard then return discard_previous() end
        if not item.key or duplicated[item.key] then return end
        if not item.selected and selected==M.MAX_SELECTED then host:showInfo(limit());return end
        item.selected=not item.selected
        item.mandatory=item.selected and _('Selected') or ''
        selected=selected+(item.selected and 1 or -1)
        caption()
        redraw(item.idx)
    end})
    if not menu then return false end
    menu.onLeftButtonTap=function()
        if not picker_current() or menu._shelf_popup or host.busy_message then return true end
        caption()
        local dialog
        local function choose(action)
            return function()
                if not picker_current() or not Popup.current(menu,dialog) then return end
                Popup.close(menu)
                if action then action() end
            end
        end
        dialog=require('ui/widget/buttondialog'):new{title=_('Filter'),buttons={
            {{text=first.text,enabled=not first.dim,callback=choose(confirm)}},
            {{text=_('Find article titles'),enabled=#entries>0,callback=choose(find_titles)}},
            {{text=_('Clear title search'),enabled=query~='',callback=choose(function() apply_filter('') end)}},
            {{text=_('Cancel'),callback=choose()}},
        }}
        Popup.show(menu,dialog)
        return true
    end
    local close=menu.onCloseWidget
    menu.onCloseWidget=function(widget,...)
        widget._shelf_closed=true
        Popup.close(widget)
        if close then return close(widget,...) end
    end
    return Popup.show(source,menu,function() end)
end

return M
