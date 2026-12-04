return function(stage, path, host, Reader, UI, pump, invoke, picker, unbound)
    local tr = require('weread.lib.plugin_util').tr
    local state = assert(os.getenv('KO_HOME'))
    local first = path:find('/first%-edition/') ~= nil
    local marker = state..(first and '/first-pointer' or '/second-pointer')
    local function reading()
        pump(function()
            local reader = Reader.instance
            return reader and reader.document and reader.document.file == path
                and reader.weread and not reader.postReaderReadyCallback
        end, 'history did not open the selected edition')
        local reader = Reader.instance
        unbound(reader.weread)
        assert(reader.weread._device_epub_document == reader.document)
        return reader
    end
    local function check_anchor()
        local reader = reading()
        local file = assert(io.open(marker, 'r'))
        assert(reader.rolling.xpointer == file:read('*a'), 'selected edition lost its reading position')
        assert(file:close())
        reader:onClose(false)
    end
    if stage == 'history-first' or stage == 'history-second' then
        local choose, entry = picker(function() invoke(host,'Open local EPUB') end)
        choose:onMenuSelect(entry)
        local reader = reading()
        for _=1,first and 1 or 3 do
            local before = reader:getCurrentPage()
            reader.rolling:onGotoViewRel(1)
            pump(function() return reader:getCurrentPage() > before end, 'edition did not turn the page')
        end
        local out = assert(io.open(marker, 'w'))
        assert(out:write(assert(reader.rolling.xpointer)))
        assert(out:close())
        reader:onClose(false)
        return
    end
    local function history(from_home)
        if from_home then
            invoke(host,'WeRead home')
            host.shelf_view.on_settings()
            local controls = assert(host._home_controls_menu)
            local action
            for _, row in ipairs(controls.item_table) do
                if row.text == tr('Local reading history') then action = row end
            end
            controls:onMenuSelect(assert(action,'history missing from home settings'))
        else invoke(host,'Local reading history') end
        local history_menu = assert(UI:getTopmostVisibleWidget())
        assert(history_menu.title == tr('Local reading history'))
        return history_menu
    end
    local menu = history(stage == 'history-remove')
    if stage == 'history-check' then
        assert(#menu.item_table == 1 and menu.item_table[1].record.path == path,
            'removed history item returned after restart')
        menu:onMenuSelect(menu.item_table[1])
        check_anchor()
        return
    end
    assert(#menu.item_table == 2 and menu.item_table[1].record.title == menu.item_table[2].record.title)
    assert(menu.item_table[1].text ~= menu.item_table[2].text, 'equal titles and filenames need different visible labels')
    local target = menu.item_table[stage == 'history-remove' and 1 or 2]
    assert(target.record.path == path, 'history order did not survive reopening the plugin')
    if stage == 'history-reopen' or stage == 'history-reopen-second' then
        menu:onMenuSelect(target)
        check_anchor()
    else
        assert(stage == 'history-remove')
        menu:onMenuHold(target)
        local box = assert(menu.button_dialog)
        assert(box.text == path)
        box:onClose()
        assert(UI:getTopmostVisibleWidget() == menu)
        box.ok_callback()
        assert(#require('weread.lib.device_epub_recent').list(host) == 2, 'cancelled removal was replayable')
        menu:onMenuHold(target)
        local confirm = assert(menu.button_dialog)
        UI:forceRePaint()
        local function find_button(widget)
            if widget.onTapSelectButton and widget.text == confirm.ok_text then return widget end
            for _,child in ipairs(widget) do
                local found = find_button(child)
                if found then return found end
            end
        end
        local d = assert(find_button(confirm), 'missing history removal button').dimen
        local screen = require('device').screen
        assert(d.w>0 and d.h>0 and d.x>=0 and d.y>=0 and d.x+d.w<=screen:getWidth() and d.y+d.h<=screen:getHeight())
        local position = require('ui/geometry'):new{x=d.x+math.floor(d.w/2),y=d.y+math.floor(d.h/2)}
        UI:sendEvent(require('ui/event'):new('Gesture',{ges='tap',pos=position}))
        pump(function() return UI:getTopmostVisibleWidget() == menu and #menu.item_table == 1 end,
            'selected history entry was not removed')
        assert(menu.item_table[1].record.path ~= path and #require('weread.lib.device_epub_recent').list(host)==1)
        assert(require('libs/libkoreader-lfs').attributes(path, 'mode') == 'file')
    end
end
