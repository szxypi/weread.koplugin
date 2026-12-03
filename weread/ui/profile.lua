local Data = require("weread.lib.profile")
local Source = require("weread.lib.statistics_source")
local Recovery = require("weread.lib.native_read_recovery")
local Request = require("weread.ui.statistics_request")
local AccountName = require("weread.lib.profile_account")
local NetworkLink = require("weread.lib.network_link")
local PluginUtil = require("weread.lib.plugin_util")
local Scope = require("weread.ui.page_scope")
local ServicePolicy = require("weread.lib.service_policy")
local Popup = require("weread.ui.shelf_popup")
local UIManager = require("ui/uimanager")
local _ = PluginUtil.tr
local M = {}

function M:cancelProfileRefresh()
    local request = self.profile_request
    self.profile_request = nil
    if request then
        if self.profile_worker then self.profile_worker:cancel() end
        Recovery.cancel(self, request)
    end
    if self.profile_name_request then
        self.profile_name_request = nil
        if self.profile_name_worker then self.profile_name_worker:cancel() end
    end
end

function M:showProfile()
    if self.shelf_view or self._read_stats_view or self._book_detail_view or self._chapter_list_view then
        self:closeWeReadUI()
    end
    local account = self.settings:get("account", {})
    local scope = self.settings.get_auth_scope and self.settings:get_auth_scope()
    local db = Request.profile_db(self)
    local snapshot, goal, cached_name = db:getProfileOverview()
    local name = type(cached_name)=="table" and scope and cached_name.epoch==scope.epoch
        and AccountName.valid_name(cached_name.name) and cached_name.name or account.name
    local now = os.time()
    local data = Data.build(snapshot, type(goal) == "table" and goal.minutes, now)
    data.account_name = not db:accountKey() and _("Not logged in")
        or AccountName.valid_name(name) and name or _("Unknown account")
    if db ~= self.library_db then data.account_name = _("WeRead Skill") end
    local view, is_current
    local function current() return is_current and is_current() end
    data.navigation = self:discoveryNavigation("profile", current)
    local connected = NetworkLink.available(self)
    data.cached = data.has_data and (not connected or not data.fetched_at
        or now - data.fetched_at >= Data.TTL or now < data.fetched_at)
    if self._profile_view then
        if self._offline_time_review and self._offline_time_review.origin_current then self:closeOfflineTimeUI() end
        local old = self._profile_view
        self._profile_view = nil
        UIManager:close(old)
    end
    view = require("weread.ui.read_stats_view").show(data, {
        on_refresh = Scope.guard(current, function() self:refreshProfileName() self:refreshProfile(false) end),
        on_goal = Scope.guard(current, function() self:showReadingGoal() end),
        on_statistics = Scope.guard(current, function() self:cancelProfileRefresh() self:showReadStats() end),
        on_saved_statistics = Scope.guard(current, function()
            self:cancelProfileRefresh()
            Request.show_saved(self, view, current)
        end),
        on_local_time = Scope.guard(current, function()
            if self._weread_suspended then return end
            self:cancelProfileRefresh()
            self:showOfflineTimeStatus(current)
        end),
        on_close = function()
            require('weread.ui.cached_chapter_open').cancel(self,view)
            Popup.close(view)
            if self._profile_view == view then
                self._profile_view = nil
                self:closeWeReadUI()
            end
        end,
    })
    self._profile_view = view
    is_current = Scope.capture(self, view, "_profile_view", {allow_shelf_snapshot_change=true})
    if connected and (not data.has_data or data.cached) then self:refreshProfile(true) end
    return view
end

-- Refreshing the displayed identity is independent of statistics access and
-- never rewrites the login session or stores a worker's response credentials.
function M:refreshProfileName()
    if not ServicePolicy.allows_legacy(self.settings) or self.profile_name_request
        or not NetworkLink.available(self) then return end
    local account,epoch=self.library_db:accountKey(),self.discovery_epoch or 0
    local scope=self.settings.get_auth_scope and self.settings:get_auth_scope()
    local access=AccountName.capture(self.settings)
    if not account or not scope or not access or not access.web then return end
    if not self.profile_name_worker then
        local ok,worker=pcall(function() return require('weread.lib.memory_worker'):new{scheduler=UIManager,codec=self.client} end)
        if not ok then return end
        self.profile_name_worker=worker
    end
    local marker={};self.profile_name_request=marker
    local function current()
        local now=self.settings:get_auth_scope()
        return self.profile_name_request==marker and self.library_db:accountKey()==account
            and (self.discovery_epoch or 0)==epoch and now and now.vid==scope.vid and now.epoch==scope.epoch
            and AccountName.matches(self.settings,access)
    end
    local ok,started=pcall(self.profile_name_worker.start,self.profile_name_worker,function()
        return {name=AccountName.fetch(self.client,access)}
    end,function(result)
        if not current() then if self.profile_name_request==marker then self.profile_name_request=nil end;return end
        self.profile_name_request=nil
        if not NetworkLink.available(self) then return end
        if type(result)~='table' or not AccountName.valid_name(result.name) then return end
        if not self.library_db:putProfileState('account_name',{name=result.name,epoch=scope.epoch}) then return end
        if self._profile_view and not self._profile_goal_dialog then self:showProfile() end
    end)
    if not ok or not started then self.profile_name_request=nil end
