-- MiuRead-style home and discovery flow on the existing WeRead service layer.
local Data = require("weread.lib.discovery_data")
local OfficialProfile=require('weread.lib.official_gateway_profile')
local PluginUtil = require("weread.lib.plugin_util")
local UIManager = require("ui/uimanager")
local Scope = require("weread.ui.page_scope")
local Popup = require("weread.ui.shelf_popup")
local ReadAccess = require("weread.lib.read_access")
local Protocol = require("weread.lib.protocol")
local ShelfSnapshot = require("weread.lib.shelf_snapshot")
local VolatileShelf = require("weread.lib.volatile_shelf")
local BookstoreNavigation = require("weread.ui.bookstore_navigation")
local HomeBrowse = require("weread.lib.home_browse")
local Query = require("weread.lib.search_query")
local _ = PluginUtil.tr
local M = {}
local view_position = BookstoreNavigation.position

local function cancel_store_restore(host)
    local controller=package.loaded['weread.ui.discovery_request']
    if controller then controller.cancel_restore(host) end
end

local function cancel_saved_shelf(host)
    local loader=package.loaded['weread.ui.saved_shelf_open']
    if loader then loader.cancel(host) end
end

local function remember_home(host, view, account)
    if #view.books == 0 then return end
    local position = view_position(view)
    position.account = account
    host._home_browse_position = position
    local db = OfficialProfile.library(host)
    if not account or type(db.putProfileState) ~= 'function' or VolatileShelf.get(host) then return end
    local saved = host._home_saved_browse
    local normalized = HomeBrowse.normalize(position)
    if not normalized or saved and saved.account == account and HomeBrowse.same(saved.position, normalized) then return end
    local ok, written = pcall(db.putProfileState, db, HomeBrowse.KEY, normalized)
    if ok and written == true and db:accountKey() == account then
        host._home_saved_browse = { account = account, position = normalized }
    end
end

local function restore_home(host, account, preferences)
    if not account then return nil end
    local db = OfficialProfile.library(host)
    local value
    if preferences and preferences.account == account and type(preferences.values) == 'table' then
        value = preferences.values[HomeBrowse.KEY]
    elseif db.getProfileState then
        local ok, stored = pcall(db.getProfileState, db, HomeBrowse.KEY)
        if ok then value = stored end
    end
    local position = HomeBrowse.normalize(value)
    if not position or db:accountKey() ~= account then return nil end
    host._home_saved_browse = { account = account, position = position }
    return position
end

local function home_recent(host,shelf,account,limit)
    local settings=host.settings
    local floor=Data.recent_floor(shelf,limit)
    local books=settings.home_recent_books and settings:home_recent_books(account,floor)
        or settings:get('books',{})
    local originals=require('weread.lib.personal_original').home_recent(host,account,floor)
    return Data.recent(shelf,books,account,limit,originals)
end

function M:discoveryNavigation(active, current, on_leave)
    local function switch(callback,keep_view)
        return function()
            if current and not current() then return end
            if on_leave then on_leave() end
            if not keep_view then self:closeWeReadUI() end
            callback()
        end
    end
    return {
        { text = _("Home"), active = active == "home",
            callback = switch(function() self:openCachedHome() end,true) },
        { text = _("Bookshelf"), active = active == "shelf",
            callback = switch(function() self:openBookshelf(true) end,true) },
        { text = _("Bookstore"), active = active == "store",
            callback = switch(function() self:openBookstore() end) },
        { text = _("My WeRead"), active = active == "profile",
            callback = switch(function() self:showProfile() end) },
    }
end

