-- Bookshelf, book, chapter, public-account, and search UI flows.
local BookReviews = require("weread.lib.book_reviews")
local BookStore = require("weread.lib.book_store")
local ConfirmBox = require("ui/widget/confirmbox")
local Content = require("weread.lib.content")
local NetworkLink = require("weread.lib.network_link")
local ShelfGroups = require("weread.lib.shelf_groups")
local ShelfFlags = require("weread.lib.shelf_flags")
local ShelfFilters = require("weread.lib.shelf_filters")
local ShelfSearch = require("weread.lib.shelf_search")
local ShelfProgress = require("weread.lib.shelf_progress")
local ShelfSnapshot = require("weread.lib.shelf_snapshot")
local ShelfTime = require("weread.lib.shelf_time")
local VolatileShelf = require("weread.lib.volatile_shelf")
local InputDialog = require("ui/widget/inputdialog")
local logger = require("weread.lib.logger")
local TextViewer = require("ui/widget/textviewer")
local UIManager = require("ui/uimanager")
local WeRead = require("weread.lib.protocol")
local ReadAccess = require("weread.lib.read_access")
local DiscoveryData = require("weread.lib.discovery_data")
local OfficialProfile = require('weread.lib.official_gateway_profile')
local ShelfSource = require('weread.lib.shelf_source')

local PluginUtil = require("weread.lib.plugin_util")
local _ = PluginUtil.tr
local T = PluginUtil.T
local log_error = PluginUtil.log_error
local display_error = PluginUtil.display_error
local file_exists = PluginUtil.file_exists

local M = {}
local sortBooks
local GROUP_SELECTION_KEY = 'shelf_multi_groups_v1'
local LOCAL_GROUPS_KEY = 'shelf_local_groups_v1'
local ShelfBrowse = require('weread.lib.shelf_browse')
local group_owner

local function read_shelf_preference(host,key,preferences,account)
    if preferences and preferences.account==account then return true,preferences.values[key] end
    local db=OfficialProfile.library(host)
    if not db or type(db.getProfileState)~='function' then return false end
    return pcall(db.getProfileState,db,key)
end

local function load_local_groups(host,preferences)
    local model=require('weread.lib.local_shelf_groups')
    local account=group_owner(host)
    if not account then
        host.shelf_local_state,host.shelf_local_original,host.shelf_local_owner=nil,nil,nil;return
    end
    local ok,state=read_shelf_preference(host,LOCAL_GROUPS_KEY,preferences,account)
    if not ok or group_owner(host)~=account or state~=nil and not model.valid(state) then
        host.shelf_local_state,host.shelf_local_original,host.shelf_local_owner=nil,nil,nil;return
    end
    host.shelf_local_state,host.shelf_local_original,host.shelf_local_owner=state or model.empty(),state,account
end

local function load_local_pins(host,preferences)
    local model=require('weread.lib.local_shelf_pins')
    local account=group_owner(host)
    if not account then
        host.shelf_pins_state,host.shelf_pins_original,host.shelf_pins_owner=nil,nil,nil;return
    end
    local ok,state=read_shelf_preference(host,model.KEY,preferences,account)
    if not ok or group_owner(host)~=account or state~=nil and not model.valid(state) then
        host.shelf_pins_state,host.shelf_pins_original,host.shelf_pins_owner=nil,nil,nil;return
    end
    host.shelf_pins_state,host.shelf_pins_original,host.shelf_pins_owner=state or model.empty(),state,account
end

group_owner=function(host)
    local db=OfficialProfile.library(host)
    if not db or type(db.accountKey)~='function' then return nil end
    local ok,account=pcall(db.accountKey,db)
    return ok and type(account)=='string' and account~='' and account or nil
end