end

function M:refreshProfile(automatic)
    if self.profile_request then return end
    if NetworkLink.protected(self) then
        if not automatic then self:showWeReadDeviceProtection() end
        return
    end
    if not NetworkLink.available(self) then
        if not automatic then self:showOffline(_("Reading statistics")) end
        return
    end
    local access, reason = Source.capture(self.settings)
    if not access then
        if not automatic then
            Request.access_needed(self, reason)
        end
        return
    end
    local db = Request.profile_db(self)
    local account, epoch = db:accountKey(), self.discovery_epoch or 0
    if not account then return end
    if not self.profile_worker then
        local ok, worker = pcall(function()
            return require("weread.lib.memory_worker"):new{scheduler = UIManager,codec = self.client}
        end)
        if not ok then
            if not automatic then self:showInfo(_("Could not refresh reading statistics. Your cached data is kept.")) end
            return
        end
        self.profile_worker = worker
    end
    local marker = {}
    self.profile_request = marker
    local function current_view()
        return self.profile_request == marker and Request.profile_db(self) == db
            and db:accountKey() == account and (self.discovery_epoch or 0) == epoch
    end
    local function current()
        return current_view() and (marker.renewing and Recovery.current(self.settings, access, Source.capture)
            or Source.matches(self.settings, access))
    end
    local launch
    local function complete(result)
        if not current() then
            if self.profile_request == marker then self:cancelProfileRefresh() end
            return
        end
        if not NetworkLink.available(self) then self:cancelProfileRefresh();return end
        if type(result) == "table" and result.native_expired then
            local recovering = Recovery.start(self, marker, access, {capture = Source.capture,is_current = current_view,
                stale = function() if self.profile_request == marker then self:cancelProfileRefresh() end end,
                complete = function(success, renewed)
                    access = renewed
                    if success or renewed.api_key then launch(not success) else complete(nil) end
                end})
            if recovering then return end
        end
        self.profile_request = nil
        if type(result) ~= "table" or not result.ok then
            if not automatic then self:showInfo(_("Could not refresh reading statistics. Your cached data is kept.")) end
            return
        end
        if not db:putProfileState("statistics", result.value) then
            if not automatic then self:showInfo(_("Could not refresh reading statistics. Your cached data is kept.")) end
            return
        end
        if self._profile_view and not self._profile_goal_dialog then self:showProfile() end
    end
    local now = os.time()
    launch = function(skip_native)
        if not current_view() then return end
        if not NetworkLink.available(self) then self:cancelProfileRefresh();return end
        local ok, started = pcall(self.profile_worker.start, self.profile_worker, function()
            local valid, result = pcall(Data.fetch, self.client, {checkCancelled = function()
                if not Source.matches(self.settings, access) then error("statistics/session_changed", 0) end
            end,emit = function() end}, now, access, {
                recover_auth = self.native_renewal ~= nil and not marker.recovery_attempted,skip_native = skip_native,
            })
            return valid and {ok = true,value = result} or {ok = false,native_expired = result == "statistics/native_expired"}
        end, complete)
        if not ok or not started then complete(nil) end
    end
    launch(false)
end

function M:showReadingGoal()
    local db = Request.profile_db(self)
    if not db:accountKey() then Request.access_needed(self, "login_required") return end
    local InputDialog = require("ui/widget/inputdialog")
    local account = db:accountKey()
    local previous = db:getProfileState("goal") or {}
    local dialog
    local function close()
        if self._profile_goal_dialog == dialog then self._profile_goal_dialog = nil end
        UIManager:close(dialog)
        if Request.profile_db(self) == db and db:accountKey() == account and self._profile_view then self:showProfile() end
    end
    dialog = InputDialog:new{
        title = _("Daily goal (this plugin)"),
        input = tostring(previous.minutes or Data.DEFAULT_GOAL), input_type = "number",
        input_hint = _("Minutes per day: 1–1440"),
        buttons = {{
            { text = _("Cancel"), id = "close", callback = close },
            { text = _("Save"), is_enter_default = true, callback = function()
                local minutes = Data.goal(dialog:getInputText())
                if not minutes then self:showInfo(_("Enter a whole number from 1 to 1440.")) return end
                if Request.profile_db(self) ~= db or db:accountKey() ~= account then close() return end
                if not db:putProfileState("goal", { minutes = minutes }) then
                    self:showInfo(_("Could not save the reading goal."))
                    return
                end
                close()
            end },
        }},
    }
    if self._profile_goal_dialog then UIManager:close(self._profile_goal_dialog) end
    self._profile_goal_dialog = dialog
    local on_close = dialog.onCloseWidget
    dialog.onCloseWidget = function(widget)
        if self._profile_goal_dialog == widget then self._profile_goal_dialog = nil end
        if on_close then return on_close(widget) end
    end
    self:showInputDialog(dialog)
end

return M
