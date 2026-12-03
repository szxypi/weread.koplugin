-- Cancellable bookstore requests. Network/parsing runs in a memory worker.
local Source=require("weread.lib.discovery_source")
local OfficialProfile=require('weread.lib.official_gateway_profile')
local Recovery=require("weread.lib.native_read_recovery")
local Cache=require("weread.ui.discovery_cache")
local Navigation=require("weread.ui.bookstore_navigation")
local Popup=require("weread.ui.shelf_popup")
local Scope=require("weread.ui.page_scope")
local NetworkLink=require("weread.lib.network_link")
local UIManager=require("ui/uimanager")
local _=require("weread.lib.plugin_util").tr
local M={}

local function is_visible_batch(state,query,cursor)
    local expected_source=query.public_only and 'public' or query.source_kind
    return state and state.cursor==cursor and state.kind==query.kind
        and state.keyword==query.keyword and state.book_id==query.book_id
        and state.category_id==query.category_id and state.rank==query.rank
        and (query.kind~='search' or expected_source and state.source_kind==expected_source
            or not expected_source and state.source_kind~='public')
end

function M.cancel(host)
    local context=host.discovery_request_context
    host.discovery_request_context=nil
    if not context then return end
    host.discovery_loading=nil
    if context.notice then UIManager:unschedule(context.notice) end
    if context.worker then context.worker:cancel() end
    Recovery.cancel(host,context)
    if context.busy and host.busy_message==context.busy then host:closeBusy() end
end

function M.network_disconnected(host)
    local operation=host.discovery_request_context
    if operation and operation.on_disconnect then return operation.on_disconnect() end
end

local function auth_current(settings,scope,epoch)
    if not settings.get_auth_scope then return true end
    local now=settings:get_auth_scope()
    if scope then
        return now and now.vid==scope.vid and now.epoch==scope.epoch and settings:auth_scope_matches(scope)
    end
    return not now and (not settings.get or settings:get('auth_epoch',0)==epoch)
end

local function load_saved(host,current,read,done,restore,source)
    if not current() then return false end
    local ready,worker=pcall(function()
        -- A saved-book search can return cards from several saved batches.
        return host.discovery_cached_worker or require("weread.lib.memory_worker"):new{
            scheduler=UIManager,codec=host.client,max_bytes=6*1024*1024,fast_start=true}
    end)
    if not ready or not worker then done(nil);return false end
    host.discovery_cached_worker=worker
    local operation={worker=worker,restore=restore,source=source}
    host.discovery_request_context=operation;host.discovery_loading=true
    if not restore and host.showBusy then
        operation.notice=function()
            if host.discovery_request_context~=operation then return end
            if not current() then M.cancel(host);return end
            if host.busy_message then return end
            host:showBusy(_("Loading saved books…\nTap or press a key to cancel."),function()
                if host.discovery_request_context==operation then M.cancel(host) end
            end)
            operation.busy=host.busy_message
        end
        UIManager:scheduleIn(.35,operation.notice)
    end
    local function complete(result)
        if host.discovery_request_context~=operation then return end
        M.cancel(host)
        if current() then done(type(result)=='table' and result.value or nil) end
    end
    local started,running=pcall(worker.start,worker,function() return {value=read()} end,complete)
    if not started or not running then complete();return false end
    return true
end

local function saved_view(value,account)
    return type(value)=='table' and value.account==account and value.cached==true
        and type(value.books)=='table' and type(value.history)=='table'
end

function M.restore(host,current,done)
    if host.discovery_loading then return false end
    local account=OfficialProfile.account(host)
    local function live() return account==OfficialProfile.account(host) and current() end
    return load_saved(host,live,function() return Cache.read(host) end,function(value)
        done(saved_view(value,account) and value or nil)
    end,true)
end

function M.cancel_restore(host)
    local operation=host.discovery_request_context
    if operation and operation.restore then M.cancel(host) end
end

