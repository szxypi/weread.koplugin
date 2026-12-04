return function(stage,path,host,Reader,UI,pump,invoke,tr)
    local root=assert(path:match('^(.+)/[^/]+$'))
    G_reader_settings:saveSetting('weread_device_library_root',root)
    local reading, point, page
    if stage=='book-cover-current' then
        require('apps/filemanager/filemanager').instance:openFile(path)
        pump(function() return Reader.instance and Reader.instance.document and Reader.instance.weread
            and not Reader.instance.postReaderReadyCallback end,'original document did not open')
        reading=Reader.instance
        point, page=assert(reading.rolling.xpointer),reading:getCurrentPage()
        host=reading.weread
        assert(os.rename(path,path..'.old'))
        assert(os.rename(root..'/replacement.bin',path))
    end
    local history=require('readhistory'):getIndexByFile(path)
    local function untouched()
        assert(Reader.instance==reading and require('readhistory'):getIndexByFile(path)==history)
        if reading then assert(reading.rolling.xpointer==point and reading:getCurrentPage()==page) end
        assert(#require('weread.lib.device_epub_recent').list(host)==0)
    end
    untouched()
    invoke(host,'Local EPUB library')
    local menu, book
    pump(function()
        local owner=host._device_library
        menu=owner and owner.menu
        if menu and UI:getTopmostVisibleWidget()==menu and not host._cached_chapter_open then
            for _,item in ipairs(menu.item_table) do
                if item.entry and item.entry.path==path then book=item;return true end
            end
        end
    end,'EPUB not found')
    menu:onGotoPage(menu:getPageNumber(book.index))
    menu:onMenuHold(book)
    local dialog=assert(menu._shelf_popup)
    assert(dialog:getButtonById('book_details')).callback()
    local detail
    pump(function()
        detail=menu._shelf_popup
        return detail and detail.box_widget and UI:getTopmostVisibleWidget()==detail and not host._cached_chapter_open
    end,'file details unavailable')
    local button
    for _,group in ipairs(detail.buttons_table) do
        for _,one in ipairs(group) do if one.id=='device_library_cover' then button=one end end
    end
    assert(button)
    if stage=='book-cover-stale' then
        button.callback()
        assert(host._cached_chapter_open)
        assert(os.rename(path,path..'.moved'))
        local replacement=assert(io.open(path,'wb'))
        assert(replacement:write('a different file at the same path'))
        assert(replacement:close())
        pump(function() return not host._cached_chapter_open end,'stale result did not settle')
        assert(not detail._shelf_popup and menu._shelf_popup==detail)
        assert(os.remove(path));assert(os.rename(path..'.moved',path))
        untouched()
        return
    end
    button.callback()
    pump(function() return not host._cached_chapter_open and UI:getTopmostVisibleWidget()~=detail end,'cover did not finish')
    local cover=UI:getTopmostVisibleWidget()
    if stage=='book-cover-missing' then
        assert(cover.text==tr('No local book cover could be displayed.') and not detail._shelf_popup)
        UI:close(cover)
    else
        assert(detail._shelf_popup==cover and cover.fullscreen)
        local w,h,first,second=84,128,30,212
        if stage=='book-cover-custom' then w,h,first,second=48,74,182,15 end
        if reading then first,second=76,140 end
        local bb=assert(cover.image)
        -- KOReader's selected PNG provider can render a custom sidecar at screen size.
        local width,height=bb:getWidth(),bb:getHeight()
        assert(math.abs(width/height-w/h)<0.003,'wrong cover aspect ratio')
        local x=math.floor(width/2)
        assert(bb:getPixel(x,math.floor(height/4)):getColor8().a==first
            and bb:getPixel(x,math.floor(height*3/4)):getColor8().a==second,
            'image does not match the selected EPUB artwork')
        UI:forceRePaint()
        cover:onClose()
        assert(not cover.image,'cover bitmap was not released')
        untouched()
        assert(UI:getTopmostVisibleWidget()==detail and menu._shelf_popup==detail)
        button.callback()
        pump(function() return detail._shelf_popup and not host._cached_chapter_open end,'cover did not reopen')
        local second_view=detail._shelf_popup
        host:closeWeReadUI()
        assert(not second_view.image and not UI:isWidgetShown(detail))
        untouched()
        if reading then
            reading:onClose(false)
            assert(os.remove(path));assert(os.rename(path..'.old',path))
        end
        return
    end
    assert(UI:getTopmostVisibleWidget()==detail and menu._shelf_popup==detail)
    detail:onClose()
    assert(UI:getTopmostVisibleWidget()==menu)
    untouched()
end
