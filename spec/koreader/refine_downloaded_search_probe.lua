-- Exercise the title-bar action and both cancellation paths in ReaderUI.
return function(host,key,wait,screenshot)
    local UI=require('ui/uimanager')
    local previous=assert(host[key])
    local menu=assert(previous.menu)
    local items,page,focus=menu.item_table,menu.page,menu.itemnumber
    local function expect_preserved()
        assert(host[key]==previous and menu.item_table==items and menu.page==page and menu.itemnumber==focus
            and not previous.input and not previous.job,'refinement lost the visible results, page or focus')
    end
    local function edit()
        assert(menu.title_bar.left_button):onTapIconButton()
        local dialog=assert(previous.input,'no search editor opened')
        assert(dialog:getInputText()==previous.keyword)
        return dialog
    end
    local dialog=edit()
    assert(dialog.buttons[1][2].is_enter_default and not dialog.buttons[2][1].is_enter_default)
    if screenshot then
        UI:forceRePaint();require('device').screen:shot(screenshot)
    end
    assert(dialog:onCloseDialog());expect_preserved()
    dialog=edit()
    local keyword=previous.keyword:upper()
    dialog:setInputText(keyword);dialog.buttons[2][1].callback()
    local pending=assert(host[key])
    assert(pending~=previous and pending.refinement and pending.job and menu.item_table==items)
    assert(host.busy_message):onTapClose();expect_preserved()
    dialog=edit()
    dialog:setInputText(keyword);dialog.buttons[2][1].callback()
    local refined=assert(host[key])
    wait(function() return refined.finished and not refined.job end,'search refinement')
    assert(refined~=previous and refined.menu==menu and menu.item_table~=items and menu.page==1
        and refined.keyword==keyword and (refined.ignore_ascii_case or refined.ignore_case)
        and #refined.value==#previous.value,'completed edit did not publish the refined results')
    assert(menu.title_bar.left_button):onTapIconButton()
    dialog=assert(refined.input)
    assert(dialog:getInputText()==keyword and dialog.buttons[2][1].is_enter_default,
        'editing the refined query lost the new case mode')
    if host.library_db:accountKey() then
        local history_button = assert(dialog.buttons[2][2])
        assert(history_button.id == 'downloaded_query_history')
        history_button.callback()
        local history = assert(dialog._shelf_popup)
        assert(history.item_table[1].entry.keyword == keyword and history.item_table[1].entry.ignore_case)
        assert(history.item_table[2].entry.keyword == previous.keyword and not history.item_table[2].entry.ignore_case)
        require('weread.ui.shelf_popup').close(dialog)
        assert(refined.input == dialog and dialog:getInputText() == keyword, 'return lost the edited query')
        history_button.callback()
        history = assert(dialog._shelf_popup)
        history:onMenuSelect(history.item_table[1])
        refined = assert(host[key])
        wait(function() return refined.finished and not refined.job end, 'offline search history replay')
        assert(refined.keyword == keyword and (refined.ignore_ascii_case or refined.ignore_case)
            and #refined.value == #previous.value)
        assert(menu.title_bar.left_button):onTapIconButton()
        dialog = assert(refined.input)
        print('PASS: completed queries replayed from local history with their original case mode')
    end
    assert(dialog:onCloseDialog())
    print('PASS: downloaded search refinement preserved the old page on cancellation and applied the new case mode')
    return refined
end