function M.search_saved_books(host,source,keyword,current,done,cursor)
    if not current() then return false end
    M.cancel(host)
    return load_saved(host,current,function() return Cache.search_books(host,keyword,cursor) end,done,false,source)
end

function M.read_saved_search(host,source,keyword,public,current,done)
    if not current() then return false end
    local account=OfficialProfile.account(host)
    if not account then done(nil);return false end
    local query={kind='search',keyword=keyword,public_only=public}
    local function live() return account==OfficialProfile.account(host) and current() end
    M.cancel(host)
    return load_saved(host,live,function() return Cache.read(host,query,0) end,function(value)
        -- The cache can fall back to a public result for an ordinary search.
        -- An explicit request from history must match the recorded mode.
        if not saved_view(value,account) or not is_visible_batch(value,query,0) then done(nil);return end
        value._cached_covers_only=true
        done(value)
    end,false,source)
end

function M.cancel_search_source(host,source)
    local operation=host.discovery_request_context
    if operation and operation.source==source then M.cancel(host) end
end

local function show_access(host,reason,current)
    if OfficialProfile.enabled(host.settings) then
        if current() then host:showOfficialAuthorization() end
    elseif reason=="login_required" and host.qr_login then
        host:showTransientInfo(_("Please scan the QR code to log in first."),2)
        UIManager:scheduleIn(0.2,function() if current() and host.qr_login then host.qr_login:start() end end)
    elseif host.native_authorization then host.native_authorization:showMenu()
    else host:showInfo(_("The bookstore needs E-Ink authorization or an official API key.")) end
end

