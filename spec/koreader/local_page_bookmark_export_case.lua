-- Exercise the native checkbox and all formats using an actual EPUB dogear.
return function(reader, UI, pump, tr)
    local plugin = reader.weread
    local bookmark = reader.annotation.annotations[assert(reader.bookmark:getDogearBookmarkIndex(
        reader.bookmark:getCurrentPageNumber()))]
    local function export(format, include)
        plugin:showLocalNotesExport()
        local picker = assert(plugin._notes_export_picker)
        UI:forceRePaint()
        local checkbox = assert(picker._added_widgets[1])
        assert(checkbox.text == tr('Include local page bookmarks') and not checkbox.checked)
        if include then
            checkbox:onTapCheckButton()
            assert(checkbox.checked)
        end
        if format == 'json' then picker.ok_callback()
        else
            local label = tr(format == 'txt' and 'Plain text (TXT)' or 'Markdown')
            local button
            for _,row in ipairs(picker.other_buttons) do
                if row[1].text == label then button = row[1] end
            end
            assert(button).callback()
        end
        local job = assert(plugin.notes_export_job)
        local path = job.output.path
        pump(function() return not plugin.notes_export_job end, 'bookmark export did not finish')
        local completion = UI:getTopmostVisibleWidget()
        assert(completion ~= reader and completion.text:find(path, 1, true))
        if plugin._notes_export_completion then require('weread.ui.notes_export_completion').close(plugin)
        else UI:close(completion) end
        local file = assert(io.open(path, 'rb'))
        local result = assert(file:read('*a'))
        assert(file:close())
        assert(not result:find(bookmark.page,1,true) and not result:find(reader.document.file,1,true))
        return result
    end
    local default = plugin.client:json_decode(export('json', false))
    assert(default.schema == 1 and #default.annotations == 1 and default.annotations[1].type == 'highlight')
    local inclusive = plugin.client:json_decode(export('json', true))
    assert(inclusive.schema == 2 and #inclusive.annotations == 2 and inclusive.annotations[1].type == 'highlight')
    local item = inclusive.annotations[2]
    local page = bookmark.pageref or tostring(bookmark.pageno)
    assert(item.type == 'bookmark' and item.page == page and item.chapter == (bookmark.chapter or ''))
    for _,format in ipairs({'txt','markdown'}) do
        local result = export(format, true)
        assert(result:find(tr('Page bookmark'),1,true) and result:find(tr('Recorded page')..': '..page,1,true))
    end
    assert(reader.bookmark:isPageBookmarked() and #reader.annotation.annotations == 2)
end
