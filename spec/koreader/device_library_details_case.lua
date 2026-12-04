return function(stage,path,host,Reader,UI,pump,invoke,tr)
    local directory = assert(path:match('^(.*)/'))
    local bad = assert(arg[4])
    local input = assert(io.open(arg[3],'rb'))
    local expected = require('json').decode(input:read('*a'))
    assert(input:close())
    local root = require('weread.ui.device_library_root')
    local Recent = require('weread.lib.device_epub_recent')
    if stage == 'lib-details-read' then
        G_reader_settings:saveSetting('weread_device_library_root',directory)
        G_reader_settings:flush()
    end
    assert(root.get(host)==directory)
    local function unread()
        assert(not Reader.instance and #Recent.list(host)==0)
        local BookList = require('ui/widget/booklist')
        assert(not BookList.hasBookBeenOpened(path) and not BookList.hasBookBeenOpened(bad))
    end
    unread()
    invoke(host,'Local EPUB library')
    local menu
    pump(function()
        local owner=host._device_library
        menu=owner and owner.menu
        return menu and UI:getTopmostVisibleWidget()==menu and not host._cached_chapter_open
    end,'missing local library')
    local function hold(wanted)
        local found
        for _,item in ipairs(menu.item_table) do if item.entry and item.entry.path==wanted then found=item end end
        assert(found,'missing fixture')
        menu:onGotoPage(menu:getPageNumber(found.index))
        menu:onMenuHold(found)
        local button=assert(menu._shelf_popup:getButtonById('book_details'))
        return button.callback
    end
    local function detail(wanted)
        hold(wanted)()
        local viewer
        pump(function()
            viewer=menu._shelf_popup
            return viewer and viewer.box_widget and UI:getTopmostVisibleWidget()==viewer
        end,'embedded information viewer did not open')
        assert(viewer.text:find(directory,1,true) and viewer.text:find(wanted:match('[^/]+$'),1,true))
        unread()
        return viewer
    end
    local info = detail(path)
    assert(info.text:find(expected.title,1,true) and info.text:find(expected.creator,1,true),'embedded title or author differs')
    if type(expected.language)=='string' then assert(info.text:find(expected.language,1,true)) end
    info:onClose()
    assert(UI:getTopmostVisibleWidget()==menu)
    if stage=='lib-details-read' then
        local damaged=detail(bad)
        assert(damaged.text:find(tr('Embedded book information is unavailable.'),1,true))
        damaged:onClose()
        local old=hold(bad)
        assert(os.rename(bad,bad..'.old'))
        local replacement=assert(io.open(bad,'wb'))
        assert(replacement:write('replacement file'));assert(replacement:close())
        old()
        local warning=UI:getTopmostVisibleWidget()
        assert(warning.text==tr('This EPUB is no longer available.'))
        assert(not menu._shelf_popup)
        UI:close(warning)
    end
    menu:onClose()
    unread()
end
