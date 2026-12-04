-- Browse account-local saved bookstore searches without a network request.
local OfficialProfile=require('weread.lib.official_gateway_profile')
local Cache=require('weread.lib.discovery_cache')
local CacheUI=require('weread.ui.discovery_cache')
local Navigation=require('weread.ui.bookstore_navigation')
local Popup=require('weread.ui.shelf_popup')
local Scope=require('weread.ui.page_scope')
local Search=require('weread.lib.shelf_search')
local Query=require('weread.lib.search_query')
local SearchText=require('weread.lib.utf8_text')
local UI=require('ui/uimanager')
local Util=require('weread.lib.plugin_util')
local _,T=Util.tr,Util.T
local M={}

function M.cancel(host)
    local job=host.saved_searches_job;host.saved_searches_job=nil
    if not job then return end
    if job.notice then UI:unschedule(job.notice) end
    if host.saved_searches_worker then host.saved_searches_worker:cancel() end
    if job.busy and host.busy_message==job.busy then host:closeBusy() end
end

function M.cancel_source(host,source)
    if host.saved_searches_job and host.saved_searches_job.source==source then M.cancel(host) end
end

local function read(host,source,current,prompt,load,done)
    local ok,worker=pcall(function()
        return host.saved_searches_worker or require('weread.lib.memory_worker'):new{
            scheduler=UI,codec=host.client,max_bytes=Cache.MAX_PAYLOAD+65536,fast_start=true}
    end)
    if not ok or not worker then done(nil);return false end
    host.saved_searches_worker=worker
    local job={source=source};host.saved_searches_job=job
    job.notice=function()
        if host.saved_searches_job~=job then return end
        if not current() then M.cancel(host);return end
        if host.busy_message then return end
        host:showBusy(_(prompt),function()
            if host.saved_searches_job==job then M.cancel(host) end
        end)
        job.busy=host.busy_message
    end
    UI:scheduleIn(.35,job.notice)
    local function complete(result)
        if host.saved_searches_job~=job then return end
        M.cancel(host)
        if current() then done(result) end
    end
    local started,running=pcall(worker.start,worker,load,complete)
    if not started or not running then complete();return false end
    return true
end