local function project_local_groups(host)
    local groups={};for _,group in ipairs(host.shelf_cloud_groups or {}) do groups[#groups+1]=group end
    if host.shelf_local_state and host.shelf_local_owner==group_owner(host) then
        local local_groups=require('weread.lib.local_shelf_groups').project(host.shelf_local_state,host.shelf_regular,
            function(label) return T(_('Local · %1'),label) end)
        for _,group in ipairs(local_groups or {}) do groups[#groups+1]=group end
    end
    host.shelf_groups=groups
end

local function load_group_selection(host,preferences)
    local account=group_owner(host)
    if host._shelf_multi_loaded and host._shelf_multi_owner==account then return end
    if host._shelf_multi_loaded and host._shelf_multi_owner~=account then host.shelf_group_key=nil end
    host._shelf_multi_loaded=true;host._shelf_multi_owner=account;host.shelf_multi_groups={}
    if account then
        local ok,state=read_shelf_preference(host,GROUP_SELECTION_KEY,preferences,account)
        if ok and group_owner(host)==account and type(state)=='table' then
            host.shelf_multi_groups=ShelfGroups.normalize(state.keys) or {}
        end
    end
end

local function save_group_selection(host,keys)
    keys=ShelfGroups.normalize(keys)
    local account=group_owner(host);local db=OfficialProfile.library(host)
    if not keys or not account or not db or type(db.putProfileState)~='function' then return false end
    local ok,saved=pcall(db.putProfileState,db,GROUP_SELECTION_KEY,{keys=keys})
    if not ok or saved~=true or group_owner(host)~=account then return false end
    host.shelf_multi_groups=keys;host._shelf_multi_loaded=true;host._shelf_multi_owner=account
    return true
end

local function cover_subprocess_runner()
    local ok, ffiutil = pcall(require, "ffi/util")
    if not ok or type(ffiutil.runInSubProcess) ~= "function" then return nil end
    return {
        run = function(callback) return ffiutil.runInSubProcess(callback, true) end,
        write_all = function(fd, data) return ffiutil.writeToFD(fd, data, true) end,
        is_done = function(pid) return ffiutil.isSubProcessDone(pid) end,
        terminate = function(pid) return ffiutil.terminateSubProcess(pid) end,
        read_all = function(fd) return ffiutil.readAllFromFD(fd) end,
    }
end

local function terminate_cover_job(job)
    if job.termination_requested then return end
    job.termination_requested = true
    local ok = pcall(job.runner.terminate, job.pid)
    if not ok then
        job.termination_requested = nil
        logger.warn("bookshelf cover worker termination failed")
    end
end

local local_cache_fields = {
    cache_dir = true,
    cached_file = true,
    cached_full_book = true,
    cached_chapters = true,
}

local function keep_local_cache(record)
    local local_record = {}
    for key, value in pairs(record or {}) do
        if local_cache_fields[key] then local_record[key] = value end
    end
    return local_record
end

local function has_book_details(book)
    if type(book) ~= "table" then return false end
    if (tonumber(book.detail_updated_at) or 0) > 0 then return true end
    for _, key in ipairs({
        "intro", "publisher", "isbn", "wordCount", "newRating",
        "translator", "categoryName", "publishTime",
    }) do
        if book[key] ~= nil and book[key] ~= "" then return true end
    end
    return false
end

local function list_items_per_page()
    local perpage = 14
    if G_reader_settings and G_reader_settings.readSetting then
        perpage = tonumber(G_reader_settings:readSetting("items_per_page")) or perpage
    end
    return math.max(4, perpage)
end

local function cancel_shelf_open(host)
    local loader=package.loaded['weread.ui.saved_shelf_open']
    if loader then loader.cancel(host) end
end

function M:openCachedBookshelf(restore_browse_position, return_position, before_open)
    if self._weread_suspended then return false end
    local db=OfficialProfile.library(self)
    local account=group_owner(self)
    local function open(snapshot)
        if account~=group_owner(self) then return false end
        if return_position then
            if return_position.account~=group_owner(self) or before_open and not before_open() then return false end
            self:showBookshelf(false,return_position,snapshot)
            return true
        end
        self:closeWeReadUI()
        return self:showBookshelf(restore_browse_position,nil,snapshot)
    end
    if not account or not self.client or not db.getShelfSnapshot or VolatileShelf.get(self) then
        return open()
    end
    if restore_browse_position~=false then self:checkpointShelfBrowse() end
    return require('weread.ui.saved_shelf_open').start(self,account,open)
end

function M:showBookshelf(restore_browse_position, return_position, snapshot)
    cancel_shelf_open(self)
    if self._profile_view then self:closeWeReadUI() end
    if not return_position and restore_browse_position~=false then self:checkpointShelfBrowse() end
    local account=group_owner(self)
    local position = return_position or restore_browse_position ~= false and self._shelf_browse_position
    if position and position.account ~= account then
        self._shelf_browse_position, self.shelf_view_pages = nil, nil
        position, return_position = nil, nil
    end
    local volatile = VolatileShelf.get(self)
    local cached, archives, preferences
    if volatile then cached, archives = volatile.books, volatile.archives
    elseif snapshot then
        if snapshot.account~=account then return end
        cached, archives, preferences = snapshot.books, snapshot.archives, snapshot.preferences
    else
        local db=OfficialProfile.library(self)
        if db then cached, archives, preferences = db:getShelfSnapshot(true) end
    end
    if return_position then
        load_group_selection(self,preferences)
        self.shelf_group_key, self.shelf_multi_groups = position.group_key, position.group_keys
    end
    if not position and restore_browse_position~=false and account and type(archives)=='table'
        and not (volatile and volatile.groups_incomplete) then
        local ok,stored=read_shelf_preference(self,ShelfBrowse.KEY,preferences,account)
        local saved=ok and ShelfBrowse.normalize(stored)
        if saved and account==group_owner(self) then
            self._shelf_saved_browse={account=account,position=saved}
            load_group_selection(self,preferences)
            if ShelfBrowse.same_groups(saved.group_keys,self.shelf_multi_groups or {}) then
                self.shelf_group_key=saved.group_key
                position=saved
            else position={mode=saved.mode,keyword=saved.keyword,page=1} end
        end
    end
    if cached and (#cached > 0 or archives ~= nil) then
        self:applyShelfSnapshot(cached, archives, volatile ~= nil, preferences)
        if position and (position.group_key~=self.shelf_group_key
            or not ShelfBrowse.same_groups(position.group_keys or {},self.shelf_multi_groups or {})
            or position.mode=='books' and position.filters and not ShelfFilters.same(position.filters,self.shelf_filters)) then
            position={mode=position.mode,keyword=position.keyword,page=1}
        end
        local options = { browse_position = position, shelf_preferences = preferences }
        local shelf = self.settings:get("shelf")
        -- Only old caches lack archive metadata; an empty archive is current.
        if archives == nil and not OfficialProfile.enabled(self.settings) and not shelf.groups_refresh_hint_shown then
            options.on_shown = function(view)
                local hint = ConfirmBox:new{
                    text = _("Get the latest bookshelf to show your WeRead book groups.\n\nYou can also do this later with the refresh button in the top bar."),
                    ok_text = _("Get latest"), cancel_text = _("Later"),
                    ok_callback = function()
                        UIManager:nextTick(function()
                            if self.shelf_view == view then view.on_refresh() end
                        end)
                    end,
                }
                hint.movable[1].radius = 0
                UIManager:show(hint)
                local current_shelf = self.settings:get("shelf")
                current_shelf.groups_refresh_hint_shown = true
                self.settings:set("shelf", current_shelf)
                self.settings:flush()
            end
        end
        self:showShelfView(position and position.mode or "books", position and position.keyword, nil, options)
        if volatile and volatile.groups_incomplete then
            self:showTransientInfo(_("The bookshelf did not include group information. This temporary list is not saved; refresh again later."), 5)
        end
        return
    end
    if return_position then
        self:showShelfView(position.mode, position.keyword, nil, { browse_position = position })
        return
    end
    if not NetworkLink.available(self) then
        self:applyShelfSnapshot({}, nil)
        self:showShelfView('books')
        return true
    end
    self:refreshBookshelf()
end

function M:checkpointShelfBrowse()
    local chapters=self._saved_chapter_menu
    if chapters and chapters._save_browse then chapters._save_browse() end
    local view=self.shelf_view
    if view and not view._download_view and view._plan_browse_checkpoint then view._plan_browse_checkpoint() end
    if view and view._shelf_checkpoint then view._shelf_checkpoint() end
end

function M:closeWeReadUI(keep_book_search)
    if self._device_library then require('weread.ui.device_library').cancel(self) end
    if self._favorite_thoughts then require('weread.ui.favorite_thoughts').cancel(self) end
    if self._device_epub_picker then require('weread.ui.device_epub').cancel(self) end
    if self.closeCacheManagement then self:closeCacheManagement() end
    if self.cancelBookCacheStatus then self:cancelBookCacheStatus() end
    self:checkpointShelfBrowse()
    cancel_shelf_open(self)
    self:cancelSavedChapterLoad()
    local chapter_open=package.loaded['weread.ui.cached_chapter_open']
    if chapter_open then chapter_open.cancel(self) end
    if self._unindexed_resume_job then require('weread.ui.unindexed_resume').cancel(self) end
    local catalog_status=package.loaded['weread.ui.catalog_download_status']
    if catalog_status then catalog_status.cancel(self) end
    local mark_navigation=package.loaded['weread.ui.my_mark_navigation']
    if mark_navigation and mark_navigation.cancel_incoming then mark_navigation.cancel_incoming(self) end
    local thought_replies = package.loaded['weread.ui.thought_replies']
    if thought_replies then thought_replies.cancel(self) end
    local reviews = package.loaded['weread.ui.native_book_reviews']
    if reviews then reviews.cancel(self) end
    local gateway_reviews = package.loaded['weread.ui.gateway_book_reviews']
    if gateway_reviews then gateway_reviews.cancel(self) end
    local saved_reviews=package.loaded['weread.ui.saved_book_reviews']
    if saved_reviews then saved_reviews.cancel(self) end
    local notebooks=package.loaded['weread.ui.notebook_catalog']
    if notebooks then notebooks.cancel(self) end
    local offline_changes=package.loaded['weread.ui.offline_changes']
    if offline_changes then offline_changes.cancel(self) end
    local downloads=package.loaded['weread.ui.download_library']
    if downloads then downloads.cancel(self) end
    if self.closeOfflineTimeUI then self:closeOfflineTimeUI() end
    local selection=package.loaded['weread.ui.selection_thought']
    if selection then selection.cancel(self) end
    self:cancelShelfCovers()
    if self.cancelBookCacheCleanup then self:cancelBookCacheCleanup() end
    if self.cancelMPDownloadRecovery then self:cancelMPDownloadRecovery() end
    if self.cancelMPArticleCleanup then self:cancelMPArticleCleanup() end
    if self.cancelWebRenewal then self:cancelWebRenewal() end
    require('weread.ui.catalog_request').cancel(self)
    require('weread.ui.download_recovery').cancel(self)
    if self.cancelMPArticleCatalog then self:cancelMPArticleCatalog() end
    if self.cancelMPArticleDownload then self:cancelMPArticleDownload() end
    if self.cancelMPLink then self:cancelMPLink() end
    if self.cancelPersonalUpload then self:cancelPersonalUpload() end
    if self.cancelPersonalOriginal then self:cancelPersonalOriginal() end
    if self.cancelMPArticleExport then self:cancelMPArticleExport() end
    if self.cancelMPArticleActions then self:cancelMPArticleActions() end
    if self.cancelMyCloudMarks then self:cancelMyCloudMarks() end
    if not keep_book_search and self.cancelBookSearch then self:cancelBookSearch() end
    if self.cancelShelfState then self:cancelShelfState() end
    if self.cancelReadingLanguage then self:cancelReadingLanguage() end
    if self.cancelLocalNotesExport then self:cancelLocalNotesExport() end
    if self.closeReaderLinkUI then self:closeReaderLinkUI() end
    if self.cancelCloudSourcePosition then self:cancelCloudSourcePosition() end
    if self.cancelShelfRefresh then self:cancelShelfRefresh() end
    if self.cancelDiscoveryRequest then self:cancelDiscoveryRequest() end
    if self.cancelBookMetadata then self:cancelBookMetadata() end
    if self.cancelBookReading then self:cancelBookReading() end
    local native_direct=package.loaded['weread.ui.native_direct_reading']
    if native_direct then native_direct.cancel(self) end
    local native_cleanup=package.loaded['weread.ui.native_direct_cleanup']
    if native_cleanup then native_cleanup.cancel(self) end
    local native_home=package.loaded['weread.ui.native_home_resume']
    if native_home then native_home.cancel(self) end
    local direct_navigation=package.loaded['weread.ui.native_direct_navigation']
    if direct_navigation then direct_navigation.cancel(self) end
    local direct_position=package.loaded['weread.ui.native_direct_position']
    if direct_position then direct_position.cancel(self) end
    local direct_cloud=package.loaded['weread.ui.native_direct_cloud_open']
    if direct_cloud then direct_cloud.cancel(self) end
    local direct_search_open=package.loaded['weread.ui.native_direct_search_open']
    if direct_search_open and not keep_book_search then direct_search_open.cancel(self) end
    local direct_online_search=package.loaded['weread.ui.native_direct_online_navigation']
    if direct_online_search then direct_online_search.cancel(self) end
    if self.cancelReadStatsRequest then self:cancelReadStatsRequest() end
    if self.stopHomeStatusTimer then self:stopHomeStatusTimer() end
    if self.closeHomeControls then self:closeHomeControls(false) end
    if self._stats_busy_generation then
        self._stats_busy_generation = nil
        self:closeBusy()
    end
    if self.cancelShelfProgress then self:cancelShelfProgress() end
    if self.cancelProfileRefresh then self:cancelProfileRefresh() end
    self.discovery_epoch = (self.discovery_epoch or 0) + 1
    -- Close from the topmost view down so no full-screen WeRead widget remains
    -- in UIManager's window stack after a document is opened.
    local seen = {}
    for _, field in ipairs({
        "_discovery_menu",
        "_mp_article_list_view",
        "_home_controls_menu",
        "_home_prefetch_confirmation",
        "_profile_goal_dialog",
        "_read_stats_view",
        "_profile_view",
        "_saved_chapter_menu",
        "_chapter_download_selection",
        "_chapter_list_view",
        "_book_detail_view",
        "shelf_view",
    }) do
        local view = self[field]
        self[field] = nil
        if view and not seen[view] then
            seen[view] = true
            UIManager:close(view)
        end
    end
end

function M:onWeReadAccountChanged()
    self._combined_chapter_health=nil
    if self.cancelOfflineShelfChecks then self:cancelOfflineShelfChecks() end
    if self._native_account_location then require('weread.lib.native_account_location').cancel_checkpoint(self) end
    local reconnect=package.loaded['weread.ui.native_direct_reconnect'];if reconnect then reconnect.cancel(self) end
    local covers=package.loaded['weread.lib.shelf_cover_bitmap_cache'];if covers then covers.clear() end
    local copy_resume=package.loaded['weread.ui.native_direct_copy_resume'];if copy_resume then copy_resume.cancel(self) end
    local image_refresh=package.loaded['weread.ui.native_direct_image_refresh'];if image_refresh then image_refresh.cancel(self) end
    self._native_auto_time_epoch=(self._native_auto_time_epoch or 0)+1
    local auto_time=package.loaded['weread.lib.native_direct_time_auto'];if auto_time then auto_time.cancel(self) end
    self._native_auto_time_blocked=nil
    self._guest_recent_searches=nil
    require('weread.ui.prefetch_auth_recovery').cancel(self)
    self._prefetch_auth_attempts=nil
    self._resume_chapter_prefetch=nil
    self._chapter_open_intent=nil
    if self.downloader then self.downloader:cancelPrefetch('account_changed') end
    local offline=package.loaded['weread.ui.finish_offline']
    if offline then offline.cancel_sync(self);offline.cancel_dialog(self) end
    local member=package.loaded['weread.ui.membership_offline'];if member then member.cancel_sync(self);member.cancel_dialog(self) end
    VolatileShelf.clear(self)
    local personal=package.loaded['weread.ui.personal_marks']
    if personal then personal.detach(self) end
    require('weread.ui.mp_reader_open').cancel(self)
    if self._read_resume_token then require('weread.ui.read_resume').cancel(self) end
    if self.source_navigation then self.source_navigation:cancel() end
    if self.source_close then self.source_close:cancel() end
    if self.source_position then self.source_position:on_account_changed() end
    if self.native_renewal then self.native_renewal:cancel() end
    if self.native_authorization then self.native_authorization:cancel() end
    if self.offline_time then self.offline_time:stop("account_unavailable") end
    local time_source=package.loaded['weread.lib.native_direct_offline_time'];if time_source then time_source.cancel(self) end
    if self.read_report then self.read_report:stop("account_changed") end
    if self.progress_sync and self.progress_sync.on_account_changed then self.progress_sync:on_account_changed() end
    self:closeWeReadUI()
    self.discovery_state = nil
    self._bookstore_history = nil
    self._home_browse_position = nil
    self._home_saved_browse = nil
    self._shelf_browse_position = nil
    self._shelf_saved_browse = nil
    self.shelf_filters, self._shelf_unsaved_filters = nil, nil
    local downloads=package.loaded['weread.ui.download_library']
    if downloads then downloads.clearBrowsePosition() end
    self.discovery_categories = nil
    self.shelf_progress_retry_at = nil
    self.shelf_regular = nil
    self.shelf_mp = nil
    self.shelf_books = nil
    self.shelf_groups = nil
    self.shelf_cloud_groups = nil
    self.shelf_local_state,self.shelf_local_original,self.shelf_local_owner=nil,nil,nil
    self.shelf_ungrouped_known = nil
    self.shelf_group_key = nil
    self.shelf_multi_groups = nil
    self._shelf_multi_loaded = nil
    self._shelf_multi_owner = nil
    self._shelf_search_fold = nil
    self.shelf_search_keyword = nil
    self.shelf_view_pages = nil
    if self.offline_time then self.offline_time:resume() end
    local time_options=self.settings and self.settings.get and self.settings:get('offline_time',{})
    if not auto_time and type(time_options)=='table' and time_options.enabled==true and time_options.auto_native==true then
        auto_time=require('weread.lib.native_direct_time_auto')
    end
    if auto_time then auto_time.start(self) end
    if personal then personal.attach(self) end
end

function M:loadShelfFilters(preferences)
    local account = group_owner(self)
    if account and self._shelf_unsaved_filters == account then return end
    local ok, stored
    if account then ok, stored = read_shelf_preference(self, ShelfFilters.KEY, preferences, account) end
    if account ~= group_owner(self) then return end
    local shelf = self.settings:get("shelf")
    self.shelf_filters = ShelfFilters.normalize(account and ok and type(stored) == 'table' and stored
        or { reading = shelf.filter_reading, download = shelf.filter_download, pin = shelf.filter_pin })
end

function M:applyShelfSnapshot(all_books, archives, preserve_volatile, preferences)
    local owner=self.shelf_view
    local metadata=self.book_metadata_context
    local rebase=metadata and metadata.begin_shelf_update and metadata.begin_shelf_update()
    local owned_status=owner and self._shelf_state_menu and owner._shelf_popup==self._shelf_state_menu
        and not self._book_detail_view and owner._shelf_snapshot_redraw
    if not preserve_volatile then VolatileShelf.clear(self) end
    local db=OfficialProfile.library(self)
    if not preferences and db and db.getShelfPreferences then
        local ok,result=pcall(db.getShelfPreferences,db)
        if ok then preferences=result end
    end
    load_group_selection(self,preferences)
    self:loadShelfFilters(preferences)
    self._shelf_search_fold = nil
    self.shelf_regular = {}
    self.shelf_mp = {}
    for _i, book in ipairs(all_books or {}) do
        if WeRead.is_mp_book(book.book_id or book.bookId) then
            table.insert(self.shelf_mp, book)
        else
            table.insert(self.shelf_regular, book)
        end
    end
    self.shelf_books = self.shelf_regular
    self.shelf_groups, self.shelf_ungrouped_known = ShelfGroups.list(archives, self.shelf_regular, _("Unnamed group"), _("Uncategorized"))
    -- Keep an active uncategorized selection empty when its last book is
    -- assigned to a group, rather than unexpectedly showing the full shelf.
    if self.shelf_ungrouped_known and #self.shelf_groups>0 and not ShelfGroups.find(self.shelf_groups,'__ungrouped__') then
        local selected=self.shelf_group_key=='__ungrouped__'
        for _i,key in ipairs(self.shelf_multi_groups or {}) do
            if key=='__ungrouped__' then selected=true;break end
        end
        if selected then
            self.shelf_groups[#self.shelf_groups+1]={key='__ungrouped__',label=_('Uncategorized'),books={}}
        end
    end
    self.shelf_cloud_groups=self.shelf_groups
    load_local_groups(self,preferences)
    load_local_pins(self,preferences)
    project_local_groups(self)
    if self.shelf_group_key and not ShelfGroups.unique(self.shelf_groups, self.shelf_group_key) then
        self.shelf_group_key = nil
        if self.shelf_view_pages then self.shelf_view_pages.books = 1 end
    end
    if rebase then rebase() end
    if owned_status and self.shelf_view==owner and not owner._shelf_closed then
        -- Account data changed beneath an owned status popup. Wait for it to
        -- close, then rebuild from the new snapshot rather than stale rows.
        local current=require('weread.ui.page_scope').capture(self,owner)
        require('weread.ui.shelf_popup').redraw(owner,function()
            if current() and not self._book_detail_view and not self._shelf_state_menu then
                owner._shelf_snapshot_redraw()
            end
        end)
    elseif owner and self._book_detail_view and owner._shelf_snapshot_redraw and not owner._shelf_closed then
        -- The detail must remain visible; bind its eventual return to the
        -- newly applied snapshot and the same account/document context.
        owner._shelf_snapshot_detail=self._book_detail_view
        owner._shelf_snapshot_current=require('weread.ui.page_scope').capture(self,owner)
    end
end

function M:requireShelfLogin()
    if NetworkLink.protected(self) then
        self:showWeReadDeviceProtection()
        return false
    end
    if self.client.shelf_authentication then
        local ready, reason = self.client:shelf_authentication()
        if ready then return true end
        if reason == "native_required" and self.native_authorization then
            self.native_authorization:showMenu()
            return false
        end
        if reason == "login_required" then
            self:showTransientInfo(_("Please scan the QR code to log in first."), 2)
            UIManager:scheduleIn(0.2, function() self.qr_login:start() end)
            return false
        end
    end
    return self:requireLogin(false, true)
end

function M:cancelShelfRefresh()
    local context = self.shelf_refresh_context
    if not context then return end
    context.cancelled = true
    self.shelf_refresh_context, self.shelf_refreshing = nil, nil
    if self.shelf_refresh_worker then self.shelf_refresh_worker:cancel() end
    if context.renewal_job and self.native_renewal then self.native_renewal:cancel(context.renewal_job) end
    if context.old_view then pcall(context.old_view.setRefreshing, context.old_view, false) end
    if self.busy_message == context.busy then self:closeBusy() end
end

local function shelf_refresh_offline(host,view)
    if view and host.shelf_view==view and host.showTransientInfo then
        host:showTransientInfo(_("Connect to Wi-Fi to refresh. The current list is still available."),3)
    else host:showOffline(_("Bookshelf")) end
end

function M:refreshBookshelf(old_view, view_options)
    cancel_shelf_open(self)
    if self.shelf_refreshing then return end
    if NetworkLink.protected(self) then
        self:showWeReadDeviceProtection()
        return
    end
    if self.client.shelf_authentication and not NetworkLink.available(self) then
        shelf_refresh_offline(self,old_view)
        return
    end
    if not self:requireShelfLogin() then return end
    self.shelf_refreshing = true
    local context = { old_view = old_view }
    self.shelf_refresh_context = context
    local refresh_epoch = self.discovery_epoch or 0
    local db=self.library_db
    local account_key = group_owner(self)
    local scope = self.settings.get_auth_scope and self.settings:get_auth_scope()
    local source = ShelfSource.mode(self.settings)
    if self.native_renewal then
        context.native_revision = ShelfSource.selection(self.settings).revision
    end
    local function still_current()
        return not context.cancelled and (self.discovery_epoch or 0) == refresh_epoch
            and account_key==group_owner(self)
            and (not scope or self.settings:auth_scope_matches(scope))
            and ShelfSource.mode(self.settings) == source
    end
    local owner=self.shelf_view
    context.on_disconnect=function()
        if self.shelf_refresh_context~=context then return end
        local live=still_current() and not self._weread_suspended
            and self.shelf_view==owner and (not owner or not owner._shelf_closed)
        self:cancelShelfRefresh()
        if live then shelf_refresh_offline(self,old_view) end
    end
    -- A finishing thumbnail batch must not replace the view being refreshed.
    self:cancelShelfCovers()
    if old_view then old_view:setRefreshing(true) end
    local function done()
        if self.shelf_refresh_context ~= context then return end
        self.shelf_refresh_context, self.shelf_refreshing = nil, nil
        if old_view and still_current() then old_view:setRefreshing(false) end
        if self.busy_message == context.busy then self:closeBusy() end
    end
    self:showBusy(_("Loading bookshelf..."), function() self:cancelShelfRefresh() end)
    context.busy = self.busy_message
    local launch
    local function complete(ok, result)
        if not still_current() then done() return end
        if self.client.shelf_authentication and not NetworkLink.available(self) then
            return context.on_disconnect()
        end
        if not ok and result == "shelf_source/native_expired" and self.native_renewal and not context.recovery_attempted then
            context.recovery_attempted = true
            local function renewed(success)
                if self.shelf_refresh_context ~= context or not still_current() then done() return end
                if success then launch(false, false)
                elseif source == "auto" then launch(false, true)
                else complete(false, "shelf_source/native_unavailable") end
            end
            local renewing, job = self.native_renewal:start({ expected_revision = context.native_revision }, renewed)
            if renewing then context.renewal_job = job else renewed(false) end
            return
        end
        done()
        if not still_current() then return end
        if ok and type(result) == "table" and result._native_revision ~= nil then
            local selected = require("weread.lib.shelf_source").selection(self.settings)
            if not selected.credentials or selected.revision ~= result._native_revision then return end
        end
        if ok and type(result) == "table" and result._web_revision ~= nil
            and require("weread.lib.shelf_source").web_revision(self.settings) ~= result._web_revision then return end
        if not ok then
            logger.err("load bookshelf failed:", log_error(result))
            if result == "shelf_source/rate_limited" then
                local message = _("WeRead is limiting requests. Please try again later.")
                if old_view and self.showTransientInfo then self:showTransientInfo(message, 3) else self:showInfo(message) end
                return
            end
            if result == "shelf_source/native_unavailable" or result == "shelf_source/native_required" then
                self:showInfo(_("E-Ink bookshelf could not be read. Authorize again, or choose Automatic or Standard bookshelf."))
                return
            end
            if type(result) == "string" and result:match("^shelf_source/") then
                result = _("Bookshelf is unavailable. Check the network and authorization, then try again.")
            end
            self:showInfo(T(
                _("Load bookshelf failed:\n%1\n\nIf other account features still work, use Search to find and download books."),
                display_error(result)
            ))
            return
        end
        local groups_incomplete = type(result) == "table" and result.archive == nil
        if groups_incomplete then
            -- Never pair new membership with old groups or replace a complete
            -- snapshot with an answer that did not provide group information.
            local previous=VolatileShelf.get(self)
            local previous_saved=false
            if previous and previous.groups_incomplete then previous=nil end
            if not previous and db and type(db.getShelfSnapshot)=='function' then
                local books,archives=db:getShelfSnapshot()
                if type(archives)=='table' and type(books)=='table' then previous={books=books,archives=archives};previous_saved=true end
            end
            if previous then
                if view_options and view_options.on_loaded then view_options.on_loaded(previous_saved,previous,true) end
                self:showInfo(_("The bookshelf did not include group information. Your previous complete bookshelf is unchanged; refresh again later."))
                return
            end
        end
        local all_books = type(result) == "table"
            and type(result.books) == "table"
            and result.books
            or {}
        local archives = type(result) == "table" and type(result.archive) == "table" and result.archive or {}
        local cache_archives=not groups_incomplete and archives or nil
        local snapshot_saved=db~=nil and not groups_incomplete and db:cacheShelf(all_books, cache_archives)==true
        local refreshed_progress
        if snapshot_saved and type(result) == "table" and result._shelf_source == "native" and result._display_progress then
            if self.cancelShelfProgress then self:cancelShelfProgress() end
            local called, saved, ids = pcall(self.library_db.putShelfProgress, self.library_db, result._display_progress, true)
            if called and saved then refreshed_progress = ids end
        end
        if snapshot_saved then UIManager:nextTick(function()
            if still_current() then
                require('weread.ui.finish_offline').pump(self,true)
                require('weread.ui.membership_offline').pump(self,true)
            end
        end) end
        self.shelf_active_source = type(result) == "table" and result._shelf_source or "gateway"
        if type(result) == "table" and result._native_fallback then
            self:showTransientInfo(_("E-Ink bookshelf is unavailable. Using the standard bookshelf for this refresh."), 3)
        elseif type(result) == "table" and result._gateway_fallback then
            self:showTransientInfo(_("The standard connection is unavailable. Using the Web bookshelf for this refresh."), 3)
        end
        local old_group_key = self.shelf_group_key
        self:applyShelfSnapshot(all_books, archives)
        local snapshot = { books = all_books, archives = archives, groups_incomplete = groups_incomplete or nil,
            refreshed_progress = refreshed_progress }
        if not snapshot_saved then VolatileShelf.remember(self, snapshot, result) end
        if view_options and view_options.on_loaded then
            view_options.on_loaded(snapshot_saved, snapshot, groups_incomplete)
            return
        end
        local next_options = {}
        for key, value in pairs(view_options or {}) do next_options[key] = value end
        next_options.prepared_shelf = nil
        next_options.refresh_progress = refreshed_progress or true
        if old_group_key ~= self.shelf_group_key then
            next_options.page, next_options.scroll_offset, next_options.browse_position = 1, nil, nil
        end
        -- showShelfView closes the current shelf while replacing it.
        if old_view and old_view~=self.shelf_view and not old_view._shelf_closed then UIManager:close(old_view) end
        self:showShelfView(
            view_options and view_options.mode or self.shelf_view_mode or "books",
            view_options and view_options.keyword or nil,
            nil,
            next_options
        )
        if not snapshot_saved and self.showTransientInfo then
            self:showTransientInfo(_(groups_incomplete and 'The bookshelf did not include group information. This temporary list is not saved; refresh again later.'
                or 'Could not save the bookshelf for offline use. The current list is still available.'), 5)
        end
    end
    local started
    if self.client.shelf_authentication then
        if not self.shelf_refresh_worker then
            self.shelf_refresh_worker = require("weread.lib.memory_worker"):new{
                scheduler = UIManager, codec = self.client, max_bytes = 8 * 1024 * 1024,
            }
        end
        launch = function(recover_auth, skip_native)
            if not require('weread.lib.network_link').available(self) then return context.on_disconnect() end
            local ok = self.shelf_refresh_worker:start(function()
                if not still_current() then return { ok = false, error = "shelf_source/session_changed" } end
                local fetched, value = pcall(self.client.get_shelf, self.client,
                    { is_current = still_current, recover_auth = recover_auth, skip_native = skip_native })
                if fetched then return { ok = true, value = value } end
                return { ok = false, error = type(value) == "string" and value:match("^shelf_source/[a-z_]+$")
                    or "shelf_source/unavailable" }
            end, function(result)
                if self.shelf_refresh_context ~= context then return end
                complete(type(result) == "table" and result.ok == true, type(result) == "table" and (result.value or result.error)
                    or _("Bookshelf refresh was interrupted. Please try again."))
            end)
            if not ok then complete(false, "shelf_source/unavailable") end
            return ok
        end
        started = launch(self.native_renewal ~= nil, false)
    else
        started = self:runOnlineTask(_("Bookshelf"), function()
            if not still_current() then done() return end
            local ok, result = pcall(self.client.get_shelf, self.client)
            complete(ok, result)
        end)
    end
    if started == false and self.shelf_refresh_context == context then
        done()
        if self.client.shelf_authentication then self:showInfo(_("Could not start bookshelf refresh. Please try again.")) end
    end
end

local function shelf_page_items(items, page, page_size)
    items = type(items) == "table" and items or {}
    page_size = math.max(1, math.floor(tonumber(page_size) or 1))
    local page_count = math.max(1, math.ceil(#items / page_size))
    page = math.max(1, math.min(math.floor(tonumber(page) or 1), page_count))
    local first = (page - 1) * page_size + 1
    local last = math.min(#items, first + page_size - 1)
    local result = {}
    for index = first, last do result[#result + 1] = items[index] end
    return result, page
end

-- Regular books already provide HTTPS covers. Public-account avatars are
-- commonly returned as http://wx.qlogo.cn URLs; use the equivalent HTTPS URL
-- so cover mode never requests an avatar over plaintext transport.
local function shelf_cover_url(book)
    local cover = type(book) == "table" and book.cover or nil
    if type(cover) ~= "string" then return nil end
    if cover:match("^https://") then return cover end
    if cover:match("^http://wx%.qlogo%.cn/") then
        return "https://" .. cover:sub(#"http://" + 1)
    end
    return nil
end

function M:getShelfCoverCache()
    if not self.shelf_cover_cache then
        local CoverCache = require("weread.lib.cover_cache")
        self.shelf_cover_cache = CoverCache:new(self.settings)
    end
    return self.shelf_cover_cache
end

function M:cancelShelfCovers(keep_visible)
    local job = self.shelf_cover_job
    local request = self.shelf_cover_pending or self.shelf_cover_resume or (job and job.request)
    self.shelf_cover_resume = keep_visible and request
        and request.view == self.shelf_view and request or nil
    self.shelf_cover_generation = (self.shelf_cover_generation or 0) + 1
    self.shelf_cover_pending = nil
    if job then
        job.cancelled = true
        terminate_cover_job(job)
    end
    -- Keep the job and its pipe until the existing poll has reaped the child.
    -- Reopened pages may queue work but cannot overlap a retiring writer.
end

function M:resumeShelfCovers()
    if self._weread_suspended or self._book_detail_view then return end
    local request = self.shelf_cover_resume
    self.shelf_cover_resume = nil
    if request and request.view == self.shelf_view
        and (not request.view._finish_current or request.view._finish_current()) then
        self:fetchVisibleShelfCovers(request.view, request.items, request.options, nil, true)
    end
end

function M:onShelfCoversDisconnected()
    local job = self.shelf_cover_job
    if job and job.online and not job.cancelled then self:cancelShelfCovers(true) end
end

local function plan_visible_covers(host, cache, visible, paths)
    local missing, online = {}, nil
    for _, book in ipairs(visible) do
        if shelf_cover_url(book) then
            local path
            if paths then path = paths[book] else path = cache:pathFor(book) end
            if not path then
                if online == nil then online = not not NetworkLink.available(host) end
                -- A saved full-size cover can still be converted offline.
                if online or cache:sourcePathFor(book) then missing[#missing + 1] = book end
            end
        end
    end
    return { missing = missing, online = online }
end

local function redraw_shelf_covers(host, view, cache, options, generation)
    local popup = require('weread.ui.shelf_popup')
    if view.refreshVisibleCovers and popup.canRedrawNow(host,view) and view._finish_current and view._finish_current()
        and not view._finish_dirty and not view._shelf_progress_filter_dirty and view:refreshVisibleCovers(cache) then return end
    popup.redrawForMetadata(host,view,function()
        if generation~=host.shelf_cover_generation or host.shelf_view~=view then return end
        -- A detail view redraws its parent after it closes.
        if host._book_detail_view then return end
        if options.on_redraw then options.on_redraw(view.page);return end
        local next_options = {}
        for key, value in pairs(options) do next_options[key] = value end
        next_options.prepared_shelf = {
            books = options.prepared_books or host.shelf_regular or {},
            accounts = options.prepared_accounts or host.shelf_mp or {},
            filters = options.prepared_filters,
        }
        next_options.page = view.page
        next_options.skip_cover_fetch_once = true
        host:showShelfView(options.mode or "books", options.keyword, view, next_options)
    end)
end

function M:fetchVisibleShelfCovers(view, items, options, prepared, reconcile)
    if not view or self.shelf_view ~= view or view._shelf_closed or self._weread_suspended
        or not items or #items == 0 then return end
    options = options or {}
    local cache = self:getShelfCoverCache()
    if prepared and (prepared.page ~= view.page or prepared.page_size ~= view.page_size) then prepared = nil end
    local plan = prepared and prepared.plan
    if not plan then
        local visible = shelf_page_items(items, view.page, view.page_size or 6)
        plan = plan_visible_covers(self, cache, visible, prepared and prepared.paths)
    end
    local missing, online = plan.missing, plan.online
    local generation = self.shelf_cover_generation
    local request = { view = view, items = items, options = options, reconcile = reconcile }
    -- An offline page can have no runnable jobs while still needing covers.
    self.shelf_cover_resume = online == false and not NetworkLink.protected(self) and request or nil
    if #missing == 0 then
        -- The retiring child may have committed its file before cancellation.
        if reconcile then redraw_shelf_covers(self, view, cache, options, generation) end
        return
    end

    if self.shelf_cover_job then
        -- Keep only the newest visible page while the current child exits.
        self.shelf_cover_pending = request
        if self.shelf_cover_job.request.view ~= view then
            self.shelf_cover_job.cancelled = true
            terminate_cover_job(self.shelf_cover_job)
        end
        return
    end

    local runner = self.shelf_cover_subprocess
    if runner == nil then
        runner = cover_subprocess_runner() or false
        self.shelf_cover_subprocess = runner
    end
    if not runner then
        logger.warn("bookshelf cover background worker is unavailable")
        return
    end

    local index, changed, prune_attempted = 1, false, false
    local function prune_covers()
        local ok, _, reason = pcall(cache.prune, cache)
        if not ok or reason and reason ~= "busy" then logger.warn("bookshelf cover cache pruning failed") end
    end
    local function finish_batch()
        self.shelf_cover_job = nil
        if (changed or reconcile) and generation == self.shelf_cover_generation and self.shelf_view == view then
            if changed and not prune_attempted then prune_covers() end
            redraw_shelf_covers(self, view, cache, options, generation)
        end
        local pending = self.shelf_cover_pending
        self.shelf_cover_pending = nil
        if pending then
            self:fetchVisibleShelfCovers(pending.view, pending.items, pending.options, nil, pending.reconcile)
        end
    end

    local function fetch_next()
        if generation ~= self.shelf_cover_generation or self.shelf_view ~= view then
            finish_batch()
            return
        end
        local book = missing[index]
        if not book then
            finish_batch()
            return
        end

        local last = index == #missing
        local pid, read_fd = runner.run(function(_pid, child_write_fd)
            local ok, path, reason = pcall(cache.thumbnailFromCached, cache, book)
            if not (ok and path) and reason ~= "busy" and online then
                local downloaded, data = pcall(function()
                    return self.client:get_binary(shelf_cover_url(book), {
                        skip_cookie = true,
                        persist_response_cookies = false,
                        sensitive = true,
                        diagnostic_api = "shelf_cover",
                        max_bytes = cache.MAX_IMAGE_BYTES,
                        timeout = { 8, 12 },
                    })
                end)
                if downloaded then ok, path, reason = pcall(cache.store, cache, book, data) end
            end
            local available = ok and path
            if reason == "busy" or last and available then available = cache:pathFor(book) end
            local result = available and "ok" or reason == "busy" and "busy" or "error"
            -- Finish the disk scan in the last download child, before a
            -- later page can start another writer in this cache.
            if last and (changed or available) then
                prune_covers()
                result = result .. "-pruned"
            end
            runner.write_all(child_write_fd, result)
        end)
        if not pid then
            logger.warn("bookshelf cover background worker failed to start")
            index = index + 1
            UIManager:scheduleIn(0.1, fetch_next)
            return
        end

        local job = { pid = pid, read_fd = read_fd, started_at = os.time(), runner = runner, request = request, online = online }
        self.shelf_cover_job = job
        local poll
        poll = function()
            if self.shelf_cover_job ~= job then return end
            if not runner.is_done(job.pid) then
                if job.cancelled or os.time() - job.started_at > 30 then
                    -- A signal can race with the child's process-group setup.
                    -- Retry only while this exact child is still unreaped.
                    job.termination_requested = nil
                    terminate_cover_job(job)
                end
                UIManager:scheduleIn(0.15, poll)
                return
            end
            local result = job.read_fd and runner.read_all(job.read_fd) or nil
            job.read_fd = nil
            self.shelf_cover_job = nil
            -- Cancellation may race with a completed cache commit. Keep valid
            -- thumbnails, but never redraw or continue the cancelled page.
            if not job.cancelled then
                prune_attempted = result == "ok-pruned" or result == "error-pruned" or result == "busy-pruned"
                if result == "ok-pruned" or result == "ok" and cache:pathFor(book) then
                    changed = true
                elseif result ~= "busy" and result ~= "busy-pruned" then
                    logger.warn("bookshelf cover background task failed")
                end
            end
            index = index + 1
            fetch_next()
        end
        UIManager:scheduleIn(0.15, poll)
    end
    fetch_next()
end


function M:showShelfView(mode, keyword, old_view, options)
    if self.stopHomeStatusTimer then self:stopHomeStatusTimer() end
    local LibraryView = require("weread.ui.library_view")
    old_view = old_view or self.shelf_view
    local carry_dirty
    if old_view and old_view._finish_dirty and old_view._finish_current and old_view._finish_current()
        and not require('weread.ui.finish_offline').reconcile_view(self,old_view) then carry_dirty=old_view._finish_dirty end
    options = options or {}
    local filters = ShelfFilters.normalize(self.shelf_filters)
    if options.prepared_shelf and not ShelfFilters.same(options.prepared_shelf.filters or {},filters) then
        options.prepared_shelf=nil
    end
    if self.shelf_local_owner~=group_owner(self) then
        load_local_groups(self);project_local_groups(self)
    end
    -- The opening snapshot already contains the pins. Later redraws re-read
    -- them so a concurrent writer's newer state is visible.
    local prior_pins,prior_owner=self.shelf_pins_state,self.shelf_pins_owner
    local shelf_preferences=options.shelf_preferences
    load_local_pins(self, shelf_preferences)
    options.shelf_preferences = nil
    local pin_model=require('weread.lib.local_shelf_pins')
    if options.prepared_shelf and (prior_owner~=self.shelf_pins_owner or not pin_model.same(prior_pins,self.shelf_pins_state)) then
        options.prepared_shelf,options.scroll_offset,options.rotation_anchor=nil,nil,nil;options.page=1
    end
    local local_pins=self.shelf_pins_owner==group_owner(self)
        and pin_model.index(self.shelf_pins_state) or nil
    mode = mode or "books"
    options.mode = mode
    options.keyword = keyword
    local skip_cover_fetch_once = options.skip_cover_fetch_once == true
    options.skip_cover_fetch_once = nil
    local skip_progress_fetch_once = options.skip_progress_fetch_once == true
    options.skip_progress_fetch_once = nil
    local local_refresh = options.local_refresh == true
    self:cancelShelfCovers()
    self.shelf_view_mode = mode
    self.shelf_search_keyword = keyword
    self.shelf_view_pages = self.shelf_view_pages or { books = 1, public_account = 1 }
    local saved_books = ReadAccess.book_lookup(self.settings)
    local recent_account = group_owner(self)
    local checked_downloads = options.checked_downloads
    options.checked_downloads = nil
    local downloaded_cache = checked_downloads or {}
    local pending_downloads = filters.download and recent_account and self.client and {}
    local shelf_settings = self.settings:get("shelf")
    local browse_filters = mode == 'books' and filters or nil
    local order = shelf_settings.sort_order
    local reading_filter = filters.reading
    local progress_filtered = reading_filter == 'progress_zero' or reading_filter == 'progress_active'
    local finished_filtered = progress_filtered or reading_filter == 'finished' or reading_filter == 'unfinished'
    if old_view and (old_view._shelf_progress_filter_dirty or old_view._finish_status_changed and finished_filtered) then
        options.prepared_shelf, skip_cover_fetch_once = nil, false
    end
    local needs_progress = order == 'progress_asc' or order == 'progress_desc' or progress_filtered
    local needle = ShelfSearch.prepare(keyword)
    local terms = ShelfSearch.terms(needle)
    if needle and not self._shelf_search_fold then self._shelf_search_fold = ShelfSearch.cached_fold() end
    local normalize = self._shelf_search_fold
    local progress_by_id
    local function filtered(source, with_download_state)
        source = source or {}
        local query = needle
        if with_download_state and needs_progress and self.prepareShelfProgress then
            if query then
                local matches = {}
                for _, book in ipairs(source) do
                    if ShelfSearch.matches(book, query, terms, normalize) then matches[#matches + 1] = book end
                end
                source, query = matches, nil
            end
            -- Reuse full records when another filter or sort already needs
            -- them. Otherwise only visible rows will need full book metadata.
            local needs_records = filters.download and not checked_downloads or order == 'time_asc' or order == 'time_desc'
            progress_by_id = self:prepareShelfProgress(source, needs_records and saved_books or nil)
        end
        local result = {}
        for _, book in ipairs(source) do
            if (not query or ShelfSearch.matches(book, query, terms, normalize))
                and (not with_download_state or self:bookMatchesFilters(book, saved_books, downloaded_cache, pending_downloads, local_pins)) then
                result[#result + 1] = book
            end
        end
        return result
    end
    local group = ShelfGroups.unique(self.shelf_groups, self.shelf_group_key)
    if self.shelf_group_key and not group then
        self.shelf_group_key = nil
        self.shelf_view_pages.books = 1
        options.prepared_shelf, options.page, options.rotation_anchor, options.browse_position = nil, nil, nil, nil
    end
    local multi=self.shelf_multi_groups or {}
    local prepared = options.prepared_shelf
    local grouped, multi_label
    if #multi > 0 then
        local multi_state, incomplete
        grouped, multi_state, incomplete = ShelfGroups.selected(self.shelf_groups, multi, self.shelf_regular, not prepared)
        if multi_state == 'selected' then
            multi_label = T(_('%1 groups'), tostring(#multi))
            if incomplete then multi_label = T(_('%1 (incomplete)'), multi_label) end
        else
            multi_label = _('Selected groups unavailable; showing all books')
            if options.browse_position then options.browse_position,options.page,options.scroll_offset=nil,1,nil end
        end
    end
    local group_source=#multi>0 and (grouped or self.shelf_regular) or (group and group.books or self.shelf_regular)
    local books = prepared and prepared.books or filtered(group_source, true)
    if pending_downloads and next(pending_downloads) then
        local owner=self.shelf_view
        local scope=require('weread.ui.page_scope').capture(self,owner)
        local popup=owner and owner._shelf_popup
        local group_key=self.shelf_group_key
        local function current()
            return not self._weread_suspended and scope() and self.shelf_view_mode==mode
                and self.shelf_search_keyword==keyword and self.shelf_group_key==group_key
                and ShelfBrowse.same_groups(multi,self.shelf_multi_groups or {})
                and ShelfFilters.same(filters,ShelfFilters.normalize(self.shelf_filters))
                and (not owner or owner._shelf_popup==popup)
        end
        return require('weread.ui.cached_chapter_open').start(self,owner,current,function()
            local Retained=require('weread.ui.retained_chapters')
            local recover_native=self:nativeChapterPresenceRecovery(current)
            local verified={}
            for id,copy in pairs(pending_downloads) do
                if not current() then return end
                if copy.retained and Retained.present(copy.retained,id,recent_account,current) then
                    verified[id]='standard'
                elseif copy.native and recover_native then
                    verified[id]=recover_native(id)
                end
            end
            return verified
        end,function(result)
            if type(result)~='table' then
                self:showInfo(_('Could not check downloaded books. Try again.'))
                return false
            end
            for id,verification in pairs(result) do
                local copy=pending_downloads[id]
                if copy and (verification=='standard' and copy.retained
                    or copy.native and self:nativeChapterPresenceMatches(id,verification)) then downloaded_cache[id]=true end
            end
            options.checked_downloads=downloaded_cache
            options.shelf_preferences=shelf_preferences
            options.skip_cover_fetch_once=skip_cover_fetch_once
            options.skip_progress_fetch_once=skip_progress_fetch_once
            return self:showShelfView(mode,keyword,old_view,options)
        end,{shelf_owner=owner,message=_('Checking downloaded books…\nTap or press a key to cancel.')})
    end
    options.local_refresh = nil
    if not prepared then
        if filters.download then
            for _,book in ipairs(books) do book._cached=self:isBookDownloaded(book,saved_books,downloaded_cache) end
        end
        books=sortBooks(books,order,saved_books,recent_account,local_pins)
    end
    local accounts = prepared and prepared.accounts or sortBooks(filtered(self.shelf_mp,false),order,nil,recent_account)
    local page_data = { books = books, accounts = accounts, filters = filters }
    local cover_mode = shelf_settings.view_mode == "cover"
    local paged = cover_mode or shelf_settings.paginated ~= false
    local position = options.browse_position
    options.browse_position = nil
    local page = paged and (position and position.page or options.page or self.shelf_view_pages[mode] or 1) or 1
    local source = mode == "public_account" and accounts or books
    local navigation = self.discoveryNavigation and not options.on_select
        and self:discoveryNavigation("shelf") or nil
    local layout = LibraryView.getLayout(cover_mode, #source, mode, navigation and 54 or 0)
    local cover_layout = cover_mode and layout or nil
    local page_size = layout.page_size
    local focus_id = position and position.focus_book_id or options.focus_book_id
    local focus_book_index = (paged or position) and focus_id and LibraryView.bookIndex(source, focus_id)
    local first_index = position and position.book_id and LibraryView.bookIndex(source, position.book_id)
    local anchor = focus_book_index or options.rotation_anchor or first_index
    if paged and anchor then
        page=math.max(1,math.min(math.floor((anchor-1)/page_size)+1,
            math.max(1,math.ceil(#source/page_size))))
        options.page=page
    end
    options.rotation_anchor,options.focus_book_id=nil,nil
    local visible = source
    if paged then visible, page = shelf_page_items(source, page, page_size) end
    local lazy_status = mode == "books" and not paged
    local function book_status(visible_books, lookup, downloads)
        local times = {}
        for _, book in ipairs(visible_books) do
            -- Filtered results already carry the download state used for membership.
            if not filters.download then book._cached = self:isBookDownloaded(book, lookup, downloads) end
            if not cover_mode then times[book] = DiscoveryData.recent_time(book, lookup, recent_account) end
        end
        return times
    end
    local function visible_progress(visible_books, lookup, prepared_progress)
        if prepared_progress then
            -- Retain only the visible snapshots for the background refresh.
            local snapshots = {}
            for _, book in ipairs(visible_books) do
                local id = ShelfSnapshot.persisted_id(book)
                if id then snapshots[id] = prepared_progress[id] end
            end
            return snapshots
        elseif self.prepareShelfProgress then
            return self:prepareShelfProgress(visible_books, lookup)
        end
        return {}
    end
    local last_read_times, progress_snapshots
    if mode == "books" and not lazy_status then
        last_read_times = book_status(visible, saved_books, downloaded_cache)
        progress_snapshots = visible_progress(visible, saved_books, progress_by_id)
    end
    local cover_paths, cover_loading, cover_plan
    if cover_mode then
        cover_paths = {}
        cover_loading = {}
        local cache = self:getShelfCoverCache()
        for _, book in ipairs(visible) do
            cover_paths[book] = cache:pathFor(book)
        end
        if not local_refresh then
            cover_plan = plan_visible_covers(self, cache, visible, cover_paths)
            for _, book in ipairs(cover_plan.missing) do cover_loading[book] = true end
        end
    end
    if old_view then UIManager:close(old_view) end
    local view, update_progress
    local owner={account=group_owner(self),
        epoch=self.discovery_epoch or 0,session=self._reader_session_gen or false,
        document=self.ui and self.ui.document or false,books=self.shelf_regular,groups=self.shelf_groups,
        source=shelf_settings.source or 'auto',auth=self.settings.get_auth_scope and self.settings:get_auth_scope()}
    local function current()
        if self.shelf_view~=view or not view or view._shelf_closed
            or owner.account~=group_owner(self)
            or owner.epoch~=(self.discovery_epoch or 0) or owner.session~=(self._reader_session_gen or false)
            or owner.document~=(self.ui and self.ui.document or false)
            or owner.books~=self.shelf_regular or owner.groups~=self.shelf_groups
            or owner.source~=(self.settings:get('shelf').source or 'auto') then return false end
        if self.settings.get_auth_scope then
            local auth=self.settings:get_auth_scope()
            if not owner.auth then return auth==nil end
            return auth and auth.vid==owner.auth.vid and auth.epoch==owner.auth.epoch
                and self.settings:auth_scope_matches(owner.auth)
        end
        return true
    end
    local function refresh_local_groups()
        if not current() then return end
        project_local_groups(self)
        if self.shelf_group_key and not ShelfGroups.unique(self.shelf_groups,self.shelf_group_key) then self.shelf_group_key=nil end
        local selected={}
        for _,key in ipairs(self.shelf_multi_groups or {}) do
            if key:sub(1,6)~='local:' or ShelfGroups.unique(self.shelf_groups,key) then selected[#selected+1]=key end
        end
        if #selected~=#(self.shelf_multi_groups or {}) then save_group_selection(self,selected) end
        local next_options={};for name,value in pairs(options) do next_options[name]=value end
        next_options.prepared_shelf,next_options.scroll_offset=nil,nil;next_options.page=1
        self:showShelfView('books',keyword,view,next_options)
    end
    local function refresh_local_pins()
        if not current() then return end
        local next_options={};for name,value in pairs(options) do next_options[name]=value end
        next_options.prepared_shelf,next_options.scroll_offset=nil,nil;next_options.page=1
        self:showShelfView('books',keyword,view,next_options)
    end
    local prepare_visible_status
    if lazy_status then
        local initial_lookup, initial_progress = saved_books, progress_by_id
        prepare_visible_status = function(visible_books)
            if not current() then return end
            local lookup = initial_lookup or ReadAccess.book_lookup(self.settings)
            local times = book_status(visible_books, lookup, {})
            local snapshots = visible_progress(visible_books, lookup, initial_progress)
            initial_lookup, initial_progress = nil, nil
            return snapshots, times
        end
    end
    local function browse_position()
        if not recent_account then return end
        local browse = view:getBrowsePosition()
        browse.version, browse.account, browse.mode, browse.keyword = 1, recent_account, mode, keyword
        browse.group_key = view.group_key
        browse.group_keys = ShelfGroups.normalize(view.group_keys) or {}
        browse.filters = browse_filters
        return browse
    end
    if navigation then
        navigation = self:discoveryNavigation("shelf", current)
    end
    view = LibraryView.show({
        mode = mode,
        navigation = navigation,
        title = options.title,
        wp_enable = options.wp_enable,
        books = books,
        local_pins = local_pins,
        last_read_times = last_read_times,
        finish_pending = require('weread.ui.finish_offline').snapshot(self),
        accounts = accounts,
        groups = self.shelf_groups,
        group_membership_incomplete = self.shelf_ungrouped_known == false,
        group_key = self.shelf_group_key,
        group_keys = multi,
        group_label = multi_label or group and (group.incomplete and T(_('%1 (incomplete)'),group.label) or group.label),
        total_books = #(self.shelf_regular or {}),
        scroll_offset = position and position.scroll_offset or options.scroll_offset,
        browse_scroll = not paged and first_index and { index = first_index, inset = position.inset } or nil,
        focus_book_index = focus_book_index,
        keyword = keyword,
        empty_text = mode=='books' and #books==0 and progress_filtered
            and _('No known progress matches. Update all bookshelf progress from the filter menu.') or nil,
        sort_label = self:shelfSortSummary(),
        filter_label = self:shelfFilterSummary(),
        paged = paged,
        page = page,
        page_size = page_size,
        cover_mode = cover_mode,
        cover_columns = cover_layout and cover_layout.columns,
        cover_rows = cover_layout and cover_layout.rows,
        cover_cell_height = cover_layout and cover_layout.cell_height,
        cover_paths = cover_paths,
        cover_loading = cover_loading,
    }, {
        on_open_device_library = function() if current() then self:onShowWeReadDeviceLibrary() end end,
        on_open_device_epub = mode == "books" and not options.on_select and #(self.shelf_regular or {}) == 0
            and not needle and not group and #multi == 0 and not next(filters) and function()
                if current() then require('weread.ui.device_epub').open(self) end
            end or nil,
        on_prepare_visible_status = prepare_visible_status,
        on_visible_changed = function()
            if current() and update_progress then update_progress() end
        end,
        on_close = function()
            if self.shelf_view == view then
                self:checkpointShelfBrowse()
                self.shelf_view = nil
                self:closeWeReadUI()
            end
        end,
        on_switch = function(new_mode)
            if not current() then return end
            local next_options = {}
            for key, value in pairs(options) do next_options[key] = value end
            next_options.prepared_shelf = page_data
            next_options.page = self.shelf_view_pages[new_mode] or 1
            next_options.scroll_offset = nil
            self:showShelfView(new_mode, keyword, view, next_options)
        end,
        on_select_group = function(key)
            if not current() then return end
            if key and not ShelfGroups.unique(self.shelf_groups, key) then
                self:showInfo(_('This group is unavailable. Refresh the bookshelf and try again.'))
                return
            end
            if #multi>0 and not save_group_selection(self,{}) then
                self:showInfo(_('Could not save the selected groups.'));return
            end
            self.shelf_group_key = key
            local next_options = {}
            for name, value in pairs(options) do next_options[name] = value end
            next_options.prepared_shelf, next_options.scroll_offset = nil, nil
            next_options.page = 1
            self:showShelfView("books", keyword, view, next_options)
        end,
        on_select_groups = function(keys)
            if not current() then return end
            local selected=ShelfGroups.normalize(keys)
            if not selected then self:showInfo(_('Could not save the selected groups.'));return end
            for _i,key in ipairs(selected) do
                if not ShelfGroups.unique(self.shelf_groups,key) then
                    self:showInfo(_('Remove unavailable groups before applying.'));return
                end
            end
            if not save_group_selection(self,selected) then self:showInfo(_('Could not save the selected groups.'));return end
            self.shelf_group_key=nil
            local next_options={};for name,value in pairs(options) do next_options[name]=value end
            next_options.prepared_shelf,next_options.scroll_offset=nil,nil;next_options.page=1
            self:showShelfView('books',keyword,view,next_options)
        end,
        on_manage_local_groups = self.shelf_local_state and OfficialProfile.library(self).compareProfileState and function()
            if not current() then return end
            require('weread.ui.local_shelf_groups').open(self,view,current,refresh_local_groups)
        end or nil,
        on_display_change = function(key, value)
            if not current() then return end
            local shelf = self.settings:get("shelf")
            shelf[key] = value
            self.settings:set("shelf", shelf)
            self.settings:flush()
            options.page, options.scroll_offset = 1, nil
            self:showShelfView(mode, keyword, view, options)
        end,
        on_search = function()
            if not current() then return end
            self:showShelfSearchDialog(view, mode, keyword, options, current)
        end,
        on_refresh = function()
            if not current() or self._weread_suspended then return end
            local refresh_options = {}
            for key, value in pairs(options) do refresh_options[key] = value end
            refresh_options.prepared_shelf = nil
            refresh_options.browse_position = view:getBrowsePosition()
            if self.client and self.client.shelf_authentication and not require('weread.lib.network_link').available(self) then
                if self.shelf_refreshing or not require('weread.ui.shelf_popup').canRedrawNow(self,view) then return end
                cancel_shelf_open(self)
                refresh_options.local_refresh = true
                return self:showShelfView(mode,keyword,view,refresh_options)
            end
            self:refreshBookshelf(view, refresh_options)
        end,
        on_sort = function()
            if not current() then return end
            self:showShelfSortOptions(function(result)
                if not current() then return end
                self.shelf_view_pages = { books = 1, public_account = 1 }
                options.prepared_shelf = nil
                options.page, options.scroll_offset = 1, nil
                options.skip_progress_fetch_once=type(result)=='table' and result.skip_progress_fetch_once==true
                self:showShelfView(mode, keyword, view, options)
            end,{owner=view,is_current=current})
        end,
        on_filter = function()
            if not current() then return end
            self:showShelfFilterOptions(function(result)
                if not current() then return end
                self.shelf_view_pages = { books = 1, public_account = 1 }
                options.prepared_shelf = nil
                options.page, options.scroll_offset = 1, nil
                options.skip_progress_fetch_once=type(result)=='table' and result.skip_progress_fetch_once==true
                self:showShelfView(mode, keyword, view, options)
            end,{owner=view,is_current=current})
        end,
        on_offline_changes = not options.on_select and function()
            if current() then require('weread.ui.offline_changes').show(self) end
        end or nil,
        on_downloads = not options.on_select and function()
            if current() then require('weread.ui.download_library').show(self) end
        end or nil,
        on_import_mp_link = not options.on_select and not NetworkLink.protected(self) and function()
            if current() then require('weread.ui.mp_link').dialog(self,view,current) end
        end or nil,
        on_imported_mp_links = not options.on_select and function()
            if current() then require('weread.ui.mp_link').list(self,view,current) end
        end or nil,
        on_manage_mp_accounts = not options.on_select and function()
            if current() then require('weread.ui.mp_link').accounts(self,view,current) end
        end or nil,
        on_select = function(book, selected_mode)
            if not current() then return end
            if options.on_select then
                options.on_select(book, selected_mode, view)
            elseif book._official_profile then
                self:showOfficialBookRecord(book,book._official_profile)
            elseif selected_mode == "public_account" then
                self:showMPAccount(book)
            elseif selected_mode == "books" and self.settings:get("shelf").tap_to_read == true
                and not WeRead.is_mp_book(book.book_id or book.bookId) then
                self:readFromBookList(book, view, current)
            else
                self:showBookRecord(book)
            end
        end,
        on_hold = not options.on_select and function(book)
            if current() then
                if book._official_profile then return self:showOfficialBookRecord(book,book._official_profile) end
                local local_groups=require('weread.ui.local_shelf_groups')
                local action=local_groups.available(self,book) and function()
                    local_groups.book(self,view,book,current,refresh_local_groups)
                end or nil
                local pins=require('weread.ui.local_shelf_pins')
                local local_pin=pins.available(self,book) and {
                    pinned=require('weread.lib.local_shelf_pins').contains(self.shelf_pins_state,book),
                    callback=function() pins.toggle(self,book,current,refresh_local_pins) end,
                } or nil
                require('weread.ui.book_quick_actions').open(self, view, book, current,action,local_pin)
            end
        end or nil,
        on_page_changed = function(new_page)
            if not current() then return end
            self.shelf_view_pages[mode] = new_page
            local next_options = {}
            for key, value in pairs(options) do next_options[key] = value end
            next_options.prepared_shelf = page_data
            next_options.page = new_page
            self:showShelfView(mode, keyword, view, next_options)
        end,
    })
    if paged then self.shelf_view_pages[mode] = view.page end
    self.shelf_view = view
    if navigation then
        view._shelf_return_position = browse_position
        view._shelf_checkpoint = function()
            if not current() then return end
            local browse=browse_position()
            self._shelf_browse_position=browse
            local db=OfficialProfile.library(self)
            if not browse or not db or type(db.putProfileState)~='function' or VolatileShelf.get(self) then return end
            local position_to_save=ShelfBrowse.normalize(browse)
            local saved=self._shelf_saved_browse
            if not position_to_save or saved and saved.account==recent_account
                and ShelfBrowse.same(saved.position,position_to_save) then return end
            local ok,written=pcall(db.putProfileState,db,ShelfBrowse.KEY,position_to_save)
            if ok and written==true and current() then
                self._shelf_saved_browse={account=recent_account,position=position_to_save}
            end
        end
    end
    view._rotation_redraw=function()
        if not current() or self._book_detail_view then return end
        local next_options={};for key,value in pairs(options) do next_options[key]=value end
        next_options.prepared_shelf=page_data
        next_options.browse_position=view:getBrowsePosition()
        if paged then
            next_options.rotation_anchor=(view.page-1)*view.page_size+1
        end
        self:showShelfView(mode,keyword,view,next_options)
    end
    view._finish_dirty=carry_dirty
    view._finish_shelf_source=owner.books
    view._finish_current=current
    view._shelf_snapshot_redraw=function()
        local next_options={};for key,value in pairs(options) do next_options[key]=value end
        next_options.prepared_shelf=nil
        next_options.browse_position=view:getBrowsePosition()
        if view:getFocusedBookId() then self:showShelfView(mode,keyword,view,next_options)
        else
            require('weread.ui.finish_offline').redraw_preserving_focus(self,view,function()
                self:showShelfView(mode,keyword,view,next_options)
            end)
        end
    end
    view._finish_redraw = function()
        if not current() then return end
        local next_options={};for key,value in pairs(options) do next_options[key]=value end
        next_options.prepared_shelf=page_data;next_options.page=view.page
        next_options.scroll_offset=view:getScrollOffset()
        require('weread.ui.finish_offline').redraw_preserving_focus(self,view,function()
            self:showShelfView(mode,keyword,view,next_options)
        end)
    end
    view._prepare_detail_return = function(snapshot_current)
        local owned=current()
        if not owned and not snapshot_current then return end
        if owned then require('weread.ui.finish_offline').reconcile_view(self,view) end
        return function()
            if self.shelf_view==view and not view._shelf_closed then view._shelf_snapshot_redraw() end
        end
    end
    if mode == "books" and self.prepareShelfProgress then
        local force = options.refresh_progress
        options.refresh_progress = nil
        update_progress = function(refresh)
            local progress_books = paged and visible or view:getVisibleBooks()
            local snapshots = lazy_status and view:prepareVisibleStatus(progress_books) or progress_snapshots
            self:refreshVisibleShelfProgress(view, progress_books, snapshots, {
                force = refresh,
                on_redraw = function()
                    if not current() then return end
                    if not progress_filtered and self.repaintShelfProgress then
                        local updated = self:repaintShelfProgress(view, function(current_books)
                            if cover_mode then return self:prepareShelfProgress(current_books) end
                            local lookup = ReadAccess.book_lookup(self.settings)
                            local dates = book_status(current_books, lookup, {})
                            return self:prepareShelfProgress(current_books, lookup), dates
                        end)
                        if updated then progress_snapshots = updated;return end
                    end
                    -- A later cover redraw or page change can replace this deferred redraw.
                    view._shelf_progress_filter_dirty = progress_filtered or nil
                    require('weread.ui.shelf_popup').redrawForMetadata(self,view,function()
                        if not current() or self._book_detail_view then return end
                        local next_options = {}
                        for key, value in pairs(options) do next_options[key] = value end
                        next_options.prepared_shelf = page_data
                        next_options.page = view.page
                        next_options.scroll_offset = view:getScrollOffset()
                        self:showShelfView(mode, keyword, view, next_options)
                    end)
                end,
            })
        end
        if local_refresh or skip_progress_fetch_once then
            if self.cancelShelfProgress then self:cancelShelfProgress() end
        else update_progress(force) end
    elseif self.cancelShelfProgress then self:cancelShelfProgress() end
    local on_shown=options.on_shown
    options.on_shown=nil
    if cover_mode and not local_refresh and (not skip_cover_fetch_once or cover_plan.online == false) then
        local fetch_options = {}
        for key, value in pairs(options) do fetch_options[key] = value end
        fetch_options.prepared_books = books
        fetch_options.prepared_accounts = accounts
        fetch_options.prepared_filters = filters
        if skip_cover_fetch_once then
            self.shelf_cover_resume = { view = view, items = source, options = fetch_options }
        else
            self:fetchVisibleShelfCovers(view, source, fetch_options, { page = page, page_size = page_size, plan = cover_plan })
        end
    end
    if on_shown then on_shown(view) end
end

function M:showShelfSearchDialog(view, mode, keyword, options, is_current)
    local Popup=require('weread.ui.shelf_popup')
    local dialog
    local function current()
        return self.shelf_view==view and Popup.current(view,dialog) and (not is_current or is_current())
    end
    dialog = InputDialog:new{
        title = _("Search shelf"),
        input = keyword or "",
        input_type = "text",
        buttons = {{
            {
                text = _("Clear"),
                callback = self:safeCallback(_("Clear"), function()
                    if not current() then return end
                    Popup.close(view)
                    self.shelf_view_pages = { books = 1, public_account = 1 }
                    options.prepared_shelf = nil
                    options.page, options.scroll_offset = 1, nil
                    self:showShelfView(mode, nil, view, options)
                end),
            },
            {
                text = _("Search"),
                is_enter_default = true,
                callback = self:safeCallback(_("Search"), function()
                    if not current() then return end
                    local value = require("weread.lib.search_query").trim(dialog:getInputText())
                    Popup.close(view)
                    self.shelf_view_pages = { books = 1, public_account = 1 }
                    options.prepared_shelf = nil
                    options.page, options.scroll_offset = 1, nil
                    self:showShelfView(
                        mode, value ~= "" and value or nil, view, options
                    )
                end),
            },
        }},
    }
    Popup.show(view,dialog,function(widget) self:showInputDialog(widget) end)
end

sortBooks = function(books, sort_order, saved_books, account, local_pins)
    if sort_order == "default" or not sort_order then
        return ShelfFlags.pinned_first(books,local_pins)
    end
    local by_time = sort_order == "time_desc" or sort_order == "time_asc"
    local by_name = sort_order == "name_asc" or sort_order == "name_desc"
    local by_author = sort_order == "author_asc" or sort_order == "author_desc"
    local by_progress = sort_order == "progress_asc" or sort_order == "progress_desc"
    if not by_time and not by_name and not by_author and not by_progress then return ShelfFlags.pinned_first(books,local_pins) end
    local descending = sort_order == "time_desc" or sort_order == "name_desc" or sort_order == "author_desc" or sort_order == "progress_desc"
    local entries, sorted = {}, {}
    local trim = (by_author or by_name) and require("weread.lib.search_query").trim
    for i, book in ipairs(books) do
        local value
        if by_time then
            value = DiscoveryData.recent_time(book,saved_books,account) or 0
        elseif by_progress then
            local progress=book._shelf_progress_exact
            if type(progress)=='number' and progress==progress and progress>=0 and progress<=100 then value=progress end
        elseif by_author then
            local author = trim(book.author)
            if author == "" then author = trim(book.authors) end
            if author ~= "" then value = ShelfSearch.prepare(author) end
        else
            local title = trim(book.title)
            if title ~= "" then value = ShelfSearch.prepare(title) end
        end
        entries[i] = { book = book, value = value, index = i }
    end
    -- Lua's table.sort is not stable. Preserve the shelf order for equal
    -- values, including the many books with no recent-reading timestamp.
    table.sort(entries, function(a, b)
        if a.value == b.value then return a.index < b.index end
        if by_author or by_name or by_progress then
            if a.value == nil then return false end
            if b.value == nil then return true end
        end
        if descending then return a.value > b.value end
        return a.value < b.value
    end)
    for i, entry in ipairs(entries) do sorted[i] = entry.book end
    return ShelfFlags.pinned_first(sorted,local_pins)
end

function M:showShelfPage()
    local books = self.shelf_books or {}
    if #books == 0 then
        self:showInfo(_("Your WeRead shelf is empty."))
        return
    end
    local menu, buildItems
    load_local_pins(self)
    local function refresh()
        menu:switchItemTable(nil, buildItems())
    end
    buildItems = function()
        local items = self:shelfToolbarItems(true, refresh)
        local saved_books = self.settings:get("books", {})
        local account = group_owner(self)
        local order=self.settings:get("shelf").sort_order
        local reading_filter=self.shelf_filters and self.shelf_filters.reading
        if (order=='progress_asc' or order=='progress_desc' or reading_filter=='progress_zero' or reading_filter=='progress_active')
            and self.prepareShelfProgress then self:prepareShelfProgress(books,saved_books) end
        local local_pins=self.shelf_pins_owner==account and require('weread.lib.local_shelf_pins').index(self.shelf_pins_state) or nil
        local sorted = sortBooks(books,order,saved_books,account,local_pins)
        local downloaded_cache = {}
        self._shelf_saved_books = saved_books
        for _i, book in ipairs(sorted) do
            if self:bookMatchesFilters(book, saved_books, downloaded_cache, nil, local_pins) then
                local is_cached = self:isBookDownloaded(book, saved_books, downloaded_cache)
                local right_text
                if ShelfFlags.display(book,'finished')==true then
                    right_text = _("Done")
                elseif (order=='progress_asc' or order=='progress_desc') and type(book._shelf_progress)=='number' then
                    right_text = ShelfProgress.label(book._shelf_progress,book._shelf_progress_local,book._shelf_progress_exact) or ''
                else
                    right_text = ShelfTime.date(DiscoveryData.recent_time(book,saved_books,account)) or ""
                end
                local labels={}
                local id=local_pins and require('weread.lib.shelf_snapshot').persisted_id(book)
                if id and local_pins[id] then labels[#labels+1]=_('Local pin') end
                if ShelfFlags.display(book,'pinned')==true then labels[#labels+1]=_('Pinned') end
                if ShelfFlags.display(book,'private')==true then labels[#labels+1]=_('Private') end
                if right_text~='' then labels[#labels+1]=right_text end
                right_text=table.concat(labels,' · ')
                local function rightStatus(cached)
                    if cached then
                        return right_text ~= "" and "✓  " .. right_text or "✓"
                    end
                    return right_text
                end
                table.insert(items, {
                    text = book.title or book.bookId or _("Untitled"),
                    mandatory = rightStatus(is_cached),
                    mandatory_func = function()
                        return rightStatus(self:isBookDownloaded(book,self._shelf_saved_books or {}))
                    end,
                    callback = self:safeCallback(book.title or book.bookId or _("Untitled"), function()
                        self:showBookRecord(book)
                    end),
                })
            end
        end
        return items
    end
    menu = self:showList(_("WeRead Bookshelf"), buildItems(), _("Your WeRead shelf is empty."))
    self.shelf_menu = menu
    self._shelf_refresh = refresh
end

function M:refreshShelfCacheIndicators()
    if self.shelf_menu and self._shelf_refresh then
        local ok, err = pcall(self._shelf_refresh)
        if not ok then
            logger.warn("refresh shelf cache indicators failed:", log_error(err))
        end
    end
end

local function has_native_read_access(settings)
    local native=require('weread.lib.native_read_access').capture(settings)
    return native~=nil and not native.renewal_pending
end

local function book_link_connected(host)
    if host.isNetworkConnected then return host:isNetworkConnected() end
    return host.isNetworkOnline and host:isNetworkOnline() or false
end

local function prefer_eink_chapters(host,book,reason)
    if reason or book.unindexed_resume or ReadAccess.book_id(book.chapter_uid) or book.chapter_idx~=nil
        or host.settings:get('prefer_eink_chapters')~=true then return false end
    local account=host.library_db and host.library_db:accountKey()
    local positions=require('weread.ui.book_reading').local_positions(book,account)
    return next(positions[1])==nil and next(positions[2])==nil
end

local function store_book_record(self, book, book_id)
    local books = self.settings:get("books", {})
    local account_key = self.library_db and self.library_db:accountKey() or nil
    local saved,conflict,legacy_key=ReadAccess.cached_book_for_update(books,book_id)
    if conflict then
        self:showInfo(_("Saved book information does not match. Check the local cache before opening."));return
    end
    -- Safely migrate a legacy numeric index to its exact string key, avoiding
    -- duplicate entries that could overwrite the same stored book on flush.
    if legacy_key then books[legacy_key]=nil end
    saved=saved or {}
    if account_key and saved._library_account_key
        and saved._library_account_key ~= account_key then
        local previous=saved
        saved = keep_local_cache(previous)
        -- Account-scoped settings already project only this account's reading
        -- state; changing metadata ownership must not erase that checkpoint.
        if self.settings.account_state_scope then
            for key,value in pairs(previous) do
                if BookStore.is_reading_field(key) then saved[key]=value end
            end
        end
    end
    local source=saved.detail_source
    local saved_details = saved._library_account_key == account_key and (tonumber(saved.detail_updated_at) or 0) > 0
        and (account_key and (source == 'native' or source == 'web' or source == 'gateway')
            or source == 'public' and ReadAccess.book_id(book_id) ~= nil)
    local cached = self.library_db and self.library_db:getBook(book_id) or nil
    for key, value in pairs(cached or {}) do
        if saved[key] == nil and not BookStore.is_reading_field(key) then saved[key] = value end
    end
    local version=require('weread.lib.book_file_identity').version
    for key, value in pairs(book) do
        if value ~= nil and key ~= "_cached" and key ~= "_public_info"
            and not BookStore.is_reading_field(key)
            and (key~='bookVersion' or version(value)>version(saved.bookVersion)) then saved[key] = value end
    end
    saved.book_id = book_id
    saved._library_account_key = account_key
    saved.updated_at = saved.updated_at or os.time()
    books[book_id] = saved
    self.settings:set("books", books)
    self.settings:flush()
    if self.library_db then self.library_db:putBook(saved) end
    if type(saved.chapters) ~= "table" and self.library_db then
        saved.chapters = self.library_db:getChapters(book_id)
    end
    return saved, saved_details or has_book_details(cached)
end

function M:showOfficialBookRecord(book,account)
    if not OfficialProfile.owns_cache(self,account) then return end
    local title=type(book.title)=='string' and book.title~='' and book.title or ShelfSnapshot.persisted_id(book)
    local fields={title}
    if book.author and book.author~='' then fields[#fields+1]=book.author end
    if book.category and book.category~='' then fields[#fields+1]=book.category end
    local link=OfficialProfile.book_link(book)
    if link then fields[#fields+1]=link end
    fields[#fields+1]=_('Open cloud books in WeRead. Saved copies are available in Downloads.')
    local text=table.concat(fields,'\n\n')
    local owner=self.shelf_view
    if not owner then return self:showInfo(text) end
    local Popup=require('weread.ui.shelf_popup')
    local scope=require('weread.ui.page_scope').capture(self,owner)
    local function current() return scope() and OfficialProfile.owns_cache(self,account) end
    local later=require('weread.ui.book_quick_actions').read_later_action(self,book,current,nil,account)
    if not later then return self:showInfo(text) end
    local dialog
    dialog=ConfirmBox:new{text=text,ok_text=later.text,cancel_text=_('Close'),keep_dialog_open=true,
        ok_callback=function()
            if not Popup.current(owner,dialog) or UIManager:getTopmostVisibleWidget()~=dialog then return end
            Popup.close(owner)
            later.callback()
        end,
        cancel_callback=function() if Popup.current(owner,dialog) then Popup.close(owner) end end,
    }
    Popup.show(owner,dialog)
end

function M:showBookRecord(book, options)
    if book._official_profile then return self:showOfficialBookRecord(book,book._official_profile) end
    local book_id = ShelfSnapshot.persisted_id(book)
    if not book_id then self:showInfo(_("Saved book information does not match. Check the local cache before opening."));return end
    if WeRead.is_mp_book(book_id) then
        self:showMPAccount(book)
        return
    end
    local saved, has_details = store_book_record(self, book, book_id)
    if not saved then return end
    -- The bounded public excerpt is a display fallback, not full metadata.
    -- Keep it out of the book record so it cannot suppress a later refresh.
    local public_info=require('weread.lib.public_book_info').project(book._public_info)
    if public_info then
        local display={};for key,value in pairs(saved) do display[key]=value end
        for _,key in ipairs({'intro','publisher','translator'}) do
            if (display[key]==nil or display[key]=='') and public_info[key]~=nil then display[key]=public_info[key] end
        end
        if display.newRating==nil and display.newRatingCount==nil then
            display.newRating,display.newRatingCount=public_info.newRating,public_info.newRatingCount
        end
        saved=display
    end
    if has_details or options and (options.verified_metadata or options.cached_only) then
        self:showBookMenu(saved)
    else
        self:refreshBookRecord(saved, nil, { automatic = true })
    end
end

function M:refreshBookRecord(book, old_view, options)
    return require("weread.ui.book_metadata").refresh(self, book, old_view, options)
end

function M:cancelBookMetadata()
    return require("weread.ui.book_metadata").cancel(self)
end

function M:cancelBookCacheStatus()
    local controller=package.loaded['weread.ui.book_detail_cache_status']
    if controller then controller.cancel(self) end
end

function M:showBookMenu(book, options)
    local book_id = ShelfSnapshot.persisted_id(book)
    if not book_id then self:showInfo(_("Saved book information does not match. Check the local cache before opening."));return end
    local downloads=self.shelf_view and self.shelf_view._discovery_tab=='downloads' and require('weread.ui.download_library')
    local function load_saved()
        if downloads then return downloads.load_book(self,book_id) end
        return ReadAccess.load_cached_book(self.settings,book_id)
    end
    local saved,conflict=load_saved()
    if conflict then self:showInfo(_("Saved book information does not match. Check the local cache before opening."));return end
    local fallback=downloads and (DiscoveryData.book(book) or {book_id=book_id}) or book
    saved=saved or fallback
    local BookDetailView = require("weread.ui.book_detail_view")
    local CacheStatus=require('weread.ui.book_detail_cache_status')
    local chapters=type(book.chapters)=='table' and book.chapters or nil
    -- Use a private record for the legacy loader, which attaches its rows.
    local catalog_source=not chapters and {book_id=book_id,cache_dir=saved.cache_dir,cached_full_book=saved.cached_full_book,
        cached_file=saved.cached_file,cached_chapters=saved.cached_chapters}
    local function read_catalog()
        if chapters then return chapters end
        local rows=self.library_db and self.library_db:getChapters(book_id)
        if type(rows)=='table' then return rows end
        if self.client then return Content.load_catalog_cache(self.client,self.settings,catalog_source) end
    end
    local function scan_cache(current)
        local summary,paths=CacheStatus.inspect(self,saved,current)
        if summary and not summary.full_path and not summary.any_chapter then
            summary.has_checkpoints=require('weread.ui.checkpoint_reading').has_plan(self,saved)
        end
        return summary,paths
    end
    local cache,cache_paths
    if not self.client or not CacheStatus.needs_worker(saved,chapters) then
        CacheStatus.cancel(self)
        cache,cache_paths=scan_cache()
        if not cache.full_path then
            CacheStatus.update_count(cache,cache_paths,chapters or not self.client and read_catalog() or nil)
        end
        book.cached_full_book=cache.full_path
    end
    local pending_cache=self.client and (not cache or cache.full_path~=nil or not chapters)

    local author_parts = {}
    if book.author and book.author ~= "" then author_parts[#author_parts + 1] = book.author end
    if book.translator and book.translator ~= "" then
        author_parts[#author_parts + 1] = T(_("Translated by %1"), book.translator)
    end
    local direct_cached=options and options.read_saved_native
    local native_directory
    if not direct_cached and self.nativeChapterCachePresent then
        direct_cached,native_directory=self:nativeChapterCachePresent(book_id)
    end
    local pending_native=self.client and native_directory and not direct_cached
    local retained_epub=options and options.retained_epub
    local pending_retained
    if self.client and not retained_epub and type(saved.annotation_documents)=='table' then
        -- A sole primary copy is never eligible for the retained picker.
        local path=next(saved.annotation_documents)
        local primary=path==saved.cached_full_book or path==saved.cached_file
        if path~=nil and (not primary or next(saved.annotation_documents,path)~=nil) then
            pending_retained=require('weread.ui.retained_chapters').may_have_copies(self,saved)
        end
    end
    local native_book=require('weread.lib.native_position_protocol').id(book_id)~=nil
    local native_resume=native_book and saved.native_home_resume and require('weread.ui.native_home_resume')
    local can_resume_eink=native_resume and native_resume.can_resume(self,saved,book_id)
    local native_primary=can_resume_eink or native_book and options and options.read_saved_native==true
    local native_only=native_book and not require('weread.lib.shelf_source').web_access(self.settings)
        and has_native_read_access(self.settings)
    local function status_line(summary,checking)
        local statuses={}
        if book.progress and book.progress>0 then statuses[#statuses+1]=T(_('Progress %1%'),tostring(book.progress)) end
        if checking and not (summary and summary.full_path) then
            statuses[#statuses+1]=_('Checking cached chapters…')
        elseif summary and (not (direct_cached or retained_epub) or summary.any_chapter or summary.full_path) then
            statuses[#statuses+1]=summary.full_verified and _('Full book cached')
                or summary.full_path and summary.full_verified==nil and _('EPUB saved on this device')
                or summary.catalog_total and T(_('Cached %1/%2 chapters'),tostring(summary.count),tostring(summary.catalog_total))
                or T(_('%1 chapters cached'),tostring(summary.count))
        end
        if direct_cached then statuses[#statuses+1]=_('E-Ink chapters saved') end
        if retained_epub then statuses[#statuses+1]=_('Earlier EPUB copies') end
        return table.concat(statuses,'  ·  ')
    end

    local metadata = {}
    local function format_field(label, value)
        if value == nil or value == "" then return nil end
        return T(_("%1: %2"), tostring(label), tostring(value))
    end
    local function add_row(left_label, left_value, right_label, right_value)
        local left = format_field(left_label, left_value)
        local right = format_field(right_label, right_value)
        if left or right then metadata[#metadata + 1] = { left = left, right = right } end
    end
    local word_count
    if book.wordCount and book.wordCount > 0 then
        word_count = book.wordCount >= 10000
            and string.format("%.1f%s", book.wordCount / 10000, _("w words"))
            or tostring(book.wordCount)
    end
    local rating
    if book.newRating and book.newRating > 0 then
        local score = string.format("%.1f", book.newRating / 100)
        rating = T(_("%1 (%2 ratings)"), score, tostring(book.newRatingCount or 0))
    end
    add_row(_("Publisher"), book.publisher,
        _("Publication date"), BookReviews.format_date(book.publishTime))
    local category_name = book.categoryName
    if category_name == nil or category_name == "" then category_name = book.category end
    local category = format_field(_("Category"), category_name)
    if category then metadata[#metadata + 1] = { text = category } end
    local words = format_field(_("Word count"), word_count)
    if words then metadata[#metadata + 1] = { text = words } end
    add_row("ISBN", book.isbn, _("Rating"), rating)

    local view,cache_scope,footer_current
    local open_chapter_list = self:safeCallback(_("Chapter list"), function()
        if not footer_current() then return end
        local function show_downloads(message,allow_eink)
            if not footer_current() or self._weread_suspended then return true end
            local record,identity_conflict=load_saved()
            if identity_conflict then return false end
            local function show_eink()
                local scope=allow_eink and native_book and self.settings.get_auth_scope and self.settings:get_auth_scope()
                if not scope or not require('weread.lib.native_direct_cache').book_directory(self.settings,scope.vid,book_id) then return false end
                return require('weread.ui.native_direct_reading').start(self,book,view,{
                    cached=true,offline_notice='The online catalog is unavailable. Showing saved chapters.',
                })
            end
            local local_book=record or fallback
            local owner=local_book._library_account_key
            if (not owner or self.library_db and self.library_db:accountKey()==owner)
                and (local_book.cached_full_book or local_book.cached_file
                or type(local_book.cached_chapters)=='table' and next(local_book.cached_chapters)
                or require('weread.ui.checkpoint_reading').has_plan(self,local_book)) then
                self:showSavedChapters(book_id,view,nil,function()
                    if not show_eink() then self:showInfo(message) end
                end)
                return true
            end
            return show_eink()
        end
        local saved_native=options and options.read_saved_native==true
        if native_book and (native_only or saved_native) then
            return require('weread.ui.native_direct_reading').start(self,book,view,{
                cached=saved_native or not native_only,
                on_catalog_unavailable=not saved_native and show_downloads or nil,
            })
        end
        self:showChapterList(book, function()
            if not footer_current() then return end
            local latest = load_saved() or fallback
            if view then UIManager:close(view) end
            self:showBookMenu(latest)
        end,function(message) return show_downloads(message,true) end)
    end)
    local imported = type(book_id) == "string" and book_id:sub(1, 3) == "CB_"
    local review_action = {
        text = imported and _("Book reviews") or self.settings.is_api_configured and not self.settings:is_api_configured()
            and _("Latest reviews") or _("Recommended / Latest"),
        callback = self:safeCallback(_("Book reviews"), function()
            self:showBookReviews(book)
        end),
    }
    local actions = {}
    local Quick=require('weread.ui.book_quick_actions')
    local detail_id=tostring(book_id or '')
    local member_shortcut,finish_shortcut=Quick.available(self,detail_id)
    local detail_account=self.library_db and self.library_db:accountKey()
    local detail_session,detail_epoch,detail_document=self._reader_session_gen,self.discovery_epoch or 0,self.ui and self.ui.document
    local detail_auth=self.settings.get_auth_scope and self.settings:get_auth_scope()
    footer_current=function()
        if not view or self._book_detail_view~=view or (self.library_db and self.library_db:accountKey())~=detail_account
            or self._reader_session_gen~=detail_session or (self.discovery_epoch or 0)~=detail_epoch
            or (self.ui and self.ui.document)~=detail_document then return false end
        if self.settings.get_auth_scope then
            local auth=self.settings:get_auth_scope()
            if not detail_auth then return auth==nil end
            return auth and auth.vid==detail_auth.vid and auth.epoch==detail_auth.epoch
                and self.settings:auth_scope_matches(detail_auth)
        end
        return true
    end
    local function detail_current() return detail_account and footer_current() or false end
    local later=Quick.read_later_action(self,book,function()
        return footer_current() and not view._shelf_popup and UIManager:getTopmostVisibleWidget()==view
    end,function(action) view:updateActionButton(action) end)
    if later then actions[#actions+1]=later end
    if member_shortcut then actions[#actions+1]={text=_('Change cloud membership'),callback=self:safeCallback(_('Shelf status'),function()
        Quick.change(self,detail_id,'weread.ui.shelf_membership_write',detail_current)
    end)} end
    if finish_shortcut then actions[#actions+1]={text=_('Change finished mark'),callback=self:safeCallback(_('Shelf status'),function()
        Quick.change(self,detail_id,'weread.ui.finish_change',detail_current)
    end)} end
    local shelf_state_action
    if self.showShelfState then
        local owner_account=self.library_db and self.library_db:accountKey()
        local owner_session=self._reader_session_gen
        shelf_state_action={text=_('Shelf status'),callback=self:safeCallback(_('Shelf status'),function()
            if self._book_detail_view==view and self.library_db:accountKey()==owner_account and self._reader_session_gen==owner_session then
                self:showShelfState(tostring(book_id))
            end
        end)}
    end
    if self.showSimilarBooks then
        actions[#actions + 1] = {
            text = _("Similar books"),
            callback = self:safeCallback(_("Similar books"), function()
                if self._book_detail_view == view and cache_scope and cache_scope() then self:showSimilarBooks(book) end
            end),
        }
    end
    if shelf_state_action then actions[#actions+1]=shelf_state_action end
    if self.showMyCloudMarks and require('weread.lib.my_cloud_marks').display_id(tostring(book_id)) then
        local account=self.library_db and self.library_db:accountKey()
        local session,document=self._reader_session_gen,self.ui and self.ui.document
        actions[#actions+1]={text=_('My cloud highlights'),callback=self:safeCallback(_('My cloud highlights'),function()
            if self._book_detail_view==view and account==self.library_db:accountKey()
                and session==self._reader_session_gen and document==(self.ui and self.ui.document) then
                self:showMyCloudMarks(tostring(book_id),{})
            end
        end)}
    end
    if self.showMyCloudThoughts and require('weread.lib.my_cloud_marks').display_id(tostring(book_id)) then
        local account=self.library_db and self.library_db:accountKey()
        local session,document=self._reader_session_gen,self.ui and self.ui.document
        actions[#actions+1]={text=_('My cloud thoughts'),callback=self:safeCallback(_('My cloud thoughts'),function()
            if self._book_detail_view==view and account==self.library_db:accountKey()
                and session==self._reader_session_gen and document==(self.ui and self.ui.document) then
                self:showMyCloudThoughts(tostring(book_id),{})
            end
        end)}
    end
    if self.showMyCloudBookmarks and require('weread.lib.my_cloud_marks').display_id(tostring(book_id)) then
        local account=self.library_db and self.library_db:accountKey()
        local session,document=self._reader_session_gen,self.ui and self.ui.document
        actions[#actions+1]={text=_('My cloud bookmarks'),callback=self:safeCallback(_('My cloud bookmarks'),function()
            if self._book_detail_view==view and account==self.library_db:accountKey()
                and session==self._reader_session_gen and document==(self.ui and self.ui.document) then
                self:showMyCloudBookmarks(tostring(book_id),{})
            end
        end)}
    end
    local original=require('weread.lib.personal_original')
    local original_account=self.library_db and self.library_db.accountKey and self.library_db:accountKey()
    local original_session=self._reader_session_gen
    if type(book_id)=='string' and book_id:match('^CB_[A-Za-z0-9]+$') and original_account then
        actions[#actions+1]={text=_('Choose or change local original'),callback=self:safeCallback(_('Choose a local original'),function()
            if self._book_detail_view==view and original_account==self.library_db:accountKey()
                and original_session==self._reader_session_gen then require('weread.ui.personal_original').start(self,book,view) end
        end)}
    end
    local original_record=original.snapshot(self,tostring(book_id))
    if original_record and original_account then
        actions[#actions+1]={text=_('Remove local file association'),callback=self:safeCallback(_('Remove association'),function()
            if self._book_detail_view==view and original_account==self.library_db:accountKey()
                and original_session==self._reader_session_gen then
                require('weread.ui.personal_original').forget(self,book,view,original_record)
            end
        end)}
    end
    if original_record and original.resolve(self,tostring(book_id),original_record) then
        local pdf=original_record.path:lower():match('%.pdf$')
        actions[#actions+1]={text=_(pdf and 'Read original PDF (local only, no cloud sync)' or 'Read original file (local only, no cloud sync)'),
            callback=self:safeCallback(_('Read original file'),function()
                if self._book_detail_view~=view or not original_account
                    or original_account~=self.library_db:accountKey() or original_session~=self._reader_session_gen then return end
                local proof=original.open_proof(self,tostring(book_id),original_record)
                if not proof then self:showInfo(_('The local original file is unavailable or has changed.'));return end
                original.open(self,tostring(book_id),original_record,proof)
            end)}
    end
    local before_native=#actions
    local native_resume_action, download_native_action, native_batch_action
    if native_book then
        if can_resume_eink then
            local resume_scope=self.settings:get_auth_scope()
            local resume_session=self._reader_session_gen
            native_resume_action=self:safeCallback(_('Continue saved E-Ink chapter'),function()
                if self._book_detail_view~=view or self._reader_session_gen~=resume_session
                    or not self.settings:auth_scope_matches(resume_scope) then return end
                local latest=self.settings:get_book(book_id)
                if native_resume.can_resume(self,latest,book_id) then native_resume.open_detail(self,latest,book_id,view)
                else self:showInfo(_('The saved E-Ink chapter changed or could not be verified. Choose a saved chapter instead.')) end
            end)
        end
        actions[#actions+1]={text=_('Read E-Ink chapter'),callback=self:safeCallback(_('Read E-Ink chapter'),function()
            if self._book_detail_view==view then require('weread.ui.native_direct_reading').start(self,book,view) end
        end)}
        native_batch_action=self:safeCallback(_('Download E-Ink chapters'),function()
            if footer_current() then require('weread.ui.native_direct_reading').start(self,book,view,{batch=true}) end
        end)
        if not native_only then actions[#actions+1]={text=_('Download E-Ink chapters'),callback=native_batch_action} end
        local read_saved_native=self:safeCallback(_('Read saved E-Ink chapter'),function()
            if self._book_detail_view==view then require('weread.ui.native_direct_reading').start(self,book,view,{cached=true}) end
        end)
        actions[#actions+1]={text=_('Read saved E-Ink chapter'),callback=read_saved_native}
        if options and options.read_saved_native then download_native_action=read_saved_native end
        local native_scope=self.settings.get_auth_scope and self.settings:get_auth_scope()
        if native_scope and require('weread.lib.native_direct_cache').book_directory(self.settings,native_scope.vid,detail_id) then
            local check_label=_('Check offline E-Ink chapters')
            actions[#actions+1]={text=check_label,callback=self:safeCallback(check_label,function()
                if footer_current() and not view._shelf_popup then
                    require('weread.ui.offline_book_check').start_native(self,view,detail_id,saved.bookVersion,footer_current)
                end
            end)}
            local repair_label=_('Recover missing images in downloaded chapters')
            actions[#actions+1]={text=repair_label,callback=self:safeCallback(repair_label,function()
                if self._book_detail_view==view and self.settings:auth_scope_matches(native_scope) then
                    require('weread.ui.native_direct_reading').start(self,book,view,{repair_images=true})
                end
            end)}
            actions[#actions+1]={text=_('Clear unused E-Ink chapters'),callback=self:safeCallback(_('Clear unused E-Ink chapters'),function()
                if self._book_detail_view==view then require('weread.ui.native_direct_cleanup').start(self,book,view) end
            end)}
        end
    end
    local downloaded_action={text=_('Downloaded chapters'),callback=self:safeCallback(_('Downloaded chapters'),function()
        if cache_scope and cache_scope() and self._book_detail_view==view then
            self:showSavedChapters(book_id,view)
        end
    end)}
    local offline_check
    if self.client and (saved.cached_full_book or saved.cached_file
        or type(saved.cached_chapters)=='table' and next(saved.cached_chapters)) then
        local label=_('Check offline chapters')
        offline_check={text=label,callback=self:safeCallback(label,function()
            if footer_current() and not view._shelf_popup then
                require('weread.ui.offline_book_check').start(self,view,load_saved,footer_current)
            end
        end)}
    end
    local retained_action
    if retained_epub or pending_retained then
        local label=_('Earlier EPUB copies')
        retained_action={text=label,callback=self:safeCallback(label,function()
            if footer_current() then require('weread.ui.retained_chapters').show(self,book_id,view,footer_current) end
        end)}
    end
    local function cache_actions(summary)
        local list={}
        for index=1,before_native do list[#list+1]=actions[index] end
        local full=summary and summary.full_path
        local has_chapters=summary and summary.any_chapter
        if has_chapters and not full or native_primary and full then
            local label=_(native_primary and 'Read standard download' or 'Read cached copy')
            list[#list+1]={text=label,callback=self:safeCallback(label,function()
                if not cache_scope or not cache_scope() or self._book_detail_view~=view then return end
                local latest,identity_error=load_saved()
                if identity_error then
                    self:showInfo(_('Saved book information does not match. Check the local cache before opening.'));return
                end
                if (downloads or native_primary) and not latest then self:showInfo(_('No cached file.'));return end
                self:readCachedCopy(latest or book,view)
            end)}
        end
        if has_chapters or full or summary and summary.has_checkpoints then
            list[#list+1]=downloaded_action
        end
        local retained_index=#list+1
        if retained_epub then list[retained_index]=retained_action end
        for index=before_native+1,#actions do list[#list+1]=actions[index] end
        if offline_check then list[#list+1]=offline_check end
        if summary and summary.has_cache then
            local function clear_cache(full_path)
                if self._book_detail_view~=view or not cache_scope or not cache_scope() then return end
                if downloads and not load_saved() then self:showInfo(_('No cached file.'));return end
                self:confirmClearBookCache(book_id,book.title or book_id,function()
                    local latest=load_saved() or fallback
                    UIManager:close(view)
                    self:showBookMenu(latest)
                end,full_path)
            end
            if full then
                local label=_(summary.full_verified==false and 'Remove only this EPUB' or 'Remove only the full-book copy')
                list[#list+1]={text=label,callback=self:safeCallback(label,function() clear_cache(full) end)}
            end
            local label=_('Clear book cache')
            list[#list+1]={text=label,callback=self:safeCallback(label,function() clear_cache() end)}
        end
        return list,retained_index
    end
    local updated = book.detail_updated_at
        and os.date("%Y-%m-%d %H:%M", book.detail_updated_at) or _("Never updated")
    local bottom_actions = {
        {
            text = _(native_only and '⇩ E-Ink download' or '⇩ Download full book'),
            callback = native_only and native_batch_action or self:safeCallback(_("Download full book"), function()
                if footer_current() then self:confirmDownloadAllChapters(book) end
            end),
        },
        {
            text = _("☷ Chapter list"),
            callback = open_chapter_list,
        },
        {
            text = native_resume_action and _('▤ Continue reading') or _("▤ Read"),
            callback = native_resume_action or download_native_action or self:safeCallback(_("Read"), function()
                if not footer_current() then return end
                if downloads then
                    local latest=load_saved()
                    if latest then self:startBookReading(book,view,nil,{record=latest})
                    else self:showInfo(_('No cached file.')) end
                else self:startBookReading(book,view) end
            end),
        },
    }
    local initial_actions,retained_index=cache_actions(cache)
    view = BookDetailView.show({
        title = book.title or _("Book details"),
        author_line = table.concat(author_parts, "  ·  "),
        status_line = status_line(cache,pending_cache),
        refresh_label = _("↻ Get latest information"),
        refresh_date = updated,
        metadata = metadata,
        intro = book.intro,
        review_action = review_action,
        actions = initial_actions,
        bottom_actions = bottom_actions,
    }, {
        on_refresh = self:safeCallback(_("Get latest information"), function()
            self:refreshBookRecord(book, view)
        end),
        on_close = function()
            if view._shelf_popup then require('weread.ui.shelf_popup').close(view) end
            CacheStatus.cancel(self,view)
            local chapter_open=package.loaded['weread.ui.cached_chapter_open']
            if chapter_open then chapter_open.cancel(self,view) end
            if self._book_detail_view == view then
                local cleanup=self.book_cache_cleanup_job
                if cleanup and cleanup.owner.detail==view then self:cancelBookCacheCleanup() end
                self:cancelSavedChapterLoad()
                local reviews = package.loaded['weread.ui.native_book_reviews']
                if reviews then reviews.cancel(self) end
                local gateway_reviews = package.loaded['weread.ui.gateway_book_reviews']
                if gateway_reviews then gateway_reviews.cancel(self) end
                if self.cancelMyCloudMarks then self:cancelMyCloudMarks() end
                if self.cancelShelfState then self:cancelShelfState() end
                self:cancelBookMetadata()
                self:cancelBookReading()
                local native_direct=package.loaded['weread.ui.native_direct_reading']
                if native_direct then native_direct.cancel(self) end
                local native_cleanup=package.loaded['weread.ui.native_direct_cleanup']
                if native_cleanup then native_cleanup.cancel(self) end
                local native_home=package.loaded['weread.ui.native_home_resume']
                if native_home and self._native_home_resume and self._native_home_resume.view==view then native_home.cancel(self) end
                require('weread.ui.catalog_request').cancel(self)
                require('weread.ui.download_recovery').cancel(self)
                if self.cancelDiscoveryRequest then self:cancelDiscoveryRequest() end
                local parent = self.shelf_view
                local snapshot_current=parent and parent._shelf_snapshot_detail==view
                    and parent._shelf_snapshot_current and parent._shelf_snapshot_current()
                self._book_detail_view = nil
                if view._replacing_download_detail then return end
                local resume = parent and parent._prepare_detail_return and parent._prepare_detail_return(snapshot_current)
                self.discovery_epoch = (self.discovery_epoch or 0) + 1
                -- Rebuild the retained parent with fresh callbacks after the
                -- detail's epoch is invalidated; old deferred taps stay stale.
                if resume then resume() end
            end
        end,
    })
    if downloads then
        view._download_book_record=load_saved
        view._download_book_options=options
        self.shelf_view._download_detail_book_id=book_id
    end
    view._excerpt_book={book_id=book_id,title=book.title,author=book.author or book.authors}
    self._book_detail_view = view
    cache_scope=require('weread.ui.page_scope').capture(self,self.shelf_view)
    if pending_cache or pending_retained or pending_native then
        local function inspect_catalog(current)
            local summary,paths
            if cache then
                summary,paths={},cache_paths
                for key,value in pairs(cache) do summary[key]=value end
            else summary,paths=scan_cache(current) end
            if not summary or not current() then return end
            if pending_cache then
                if summary.full_path then CacheStatus.verify_combined(summary,saved,read_catalog,current)
                else CacheStatus.update_count(summary,paths,read_catalog()) end
            end
            if pending_retained and current() then
                summary.retained_epub=require('weread.ui.retained_chapters').present(saved,book_id,detail_account,current)
            end
            if pending_native and current() then
                local recover_native=self:nativeChapterPresenceRecovery(current)
                summary.native_cached=recover_native and recover_native(book_id)
            end
            return summary
        end
        local function complete(result)
            local update=pending_cache
            if pending_native and type(result)=='table' and result.native_cached
                and self:nativeChapterPresenceMatches(book_id,result.native_cached) then direct_cached,update=true,true end
            pending_cache,pending_retained,pending_native=false,false,false
            if type(result)~='table' or type(result.count)~='number' then
                result=cache
            elseif result.archive_stamp
                and require('weread.ui.cached_chapter_open').stamp(result.full_path)~=result.archive_stamp then
                result=cache
            end
            if not retained_epub and result and result.retained_epub==true then
                retained_epub,update=true,true
                if cache then table.insert(initial_actions,retained_index,retained_action) end
            end
            if not update then return end
            if result then book.cached_full_book=result.full_path end
            local partial=result and result.full_verified==false
            view:updateCacheStatus(status_line(result),cache and not partial and initial_actions or cache_actions(result))
        end
        view._refresh_book_cache_status=function()
            if not (pending_cache or pending_retained or pending_native) or self._weread_suspended or not footer_current() then return end
            local job=self._book_detail_cache_status
            if job and job.view==view then return end
            if not CacheStatus.start(self,view,footer_current,inspect_catalog,complete) then complete() end
        end
        view._refresh_book_cache_status()
    end
    return view
end

function M:showBookReviewDetail(book, review, mode, options)
    options = options or {}
    local author = review.author ~= "" and review.author or _("Anonymous")
    local metadata = {}
    if review.rating > 0 then
        metadata[#metadata + 1] = T(
            _("Score %1 / 5"), BookReviews.format_rating(review.rating)
        )
    end
    local review_date = BookReviews.format_date(review.create_time)
    if review_date ~= "" then
        metadata[#metadata + 1] = review_date
    end
    if review.is_finish then
        metadata[#metadata + 1] = _("Finished")
    end

    local text = {}
    text[#text + 1] = "《" .. tostring(book.title or _("Untitled")) .. "》"
    text[#text + 1] = author
    if #metadata > 0 then
        text[#text + 1] = table.concat(metadata, " · ")
    end
    text[#text + 1] = ""
    text[#text + 1] = review.content ~= "" and review.content or _("No review content.")
    if review.attachment_state == 'partial' then
        text[#text + 1] = _('Some review attachments could not be displayed.')
    end

    local buttons = {}
    if options.on_replies then buttons[#buttons+1]={{text = _("View replies"), callback = options.on_replies}} end
    if options.on_image and review.attachment_state then
        local urls = require('weread.lib.thought_attachments').decode(review.attachment_urls) or {}
        for index in ipairs(urls) do
            local selected=index
            buttons[#buttons+1]={{id='review_image_'..index,text=T(_('View review image %1'),tostring(index)),
                callback=function() options.on_image(selected) end}}
        end
    end

    local viewer = TextViewer:new{
        title = mode == "latest" and _("Latest review") or _("Recommended review"),
        text = table.concat(text, "\n"),
        text_type = "general",
        auto_para_direction = true,
        buttons_table = #buttons>0 and buttons or nil,
        add_default_buttons = #buttons>0 and true or nil,
        close_callback = options.on_close,
    }
    UIManager:show(viewer)
    return viewer
end

function M:showBookReviews(book)
    local native_ui = package.loaded['weread.ui.native_book_reviews']
    if native_ui then native_ui.cancel(self) end
    local gateway_ui = package.loaded['weread.ui.gateway_book_reviews']
    if gateway_ui then gateway_ui.cancel(self) end
    if not require('weread.lib.network_link').available(self) then
        if require('weread.ui.gateway_book_reviews').open(self, book) then return true end
        return require('weread.ui.native_book_reviews').open(self, book)
    end
    local id = ShelfSnapshot.persisted_id(book)
    local imported = id and id:sub(1, 3) == "CB_" and ReadAccess.display_book_id(id)
    local no_skill = self.settings and self.settings.is_api_configured and not self.settings:is_api_configured()
    if no_skill or imported then
        local selected = require('weread.lib.native_book_reviews_source').capture(self.settings)
        if no_skill or selected and selected.native then
            return require('weread.ui.native_book_reviews').open(self, book, selected)
        end
    end
    if not self:requireLogin(false, true) then return false end
    local selected = require('weread.lib.gateway_book_reviews_source').capture(self.settings)
    if not selected or not selected.api_key then
        self:showInfo(_('Book review authorization changed. Please sign in again.'))
        return false
    end
    local opened = require('weread.ui.gateway_book_reviews').open(self, book, selected)
    if not opened then self:showInfo(_('Could not load book reviews. Please try again.')) end
    return opened
end

function M:showShelfTabs()
    local items = {
        {
            text = _("Books"),
            post_text = T(_("%1 books"), tostring(#self.shelf_regular)),
            callback = self:safeCallback(_("Books"), function()
                self.shelf_books = self.shelf_regular
                self:showShelfPage()
            end),
        },
        {
            text = _("Public Accounts"),
            post_text = T(_("%1 accounts"), tostring(#self.shelf_mp)),
            callback = self:safeCallback(_("Public Accounts"), function()
                self:showMPShelfPage()
            end),
        },
    }
    self:showList(_("WeRead Bookshelf"), items, _("Your WeRead shelf is empty."))
end

function M:showMPShelfPage()
    local books = self.shelf_mp or {}
    if #books == 0 then
        self:showInfo(_("No items."))
        return
    end
    local menu, buildItems
    local function refresh() menu:switchItemTable(nil, buildItems()) end
    buildItems = function()
        local items = self:shelfToolbarItems(false, refresh)
        local sorted = sortBooks(books, self.settings:get("shelf").sort_order)
        for _i, book in ipairs(sorted) do
            table.insert(items, {
                text = book.title or book.bookId or _("Untitled"),
                post_text = book.author or "",
                callback = self:safeCallback(book.title or book.bookId or _("Untitled"), function()
                    self:showMPAccount(book)
                end),
            })
        end
        return items
    end
    menu = self:showList(_("Public Accounts"), buildItems(), _("No items."))
end

function M:showMPAccount(book)
    self:rememberMPAccount(book)
    local book_id = book.book_id or book.bookId
    local cached = self:getCachedMPArticles(book_id)
    if type(cached)=='table' then
        self:showMPArticleList(book, cached)
        return
    end
    self:fetchMPLatest(book)
end

function M:rememberMPAccount(book)
    local book_id = book.book_id or book.bookId
    if not book_id then
        return
    end
    local books = self.settings:get("books", {})
    local record = books[book_id] or {}
    record.book_id = book_id
    record.title = book.title or record.title
    record.author = book.author or record.author
    record.updated_at = os.time()
    -- Keep the resolved cache directory in sync both ways so the transient book
    -- object used for cached-path lookups knows where its articles actually live.
    record.cache_dir = book.cache_dir or record.cache_dir
    book.cache_dir = record.cache_dir
    books[book_id] = record
    self.settings:set("books", books)
    self.settings:flush()
end

function M:fetchMPArticles(book)
    return require('weread.ui.mp_catalog').start(self,book)
end

function M:fetchMPLatest(book,source)
    return require('weread.ui.mp_catalog').start(self,book,{latest=true,source=source})
end

function M:cancelMPArticleCatalog()
    return require('weread.ui.mp_catalog').cancel(self)
end

function M:cancelMPLink()
    return require('weread.ui.mp_link').cancel(self)
end

function M:cancelPersonalOriginal()
    if self._personal_original_attach then require('weread.ui.personal_original').cancel(self) end
end
function M:cancelPersonalUpload()
    if not self._personal_upload_ui then return end
    return require('weread.ui.personal_upload').cancel(self)
end

function M:getCachedMPArticles(book_id)
    local record=ReadAccess.load_cached_book(self.settings,book_id)
    return record and record.mp_articles,record
end

function M:cacheMPArticles(book_id, articles, options)
    local books = self.settings:get("books", {})
    books[book_id] = books[book_id] or {}
    books[book_id].mp_articles = articles
    books[book_id].mp_articles_time = os.time()
    books[book_id].mp_latest_only = options and options.latest==true or nil
    self.settings:set("books", books)
    self.settings:flush()
end

function M:showMPArticleList(book, articles, reader, restore)
    if self.cancelWebRenewal then self:cancelWebRenewal() end
    if self.cancelMPArticleCatalog then self:cancelMPArticleCatalog() end
    local previous=self._mp_article_list_view;self._mp_article_list_view=nil
    if previous then UIManager:close(previous) end
    local owner_settings,owner_library=self.settings,self.library_db
    local owner_auth_epoch=self.settings:get('auth_epoch',0)
    local owner_account=self.library_db and self.library_db:accountKey()
    local owner_epoch=self.discovery_epoch or 0
    local owner_document=self.ui and self.ui.document
    local owner_session=self._reader_session_gen
    local Popup=require('weread.ui.shelf_popup')
    local Open=not reader and require('weread.ui.cached_chapter_open')
    local title_filter=require('weread.ui.chapter_search').title_filter(articles)
    local saved=not reader and ReadAccess.load_cached_book(self.settings,book.book_id or book.bookId)
    local latest_only=saved and saved.mp_latest_only
    local menu
    local downloaded_only=reader~=nil or restore and restore.downloaded_only or false
    local query=restore and restore.query or ''
    local matches=query~='' and title_filter(query) or nil
    local positions=restore and restore.positions or {[false]={},[true]={}}
    local page_revision=0
    local function current()
        return menu and self._mp_article_list_view==menu and owner_account==(self.library_db and self.library_db:accountKey())
            and owner_library==self.library_db and owner_settings==self.settings and owner_auth_epoch==self.settings:get('auth_epoch',0)
            and owner_epoch==(self.discovery_epoch or 0) and owner_document==(self.ui and self.ui.document)
            and owner_session==self._reader_session_gen and (not reader or reader.current())
    end
    local function article_position()
        local focus=menu:getFocusItem()
        return {first=menu:getFirstVisibleItemIndex(),focus=focus and focus.entry and focus.idx}
    end
    local function subtitle()
        local labels={}
        if downloaded_only then labels[#labels+1]=_('Only downloaded articles') end
        if query~='' then labels[#labels+1]=T(_('Search: %1'),query) end
        return table.concat(labels,' · ')
    end
    local actions = reader and {} or {{
        text = _("Article cache and versions"),
        callback = self:safeCallback(_("Article cache and versions"), function()
            if current() then self:showMPArticleActions(book,articles) end
        end),
    }, {
        text = _("Repair interrupted downloads"),
        callback = self:safeCallback(_("Repair interrupted downloads"), function()
            if current() then require('weread.ui.mp_download_recovery').list(self,book,articles) end
        end),
    }, {
        text = _("Export cached article"),
        callback = self:safeCallback(_("Export cached article"), function()
            if not current() then return end
            self:showMPArticleExportList(book, articles)
        end),
    }, {
        text = _("Refresh latest article"),
        callback = self:safeCallback(_("Refresh latest article"), function()
            if not current() then return end
            self:fetchMPLatest(book,menu)
        end),
    }}
    local function build_items()
        local items, active_index = {}, nil
        if reader and reader.resume and query=='' then
            local label=_('Continue the last downloaded article')
            items[1]={text=label,mandatory=reader.resume.title or _('Article'),callback=self:safeCallback(label,function()
                if current() and menu.item_table==items and not menu._shelf_popup and menu:getPageNumber(1)==menu.page then
                    return reader.resume.open(menu,{downloaded_only=downloaded_only,query=query,
                        positions=positions,position=article_position()})
                end
            end)}
        end
        for index=1,#(matches or articles) do
            local article=articles[matches and matches[index] or index]
            local cached_path,cache_reason,cache_info
            local proof=reader and reader.saved[article]
            if reader then
                cached_path,cache_reason=proof.path,proof.reason
            else
                cached_path,cache_reason,cache_info=Content.mp_article_cached_path(self.settings,book,article)
            end
            if cached_path or not downloaded_only then
                local title=type(article.title)=="string" and article.title~="" and article.title or _("Article")
                local date=tonumber(article.createTime)
                local date_str=date and date>0 and date<=4102444800 and os.date("%Y-%m-%d",date) or ""
                local active=reader and reader.active==article
                local row_index=#items+1
                local receipt=not reader and cached_path and {path=cached_path,stamp=Open.stamp_info(cache_info)} or nil
                local row = {
                    text = title,
                    post_text = date_str,
                    mandatory = active and _("Currently reading")
                        or cached_path and (cache_reason=='legacy' and _("Legacy cache") or _("Cached"))
                        or cache_reason=='ambiguous_legacy' and _("Legacy cache needs refresh") or "",
                    callback = self:safeCallback(title, function()
                        if not current() or menu.item_table~=items then return end
                        if reader then
                            reader.open(proof,menu)
                        elseif not require('weread.lib.network_link').available(self) then
                            if menu._shelf_popup or self.busy_message or menu.page~=menu:getPageNumber(row_index) then return end
                            local page,revision=menu.page,page_revision
                            local browse={downloaded_only=downloaded_only,query=query,positions=positions,position=article_position()}
                            return require('weread.ui.mp_article_actions').open_catalog_offline(self,book,article,{
                                view=menu,receipt=receipt,
                                context_valid=function(closed)
                                    if closed then return not self._mp_article_list_view and self.discovery_epoch==owner_epoch+1 end
                                    return current() and menu.item_table==items and menu.page==page and page_revision==revision
                                end,
                                on_closed_failure=function() self:showMPArticleList(book,articles,nil,browse) end,
                            })
                        elseif cached_path then
                            local path=Content.mp_article_cached_path(self.settings,book,article)
                            if path then require('weread.ui.mp_record_recovery').open(self,book,article,path)
                            else self:showInfo(_('The saved article changed or is unavailable. Reopen its article list and try again.')) end
                        else
                            self:downloadMPArticleAndRead(book,article,{source=menu})
                        end
                    end),
                }
                if reader and reader.export then
                    row.export=function()
                        local function selected() return current() and menu.item_table==items end
                        if selected() then reader.export(proof,menu,selected) end
                    end
                end
                items[#items+1]=row
                if active then active_index=#items end
            end
        end
        if #items==0 then
            items[1]={text=_(query~='' and 'No matching articles.'
                or downloaded_only and 'No downloaded articles.' or 'No articles.'),select_enabled=false}
        end
        if not reader and #articles==100 then items[#items+1]={text=_("First 100 articles loaded."),select_enabled=false} end
        if latest_only then
            items[#items+1]={text=_("Latest article and saved articles; earlier articles may be unavailable."),select_enabled=false}
        end
        for _,action in ipairs(actions) do items[#items+1]=action end
        return items,active_index
    end
    local items,active_index=build_items()
    menu=self:showList(book.title or _('Public Account'),items,_('No articles.'),{
        left_icon='appbar.settings',subtitle=(reader or restore) and subtitle() or nil,
    })
    self._mp_article_list_view=menu
    if menu then
        if active_index then
            menu.itemnumber=active_index
            menu:switchItemTable(nil,nil,active_index)
            menu.itemnumber=nil
        end
        local book_id=book.book_id or book.bookId
        menu._mp_catalog_current=function(id) return id==book_id and current() end
        if reader and reader.export then
            menu.onMenuHold=function(_,row)
                if row and row.export then row.export() end
                return true
            end
        end
        local function refresh_items(position)
            menu.itemnumber=position and position.focus
            menu:switchItemTable(nil,build_items(),position and (position.focus or position.first),nil,menu.subtitle)
            menu.itemnumber=nil
        end
        if restore and restore.position then
            local position=restore.position
            menu.itemnumber=position.focus
            menu:switchItemTable(nil,nil,position.focus or position.first)
            menu.itemnumber=nil
        end
        local function apply_filters(downloads,text)
            if downloads==downloaded_only and text==query then return end
            if Open then Open.cancel(self,menu) end
            positions[downloaded_only][query=='' and 'all' or 'search']=article_position()
            if text~=query then
                positions[false].search,positions[true].search=nil,nil
                query=text
                matches=title_filter(query)
            end
            downloaded_only=downloads
            local position=positions[downloaded_only][query=='' and 'all' or 'search']
            menu.subtitle=subtitle()
            refresh_items(position)
        end
        local function find_titles()
            local dialog
            local function submit(value)
                if not current() or not Popup.current(menu,dialog) then return end
                local text=require('weread.lib.search_query').trim(value)
                if #text>1024 then self:showInfo(_('Search text is too long.'));return end
                Popup.close(menu)
                apply_filters(downloaded_only,text)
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
            Popup.show(menu,dialog,function(widget) self:showInputDialog(widget) end)
        end
        menu.onLeftButtonTap=function()
            if not current() or menu._shelf_popup or self.busy_message then return true end
            local dialog
            local function choose(action)
                return function()
                    if not current() or not Popup.current(menu,dialog) then return end
                    Popup.close(menu)
                    if action then action() end
                end
            end
            local buttons={}
            if not reader then
                buttons[1]={{text=_('All articles'),enabled=downloaded_only,callback=choose(function() apply_filters(false,query) end)}}
                buttons[2]={{text=_('Only downloaded articles'),enabled=not downloaded_only,
                    callback=choose(function() apply_filters(true,query) end)}}
            end
            buttons[#buttons+1]={{text=_('Find article titles'),enabled=#articles>0,callback=choose(find_titles)}}
            buttons[#buttons+1]={{text=_('Clear title search'),enabled=query~='',
                callback=choose(function() apply_filters(downloaded_only,'') end)}}
            if not reader then
                buttons[#buttons+1]={{text=_('Save articles for offline reading'),enabled=not downloaded_only and #articles>0,
                    callback=choose(function()
                        local position=article_position()
                        return require('weread.ui.mp_batch_download').choose(self,menu,book,articles,current,
                            function() refresh_items(position) end,query)
                    end)}}
            end
            buttons[#buttons+1]={{text=_('Cancel'),callback=choose()}}
            dialog=require('ui/widget/buttondialog'):new{title=_('Filter'),buttons=buttons}
            Popup.show(menu,dialog)
            return true
        end
        if Open then
            local goto_page=menu.onGotoPage
            menu.onGotoPage=function(instance,page,...)
                if instance.page~=page then
                    page_revision=page_revision+1
                    Open.cancel(self,instance)
                    if instance._shelf_popup and instance._shelf_popup==self._mp_versions_menu then Popup.close(instance) end
                end
                return goto_page(instance,page,...)
            end
        end
        local on_close=menu.onCloseWidget
        menu.onCloseWidget=function(instance,...)
            if self._mp_article_list_view==instance then self._mp_article_list_view=nil end
            instance._shelf_closed=true
            if Open then Open.cancel(self,instance) end
            Popup.close(instance)
            local catalog=self.mp_catalog_job
            if catalog and catalog.owner.source==instance then self:cancelMPArticleCatalog() end
            local download=self.mp_download_job
            local batch=self._mp_batch_download
            if download and download.owner.source==instance or batch and batch.source==instance then self:cancelMPArticleDownload() end
            if on_close then return on_close(instance,...) end
        end
    end
    return menu
end

function M:downloadMPArticleAndRead(book, article, options)
    return require('weread.ui.mp_download').start(self,book,article,options)
end

function M:cancelMPArticleDownload()
    return require('weread.ui.mp_download').cancel(self)
end

function M:showMPArticleActions(book,articles)
    return require('weread.ui.mp_article_actions').list(self,book,articles)
end

function M:cancelMPArticleActions()
    return require('weread.ui.mp_article_actions').cancel(self)
end

function M:cancelMPArticleCleanup()
    return require('weread.ui.mp_cache_cleanup').cancel(self)
end

function M:cancelMPDownloadRecovery()
    return require('weread.ui.mp_download_recovery').cancel(self)
end

local function fetch_chapter_list(self, book, callback, force_refresh, request_current, on_unavailable)
    if request_current and not request_current() then return end
    local failed_label=_("Could not load this book’s chapter list. Check your connection and login, then try again.")
    if on_unavailable and not require('weread.lib.shelf_source').web_access(self.settings)
        and on_unavailable(failed_label) then return end
    if not self:requireLogin(true, false) then
        return
    end
    local reader_context=require('weread.lib.reader_context')
    local valid_id,requested_id=pcall(reader_context.book_id,book)
    if not valid_id then
        self:showInfo(failed_label)
        return
    end
    local page_current = require('weread.ui.page_scope').capture(self,self.shelf_view)
    local function current() return page_current() and (not request_current or request_current()) end
    local link_only=request_current~=nil
    local chapter_view = force_refresh and self._chapter_list_view or nil
    local function disconnected()
        local message=_('Connection interrupted while loading the chapter list.')
        if not on_unavailable or not on_unavailable(message,true) then self:showInfo(message) end
    end
    local queued=self:runOnlineTask(_("Loading chapter list..."), function()
        local same_id,current_id=pcall(reader_context.book_id,book)
        if not same_id or current_id~=requested_id or not current()
            or chapter_view and (self._chapter_list_view~=chapter_view or chapter_view._catalog_closed) then return end
        if link_only and not require('weread.lib.network_link').available(self) then disconnected();return end
        require('weread.ui.catalog_request').start(self,book,function(chapters,version)
            if #chapters==0 and on_unavailable and on_unavailable(failed_label) then return end
            local indexes = self.settings:get_book_indexes()
            local index, conflict = ReadAccess.cached_book_for_update(indexes, requested_id)
            local latest = index and ReadAccess.load_cached_book(self.settings, requested_id)
            if not indexes or conflict or index and not latest then
                self:showInfo(_("Saved book information does not match. Check the local cache before opening."))
                return
            end
            local target = latest or book
            local cache_ok, cache_err = Content.save_catalog_cache(self.client, self.settings, target, chapters)
            if not cache_ok then
                logger.warn("save chapter catalog cache failed:", log_error(cache_err))
            end
            if self.library_db then self.library_db:putChapters(requested_id, chapters) end
            if not latest or latest.chapters ~= nil and cache_ok then
                local registered, err = self.settings:remember_catalog_book(requested_id, target)
                if not registered then
                    logger.warn("save catalog book record failed:", log_error(err))
                elseif not latest and self.library_db and not self.library_db:getBook(requested_id) then
                    local detail = {}
                    for key, value in pairs(target) do
                        if key ~= "chapters" then detail[key] = value end
                    end
                    self.library_db:putBook(detail)
                end
            end
            book.cache_dir = target.cache_dir
            book.chapters = chapters
            callback(chapters,version)
        end,{current=current,chapter_view=chapter_view,link_only=link_only,on_unavailable=on_unavailable})
    end,nil,link_only and {link_only=true,silent_offline=on_unavailable~=nil} or nil)
    if queued==false and on_unavailable and current() then
        local message=_('No saved chapter list. Connect to load it.')
        if not on_unavailable(message,true) then self:showInfo(message) end
    end
end

function M:loadChapters(book, callback, force_refresh, read_only_cache, request_current, on_unavailable)
    if not force_refresh then
        local book_id = book.book_id or book.bookId
        local cached, source = book.chapters, "inline"
        local on_missing
        if read_only_cache and (type(cached)~="table" or #cached==0) then
            local in_scope=require('weread.ui.page_scope').capture(self,self.shelf_view)
            local previous=self._chapter_list_view
            local function current()
                return not self._weread_suspended and in_scope() and self._chapter_list_view==previous
                    and (not request_current or request_current())
            end
            on_missing=function()
                if not current() then return end
                if require('weread.lib.network_link').available(self) then
                    return fetch_chapter_list(self,book,callback,false,current,on_unavailable)
                end
                local message=_('No saved chapter list. Connect to load it.')
                if not on_unavailable or not on_unavailable(message) then self:showInfo(message) end
            end
            if require('weread.ui.catalog_request').start_saved(self,book,current,callback,on_missing) then return end
        end
        if type(cached) ~= "table" or #cached == 0 then
            cached = self.library_db and self.library_db:getChapters(book_id)
            source = "database"
            if type(cached) ~= "table" or #cached == 0 then
                cached = Content.load_catalog_cache(self.client, self.settings, book)
                source = "file"
            end
        end
        if type(cached) == "table" and #cached > 0 then
            book.chapters = cached
            if not read_only_cache then
                if source ~= "database" and self.library_db and book_id then
                    self.library_db:putChapters(book_id, cached)
                end
                if source ~= "file" then
                    local path = Content.catalog_cache_path(self.settings, book)
                    if path and not file_exists(path) then
                        local ok, err = Content.save_catalog_cache(self.client, self.settings, book, cached)
                        if not ok then logger.warn("save chapter catalog cache failed:", log_error(err)) end
                    end
                end
            end
            callback(cached)
            return
        end
        if on_missing then return on_missing() end
    end
    fetch_chapter_list(self,book,callback,force_refresh,request_current,on_unavailable)
end

local function cached_epub_readable(path)
    return path:sub(-5):lower() ~= '.epub'
        or require('weread.lib.source_archive').epub_container_readable(path) ~= false
end

local function cached_chapter_readable(book,path,uid,cache,proof)
    return path:sub(-5):lower() ~= '.epub'
        or require('weread.lib.chapter_cache_claim').chapter_readable(book,path,uid,cache,proof)
end

local function combined_cache_paths(book,preferred)
    local paths,seen={},{}
    for _,path in ipairs({preferred or false,book.cached_full_book or false,book.cached_file or false}) do
        if type(path)=='string' and path~='' and not seen[path] then
            paths[#paths+1]=path;seen[path]=true
        end
    end
    return paths
end

-- Match the chapter-opening rules when presenting offline availability.
-- A combined EPUB may contain only part of the catalog, so check each UID.
local function chapter_cache_lookup(host,book,exact_version)
    local claims=require('weread.lib.chapter_cache_claim')
    local identity=require('weread.lib.reader_context')
    local Health=require('weread.lib.combined_chapter_health')
    local stamp=require('weread.ui.cached_chapter_open').stamp
    local cache,containers,bodies={},{},{}
    local verification
    local full=host.getFullBookCachePath and host:getFullBookCachePath(book,nil,cache) or book.cached_full_book
    local copies={}
    local function same_edition(proof) return not exact_version or proof.book_version==exact_version end
    local function check_container(path)
        if containers[path]==nil then containers[path]=cached_epub_readable(path) end
        return containers[path]
    end
    local function check_body(path,uid,proof)
        if proof.kind~='combined' then return cached_chapter_readable(book,path,uid,cache,proof) end
        local member='chapter_'..tostring(uid)
        if not proof.rendered_paths or not proof.rendered_paths[member] then return true end
        if bodies[path]==nil then
            local unreadable,checked=Health.check(path,proof,host._combined_chapter_health,stamp)
            bodies[path]=unreadable or false
            if not copies[1] or path==copies[1].path then verification=checked or verification end
        end
        return bodies[path] and not bodies[path][member]
    end
    for _,path in ipairs(combined_cache_paths(book,full)) do
        local proof=file_exists(path) and claims.inspect(book,path,cache,true)
        if proof and proof.kind=='combined' and same_edition(proof) and check_container(path) then
            copies[#copies+1]={path=path,proof=proof}
        end
    end
    return function(uid,version)
        version=version or exact_version
        for _,path in ipairs({ReadAccess.cached_chapter_candidates(book.cached_chapters,uid)}) do
            if file_exists(path) and claims.usable(book,path,uid,cache,true) then
                local proof=claims.inspect(book,path,cache,true)
                if (not version or proof.book_version==version) and check_container(path) and check_body(path,uid,proof) then
                    return true,path,proof.book_version
                end
            end
        end
        local ok,id=pcall(identity.identifier,uid,true)
        if ok then
            for _,copy in ipairs(copies) do
                if (not version or copy.proof.book_version==version)
                    and copy.proof.items['chapter_'..id]==true and check_body(copy.path,id,copy.proof) then
                    return true,nil,copy.proof.book_version
                end
            end
        end
        return false
    end, copies, function() return verification end
end

local function scan_chapter_downloads(host,book,chapters)
    if not book.cached_full_book and not book.cached_file
        and not (type(book.cached_chapters)=='table' and next(book.cached_chapters)) then return nil end
    return function(current)
        local is_cached,_,verification=chapter_cache_lookup(host,book)
        local flags={}
        for index,chapter in ipairs(chapters) do
            if index%128==0 and not current() then return end
            flags[index]=is_cached(chapter.chapterUid or chapter.chapterId) and '1' or '0'
        end
        return table.concat(flags),verification()
    end
end

local function saved_chapter_rows(host, book, book_id, unavailable_chapter, current, include_paths, exact_version, suggested_version)
    local identity = require('weread.lib.reader_context')
    local is_cached, copies, verification = chapter_cache_lookup(host, book, exact_version)
    local rows, missing_titles = {}, {}
    local available, paths, versions, ids, spine = {}, {}, {}, {}, {}
    local function remember(uid)
        local ok,id=pcall(identity.identifier,uid,true)
        if not ok or id==unavailable_chapter then return nil end
        if available[id]==nil then
            available[id],paths[id],versions[id]=is_cached(id)
            if available[id] then
                if suggested_version and versions[id]~=suggested_version and is_cached(id,suggested_version) then
                    versions[id]=suggested_version
                end
                ids[#ids+1]=id
            end
        end
        if available[id] then return id end
    end
    local full_paths={}
    for index,copy in ipairs(copies) do
        full_paths[index]=copy.path
        for position,member in ipairs(copy.proof.order) do
            local id=remember(member:match('^chapter_(.+)$'))
            if index==1 then spine[position]=id or false end
        end
    end
    for uid in pairs(type(book.cached_chapters)=='table' and book.cached_chapters or {}) do remember(uid) end
    local checkpoints,checkpoint_catalog=require('weread.ui.checkpoint_reading').available(
        host,book_id,book,current,available,{
            include_catalog=true,exact_version=exact_version,include_verified_versions=true})
    checkpoints[unavailable_chapter or '']=nil
    for id,checkpoint in pairs(checkpoints) do
        available[id]=true
        versions[id]=checkpoint.verified_version
        ids[#ids+1]=id
    end
    if #ids==0 then return rows,missing_titles,full_paths,verification() end

    local edition, mixed
    local function append(id, title, position)
        if not available[id] then return end
        available[id]=false
        local verified=versions[id] or 0
        if edition and edition~=verified then mixed=true end
        edition=verified
        local checkpoint_title=checkpoints[id] and checkpoints[id].title
        if type(title)~='string' or title=='' then title=checkpoint_title end
        if type(title)~='string' or title=='' then
            missing_titles[#missing_titles+1]=id
            title=T(_('Chapter ID %1'),id)
        end
        rows[#rows + 1] = { chapterUid = id, position = position, title = title, checkpoint = checkpoint_title~=nil or nil,
            verified_version = versions[id],
            cached_path = include_paths and not checkpoint_title and paths[id] or nil }
    end

    local db=host.library_db
    local titles,positions,revision
    -- A dense download is cheaper to project from one sequential catalog read.
    if #ids<=512 and db and db.getChapterTitlePositions then
        titles,positions,revision=db:getChapterTitlePositions(book_id,ids,true)
    end
    local has_catalog=positions~=nil
    if has_catalog then
        local ordered={}
        for id in pairs(positions) do ordered[#ordered+1]=id end
        table.sort(ordered,function(a,b)
            return positions[a]<positions[b] or positions[a]==positions[b] and a<b
        end)
        for _,id in ipairs(ordered) do append(id,titles[id],positions[id]) end
    else
        local catalog
        if db then catalog,revision=db:getChapters(book_id,true) end
        if type(catalog)~='table' or #catalog==0 then
            revision=nil
            catalog=Content.load_catalog_cache(host.client,host.settings,book)
        end
        if type(catalog)~='table' or #catalog==0 then catalog=checkpoint_catalog end
        has_catalog=type(catalog)=='table' and #catalog>0
        for index,chapter in ipairs(has_catalog and catalog or {}) do
            if type(chapter)=='table' then
                local ok,id=pcall(identity.identifier,chapter.chapterUid or chapter.chapterId,true)
                if ok then append(id,chapter.title,index) end
            end
        end
    end

    for position,id in ipairs(spine) do if id then append(id,nil,not has_catalog and position or nil) end end
    local remaining={}
    for _,id in ipairs(ids) do if available[id] then remaining[#remaining+1]=id end end
    table.sort(remaining, function(a,b) return #a < #b or #a == #b and a < b end)
    for _,id in ipairs(remaining) do append(id) end
    return rows,missing_titles,full_paths,verification(),not mixed and revision or nil,edition
end

local function earlier_saved_chapter_rows(host,book,book_id,reader,current)
    local Checkpoint=require('weread.ui.checkpoint_reading')
    local saved=select(3,Checkpoint.available(host,book_id,book,current,nil,{
        previous_version=reader.earlier_version,probe_receipts=true,
    }))
    local catalog=require('weread.lib.cached_catalog_snapshot').navigation(host,book,
        require('weread.ui.cached_chapter_open').stamp,reader.earlier_version)
    local positions={}
    for index,chapter in ipairs(catalog or {}) do positions[chapter.chapterUid]=index end
    local retained=require('weread.ui.retained_chapters').list(book,book_id,host.library_db:accountKey(),
        current,reader.earlier_version)
    local rows={}
    local counts,ordinal={},{}
    for _,copy in ipairs(retained) do
        if copy.uid~=reader.unavailable_chapter then counts[copy.uid]=(counts[copy.uid] or 0)+1 end
    end
    for _copy_index,copy in ipairs(retained) do
        if counts[copy.uid] then
            ordinal[copy.uid]=(ordinal[copy.uid] or 0)+1
            local title=copy.title
            if counts[copy.uid]>1 then title=title..' · '..T(_('Copy %1'),ordinal[copy.uid]) end
            local position=positions[copy.uid]
            rows[#rows+1]={chapterUid=copy.uid,title=title,position=position,order=position or copy.order,
                cached_path=copy.path,retained_stamp=copy.stamp,verified_version=reader.earlier_version}
        end
    end
    for _entry_index,entry in ipairs(saved) do
        if not counts[entry.uid] and entry.uid~=reader.unavailable_chapter then
            local title=entry.title~='' and entry.title or T(_('Chapter ID %1'),entry.uid)
            rows[#rows+1]={chapterUid=entry.uid,title=title,position=positions[entry.uid],
                order=positions[entry.uid],checkpoint=true}
        end
    end
    table.sort(rows,function(a,b)
        if a.order~=b.order then return (a.order or math.huge)<(b.order or math.huge) end
        if a.chapterUid==b.chapterUid then return a.cached_path<b.cached_path end
        return #a.chapterUid<#b.chapterUid or #a.chapterUid==#b.chapterUid and a.chapterUid<b.chapterUid
    end)
    return rows
end

local function nearest_saved_chapter(host,reader,rows,source)
    local hint=reader and reader.adjacent
    if not hint or hint.direction~=-1 and hint.direction~=1 then return end
    local book=source.load_book()
    if not source.adjacent_current(book) then return end
    local Catalog=require('weread.lib.cached_catalog_snapshot')
    local stamp=require('weread.ui.cached_chapter_open').stamp
    -- File fallback adds the loaded chapters to its book argument. Keep
    -- that projection separate from the record used for the freshness check.
    local order_book={}
    for key,value in pairs(book) do order_book[key]=value end
    local catalog=Catalog.navigation(host,order_book,stamp,reader.earlier_version)
    if type(catalog)~='table' or not source.adjacent_current(book) then return end
    local positions={}
    local identifier=require('weread.lib.reader_context').identifier
    for position,chapter in ipairs(catalog) do
        if type(chapter)~='table' then return end
        local ok,uid=pcall(identifier,chapter.chapterUid or chapter.chapterId,true)
        if not ok or positions[uid] then return end
        positions[uid]=position
    end
    local origin=positions[hint.origin]
    if not origin then return end
    local suggested, distance=nil,math.huge
    for index,row in ipairs(rows) do
        local position=positions[row.chapterUid]
        local steps=position and (position-origin)*hint.direction
        if steps and steps>0 and steps<distance and row.verified_version==hint.version then
            suggested,distance=index,steps
        end
    end
    return suggested
end

local function saved_chapter_anchor(host,book_id,reader)
    if not reader or not reader.current_chapter then return end
    local Scope=require('weread.lib.reader_progress_context')
    local viewport=Scope.capture(host)
    if not viewport or reader.file and reader.file~=viewport.file then return end
    local Open=require('weread.ui.cached_chapter_open')
    local snapshot=Open.active_file_stamp(host,viewport.file)
    if not snapshot then return end
    local document=viewport.document
    local uid=tostring(reader.current_chapter)
    local identity=require('weread.lib.book_file_identity').read_document(document,book_id)
    local version=reader.earlier_version or reader.exact_version
    if identity.file_id=='' or version and identity.book_version~=version then return end
    if not require('weread.lib.chapter_cache_claim').document_single(document,book_id,uid,identity) then
        local Chapters=require('weread.lib.reader_progress_chapter')
        if reader.earlier_version or not Chapters.combined_main_flow(document) then return end
        local path=Chapters.combined_viewport_path(viewport)
        local ok,opf=pcall(document.getDocumentFileContent,document,'OEBPS/content.opf')
        if not ok or require('weread.lib.source_dom').chapter_member(opf,path)~='chapter_'..uid then return end
    end
    return {uid=uid,path=viewport.file,stamp=snapshot,current=function()
        return Scope.current(host,viewport) and Open.active_file_stamp(host,viewport.file)==snapshot
    end}
end

local function show_saved_chapter_list(self, source, rows, suggested, revision, edition)
    local reader = source.reader
    local ChapterSearch = require('weread.ui.chapter_search')
    local ChapterOpen = require('weread.ui.cached_chapter_open')
    local filter_titles = ChapterSearch.title_filter(rows,nil,true)
    local Popup = require('weread.ui.shelf_popup')
    local Cleanup = require('weread.ui.book_cache_cleanup')
    local query, menu, entry_type = '', nil, nil
    local page_generation = 0
    local unfiltered_position, matches, counts, full_counts
    local earlier=reader and reader.earlier_version
    local subtitle = reader and reader.subtitle or earlier and _('Reading position is saved for this copy.') or ''
    if not reader then
        for _i,row in ipairs(rows) do
            if row.cached_path then
                subtitle = _('Hold a separately downloaded chapter to remove its copy')
                break
            end
        end
    end
    local Browse = require('weread.lib.saved_chapter_browse')
    local anchor = source.anchor
    if anchor and not anchor.current() then anchor=nil end
    local saved,write_browse,same_catalog = Browse.open(self,source,revision,anchor,edition)
    local restoring,selected_uid,focus_at_selection
    local suggested_chapter = suggested and rows[suggested]
    local unavailable_label = _('Unavailable offline')
    -- Keep chapter titles visible when a page displays only one item.
    local shortcut_width = require('device').screen:scaleBySize(24)
    local function is_current_chapter(row)
        return anchor and row.chapterUid==anchor.uid
            and (not earlier or row.cached_path==anchor.path and row.retained_stamp==anchor.stamp)
    end
    local function current()
        return menu and self._saved_chapter_menu == menu and not menu._shelf_closed and source.current()
    end
    local function items()
        local entries, selected = {}, nil
        local count_titles = not counts and not full_counts
        if count_titles then full_counts = {} end
        local title_counts = counts or full_counts
        -- KOReader's fixed-height Menu reads labels only for the current page.
        entry_type = {__index=function(entry, key)
            local row = entry.chapter
            if key == 'text' then
                local text = ChapterSearch.label(row.title, row.position, title_counts)
                if not row.position and title_counts[row.title] > 1 then
                    text = text .. ' · ' .. T(_('Chapter ID %1'), row.chapterUid)
                end
                if is_current_chapter(row) then text = _('Current chapter') .. ' · ' .. text end
                if row==suggested_chapter and not row.unavailable then
                    local label=reader.adjacent.direction>0 and 'Next saved chapter' or 'Previous saved chapter'
                    text = _(label) .. ' · ' .. text
                end
                return text
            elseif key == 'select_enabled' then
                return not row.unavailable
            elseif key == 'mandatory' then
                if row.unavailable then return unavailable_label end
                if row.checkpoint then return _('Saved text') end
            end
        end}
        for index = 1, (matches and #matches or #rows) do
            local row = rows[matches and matches[index] or index]
            if count_titles then
                full_counts[row.title] = (full_counts[row.title] or 0) + 1
            end
            if not matches and is_current_chapter(row) then selected = index end
            entries[index] = setmetatable({chapter=row, chapter_id=row.chapterUid,shortcut_icon_width=shortcut_width}, entry_type)
        end
        if matches and #matches==0 then
            entries[1]={text=_('No matching chapters.'),select_enabled=false,shortcut_icon_width=shortcut_width}
        end
        return entries,selected
    end
    local function active_chapter(entry)
        if getmetatable(entry) == entry_type and entry.idx and menu.item_table[entry.idx]==entry
            and menu:getPageNumber(entry.idx)==menu.page then return entry.chapter end
    end
    local function browse_position()
        local focus = menu:getFocusItem()
        return {first=menu:getFirstVisibleItemIndex(), focus=focus and focus.entry and focus.idx}
    end
    local function save()
        if not write_browse or restoring or not current() then return end
        local position=Browse.position(menu.item_table,browse_position())
        if selected_uid and position.focus==focus_at_selection then position.focus=selected_uid end
        if query=='' then write_browse(query,position)
        else write_browse(query,unfiltered_position,position) end
    end
    local function rebuild(position, remembered)
        local entries = items()
        if remembered then position=Browse.resolve(entries,remembered) end
        local focus = position and position.focus
        menu.subtitle=query~='' and T(_('Chapter filter: %1'),query) or subtitle
        menu.itemnumber=focus
        menu:switchItemTable(nil,entries,focus or position and position.first,nil,menu.subtitle)
        menu.itemnumber=nil
    end
    local initial_items,initial_index=items()
    local base_index = saved and Browse.resolve(initial_items,saved.base)
    initial_index=suggested or base_index and (base_index.focus or base_index.first) or initial_index
    local title=_(earlier and 'Read saved chapters · Earlier version' or 'Downloaded chapters')
    local empty=_(earlier and 'No verified chapters are available to read offline.' or 'No downloaded chapters found.')
    menu = self:showList(title, initial_items, empty, {
        left_icon='appbar.search', subtitle=subtitle, on_choice=function(entry)
            local chapter = active_chapter(entry)
            if not current() or menu._shelf_popup or not chapter or chapter.unavailable then return end
            restoring=nil
            selected_uid=chapter.chapterUid
            local focus=menu:getFocusItem()
            focus_at_selection=focus and focus.entry and focus.entry.chapter_id
            save()
            ChapterSearch.cancel(self, menu)
            if is_current_chapter(chapter) then
                if anchor.current() then UIManager:close(menu)
                else self:showInfo(_('The downloaded chapter is unavailable or could not be verified.')) end
                return
            end
            local fresh = source.load_book()
            if not current() then return end
            if not fresh then source.missing();return end
            local recommend = chapter==suggested_chapter
            if recommend and not source.adjacent_current(fresh) then source.missing();return end
            local page,generation=menu.page,page_generation
            local function selection_current()
                return current() and menu.page==page and page_generation==generation
                    and active_chapter(entry)==chapter and not menu._shelf_popup
                    and (not recommend or source.adjacent_current(fresh))
            end
            local function unavailable(reason)
                if not selection_current() then return false end
                -- A changed file invalidates this attempt, so the reader can recheck it.
                if reason~='changed' then
                    chapter.unavailable = true
                    ChapterSearch.mark_unavailable(menu, entry)
                end
                self:showInfo(_('The downloaded chapter is unavailable or could not be verified.'))
                return false
            end
            if earlier then
                if chapter.retained_stamp then
                    return require('weread.ui.retained_chapters').open(self,source.book_id,{
                        uid=chapter.chapterUid,version=earlier,path=chapter.cached_path,stamp=chapter.retained_stamp,
                    },selection_current,{owner=menu,on_unavailable=unavailable,load_book=source.load_book})
                end
                return require('weread.ui.checkpoint_reading').open_earlier(self,fresh,chapter.chapterUid,earlier,selection_current,{
                    owner=menu,on_unavailable=unavailable,
                })
            end
            self:openChapter(fresh, chapter, nil, {
                cached_only = true,
                from_saved_chapter_picker = true,
                exact_version = recommend and reader.adjacent.version or reader and reader.exact_version,
                background = true,
                owner = menu,
                is_current = selection_current,
                on_cache_miss = unavailable,
                on_cache_invalid = unavailable,
            })
        end,
    })
    if not menu then return end
    self._saved_chapter_menu = menu
    if initial_index then ChapterSearch.focus_entry(menu,initial_index) end
    menu._save_browse=save
    local on_goto_page=menu.onGotoPage
    menu.onGotoPage=function(widget,page,...)
        local changed=widget.page~=page
        if changed then
            if restoring then ChapterSearch.cancel(self,menu);restoring=nil end
            selected_uid=nil
            page_generation=page_generation+1
            ChapterOpen.cancel(self,widget)
        end
        local result=on_goto_page(widget,page,...)
        if changed then save() end
        return result
    end
    menu.onMenuHold = function(_menu, entry)
        if reader then return true end
        local chapter = active_chapter(entry)
        if not current() or not chapter then return true end
        ChapterSearch.cancel(self, menu)
        if chapter.checkpoint then
            self:showInfo(_('This chapter is saved in an unfinished download.'))
            return true
        end
        local path = chapter.cached_path
        if not path or not file_exists(path) then
            self:showInfo(_('No separate chapter download could be verified.'))
            return true
        end
        Cleanup.show(self, {source.book_id}, entry.text, function()
            local fresh = ReadAccess.load_cached_book(self.settings, source.book_id)
            UIManager:close(menu)
            UIManager:close(source.detail)
            if fresh then self:showBookMenu(fresh) end
        end, {path=path, chapter_uid=chapter.chapterUid})
        return true
    end
    menu.onLeftButtonTap = function()
        if restoring then ChapterSearch.cancel(self,menu);restoring=nil end
        ChapterSearch.prompt(self, menu, query, current, filter_titles, function(value, indices, title_counts)
            if query=='' then unfiltered_position=Browse.position(menu.item_table,browse_position()) end
            selected_uid=nil
            query, matches, counts = value, indices, title_counts
            -- On clear, resolve against the full catalog, not the old filtered rows.
            local base=query=='' and unfiltered_position
            rebuild(nil,base)
            if query=='' then unfiltered_position=nil end
            save()
        end,#rows,function(index)
            page_generation=page_generation+1
            ChapterOpen.cancel(self,menu)
            selected_uid=nil
            if matches then
                query,matches,counts,unfiltered_position='',nil,nil,nil
                rebuild({focus=index})
            else
                ChapterSearch.focus_entry(menu,index)
            end
            save()
        end)
        return true
    end
    if saved and saved.query~='' then
        unfiltered_position=saved.base
        restoring=true
        ChapterSearch.submit(self,menu,saved.query,current,filter_titles,function(value,indices,title_counts)
            if same_catalog() then
                query,matches,counts=value,indices,title_counts
                rebuild(nil,saved.filtered)
            end
            restoring=nil
        end)
    end
    local on_close = menu.onCloseWidget
    menu.onCloseWidget = function(widget,...)
        save()
        ChapterSearch.cancel(self, widget)
        ChapterOpen.cancel(self,widget)
        if self._saved_chapter_menu == widget then self._saved_chapter_menu = nil end
        local cleanup = self.book_cache_cleanup_job
        if cleanup and cleanup.owner.saved_chapters == widget then Cleanup.cancel(self) end
        widget._shelf_closed = true
        Popup.close(widget)
        if on_close then return on_close(widget,...) end
    end
end

function M:cancelSavedChapterLoad()
    local job = self._saved_chapter_load
    if not job then return end
    self._saved_chapter_load = nil
    UIManager:unschedule(job.notice)
    job.worker:cancel()
    if job.busy and self.busy_message == job.busy then self:closeBusy() end
end

function M:showSavedChapters(book_id, detail, reader, on_empty)
    if not reader and self._book_detail_view ~= detail then return end
    local page_current = reader and reader.is_current
        or require('weread.ui.page_scope').capture(self, detail, '_book_detail_view')
    local source = {book_id=book_id,detail=detail,reader=reader,
        current=function() return not self._weread_suspended and page_current() end,
        load_book=reader and reader.load_book or function()
            local load_saved=detail and detail._download_book_record
            local book,conflict
            if load_saved then book,conflict=load_saved()
            else book,conflict=ReadAccess.load_cached_book(self.settings,book_id) end
            if not book and not conflict then
                local fallback={book_id=book_id}
                if require('weread.ui.checkpoint_reading').has_plan(self,fallback) then return fallback end
            end
            return book
        end,
        missing=reader and reader.on_book_changed or function()
            self:showInfo(_('No downloaded chapters found.'))
        end,
    }
    local function request_current()
        return source.current() and (not reader or not reader.is_load_current or reader.is_load_current())
    end
    if not request_current() then return end
    if reader and reader.adjacent then
        local Catalog=require('weread.lib.cached_catalog_snapshot')
        local stamp=require('weread.ui.cached_chapter_open').stamp
        source.adjacent_current=function(book)
            return book and Catalog.current(self,book,reader.adjacent.catalog,stamp) or false
        end
    end
    source.anchor=saved_chapter_anchor(self,book_id,reader)
    self:cancelSavedChapterLoad()
    if self._saved_chapter_menu then UIManager:close(self._saved_chapter_menu) end
    local ok,worker = pcall(function()
        return require('weread.lib.memory_worker'):new{scheduler=UIManager,fast_start=true}
    end)
    local function failed()
        self:showInfo(_('Could not load downloaded chapters.'))
    end
    if not ok or not worker then failed();return end
    local job={worker=worker}
    self._saved_chapter_load=job
    job.notice=function()
        if self._saved_chapter_load~=job then return end
        if not request_current() then self:cancelSavedChapterLoad();return end
        if self.busy_message then return end
        self:showBusy(_('Loading downloaded chapters…\nTap or press a key to cancel.'),function()
            if self._saved_chapter_load==job then self:cancelSavedChapterLoad() end
        end)
        job.busy=self.busy_message
    end
    UIManager:scheduleIn(.35,job.notice)
    local function scan()
        local book=source.load_book()
        if not book then return {missing=true} end
        local rows,verification,revision,edition
        if reader and reader.earlier_version then
            rows=earlier_saved_chapter_rows(self,book,book_id,reader,request_current)
        else
            local missing_titles,full_paths
            rows,missing_titles,full_paths,verification,revision,edition=saved_chapter_rows(self,book,book_id,
                reader and reader.unavailable_chapter,request_current,not reader,reader and reader.exact_version,
                reader and reader.adjacent and reader.adjacent.version)
            if #missing_titles>0 then
                local loaded,titles=pcall(require('weread.lib.chapter_cache_claim').saved_titles,
                    book,full_paths,missing_titles,source.current)
                if loaded and type(titles)=='table' then
                    for _,row in ipairs(rows) do row.title=titles[row.chapterUid] or row.title end
                end
            end
        end
        local suggested=nearest_saved_chapter(self,reader,rows,source)
        return {rows=rows,verification=verification,suggested=suggested,revision=revision,edition=edition}
    end
    local transfer=require('weread.lib.saved_chapter_transfer')
    local receive,finish=transfer.reader()
    local function complete(success)
        if self._saved_chapter_load~=job then return end
        self:cancelSavedChapterLoad()
        if not request_current() then return end
        local result=finish(success)
        if result and result.verification then
            local checked=require('weread.lib.combined_chapter_health').accept(result.verification,
                require('weread.ui.cached_chapter_open').stamp)
            if checked then self._combined_chapter_health=checked end
        end
        if not result then failed()
        elseif on_empty and (result.missing or #result.rows==0) then on_empty()
        elseif result.missing then source.missing()
        else
            local suggested=result.suggested
            if suggested and not source.adjacent_current(source.load_book()) then suggested=nil end
            if request_current() then show_saved_chapter_list(self,source,result.rows,suggested,result.revision,result.edition) end
        end
    end
    local called,started=pcall(worker.start_stream,worker,function(send)
        transfer.write(scan(),send)
    end,receive,complete)
    if not called or not started then complete(false) end
end

function M:showChapterList(book, on_close, on_unavailable)
    local ChapterListView = require("weread.ui.chapter_list_view")
    local ChapterSearch = require("weread.ui.chapter_search")
    local Popup = require("weread.ui.shelf_popup")
    local DownloadStatus = require('weread.ui.catalog_download_status')
    local native_uid = require('weread.lib.native_position_protocol').id
    local cached_label, text_label, eink_label = _('Cached'), _('Saved text'), _('E-Ink saved')
    local search = ""
    local unfiltered_position
    local function reloadBookCache()
        if not self.settings then return end
        local book_id = book.book_id or book.bookId
        local latest = book_id and ReadAccess.load_cached_book(self.settings,book_id)
        if type(latest) ~= "table" then return end
        for field in pairs(local_cache_fields) do
            book[field] = latest[field]
        end
    end
    local function project(chapters,saved_text)
        reloadBookCache()
        local rows = {}
        for index, chapter in ipairs(chapters) do
            local chapter_uid = chapter.chapterUid or chapter.chapterId
            local status = saved_text and saved_text[chapter_uid] and text_label
                or T(_("%1 words"), tostring(chapter.wordCount or 0))
            rows[#rows + 1] = {
                title = chapter.title or T(_("Chapter %1"), tostring(chapter_uid)),
                status = status,
                base_status = status,
                source = chapter,
                catalog_index = index,
            }
        end
        return {rows = rows, filter = ChapterSearch.title_filter(rows), layout = {fixed_width=true}, recovered = saved_text~=nil,
            scan_standard=scan_chapter_downloads(self,book,chapters)}
    end
    local function showCatalog(chapters, old_view, catalog, position)
        if old_view and (self._chapter_list_view ~= old_view or old_view._catalog_closed) then return end
        catalog = catalog or project(chapters)
        local rows, matches, counts = catalog.rows, catalog.matches, catalog.counts
        local visible = rows
        if matches then
            visible = {}
            for _, index in ipairs(matches) do
                local row = rows[index]
                local title = ChapterSearch.label(row.title, index, counts)
                visible[#visible + 1] = title == row.title and row or {
                    title = title, status = row.status, source = row.source, catalog_index = index, numbered = true,
                }
            end
        end
        if old_view then
            UIManager:close(old_view)
        end
        local view
        local function current() return view and self._chapter_list_view == view and not view._catalog_closed end
        local function mark_cached(changed)
            if not next(changed) then return end
            -- Keep the catalog current even if a search replaces the view
            -- while it is still measuring the status labels.
            for _i,row in ipairs(rows) do
                local label=changed[row.source]
                if label and row.status~=label then
                    ChapterListView.invalidate_width(catalog.layout,row.catalog_index)
                    row.status=label
                end
            end
            local function complete(updated)
                if not updated and current() then return showCatalog(chapters,view,catalog,view:browsingPosition()) end
            end
            local updated=view:updateChapterStatuses(changed,complete)
            if updated~=nil then return complete(updated) end
        end
        local function mark_downloaded()
            if not current() then return end
            reloadBookCache()
            catalog.scan_standard=scan_chapter_downloads(self,book,chapters)
            catalog.status_checked=false
            DownloadStatus.cancel(self,view)
            view._refresh_download_status()
        end
        local function mark_downloads(flags,ids)
            if not current() then return end
            catalog.status_checked=true
            local changed={}
            for index,row in ipairs(rows) do
                local chapter=row.source
                local label=row.base_status
                if flags and flags:sub(index,index)=='1' then label=cached_label
                elseif label~=text_label and ids[native_uid(chapter.chapterUid or chapter.chapterId)] then label=eink_label end
                if row.status~=label then changed[chapter]=label end
            end
            mark_cached(changed)
        end
        view = ChapterListView.show({
            title = book.title or _("Chapter list"),
            chapters = visible,
            chapter_layout = catalog.layout,
            subtitle = counts and T(_("Chapter filter: %1"), search)
                or catalog.recovered and _("Chapter list from saved download") or nil,
            empty_text = #visible == 0 and _(counts and "No matching chapters." or "No chapters.") or nil,
            browsing_position = position,
        }, {
            on_refresh = self:safeCallback(_("Refresh chapter list"), function()
                if not current() then return end
                if not NetworkLink.available(self) then self:showOffline(_('Refresh chapter list'));return end
                ChapterSearch.cancel(self, view)
                self:loadChapters(book, function(refreshed_chapters)
                    if not current() then return end
                    local refreshed = project(refreshed_chapters)
                    ChapterSearch.submit(self, view, search, current, refreshed.filter, function(_query, indices, title_counts)
                        unfiltered_position = nil
                        refreshed.matches, refreshed.counts = indices, title_counts
                        showCatalog(refreshed_chapters, view, refreshed)
                        self:showTransientInfo(T(_("Chapter list refreshed: %1 chapters"),
                            tostring(#refreshed_chapters)), 2)
                    end)
                end, true, false, current)
            end),
            on_select_download = not catalog.recovered and self:safeCallback(_("Select chapters to download"), function()
                ChapterSearch.cancel(self, view)
                self:showChapterDownloadSelection(book, chapters, mark_downloaded)
            end) or nil,
            on_search = self:safeCallback(_("Find chapter"), function()
                ChapterSearch.prompt(self, view, search, current, catalog.filter, function(query, indices, title_counts)
                    if search == "" then unfiltered_position = view:browsingPosition() end
                    search = query
                    catalog.matches, catalog.counts = indices, title_counts
                    local position_to_restore = query == "" and unfiltered_position or nil
                    if query == "" then unfiltered_position = nil end
                    showCatalog(chapters, view, catalog, position_to_restore)
                end, #rows, function(index)
                    local full_view = view
                    if search ~= "" then
                        search, unfiltered_position = "", nil
                        catalog.matches, catalog.counts = nil, nil
                        full_view = showCatalog(chapters, view, catalog)
                    end
                    if full_view then full_view:focusChapter(index) end
                end)
            end),
            on_select = function(chapter)
                if not current() then return end
                ChapterSearch.cancel(self, view)
                local direct=package.loaded['weread.ui.native_direct_reading']
                if direct then direct.cancel(self,view) end
                local cached_only=catalog.recovered or not NetworkLink.available(self)
                local uid=native_uid(chapter.chapterUid or chapter.chapterId)
                local id=native_uid(book.book_id or book.bookId)
                local scope=not cached_only and uid and id and self.settings.get_auth_scope and self.settings:get_auth_scope()
                local has_eink=scope and require('weread.lib.native_direct_cache').book_directory(self.settings,scope.vid,id)
                local check_workspace=cached_only or has_eink or require('weread.ui.checkpoint_reading').has_plan(self,book)
                local tested_eink=false
                local function try_saved_eink(on_missing,offer_download)
                    if not current() or tested_eink or not uid then return false end
                    tested_eink=true
                    return require('weread.ui.native_direct_reading').start(self,book,view,{
                        cached=true,saved_chapter_uid=uid,on_saved_unavailable=on_missing,
                        offer_standard_download=offer_download,
                    })
                end
                local function unavailable(reason)
                    local function show_notice()
                        if not current() then return end
                        self:showInfo(_(reason=='rate_limited' and 'WeRead is limiting requests. Please try again later.'
                            or reason==true and 'The downloaded chapter is unavailable or could not be verified.'
                            or catalog.recovered and NetworkLink.available(self) and 'Refresh the chapter list to download this chapter.'
                            or 'This chapter is not saved on this device. Connect to download it.'))
                    end
                    if not current() then return end
                    if not try_saved_eink(show_notice) then show_notice() end
                end
                self:openChapter(book, chapter, function(_, refresh_catalog)
                    UIManager:scheduleIn(0.1, function()
                        refresh_catalog(mark_downloaded)
                    end)
                end,{background=true,owner=view,is_current=current,cached_only=cached_only,skip_checkpoint=not check_workspace,
                    try_cached_alternative=has_eink and function(on_miss) return try_saved_eink(on_miss,true) end,
                    on_cache_miss=unavailable,on_network_unavailable=unavailable,
                    on_cache_invalid=function() return unavailable(true) end})
            end,
            on_close = function()
                require('weread.ui.catalog_request').cancel(self,view)
                if self._chapter_list_view ~= view then return end
                self._chapter_list_view = nil
                if on_close then on_close() end
            end,
        })
        self._chapter_list_view = view
        local on_close_widget=view.onCloseWidget
        view.onCloseWidget=function(widget,...)
            ChapterSearch.cancel(self, widget)
            widget._catalog_closed=true
            widget._shelf_closed=true
            local chapter_open=package.loaded['weread.ui.cached_chapter_open']
            if chapter_open then chapter_open.cancel(self,widget) end
            local direct=package.loaded['weread.ui.native_direct_reading']
            if direct then direct.cancel(self,widget) end
            DownloadStatus.cancel(self,widget)
            Popup.close(widget)
            require('weread.ui.catalog_request').cancel(self,widget)
            require('weread.ui.download_recovery').cancel(self,false,widget)
            if on_close_widget then return on_close_widget(widget,...) end
        end
        view._refresh_download_status=function()
            local pending=self._catalog_download_status
            if current() and not catalog.status_checked and (not pending or pending.view~=view) then
                local id=ShelfSnapshot.persisted_id(book)
                if id and not DownloadStatus.start(self,view,id,#rows,catalog.scan_standard,mark_downloads)
                    and not catalog.scan_standard then mark_downloads(nil,{}) end
            end
        end
        view._refresh_download_status()
        return view
    end
    self:loadChapters(book, function(chapters,_,saved_text)
        showCatalog(chapters,nil,saved_text and project(chapters,saved_text))
    end, false, true, nil, on_unavailable)
end

function M:showChapterDownloadSelection(book, chapters, on_downloaded)
    local ChapterSearch = require("weread.ui.chapter_search")
    local Popup = require("weread.ui.shelf_popup")
    local DownloadStatus = require('weread.ui.catalog_download_status')
    local version = require('weread.lib.book_file_identity').version(book.bookVersion)
    local selected, selected_count = {}, 0
    local selection_revision=0
    local menu, current_items
    local search = ""
    local unfiltered_position
    local selecting_range, range_start
    local chapter_view=self._chapter_list_view
    local flags
    local page_current=require('weread.ui.page_scope').capture(self,self.shelf_view)
    local function current()
        return menu and self._chapter_download_selection==menu and not menu._weread_closed
            and not self._weread_suspended and page_current()
            and (not chapter_view or self._chapter_list_view == chapter_view and not chapter_view._catalog_closed)
    end
    local function selectedChapters()
        local result = {}
        for _i, chapter in ipairs(chapters) do
            local uid = tostring(chapter.chapterUid or chapter.chapterId or _i)
            if selected[uid] then
                result[#result + 1] = chapter
            end
        end
        return result
    end
    local function cancelQueueCheck(widget)
        local chapter_open=package.loaded['weread.ui.cached_chapter_open']
        if chapter_open then chapter_open.cancel(self,widget) end
    end
    local function selectChapter(uid, checked)
        if checked == (selected[uid] == true) then return end
        selected[uid] = checked or nil
        selected_count = selected_count + (checked and 1 or -1)
        selection_revision=selection_revision+1
        return true
    end

    local perpage = list_items_per_page()
    local rows = {}
    for index, chapter in ipairs(chapters) do
        local uid = tostring(chapter.chapterUid or chapter.chapterId or index)
        rows[index] = { uid = uid, title = chapter.title or T(_("Chapter %1"), uid) }
    end
    local filter_titles = ChapterSearch.title_filter(rows)
    local matches, counts
    -- KOReader reads these properties when constructing visible items.
    local chapter_entry = { __index = function(item, key)
        if key == "text" or key == "mandatory" then
            local row = rows[item.chapter_index]
            local checked = selected[row.uid]
            if key == "text" then return (checked and "[✓] " or "[  ] ") .. item.label end
            if item.chapter_index == range_start then return _("Range start") end
            if checked then return _("Selected") end
            return flags and flags:sub(item.chapter_index,item.chapter_index)=='1' and _("Cached")
                or T(_("%1 words"), tostring(chapters[item.chapter_index].wordCount or 0))
        end
    end }
    local download_entry = { __index = function(_item, key)
        if key == "text" then
            if range_start then return T(_("Choose the last chapter (start: %1)"), range_start) end
            if selecting_range then return _("Choose the first chapter to download") end
            if not NetworkLink.available(self) then
                return T(_("Save selected chapters for later (%1)"), tostring(selected_count))
            end
            return T(_("[Download] Selected chapters (%1)"), tostring(selected_count))
        end
        if key == "select_enabled" then return not selecting_range and selected_count > 0 end
    end }
    local selection_entry = { __index = function(item, key)
        if key ~= "text" then return end
        if selecting_range then return _("Cancel range") end
        return item.matches and _("Matching chapters…") or _("Select range")
    end }
    local function update_visible_items()
        if require("weread.ui.chapter_download_rows").update(menu) then return end
        local focused = menu.getFocusItem and menu:getFocusItem()
        local position
        for index, widget in ipairs(menu.item_group or {}) do
            if widget == focused then position = index; break end
        end
        menu:updateItems(position, not menu.items_max_lines)
    end
    local function setRangeMode(active)
        selecting_range, range_start = active, nil
        update_visible_items()
    end
    local function chooseChapter(index)
        if not selecting_range then
            local uid = rows[index].uid
            selectChapter(uid, not selected[uid])
        elseif not range_start then
            range_start = index
        else
            for number = math.min(range_start, index), math.max(range_start, index) do
                selectChapter(rows[number].uid, true)
            end
            setRangeMode(false)
            return
        end
        update_visible_items()
    end
    local function download()
        local targets = selectedChapters()
        if #targets == 0 then return end
        if not NetworkLink.available(self) then
            local action=_('Save download task')
            local confirmation
            local page,items,revision=menu.page,menu.item_table,selection_revision
            local function selection_current()
                return current() and menu.page==page and menu.item_table==items and selection_revision==revision
            end
            local function finished(result)
                if not selection_current() or menu._shelf_popup then return end
                if result=='queued' then
                    UIManager:close(menu)
                    self:showInfo(_('Download task saved. Continue it from Unfinished downloads when connected.'))
                elseif result=='already_queued' then
                    self:showInfo(_('This task is already in Unfinished downloads.'))
                elseif result=='retained' then
                    self:showInfo(_('This task is already in Saved partial downloads.'))
                else
                    self:showInfo(_('Could not save the download task. Check the saved catalog or unfinished downloads.'))
                end
            end
            confirmation=ConfirmBox:new{
                text=T(_('Save %1 selected chapters as a download task? Continue it from Unfinished downloads when connected.'),#targets),
                ok_text=action,cancel_text=_('Cancel'),keep_dialog_open=true,
                ok_callback=self:safeCallback(action,function()
                    if not selection_current() or not Popup.current(menu,confirmation) then return end
                    Popup.close(menu)
                    return require('weread.ui.download_recovery').queueSelection(self,book,targets,chapters,version,menu,
                        function() return selection_current() and not menu._shelf_popup end,finished)
                end),
                cancel_callback=function() if Popup.current(menu,confirmation) then Popup.close(menu) end end,
            }
            Popup.show(menu,confirmation)
            return
        end
        self:confirmAndDownloadChapters(book, targets, "chapters", {
            separate_chapters = true,
            download_catalog = chapters,
            recovery_owner = menu,
            recovery_parent_owner = chapter_view,
            recovery_current = current,
            on_complete = function(ok)
                if not ok then return end
                UIManager:scheduleIn(0.1, function()
                    if not current() then return end
                    UIManager:close(menu)
                    if on_downloaded then on_downloaded(targets) end
                end)
            end,
        })
    end
    local function chooseMatching(matched, items)
        if items ~= current_items or not current() or menu._shelf_popup then return end
        local dialog
        local function action(callback)
            return function()
                UIManager:nextTick(function()
                    if items ~= current_items or not current() or not Popup.current(menu, dialog) then return end
                    Popup.close(menu)
                    if callback then callback() end
                end)
            end
        end
        local function selectMatching(checked)
            local changed
            for _, index in ipairs(matched) do
                if selectChapter(rows[index].uid, checked) then changed = true end
            end
            if changed then update_visible_items() end
        end
        dialog = require('ui/widget/buttondialog'):new{
            title = _("Matching chapters"), buttons = {
                {{text = _("Select matching chapters"), callback = action(function() selectMatching(true) end)}},
                {{text = _("Deselect matching chapters"), callback = action(function() selectMatching(false) end)}},
                {{text = _("Select range"), callback = action(function() setRangeMode(true) end)}},
                {{text = _("Cancel"), callback = action()}},
            },
        }
        Popup.show(menu, dialog)
    end
    local choose = self:safeCallback(_("Select chapters to download"), function(item)
        if type(item) ~= "table" or current_items[item.idx] ~= item or not current() or menu._shelf_popup then return end
        cancelQueueCheck(menu)
        ChapterSearch.cancel(self, menu)
        if item.download then
            if not selecting_range then download() end
        elseif item.selection_options then
            if selecting_range then setRangeMode(false)
            elseif item.matches then chooseMatching(item.matches, current_items)
            else setRangeMode(true) end
        elseif item.chapter_index then
            chooseChapter(item.chapter_index)
        end
    end)
    local action_rows = #rows > 1 and 2 or 1
    local chapters_per_page = math.max(1, perpage - action_rows)
    local function buildItems()
        local items = {}
        current_items = items
        local function appendActions()
            items[#items + 1] = setmetatable({
                idx = #items + 1, download = true, bold = true, separator = true,
            }, download_entry)
            if action_rows == 2 then
                items[#items + 1] = setmetatable({
                    idx = #items + 1, selection_options = true, separator = true,
                    matches = matches and #matches > 1 and matches or nil,
                }, selection_entry)
            end
        end
        for number = 1, (matches and #matches or #rows) do
            if (number - 1) % chapters_per_page == 0 then appendActions() end
            local chapter_index = matches and matches[number] or number
            local row = rows[chapter_index]
            local label = ChapterSearch.label(row.title, chapter_index, counts)
            items[#items + 1] = setmetatable({
                idx = #items + 1, chapter_index = chapter_index, label = label,
            }, chapter_entry)
        end
        if matches and #matches == 0 then
            appendActions()
            items[#items + 1] = { text = _("No matching chapters."), select_enabled = false }
        end
        return items
    end
    menu = self:showList(_("Select chapters to download"), buildItems(),
        _("No chapters."), { items_per_page = perpage, left_icon = "appbar.search", subtitle = "", on_choice = choose })
    if menu then
        local old_menu=self._chapter_download_selection
        self._chapter_download_selection=menu
        if old_menu then UIManager:close(old_menu) end
        if chapter_view then DownloadStatus.cancel(self,chapter_view) end
        local id=ShelfSnapshot.persisted_id(book)
        local scan=scan_chapter_downloads(self,book,chapters)
        menu._refresh_download_status=function()
            local job=self._catalog_download_status
            if not flags and scan and id and current() and (not job or job.view~=menu) then
                return DownloadStatus.start(self,menu,id,#chapters,scan,function(result)
                    flags=result
                    update_visible_items()
                end,current)
            end
        end
        if menu.onGotoPage then
            local goto_page=menu.onGotoPage
            menu.onGotoPage=function(widget,page,...)
                if page~=widget.page then cancelQueueCheck(widget) end
                return goto_page(widget,page,...)
            end
        end
        menu.onLeftButtonTap = function()
            cancelQueueCheck(menu)
            ChapterSearch.prompt(self, menu, search, current, filter_titles, function(query, indices, title_counts)
                if search == "" then
                    local focus = menu:getFocusItem()
                    unfiltered_position = { first = menu:getFirstVisibleItemIndex(),
                        focus = focus and focus.entry and focus.idx }
                end
                search = query
                matches, counts = indices, title_counts
                menu.subtitle = search ~= "" and T(_("Chapter filter: %1"), search) or ""
                local position = search == "" and unfiltered_position or nil
                if position then unfiltered_position = nil end
                menu.itemnumber = position and position.focus
                menu:switchItemTable(nil, buildItems(), position and (position.focus or position.first), nil, menu.subtitle)
                menu.itemnumber = nil
            end, #rows, function(index)
                -- Each page starts with actions before its chapter rows.
                local pages = 1 + math.floor((index - 1) / chapters_per_page)
                local target = index + pages * action_rows
                if matches then
                    search, matches, counts, unfiltered_position = "", nil, nil, nil
                    menu.subtitle, menu.itemnumber = "", target
                    menu:switchItemTable(nil, buildItems(), target, nil, menu.subtitle)
                    menu.itemnumber = nil
                else
                    ChapterSearch.focus_entry(menu, target)
                end
            end)
            return true
        end
        local on_close_widget=menu.onCloseWidget
        menu.onCloseWidget=function(widget,...)
            ChapterSearch.cancel(self, widget)
            widget._weread_closed=true
            cancelQueueCheck(widget)
            DownloadStatus.cancel(self,widget)
            if self._chapter_download_selection==widget then self._chapter_download_selection=nil end
            Popup.close(widget)
            require('weread.ui.download_recovery').cancel(self,false,widget)
            if not self._chapter_download_selection and self._chapter_list_view==chapter_view
                and chapter_view and chapter_view._refresh_download_status then chapter_view._refresh_download_status() end
            if on_close_widget then return on_close_widget(widget,...) end
        end
        menu._refresh_download_status()
    end
end

function M:openFile(path, after_open_callback, resume_book, resume_current, resume_options)
    if not path or path == "" then
        self:showInfo(_("No cached file."))
        return
    end
    if self._read_resume_token then require('weread.ui.read_resume').cancel(self) end
    local function dispatch(callback)
        local guard=resume_options and resume_options.dispatch_guard
        if guard and not guard(false) then return false end
        self:closeWeReadUI(resume_options and resume_options.keep_book_search)
        if guard and not guard(true) then return false end
        if self.ui.document then self.ui:switchDocument(path,nil,callback)
        else self.ui:openFile(path,nil,nil,nil,callback) end
    end
    if resume_book and not after_open_callback then
        return require('weread.ui.read_resume').open(self,path,resume_book,dispatch,resume_current,resume_options)
    end
    return dispatch(after_open_callback)
end

function M:openCachedBook(book)
    self:openFile(self:getFullBookCachePath(book),nil,book)
end

local unreadable_epub_message = 'The downloaded EPUB is unreadable. The file and your reading position are kept.'

-- Read offline from the best available cache. A complete EPUB wins. Otherwise
-- choose the cached chapter nearest to the last known chapter/progress, with a
-- slight preference for the preceding chapter when distances are equal.
local function resolve_cached_read(host,book,options,stamp)
    local claim_cache={}
    local damaged, checked, checked_bodies = false, {}, {}
    local stamps={}
    local function remember(path)
        if stamp and type(path)=='string' and stamps[path]==nil then stamps[path]=stamp(path) or false end
    end
    local function readable(path, known_present)
        if type(path) ~= 'string' then return false end
        if checked[path] == nil then
            checked[path] = false
            if known_present or file_exists(path) then
                remember(path)
                checked[path] = cached_epub_readable(path)
                damaged = damaged or not checked[path]
            end
        end
        return checked[path]
    end
    -- Shared legacy full-book claims can inspect the archive before readable().
    remember(book.cached_full_book)
    remember(book.cached_file)
    local full_path = host:getFullBookCachePath(book,readable,claim_cache)
    local full_paths=combined_cache_paths(book,full_path)
    local cached_chapters=book.cached_chapters
    local book_id = book.book_id or book.bookId
    -- A confirmation permits falling back from only the chapter it showed.
    local confirmed_missing_uid=options and options.confirmed_missing_uid
    local claims=require('weread.lib.chapter_cache_claim')
    local Reading=require('weread.ui.book_reading')
    local resume_target,resume_catalog,resume_idx
    local unverified_mapping=false
    local function body_readable(path,uid,proof,chapter_only)
        local chapters=checked_bodies[path]
        if not chapters then chapters={};checked_bodies[path]=chapters end
        local key=tostring(uid)
        if chapters[key]==nil then
            chapters[key]=cached_chapter_readable(book,path,uid,claim_cache,proof)
            if not chapters[key] then
                -- Reopening this file would use its saved reader position,
                -- even if a different mapped chapter in it is readable.
                if not chapter_only then checked[path]=false end
                damaged=true
            end
        end
        return chapters[key]
    end
    local function usable(uid,path,skip_probe)
        if checked[path]==false or not file_exists(path) then return false end
        remember(path)
        local _,alternate=ReadAccess.cached_chapter_candidates(cached_chapters,uid)
        local conflicting=alternate~=nil
        local valid=claims.usable(book,path,uid,claim_cache,conflicting)
        if not valid and (conflicting or claims.shared(book,path,claim_cache)) then unverified_mapping=true end
        return valid and (skip_probe or readable(path,true) and body_readable(path,uid))
    end
    local function unavailable()
        if unverified_mapping then return {reason='ambiguous_cache'} end
        if damaged then return {reason='damaged_cache'} end
        return {}
    end
    local function selected(path,uid)
        local result={path=path,stamp=stamps[path],resume_catalog=resume_catalog,resume_idx=resume_idx}
        if stamp and uid then
            result.repair_candidate=require('weread.ui.checkpoint_reading').illustration_repair_candidate(host,book,uid,path)
            if result.repair_candidate then
                result.uid=uid
                if uid~=resume_target then result.resume_idx=nil end
            end
        end
        return result
    end
    local function selected_combined(path,uid,proof)
        local result=selected(path)
        result.combined_resume={uid=uid,proof={opf_hash=proof.opf_hash,file_id=proof.file_id}}
        return result
    end
    local function mapped_selection(path,uid)
        local proof=claims.combined(book,path,claim_cache)
        if not proof then return selected(path,uid) end
        if proof.items['chapter_'..uid] then return selected_combined(path,uid,proof) end
    end
    local function mapped_copy(uid)
        for _,path in ipairs({ReadAccess.cached_chapter_candidates(cached_chapters,uid)}) do
            if path~=full_path and usable(uid,path) then
                local copy=mapped_selection(path,uid)
                if copy then return copy end
            end
        end
    end
    local cloud_hint=type(book_id)=='string' and book_id:sub(1,3)=='CB_' and book.cb_cloud_view_resume
    local hint=cloud_hint or book.unindexed_resume
    local account=host.library_db and host.library_db.accountKey and host.library_db:accountKey()
    if account==nil and host.progress_sync and host.progress_sync._account_key then account=host.progress_sync:_account_key() end
    local function exact_uid(catalog,load_catalog)
        if not stamp then return Reading.resume_uid(catalog,book,account,load_catalog) end
        resume_target,resume_catalog,resume_idx=require('weread.ui.checkpoint_reading').resume_uid(host,book,account,stamp)
        return resume_target
    end
    local function missing(uid)
        return {reason='resume_not_cached',uid=uid,resume_catalog=resume_catalog,resume_idx=resume_idx}
    end
    local Hint=require('weread.lib.unindexed_resume')
    if cloud_hint and (type(cloud_hint)~='table' or cloud_hint.schema~=1
        or not host.settings or not Hint.valid(cloud_hint,tostring(book_id),account,host.settings:get('auth_epoch',0))) then
        cloud_hint=nil;hint=book.unindexed_resume
    end
    local hint_valid=not (options and options.skip_unindexed_resume) and hint and host.settings
        and Hint.valid(hint,tostring(book_id),account,host.settings:get('auth_epoch',0))
    local confirmed_hint_uid
    if hint_valid then
        -- Catalog changes affect sync. KOReader's saved page belongs to the verified file.
        local mapped,alternate=ReadAccess.cached_chapter_candidates(cached_chapters,hint.chapter_uid)
        local paths,seen={},{}
        local function add(path,verify_combined)
            if not path or seen[path] then return end
            seen[path]=true
            if readable(path) then
                local proof=claims.combined(book,path,claim_cache)
                if (not verify_combined or proof) and (not proof or proof.items['chapter_'..hint.chapter_uid])
                    and body_readable(path,hint.chapter_uid,proof,proof~=nil) then
                    paths[#paths+1]=selected(path)
                end
            end
        end
        add(mapped)
        add(alternate)
        for _,path in ipairs(full_paths) do add(path,path~=full_path) end
        if #paths>0 then
            return {hint_field=cloud_hint and 'cb_cloud_view_resume' or 'unindexed_resume',copies=paths}
        end
        if options and options.prefer_exact then
            if hint.chapter_uid~=confirmed_missing_uid then return missing(hint.chapter_uid) end
            -- Consent belongs to the local-only page that could not be opened.
            confirmed_hint_uid=hint.chapter_uid
        end
    end
    local function local_catalog()
        local catalog=host.library_db and host.library_db:getChapters(book_id)
        if type(catalog)=='table' and #catalog>0 then return catalog end
        return Content.load_catalog_cache(host.client,host.settings,book)
    end
    local has_mapped=type(cached_chapters)=='table' and next(cached_chapters)~=nil
    local wanted_uid=options and options.prefer_exact and (#full_paths>0 or has_mapped)
        and (confirmed_hint_uid or exact_uid(book.chapters,local_catalog))
    local combined_copies={}
    if readable(full_path) then
        local combined=wanted_uid and claims.combined(book,full_path,claim_cache)
        if not combined then return selected(full_path) end
        if combined.items['chapter_'..wanted_uid] and body_readable(full_path,wanted_uid,combined,true) then
            if book.cached_full_book and full_path~=book.cached_full_book then
                return selected_combined(full_path,wanted_uid,combined)
            end
            return selected(full_path)
        end
        combined_copies[1]={path=full_path,proof=combined}
    end
    if wanted_uid then
        local target=mapped_copy(wanted_uid)
        if target then return target end
        for _,path in ipairs(full_paths) do
            if path~=full_path and readable(path) then
                local proof=claims.combined(book,path,claim_cache)
                if proof then
                    if proof.items['chapter_'..wanted_uid] and body_readable(path,wanted_uid,proof,true) then
                        return selected_combined(path,wanted_uid,proof)
                    end
                    combined_copies[#combined_copies+1]={path=path,proof=proof}
                end
            end
        end
    end

    local function combined_fallback(uid)
        for _,copy in ipairs(combined_copies) do
            if copy.proof.items['chapter_'..uid] and body_readable(copy.path,uid,copy.proof,true) then
                return selected_combined(copy.path,uid,copy.proof)
            end
        end
    end

    if not has_mapped and #combined_copies==0 then return unavailable() end
    local function fallback_or_warning(copy)
        if wanted_uid and wanted_uid~=confirmed_missing_uid then return missing(wanted_uid) end
        return copy
    end
    local function resume_index(catalog)
        return confirmed_hint_uid and Reading.resume_index(catalog,{chapter_uid=confirmed_hint_uid})
            or Reading.resume_index(catalog,book,nil,account)
    end

    local chapters=book.chapters
    local catalog_checked=false
    local function load_chapters()
        if catalog_checked then return chapters end
        catalog_checked=true
        if stamp and #combined_copies>0 and not resume_catalog then
            chapters,resume_catalog=require('weread.lib.cached_catalog_snapshot').read(host,book,stamp,true)
            return chapters
        end
        if type(chapters)~='table' and host.library_db then
            chapters=host.library_db:getChapters(book_id)
            if chapters and not stamp then book.chapters=chapters end
        end
        if type(chapters)~='table' then chapters=Content.load_catalog_cache(host.client,host.settings,book) end
        return chapters
    end

    if #combined_copies==0 and wanted_uid and wanted_uid~=confirmed_missing_uid then
        local ambiguous_target=unverified_mapping
        for _id,path in pairs(cached_chapters) do
            if usable(_id,path) then return missing(wanted_uid) end
        end
        if ambiguous_target then return {reason='ambiguous_cache',uid=wanted_uid} end
    end
    chapters=load_chapters()
    if type(chapters) == "table" then
        local target_index=resume_index(chapters)
        if not target_index and tonumber(book.progress) then
            local progress = math.max(0, math.min(100, tonumber(book.progress)))
            target_index = math.floor(progress / 100 * math.max(0, #chapters - 1)) + 1
        end
        -- Match ipairs ordering even for old catalogs with gaps. Open files
        -- in distance order, with the preceding chapter first on a tie.
        local length=0
        for index in ipairs(chapters) do length=index end
        local function cached_at(index)
            local chapter = chapters[index]
            local uid = tostring(chapter.chapterUid or chapter.chapterId or index)
            return mapped_copy(uid) or combined_fallback(uid)
        end
        if length>0 then
            target_index=math.min(target_index or 1,length)
            local copy=cached_at(target_index)
            for distance=1,math.max(target_index-1,length-target_index) do
                if copy then break end
                local before,after=target_index-distance,target_index+distance
                if before>=1 then copy=cached_at(before) end
                if not copy and after<=length then copy=cached_at(after) end
            end
            if copy then return fallback_or_warning(copy) end
        end
    end

    local fallback_paths = {}
    for uid, path in pairs(has_mapped and cached_chapters or {}) do
        if usable(uid,path,true) then fallback_paths[#fallback_paths + 1] = { uid = tostring(uid), chapterUid=tostring(uid), path = path } end
    end
    table.sort(fallback_paths, function(left, right) return left.uid < right.uid end)
    local function openable(candidate)
        if candidate and readable(candidate.path,true) and body_readable(candidate.path,candidate.uid) then
            return mapped_selection(candidate.path,candidate.uid)
        end
    end
    local preferred=resume_index(fallback_paths) or 1
    local fallback=openable(fallback_paths[preferred])
    if fallback then return fallback_or_warning(fallback) end
    for index,candidate in ipairs(fallback_paths) do
        fallback=index~=preferred and openable(candidate)
        if fallback then return fallback_or_warning(fallback) end
    end
    for _,copy in ipairs(combined_copies) do
        for _,item in ipairs(copy.proof.order) do
            local uid=item:match('^chapter_(.+)$')
            if uid and body_readable(copy.path,uid,copy.proof,true) then
                return fallback_or_warning(selected_combined(copy.path,uid,copy.proof))
            end
        end
    end
    return unavailable()
end

local function apply_cached_read(host,book,result,current)
    local options=result.stamp and {archive_stamp=result.stamp,
        dispatch_guard=require('weread.ui.cached_chapter_open').dispatch_guard(host,result.path,result.stamp)}
    if result.combined_resume then
        local resume=result.combined_resume
        return require('weread.ui.combined_chapter_navigation').open(
            host,book,{chapterUid=resume.uid},result.path,current or function() return true end,resume.proof,nil,true,options)
    elseif result.path then
        host:openFile(result.path,nil,book,current,options)
    else
        local paths={}
        for i,copy in ipairs(result.copies) do paths[i]=copy.path end
        if not require('weread.ui.unindexed_resume').start(host,book,book[result.hint_field],paths,
            {cloud_view=result.hint_field=='cb_cloud_view_resume'}) then
            host:showInfo(_('Could not verify the saved chapter. Search downloaded chapters again or choose another chapter.'))
        end
    end
    return true
end

function M:openBookForReading(book, quiet, options)
    local result=resolve_cached_read(self,book,options)
    if result.path or result.copies then
        if options and options.check_only then return true end
        return apply_cached_read(self,book,result)
    end
    if not quiet and not result.uid then
        self:showInfo(_(result.reason=='ambiguous_cache'
            and 'No verifiable cached chapter is available. The old files and notes are kept. Download the chapter again.'
            or result.reason=='damaged_cache' and unreadable_epub_message or 'No cached file.'))
    end
    return false,result.reason,result.uid
end

function M:openCachedReading(book,view,origin,options,on_miss)
    local owner=view or origin and origin.owner
    local has_claim=book.cached_full_book or book.cached_file or type(book.cached_chapters)=='table' and next(book.cached_chapters)
    if has_claim and self.client and owner then
        local Open=require('weread.ui.cached_book_open')
        local function open(host,fresh,result,current)
            local function read_copy() return apply_cached_read(host,fresh,result,current) end
            if result.repair_candidate then
                if not current() then return false end
                if require('weread.ui.checkpoint_reading').resume(host,fresh,result.uid,view,origin,read_copy,
                    result.resume_catalog,result.resume_idx,result.repair_candidate) then return true end
            end
            return read_copy()
        end
        return Open.start(self,book,view,origin,function(stamp)
            return resolve_cached_read(self,book,options,stamp)
        end,open,on_miss)
    end
    local opened,reason,uid=self:openBookForReading(book,true,options)
    return opened or on_miss(reason,uid)
end

local function choose_paused_chapter(host,book,view,origin)
    if not (view or origin and origin.current())
        or not require('weread.ui.checkpoint_reading').has_plan(host,book) then return false end
    view=view or host:showBookMenu(book)
    if not view then return false end
    host:showSavedChapters(ShelfSnapshot.persisted_id(book),view)
    return true
end

local function choose_saved_eink(host,book,view,origin,on_empty)
    local owner=view or origin and origin.owner
    if not owner or view and (host._book_detail_view~=view or view._detail_closed)
        or origin and (host.shelf_view~=origin.owner or not origin.current()) then return false end
    local id=ShelfSnapshot.persisted_id(book)
    if not id then return false end
    local ready=origin and origin.native_cached
    local directory
    if not ready and host.nativeChapterCachePresent then ready,directory=host:nativeChapterCachePresent(id) end
    if not ready and not (directory and on_empty) then return false end
    return require('weread.ui.native_direct_reading').start(host,book,owner,{
        cached=true,shelf_current=not view and origin.current or nil,
        offline_notice='The standard download is unavailable. Choose a saved E-Ink chapter.',
        on_catalog_unavailable=not ready and on_empty or nil,
    })
end

-- The selection or confirmation has already looked up the current record.
function M:readCachedCopy(record,view,origin)
    if view and self._book_detail_view~=view then return false end
    local id=record.book_id or record.bookId
    return self:openCachedReading(record,view,origin,{prefer_exact=true},function(reason,uid,catalog,index)
        local function unavailable()
            if choose_paused_chapter(self,record,view,origin) then return true end
            local function no_copy()
                self:showInfo(_(reason=='ambiguous_cache'
                    and 'No verifiable cached chapter is available. The old files and notes are kept. Download the chapter again.'
                    or reason=='damaged_cache' and unreadable_epub_message or 'No cached file.'))
                return false
            end
            local function after_eink()
                if reason=='resume_not_cached' then return require('weread.ui.missing_resume').show(self,id,view,uid,origin) end
                return require('weread.ui.retained_chapters').offer(self,record,view or origin and origin.owner,
                    origin and origin.current,no_copy) or no_copy()
            end
            if origin and origin.saved_eink_fallback and choose_saved_eink(self,record,view,origin,function()
                after_eink();return true
            end) then return true end
            return after_eink()
        end
        if require('weread.ui.checkpoint_reading').resume(self,record,uid,view,origin,unavailable,catalog,index) then return true end
        return unavailable()
    end)
end

function M:readFromBookList(book, view, current, cached_only, native_cached)
    if self.shelf_view ~= view or not current() then return false end
    local id = ShelfSnapshot.persisted_id(book)
    if not id then return false end
    local function load_book()
        if cached_only and view._discovery_tab=='read_later' then
            return require('weread.lib.download_book_record').load(self,id)
        end
        if cached_only and view._discovery_tab=='downloads' then
            return require('weread.ui.download_library').load_book(self,id)
        end
        return ReadAccess.load_cached_book(self.settings,id)
    end
    local record, conflict = load_book()
    if conflict then
        self:showInfo(_('Saved book information does not match. Check the local cache before opening.'))
        return false
    end
    local resume = record and record.native_home_resume and require('weread.ui.native_home_resume')
    if resume and resume.can_resume(self, record, id) then return resume.open(self, record, id, view, current) end
    if not cached_only then
        return self:startBookReading(book, nil, {current=current,owner=view,allow_saved_native=true},
            {record=record or false})
    end
    local cached = self:bookRecordHasDownload(record)
    if not cached and (native_cached or self:nativeChapterCachePresent(id)) then
        local detail = self:showBookMenu(book,{read_saved_native=true})
        return detail and require('weread.ui.native_direct_reading').start(self, book, detail, {cached=true}) or false
    end
    if record then return self:readCachedCopy(record,nil,{
        owner=view,current=current,saved_eink_fallback=true,native_cached=native_cached,load_book=load_book,
    }) end
    self:showInfo(_('No cached file.'))
    return false
end

function M:startBookReading(book, view, origin, options)
    if view and self._book_detail_view ~= view then return false end
    if origin and not origin.current() then return false end
    local warning=package.loaded['weread.ui.missing_resume']
    if warning then warning.cancel(self) end
    local id = book.book_id or book.bookId
    options=options or {}
    -- A caller may have already verified the saved record or its absence.
    local stored=options.record
    if stored==nil then stored=self.settings:get_book(id) end
    local latest = stored or book
    local function fallback(reason,uid,tried_eink)
        local online=book_link_connected(self)
        local exact=online and require('weread.lib.shelf_source').web_access(self.settings)~=nil
        local shelf_view=origin and origin.owner
        local owner=view or shelf_view
        local selected_id=ShelfSnapshot.persisted_id(book)
        local saved_eink,eink_directory
        if owner and (not options.standard or origin and origin.saved_eink_fallback)
            and selected_id and selected_id==ShelfSnapshot.persisted_id(latest)
            and require('weread.lib.native_position_protocol').id(selected_id) then
            local native=not options.standard and online and (not exact or prefer_eink_chapters(self,latest,reason))
                and has_native_read_access(self.settings)
            if not native and self.nativeChapterCachePresent then saved_eink,eink_directory=self:nativeChapterCachePresent(selected_id) end
            local prefer_saved=not options.standard and (not exact
                or origin and origin.allow_saved_native and not self:bookRecordHasDownload(stored))
            local probe=prefer_saved and eink_directory and not saved_eink and not tried_eink
            if native or prefer_saved and saved_eink or probe then
                local account=self.library_db and self.library_db:accountKey()
                if not stored or stored._library_account_key and stored._library_account_key~=account then
                    latest=store_book_record(self,book,selected_id)
                    if not latest then return false end
                end
                local standard_read
                if native and exact then
                    standard_read=function()
                        local record,conflict=ReadAccess.load_cached_book(self.settings,selected_id)
                        if conflict then
                            self:showInfo(_('Saved book information does not match. Check the local cache before opening.'))
                            return false
                        end
                        return self:startBookReading(record or latest,view,origin,{record=record or false,standard=true})
                    end
                end
                return require('weread.ui.native_direct_reading').start(self,latest,owner,{
                    cached=not native,cloud_chapter=native,shelf_current=not view and origin.current or nil,
                    standard_read=standard_read,
                    on_catalog_unavailable=probe and function()
                        fallback(reason,uid,true)
                        return true
                    end or nil,
                })
            end
        end
        local paused=owner and require('weread.ui.checkpoint_reading').has_plan(self,latest)
        if not exact and paused and choose_paused_chapter(self,latest,view,origin) then return true end
        if not exact and saved_eink and choose_saved_eink(self,latest,view,origin) then return true end
        local original=owner and selected_id and selected_id==ShelfSnapshot.persisted_id(latest)
            and selected_id:match('^CB_[A-Za-z0-9]+$')
            and require('weread.lib.personal_original').snapshot(self,selected_id)
        if reason=='resume_not_cached' and not exact then
            return require('weread.ui.missing_resume').show(self,id,view,uid,origin,original)
        end
        local Reading=require('weread.ui.book_reading')
        local Retained=require('weread.ui.retained_chapters')
        local function try_original(on_empty)
            return original and require('weread.ui.personal_original').offer_read(
                self,selected_id,owner,origin and origin.current,original,on_empty)
        end
        if not exact then
            local function no_copy()
                if reason=='ambiguous_cache' then
                    self:showInfo(_('No verifiable cached chapter is available. The old files and notes are kept. Download the chapter again.'))
                    return false
                end
                if reason=='damaged_cache' and not online then
                    self:showInfo(_(unreadable_epub_message));return false
                end
                return Reading.start(self,latest,view,origin)
            end
            local function after_retained() return try_original(no_copy) or no_copy() end
            return Retained.offer(self,latest,owner,origin and origin.current,after_retained) or after_retained()
        end
        local cached_fallback
        if paused or reason=='resume_not_cached' or saved_eink or eink_directory and not tried_eink or original
            or owner and Retained.may_have_copies(self,latest) then
            cached_fallback=function(on_empty)
                if paused and choose_paused_chapter(self,latest,view,origin) then return true end
                if reason=='resume_not_cached' and require('weread.ui.missing_resume').show(self,id,view,uid,origin,original) then return true end
                local function after_retained()
                    if not try_original(on_empty) and on_empty then on_empty() end
                end
                local function later()
                    return Retained.offer(self,latest,owner,origin and origin.current,after_retained) or try_original(on_empty)
                end
                if (saved_eink or eink_directory and not tried_eink) and choose_saved_eink(self,latest,view,origin,function()
                    if not later() and on_empty then on_empty() end
                    return true
                end) then return true end
                return later()
            end
        end
        return Reading.start(self,latest,view,origin,cached_fallback)
    end
    return self:openCachedReading(latest,view,origin,{prefer_exact=true},function(reason,uid,catalog,index)
        local function on_unavailable() return fallback(reason,uid) end
        if require('weread.ui.checkpoint_reading').resume(self,latest,uid,view,origin,on_unavailable,catalog,index) then return true end
        return on_unavailable()
    end)
end

function M:cancelBookReading()
    local unindexed=package.loaded['weread.ui.unindexed_resume']
    if unindexed then unindexed.cancel(self) end
    local warning=package.loaded['weread.ui.missing_resume']
    if warning then warning.cancel(self) end
    return require("weread.ui.book_reading").cancel(self)
end

local function resolve_chapter_file(host,book,chapter_uid,reader_file,cached_only,stamp,exact_version)
    local preferred,alternate=ReadAccess.cached_chapter_candidates(book.cached_chapters,chapter_uid)
    local stamps
    if stamp then
        stamps={}
        for _,path in pairs({preferred,alternate,book.cached_full_book,book.cached_file}) do
            if type(path)=='string' and path~='' and stamps[path]==nil then stamps[path]=stamp(path) or false end
        end
    end
    local claims=require('weread.lib.chapter_cache_claim')
    local claim_cache={}
    local full=host:getFullBookCachePath(book,nil,claim_cache)
    local paths=combined_cache_paths(book,full)
    local combined,proof,cached,ambiguous
    local chapter_id=tostring(chapter_uid or '')
    local checked={}
    local function check_combined(path)
        if checked[path] then return end
        checked[path]=true
        local info=file_exists(path) and claims.inspect(book,path,claim_cache,true)
        if info and info.kind=='combined' and (not exact_version or info.book_version==exact_version)
            and info.items['chapter_'..chapter_id] and cached_epub_readable(path)
            and cached_chapter_readable(book,path,chapter_id,claim_cache,info) then
            return info
        end
    end
    for _,path in ipairs(paths) do
        if reader_file==path then
            proof=check_combined(path)
            if proof then combined=path end
            break
        end
    end
    if not combined then
        local verify_source=alternate~=nil or cached_only
        for _,path in ipairs({preferred,alternate}) do
            if file_exists(path) then
                local info=claims.inspect(book,path,claim_cache,verify_source)
                local is_combined=info.kind=='combined' and info.items['chapter_'..chapter_id]
                if (not exact_version or info.book_version==exact_version)
                    and (is_combined or claims.usable(book,path,chapter_uid,claim_cache,verify_source))
                    and cached_epub_readable(path) and cached_chapter_readable(book,path,chapter_id,claim_cache,info) then
                    if is_combined then combined,proof=path,info else cached=path end
                    break
                else
                    ambiguous=true
                end
            end
        end
    end
    if not combined and not cached then
        for _,path in ipairs(paths) do
            proof=check_combined(path)
            if proof then combined=path;break end
        end
    end
    local result={path=combined or cached,proof=proof,ambiguous=ambiguous}
    if combined then
        local book_id=book.book_id or book.bookId
        local catalog=book.chapters
        if (type(catalog)~='table' or #catalog==0) and host.library_db then catalog=host.library_db:getChapters(book_id) end
        if type(catalog)~='table' or #catalog==0 then catalog=Content.load_catalog_cache(host.client,host.settings,book) end
        result.partial=not claims.complete(proof,catalog) or not proof.file_id
        if stamp then
            -- The rendered path map was only needed while inspecting the ZIP.
            -- Only a complete combined book can use the spine to recheck sync.
            local summary={opf_hash=proof.opf_hash,file_id=proof.file_id}
            if not result.partial then summary.kind,summary.items,summary.order=proof.kind,proof.items,proof.order end
            result.proof=summary
        end
    end
    if stamp and result.path then
        result.stamp=stamps[result.path]
        if not result.stamp or stamp(result.path)~=result.stamp then return {changed=true} end
    end
    return result
end

-- Open a chapter, preferring its cached file and falling back to a download.
function M:openChapter(book, chapter, on_downloaded, options)
    require('weread.ui.prefetch_auth_recovery').cancel(self)
    local intent={};self._chapter_open_intent=intent
    local document=self.ui and self.ui.document
    local file=document and document.file
    local session=self._reader_session_gen
    local view=self._chapter_list_view
    if view and view._catalog_closed then view=nil end
    local scope=self.settings.get_auth_scope and self.settings:get_auth_scope()
    local sync=self.progress_sync
    local navigation=sync and sync.chapter_navigation_generation
    local Context=require('weread.lib.source_context')
    local location=document and Context.location(document,self.ui.view and self.ui.view.view_mode)
    local book_id=tostring(book.book_id or book.bookId or '')
    local chapter_uid = chapter.chapterUid or chapter.chapterId
    local chapter_id=tostring(chapter_uid or '')
    local background=options and options.background and self.client and (not document or location)
    local loader=background and require('weread.ui.cached_chapter_open') or package.loaded['weread.ui.cached_chapter_open']
    if loader then loader.cancel(self) end
    local epoch=background and self.settings:get('auth_epoch',0)
    local account=background and self.library_db and self.library_db:accountKey()
    local function origin_current()
        return not self._weread_suspended and self._chapter_open_intent==intent
            and (not view or self._chapter_list_view==view and not view._catalog_closed)
            and (not options or not options.is_current or options.is_current())
    end
    local function current()
        if not origin_current() or (self.ui and self.ui.document)~=document
            or self._reader_session_gen~=session or self.progress_sync~=sync
            or sync and sync.chapter_navigation_generation~=navigation
            or tostring(book.book_id or book.bookId or '')~=book_id
            or tostring(chapter.chapterUid or chapter.chapterId or '')~=chapter_id then return false end
        if scope and not self.settings:auth_scope_matches(scope) then return false end
        if background and (self.settings:get('auth_epoch',0)~=epoch
            or self.library_db and self.library_db:accountKey()~=account) then return false end
        if document and (document.file~=file
            or not Context.same_location(location,Context.location(document,self.ui.view and self.ui.view.view_mode))) then return false end
        return true
    end
    local network_unavailable
    if options and options.on_network_unavailable then
        network_unavailable=function(reason)
            if current() then return options.on_network_unavailable(reason) end
        end
    end
    local function download(confirmation_text)
        local complete
        if on_downloaded then
            complete=function(path)
                on_downloaded(path,function(rebuild)
                    -- This download can refresh its own catalogue without
                    -- reviving an intent that belonged to a closed view.
                    if current() then view=rebuild() or view end
                end)
            end
        end
        self:downloadChapterAndRead(book,chapter,complete,current,confirmation_text,network_unavailable)
    end
    local cached_only=options and options.cached_only
    local function only_cached()
        if not cached_only and options and options.cached_only_current then
            cached_only=options.cached_only_current()
        end
        return cached_only
    end
    local function unavailable(callback,reason)
        if not current() then return false end
        if callback and (only_cached() or not require('weread.lib.network_link').available(self)) then
            return callback(reason)
        end
        self:showInfo(_('The downloaded chapter is unavailable or could not be verified.'))
        return false
    end
    local function after_cache_miss(result)
        if not current() then return false end
        if only_cached() then
            return unavailable(options.on_cache_miss)
        elseif network_unavailable and self.isNetworkLinkAvailable and not self:isNetworkLinkAvailable() then
            return network_unavailable()
        elseif result.ambiguous then
            return download(_('This cached file cannot be confirmed as the selected chapter. Download it again? The old file and notes are kept.'))
        elseif not self.downloader:promotePrefetch(book, chapter, current, network_unavailable) then
            return download()
        end
    end
    local read_in_background
    local function finish(result,checked_offline)
        if type(result)~='table' or result.error then
            return unavailable(options and options.on_cache_invalid)
        end
        if result.changed or background and result.path and (not result.stamp or loader.stamp(result.path)~=result.stamp) then
            return unavailable(options and options.on_cache_invalid,'changed')
        end
        if background and options.from_saved_chapter_picker and result.path and result.path==file
            and not loader.active_file_stamp(self,file) then
            return unavailable(options.on_cache_invalid,'changed')
        end
        if background and only_cached() and not checked_offline then
            -- The online check can accept a legacy file with weaker evidence.
            -- Check it once under the offline rules before offering it.
            if not current() then return false end
            return read_in_background(true)
        end
        local open_options=background and result.stamp and {archive_stamp=result.stamp,
            dispatch_guard=loader.dispatch_guard(self,result.path,result.stamp)}
        if result.checkpoints then
            local candidates=result.checkpoints
            result.checkpoints=nil
            return require('weread.ui.checkpoint_reading').open(self,book,chapter_id,candidates,current,{
                owner=options.owner,preserve_catalog=options.preserve_catalog,
                remember_selection=cached_only,
                on_unavailable=function() return finish(result,checked_offline) end,
                on_cancel=options.on_cache_cancel,on_stale=options.on_cache_cancel,
            })
        elseif result.proof then
            return require('weread.ui.combined_chapter_navigation').open(self,book,chapter,result.path,current,
                result.proof,result.partial,nil,open_options)
        elseif result.path then
            local resume_current=background and function()
                if not origin_current() then return false end
                if loader.stamp(result.path)==result.stamp then return true end
                self:showInfo(_('The downloaded chapter is unavailable or could not be verified.'))
                return false
            end
            if cached_only and background then
                open_options=open_options or {}
                open_options.selected_chapter_uid=chapter_id
            end
            self:openFile(result.path,nil,book,resume_current,open_options)
            return true
        end
        if not cached_only and options and options.try_cached_alternative
            and options.try_cached_alternative(function() return after_cache_miss(result) end) then return true end
        return after_cache_miss(result)
    end
    read_in_background=function(check_offline)
        return loader.start(self,options.owner,current,function()
            local version=check_offline and options.exact_version or nil
            local result=resolve_chapter_file(self,book,chapter_uid,file,check_offline,loader.stamp,version)
            if scope and not options.skip_checkpoint and not result.changed then
                local Checkpoint=require('weread.ui.checkpoint_reading')
                if not result.path then
                    result.checkpoints=Checkpoint.find(self,book_id,chapter_id,scope,current,version)
                elseif not result.proof then
                    local repair=Checkpoint.illustration_repair_candidate(self,book,chapter_id,result.path)
                    if repair then result.checkpoints={repair} end
                end
            end
            return result
        end,function(result) return finish(result,check_offline) end,
            {on_cancel=options.on_cache_cancel,on_stale=options.on_cache_cancel})
    end
    if background then
        if self._read_resume_token then require('weread.ui.read_resume').cancel(self) end
        return read_in_background(only_cached())
    end
    return finish(resolve_chapter_file(self,book,chapter_uid,file,only_cached()))
end

function M:openProgressTargetChapter(book, chapter)
    return require('weread.ui.progress_target_open').open(self,book,chapter)
end

function M:downloadChapterAndRead(book, chapter, on_downloaded, current, confirmation_text, on_unavailable)
    self:confirmAndDownloadChapters(book, { chapter }, "chapter", {
        single_chapter = true,
        confirmation_text = confirmation_text,
        recovery_current = current,
        read_current = current,
        reading_cached_fallback = on_unavailable~=nil,
        on_complete = function(ok, path)
            if ok and on_downloaded and (not current or current()) then on_downloaded(path) end
            if not ok and on_unavailable and (path=='reading_unavailable' or path=='rate_limited') then
                on_unavailable(path)
            end
        end,
    })
end

function M:confirmDownloadAllChapters(book, resume_plan, on_complete, resume_current, on_unavailable)
    self:loadChapters(book, function(chapters,version)
        local target=book
        if version~=nil then
            target={};for key,value in pairs(book) do target[key]=value end
            target.bookVersion=require('weread.lib.book_file_identity').version(version)
        end
        if resume_plan and not require('weread.ui.download_recovery').canResume(self,target,chapters,resume_plan) then return end
        local prompt=resume_plan and _('Continue downloading all %1 chapters as one EPUB?')
            or _('Download all %1 chapters as one EPUB?')
        self:confirmAndDownloadChapters(target, chapters, "full", {
            confirmation_text = T(prompt, tostring(#chapters)), resume_plan=resume_plan, on_complete=on_complete,
            recovery_current=resume_current,
        })
    end,resume_plan~=nil,nil,resume_current,on_unavailable)
end

function M:confirmResumeSelectedChapters(book, reference, on_complete, resume_current, on_unavailable)
    local current=resume_current or require('weread.ui.page_scope').capture(self,self.shelf_view)
    self:loadChapters(book,function(chapters,version)
        if not current() then return end
        local target={}
        for key,value in pairs(book) do target[key]=value end
        if version~=nil then target.bookVersion=require('weread.lib.book_file_identity').version(version) end
        local selected,plan=require('weread.ui.download_recovery').resumeSelection(self,target,chapters,reference,current)
        if not selected then return end
        self:confirmAndDownloadChapters(target,selected,"chapters",{
            separate_chapters=true,download_catalog=chapters,resume_plan=plan,on_complete=on_complete,
            recovery_current=resume_current,
            confirmation_text=T(_('Continue downloading %1 selected chapters as separate EPUBs?'),tostring(#selected)),
        })
    end,true,nil,resume_current,on_unavailable)
end

-- Annotation matching is a reading action, shared by all download forms.
function M:confirmAndDownloadChapters(book, chapters, suffix, options)
    require('weread.ui.prefetch_auth_recovery').cancel(self)
    options = options or {}
    local reader_context=require('weread.lib.reader_context')
    local valid_id,id=pcall(reader_context.book_id,book)
    if not valid_id then return end
    local page_current=require('weread.ui.page_scope').capture(self,self.shelf_view)
    local chapter_view=(options.single_chapter or options.separate_chapters) and self._chapter_list_view or nil
    local previous_current=options.recovery_current
    local guarded={};for key,value in pairs(options) do guarded[key]=value end
    guarded.recovery_owner=options.recovery_owner or chapter_view
    guarded.recovery_current=function()
        local valid,current_id=pcall(reader_context.book_id,book)
        if not valid or current_id~=id or not page_current() then return false end
        if chapter_view and (self._chapter_list_view~=chapter_view or chapter_view._catalog_closed) then return false end
        if previous_current then local ok,result=pcall(previous_current);return ok and result==true end
        return true
    end
    local text = options.confirmation_text
        or T(_("Download %1 selected chapter(s)?"), tostring(#chapters))
    local action=options.local_only and _("Build EPUB") or _("Download")
    local confirmation=ConfirmBox:new{
        text = text,
        ok_text = action, cancel_text = _("Cancel"),
        ok_callback = self:safeCallback(action, function()
            if guarded.recovery_current() then
                require('weread.ui.download_recovery').start(self,book,chapters,suffix,guarded)
            end
        end),
    }
    if guarded.single_chapter and guarded.reading_cached_fallback then
        require('weread.ui.download_recovery').showChapterConfirmation(self,confirmation,guarded)
    else
        UIManager:show(confirmation)
    end
end

function M:pullProgressWithUI(book_id)
    if not self:requireLogin(true, true) then
        return
    end
    self:runNetworkAction(_("Pull progress"), function()
        local result = self.client:get_progress(book_id)
        local progress = result and result.book and result.book.progress or 0
        return T(_("Remote progress: %1%"), tostring(progress))
    end)
end

function M:showSearch()
    -- Use the same cancellable, native-first search as the bookstore. Keep the
    -- reader's background work alive when there is no existing WeRead view.
    if self.shelf_view or self._book_detail_view or self._profile_view or self._chapter_list_view
        or self._read_stats_view or self._mp_article_list_view or self._discovery_menu then
        self:closeWeReadUI()
    end
    self:showBookstore(nil,'search')
end

function M:showImportedBooks()
    return require("weread.ui.reader_link").list(self,0)
end

function M:showPasteReaderURL()
    return require("weread.ui.reader_link").input(self)
end

function M:parseReaderURLWithUI(url)
    return require("weread.ui.reader_link").start(self,url)
end

function M:closeReaderLinkUI()
    return require("weread.ui.reader_link").close(self)
end

function M:cancelReaderLinkImport()
    return require("weread.ui.reader_link").cancel(self)
end

function M:showReadingLanguage()
    return require("weread.ui.translation").show(self)
end

function M:cancelReadingLanguage()
    return require("weread.ui.translation").cancel(self)
end

function M:onTranslationReadSettings()
    return require("weread.ui.translation").restore(self)
end

function M:onPreRenderDocument()
    return require("weread.ui.translation").pre_render(self)
end

function M:onTranslationReaderReady()
    return require("weread.ui.translation").reader_ready(self)
end

function M:closeReadingLanguageDocument()
    return require("weread.ui.translation").document_close(self)
end

function M:showLocalNotesExport()
    return require("weread.ui.notes_export").show(self)
end

function M:showMPArticleExport(book,article)
    return require('weread.ui.mp_export').show(self,book,article)
end

function M:showMPArticleExportList(book,articles)
    return require('weread.ui.mp_export').list(self,book,articles)
end

function M:showCurrentMPArticleExport()
    return require('weread.ui.mp_export').current(self)
end

function M:cancelMPArticleExport()
    return require('weread.ui.mp_export').cancel(self)
end

local function show_my_cloud_notes(host,book_id,variant,options)
    local Notes=require('weread.ui.my_cloud_marks')
    return Notes.open(host,book_id,variant,options)
end

function M:showMyCloudMarks(book_id,options)
    return show_my_cloud_notes(self,book_id,nil,options)
end

function M:showMyCloudThoughts(book_id,options)
    return show_my_cloud_notes(self,book_id,'thoughts',options)
end

function M:showMyCloudBookmarks(book_id,options)
    return show_my_cloud_notes(self,book_id,'bookmarks',options)
end

function M:cancelMyCloudMarks()
    return require('weread.ui.my_cloud_marks').cancel(self)
end

function M:cancelBookSearch()
    local search=package.loaded['weread.ui.book_search']
    if search then search.cancel(self) end
    local cached=package.loaded['weread.ui.cached_book_search']
    if cached then cached.cancel(self) end
    local direct=package.loaded['weread.ui.native_direct_search']
    if direct then direct.cancel(self) end
end

function M:showShelfState(book_id)
    return require('weread.ui.shelf_state').show(self,book_id)
end

function M:cancelShelfState()
    return require('weread.ui.shelf_state').cancel(self)
end

function M:cancelLocalNotesExport()
    return require("weread.ui.notes_export").cancel(self)
end


function M:showCurrentBookDetails()
    local book_id = self:detectWeReadBook()
    local book = book_id and ReadAccess.load_cached_book(self.settings, book_id) or nil
    if not book then
        self:showInfo(_("The current document is not a WeRead cached book."))
        return
    end
    book.book_id = book.book_id or book_id
    self:showBookRecord(book)
end

return M
