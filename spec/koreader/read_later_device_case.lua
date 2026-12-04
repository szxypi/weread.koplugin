return function(stage,path,host,Reader,UI,pump,invoke,picker,unbound)
    local tr = require('weread.lib.plugin_util').tr
    local Store = require('weread.lib.read_later')
    local Recent = require('weread.lib.device_epub_recent')
    local receipt = os.getenv('KO_HOME')..'/read-later-local-page'
    local function opened()
        pump(function()
            local r = Reader.instance
            return r and r.document and r.document.file == path and r.weread and not r.postReaderReadyCallback
        end,'device EPUB did not open')
        local r = Reader.instance
        unbound(r.weread)
        assert(r.weread._device_epub_document == r.document)
        return r
    end
    local function click(widget, label)
        local function button(tree)
            if tree.onTapSelectButton and tree.text == tr(label) then return tree end
            for _, child in ipairs(tree) do
                local found = button(child)
                if found then return found end
            end
        end
        UI:forceRePaint()
        local target = assert(button(widget), 'missing visible action '..label)
        local d, screen = target.dimen, require('device').screen
        assert(d.w>0 and d.h>0 and d.y>=0 and d.y+d.h<=screen:getHeight(),'action is outside the screen')
        target:onTapSelectButton()
    end
    local function history(plugin)
        invoke(plugin, 'Local reading history')
        local menu = UI:getTopmostVisibleWidget()
        assert(#menu.item_table == 1 and menu.item_table[1].record.path == path)
        menu:onMenuHold(menu.item_table[1])
        local box = assert(menu.button_dialog)
        assert(box.text == path)
        return menu, box
    end
    local function quick(reader, label)
        assert(reader.weread:onShowWeReadQuickMenu())
        local box = UI:getTopmostVisibleWidget()
        assert(box:getButtonById('device_read_later').text == tr(label))
        click(box,label)
        pump(function() return (Store.find_device(reader.weread,path) ~= nil) == (label=='Add to Read later') end,
            'visible reader action did not change membership')
        pump(function() return UI:getTopmostVisibleWidget()==reader end,'reader did not regain focus')
    end
    if stage == 'later-device-save' then
        local menu,item = picker(function() invoke(host,'Open local EPUB') end)
        menu:onMenuSelect(item)
        local reader = opened()
        reader.rolling:onGotoPage(3)
        assert(reader:getCurrentPage()==3)
        local out = assert(io.open(receipt,'w')); assert(out:write(reader.rolling.xpointer)); assert(out:close())
        local _, box = history(reader.weread)
        click(box,'Remove from local reading history')
        assert(#Recent.list(reader.weread)==0)
        quick(reader,'Add to Read later')
        quick(reader,'Remove from Read later')
        quick(reader,'Add to Read later')
        assert(#Recent.list(reader.weread)==0,'adding regenerated a deliberately removed history record')
        reader:onClose(false)
        return
    end
    if stage == 'later-device-history' then
        local menu,item = picker(function() invoke(host,'Open local EPUB') end)
        menu:onMenuSelect(item)
        local reader = opened()
        local recent, box = history(reader.weread)
        click(box,'Remove from Read later')
        assert(not Store.find_device(reader.weread,path) and #Recent.list(reader.weread)==1)
        pump(function() return UI:getTopmostVisibleWidget()==recent end,'history did not regain focus')
        recent:onMenuHold(recent.item_table[1])
        click(assert(recent.button_dialog),'Add to Read later')
        assert(Store.find_device(reader.weread,path))
        pump(function() return UI:getTopmostVisibleWidget()==recent end,'history did not regain focus')
        recent:onMenuHold(recent.item_table[1])
        click(assert(recent.button_dialog),'Remove from local reading history')
        assert(#Recent.list(reader.weread)==0 and Store.find_device(reader.weread,path))
        reader:onClose(false)
        return
    end
    invoke(host,'Read later')
    local view = assert(host.shelf_view)
    assert(view._discovery_tab=='read_later')
    if stage == 'later-device-removed' then
        assert(#view.books==0 and not Store.find_device(host,path))
        return
    end
    assert(#view.books==1 and view.books[1].later_entry.path==path)
    if stage == 'later-device-resume' then
        assert(#Recent.list(host)==0)
        view.on_select(view.books[1])
        local reader = opened()
        local f = assert(io.open(receipt,'r')); assert(reader.rolling.xpointer==f:read('*a')); assert(f:close())
        assert(reader:getCurrentPage()==3)
        reader:onClose(false)
    else
        assert(stage=='later-device-replaced')
        view.on_select(view.books[1])
        local message = UI:getTopmostVisibleWidget()
        assert(not Reader.instance and message.text==tr('This EPUB is no longer available.') and Store.find_device(host,path))
        UI:close(message)
        view.on_hold(view.books[1]); local box = assert(view._shelf_popup)
        click(box,'Remove')
        assert(not Store.find_device(host,path) and #host.shelf_view.books==0)
    end
end
