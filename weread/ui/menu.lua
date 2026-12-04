-- Main menu and settings menu composition.
local BD = require("ui/bidi")
local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local Dispatcher = require("dispatcher")
local InfoMessage = require("ui/widget/infomessage")
local logger = require("weread.lib.logger")
local UIManager = require("ui/uimanager")
local ThoughtPopup = require("weread.ui.thought_popup")
local WeRead = require("weread.lib.protocol")
local ProgressInterval = require("weread.lib.progress_interval")
local ServicePolicy = require("weread.lib.service_policy")

local PluginUtil = require("weread.lib.plugin_util")
local _ = PluginUtil.tr
local T = PluginUtil.T

local M = {}

-- Set the default once per module load; KOReader applies user menu orders later.
for _i, module in ipairs({
    "ui/elements/filemanager_menu_order",
    "ui/elements/reader_menu_order",
}) do
    local order = require(module)
    table.insert(order.tools, 1, "weread")
end

function M:onDispatcherRegisterActions()
    Dispatcher:registerAction("weread_quick_menu", {
        category = "none",
        event = "ShowWeReadQuickMenu",
        title = _("WeRead · Quick menu"),
        reader = true,
    })
    Dispatcher:registerAction('weread_delayed_screenshot', {
        category = 'none', event = 'ShowWeReadDelayedScreenshot',
        title = _('WeRead · Delayed screenshot'), general = true,
    })
    Dispatcher:registerAction("weread_sync_progress", {
        category = "none",
        event = "WeReadSyncProgress",
        title = _("WeRead · Sync progress now"),
        reader = true,
    })
    Dispatcher:registerAction("weread_read_report_status", {
        category = "none",
        event = "ShowWeReadReportStatus",
        title = _("WeRead · Reading time report status"),
        reader = true,
    })
    Dispatcher:registerAction("weread_bookshelf", {
        category = "none",
        event = "ShowWeReadBookshelf",
        title = _("WeRead · Bookshelf"),
        general = true,
    })
    Dispatcher:registerAction("weread_local_bookshelf", {
        category = "none",
        event = "ShowWeReadLocalBookshelf",
        title = _("WeRead · Local bookshelf"),
        general = true,
    })
    Dispatcher:registerAction("weread_device_library", {
        category = "none", event = "ShowWeReadDeviceLibrary",
        title = _("WeRead · Local EPUB library"), general = true,
    })
    Dispatcher:registerAction("weread_favorite_thoughts", {
        category = "none", event = "ShowWeReadFavoriteThoughts",
        title = _("WeRead · Favorite thoughts"), general = true,
    })
    Dispatcher:registerAction("weread_read_later", {
        category = "none", event = "ShowWeReadReadLater",
        title = _("WeRead · Read later"), general = true,
    })
    Dispatcher:registerAction("weread_unfinished_downloads", {
        category = "none", event = "ShowWeReadUnfinishedDownloads",
        title = _("WeRead · Unfinished downloads"), general = true,
    })
    Dispatcher:registerAction("weread_reading_statistics", {
        category = "none",
        event = "ShowWeReadReadingStatistics",
        title = _("WeRead · Reading statistics"),
        general = true,
    })
    Dispatcher:registerAction("weread_search", {
        category = "none",
        event = "ShowWeReadSearch",
        title = _("WeRead · Search"),
        general = true,
    })
    Dispatcher:registerAction("weread_toggle_annotations", {
        category = "none",
        event = "ToggleWeReadAnnotations",
        title = _("WeRead · Toggle underlines, thoughts and bookmarks"),
        reader = true,
    })
    Dispatcher:registerAction("weread_continue_annotation_matching", {
        category = "none",
        event = "WeReadContinueAnnotationMatching",
        title = _("WeRead · Continue matching underlines and thoughts"),
        reader = true,
    })
end

function M:addToMainMenu(menu_items)
    menu_items.weread = {
        text = self.settings.mock_endpoint and _("WeRead [MOCK]") or _("WeRead"),
        sorting_hint = "tools",
        sub_item_table_func = function()
            return self:getMainMenuItems()
        end,
    }
end

