-- Shared dialog, network-task, and account UI helpers.
local BD = require("ui/bidi")
local ConfirmBox = require("ui/widget/confirmbox")
local InfoMessage = require("ui/widget/infomessage")
local logger = require("weread.lib.logger")
local Menu = require("ui/widget/menu")
local ServicePolicy = require("weread.lib.service_policy")
local UIManager = require("ui/uimanager")

local PluginUtil = require("weread.lib.plugin_util")
local _ = PluginUtil.tr
local T = PluginUtil.T
local log_error = PluginUtil.log_error
local display_error = PluginUtil.display_error
local unpack_args = PluginUtil.unpack_args

local M = {}

function M:safeCallback(label, callback)
    return function(...)
        local args = { ... }
        local ok, err = xpcall(function()
            local navigation=package.loaded['weread.ui.my_mark_navigation']
            if navigation and navigation.cancel_incoming then navigation.cancel_incoming(self) end
            return callback(unpack_args(args))
        end, debug.traceback)
        if not ok then
            self:closeBusy()
            logger.err("action failed:", label, log_error(err))
            self:showInfo(T(_("%1 failed:\n%2"), label, display_error(err)))
        end
    end
end

function M:showInfo(text)
    UIManager:show(InfoMessage:new{
        text = text,
    })
end

function M:showTransientInfo(text, timeout)
    local message = InfoMessage:new{
        text = text,
        timeout = timeout or 2,
    }
    UIManager:show(message)
    return message
end

function M:showBusy(text, on_cancel)
    self:closeBusy()
    local dialog
    dialog = InfoMessage:new{
        text = text,
        dismissable = on_cancel ~= nil,
        dismiss_callback = function()
            if self.busy_message == dialog and on_cancel then
                self.busy_message = nil
                on_cancel()
            end
        end,
    }
    self.busy_message = dialog
    UIManager:show(self.busy_message)
    self:refreshUI()
end

function M:closeBusy()
    if self.busy_message then
        local dialog = self.busy_message
        self.busy_message = nil
        UIManager:close(dialog)
        -- A parent's CloseWidget callback can cancel its request after child
        -- text buffers are freed, while that parent is still on the stack.
        -- close() queues the repaint; let the event loop finish closing first.
    end
end

function M:refreshUI()
    if UIManager.forceRePaint then
        local ok, err = pcall(function()
            UIManager:forceRePaint()
        end)
        if not ok then
            logger.warn("forceRePaint failed:", log_error(err))
        end
    end
end

function M:showInputDialog(dialog)
    UIManager:show(dialog)
    if dialog.onShowKeyboard then
        local ok, err = pcall(function()
            dialog:onShowKeyboard()
        end)
        if not ok then
            logger.warn("failed to show keyboard:", log_error(err))
        end
    end
end

function M:isNetworkOnline()
    -- The LAN server may be reachable without Internet/DNS connectivity.
    if self.settings and self.settings.mock_endpoint then return self:isNetworkConnected() end
    local ok, NetworkMgr = pcall(require, "ui/network/manager")
    if not ok or not NetworkMgr or not NetworkMgr.isOnline then
        return true
    end
    local ok_online, online = pcall(function()
        return NetworkMgr:isOnline()
    end)
    if not ok_online then
        logger.warn("network status check failed:", log_error(online))
        return true
    end
    return online == true
end

-- Non-blocking connectivity check (interface link state only). Unlike
-- isNetworkOnline() it never resolves DNS, so it is safe on the UI loop.
function M:isNetworkConnected()
    local ok, NetworkMgr = pcall(require, "ui/network/manager")
    if not ok or not NetworkMgr or not NetworkMgr.isConnected then
        return self.settings and self.settings.mock_endpoint and true or self:isNetworkOnline()
    end
    local ok_connected, connected = pcall(function()
        return NetworkMgr:isConnected()
    end)
    if not ok_connected then
        logger.warn("network link check failed:", log_error(connected))
        return true
    end
    return connected == true
end

-- For optional background reads, an unknown link state is not a reason to
-- perform the potentially blocking DNS probe on the UI thread. The actual
-- request still runs in its worker and handles network failures normally.
function M:isNetworkLinkAvailable()
    local ok, NetworkMgr = pcall(require, "ui/network/manager")
    if not ok or not NetworkMgr or type(NetworkMgr.isConnected) ~= "function" then return true end
    return self:isNetworkConnected()
end

function M:showOffline(label)
    self:closeBusy()
    logger.warn("network unavailable:", label)
    self:showInfo(T(_("%1 failed:\n%2"), label, _("No network connection. Please connect Wi-Fi and try again.")))
end

function M:runOnlineTask(label, callback, delay, options)
    local check = options and options.link_only and self.isNetworkLinkAvailable or self.isNetworkOnline
    if not check(self) then
        if not (options and options.silent_offline) then
            self:showOffline(label)
        end
        return false
    end
    UIManager:scheduleIn(delay or 0.1, function()
        local ok, err = xpcall(callback, debug.traceback)
        if not ok then
            self:closeBusy()
            logger.err("network task failed:", label, log_error(err))
            self:showInfo(T(_("%1 failed:\n%2"), label, display_error(err)))
        end
    end)
    return true
end

