-- A source article list owns its selection, cache check and paced downloads.
local CacheOpen=require('weread.ui.cached_chapter_open')
local Download=require('weread.ui.mp_download')
local Identity=require('weread.lib.mp_cache_identity')
local Link=require('weread.lib.network_link')
local Popup=require('weread.ui.shelf_popup')
local Saved=require('weread.ui.mp_reader_saved')
local Store=require('weread.lib.mp_saved_article_store')
local UI=require('ui/uimanager')
local Util=require('weread.lib.plugin_util')
local _,T=Util.tr,Util.T
local M={MAX_SELECTED=10}

local function start(host,source,book,entries,current,updated)
    if not current() or source._shelf_popup or host.busy_message or host._mp_batch_download then return false end
    if not Link.available(host) then host:showOffline(_('Save articles for offline reading'));return false end
    local settings,library=host.settings,host.library_db
    local scope,account=settings:get_auth_scope(),library:accountKey()
    if not scope or not account or not settings:is_cookie_configured() or not settings:auth_scope_matches(scope) then
        host:showInfo(Download.error_text('login'));return false
    end
    local total,ready=#entries,0
    local dialog
    local batch={source=source}
    local function title() return T(_('Saving articles: %1/%2'),ready,total) end
    function batch.current()
        return host._mp_batch_download==batch and current() and Popup.current(source,dialog)
            and not host._weread_suspended and host.settings==settings and host.library_db==library
            and library:accountKey()==account and settings:auth_scope_matches(scope)
    end
    function batch.cancel()
        if host._mp_batch_download~=batch then return end
        host._mp_batch_download=nil
        if batch.next then UI:unschedule(batch.next) end
        CacheOpen.cancel(host,batch)
        if host.busy_message==dialog then host.busy_message=nil end
        if Popup.current(source,dialog) then Popup.close(source) end
    end
    function batch.finish(reason)
        if host._mp_batch_download~=batch then return end
        local live=batch.current()
        Download.cancel(host)
        if not live then return end
        updated()
        local message=T(_(reason and 'Article saving stopped. Confirmed %1/%2 articles for offline reading.'
            or 'Articles available offline: %1/%2.'),ready,total)
        if reason and reason~='cancelled' and reason~='offline' then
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
    if not Popup.show(source,dialog,function(widget) widget:show() end) then Download.cancel(host);return false end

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

function M.choose(host,source,book,articles,current,updated)
    if not current() or source._shelf_popup or host.busy_message then return false end
    local items,seen,selected={{}}, {},0
    local first=items[1]
    local function caption() first.text=T(_('Save selected articles (%1)'),selected);first.dim=selected==0 end
    local function limit() return T(_('Choose up to %1 articles.'),M.MAX_SELECTED) end
    local menu
    local function confirm()
        if not current() or not Popup.current(source,menu) or menu._shelf_popup or selected==0 then return true end
        local entries={}
        for _,item in ipairs(items) do
            if item.selected then entries[#entries+1]={article=item.article,key=item.key} end
        end
        local dialog
        dialog=require('ui/widget/confirmbox'):new{
            text=T(_('Save %1 selected articles for offline reading?'),#entries),keep_dialog_open=true,
            ok_text=_('Save'),cancel_text=_('Cancel'),
            ok_callback=function()
                if not current() or not Popup.current(source,menu) or not Popup.current(menu,dialog) then return end
                Popup.close(menu)
                Popup.close(source)
                start(host,source,book,entries,current,updated)
            end,
        }
        return Popup.show(menu,dialog)
    end
    for _,article in ipairs(articles) do
        local key=Identity.key(book,article)
        if key and not seen[key] then
            seen[key]=true
            items[#items+1]={key=key,article=article,text=type(article.title)=='string' and article.title~='' and article.title or _('Article')}
        end
    end
    if #items==1 then host:showInfo(_('No articles.'));return false end
    caption()
    menu=host:showList(_('Save articles for offline reading'),items,nil,{left_icon='check',subtitle=limit(),on_choice=function(item)
        if not current() or not Popup.current(source,menu) or menu._shelf_popup or not item.idx or items[item.idx]~=item then return end
        if item==first then return confirm() end
        if not item.selected and selected==M.MAX_SELECTED then host:showInfo(limit());return end
        item.selected=not item.selected
        item.mandatory=item.selected and _('Selected') or ''
        selected=selected+(item.selected and 1 or -1)
        caption()
        local index=item.idx-(menu.page-1)*menu.perpage
        menu.itemnumber=item.idx
        menu:updateItems(index,true)
        menu.itemnumber=nil
    end})
    if not menu then return false end
    menu.onLeftButtonTap=confirm
    local close=menu.onCloseWidget
    menu.onCloseWidget=function(widget,...)
        widget._shelf_closed=true
        Popup.close(widget)
        if close then return close(widget,...) end
    end
    return Popup.show(source,menu,function() end)
end

return M