local function show(host,owner,scope,items,position)
    if not scope() then return end
    if #items==0 then host:showInfo(_('No saved searches yet. Search online to save results.'));return end
    local menu,rows,confirmation
    local query=position and position.query or ''
    local unfiltered=position and position.unfiltered
    local normalize=Search.cached_fold(Cache.MAX_QUERIES)
    local function current()
        return not host._weread_suspended and host._discovery_menu==menu and scope() and Popup.current(owner,menu)
    end
    local function ready()
        return current() and not menu._shelf_popup and not host.saved_searches_job and not confirmation
    end
    local function list_anchor(row)
        local index
        if row then index=row.index
        else
            local focus=menu:getFocusItem()
            index=focus and focus.idx or menu:getFirstVisibleItemIndex()
            row=menu.item_table[index]
        end
        return {index=index,key=row and row.saved_entry and row.saved_entry.key}
    end
    local function list_position(row)
        local anchor=list_anchor(row)
        anchor.query,anchor.unfiltered=query,unfiltered
        return anchor
    end
    local function subtitle()
        return query~='' and T(_('Filter: %1'),query) or _('Hold a search to remove its saved results')
    end
    local function selected_index(target,visible)
        if not target then return 1 end
        if target.key then
            for index,row in ipairs(visible) do
                if row.saved_entry and row.saved_entry.key==target.key then return index end
            end
        end
        return math.min(target.index,#visible)
    end
    local function open_result(row)
        if not ready() or rows[row.index]~=row then return end
        local entry=row.saved_entry
        local request={kind='search',keyword=entry.keyword,source_kind=entry.source_kind}
        local account=OfficialProfile.account(host)
        read(host,menu,current,'Opening saved search results…\nTap or press a key to cancel.',function()
            return {value=CacheUI.read(host,request,0)}
        end,function(result)
            local value=type(result)=='table' and result.value
            if type(value)~='table' or value.account~=account or value.cached~=true or value.kind~='search'
                or value.keyword~=entry.keyword or value.source_kind~=request.source_kind or value.cursor~=0
                or type(value.books)~='table' or type(value.history)~='table' then
                host:showInfo(_('This saved search is no longer available. Search again to refresh it.'));return
            end
            local resume=list_position(row)
            Popup.close(owner)
            Navigation.show(host,value,owner,nil,nil,function()
                return M.open(host,nil,resume)
            end)
        end)
    end
    local function make_rows()
        local visible={}
        local needle=Search.prepare(query)
        local terms=Search.terms(needle)
        for _index,entry in ipairs(items) do
            local keyword=entry.keyword
            if Search.matches({title=keyword},needle,terms,normalize) then
                local text=entry.source_kind=='public' and T(_('Public search: %1'),keyword) or keyword
                local row={text=text,saved_entry=entry,index=#visible+1}
                row.callback=function() open_result(row) end
                visible[row.index]=row
            end
        end
        if #visible==0 then visible[1]={text=_('No search results.'),select_enabled=false} end
        return visible
    end
    rows=make_rows()
    menu=host:showList(_('Saved searches'),rows,nil,{left_icon='appbar.search',subtitle=subtitle()})
    if not menu then return end
    host._discovery_menu=menu
    if position then
        menu.itemnumber=selected_index(position,rows)
        menu:switchItemTable(nil,nil,menu.itemnumber)
    end
    local function prompt()
        if not ready() then return true end
        local dialog
        local function submit(value)
            if not current() or not Popup.current(menu,dialog) then return end
            local next_query=Query.trim(value)
            if not SearchText.valid(next_query,4096,true) then
                host:showInfo(_('Search text is too long or invalid.'));return
            end
            Popup.close(menu)
            if next_query==query then return end
            if query=='' then unfiltered=list_anchor() end
            query=next_query
            rows=make_rows()
            menu.itemnumber=selected_index(query=='' and unfiltered or nil,rows)
            menu:switchItemTable(nil,rows,menu.itemnumber,nil,subtitle())
        end
        dialog=require('ui/widget/inputdialog'):new{title=_('Filter'),input=query,input_type='text',buttons={{
            {text=_('Clear'),callback=function() submit('') end},
            {text=_('Search'),is_enter_default=true,callback=function() submit(dialog:getInputText()) end},
            {text=_('Cancel'),id='close',callback=function() if Popup.current(menu,dialog) then Popup.close(menu) end end},
        }}}
        Popup.show(menu,dialog,function(widget) host:showInputDialog(widget) end)
        return true
    end
    menu.onLeftButtonTap=prompt
    function menu:onMenuHold(item)
        if not ready() or type(item)~='table' or rows[item.index]~=item or not item.saved_entry then return true end
        local entry=item.saved_entry
        local dialog
        dialog=require('ui/widget/confirmbox'):new{
            text=_('Remove this saved search and its offline results from this device?'),
            ok_text=_('Remove'),cancel_text=_('Cancel'),keep_dialog_open=true,
            ok_callback=function()
                if confirmation~=dialog then return end
                confirmation=nil
                UI:close(dialog)
                if not current() or host.saved_searches_job then return end
                local account=OfficialProfile.account(host)
                if not account then return end
                local job={source=menu};host.saved_searches_job=job
                local function live() return host.saved_searches_job==job and current() and account==OfficialProfile.account(host) end
                host:showBusy(_('Removing saved search…'),function() M.cancel(host) end);job.busy=host.busy_message
                local started,running=pcall(host.saved_searches_worker.start,host.saved_searches_worker,function()
                    if account~=OfficialProfile.account(host) then return {status='changed'} end
                    return {status=Cache:new(OfficialProfile.library(host),host.client):remove_search(entry.keyword,entry.generation,entry.source_kind)}
                end,function(result)
                    if not live() then if host.saved_searches_job==job then M.cancel(host) end;return end
                    M.cancel(host)
                    if type(result)~='table' or result.status~='deleted' and result.status~='changed' then
                        host:showInfo(_('Could not remove this saved search.'));return
                    end
                    local changed=result.status=='changed'
                    if changed then host:showInfo(_('This saved search changed. The updated results were kept.')) end
                    M.open(host,menu,list_position(item))
                end)
                if not started or not running then M.cancel(host);host:showInfo(_('Could not remove this saved search.')) end
            end,
            cancel_callback=function() if confirmation==dialog then confirmation=nil;UI:close(dialog) end end,
        }
        confirmation=dialog
        local dialog_close=dialog.onCloseWidget
        dialog.onCloseWidget=function(widget,...)
            if confirmation==widget then confirmation=nil end
            if dialog_close then return dialog_close(widget,...) end
        end
        UI:show(dialog)
        return true
    end
    local closed=menu.onCloseWidget
    menu.onCloseWidget=function(widget,...)
        widget._shelf_closed=true
        Popup.close(widget)
        if confirmation then UI:close(confirmation);confirmation=nil end
        if host._discovery_menu==widget then host._discovery_menu=nil end
        M.cancel_source(host,widget)
        if closed then return closed(widget,...) end
    end
    Popup.show(owner,menu,function() end)
end

function M.open(host,input,position)
    local owner=host.shelf_view
    if host._weread_suspended or not owner or owner._shelf_closed or input and not Popup.current(owner,input) then return false end
    M.cancel(host)
    local scope=Scope.capture(host,owner)
    local account=OfficialProfile.account(host)
    if not account then host:showInfo(_('No saved searches yet. Search online to save results.'));return false end
    local function current()
        return not host._weread_suspended and scope() and (not input or Popup.current(owner,input))
            and account==OfficialProfile.account(host)
    end
    return read(host,input,current,'Loading saved searches…',function()
        local searches=Cache:new(OfficialProfile.library(host),host.client):search_entries()
        return {ok=type(searches)=='table',items=searches}
    end,function(value)
        local valid,items=pcall(function()
            if type(value)~='table' or value.ok~=true or type(value.items)~='table' or #value.items>Cache.MAX_QUERIES then error('invalid') end
            for key in pairs(value.items) do
                if type(key)~='number' or key%1~=0 or key<1 or key>#value.items then error('invalid') end
            end
            local out,seen={},{}
            for index=1,#value.items do
                local entry=value.items[index]
                if type(entry)~='table' or type(entry.generation)~='string' or #entry.generation~=32
                    or not entry.generation:match('^[a-f0-9]+$')
                    or entry.source_kind~='native' and entry.source_kind~='gateway' and entry.source_kind~='public' then error('invalid') end
                local keyword=Cache.query{kind='search',keyword=entry.keyword}.keyword
                local key=Cache.key({kind='search',keyword=keyword},entry.source_kind=='public')
                if seen[key] then error('invalid') end
                seen[key]=true;out[#out+1]={keyword=keyword,generation=entry.generation,source_kind=entry.source_kind,key=key}
            end
            return out
        end)
        if not valid then host:showInfo(_('Could not load saved searches.'));return end
        if #items==0 and input and host._discovery_menu==input then Popup.close(owner) end
        show(host,owner,function() return scope() and OfficialProfile.account(host)==account end,items,position)
    end)
end
return M
