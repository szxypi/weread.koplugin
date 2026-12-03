-- Native, owner-bound read-only replies to a book review.
local Source = require('weread.lib.native_book_reviews_source')
local Data = require('weread.lib.native_review_replies')
local Recovery = require('weread.lib.native_read_recovery')
local Cache = require('weread.lib.native_review_replies_cache')
local NetworkLink = require('weread.lib.network_link')
local Reviews = require('weread.lib.book_reviews')
local UI = require('ui/uimanager')
local TextViewer = require('ui/widget/textviewer')
local Util = require('weread.lib.plugin_util')
local _,T = Util.tr,Util.T
local M = {}
local SEARCH_LABELS = {
    title = 'Find in loaded replies',
    description = 'Search author names and reply text.',
    count = '%1 of %2 loaded replies match',
    empty = 'No matching loaded replies.',
}

function M.cancel(host)
    local owner = host._native_review_replies_owner
    host._native_review_replies_owner = nil
    if not owner then return end
    owner.closed = true
    if owner.worker then owner.worker:cancel() end
    if owner.context then Recovery.cancel(host, owner.context) end
    if owner.busy and host.busy_message == owner.busy then host:closeBusy() end
    local viewer = owner.viewer; owner.viewer = nil
    if viewer then UI:close(viewer) end
    local view = owner.view; owner.view = nil
    if view then UI:close(view) end
end

