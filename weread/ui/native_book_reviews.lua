-- Cancellable, owner-bound latest reviews displayed by KOReader widgets.
local Source = require('weread.lib.native_book_reviews_source')
local Data = require('weread.lib.native_book_reviews')
local Recovery = require('weread.lib.native_read_recovery')
local Cache = require('weread.lib.native_book_reviews_cache')
local Identity = require('weread.lib.shelf_snapshot')
local NetworkLink = require('weread.lib.network_link')
local UI = require('ui/uimanager')
local Util = require('weread.lib.plugin_util')
local _,T = Util.tr,Util.T
local M = {}

function M.cancel(host)
    local owner = host._native_reviews_owner
    host._native_reviews_owner = nil
    if not owner then return end
    owner.closed = true
    require('weread.ui.review_images').cancel(host,owner)
    local replies = package.loaded['weread.ui.native_review_replies']
    if replies then replies.cancel(host) end
    if owner.worker then owner.worker:cancel() end
    if owner.context then Recovery.cancel(host, owner.context) end
    if owner.busy and host.busy_message == owner.busy then host:closeBusy() end
    local detail = owner.detail; owner.detail = nil
    if detail then UI:close(detail) end
    local view = owner.view; owner.view = nil
    if view then UI:close(view) end
end

function M.open(host, book, selected, saved_current)
    if saved_current then
        if not saved_current() then return false end
        selected=nil
    end
    local id = Identity.persisted_id(book)
    if not Data.list_book_id(id) then
        host:showInfo(_('Book reviews are unavailable for this book.'))
        return false
    end
    M.cancel(host)
    local owner = { account = host.library_db:accountKey(), parent = host._book_detail_view, mode = 'latest',
        epoch = host.discovery_epoch or 0, session = host._reader_session_gen,
        document = host.ui and host.ui.document, selected = selected, saved_current = saved_current,
        auth_epoch = type(host.settings.get)=='function' and host.settings:get('auth_epoch',0) or nil,
        auth_scope = type(host.settings.get_auth_scope)=='function' and host.settings:get_auth_scope() or nil }
    if not owner.account or not (owner.parent or saved_current) then
        if not owner.account then host:showInfo(_('Sign in to view saved book reviews.')) end
        return false
    end
    host._native_reviews_owner = owner
    local function current_view()
        return host._native_reviews_owner == owner and not owner.closed
            and host.library_db:accountKey() == owner.account
            and (saved_current and saved_current() or not saved_current and host._book_detail_view == owner.parent)
            and (host.discovery_epoch or 0) == owner.epoch and host._reader_session_gen == owner.session
            and (host.ui and host.ui.document) == owner.document
            and (owner.auth_epoch==nil or host.settings:get('auth_epoch',0)==owner.auth_epoch)
            and (type(host.settings.get_auth_scope)~='function'
                or owner.auth_scope and host.settings:auth_scope_matches(owner.auth_scope)
                or not owner.auth_scope and not host.settings:get_auth_scope())
    end
    local function current()
        return current_view() and (owner.context and owner.context.renewing
            and Recovery.current(host.settings, owner.selected, Source.capture)
            or Source.matches(host.settings, owner.selected))
    end
    local function finish()
        owner.context = nil
        if owner.busy and host.busy_message == owner.busy then host:closeBusy() end
        owner.busy = nil
    end
    local function stop_request(context)
        finish()
        if owner.worker then owner.worker:cancel() end
        Recovery.cancel(host, context)
    end
    local function cancel_loading(context)
        if host._native_reviews_owner~=owner or owner.context~=context then return end
        if not owner.view or not current_view() then M.cancel(host);return end
        local previous=context.renewing and owner.selected
        stop_request(context)
        if previous and not owner.context and current_view() and owner.selected==previous then
            -- Cancellation can leave a durable pending renewal. Keep the
            -- same login's current grant so retries cannot replay that POST.
            local fresh=Source.capture(host.settings,previous.native.store)
            if fresh and fresh.base_revision==previous.base_revision then owner.selected=fresh end
        end
    end
    local fetch,show_cached
    local function render(page,from_cache,mode_changed,presentation)
        local saved_time
        if from_cache then
            local ok,value=pcall(os.date,'%Y-%m-%d %H:%M',page.saved_at)
            saved_time=ok and type(value)=='string' and value or _('Time unavailable')
        end
        local offset, focus_row, focus_column, filter
        if owner.view then
            local scroll = owner.view._review_scroll
            if presentation then
                offset, focus_row, focus_column, filter = presentation.scroll_offset, presentation.focus_row,
                    presentation.focus_column, presentation.filter
            elseif not mode_changed then
                if scroll and scroll.getScrolledOffset then offset = scroll:getScrolledOffset() end
                focus_row = #owner.view.result.items + 2
                filter = owner.view.filter
            end
            owner.replacing = true
            UI:close(owner.view)
            owner.replacing = false
        end
        local display = page
        if owner.mode == 'five_stars' then
            display = {}
            for key,value in pairs(page) do display[key] = value end
            display.items = {}
            for _i,item in ipairs(page.items) do
                if item.rating == 5 then display.items[#display.items+1] = item end
            end
        end
        local incomplete
        if owner.mode == 'five_stars' then
            incomplete = from_cache and T(_('Saved %1; only loaded reviews are filtered.'),saved_time)
                or _('Only loaded reviews are filtered; more may be available.')
        elseif from_cache then
            incomplete = T(_('Saved %1; reviews may be incomplete.'),saved_time)
        end
        local view
        local function list_visible()
            return current_view() and owner.view == view and not owner.context and not owner.detail
        end
        local function list_current()
            return list_visible() and not owner.review_image_batch
        end
        view = require('weread.ui.book_reviews_view').show({ book_title = book.title,
            mode = owner.mode, result = display, latest_only = true, native_filters = true, scroll_offset = offset, focus_row = focus_row,
            focus_column = focus_column, filter = filter,
            tab_text = from_cache and 'Saved latest reviews' or nil,
            empty_text = owner.mode == 'five_stars' and 'No five-star reviews in loaded results.' or nil,
            incomplete_text = incomplete }, {
            can_search = list_current,
            on_save_images = require('weread.ui.review_images').batch_action(host,owner,id,display.items,list_visible),
            on_search = function(change)
                if list_current() then render(page,from_cache,false,change) end
            end,
            on_switch = function(mode)
                if list_current() and (mode == 'latest' or mode == 'five_stars') and mode ~= owner.mode then
                    owner.mode = mode;render(page,from_cache,true)
                end
            end,
            on_select = function(review)
                if not list_current() then return end
                local detail
                detail = host:showBookReviewDetail(book, review, 'latest', {
                    on_image = function(index)
                        if current_view() and owner.detail == detail then
                            require('weread.ui.review_images').open(host,owner,book,review,index,detail,current_view)
                        end
                    end,
                    on_replies = Data.book_id(id) and function()
                        if current_view() and owner.detail == detail then
                            require('weread.ui.review_images').cancel(host,owner)
                            require('weread.ui.native_review_replies').open(host, owner, book, review, detail, current_view)
                        end
                    end or nil,
                    on_close = function()
                        if owner.detail == detail then
                            require('weread.ui.review_images').cancel(host,owner)
                            local replies = package.loaded['weread.ui.native_review_replies']
                            if replies then replies.cancel(host) end
                            owner.detail = nil
                        end
                    end,
                })
                owner.detail = detail
            end,
            on_load_more = function()
                if list_current() and page.has_more then
                    fetch(math.min(Data.MAX_ITEMS, page.limit + Data.PAGE_SIZE), page)
                end
            end,
            on_close = function()
                if not owner.replacing and host._native_reviews_owner == owner then M.cancel(host) end
            end,
        })
        owner.view = view
    end
    show_cached = function(message, previous)
        if not current_view() or owner.context then return end
        local function failed()
            if not owner.view then M.cancel(host) end
            host:showInfo(message or _(saved_current and 'Not saved on this device' or 'No saved book reviews. Connect and try again.'))
        end
        local context={};owner.context=context
        host:showBusy(_('Loading saved book reviews...'),function() cancel_loading(context) end)
        owner.busy=host.busy_message
        local ok,worker=pcall(function()
            return owner.worker or require('weread.lib.memory_worker'):new{scheduler=UI,codec=host.client,
                max_bytes=4*1024*1024}
        end)
        if not ok or not worker then
            finish();failed();return
        end
        owner.worker=worker
        local started_ok,started=pcall(worker.start,worker,function()
            local page=Cache:new(host.library_db,host.client,owner.account):read(id)
            if not previous or Cache.extends(page,previous) then return page end
        end,function(page)
            if owner.context~=context then return end
            if not current_view() then if host._native_reviews_owner==owner then M.cancel(host) end;return end
            finish()
            local valid,normalized=pcall(Cache.validate,host.client,page,id)
            if not valid or saved_current and #normalized.items==0 then failed();return end
            normalized.has_more=false;normalized.limited=false;render(normalized,true)
        end)
        if not started_ok or not started then
            finish();failed()
        end
    end
    fetch = function(limit, previous)
        if not current_view() or owner.context then return end
        local unavailable=_('Could not load book reviews. Please try again.')
        if not NetworkLink.available(host) then show_cached(unavailable,previous);return end
        local context = {}; owner.context = context
        local function network_view()
            return owner.context==context and current_view()
        end
        context.on_disconnect=function()
            if owner.context~=context then return end
            if not network_view() or host._weread_suspended then
                if host._native_reviews_owner==owner then M.cancel(host) end
                return
            end
            stop_request(context)
            show_cached(previous and unavailable or nil,previous)
        end
        local function network_current()
            if owner.context~=context then return false end
            if not NetworkLink.available(host) then context.on_disconnect();return false end
            if current() then return true end
            if previous and current_view() then
                stop_request(context)
                show_cached(unavailable,previous)
                return false
            end
            if host._native_reviews_owner==owner then M.cancel(host) end
            return false
        end
        local function failed(changed)
            if owner.context ~= context then return end
            finish()
            if changed then host:showInfo(_('Book reviews changed. Close and open them again.'))
            else show_cached(unavailable,previous) end
        end
        host:showBusy(_('Loading book reviews...'), function() cancel_loading(context) end)
        owner.busy = host.busy_message
        local launch
        local function complete(value)
            if not network_current() then return end
            if type(value) == 'table' and value.native_expired then
                local recovering = Recovery.start(host, context, owner.selected, {
                    capture = Source.capture, is_current = network_view,
                    stale = function()
                        if owner.context==context and host._native_reviews_owner==owner then M.cancel(host) end
                    end,
                    complete = function(success, renewed)
                        if not network_view() then return end
                        owner.selected = renewed
                        if success then launch() else failed() end
                    end,
                })
                if recovering then return end
            end
            if type(value) ~= 'table' or value.ok ~= true or type(value.page) ~= 'table' then
                failed(type(value) == 'table' and value.changed); return
            end
            finish(); render(value.page)
            if value.cache_saved==false and type(host.showTransientInfo)=='function' then
                host:showTransientInfo(_('Could not save book reviews for offline use.'),3)
            end
        end
        local scheduled = host:runOnlineTask(_('Book reviews'), function()
            if not network_current() then return end
            local ok, worker = pcall(function()
                return owner.worker or require('weread.lib.memory_worker'):new{scheduler = UI, codec = host.client,
                    max_bytes = 4 * 1024 * 1024}
            end)
            if not ok or not worker then failed(); return end
            owner.worker = worker
            launch = function()
                if not network_current() then return end
                local started_ok, started = pcall(worker.start, worker, function()
                    local valid, result = pcall(Source.fetch, host.client, id, limit, previous and previous.ids, owner.selected,
                        host.native_renewal ~= nil and not context.recovery_attempted)
                    local saved
                    if valid then
                        local cache_ok,cache_result=pcall(function()
                            return Cache:new(host.library_db,host.client,owner.account):write(id,result,os.time())
                        end)
                        saved=cache_ok and cache_result==true
                    end
                    return valid and {ok = true, page = result, cache_saved = saved}
                        or {ok = false, native_expired = result == 'native_reviews/native_expired',
                            changed = result == 'native_reviews/changed'}
                end, complete)
                if not started_ok or not started then failed() end
            end
            launch()
        end,nil,{link_only=true,silent_offline=true})
        if scheduled == false and owner.context == context then
            context.on_disconnect()
        end
    end
    if not selected or not selected.native or not NetworkLink.available(host) then
        show_cached()
    else
        fetch(Data.PAGE_SIZE)
    end
    return true
end
return M
