-- This file is copied into KOReader's spec/front/unit tree by
-- scripts/run_koreader_integration.sh and runs with KOReader's own Busted setup.
-- luacheck: globals fastforward_ui_events

describe("WeRead plugin integration", function()
    local plugin

    setup(function()
        require("commonrequire")
        disable_plugins()
        load_plugin("weread.koplugin")

        local PluginLoader = require("pluginloader")
        for _, candidate in ipairs(PluginLoader.enabled_plugins) do
            if candidate.name == "weread" then
                plugin = candidate
                break
            end
        end
    end)

    it("is discovered and loaded by KOReader PluginLoader", function()
        assert.is_table(plugin)
        assert.equals("weread", plugin.name)
        assert.equals("WeRead", plugin.fullname)
        assert.is_false(plugin.is_doc_only)
        assert.matches("weread%.koplugin$", plugin.path)
    end)

    it("loads project modules only through the weread namespace", function()
        assert.is_table(package.loaded["weread.lib.client"])
        assert.is_table(package.loaded["weread.lib.settings"])
        assert.is_table(package.loaded["weread.ui.menu"])
        assert.is_nil(package.loaded["lib.client"])
        assert.is_nil(package.loaded["lib.settings"])
        assert.is_nil(package.loaded["ui.menu"])
    end)

    it("opens a local book and blocks live requests even with legacy credentials", function()
        local DataStorage = require("datastorage")
        local lfs = require("libs/libkoreader-lfs")
        -- The pinned Busted runner recreates this profile and sets KO_HOME.
        local profile = lfs.currentdir() .. "/spec/run"
        assert.equals(profile, os.getenv("KO_HOME"))
        assert.equals(profile, DataStorage:getDataDir())
        assert.equals(profile, DataStorage:getFullDataDir())
        local settings_dir = profile .. "/settings"
        assert.is_nil(lfs.attributes(settings_dir .. "/weread.lua"))
        assert.is_nil(lfs.attributes(settings_dir .. "/weread.lua.old"))
        assert.is_nil(lfs.attributes(settings_dir .. "/weread-environment.lua"))
        if not lfs.attributes(settings_dir, "mode") then
            assert(lfs.mkdir(settings_dir))
        end

        local http = require("socket.http")
        local https = require("ssl.https")
        local socket = require("socket")
        local original_request, original_proxy, original_https = http.request, http.PROXY, https.request
        local original_tcp, original_tcp4, original_tcp6 = socket.tcp, socket.tcp4, socket.tcp6
        local original_path = package.path
        local is_online, is_connected = plugin.isNetworkOnline, plugin.isNetworkConnected
        local attempts = 0
        local function forbid_network()
            attempts = attempts + 1
            error("unexpected network call in local-only KOReader profile")
        end

        http.request, http.PROXY, https.request = forbid_network, nil, forbid_network
        socket.tcp, socket.tcp4, socket.tcp6 = forbid_network, forbid_network, forbid_network
        package.path = plugin.path .. "/?.lua;" .. package.path
        -- Model a connected device. The test must exercise protection rather
        -- than get a false pass from KOReader seeing the network as unavailable.
        plugin.isNetworkOnline = function() return true end
        plugin.isNetworkConnected = plugin.isNetworkOnline

        local ok, err = xpcall(function()
            local key = "wrk-xxxxxxxx-integration-fixture"
            local Settings = require("weread.lib.settings")
            local settings = Settings:new()
            assert.is_nil(settings.mock_endpoint)
            assert.is_true(settings:update_auth{
                api_key = key,
                cookies = { wr_vid = "900000", wr_skey = "integration-cookie-fixture" },
                account = { user_vid = "900000", name = "Synthetic integration profile" },
            })
            settings:set("read_report", {
                enabled = true, mode = "manual", book_id = "900001", report_on_open = false,
            })
            settings:set("update", { auto_check = false })
            settings:flush()

            local path = profile .. "/local-book.html"
            local fixture = assert(io.open(path, "w"))
            assert(fixture:write("<html><body><h1>Synthetic local book</h1>",
                string.rep("<p>Page text from a local book.</p>", 180), "</body></html>"))
            assert(fixture:close())
            local document = assert(require("document/documentregistry"):openDocument(path))
            local reader = require("apps/reader/readerui"):new{
                dimen = require("device").screen:getSize(), document = document,
            }
            local instance = assert(reader.weread)
            local UIManager = require("ui/uimanager")
            UIManager:show(reader)
            fastforward_ui_events()
            assert.is_true(document:getPageCount() > 1)
            reader.rolling:onGotoPage(2)
            fastforward_ui_events()
            assert.equals(2, reader:getCurrentPage())

            local open_label = require("weread.lib.i18n").tr("Open local EPUB")
            local open_epub
            for _, item in ipairs(instance:getMainMenuItems()) do
                if item.text == open_label then open_epub = item.callback; break end
            end
            assert.is_function(open_epub)
            open_epub()
            local chooser = UIManager:getTopmostVisibleWidget()
            assert.is_true(chooser.select_file)
            assert.is_true(chooser.file_filter("example.EPUB"))
            assert.is_false(chooser.file_filter("example.txt"))
            chooser:onClose()
            assert.equals(reader, UIManager:getTopmostVisibleWidget())
            assert.equals(2, reader:getCurrentPage())

            assert.is_true(instance:onShowWeReadDeviceLibrary())
            local library_menu = assert(instance._device_library.menu)
            assert.equals(library_menu, UIManager:getTopmostVisibleWidget())
            local select_folder = library_menu.item_table[1]
            assert.equals("choose", select_folder.action)
            library_menu:onMenuSelect(select_folder)
            local folder_picker = assert(library_menu._shelf_popup)
            assert.is_true(folder_picker.select_directory)
            assert.is_false(folder_picker.select_file)
            folder_picker:onClose()
            assert.equals(library_menu, UIManager:getTopmostVisibleWidget())
            library_menu:onClose()
            assert.equals(reader, UIManager:getTopmostVisibleWidget())
            assert.equals(2, reader:getCurrentPage())

            local favorites = require("weread.lib.favorite_thoughts")
            local favorite_account = assert(favorites.account(instance))
            local favorite = assert(favorites.add(instance, favorite_account, {
                book_id = "900001", review_id = "integration-review", content = "离线收藏正文",
                book_title = "示例书", author = "示例读者",
            }))
            local found = assert(favorites.list(instance, favorite_account, {query = "示例读者 正文"}))
            assert.equals(1, #found.rows)
            assert.equals(favorite.token, found.rows[1].token)
            assert.equals("离线收藏正文", favorites.get(instance, found.rows[1]).content)
            assert.is_true(favorites.remove(instance, favorite))
            assert.is_nil(favorites.get(instance, favorite))
            assert.equals(2, reader:getCurrentPage())

            assert.is_nil(instance.settings.mock_endpoint)
            assert.is_nil(instance.native_renewal)
            assert.is_false(instance.read_report:status().running)
            assert.is_false(instance:maybeStartReadReport())
            assert.is_false(instance.qr_login:start())
            assert.is_false(instance.native_authorization:start())
            assert.is_false(instance:renewCookieWithUI())
            local Policy = require("weread.lib.service_policy")
            local client = instance.client
            local renewed, renewal_err = pcall(client.renew_cookie, client)
            assert.is_false(renewed)
            assert.equals(Policy.BLOCKED, renewal_err)
            local sent, request_err = pcall(client.request, client, {
                url = "https://i.weread.qq.com/api/agent/gateway", method = "POST",
                headers = { Authorization = "Bearer " .. key },
                body = client:json_encode{
                    api_name = "/shelf/sync", skill_version = require("weread.lib.protocol").SKILL_VERSION,
                },
            })
            assert.is_false(sent)
            assert.equals(Policy.BLOCKED, request_err)
            instance:onNetworkConnected()
            fastforward_ui_events()
            assert.is_false(instance.read_report:status().running)
            reader:onClose()
        end, debug.traceback)

        plugin.isNetworkOnline, plugin.isNetworkConnected = is_online, is_connected
        package.path = original_path
        http.request, http.PROXY, https.request = original_request, original_proxy, original_https
        socket.tcp, socket.tcp4, socket.tcp6 = original_tcp, original_tcp4, original_tcp6
        assert.equals(0, attempts)
        if not ok then error(err, 0) end
    end)
end)
