-- Use the plugin's visible controls and KOReader's persisted annotations in three fresh processes.
return function(stage, reader, UI, pump, tr)
    local bookmark, annotation = reader.bookmark, reader.annotation
    local note = 'Offline local note fixture'
    local function tap(dialog, id)
        local button = assert(dialog:getButtonById(id), 'missing button '..id)
        assert(button.enabled)
        UI:forceRePaint()
        button:onTapSelectButton()
        return button.text
    end
    local function actions()
        assert(reader.weread:onShowWeReadQuickMenu())
        tap(UI:getTopmostVisibleWidget(), 'local_marks')
        pump(function()
            local menu = UI:getTopmostVisibleWidget()
            return menu and menu.getButtonById and menu:getButtonById('local_marks_list')
        end, 'local marks menu did not open')
        return UI:getTopmostVisibleWidget()
    end
    local function go(page)
        reader.rolling:onGotoPage(page)
        pump(function() return reader:getCurrentPage() == page end, 'page turn failed')
    end
    local function list()
        tap(actions(), 'local_marks_list')
        local visible = assert(bookmark.bookmark_menu)
        assert(UI:getTopmostVisibleWidget() == visible)
        return visible[1]
    end
    local function toggle(removing)
        local expected = removing and 'Remove local bookmark from this page' or 'Bookmark this page on device'
        assert(tap(actions(), 'local_page_bookmark') == tr(expected))
        assert(bookmark:isPageBookmarked() == (not removing))
    end
    if stage == 'marks-add' then
        assert(#annotation.annotations == 0)
        go(2)
        local first = assert(reader.document:getPageXPointer(2))
        local last = assert(reader.document:getNextVisibleChar(first))
        annotation:addItem{page=first, pos0=first, pos1=last, drawer='underscore',
            text='Local highlight', note=note, datetime='2026-12-04 12:00:00'}
        go(3)
        toggle(false)
        dofile(assert(arg[0]:match('^(.*)/'))..'/local_page_bookmark_export_case.lua')(reader, UI, pump, tr)
        go(4)
    else
        go(4)
        local menu = list()
        local page_mark, note_item
        for _, row in ipairs(menu.item_table) do
            if row.note == note then note_item = row end
            if not row.drawer then page_mark = row end
        end
        assert(note_item and note_item.text_orig == 'Local highlight', 'original local note was lost')
        if stage == 'marks-find' then
            assert(#menu.item_table == 2 and page_mark)
            menu:onMenuSelect(page_mark)
            pump(function() return reader:getCurrentPage() == 3 end, 'native list missed bookmarked page')
            toggle(true)
        else
            assert(stage == 'marks-removed' and #menu.item_table == 1 and not page_mark)
            menu:onMenuSelect(note_item)
            pump(function() return reader:getCurrentPage() == 2 end, 'native list missed the note')
        end
    end
    reader:onClose(false)
end