function M.open(host, parent, book, review, detail, parent_current, options)
    M.cancel(host)
    options = options or {}
    local review_type = options.review_type or 4
    local book_id, review_id = book.book_id or book.bookId, review.review_id
    if type(book_id) == 'number' and book_id >= 1 and book_id <= 9007199254740991 and book_id % 1 == 0 then
        book_id = string.format('%.0f', book_id)
    end
    if not require('weread.lib.native_book_reviews').book_id(book_id) or not Data.review_id(review_id)
        or review_type ~= 1 and review_type ~= 4
        or type(parent_current) ~= 'function' or not parent_current() or parent.detail ~= detail then return false end
    local library = host.library_db
    local account = library and library:accountKey()
    local owner = {parent = parent, detail = detail, account = account}
    host._native_review_replies_owner = owner
    local function current_view()
        return host._native_review_replies_owner == owner and not owner.closed and not host._weread_suspended
            and parent_current() and parent.detail == detail and host.library_db == library
            and (not library or library:accountKey() == account)
    end
    local function current()
        return current_view() and (owner.context and owner.context.renewing
            and Recovery.current(host.settings, parent.selected, Source.capture)
            or Source.matches(host.settings, parent.selected))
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
        if host._native_review_replies_owner~=owner or owner.context~=context then return end
        if not owner.view or not current_view() then M.cancel(host);return end
        local previous=context.renewing and parent.selected
        stop_request(context)
        if previous and not owner.context and current_view() and parent.selected==previous then
            -- Cancellation can leave a durable pending renewal. Keep the
            -- same login's current grant so retries cannot replay that POST.
            local fresh=Source.capture(host.settings,previous.native.store)
            if fresh and fresh.base_revision==previous.base_revision then parent.selected=fresh end
        end
    end
    local fetch,show_cached
    local function render(page,from_cache,presentation)
        local saved_time
        if from_cache then
            local ok,value=pcall(os.date,'%Y-%m-%d %H:%M',page.saved_at)
            saved_time=ok and type(value)=='string' and value or _('Time unavailable')
        end
        local offset, focus_row, focus_column, filter
        if owner.view then
            if presentation then
                offset, focus_row, focus_column, filter = presentation.scroll_offset, presentation.focus_row,
                    presentation.focus_column, presentation.filter
            else
                local scroll = owner.view._review_scroll
                if scroll and scroll.getScrolledOffset then offset = scroll:getScrolledOffset() end
                focus_row = #owner.view.result.items + 2
                filter = owner.view.filter
            end
            owner.replacing = true; UI:close(owner.view); owner.replacing = false
        end
        local view
        local function list_current()
            return current_view() and owner.view == view and not owner.context and not owner.viewer
        end
        view = require('weread.ui.book_reviews_view').show({book_title = book.title,
            mode = 'latest', result = page, latest_only = true, scroll_offset = offset, focus_row = focus_row,
            focus_column = focus_column, filter = filter, search_labels = SEARCH_LABELS,
            title_text = review_type == 1 and 'Thought replies' or 'Review replies',
            tab_text = from_cache and 'Saved replies' or 'Replies', empty_text = 'No replies.',
            incomplete_text = from_cache and T(_('Saved %1; replies may be incomplete.'),saved_time)
                or 'Some replies may be unavailable.',
            limited_text = 'Reply limit reached; more replies may be available.'}, {
            can_search = list_current,
            on_search = function(change)
                if list_current() then render(page,from_cache,change) end
            end,
            on_select = function(item)
                if not list_current() then return end
                local author = item.author ~= '' and item.author or _('Anonymous')
                local date = Reviews.format_date(item.create_time)
                local lines = {author}
                if date ~= '' then lines[#lines + 1] = date end
                lines[#lines + 1] = ''; lines[#lines + 1] = item.content
                local viewer
                viewer = TextViewer:new{title = _('Reply'), text = table.concat(lines, '\n'),
                    text_type = 'general', auto_para_direction = true,
                    close_callback = function() if owner.viewer == viewer then owner.viewer = nil end end}
                owner.viewer = viewer; UI:show(viewer)
            end,
            on_load_more = function()
                if list_current() and page.has_more then
                    fetch(math.min(Data.MAX_ITEMS, page.limit + Data.PAGE_SIZE), page)
                end
            end,
            on_close = function()
                if not owner.replacing and host._native_review_replies_owner == owner then M.cancel(host) end
            end,
        })
        owner.view = view
    end
    show_cached=function(message,previous)
        if not current_view() or owner.context then return end
        local function failed()
            if not owner.view then M.cancel(host) end
            host:showInfo(message or _(parent.saved_current and 'Not saved on this device' or 'No saved replies. Connect and try again.'))
        end
        if not owner.account then failed();return end
        local context={};owner.context=context
        host:showBusy(_('Loading saved replies...'),function() cancel_loading(context) end)
        owner.busy=host.busy_message
        local ok,worker=pcall(function()
            return owner.worker or require('weread.lib.memory_worker'):new{scheduler=UI,codec=host.client,max_bytes=4*1024*1024}
        end)
        if not ok or not worker then
            finish();failed();return
        end
        owner.worker=worker
        local started_ok,started=pcall(worker.start,worker,function()
            local page=Cache:new(host.library_db,host.client,owner.account):read(book_id,review_id,review_type)
            if not previous or Cache.extends(page,previous) then return page end
        end,function(page)
            if owner.context~=context then return end
            if not current_view() then if host._native_review_replies_owner==owner then M.cancel(host) end;return end
            finish()
            local valid,normalized=pcall(Cache.validate,host.client,page,book_id,review_id,review_type)
            if not valid then failed();return end
            normalized.has_more=false;normalized.limited=false;render(normalized,true)
        end)
        if not started_ok or not started then
            finish();failed()
        end
    end
    fetch = function(limit, previous)
        if not current_view() or owner.context then return end
        local unavailable=_('Could not load replies. Please try again.')
        if not NetworkLink.available(host) then show_cached(unavailable,previous);return end
        local context = {}; owner.context = context
        local function network_view()
            return owner.context==context and current_view()
        end
        context.on_disconnect=function()
            if owner.context~=context then return end
            if not network_view() or host._weread_suspended then
                if host._native_review_replies_owner==owner then M.cancel(host) end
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
            if host._native_review_replies_owner==owner then M.cancel(host) end
            return false
        end
        local function failed(changed)
            if owner.context ~= context then return end
            finish()
            if changed then host:showInfo(_('Replies changed. Close and open them again.'))
            else show_cached(unavailable,previous) end
        end
        host:showBusy(_('Loading replies...'), function() cancel_loading(context) end)
        owner.busy = host.busy_message
        local launch
        local function complete(value)
            if not network_current() then return end
            if type(value) == 'table' and value.native_expired then
                local recovering = Recovery.start(host, context, parent.selected, {
                    capture = Source.capture, is_current = network_view,
                    stale = function()
                        if owner.context==context and host._native_review_replies_owner==owner then M.cancel(host) end
                    end,
                    complete = function(success, renewed)
                        if not network_view() then return end
                        parent.selected = renewed
                        if success then launch() else failed() end
                    end,
                })
                if recovering then return end
            end
            if type(value) ~= 'table' or value.ok ~= true or type(value.page) ~= 'table' then
                failed(type(value) == 'table' and value.changed); return
            end
            finish(); render(value.page)
            if owner.account and value.cache_saved==false and type(host.showTransientInfo)=='function' then
                host:showTransientInfo(_('Could not save replies for offline use.'),3)
            end
        end
        local scheduled = host:runOnlineTask(_(review_type == 1 and 'Thought replies' or 'Review replies'), function()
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
                    local valid, result = pcall(Source.fetch_replies, host.client, book_id, review_id, limit,
                        previous and previous.ids, parent.selected, host.native_renewal ~= nil and not context.recovery_attempted, review_type)
                    local saved
                    if valid and owner.account then
                        local cache_ok,cache_result=pcall(function()
                            return Cache:new(host.library_db,host.client,owner.account):write(book_id,review_id,review_type,result,os.time())
                        end)
                        saved=cache_ok and cache_result==true
                    end
                    return valid and {ok = true, page = result, cache_saved = saved}
                        or {ok = false, native_expired = result == 'native_reviews/native_expired',
                            changed = result == 'review_replies/changed'}
                end, complete)
                if not started_ok or not started then failed() end
            end
            launch()
        end,nil,{link_only=true,silent_offline=true})
        if scheduled == false and owner.context == context then
            context.on_disconnect()
        end
    end
    if not parent.selected or not parent.selected.native or not NetworkLink.available(host) then show_cached()
    else fetch(Data.PAGE_SIZE) end
    return true
end
return M
