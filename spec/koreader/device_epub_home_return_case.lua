return function(reader, FM, UI, pump, tr)
    local host = reader.weread
    local page, pointer = reader:getCurrentPage(), reader.rolling.xpointer
    local function quick_menu()
        assert(host:onShowWeReadQuickMenu())
        local dialog = UI:getTopmostVisibleWidget()
        local close = assert(dialog:getButtonById('close_book'))
        assert(close.text==tr('Close book and return home'))
        return dialog, close
    end
    local dialog = quick_menu()
    local cancel
    for _,row in ipairs(dialog.buttons) do
        for _,button in ipairs(row) do
            if button.text==tr('Cancel') then cancel=button end
        end
    end
    assert(cancel).callback()
    assert(UI:getTopmostVisibleWidget()==reader and reader:getCurrentPage()==page and reader.rolling.xpointer==pointer)
    local _, close = quick_menu()
    UI:forceRePaint()
    close:onTapSelectButton()
    pump(function()
        local manager = FM.instance and FM.instance.weread
        local view = manager and manager.shelf_view
        return view and view._discovery_tab=='home' and UI:getTopmostVisibleWidget()==view
    end, 'closing the standalone EPUB did not return to the plugin home')
end