function M:getMainMenuItems()
    local items = {
        {
            text = ServicePolicy.allows_legacy(self.settings) and _("Mock account (no QR login)")
                or _("WeRead account protection"),
            keep_menu_open = true,
            enabled_func = function() return not ServicePolicy.allows_legacy(self.settings) end,
            callback = self:safeCallback(_("WeRead account protection"), function()
                self:showOfficialAuthorization()
            end),
        },
        {
            text = _("WeRead home"),
            callback = self:safeCallback(_("WeRead home"), function() self:launch() end),
        },
        {
            text = _("Bookstore"),
            callback = self:safeCallback(_("Bookstore"), function() self:openBookstore() end),
        },
        {
            text = _("Bookshelf"),
            callback = self:safeCallback(_("Bookshelf"), function()
                self:openBookshelf()
            end),
        },
        {
            text = _("Local EPUB library"),
            callback = self:safeCallback(_("Local EPUB library"), function() self:onShowWeReadDeviceLibrary() end),
        },
        {
            text = _("Open local EPUB"),
            callback = self:safeCallback(_("Open local EPUB"), function()
                require("weread.ui.device_epub").open(self)
            end),
        },
        {
            text = _("Read later"),
            callback = self:safeCallback(_("Read later"), function() self:onShowWeReadReadLater() end),
        },
        {
            text = _("Local reading history"),
            callback = self:safeCallback(_("Local reading history"), function()
                require("weread.ui.device_epub_history").show(self)
            end),
        },
        {
            text = _('Offline changes'),
            callback = self:safeCallback(_('Offline changes'), function() require('weread.ui.offline_changes').show(self) end),
        },
        {
            text = _("Imported books"),
            callback = self:safeCallback(_("Imported books"), function()
                self:showImportedBooks()
            end),
        },
        {
            text = _("Favorite thoughts"),
            callback = self:safeCallback(_("Favorite thoughts"), function() self:onShowWeReadFavoriteThoughts() end),
        },
        {
            text = _("My notebooks"),
            callback = self:safeCallback(_("My notebooks"), function()
                require('weread.ui.notebook_catalog').show(self)
            end),
        },
        {
            text = _("Exported notes"),
            callback = self:safeCallback(_("Exported notes"), function()
                require('weread.ui.exported_notes').show(self)
            end),
        },
        {
            text = _("Saved book reviews"),
            callback = self:safeCallback(_("Saved book reviews"), function()
                require('weread.ui.saved_book_reviews').show(self)
            end),
        },
        {
            text = _("Upload local book"),
            callback = self:safeCallback(_("Upload local book"), function()
                require('weread.ui.personal_upload').open(self)
            end),
        },
        {
            text = _("WeRead favorites"),
            callback = self:safeCallback(_("WeRead favorites"), function()
                self:showWereadCollection()
            end),
        },
        {
            text = _("My WeRead"),
            callback = self:safeCallback(_("My WeRead"), function() self:showProfile() end),
        },
        {
            text = _("Search"),
            keep_menu_open = true,
            callback = self:safeCallback(_("Search"), function()
                self:showSearch()
            end),
        },
        {
            text = _("Reading time report"),
            enabled_func = function() return ServicePolicy.allows_legacy(self.settings) end,
            sub_item_table_func = function()
                if not self:requireLogin(true, true) then
                    return {}
                end
                return self:getReadReportMenuItems()
            end,
        },
        {
            text = _("Reading statistics"),
            keep_menu_open = true,
            callback = self:safeCallback(_("Reading statistics"), function()
                self:showReadStats()
            end),
        },
        {
            text = _("Settings"),
            sub_item_table_func = function()
                return self:getSettingsMenuItems()
            end,
        },
    }

    if ServicePolicy.allows_legacy(self.settings) then
        table.insert(items, 2, {
            text = _("E-Ink authorization"),
            keep_menu_open = true,
            callback = self:safeCallback(_("E-Ink authorization"), function(touchmenu_instance)
                self._login_menu_instance = touchmenu_instance
                self.native_authorization:showMenu()
            end),
        })
    end

    if self.ui.document then
        local book_id = self:detectWeReadBook()
        local reader_items = {{
            text = _("Export local notes"),
            callback = self:safeCallback(_("Export local notes"), function()
                self:showLocalNotesExport()
            end),
        }}
        local export_return=package.loaded['weread.ui.exported_note_return']
        if not export_return and require('weread.lib.local_export').kind(self.settings,self.ui.document.file)=='notes' then
            export_return=require('weread.ui.exported_note_return')
        end
        local receipt=export_return and export_return.available(self)
        if receipt then
            local label=_('Return to original reading page')
            table.insert(reader_items,1,{text=label,callback=self:safeCallback(label,function()
                export_return.back(self,receipt)
            end)})
        end
        local mark_return=package.loaded['weread.ui.mark_navigation_return']
        if not mark_return and self.ui.rolling and require('weread.lib.local_export').opened_stamp(self.ui.document) then
            mark_return=require('weread.ui.mark_navigation_return')
        end
        local departure=mark_return and mark_return.available(self)
        if departure then
            local label=_('Return to page before note')
            table.insert(reader_items,1,{text=label,callback=self:safeCallback(label,function()
                mark_return.back(self,departure)
            end)})
        end
        local before_search=mark_return and mark_return.available(self,'search')
        if before_search then
            local label=_('Return to page before search')
            table.insert(reader_items,1,{text=label,callback=self:safeCallback(label,function()
                mark_return.back(self,before_search)
            end)})
        end
        if require('weread.lib.native_direct_path').contains(self.settings,self.ui.document.file) then
            local document,session=self.ui.document,self._reader_session_gen
            table.insert(reader_items,1,{text=_('WeRead · Quick menu'),callback=self:safeCallback(_('WeRead · Quick menu'),function()
                if self.ui.document==document and self._reader_session_gen==session then self:onShowWeReadQuickMenu() end
            end)})
            if book_id==nil then
                local account=self.library_db and self.library_db:accountKey()
                local scope=self.settings.get_auth_scope and self.settings:get_auth_scope()
                local function same_direct_reader()
                    local current_scope=self.settings.get_auth_scope and self.settings:get_auth_scope()
                    return self.ui and self.ui.document==document and self._reader_session_gen==session
                        and account==(self.library_db and self.library_db:accountKey())
                        and require('weread.lib.native_direct_path').contains(self.settings,document.file)
                        and (scope and self.settings:auth_scope_matches(scope) or not scope and not current_scope)
                end
                reader_items[#reader_items+1]={text=_('Save cloud bookmark'),callback=self:safeCallback(_('Save cloud bookmark'),function()
                    if account~=nil and same_direct_reader() then
                        require('weread.ui.selection_thought').open_bookmark(self)
                    end
                end)}
                for _i,choice in ipairs({{'My cloud highlights','marks'},{'My cloud bookmarks','bookmarks'},{'My cloud thoughts','thoughts'}}) do
                    local label,variant=choice[1],choice[2]
                    reader_items[#reader_items+1]={text=_(label),callback=self:safeCallback(_(label),function()
                        if same_direct_reader() then require('weread.ui.native_direct_navigation').open_notes(self,variant) end
                    end)}
                end
            end
        end
        if book_id ~= nil then
            if WeRead.is_mp_book(book_id) then
                reader_items[#reader_items + 1] = {
                    text = _("Export article to EPUB"),
                    callback = self:safeCallback(_("Export article to EPUB"), function() self:showCurrentMPArticleExport() end),
                }
            end
            if require('weread.lib.my_cloud_marks').display_id(book_id) then
                local session,document=self._reader_session_gen,self.ui.document
                local account=self.library_db and self.library_db:accountKey()
                reader_items[#reader_items+1]={text=_('My cloud highlights'),callback=self:safeCallback(_('My cloud highlights'),function()
                    if session==self._reader_session_gen and document==self.ui.document
                        and account==(self.library_db and self.library_db:accountKey()) and self:detectWeReadBook()==book_id then
                        self:showMyCloudMarks(book_id,{})
                    end
                end)}
                reader_items[#reader_items+1]={text=_('Save cloud bookmark'),callback=self:safeCallback(_('Save cloud bookmark'),function()
                    if session==self._reader_session_gen and document==self.ui.document
                        and account==(self.library_db and self.library_db:accountKey()) and self:detectWeReadBook()==book_id then
                        require('weread.ui.selection_thought').open_bookmark(self)
                    end
                end)}
                reader_items[#reader_items+1]={text=_('My cloud bookmarks'),callback=self:safeCallback(_('My cloud bookmarks'),function()
                    if session==self._reader_session_gen and document==self.ui.document
                        and account==(self.library_db and self.library_db:accountKey()) and self:detectWeReadBook()==book_id then
                        self:showMyCloudBookmarks(book_id,{})
                    end
                end)}
            end
            if require('weread.lib.my_cloud_marks').display_id(book_id) then
                local session,document=self._reader_session_gen,self.ui.document
                local account=self.library_db and self.library_db:accountKey()
                reader_items[#reader_items+1]={text=_('My cloud thoughts'),callback=self:safeCallback(_('My cloud thoughts'),function()
                    if session==self._reader_session_gen and document==self.ui.document
                        and account==(self.library_db and self.library_db:accountKey()) and self:detectWeReadBook()==book_id then
                        self:showMyCloudThoughts(book_id,{})
                    end
                end)}
            end
            if not WeRead.is_mp_book(book_id) then
                reader_items[#reader_items + 1] = {
                    text = _("Reading language"),
                    callback = self:safeCallback(_("Reading language"), function() self:showReadingLanguage() end),
                }
                reader_items[#reader_items + 1] = {
                    text = _("Check reading position"),
                    keep_menu_open = true,
                    callback = self:safeCallback(_("Check reading position"), function()
                        self:showReadingPosition()
                    end),
                }
                reader_items[#reader_items + 1] = {
                    text = _(tostring(book_id):sub(1,3)=='CB_' and 'Try opening cloud position (read-only)' or 'Open cloud reading position precisely'),
                    callback = self:safeCallback(_("Open cloud reading position precisely"), function()
                        self:showCloudSourcePosition()
                    end),
                }
                reader_items[#reader_items + 1] = {
                    text = _("Sync progress now"),
                    keep_menu_open = true,
                    callback = self:safeCallback(_("Sync progress now"), function()
                        self:onWeReadSyncProgress()
                    end),
                }
            end
            reader_items[#reader_items + 1] = {
                text = _("Book details"),
                keep_menu_open = true,
                callback = self:safeCallback(_("Book details"), function()
                    self:showCurrentBookDetails()
                end),
            }
        elseif self._translation_opened_copy and require('weread.ui.translation_fetch').original_entry(self) then
            reader_items[#reader_items + 1] = {
                text = _("Reading language"),
                callback = self:safeCallback(_("Reading language"), function() self:showReadingLanguage() end),
            }
        end
        reader_items[#reader_items + 1] = {
            text = _("Show underlines, thoughts and bookmarks"),
            checked_func = function()
                -- The checkbox reflects the user's display preference.  Annotation
                -- data may still be downloading (or may be unavailable for this
                -- document), but that must not make a checked preference render
                -- as unchecked.
                return self.settings:get("cache", {}).show_annotations ~= false
            end,
            keep_menu_open = true,
            check_callback_updates_menu = true,
            callback = self:safeCallback(_("Show underlines, thoughts and bookmarks"), function(touchmenu_instance)
                self:toggleAnnotationVisibility()
                if touchmenu_instance then touchmenu_instance:updateItems() end
            end),
        }
        if self:_xpointerOverlayPrototypeAvailable() then
            reader_items[#reader_items + 1] = {
                text = _("Underlines and thoughts management"),
                enabled_func = function()
                    return self:_xpointerOverlayPrototypeAvailable()
                end,
                sub_item_table_func = function()
                    return self:getXPointerOverlayPrototypeMenuItems()
                end,
            }
        end
        for index = #reader_items, 1, -1 do
            table.insert(items, 2, reader_items[index])
        end
    end

    return items
