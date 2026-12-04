return function(stage,host,UI,pump,invoke)
    if stage:match('^favorite%-browser%-card') then
        return dofile(assert(arg[0]:match('^(.*)/'))..'/favorite_thought_card_case.lua')(stage,host,UI,pump,invoke)
    end
    local Store = require('weread.lib.favorite_thoughts')
    local tr = require('weread.lib.plugin_util').tr
    local book = '930107'
    local function content(i)
        return ('第 %d 条想法\n'):format(i)..string.rep('这是离线保存的内容。',27)..'\n正文结尾'..i
    end
    if stage == 'favorite-browser-seed' then
        assert(host.settings:update_auth{account={user_vid='900000',name='Synthetic'},
            cookies={wr_vid='900000',wr_skey='synthetic-session'}})
        local account = assert(Store.account(host))
        for i=1,37 do
            assert(Store.add(host,account,{book_id=book,review_id='thought-'..i,book_title='测试书名',
                content=content(i),author=i==2 and '独立作者' or '读者',chapter_uid='42',chapter_title='原章缺失',
                abstract='引用 '..i}))
        end
        host.settings:flush()
        return
    end
    local function ready()
        return host._favorite_thoughts and host._favorite_thoughts.menu and not host._cached_chapter_open
    end
    invoke(host,'Favorite thoughts')
    pump(ready,'missing favorite thoughts list')
    local menu = host._favorite_thoughts.menu
    assert(UI:getTopmostVisibleWidget()==menu)
    local function choose(row)
        menu:onGotoPage(menu:getPageNumber(row.index))
        menu:onMenuSelect(row)
    end
    local function search(text)
        assert(menu:onShowMenu())
        local dialog = assert(menu._shelf_popup)
        dialog:setInputText(text)
        dialog.buttons[1][2].callback()
        pump(ready,'favorite thought search did not finish')
    end
    local function selectedDetail(row)
        choose(row)
        local viewer = assert(menu._shelf_popup)
        assert(UI:getTopmostVisibleWidget()==viewer and viewer.box_widget)
        return viewer
    end
    local function removeButton(viewer)
        for _,group in ipairs(viewer.buttons_table) do
            for _,button in ipairs(group) do
                if button.id=='remove_favorite' then return button.callback end
            end
        end
        error('missing remove button')
    end
    if stage == 'favorite-browser-removed' then
        search('独立作者')
        assert(#menu.item_table==1 and menu.item_table[1].text==tr('No matching favorite thoughts.'))
        search('正文结尾1')
        assert(#menu.item_table==11 and menu.item_table[11].match.review_id=='thought-1')
        return
    end
    assert(stage=='favorite-browser-browse' and #menu.item_table==33)
    search('测试书名')
    local next_batch = menu.item_table[33]
    assert(next_batch.batch==2)
    choose(next_batch)
    pump(ready,'second batch missing')
    assert(#menu.item_table==6 and menu.item_table[1].batch==1)
    local row = menu.item_table[5]
    assert(row.match.review_id=='thought-2' and row.match.content==nil)
    local viewer = selectedDetail(row)
    assert(viewer.text:find(content(2),1,true) and viewer.text:find('引用 2',1,true))
    UI:close(viewer)
    assert(UI:getTopmostVisibleWidget()==menu and menu.item_table[5]==row and menu.subtitle:find('测试书名',1,true))
    choose(menu.item_table[1])
    pump(ready,'first batch missing')
    assert(#menu.item_table==33 and menu.page==menu:getPageNumber(33))
    search('独立作者')
    assert(#menu.item_table==1 and menu.item_table[1].match.review_id=='thought-2')
    viewer = selectedDetail(menu.item_table[1])
    removeButton(viewer)()
    assert(viewer._shelf_popup).cancel_callback()
    assert(UI:getTopmostVisibleWidget()==viewer and Store.get(host,row.match))
    removeButton(viewer)()
    assert(viewer._shelf_popup).ok_callback()
    pump(ready,'removed list missing')
    assert(UI:getTopmostVisibleWidget()==menu and menu.item_table[1].text==tr('No matching favorite thoughts.'))
    search('正文结尾37')
    assert(#menu.item_table==1 and menu.item_table[1].match.review_id=='thought-37')
    viewer = selectedDetail(menu.item_table[1])
    local remove = removeButton(viewer)
    remove()
    local dialog = assert(viewer._shelf_popup)
    assert(host.settings:update_auth{account={user_vid='900001',name='Other'},
        cookies={wr_vid='900001',wr_skey='synthetic-session'}})
    dialog.ok_callback()
    assert(UI:getTopmostVisibleWidget()==dialog)
    require('weread.ui.favorite_thoughts').cancel(host)
    assert(not host._favorite_thoughts and UI:getTopmostVisibleWidget()~=dialog)
    assert(host.settings:update_auth{account={user_vid='900000',name='Synthetic'},
        cookies={wr_vid='900000',wr_skey='synthetic-session'}})
    assert(Store.find(host,assert(Store.account(host)),book,'thought-37'))
    host.settings:flush()
end