function M:showDiscoveryPage(tab, books, options)
    local LibraryView = require("weread.ui.library_view")
    options = options or {}
    local previous=self.shelf_view
    local carry_dirty
    if previous and previous._finish_dirty and previous._finish_current and previous._finish_current()
        and not require('weread.ui.finish_offline').reconcile_view(self,previous) then carry_dirty=previous._finish_dirty end
    local home = options.home
    local device_recent
    if tab == "home" and home then device_recent = require("weread.lib.device_epub_recent").recent(self) end
    local downloads = tab == 'downloads'
    local show_reason=false
    if tab=='store' then for _,book in ipairs(books) do
        if type(book.reason)=='string' and book.reason~='' then show_reason=true;break end
    end end
    local read_later = tab == 'read_later'
    local cover_mode = not read_later and (not home or home.view_mode ~= "list")
    if downloads then cover_mode = self.settings:get('shelf').view_mode == 'cover' end
    local extra_height=downloads and options.actions and #options.actions>0 and 162 or 108
    local layout = LibraryView.getLayout(cover_mode, #books, "books", extra_height, {
        home = home, device_resume = device_recent ~= nil, store = tab=='store',
        show_page_bar = options.on_previous_batch ~= nil or options.on_next_batch ~= nil,
    })
    local focus_book_index=options.focus_book_id and LibraryView.bookIndex(books,options.focus_book_id)
    local page_anchor=focus_book_index or options.rotation_anchor
    local page_count = math.max(1, math.ceil(#books / layout.page_size))
    local target_page=options.last_page and page_count
        or page_anchor and math.floor((page_anchor-1)/layout.page_size)+1 or options.page or 1
    options.rotation_anchor,options.focus_book_id,options.last_page=nil,nil,nil
    local page = math.max(1, math.min(target_page, page_count))
    options.page=page
    local cover_paths, visible = {}, {}
    local cache = cover_mode and self:getShelfCoverCache()
    local saved, downloaded = not downloads and not read_later and ReadAccess.book_lookup(self.settings) or nil, {}
    for index = (page - 1) * layout.page_size + 1, math.min(#books, page * layout.page_size) do
        local book = books[index]
        if cache then cover_paths[book] = cache:pathFor(book) end
        if not downloads and not read_later then book._cached = self:isBookDownloaded(book, saved, downloaded) end
        visible[#visible + 1] = book
    end
    local snapshots = tab == "home" and self.prepareShelfProgress and self:prepareShelfProgress(visible,saved)
    if downloads and not options.download_progress_prepared and self.prepareShelfProgress then
        self:prepareShelfProgress(visible)
    end
    self:cancelShelfCovers()
    if self.stopHomeStatusTimer then self:stopHomeStatusTimer() end
    if previous then
        if (home and previous._discovery_tab=='home')
            or (downloads and previous._discovery_tab=='downloads')
            or options.bookstore_state and previous._bookstore_state==options.bookstore_state
            or options.bookstore_restore and previous._bookstore_restore==options.bookstore_restore then
            previous._discovery_redrawing=true
        end
        if self.checkpointShelfBrowse then self:checkpointShelfBrowse() end
        UIManager:close(previous)
    end
    local view, scope
    local function current() return scope and scope() end
    local hold = options.on_hold or not downloads and function(book, owner, page_current)
        if book._official_profile then return self:showOfficialBookRecord(book,book._official_profile) end
        if options.bookstore_state and options.bookstore_state.source_kind=='gateway'
            and OfficialProfile.owns_cache(self, options.bookstore_state.account) then
            return self:showOfficialBookRecord(book,options.bookstore_state.account)
        end
        require('weread.ui.book_quick_actions').open(self, owner, book, page_current)
    end
    local function redraw(next_page)
        if not current() then return end
        options.page = next_page
        Popup.redraw(view, function()
            if not current() or self._book_detail_view then return end
            if (home or options.bookstore_state) and options.page==view.page then
                options.focus_book_id=view:getFocusedBookId()
            end
            self:showDiscoveryPage(tab, books, options)
        end)
    end
    view = LibraryView.show({
        mode = "books", portal = true, title = options.title,
        empty_text = options.empty_text, empty_actions = Scope.entries(current, options.empty_actions),
        actions = Scope.entries(current, options.actions),
        home_layout = home,
        device_resume_title = device_recent and device_recent.title,
        store_details = tab=='store', store_reason = show_reason,
        status_text = home and self:homeStatusText(),
        summary_text = home and self:homeReadingSummary(),
        navigation = self:discoveryNavigation(tab, current, options.on_tab_leave), books = books,
        finish_pending = require('weread.ui.finish_offline').snapshot(self),
        cover_mode = cover_mode, paged = true, page = page,
        page_size = layout.page_size, focus_book_index = focus_book_index, cover_columns = layout.columns,
        cover_rows = layout.rows, cover_paths = cover_paths,
    }, {
        on_resume_device_epub = device_recent and Scope.guard(current, function()
            require("weread.ui.device_epub").resume(self, device_recent)
        end) or nil,
        on_open_device_library = home and Scope.guard(current, function() self:onShowWeReadDeviceLibrary() end) or nil,
        on_open_device_epub = home and #books == 0 and Scope.guard(current, function()
            require('weread.ui.device_epub').open(self)
        end) or nil,
        on_search = Scope.guard(current, function()
            if options.on_search then options.on_search(view, current) else self:showDiscoverySearch() end
        end),
        on_refresh = Scope.guard(current, downloads and function()
            options.on_refresh(view:getBrowsePosition())
        end or options.on_refresh),
        on_settings = Scope.guard(current, downloads and options.on_settings and function()
            options.on_settings(view, current)
        end or home and function() self:showHomeQuickSettings() end),
        on_summary = home and Scope.guard(current, function() self:closeWeReadUI() self:showProfile() end) or nil,
        on_select = Scope.guard(current, function(book)
            if options.on_select then options.on_select(book, view, current)
            elseif tab == "home" then
                if book._official_profile then return self:showOfficialBookRecord(book,book._official_profile) end
                local id=ShelfSnapshot.persisted_id(book)
                if id and book._personal_original_record then
                    return require('weread.ui.personal_original').resume(self,id,view,current,book._personal_original_record)
                end
                local stored=id and ReadAccess.cached_book(ReadAccess.book_lookup(self.settings),id)
                local resume=stored and stored.native_home_resume and require('weread.ui.native_home_resume')
                if resume then
                    if resume.can_resume(self,stored,id) then resume.open(self,stored,id,view,current)
                    else self:showBookRecord(book) end
                elseif stored then
                    local origin={owner=view,current=current,saved_eink_fallback=book._cached==true}
                    if book._cached and self:bookRecordHasDownload(stored) then
                        self:startBookReading(stored,nil,origin,{record=stored,standard=true})
                    elseif book._cached and (stored.cached_full_book or stored.cached_file
                        or type(stored.cached_chapters)=='table' and next(stored.cached_chapters))
                        and not self:isNetworkConnected() then
                        self:readCachedCopy(stored,nil,origin)
                    else
                        local function details()
                            if not current() then return end
                            local function show_record() self:showBookRecord(book) end
                            if not require('weread.lib.network_link').available(self)
                                and require('weread.ui.retained_chapters').offer(self,stored,view,current,show_record) then return end
                            show_record()
                        end
                        if not require('weread.ui.checkpoint_reading').resume(self,stored,nil,nil,origin,details) then details() end
                    end
                else self:showBookRecord(book) end
            elseif tab=='store' and options.bookstore_state and options.bookstore_state.source_kind=='gateway'
                and OfficialProfile.owns_cache(self, options.bookstore_state.account) then
                self:showOfficialBookRecord(book,options.bookstore_state.account)
            elseif tab=='store' and options.bookstore_state and options.bookstore_state.cached then
                self:showBookRecord(book,{cached_only=true})
            else self:showBookRecord(book) end
        end),
        on_hold = hold and Scope.guard(current, function(book) hold(book, view, current) end),
        on_page_changed = redraw,
        on_previous_batch = Scope.guard(current, options.on_previous_batch),
        on_next_batch = Scope.guard(current, options.on_next_batch),
        on_back = Scope.guard(current, options.on_back),
        on_close = function()
            if self.shelf_view == view then
                if view._shelf_checkpoint then view._shelf_checkpoint() end
                self.shelf_view = nil
                self:closeWeReadUI()
            end
        end,
    })
    self.shelf_view = view
    view._finish_dirty=carry_dirty
    view._discovery_tab = tab
    view._bookstore_restore=options.bookstore_restore
    view._download_view=options.download_view
    view._capture_download_return = options.capture_download_return
    local state=options.bookstore_state
    if home or state or options.remember_position then
        local account=OfficialProfile.account(self)
        local auth=self.settings.get_auth_scope and self.settings:get_auth_scope()
        view._bookstore_state=state
        view._browse_account=account
        local flush=view.onFlushSettings
        local function remember(widget)
            if self.shelf_view==widget and not widget._shelf_closed and not widget._discovery_redrawing
                and OfficialProfile.account(self)==account
                and (auth and self.settings:auth_scope_matches(auth)
                    or not auth and (not self.settings.get_auth_scope or not self.settings:get_auth_scope()))
                and (home or options.remember_position or self.discovery_state==state and state.account==account) then
                if home then
                    remember_home(self,widget,account)
                elseif options.remember_position then
                    options.remember_position(widget:getBrowsePosition())
                else
                    local position=view_position(widget)
                    local prior=state._browse_position
                    if not state._browse_saved or not prior or prior.anchor~=position.anchor or prior.focus~=position.focus then
                        state._browse_position=position
                        state._browse_saved=require('weread.ui.discovery_cache').remember(self,state,position)
                    end
                end
            end
        end
        view.onFlushSettings=function(widget,...)
            remember(widget)
            if flush then return flush(widget,...) end
        end
        view._shelf_checkpoint=function() remember(view) end
    end
    scope = Scope.capture(self, view)
    view._rotation_redraw=function()
        if not current() then return end
        local position=view_position(view)
        Popup.redraw(view,function()
            if current() and not self._book_detail_view then
                options.rotation_anchor=position.anchor
                options.focus_book_id=position.focus
                self:showDiscoveryPage(tab,books,options)
            end
        end)
    end
    view._discovery_current = current
    view._finish_current = current
    local function return_to_page(current_books)
        if options.on_return then return options.on_return(view:getBrowsePosition()) end
        local position=view_position(view)
        options.page=view.page
        options.focus_book_id=position.focus
        options.rotation_anchor=position.anchor
        local function render()
            self:showDiscoveryPage(tab,current_books,options)
        end
        if options.focus_book_id then render()
        else
            require('weread.ui.finish_offline').redraw_preserving_focus(self,view,render)
        end
    end
    view._shelf_snapshot_redraw = function()
        local updated=books
        if home then
            local prefs=self:homePreferences()
            updated=home_recent(self,self.shelf_regular,OfficialProfile.account(self),prefs.recent_limit)
        end
        return_to_page(updated)
    end
    view._finish_redraw = function()
        if not current() then return end
        require('weread.ui.finish_offline').redraw_preserving_focus(self,view,function()
            options.page=view.page;self:showDiscoveryPage(tab,books,options)
        end)
    end
    view._prepare_detail_return = function(snapshot_current)
        if not current() then
            if snapshot_current then return function()
                if self.shelf_view==view and not view._shelf_closed then view._shelf_snapshot_redraw() end
            end end
            return
        end
        require('weread.ui.finish_offline').reconcile_view(self,view)
        return function()
            if self.shelf_view == view and not view._shelf_closed then
                return_to_page(books)
            end
        end
    end
    if home and self.startHomeStatusTimer then self:startHomeStatusTimer(view, false) end
    if snapshots and not options.cached_only then
        local force = options.refresh_progress
        options.refresh_progress = nil
        self:refreshVisibleShelfProgress(view, visible, snapshots, {
            force = force, on_redraw = function()
                if self.repaintShelfProgress then
                    local updated = self:repaintShelfProgress(view, function(current_books)
                        return self:prepareShelfProgress(current_books)
                    end)
                    if updated then snapshots = updated;return end
                end
                Popup.redrawForMetadata(self,view,function() redraw(view.page or page) end)
            end,
        })
    elseif self.cancelShelfProgress then self:cancelShelfProgress() end
    if cover_mode and not downloads and not options.cached_only and not (state and state._cached_covers_only) then
        self:fetchVisibleShelfCovers(view, books, { on_redraw = redraw },
            { page = page, page_size = layout.page_size, paths = cover_paths })
    end
end

function M:recordRecentReading(book_id)
    -- Keep the legacy field untouched: older local and pending positions may
    -- still depend on it for their account identity.
    return self.settings:patch_reading_state(book_id, {
        home_recent_at = os.time(), home_recent_account = self.library_db:accountKey() or '', native_home_resume=false,
    })
end

function M:openCachedHome(before_open)
    if self._weread_suspended then return false end
    local db=OfficialProfile.library(self)
    local account=db and db:accountKey()
    local function open(snapshot)
        if account~=OfficialProfile.account(self) then return false end
        if before_open and not before_open() then return false end
        self:closeWeReadUI()
        return self:showHome(nil,nil,snapshot)
    end
    if not account or not self.client or not db.getShelfSnapshot or VolatileShelf.get(self) then
        return open()
    end
    local limit=self:homePreferences().recent_limit
    return require('weread.ui.saved_shelf_open').start(self,account,open,{
        message=_('Loading saved home…\nTap or press a key to cancel.'),
        failed_message=_('Could not load the saved home page. Try again.'),
        prepare=function(snapshot)
            local regular={}
            for _,book in ipairs(snapshot.books or {}) do
                if not Protocol.is_mp_book(book.book_id or book.bookId) then regular[#regular+1]=book end
            end
            snapshot.recent=home_recent(self,regular,account,limit)
            snapshot.recent_limit=limit
        end,
    })
end

function M:showHome(refresh_progress, refreshed_shelf, saved_snapshot, cached_only)
    cancel_saved_shelf(self)
    if self._profile_view then self:closeWeReadUI() end
    local account=OfficialProfile.account(self)
    local position=self._home_browse_position
    if position and position.account~=account then position=nil end
    local view=self.shelf_view
    if view and view._discovery_tab=='home' and not view._shelf_closed and view._browse_account==account then
        position=view_position(view)
    end
    local cached, archives, shelf_preferences
    local volatile = VolatileShelf.get(self)
    if type(refreshed_shelf) == "table" and type(refreshed_shelf.books) == "table"
        and type(refreshed_shelf.archives) == "table" then
        cached, archives = refreshed_shelf.books, refreshed_shelf.archives
    elseif volatile then
        cached, archives = volatile.books, volatile.archives
    elseif saved_snapshot and saved_snapshot.account==account then
        cached, archives, shelf_preferences = saved_snapshot.books, saved_snapshot.archives, saved_snapshot.preferences
    else
        local db=OfficialProfile.library(self)
        if db then cached, archives, shelf_preferences = db:getShelfSnapshot(true) end
    end
    position = position or restore_home(self, account, shelf_preferences)
    self:applyShelfSnapshot(cached or {}, archives,
        volatile ~= nil and volatile.books == cached and volatile.archives == archives, shelf_preferences)
    local preferences = self:homePreferences()
    local recent
    if not refreshed_shelf and not volatile and saved_snapshot and saved_snapshot.account==account
        and saved_snapshot.recent_limit==preferences.recent_limit then recent=saved_snapshot.recent end
    recent=recent or home_recent(self,self.shelf_regular,account,preferences.recent_limit)
    local anchor = position and position.anchor
    if position and position.book_id then
        anchor = require('weread.ui.library_view').bookIndex(recent, position.book_id) or anchor
    end
    self:showDiscoveryPage("home", recent, {
        title = _("WeRead home"),
        home = preferences,
        cached_only = cached_only,
        rotation_anchor=anchor,focus_book_id=position and position.focus,
        refresh_progress = refresh_progress and type(refreshed_shelf) == "table" and refreshed_shelf.refreshed_progress or refresh_progress,
        empty_text = _("No recent reading. Refresh or open your bookshelf."),
        actions = self:homeShortcuts(preferences),
        on_refresh = function() self:refreshHome() end,
    })
end

function M:refreshHome()
    self:refreshBookshelf(self.shelf_view, { on_loaded = function(saved, snapshot, groups_incomplete)
        self:showHome(true, snapshot)
        if groups_incomplete and not saved then
            self:showTransientInfo(_("The bookshelf did not include group information. This temporary list is not saved; refresh again later."), 5)
        elseif not saved then
            self:showTransientInfo(_("Could not save the bookshelf for offline use. The current list is still available."), 4)
        end
    end })
end

local function find_saved_books(host,source,current,input,keyword,show)
    if #keyword>4096 then host:showInfo(_('Search text is too long.'));return end
    local query={account=OfficialProfile.account(host),keyword=keyword,
        input=#input<=4096 and input or keyword,cursors={},positions={}}
    return require('weread.ui.discovery_request').search_saved_books(host,source,keyword,current,function(value)
        show(query,value)
    end)
end

local function show_saved_book_results(host,owner,scope,search,result,batch,position)
    if OfficialProfile.account(host)~=search.account then return end
    if type(result)~='table' or result.account~=search.account then
        host:showInfo(_('Could not search saved bookstore books.'));return
    end
    local books=require('weread.lib.discovery_cache').search_cards(result.books)
    if not books then host:showInfo(_('Could not search saved bookstore books.'));return end
    if result.changed then host:showInfo(_('Saved bookstore lists changed. Search again.'));return end
    if #books==0 then
        host:showInfo(search.keyword=='' and _('No books found.') or _('No matching books in saved bookstore lists.'))
        return
    end
    search.cursors[batch+1]=result.next_cursor
    local menu
    local function active()
        return not host._weread_suspended and scope() and OfficialProfile.account(host)==search.account
            and host._discovery_menu==menu and Popup.current(owner,menu)
    end
    local function ready() return active() and not menu._shelf_popup end
    local function edit_search()
        if not ready() or host.discovery_loading then return true end
        local dialog
        local function current() return active() and Popup.current(menu,dialog) end
        local function submit()
            if not current() or host.discovery_loading then return end
            local input=dialog:getInputText()
            local keyword=Query.trim(input)
            if keyword==search.keyword then Popup.close(menu);return end
            find_saved_books(host,dialog,function() return current() and dialog:getInputText()==input end,input,keyword,function(query,value)
                show_saved_book_results(host,owner,scope,query,value,1)
            end)
        end
        dialog=require('ui/widget/inputdialog'):new{
            title=_('Search saved books'),input=search.input,input_type='text',
            buttons={{
                {text=_('Cancel'),id='close',callback=function()
                    if Popup.current(menu,dialog) then Popup.close(menu) end
                end},
                {text=_('Search saved books'),is_enter_default=true,callback=submit},
            }},
        }
        local close=dialog.onCloseWidget
        dialog.onCloseWidget=function(widget,...)
            require('weread.ui.discovery_request').cancel_search_source(host,widget)
            if close then return close(widget,...) end
        end
        Popup.show(menu,dialog,function(widget) host:showInputDialog(widget) end)
        return true
    end
    local function turn(target)
        if not ready() or host.discovery_loading then return end
        local focus=menu:getFocusItem()
        search.positions[batch]={first=menu:getFirstVisibleItemIndex(),focus=focus and focus.idx}
        return require('weread.ui.discovery_request').search_saved_books(host,menu,search.keyword,ready,function(value)
            show_saved_book_results(host,owner,scope,search,value,target,search.positions[target])
        end,search.cursors[target])
    end
    local rows={}
    if batch>1 then rows[1]={text=_('Previous results'),callback=function() return turn(batch-1) end} end
    for _,book in ipairs(books) do
        local index=#rows+1
        rows[index]={text=book.title~='' and book.title or book.bookId,mandatory=book.author,callback=function()
            if not ready() then return end
            if OfficialProfile.owns_cache(host, search.account) then
                return host:showOfficialBookRecord(book,search.account)
            end
            Popup.close(owner)
            host:showBookRecord(book,{cached_only=true})
            local detail=host._book_detail_view
            if not detail then return end
            local detail_scope=Scope.capture(host,owner)
            local close_detail=detail.onClose
            -- Restore the list on interactive Back only. Native navigation
            -- also closes details during refresh, reading, and account changes.
            detail.onClose=function(widget)
                if widget._detail_closed then return true end
                local resume=not host._weread_suspended and detail_scope()
                local closed=close_detail(widget)
                local parent=host.shelf_view
                if resume and parent and not parent._shelf_closed and not parent._shelf_popup and not host._book_detail_view then
                    show_saved_book_results(host,parent,Scope.capture(host,parent),search,result,batch,{focus=index})
                end
                return closed
            end
        end}
    end
    if result.next_cursor then rows[#rows+1]={text=_('More results'),callback=function() return turn(batch+1) end} end
    menu=host:showList(_('Saved bookstore books'),rows,nil,{
        left_icon='appbar.search',
        subtitle=_('Results cover saved bookstore lists only.'),
    })
    if not menu then return end
    if position then
        local selected=math.min(position.focus or position.first,#rows)
        menu.itemnumber=selected
        menu:switchItemTable(nil,nil,selected)
    end
    host._discovery_menu=menu
    menu.onLeftButtonTap=edit_search
    local close_menu=menu.onClose
    menu.onClose=function(widget)
        if host._discovery_menu==widget and Popup.current(owner,widget) then
            if widget._shelf_popup then Popup.close(widget);return true end
            return close_menu(widget)
        end
        return true
    end
    local on_close=menu.onCloseWidget
    menu.onCloseWidget=function(widget,...)
        widget._shelf_closed=true
        Popup.close(widget)
        if host._discovery_menu==widget then host._discovery_menu=nil end
        require('weread.ui.discovery_request').cancel_search_source(host,widget)
        if on_close then return on_close(widget,...) end
    end
    Popup.show(owner,menu,function() end)
end

function M:showDiscoverySearch(initial_keyword)
    local InputDialog = require("ui/widget/inputdialog")
    local owner = self.shelf_view
    if not owner or owner._shelf_closed then return end
    local current = Scope.capture(self, owner)
    if not current() then return end
    cancel_saved_shelf(self)
    cancel_store_restore(self)
    local state=self.discovery_state
    local account=OfficialProfile.account(self)
    if initial_keyword==nil and account and owner._discovery_tab=='store' and state and state.kind=='search'
        and state.account==account then initial_keyword=state.keyword end
    if type(initial_keyword)~='string' or #initial_keyword>4096 or initial_keyword:find('[%z%c]')
        or require('weread.lib.protocol').utf8_substr(initial_keyword,#initial_keyword+1)~=initial_keyword then
        initial_keyword=''
    end
    local dialog
    local function valid() return current() and Popup.current(owner, dialog) end
    local function ready() return valid() and not self.discovery_loading end
    dialog = InputDialog:new{
        title = _("Search WeRead"), input = initial_keyword, input_type = "text",
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() if valid() then Popup.close(owner) end end },
            { text = _("Search"), is_enter_default = true, callback = function()
                if not ready() then return end
                local input=dialog:getInputText()
                local keyword = Query.trim(input)
                if keyword == "" then return end
                local function unchanged()
                    return not self._weread_suspended and valid() and dialog:getInputText()==input
                end
                return self:loadDiscoveryBatch('search',keyword,0,false,false,{prompt_search={
                    source=dialog,current=unchanged,on_miss=function()
                        return find_saved_books(self,dialog,unchanged,input,keyword,function(query,result)
                            show_saved_book_results(self,owner,current,query,result,1)
                        end)
                    end,
                }})
            end },
            { text = _("Saved searches"), callback = function()
                if not ready() then return end
                -- Keep the input owned by the page while the worker runs so
                -- background redraws wait until the replacement menu closes.
                require("weread.ui.saved_searches").open(self, dialog)
            end },
        },{
            { text = _("Search suggestions"), callback = function()
                if ready() then require("weread.ui.search_suggestions").open(self, dialog) end
            end },
            { text = _("Public book search"), callback = function()
                if not ready() then return end
                local keyword=Query.trim(dialog:getInputText())
                if keyword=='' then return end
                Popup.close(owner)
                self:loadDiscoveryBatch('search',keyword,0,false,false,{public_search=true})
            end },
        },{
            { text = _("Recent searches"), callback = function()
                if ready() then require("weread.ui.recent_searches").open(self, dialog) end
            end },
            { text = _("Search saved books"), callback = function()
                if not ready() then return end
                local input=dialog:getInputText()
                local keyword=Query.trim(input)
                return find_saved_books(self,dialog,function()
                    return not self._weread_suspended and valid() and dialog:getInputText()==input
                end,input,keyword,function(query,result)
                    show_saved_book_results(self,owner,current,query,result,1)
                end)
            end },
        }},
    }
    local on_close=dialog.onCloseWidget
    dialog.onCloseWidget=function(widget,...)
        require("weread.ui.search_suggestions").cancel(self)
        local request=package.loaded['weread.ui.discovery_request']
        if request then request.cancel_search_source(self,widget) end
        local saved=package.loaded['weread.ui.saved_searches']
        if saved then saved.cancel_source(self,widget) end
        if on_close then return on_close(widget,...) end
    end
    Popup.show(owner, dialog, function(widget) self:showInputDialog(widget) end)
end

function M:showSimilarBooks(book)
    local id = book and (book.bookId or book.book_id)
    if not id or tostring(id) == "" then return end
    local view = self.shelf_view
    local origin = self._book_detail_view and view and not view._shelf_closed
        and (view._bookstore_state or view._discovery_tab == 'home'
            or view._shelf_return_position or view._capture_download_return) and view or nil
    self:loadDiscoveryBatch("similar", nil, 0, false, false, {
        book_id = tostring(id), book_title = book.title or tostring(id),
        return_view = origin,
    })
end

function M:showDiscoveryCategoryPicker(data)
    local menu
    local search_job,search_worker,large_search
    local owner = self.shelf_view
    local scope = Scope.capture(self, owner)
    local function current()
        return not self._weread_suspended and self._discovery_menu==menu
            and scope() and (not owner or Popup.current(owner, menu))
    end
    local function cancel_search(source)
        local job=search_job
        if not job or source and source~=job.source then return end
        search_job=nil
        if self.category_search_cancel==cancel_search then self.category_search_cancel=nil end
        UIManager:unschedule(job.notice)
        search_worker:cancel()
        if job.busy and self.busy_message==job.busy then self:closeBusy() end
    end
    local function dismiss()
        if self._discovery_menu == menu then self._discovery_menu = nil end
        if owner then Popup.close(owner) elseif menu then UIManager:close(menu) end
    end
    local function browse(entry)
        if not current() then return end
        dismiss()
        self:loadDiscoveryBatch("category", nil, 0, false, false, {
            category_id = entry.id, category_title = entry.title, rank = entry.rank,
        })
    end
    local function rows(entries)
        local items = {}
        for _i, entry in ipairs(entries) do
            local item = { text = entry.title, callback = function() browse(entry) end }
            if #entry.children > 0 then
                item.sub_item_table_func = function()
                    local children=rows(entry.children)
                    table.insert(children,1,{
                        text=PluginUtil.T(_("All in %1"),entry.title),callback=item.callback,
                    })
                    return children
                end
            end
            items[#items + 1] = item
        end
        if #items == 0 then items[1] = { text = _("No available categories."), select_enabled = false } end
        return items
    end
    local prompt
    local function show_results(keyword,items)
        if not items then self:showInfo(_('Could not search saved rankings and categories.'));return end
        if #items==0 then items[1]={text=_('No matching rankings or categories.'),select_enabled=false} end
        local results
        results = self:showList(_('Ranking and category results'),items,nil,{
            left_icon='appbar.search',on_choice=function(item)
                if not current() or not Popup.current(menu,results) or results._shelf_popup or not item.entry then return end
                browse(item.entry)
            end,
        })
        if not results then return end
        results.onLeftButtonTap=function() return prompt(results,keyword) end
        local closed=results.onCloseWidget
        results.onCloseWidget=function(widget,...)
            widget._shelf_closed=true
            cancel_search(widget)
            Popup.close(widget)
            if closed then return closed(widget,...) end
        end
        Popup.show(menu,results,function() end)
    end
    local function find(source,query)
        local Search=require('weread.lib.category_search')
        local labels={ranks=_('Book rankings'),categories=_('Browse categories')}
        if large_search==nil then large_search=Search.needs_worker(data,labels) end
        if not large_search then
            show_results(query,Search.rows(data,labels,Search.match(data,labels,query)))
            return
        end
        if not search_worker then
            local ok,worker=pcall(function() return require('weread.lib.memory_worker'):new{
                scheduler=UIManager,codec=self.client,fast_start=true} end)
            if not ok or not worker then show_results(query);return end
            search_worker=worker
        end
        local job={source=source}
        search_job=job;self.category_search_cancel=cancel_search
        local function live()
            return current() and (source==menu or Popup.current(menu,source)) and not source._shelf_popup
        end
        job.notice=function()
            if search_job~=job then return end
            if not live() then cancel_search();return end
            if self.busy_message then return end
            self:showBusy(_('Searching rankings and categories…\nTap or press a key to cancel.'),function()
                if search_job==job then cancel_search() end
            end)
            job.busy=self.busy_message
        end
        UIManager:scheduleIn(.35,job.notice)
        local function complete(result)
            if search_job~=job then return end
            cancel_search()
            if live() then
                local flags=type(result)=='table' and result.matches
                show_results(query,Search.rows(data,labels,flags,true))
            end
        end
        local started,running=pcall(search_worker.start,search_worker,
            function() return {matches=Search.match(data,labels,query)} end,complete)
        if not started or not running then complete() end
    end
    prompt=function(source,keyword)
        local function active()
            return current() and (source==menu or Popup.current(menu,source))
        end
        if not active() or source._shelf_popup then return true end
        cancel_search()
        local dialog
        local function submit(value)
            if not active() or not Popup.current(source,dialog) then return end
            local query=require('weread.lib.search_query').trim(value)
            if #query>1024 then self:showInfo(_('Search text is too long.'));return end
            Popup.close(source)
            if query==keyword then return end
            if query=='' then Popup.close(menu) else find(source,query) end
        end
        dialog=require('ui/widget/inputdialog'):new{
            title=_('Find a ranking or category'),input=keyword,input_type='text',
            buttons={{
                {text=_('Clear'),callback=function() submit('') end},
                {text=_('Search'),is_enter_default=true,callback=function() submit(dialog:getInputText()) end},
            }},
        }
        Popup.show(source,dialog,function(widget) self:showInputDialog(widget) end)
        return true
    end
    local old_menu=self._discovery_menu;self._discovery_menu=nil
    if old_menu then UIManager:close(old_menu) end
    local title = _("Rankings and categories")
    local age=os.time()-data.loaded_at
    if age<0 or age>Data.CACHE_TTL then title = _("Cached") .. " · " .. title end
    menu = self:showList(title, {
        { text = _("Book rankings"), sub_item_table_func = function() return rows(data.ranks) end },
        { text = _("Browse categories"), sub_item_table_func = function() return rows(data.categories) end },
        { text = _("Refresh rankings and categories"), callback = function()
            if not current() then return end
            dismiss()
            self:showDiscoveryCategories(true)
        end },
    },nil,{left_icon='appbar.search'})
    if not menu then return end
    local select=menu.onMenuSelect
    menu.onMenuSelect=function(widget,item,...)
        if not current() then return true end
        cancel_search()
        if item and item.sub_item_table_func then
            item.sub_item_table=item.sub_item_table_func()
            item.sub_item_table_func=nil
        end
        return select(widget,item,...)
    end
    local close_level=menu.onClose
    if close_level then
        menu.onClose=function(widget,...)
            cancel_search()
            return close_level(widget,...)
        end
    end
    menu.onLeftButtonTap=function() return prompt(menu,'') end
    self._discovery_menu = menu
    local function forget()
        if self._discovery_menu == menu then
            self._discovery_menu = nil
            if not owner then self.discovery_epoch = (self.discovery_epoch or 0) + 1 end
        end
    end
    local on_close = menu.onCloseWidget
    menu.onCloseWidget = function(widget, ...)
        widget._shelf_closed=true
        cancel_search()
        Popup.close(widget)
        forget()
        if on_close then return on_close(widget, ...) end
    end
    menu.close_callback = forget
    if owner then Popup.show(owner, menu, function() end) end
end

function M:showDiscoveryCategories(refresh)
    cancel_saved_shelf(self)
    cancel_store_restore(self)
    return require("weread.ui.category_catalog").open(self,refresh)
end

local function initialChart()
    return { category_id = "rising", category_title = _("Rising · Published"), rank = true }
end

local function offline_store_actions(host)
    local account = OfficialProfile.account(host)
    local function action(text, open)
        return { text = text, callback = function()
            local view = host.shelf_view
            if host._weread_suspended or not view or view._shelf_popup or host._book_detail_view or host._download_library_job
                or OfficialProfile.account(host) ~= account then return end
            cancel_store_restore(host)
            if not host.discovery_loading then return open(view) end
        end }
    end
    local entries = {}
    if account and host.library_db:accountKey() == account then
        entries[1] = action(_("Downloaded books"), function()
            require("weread.ui.download_library").show(host)
        end)
    else
        entries[1] = action(_("Open local EPUB"), function()
            require("weread.ui.device_epub").open(host)
        end)
    end
    if account then
        entries[2] = action(_("Search saved books"), function(view)
            local current = view._discovery_current
            local function ready()
                return current() and not host._weread_suspended and not view._shelf_popup
                    and OfficialProfile.account(host) == account
            end
            return find_saved_books(host, view, ready, "", "", function(search, result)
                show_saved_book_results(host, view, current, search, result, 1)
            end)
        end)
    end
    return entries
end

function M:openBookstore()
    self:showBookstore(nil,'entry')
end

function M:showBookstore(batch_direction,entry)
    if self._profile_view then self:closeWeReadUI() end
    cancel_store_restore(self)
    local state = self.discovery_state
    if state and state.account ~= OfficialProfile.account(self) then
        self.discovery_state = nil
        state = nil
    end
    if not state then self._bookstore_history = nil end
    local actions = {
        { text = _("For you"), callback = function() self:loadDiscoveryBatch("recommend", nil, 0) end },
        { text = _("Search WeRead"), callback = function() self:showDiscoverySearch() end },
        { text = _("Browse books"), callback = function() self:showDiscoveryCategories() end },
    }
    local function turn_batch(previous, direction)
        local cursor = previous and state.history[#state.history] or state.next_cursor
        self:loadDiscoveryBatch(state.kind, state.keyword, cursor, previous, false, state, direction)
    end
    local has_next = state and state.has_more
    local has_previous = state and #state.history > 0
    if has_next then
        actions[#actions + 1] = { text = _("Next batch"), callback = function()
            turn_batch(false)
        end }
    end
    if has_previous then
        actions[#actions + 1] = { text = _("Previous batch"), callback = function()
            turn_batch(true)
        end }
    end
    local title = _("Bookstore")
    if state then
        title = state.kind == "search" and PluginUtil.T(_("Search: %1"), state.keyword) or _("For you")
        if state.kind=='search' and state.source_kind=='public' then title=PluginUtil.T(_("Public search: %1"),state.keyword) end
        if state.kind == "similar" then title = PluginUtil.T(_("Similar to: %1"), state.book_title) end
        if state.kind == "category" then title = state.category_title end
        if state.cached or os.time() - state.loaded_at > Data.CACHE_TTL then title = _("Cached") .. " · " .. title end
    end
    local position=not batch_direction and state and state._browse_position
    local view=self.shelf_view
    if not batch_direction and state and view and view._bookstore_state==state and not view._shelf_closed then
        position=view_position(view)
    end
    local restore=not state and {} or nil
    self:showDiscoveryPage("store", state and state.books or {}, {
        title = title, actions = actions,
        empty_actions = not state and not require('weread.lib.network_link').available(self)
            and offline_store_actions(self) or nil,
        bookstore_restore=restore,
        bookstore_state=state,rotation_anchor=position and position.anchor,focus_book_id=position and position.focus,
        last_page=batch_direction==-1,
        on_previous_batch=has_previous and function() turn_batch(true,-1) end or nil,
        on_next_batch=has_next and function() turn_batch(false,1) end or nil,
        on_back = state and function() return BookstoreNavigation.back(self, state) end or nil,
        empty_text = state and (state.kind == "similar" and _("No similar books found.")
            or state.kind == "search" and _("No search results.") or _("No books found."))
            or _("Choose For you or search to discover books."),
        on_refresh = function()
            self:loadDiscoveryBatch(state and state.kind or "category", state and state.keyword,
                state and state.cursor or 0, false, true, state or initialChart())
        end,
    })
    if state then
        if entry=='search' then self:showDiscoverySearch() end
        return
    end
    local function current()
        local owner=self.shelf_view
        return not self._weread_suspended and owner and owner._discovery_current and owner._discovery_current()
            and owner._bookstore_restore==restore and not self.discovery_state
            and not owner._shelf_popup and not self.category_catalog_request
    end
    if not current() then return end
    require('weread.ui.discovery_request').restore(self,current,function(saved)
        if saved then BookstoreNavigation.show(self,saved) end
        if entry=='search' then
            self:showDiscoverySearch()
        elseif entry=='entry' and not saved and require('weread.lib.network_link').available(self) then
            self:loadDiscoveryBatch("category", nil, 0, false, false, initialChart())
        end
    end)
end

function M:cancelDiscoveryRequest()
    require("weread.ui.category_catalog").cancel(self)
    if self.category_search_cancel then self.category_search_cancel() end
    local suggestions=package.loaded['weread.ui.search_suggestions']
    if suggestions then suggestions.cancel(self) end
    local saved=package.loaded['weread.ui.saved_searches']
    if saved then saved.cancel(self) end
    return require("weread.ui.discovery_request").cancel(self)
end

function M:loadDiscoveryBatch(kind, keyword, cursor, previous, refresh, context, batch_direction)
    cancel_saved_shelf(self)
    if kind=='search' and cursor==0 and not previous and not refresh then
        pcall(function()
            require('weread.lib.recent_searches').record(self,keyword,type(context)=='table' and context.public_search==true or false)
        end)
    end
    return require("weread.ui.discovery_request").load(self, kind, keyword, cursor, previous, refresh, context, batch_direction)
end

return M
