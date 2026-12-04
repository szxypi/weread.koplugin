-- Exercise KOReader's search on the WeRead shelf's fully downloaded native EPUB.
return function(reader, UI, pump)
    local document, annotations = reader.document, reader.annotation
    local origin = assert(document:getXPointer())
    local highlight = {page=assert(document:getPageXPointer(2)), drawer='underscore', text='Alpha fixture highlight'}
    local note = {page=assert(document:getPageXPointer(3)), drawer='underscore', text='Highlighted words', note='Beta fixture note'}
    for _, item in ipairs({highlight, note}) do
        item.pos0 = item.page
        item.pos1 = assert(document:getNextVisibleChar(item.page))
        annotations:addItem(item)
    end
    local bookmark = {page=assert(document:getPageXPointer(4)), text='Gamma fixture bookmark'}
    annotations:addItem(bookmark)

    local function prompt()
        assert(reader.weread:onShowWeReadQuickMenu())
        local function tap(id)
            local button
            pump(function()
                local dialog = UI:getTopmostVisibleWidget()
                button = dialog and dialog.getButtonById and dialog:getButtonById(id)
                return button
            end, 'missing button '..id)
            UI:forceRePaint()
            button:onTapSelectButton()
        end
        tap('local_marks')
        tap('local_marks_search')
        local input = assert(UI:getTopmostVisibleWidget())
        assert(input.setInputText and input._added_widgets and not reader.bookmark.bookmark_menu)
        return input
    end
    local cancelled = prompt()
    cancelled:setInputText('cancelled query')
    cancelled.buttons[1][1].callback()
    assert(UI:getTopmostVisibleWidget() == reader and document:getXPointer() == origin)
    local function search(query, toggle_option)
        local input = prompt()
        if toggle_option then
            local option
            for _, wrapper in ipairs(input._added_widgets) do
                local widget = wrapper[1]
                if widget.onTapCheckButton and widget.text == toggle_option then option = widget end
            end
            UI:forceRePaint()
            assert(option, 'native filter checkbox missing'):onTapCheckButton()
        end
        input:setInputText(query)
        input.buttons[1][2].callback()
        local results = assert(reader.bookmark.bookmark_menu)
        assert(UI:getTopmostVisibleWidget() == results)
        return results[1]
    end
    for _, expected in ipairs({
        {query='ALPHA FIXTURE', type='highlight', page=2},
        {query='Beta fixture', type='note', page=3},
        {query='Gamma fixture', type='bookmark', page=4},
    }) do
        local results = search(expected.query)
        assert(#results.item_table == 1 and results.item_table[1].type == expected.type,
            'native text search missed '..expected.type)
        results:onMenuSelect(results.item_table[1])
        assert(UI:getTopmostVisibleWidget() == reader and reader:getCurrentPage() == expected.page,
            'selected annotation missed its page')
    end
    local case_option = ' '..require('gettext')('Case sensitive')
    local sensitive = search('ALPHA FIXTURE', case_option)
    assert(#sensitive.item_table == 0, 'case-sensitive search matched other case')
    sensitive.close_callback()
    local bm = reader.bookmark
    local filtered = search('fixture', ' '..bm.display_prefix.note..bm.display_type.note)
    assert(#filtered.item_table == 2, 'disabling notes did not restrict the result set')
    for _, row in ipairs(filtered.item_table) do assert(row.type ~= 'note') end
    filtered.close_callback()
    local empty = search('unmatched fixture')
    assert(#empty.item_table == 0)
    empty.close_callback()
    assert(UI:getTopmostVisibleWidget() == reader and reader:getCurrentPage() == 4)
    reader.rolling:onGotoXPointer(origin)
    assert(document:isXPointerInCurrentPage(origin))
end