end

function M:setChapterPrefetchEnabled(enabled, touchmenu_instance)
    enabled = enabled == true
    local cache = self.settings:get("cache")
    cache.auto_prefetch_next_chapter = enabled
    self.settings:set("cache", cache)
    self.settings:flush()
    if not enabled then
        require('weread.ui.prefetch_auth_recovery').cancel(self)
        self:cancelAnnotationPrefetch()
        self.downloader:cancelPrefetch("setting_disabled")
    elseif self._current_weread_book_id then
        local book_id = self._current_weread_book_id
        UIManager:scheduleIn(0.1, function()
            if self._current_weread_book_id == book_id then self:maybePrefetchNextChapter(book_id) end
        end)
    end
    if touchmenu_instance then touchmenu_instance:updateItems() end
end

function M:getSettingsMenuItems()
    return {
        {
            text = _("Bookshelf view"),
            sub_item_table_func = function()
                local function set_view_mode(mode)
                    return function(touchmenu_instance)
                        local shelf = self.settings:get("shelf")
                        shelf.view_mode = mode
                        self.settings:set("shelf", shelf)
                        self.settings:flush()
                        self.shelf_view_pages = { books = 1, public_account = 1 }
                        if touchmenu_instance then touchmenu_instance:updateItems() end
                    end
                end
                local function set_list_browsing(paginated)
                    return function(touchmenu_instance)
                        local shelf = self.settings:get("shelf")
                        shelf.paginated = paginated
                        self.settings:set("shelf", shelf)
                        self.settings:flush()
                        self.shelf_view_pages = { books = 1, public_account = 1 }
                        if touchmenu_instance then touchmenu_instance:updateItems() end
                    end
                end
                return {
                    {
                        text = _("List view"),
                        checked_func = function()
                            return self.settings:get("shelf").view_mode ~= "cover"
                        end,
                        keep_menu_open = true,
                        callback = self:safeCallback(_("List view"), set_view_mode("list")),
                    },
                    {
                        text = _("Cover view"),
                        checked_func = function()
                            return self.settings:get("shelf").view_mode == "cover"
                        end,
                        keep_menu_open = true,
                        callback = self:safeCallback(_("Cover view"), set_view_mode("cover")),
                    },
                    {
                        text = _("List browsing"),
                        separator = true,
                        enabled_func = function()
                            return self.settings:get("shelf").view_mode ~= "cover"
                        end,
                        sub_item_table_func = function()
                            return {
                                {
                                    text = _("Page mode"),
                                    checked_func = function()
                                        return self.settings:get("shelf").paginated ~= false
                                    end,
                                    keep_menu_open = true,
                                    callback = self:safeCallback(
                                        _("Page mode"), set_list_browsing(true)),
                                },
                                {
                                    text = _("Continuous scrolling"),
                                    checked_func = function()
                                        return self.settings:get("shelf").paginated == false
                                    end,
                                    keep_menu_open = true,
                                    callback = self:safeCallback(
                                        _("Continuous scrolling"), set_list_browsing(false)),
                                },
                            }
                        end,
                    },
                    {
                        text = _("Tap to read on bookshelf"),
                        checked_func = function()
                            return self.settings:get("shelf").tap_to_read == true
                        end,
                        keep_menu_open = true,
                        callback = self:safeCallback(_("Tap to read on bookshelf"), function(touchmenu_instance)
                            local shelf = self.settings:get("shelf")
                            shelf.tap_to_read = shelf.tap_to_read ~= true
                            self.settings:set("shelf", shelf)
                            self.settings:flush()
                            if touchmenu_instance then touchmenu_instance:updateItems() end
                        end),
                    },
                }
            end,
        },
        {
            text = _("Home layout"),
            callback = self:safeCallback(_("Home layout"), function() self:showHomeLayoutSettings() end),
        },
        {
            text = _("Prefer reading E-Ink chapters"),
            help_text = _("Use E-Ink chapters when opening a book without a local reading position or usable copy. E-Ink authorization is required."),
            keep_menu_open = true,
            checked_func = function() return self.settings:get('prefer_eink_chapters') == true end,
            callback = self:safeCallback(_("Prefer reading E-Ink chapters"), function(touchmenu_instance)
                self.settings:set('prefer_eink_chapters', self.settings:get('prefer_eink_chapters') ~= true)
                self.settings:flush()
                if touchmenu_instance then touchmenu_instance:updateItems() end
            end),
        },
        {
            text = _("Cache management"),
            sub_item_table_func = function()
                return {
                    {
                        text = ServicePolicy.allows_legacy(self.settings) and _("Scan and match local books")
                            or _("Find moved downloads"),
                        keep_menu_open = true,
                        callback = self:safeCallback(_("Scan and match local books"), function()
                            self:confirmScanLocalCache()
                        end),
                    },
                    {
                        text = _("Cache cleanup"),
                        keep_menu_open = true,
                        callback = self:safeCallback(_("Cache cleanup"), function()
                            self:showCacheManagement()
                        end),
                    },
                    {
                        text_func = function()
                            return T(_("Cache directory: %1"), BD.dirpath(self.settings:get_download_dir()))
                        end,
                        enabled_func = function() return not self.settings.mock_endpoint end,
                        keep_menu_open = true,
                        callback = self:safeCallback(_("Cache directory"), function(touchmenu_instance)
                            self:showDownloadDirPicker(touchmenu_instance)
                        end),
                    },
                }
            end,
        },
        {
            text = _("Progress management"),
            sub_item_table_func = function()
                return {
                    {
                        text = _("Pull progress on open"),
                        keep_menu_open = true,
                        check_callback_updates_menu = true,
                        checked_func = function()
                            return self.settings:get("sync").pull_on_open == true
                        end,
                        callback = self:safeCallback(_("Pull progress on open"),
                            function(touchmenu_instance)
                                local sync = self.settings:get("sync")
                                sync.pull_on_open = not (sync.pull_on_open == true)
                                self.settings:set("sync", sync)
                                self.settings:flush()
                                if touchmenu_instance then
                                    touchmenu_instance:updateItems()
                                end
                            end),
                     },
                    {
                        text = _("Upload progress on close"),
                        help_text = _("After checking the cloud, upload changed progress when closing. For E-Ink chapters, sync once in the current reading session first."),
                        keep_menu_open = true,
                        check_callback_updates_menu = true,
                        checked_func = function()
                            return self.settings:get("sync").upload_on_close == true
                        end,
                        callback = self:safeCallback(_("Upload progress on close"),
                            function(touchmenu_instance)
                                local sync = self.settings:get("sync")
                                sync.upload_on_close =
                                    not (sync.upload_on_close == true)
                                self.settings:set("sync", sync)
                                self.settings:flush()
                                if not sync.upload_on_close then
                                    local direct_close=package.loaded['weread.lib.native_direct_close']
                                    if direct_close then direct_close.cancel(self) end
                                end
                                if touchmenu_instance then
                                    touchmenu_instance:updateItems()
                                end
                            end),
                    },
                    {
                        text_func = function()
                            local minutes=ProgressInterval.minutes(self.settings:get("sync").upload_interval_minutes)
                            return T(_("Timed progress sync: %1"),minutes==0 and _("Off") or T(_("Every %1 minutes"),minutes))
                        end,
                        help_text = _("Synchronize changed reading positions after checking the cloud. Sync once first, or enable progress pull on open. For E-Ink chapters, sync once in each reading session. Reading time is controlled separately."),
                        sub_item_table_func = function() return self:getProgressIntervalMenuItems() end,
                    },
                }
            end,
        },
        {
            text = _("Download settings"),
            sub_item_table_func = function()
                return {
                    {
                        text = _("Book images"),
                        keep_menu_open = true,
                        checked_func = function()
                            return self.settings:get("cache").download_book_images
                        end,
                        callback = self:safeCallback(_("Book images"), function()
                            local cache = self.settings:get("cache")
                            cache.download_book_images = not cache.download_book_images
                            self.settings:set("cache", cache)
                            self.settings:flush()
                            logger.info(
                                "image download setting changed:",
                                "target=book",
                                "enabled=", tostring(cache.download_book_images)
                            )
                        end),
                    },
                    {
                        text = _('Experimental E-Ink resources for single chapters'),
                        keep_menu_open = true,
                        checked_func = function()
                            return self.settings:get('cache').native_chapter_resources == true
                        end,
                        callback = self:safeCallback(_('Experimental E-Ink resources for single chapters'), function()
                            local cache = self.settings:get('cache')
                            cache.native_chapter_resources = not cache.native_chapter_resources
                            self.settings:set('cache', cache)
                            self.settings:flush()
                        end),
                    },
                    {
                        text = _('Experimental E-Ink resources for full books'),
                        keep_menu_open = true,
                        checked_func = function()
                            return self.settings:get('cache').native_full_book_resources == true
                        end,
                        callback = self:safeCallback(_('Experimental E-Ink resources for full books'), function()
                            local cache = self.settings:get('cache')
                            cache.native_full_book_resources = not cache.native_full_book_resources
                            self.settings:set('cache', cache)
                            self.settings:flush()
                        end),
                    },
                    {
                        text = _("Public account article images"),
                        keep_menu_open = true,
                        checked_func = function()
                            return self.settings:get("cache").download_mp_images
                        end,
                        check_callback_updates_menu = true,
                        callback = self:safeCallback(_("Public account article images"), function(touchmenu_instance)
                            local cache = self.settings:get("cache")
                            if cache.download_mp_images then
                                self:setMPImageDownload(false)
                                touchmenu_instance:updateItems()
                                return
                            end
                            UIManager:show(ConfirmBox:new{
                                text = _("Downloading public account article images may significantly increase download time. Continue?"),
                                ok_text = _("Confirm"),
                                ok_callback = self:safeCallback(_("Confirm"), function()
                                    self:setMPImageDownload(true)
                                    touchmenu_instance:updateItems()
                                end),
                                cancel_text = _("Cancel"),
                            })
                        end),
                    },
                    {
                        text = _("Chapter prefetch"),
                        sub_item_table_func = function()
                            return {
                                {
                                    text = _("Automatically prefetch next chapter"),
                                    keep_menu_open = true,
                                    check_callback_updates_menu = true,
                                    checked_func = function()
                                        return self.settings:get("cache").auto_prefetch_next_chapter
                                            == true
                                    end,
                                    callback = self:safeCallback(
                                        _("Automatically prefetch next chapter"),
                                        function(touchmenu_instance)
                                            local cache = self.settings:get("cache")
                                            local function apply(enabled)
                                                self:setChapterPrefetchEnabled(enabled, touchmenu_instance)
                                            end

                                            if cache.auto_prefetch_next_chapter == true then
                                                apply(false)
                                                return
                                            end

                                            UIManager:show(ConfirmBox:new{
                                                text = _("Automatic prefetch runs in a background process and uses extra network and storage. Enable it?"),
                                                ok_text = _("Confirm"),
                                                ok_callback = self:safeCallback(
                                                    _("Confirm"), function()
                                                        apply(true)
                                                    end),
                                                cancel_text = _("Cancel"),
                                            })
                                        end),
                                },
                                {
                                    text = _("Prefetch underlines and thoughts"),
                                    keep_menu_open = true,
                                    check_callback_updates_menu = true,
                                    enabled_func = function()
                                        return self.settings:get("cache").auto_prefetch_next_chapter
                                            == true
                                    end,
                                    checked_func = function()
                                        return self:isAnnotationPrefetchEnabled()
                                    end,
                                    callback = self:safeCallback(
                                        _("Prefetch underlines and thoughts"),
                                        function(touchmenu_instance)
                                            local function apply(enabled)
                                                self:setAnnotationPrefetchEnabled(enabled)
                                                if touchmenu_instance then
                                                    touchmenu_instance:updateItems()
                                                end
                                            end
                                            if self:isAnnotationPrefetchEnabled() then
                                                apply(false)
                                                return
                                            end
                                            UIManager:show(ConfirmBox:new{
                                                text = _("Prefetching underlines and thoughts adds extra requests and may significantly increase prefetch time. Continue?"),
                                                ok_text = _("Confirm"),
                                                ok_callback = self:safeCallback(
                                                    _("Confirm"), function() apply(true) end),
                                                cancel_text = _("Cancel"),
                                            })
                                        end),
                                },
                                {
                                    text = _("Show prefetch notifications"),
                                    keep_menu_open = true,
                                    check_callback_updates_menu = true,
                                    enabled_func = function()
                                        return self.settings:get("cache").auto_prefetch_next_chapter
                                            == true
                                    end,
                                    checked_func = function()
                                        return self.settings:get("cache").show_prefetch_notifications
                                            ~= false
                                    end,
                                    callback = self:safeCallback(
                                        _("Show prefetch notifications"),
                                        function(touchmenu_instance)
                                            local cache = self.settings:get("cache")
                                            cache.show_prefetch_notifications =
                                                not (cache.show_prefetch_notifications ~= false)
                                            self.settings:set("cache", cache)
                                            self.settings:flush()
                                            if touchmenu_instance then
                                                touchmenu_instance:updateItems()
                                            end
                                        end),
                                },
                            }
                        end,
                    },
                }
            end,
        },
        {
            text = _("Underline settings"),
            sub_item_table_func = function()
                return {
                    {
                        text = _("Ignore edge taps on underlines"),
                        checked_func = function()
                            return self.settings:get("cache").ignore_edge_thought_taps ~= false
                        end,
                        keep_menu_open = true,
                        callback = self:safeCallback(_("Ignore edge taps on underlines"), function(touchmenu_instance)
                            local cache = self.settings:get("cache")
                            cache.ignore_edge_thought_taps = not (cache.ignore_edge_thought_taps ~= false)
                            self.settings:set("cache", cache)
                            self.settings:flush()
                            logger.info(
                                "ignore_edge_thought_taps changed:",
                                "enabled=", tostring(cache.ignore_edge_thought_taps)
                            )
                            if touchmenu_instance then
                                touchmenu_instance:updateItems()
                            end
                        end),
                    },
                    {
                        text_func = function()
                            local ratio = tonumber(self.settings:get("cache").edge_tap_ratio) or 0.20
                            return T(_("Edge zone: %1%"), math.floor(ratio * 100 + 0.5))
                        end,
                        enabled_func = function()
                            return self.settings:get("cache").ignore_edge_thought_taps ~= false
                        end,
                        keep_menu_open = true,
                        callback = self:safeCallback(_("Edge zone"), function(touchmenu_instance)
                            self:showEdgeTapRatioPicker(touchmenu_instance)
                        end),
                    },
                    {
                        text = _("Thought popup settings"),
                        sub_item_table_func = function()
                            return {
                                {
                                    text_func = function()
                                        local position = self.settings:get("thought_popup").position or "center"
                                        return T(_("Position: %1"),
                                            position == "center" and _("Center") or _("Bottom"))
                                    end,
                                    keep_menu_open = true,
                                    callback = self:safeCallback(_("Thought popup position"), function(touchmenu_instance)
                                        self:showThoughtPopupPositionPicker(touchmenu_instance)
                                    end),
                                },
                                {
                                    text_func = function()
                                        local height = tonumber(self.settings:get("thought_popup").height_ratio) or 0.70
                                        return T(_("Height: %1%"), math.floor(height * 100 + 0.5))
                                    end,
                                    keep_menu_open = true,
                                    callback = self:safeCallback(_("Thought popup height"), function(touchmenu_instance)
                                        self:showThoughtPopupHeightPicker(touchmenu_instance)
                                    end),
                                },
                                {
                                    text_func = function()
                                        local ratio = tonumber(self.settings:get("thought_popup").width_ratio) or 0.8
                                        return T(_("Width: %1%"), math.floor(ratio * 100 + 0.5))
                                    end,
                                    enabled_func = function()
                                        return (self.settings:get("thought_popup").position or "center") == "center"
                                    end,
                                    keep_menu_open = true,
                                    callback = self:safeCallback(_("Thought popup width"), function(touchmenu_instance)
                                        self:showThoughtPopupWidthPicker(touchmenu_instance)
                                    end),
                                },
                                {
                                    text = _("Font size"),
                                    keep_menu_open = true,
                                    callback = self:safeCallback(_("Thought popup font size"), function()
                                        self:showThoughtPopupFontSizePicker()
                                    end),
                                },
                                {
                                    text_func = function()
                                        local contrast = tonumber(self.settings:get("thought_popup").contrast) or 9
                                        if contrast == 9 then
                                            return _("Font contrast: Pure black (default)")
                                        end
                                        return T(_("Font contrast: %1"),
                                            (contrast > 0 and "+" or "") .. tostring(contrast))
                                    end,
                                    keep_menu_open = true,
                                    callback = self:safeCallback(_("Thought popup font contrast"), function(touchmenu_instance)
                                        self:showThoughtPopupContrastPicker(touchmenu_instance)
                                    end),
                                },
                                {
                                    text = _("Tap left/right to turn pages"),
                                    checked_func = function()
                                        return self.settings:get("thought_popup").tap_to_page == true
                                    end,
                                    keep_menu_open = true,
                                    callback = self:safeCallback(_("Thought popup: tap left/right to turn pages"), function(touchmenu_instance)
                                        local thought_popup = self.settings:get("thought_popup")
                                        thought_popup.tap_to_page = not (thought_popup.tap_to_page == true)
                                        self.settings:set("thought_popup", thought_popup)
                                        self.settings:flush()
                                        logger.info("thought popup tap_to_page changed:",
                                            "enabled=", tostring(thought_popup.tap_to_page))
                                        if touchmenu_instance then
                                            touchmenu_instance:updateItems()
                                        end
                                    end),
                                },
                            }
                        end,
                    },
                }
            end,
        },
        {
            text = _("Account management"),
            sub_item_table_func = function()
                return {
                    {
                        text = _("Account status"),
                        keep_menu_open = true,
                        callback = self:safeCallback(_("Account status"), function()
                            self:showAccountStatus()
                        end),
                    },
                    {
                        text = _("Clear account data"),
                        enabled_func = function() return not self.settings.mock_endpoint end,
                        keep_menu_open = true,
                        callback = self:safeCallback(_("Clear account data"), function()
                            self:confirmClearAccount()
                        end),
                    },
                }
            end,
        },
        {
            text = _("Advanced options"),
            sub_item_table_func = function()
                return {
                    require('weread.ui.startup_patch').entry(self),
                    {
                        text = _("Mock service"),
                        sub_item_table_func = function() return self:getMockMenuItems() end,
                    },
                }
            end,
        },
        {
            text = _("About"),
            sub_item_table_func = function()
                return self:getAboutMenuItems()
            end,
        },
    }