function M.load(host,kind,keyword,cursor,previous,refresh,context,batch_direction)
    if host._weread_suspended then return end
    context=context or {}
    if context.account and context~=host.discovery_state then return end
    M.cancel_restore(host)
    if host.discovery_loading then return end
    cursor=refresh and 0 or cursor or 0
    local source_state=host.discovery_state
    local origin, detail=context.return_view, host._book_detail_view
    local continuation=context==source_state and (refresh or cursor>0 or previous) and source_state or nil
    local refreshing_visible=refresh and context==source_state
    local binding=not refresh and (cursor>0 or previous) and (context.source_kind and context or source_state) or nil
    local public_search=kind=='search' and (context.public_search==true or context.source_kind=='public')
    local prompt_search=kind=='search' and cursor==0 and not previous and not refresh
        and not public_search and context.prompt_search
    local query={kind=kind,keyword=keyword,book_id=context.book_id,book_title=context.book_title,
        category_id=context.category_id,category_title=context.category_title,rank=context.rank,public_only=public_search,
        source_kind=kind=='search' and binding and binding.source_kind or nil}
    local account=OfficialProfile.account(host)
    local official=OfficialProfile.enabled(host.settings)
    local epoch=host.discovery_epoch or 0
    local auth_scope=host.settings.get_auth_scope and host.settings:get_auth_scope()
    local auth_epoch=host.settings.get and host.settings:get('auth_epoch',0)
    local owner=host.shelf_view
    local showing_source=source_state and owner and not owner._shelf_closed and owner._bookstore_state==source_state and not detail
    local popup=owner and owner._shelf_popup
    local document=host.ui and host.ui.document
    local session=host._reader_session_gen
    local function cached_current()
        if host._weread_suspended or account~=OfficialProfile.account(host) or epoch~=(host.discovery_epoch or 0)
            or host.discovery_state~=source_state or host._book_detail_view~=detail
            or session~=host._reader_session_gen or document~=(host.ui and host.ui.document)
            or prompt_search and not prompt_search.current()
            or not auth_current(host.settings,auth_scope,auth_epoch) then return false end
        local view=host.shelf_view
        if view and view._shelf_popup~=popup then return false end
        -- Cover and page redraws can rebuild the widget for the same list.
        return Scope.same_shelf_view(view,owner,not origin)
    end
    local function use_saved(done)
        return load_saved(host,cached_current,function() return Cache.read(host,query,cursor,continuation) end,
            function(value)
                local opened=saved_view(value,account) and value.kind==kind and value.cursor==cursor
                if opened then
                    if prompt_search or continuation and continuation._cached_covers_only then value._cached_covers_only=true end
                    if prompt_search then Popup.close(owner) end
                    Navigation.show(host,value,origin,continuation,batch_direction)
                end
                done(opened)
            end,false,prompt_search and prompt_search.source)
    end
    local function offline()
        if refreshing_visible then
            local message=_("Connect to Wi-Fi to refresh. The current list is still available.")
            if host.showTransientInfo then host:showTransientInfo(message,3) else host:showInfo(message) end
            return false
        end
        return use_saved(function(opened)
            if opened then return end
            if prompt_search then return prompt_search.on_miss() end
            host:showInfo(_("No saved books for this batch. Connect to Wi-Fi and refresh the list."))
        end)
    end
    if official and (kind=='category' or public_search) then
        return use_saved(function(opened)
            if not opened then host:showInfo(_('This list is unavailable. Use WeRead search or open a saved list.')) end
        end)
    end
    if context.cached and not refresh or not NetworkLink.available(host) then return offline() end
    local selected,reason
    if kind~="category" and not public_search then
        selected,reason=Source.capture(host.settings)
        if not selected then
            if not official and kind=='search' and cursor==0 and not context.source_kind
                and (reason=='native_required' or reason=='login_required' and not OfficialProfile.account(host)) then
                public_search=true
            elseif not refresh then
                return use_saved(function(opened) if not opened then show_access(host,reason,cached_current) end end)
            else show_access(host,reason,cached_current);return end
        end
    end
    local book_id,book_title=context.book_id,context.book_title
    local session_id=not refresh and context.session_id or nil
    if kind=="similar" and (not book_id or book_id=="") then return end
    if kind=="similar" and cursor>0 and (not session_id or session_id=="") then
        host:showInfo(_("Similar recommendations changed. Open similar books again."));return
    end
    local request={kind=kind,keyword=keyword,cursor=cursor,book_id=book_id,session_id=session_id,
        category_id=context.category_id,rank=context.rank,
        source_kind=public_search and 'public' or binding and binding.source_kind,
        source_revision=public_search and 'public' or binding and binding.source_revision}
    if request.source_revision and kind~="category" and not public_search and request.source_revision~=selected.revision then
        local message=_("Bookstore access changed. Refresh or reopen the list.")
        if continuation then
            return use_saved(function(opened) if not opened then host:showInfo(message) end end)
        end
        host:showInfo(message);return
    end
    local operation={account=account,epoch=epoch,source=prompt_search and prompt_search.source}
    host.discovery_request_context=operation
    host.discovery_loading=true
    operation.on_disconnect=function()
        if host.discovery_request_context~=operation then return end
        local live=cached_current()
        M.cancel(host)
        if live then return offline() end
    end
    local function current_view()
        if host.discovery_request_context~=operation or account~=OfficialProfile.account(host)
            or epoch~=(host.discovery_epoch or 0) then return false end
        if prompt_search and not prompt_search.current() then return false end
        if origin and (host.shelf_view~=origin or host._book_detail_view~=detail
            or host.discovery_state~=source_state or origin._shelf_closed) then return false end
        return not public_search or auth_current(host.settings,auth_scope,auth_epoch)
    end
    local function current()
        return current_view() and (kind=="category" or public_search or (operation.renewing and Recovery.current(host.settings,selected,Source.capture)
            or Source.matches(host.settings,selected)))
    end
    local launch
    local function fallback_public()
        if kind~='search' or request.cursor~=0 or request.source_kind or selected.api_key then return false end
        public_search=true
        request.source_kind,request.source_revision='public','public'
        launch(false)
        return true
    end
    local function complete(value)
        if not current() then
            if host.discovery_request_context==operation then M.cancel(host) end
            return
        end
        if not NetworkLink.available(host) then return operation.on_disconnect() end
        if type(value)=="table" and value.native_expired then
            local recovering=Recovery.start(host,operation,selected,{capture=Source.capture,is_current=current_view,
                stale=function() if host.discovery_request_context==operation then M.cancel(host) end end,complete=function(success,renewed)
                    selected=renewed
                    if success then
                        if request.source_kind=="native" then request.source_revision=renewed.revision end
                        launch(false)
                    elseif request.cursor==0 and not request.source_kind and renewed.api_key then launch(true)
                    elseif not fallback_public() then complete(nil) end
                end})
            if recovering then return end
            if fallback_public() then return end
        end
        host.discovery_request_context=nil;host.discovery_loading=nil
        if operation.busy and host.busy_message==operation.busy then host:closeBusy() end
        if type(value)~="table" or value.ok~=true or type(value.page)~="table" then
            local limited=type(value)=="table" and value.rate_limited==true
            local message=limited and _("Bookstore requests are limited. Please try again later.")
                or _("Bookstore request failed. Cached books are still available.")
            local use_cached=not refreshing_visible and not (showing_source and is_visible_batch(source_state,query,cursor))
            if use_cached then
                use_saved(function(opened)
                    if not opened and prompt_search and not limited then return prompt_search.on_miss() end
                    if opened and host.showTransientInfo then host:showTransientInfo(message,3)
                    else host:showInfo(message) end
                end)
            else
                host:showInfo(message)
            end
            return
        end
        local result=value.page
        if kind=="similar" then
            if session_id and session_id~="" and result.session_id~=session_id then
                host:showInfo(_("Similar recommendations changed. Open similar books again."));return
            end
            if result.session_id=="" then result.has_more=false end
        end
        local history={}
        if not refresh and source_state and source_state.kind==kind and source_state.keyword==keyword
            and (kind~="similar" or (source_state.book_id==book_id and source_state.session_id==session_id))
            and (kind~="category" or (source_state.category_id==context.category_id and source_state.rank==context.rank)) then
            for i,item in ipairs(source_state.history) do history[i]=item end
            if previous then table.remove(history)
            elseif cursor~=0 then history[#history+1]=source_state.cursor
            else history={} end
        end
        if #history>100 then table.remove(history,1) end
        result.kind,result.keyword,result.cursor=kind,keyword,cursor
        result.book_id,result.book_title=book_id,book_title
        if kind=="category" then result.category_id,result.category_title,result.rank=context.category_id,context.category_title,context.rank end
        result.history,result.account,result.loaded_at=history,account,os.time()
        if prompt_search then Popup.close(owner) end
        Cache.save(host,result,source_state,not refresh and (cursor>0 or previous))
        Navigation.show(host,result,origin,continuation,batch_direction)
    end
    if host.showBusy then
        host:showBusy(_("Loading books..."),function() M.cancel(host) end)
        operation.busy=host.busy_message
    end
    local started=host:runOnlineTask(_("Bookstore"),function()
        if not current() then if host.discovery_request_context==operation then M.cancel(host) end return end
        local ready,worker=pcall(function()
            return host.discovery_worker or require("weread.lib.memory_worker"):new{scheduler=UIManager,codec=host.client,max_bytes=512*1024}
        end)
        if not ready then complete(nil);return end
        host.discovery_worker=worker
        operation.worker=worker
        launch=function(skip_native)
            if not NetworkLink.available(host) then return operation.on_disconnect() end
            local ok,running=pcall(worker.start,worker,function()
                if not current() then return {ok=false} end
                local valid,page=pcall(Source.fetch,host.client,request,selected,{
                    recover_auth=host.native_renewal~=nil and not operation.recovery_attempted,skip_native=skip_native,
                })
                return valid and {ok=true,page=page} or {ok=false,native_expired=page=="discovery/native_expired",
                    rate_limited=page=="discovery/rate_limited"}
            end,complete)
            if not ok or not running then complete(nil) end
        end
        launch(false)
    end,nil,{link_only=true,silent_offline=true})
    if started==false and host.discovery_request_context==operation then
        return operation.on_disconnect()
    end
end

return M
