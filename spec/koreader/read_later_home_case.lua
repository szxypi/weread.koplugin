-- Run from a real standalone EPUB, with no WeRead account or network.
return function(reader, UI, pump, invoke_menu)
    local host = reader.weread
    local tr = require('weread.lib.plugin_util').tr
    local point = assert(reader.rolling.xpointer)
    local original = reader.document
    local function on_tab(name)
        pump(function()
            local view = host.shelf_view
            return view and view._discovery_tab == name and UI:getTopmostVisibleWidget() == view
        end, 'missing tab '..name)
        return host.shelf_view
    end
    local function check_list()
        local view = on_tab('read_later')
        assert(#view.books == 0 and not host.library_db:accountKey())
        return view
    end
    local function original_page()
        pump(function() return not host.shelf_view and UI:getTopmostVisibleWidget() == reader end, 'lost the reader')
        assert(reader.document == original and reader.rolling.xpointer == point)
    end
    -- The reader's dispatcher and Tools menu both work without an account.
    require('dispatcher'):execute({weread_read_later=true})
    check_list():onClose()
    original_page()
    invoke_menu(host, 'Read later')
    check_list():onClose()
    original_page()

    local original_preferences = host.settings:get('home')
    local prefs = host:homePreferences()
    prefs.shortcuts = {'read_later','settings'}
    host.settings:set('home', prefs)
    invoke_menu(host, 'WeRead home')
    local home = on_tab('home')
    local shortcut
    for _,button in ipairs(home._action_buttons) do
        if button.text == tr('Read later') then shortcut = button end
    end
    UI:forceRePaint()
    assert(shortcut, 'missing configured home shortcut'):onTapSelectButton()
    check_list():onClose()
    home = on_tab('home')
    home.on_settings()
    local controls = assert(home._shelf_popup)
    home._rotation_redraw() -- queue a redraw behind the actionable popup
    local action
    for _,item in ipairs(controls.item_table) do
        if item.text == tr('Read later') then action = item end
    end
    controls:onMenuSelect(assert(action))
    check_list():onClose()
    home = on_tab('home')
    host.settings:set('home', original_preferences)
    home:onClose()
    original_page()
end