end

function M:getMockMenuItems()
    local Environment = require("weread.lib.mock_environment")
    local function save(config, menu)
        local ok, err = Environment.save(config)
        if not ok then self:showInfo(_(err)); return end
        if menu then menu:updateItems() end
        self:showInfo(_("Saved. Restart KOReader to apply. Until then, the current environment remains active."))
    end
    local function edit(key, title, menu)
        local config = Environment.read()
        local InputDialog = require("ui/widget/inputdialog")
        local dialog
        dialog = InputDialog:new{
            title = title,
            input = tostring(config[key]),
            input_type = key == "port" and "number" or "text",
            buttons = { {
                { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
                { text = _("Save"), is_enter_default = true, callback = function()
                    config[key] = dialog:getInputText():match("^%s*(.-)%s*$")
                    local endpoint, err = Environment.endpoint(config)
                    if not endpoint then self:showInfo(_(err)); return end
                    UIManager:close(dialog)
                    save(config, menu)
                end },
            } },
        }
        self:showInputDialog(dialog)
    end
    return {
        {
            text = self.settings.mock_endpoint and T(_("Active: Mock · %1"), self.settings.mock_endpoint)
                or _("Active: Real WeRead service"),
            enabled = false,
        },
        {
            text = _("Enable mock after restart"),
            checked_func = function() return Environment.read().enabled end,
            keep_menu_open = true,
            callback = function(menu)
                local config = Environment.read()
                config.enabled = not config.enabled
                save(config, menu)
            end,
        },
        {
            text_func = function() return T(_("Server IP: %1"), Environment.read().host) end,
            keep_menu_open = true,
            callback = function(menu) edit("host", _("Mock server IP"), menu) end,
        },
        {
            text_func = function() return T(_("Server port: %1"), Environment.read().port) end,
            keep_menu_open = true,
            callback = function(menu) edit("port", _("Mock server port"), menu) end,
        },
        {
            text = _("Test connection"),
            keep_menu_open = true,
            callback = function()
                local config = Environment.read()
                local Trapper = require("ui/trapper")
                Trapper:wrap(function()
                    local completed, result = Trapper:dismissableRunInSubprocess(function()
                        local ok, value = pcall(function()
                            return require("weread.lib.client"):test_mock_connection(config)
                        end)
                        return { ok = ok, value = value }
                    end, _("Testing mock connection..."))
                    if not completed then return end
                    if result and result.ok then
                        self:showInfo(T(_("Mock connection succeeded: %1"), result.value))
                    else
                        logger.warn("mock connection failed:", result and tostring(result.value) or "unknown")
                        self:showInfo(T(_("Mock connection failed: %1\nCheck the IP, port, Wi-Fi and server. No fallback to the real service."),
                            Environment.endpoint(config) or tostring(config.host)))
                    end
                end)
            end,
        },
    }
end

-- Open the local WeRead collection.
-- From FileManager: open in place. From the reader: leave the book first and
-- open via FileManager — showing the collection on top of ReaderUI leaves the
-- document underneath, so navigating up/closing the shelf drops back into it.
function M:showWereadCollection()
    local COLLECTION_NAME = self.settings.collection_name or "weread"
    local FileManager = require("apps/filemanager/filemanager")
    local ReadCollection = require("readcollection")

    if not ReadCollection.coll then
        ReadCollection:_read()
    end
    if not ReadCollection.coll[COLLECTION_NAME] then
        ReadCollection:addCollection(COLLECTION_NAME)
        ReadCollection:write({ [COLLECTION_NAME] = true })
    end

    local fm = FileManager.instance
    if fm and fm.collections then
        fm.collections:onShowColl(COLLECTION_NAME)
        return
    end
    if self.ui and self.ui.document and self.ui.showFileManager then
        local file = self.ui.document.file
        self.ui:onClose()
        self.ui:showFileManager(file)
        UIManager:scheduleIn(0.1, function()
            local fm2 = FileManager.instance
            if fm2 and fm2.collections then
                fm2.collections:onShowColl(COLLECTION_NAME)
            end
        end)
        return
    end
    if self.ui and self.ui.collections then
        self.ui.collections:onShowColl(COLLECTION_NAME)
    end
end

function M:showAbout()
    UIManager:show(InfoMessage:new{
        text = T(_("WeRead for KOReader v%1\n\nAn unofficial plugin for reading WeRead books in KOReader.\n\nProject: https://github.com/szxypi/weread.koplugin\nOriginal project: https://github.com/finlater/weread.koplugin\nLicense: AGPL-3.0"), self.version),
    })
end

function M:getAboutMenuItems()
    local items = {
        {
            text = T(_("Version %1"), self.version),
            keep_menu_open = true,
            callback = function()
                self:showAbout()
            end,
        },
        {
            text = T(_("Original author: %1"), "finlater"),
            keep_menu_open = true,
            callback = function()
                UIManager:show(InfoMessage:new{
                    text = "finlater\n\nhttps://github.com/finlater",
                })
            end,
        },
    }
    for _, item in ipairs(self:getUpdateMenuItems()) do
        items[#items + 1] = item
    end
    return items
end

function M:getUpdateMenuItems()
    local items = {}
    local available = self.updater:available_version()
    if available then
        table.insert(items, {
            text = T(_("Update to v%1"), available),
            keep_menu_open = true,
            callback = self:safeCallback(_("Update plugin"), function()
                self.updater:show_cached_update()
            end),
        })
    else
        table.insert(items, {
            text = _("Check for updates"),
            keep_menu_open = true,
            callback = self:safeCallback(_("Check for updates"), function()
                self.updater:check(true)
            end),
        })
    end
    table.insert(items, {
        text = _("Automatically check once an hour"),
        keep_menu_open = true,
        check_callback_updates_menu = true,
        checked_func = function()
            return self.settings:get("update").auto_check == true
        end,
        callback = self:safeCallback(_("Automatically check once an hour"),
            function(touchmenu_instance)
                local update = self.settings:get("update")
                update.auto_check = not (update.auto_check == true)
                self.settings:set("update", update)
                self.settings:flush()
                if update.auto_check then self.updater:schedule_auto_check() end
                if touchmenu_instance then touchmenu_instance:updateItems() end
            end),
    })
    table.insert(items, {
        text = _("Prefer proxy for updates"),
        keep_menu_open = true,
        check_callback_updates_menu = true,
        checked_func = function()
            return self.settings:get("update").prefer_proxy == true
        end,
        callback = self:safeCallback(_("Prefer proxy for updates"),
            function(touchmenu_instance)
                local update = self.settings:get("update")
                local function apply(enabled)
                    update.prefer_proxy = enabled
                    self.settings:set("update", update)
                    self.settings:flush()
                    if touchmenu_instance then touchmenu_instance:updateItems() end
                end
                if update.prefer_proxy == true then
                    apply(false)
                    return
                end
                UIManager:show(ConfirmBox:new{
                    text = _("Update proxies are third-party services. They can see update requests and may be unavailable without notice. Release packages will still be verified before installation. Prefer proxies?"),
                    ok_text = _("Enable"),
                    cancel_text = _("Cancel"),
                    ok_callback = function() apply(true) end,
                })
            end),
    })
    return items
end

-- Let the user set the thought popup height as a percentage of the screen.
function M:showThoughtPopupHeightPicker(touchmenu_instance)
    local SpinWidget = require("ui/widget/spinwidget")
    local current = math.floor((tonumber(self.settings:get("thought_popup").height_ratio) or 0.70) * 100)
    local spin = SpinWidget:new{
        value = current,
        value_min = 20,
        value_max = 90,
        value_step = 5,
        precision = "%d%%",
        ok_text = _("Set height"),
        title_text = _("Thought popup height"),
        info_text = _("Set the thought popup height as a percentage of the screen height (20%-90%)."),
        callback = function(spin_widget)
            local thought_popup = self.settings:get("thought_popup")
            thought_popup.height_ratio = spin_widget.value / 100
            self.settings:set("thought_popup", thought_popup)
            self.settings:flush()
            logger.info("thought popup height changed:",
                "ratio=", tostring(thought_popup.height_ratio))
            if touchmenu_instance then
                touchmenu_instance:updateItems()
            end
        end,
    }
    UIManager:show(spin)
end

-- Set the thought popup font size: a fixed absolute size or a size relative
-- to the document font. Mirrors KOReader's footnote popup font size setting
-- (frontend/apps/reader/modules/readerlink.lua).
function M:showThoughtPopupFontSizePicker()
    local Screen = require("device").screen
    local thought_popup = self.settings:get("thought_popup")
    local spin_widget
    local get_font_size_widget
    get_font_size_widget = function(show_absolute_font_size_widget)
        local SpinWidget = require("ui/widget/spinwidget")
        if show_absolute_font_size_widget then
            spin_widget = SpinWidget:new{
                width = math.floor(Screen:getWidth() * 0.75),
                value = tonumber(thought_popup.font_size)
                        or Screen:scaleBySize((self.ui
                            and self.ui.document
                            and self.ui.document.configurable
                            and self.ui.document.configurable.font_size) or 18),
                value_min = 12,
                value_max = 255,
                precision = "%d",
                ok_text = _("Set font size"),
                title_text = _("Thought popup font size"),
                info_text = _([[
The thought popup font adjusts to the font size you've set for the document, but you can specify here a fixed absolute font size to be used instead.]]),
                callback = function(spin)
                    local tp = self.settings:get("thought_popup")
                    tp.font_size = spin.value
                    tp.font_size_relative = nil
                    self.settings:set("thought_popup", tp)
                    self.settings:flush()
                    logger.info("thought popup font size changed:", "absolute=", spin.value)
                end,
                extra_text = _("Set a relative font size instead"),
                extra_callback = function()
                    UIManager:close(spin_widget)
                    spin_widget = get_font_size_widget(false)
                    UIManager:show(spin_widget)
                end,
            }
        else
            spin_widget = SpinWidget:new{
                width = math.floor(Screen:getWidth() * 0.75),
                value = tonumber(thought_popup.font_size_relative) or 0,
                value_min = -10,
                value_max = 5,
                precision = "%+d",
                ok_text = _("Set font size"),
                title_text = _("Thought popup font size"),
                info_text = _([[
The thought popup font adjusts to the font size you've set for the document.
You can specify here how much smaller or larger it should be relative to the document font size.
A negative value will make it smaller, while a positive one will make it larger.
The default value is 0, which matches the document font size.]]),
                callback = function(spin)
                    local tp = self.settings:get("thought_popup")
                    tp.font_size_relative = spin.value
                    tp.font_size = nil
                    self.settings:set("thought_popup", tp)
                    self.settings:flush()
                    logger.info("thought popup font size changed:", "relative=", spin.value)
                end,
                extra_text = _("Set an absolute font size instead"),
                extra_callback = function()
                    UIManager:close(spin_widget)
                    spin_widget = get_font_size_widget(true)
                    UIManager:show(spin_widget)
                end,
            }
        end
        return spin_widget
    end
    spin_widget = get_font_size_widget(thought_popup.font_size ~= nil)
    UIManager:show(spin_widget)
end

-- Set the thought popup text contrast: positive values darken the text,
-- negative values lighten it (+9 = the default pure black rendering).
function M:showThoughtPopupContrastPicker(touchmenu_instance)
    local SpinWidget = require("ui/widget/spinwidget")
    local current = tonumber(self.settings:get("thought_popup").contrast) or 9
    local spin = SpinWidget:new{
        value = current,
        value_min = -3,
        value_max = 9,
        precision = "%+d",
        ok_text = _("Set contrast"),
        title_text = _("Thought popup font contrast"),
        info_text = _([[
The thought popup text is pure black by default (maximum contrast). Lower the contrast to render it in lighter gray shades.]]),
        callback = function(spin_widget)
            local thought_popup = self.settings:get("thought_popup")
            thought_popup.contrast = spin_widget.value
            self.settings:set("thought_popup", thought_popup)
            self.settings:flush()
            logger.info("thought popup contrast changed:",
                "contrast=", tostring(thought_popup.contrast))
            if touchmenu_instance then
                touchmenu_instance:updateItems()
            end
        end,
    }
    UIManager:show(spin)
end

-- Let the user choose where the thought popup appears: bottom (the solid-line
-- bar) or centered (the TextViewer-style window with page buttons).
function M:showThoughtPopupPositionPicker(touchmenu_instance)
    local current = self.settings:get("thought_popup").position or "center"
    local buttons = {}
    for _i, choice in ipairs({
        { key = "bottom", label = _("Bottom") },
        { key = "center", label = _("Center") },
    }) do
        local label = choice.label
        if choice.key == current then
            label = label .. "  ✓"
        end
        table.insert(buttons, {
            {
                text = label,
                callback = function()
                    UIManager:close(self._thought_popup_position_dialog)
                    self._thought_popup_position_dialog = nil
                    local thought_popup = self.settings:get("thought_popup")
                    thought_popup.position = choice.key
                    self.settings:set("thought_popup", thought_popup)
                    self.settings:flush()
                    logger.info("thought popup position changed:",
                        "position=", tostring(thought_popup.position))
                    -- Close any open popup; the next open uses the new position.
                    ThoughtPopup.closeVisible()
                    if touchmenu_instance then
                        touchmenu_instance:updateItems()
                    end
                end,
            },
        })
    end
    table.insert(buttons, {
        {
            text = _("Cancel"),
            callback = function()
                UIManager:close(self._thought_popup_position_dialog)
                self._thought_popup_position_dialog = nil
            end,
        },
    })
    self._thought_popup_position_dialog = ButtonDialog:new{
        title = _("Thought popup position"),
        buttons = buttons,
    }
    UIManager:show(self._thought_popup_position_dialog)
end

-- Set the centered thought popup width as a percentage of the screen width.
-- Only meaningful when the popup position is "center".
function M:showThoughtPopupWidthPicker(touchmenu_instance)
    local SpinWidget = require("ui/widget/spinwidget")
    local current = math.floor((tonumber(self.settings:get("thought_popup").width_ratio) or 0.8) * 100)
    local spin = SpinWidget:new{
        value = current,
        value_min = 40,
        value_max = 100,
        value_step = 5,
        precision = "%d%%",
        ok_text = _("Set width"),
        title_text = _("Thought popup width"),
        info_text = _("Set the centered thought popup width as a percentage of the screen width (40%-100%)."),
        callback = function(spin_widget)
            local thought_popup = self.settings:get("thought_popup")
            thought_popup.width_ratio = spin_widget.value / 100
            self.settings:set("thought_popup", thought_popup)
            self.settings:flush()
            logger.info("thought popup width changed:",
                "ratio=", tostring(thought_popup.width_ratio))
            if touchmenu_instance then
                touchmenu_instance:updateItems()
            end
        end,
    }
    UIManager:show(spin)
end

-- Let the user pick how wide the left/right page-turn edge zone is (percent of
-- screen width on each side). Only used when ignore_edge_thought_taps is on.
function M:showEdgeTapRatioPicker(touchmenu_instance)
    local choices = { 0.10, 0.15, 0.20, 0.25, 0.30, 0.40 }
    local current = tonumber(self.settings:get("cache").edge_tap_ratio) or 0.20
    local buttons = {}
    for _i, ratio in ipairs(choices) do
        local pct = math.floor(ratio * 100 + 0.5)
        local label = T(_("%1%"), pct)
        if math.abs(ratio - current) < 0.001 then
            label = label .. "  ✓"
        end
        table.insert(buttons, {
            {
                text = label,
                callback = function()
                    UIManager:close(self._edge_ratio_dialog)
                    self._edge_ratio_dialog = nil
                    local cache = self.settings:get("cache")
                    cache.edge_tap_ratio = ratio
                    self.settings:set("cache", cache)
                    self.settings:flush()
                    logger.info("edge_tap_ratio changed:", "ratio=", tostring(ratio))
                    if touchmenu_instance then
                        touchmenu_instance:updateItems()
                    end
                end,
            },
        })
    end
    table.insert(buttons, {
        {
            text = _("Cancel"),
            callback = function()
                UIManager:close(self._edge_ratio_dialog)
                self._edge_ratio_dialog = nil
            end,
        },
    })
    self._edge_ratio_dialog = ButtonDialog:new{
        title = _("Edge zone width (each side)"),
        buttons = buttons,
    }
    UIManager:show(self._edge_ratio_dialog)
end

function M:getProgressIntervalMenuItems()
    local items={}
    for _i,minutes in ipairs({0,1,5,10,15,30,60}) do
        local label=minutes==0 and _("Off") or T(_("Every %1 minutes"),minutes)
        items[#items+1]={text=label,keep_menu_open=true,check_callback_updates_menu=true,
            checked_func=function()
                return ProgressInterval.minutes(self.settings:get("sync").upload_interval_minutes)==minutes
            end,
            callback=self:safeCallback(label,function(menu)
                local config=self.settings:get("sync")
                if ProgressInterval.minutes(config.upload_interval_minutes)==minutes then return end
                config.upload_interval_minutes=minutes
                self.settings:set("sync",config);self.settings:flush()
                if self.progress_sync then self.progress_sync.interval:reschedule() end
                local direct=package.loaded['weread.lib.native_direct_interval'];if direct then direct.on_settings_changed(self) end
                if menu then menu:updateItems() end
            end)}
    end
    return items
end

return M
