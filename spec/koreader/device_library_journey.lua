return function(stage,dir,path,host,Reader,UI,pump,invoke,tr)
    local Root=require('weread.ui.device_library_root')
    local name=assert(path:match('([^/]+)$'))
    local target=dir..'/'..name
    local marker=assert(os.getenv('KO_HOME'))..'/device-library-position'
    local function library(plugin)
        pump(function()
            local owner=plugin._device_library
            return owner and owner.menu and not plugin._cached_chapter_open
                and UI:getTopmostVisibleWidget()==owner.menu
        end,'library did not finish loading')
        return plugin._device_library.menu
    end
    local function row(menu, field, value)
        for _, item in ipairs(menu.item_table) do
            if item[field]==value then return item end
        end
        error('library row missing: '..tostring(value))
    end
    local function select(menu,item)
        menu:onGotoPage(menu:getPageNumber(item.index))
        menu:onMenuSelect(item)
    end
    local function entry(menu,p)
        for _,item in ipairs(menu.item_table) do
            if item.entry and item.entry.path==p then return item end
        end
        error('expected relative library path is missing')
    end
    local function entries(menu)
        local count=0
        for _,item in ipairs(menu.item_table) do if item.entry then count=count+1 end end
        return count
    end
    local function reader_ready()
        local r=Reader.instance
        return r and r.weread and r.document and r.document.file==target and not r.postReaderReadyCallback
    end
    if stage=='library-select' then
        assert(not Root.get(host))
        invoke(host,'WeRead home')
        local home=assert(host.shelf_view)
        local button=assert(home._focus_item_rows[2][1])
        assert(button.text==tr('Local EPUB library'))
        UI:forceRePaint()
        button:onTapSelectButton()
        local menu=library(host)
        select(menu,row(menu,'action','choose'))
        local picker=assert(menu._shelf_popup)
        assert(picker.select_directory and not picker.select_file)
        picker:onClose()
        assert(not Root.get(host) and UI:getTopmostVisibleWidget()==menu)
        select(menu,row(menu,'action','choose'))
        picker=assert(menu._shelf_popup)
        picker:onMenuHold(row(picker,'path',dir))
        local confirm=assert(picker.button_dialog)
        confirm.buttons[1][2].callback()
        pump(function() return Root.get(host)==dir end,'folder choice was not saved')
        menu=library(host)
        assert(entries(menu)==3 and entry(menu,target))
        menu:onClose()
        assert(UI:getTopmostVisibleWidget()==home)
        home:onClose()
        return
    end
    assert(Root.get(host)==dir)
    if stage=='library-missing' then
        invoke(host,'Local EPUB library')
        local menu=library(host)
        assert(entries(menu)==0 and row(menu,'action','retry') and row(menu,'text',tr('This folder is unavailable.')))
        assert(Root.get(host)==dir and not Reader.instance)
        return
    end
    require('dispatcher'):execute({weread_device_library=true})
    local menu=library(host)
    if stage=='library-many' then
        select(menu,entry(menu,dir..'/丛书'))
        menu=library(host)
        select(menu,row(menu,'action','options'))
        assert(menu._shelf_popup):getButtonById('name').callback()
        menu=library(host)
        assert(entries(menu)==128 and entry(menu,dir..'/丛书/第1册.epub'))
        menu:onGotoPage(2)
        assert(not host._cached_chapter_open)
        select(menu,row(menu,'action','next'))
        menu=library(host)
        assert(entries(menu)==128 and entry(menu,dir..'/丛书/第129册.epub'))
        select(menu,row(menu,'action','next'))
        menu=library(host)
        assert(entries(menu)==44 and entry(menu,dir..'/丛书/第300册.epub'))
        select(menu,row(menu,'action','previous'))
        menu=library(host)
        assert(entries(menu)==128 and entry(menu,dir..'/丛书/第129册.epub'))
        return
    end
    assert(entries(menu)==3)
    if stage=='library-recovered' then
        assert(entry(menu,target))
        return
    end
    if stage=='library-search' then
        select(menu,entry(menu,dir..'/第二组'))
        menu=library(host)
        assert(entries(menu)==1 and entry(menu,dir..'/第二组/'..name))
        menu:onClose()
        menu=library(host)
        assert(entries(menu)==3)
        select(menu,row(menu,'action','options'))
        local options=assert(menu._shelf_popup)
        options:getButtonById('modified').callback()
        menu=library(host)
        assert(entries(menu)==3)
        menu:onShowMenu()
        local input=assert(menu._shelf_popup)
        input:setInputText('ＲＥＡＤＩＮＧ')
        input.buttons[1][2].callback()
        menu=library(host)
        assert(entries(menu)==3,'subfolder search hid or duplicated an EPUB')
        assert(entry(menu,dir..'/第一组/'..name).text=='第一组/'..name)
        assert(entry(menu,dir..'/第二组/'..name).text=='第二组/'..name)
        select(menu,entry(menu,target))
        pump(reader_ready,'chosen EPUB did not open')
        local r=Reader.instance
        assert(not r.weread:detectWeReadBook() and r.weread._device_epub_document==r.document)
        local prev=r:getCurrentPage()
        r.rolling:onGotoViewRel(1)
        pump(function() return r:getCurrentPage()>prev end,'device EPUB did not turn')
        local receipt=assert(io.open(marker,'w'))
        receipt:write(r:getCurrentPage(),'\n',assert(r.rolling.xpointer))
        assert(receipt:close())
        invoke(r.weread,'Local EPUB library')
        library(r.weread):onClose()
        assert(UI:getTopmostVisibleWidget()==r)
        r:onClose(false)
    else
        assert(stage=='library-resume' and host._device_library.sort=='modified')
        select(menu,entry(menu,target))
        pump(reader_ready,'saved book did not reopen')
        local r=Reader.instance
        local receipt=assert(io.open(marker,'r'))
        assert(r:getCurrentPage()==tonumber(receipt:read('*l')) and r.rolling.xpointer==receipt:read('*a'))
        assert(receipt:close())
        r:onClose(false)
    end
end