function M:runNetworkAction(label, action)
    self:runOnlineTask(label, function()
        local ok, result = pcall(action)
        if ok then
            self:showInfo(result or label)
        else
            logger.err("network action failed:", label, log_error(result))
            self:showInfo(T(_("%1 failed:\n%2"), label, display_error(result)))
        end
    end)
end

function M:showList(title, items, empty_text, options)
    if not items or #items == 0 then
        self:showInfo(empty_text or _("No items."))
        return
    end
    options = options or {}
    local menu_options = {
        title = title,
        item_table = items,
        is_borderless = true,
        title_bar_fm_style = true,
        title_bar_left_icon = options.left_icon,
        items_per_page = options.items_per_page,
        subtitle = options.subtitle,
    }
    local menu = options.thought_text and require('weread.ui.thought_text').menu(menu_options) or Menu:new(menu_options)
    if type(options.on_choice) == "function" then
        menu.onMenuChoice = function(_, item) options.on_choice(item); return true end
    end
    UIManager:show(menu)
    if options.initial_page and options.initial_page > 1
        and type(menu.onGotoPage) == "function" then
        UIManager:scheduleIn(0.1, function()
            if menu and type(menu.onGotoPage) == "function" then
                menu:onGotoPage(options.initial_page)
            end
        end)
    end
    return menu
end

function M:showWeReadDeviceProtection()
    self:showInfo(_("This feature requires an unsupported WeRead device login. Account protection keeps it paused. Downloaded books and local notes are still available."))
end

function M:showOfficialAuthorization(touchmenu_instance)
    if ServicePolicy.allows_legacy(self.settings) then return false end
    if touchmenu_instance then self._login_menu_instance = touchmenu_instance end
    require("weread.ui.official_authorization").show(self)
    return true
end

function M:requireLogin(require_cookie, require_api_key, continuation)
    if not ServicePolicy.allows_legacy(self.settings) then
        if require_cookie then
            self:showWeReadDeviceProtection()
            return false
        end
        if require_api_key and not ServicePolicy.valid_api_key(self.settings:get("api_key", "")) then
            self:showOfficialAuthorization()
            return false
        end
        return true
    end
    local missing_cookie = require_cookie and not self.settings:is_cookie_configured()
    local missing_api_key = require_api_key and not self.settings:is_api_configured()
    if not missing_cookie and not missing_api_key then
        return true
    end
    local scope = self.settings.get_auth_scope and self.settings:get_auth_scope()
    local verified_web = self.settings:is_cookie_configured()
        and (not self.settings.get_auth_scope or (scope and self.settings:auth_scope_matches(scope)))
    if missing_api_key and not missing_cookie and verified_web then
        self:showInfo(_("This feature requires WeRead Skill authorization. Your current login still supports the bookshelf and reading. Enable WeRead Skill in the WeRead app settings, then sign in again to load its key."))
        return false
    end
    self:showTransientInfo(_("Please scan the QR code to log in first."), 2)
    UIManager:scheduleIn(0.2, function()
        if continuation then
            local ok,current=pcall(continuation.current)
            if not ok or current~=true then return end
        end
        self.qr_login:start(continuation)
    end)
    return false
end

function M:refreshLoginMenu()
    local menu = self._login_menu_instance
    if menu and type(menu.updateItems) == "function" then
        local ok, err = pcall(function()
            menu:updateItems()
        end)
        if not ok then
            logger.warn("refresh login menu failed:", log_error(err))
        end
    end
    self:refreshUI()
end

function M:renewCookieWithUI()
    return require('weread.ui.web_renewal').manual(self)
end

function M:cancelWebRenewal()
    return require('weread.ui.web_renewal').cancel(self)
end

function M:showAccountStatus()
    if not ServicePolicy.allows_legacy(self.settings) then
        self:showOfficialAuthorization()
        return
    end
    local account = self.settings:get("account", {})
    local account_name = type(account.name) == "string" and account.name or ""
    if account_name == "" then
        account_name = (self.settings:is_cookie_configured() or self.settings:is_api_configured())
            and _("Unknown account") or _("Not logged in")
    end
    local login_method = account.login_method == "qr" and _("QR login") or _("Unknown")
    local cookie_status = self.settings:is_cookie_configured() and _("configured") or _("missing")
    local api_status = self.settings:is_api_configured() and _("configured") or _("missing")
    self:showInfo(T(
        _("Account: %1\nLogin method: %2\nCookie: %3\nOfficial API key: %4\nCache directory:\n%5"),
        account_name,
        login_method,
        cookie_status,
        api_status,
        BD.dirpath(self.settings.cache_dir)
    ))
end

function M:confirmClearAccount()
    UIManager:show(ConfirmBox:new{
        text = _("Clear WeRead login and E-Ink authorization? Cached books will remain."),
        ok_text = _("Clear"),
        ok_callback = self:safeCallback(_("Clear"), function()
            self.qr_login:cancel()
            if self.native_authorization then self.native_authorization:clearForLogout() end
            self.read_report:stop("account_cleared")
            self.settings:reset_account()
            require('weread.ui.web_renewal').clear_for_logout(self)
            if self.onWeReadAccountChanged then
                self:onWeReadAccountChanged()
            end
            self:refreshLoginMenu()
            self:showInfo(_("WeRead account data cleared."))
        end),
    })
end

return M
