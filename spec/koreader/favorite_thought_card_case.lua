-- Read and export a public thought after the source book is gone.
return function(stage,host,UI,pump,invoke)
    local Store = require('weread.lib.favorite_thoughts')
    local lfs = require('libs/libkoreader-lfs')
    local tr = require('weread.lib.plugin_util').tr
    local account = assert(Store.account(host))
    local book = '930107'
    local directory = host.settings.data_dir..'/exports/cards'
    local function single_image()
        local path
        for name in lfs.dir(directory) do
            if name:match('%.png$') then
                assert(not path,'unexpected extra image')
                path = directory..'/'..name
            end
        end
        return assert(path,'no exported image')
    end
    local function decode()
        local file = assert(io.open(single_image(),'rb'))
        assert(file:read(8)=='\137PNG\r\n\26\n')
        file:close()
        local image = assert(require('ui/renderimage'):renderImageFile(single_image(),false))
        assert(image:getWidth()==1125 and image:getHeight()>100)
        image:free()
    end
    if stage=='favorite-browser-card-reopen' then decode();return end

    local content = '这条是读者的想法，不是原著中的句子。'
    local abstract = '被引用的另一个句子'
    local title, author = '合成测试书名', '收藏测试读者'
    local function add(id,value)
        return assert(Store.add(host,account,{book_id=book,review_id=id,content=value,author=author,
            book_title=title,abstract=abstract}))
    end
    add('card-short',content)
    add('card-many-lines',string.rep('短行。\n',35))
    add('card-too-long',string.rep('正文',900))
    local function open_detail(id)
        invoke(host,'Favorite thoughts')
        pump(function() return host._favorite_thoughts and not host._cached_chapter_open end,'missing favorite list')
        local menu = assert(host._favorite_thoughts.menu)
        local selected
        for _,item in ipairs(menu.item_table) do if item.match and item.match.review_id==id then selected=item end end
        assert(selected)
        menu:onGotoPage(menu:getPageNumber(selected.index))
        menu:onMenuSelect(selected)
        local viewer = assert(menu._shelf_popup)
        for _,group in ipairs(viewer.buttons_table) do
            for _,button in ipairs(group) do
                if button.id=='favorite_thought_card' then
                    button.callback()
                    return viewer, menu
                end
            end
        end
        error('missing thought card action')
    end
    local viewer,menu=open_detail('card-short')
    local editor=assert(host._excerpt_card_editor)
    UI:forceRePaint()
    assert(editor.preview_image and UI:getTopmostVisibleWidget()==editor and viewer._shelf_popup==editor)
    local byline=require('ffi/util').template(tr('Public thought by %1'),author)
    assert(editor.context.text==byline..'\n'..content and editor.context.book_title==title and not editor.context.book_author)
    assert(not editor.export_buttons:getButtonById('share_excerpt'))
    local function save(widget)
        UI:forceRePaint()
        assert(widget.export_buttons:getButtonById('save_excerpt')):onTapSelectButton()
    end
    local function dismiss(message)
        local info=UI:getTopmostVisibleWidget()
        assert(info and info.text and info.text:find(message,1,true),'missing expected export message')
        UI:close(info)
    end
    -- Compare the saved pixels' encoding to an independent rendering of the
    -- expected byline, book and thought (the underlying book quote is different).
    local selection=editor.selection
    local expected=assert(require('weread.lib.excerpt_card.init').encode{
        text=byline..'\n'..content,book_title=title,template_idx=selection.template_idx,
        color_idx=selection.color_idx,background_idx=selection.background_idx})
    save(editor)
    dismiss(directory)
    local exported=assert(io.open(single_image(),'rb'))
    assert(exported:read('*a')==expected,'saved PNG does not match the attributed public thought')
    exported:close()
    decode()
    editor:onClose()
    assert(UI:getTopmostVisibleWidget()==viewer and not host._excerpt_card_editor)
    viewer:onClose()
    menu:onClose()

    viewer,menu=open_detail('card-too-long')
    assert(not host._excerpt_card_editor)
    dismiss(tr('The thought and its byline exceed the 4096-byte card limit.'))
    assert(UI:getTopmostVisibleWidget()==viewer)
    viewer:onClose()
    menu:onClose()

    viewer,menu=open_detail('card-many-lines')
    editor=assert(host._excerpt_card_editor)
    save(editor)
    dismiss(tr('The whole thought does not fit this template. Try another template.'))
    decode()
    editor:onClose()
    viewer:onClose()
    menu:onClose()

    viewer,menu=open_detail('card-short')
    editor=assert(host._excerpt_card_editor)
    local row=assert(Store.find(host,account,book,'card-short'))
    assert(Store.remove(host,row))
    assert(add('card-short','另一条想法').token~=row.token)
    local stale_save=editor.export_buttons:getButtonById('save_excerpt').callback
    save(editor)
    assert(UI:getTopmostVisibleWidget()==editor,'obsolete card action wrote a file')
    viewer:onClose()
    assert(not host._excerpt_card_editor)
    stale_save()
    assert(UI:getTopmostVisibleWidget()==menu)
    menu:onClose()

    open_detail('card-short')
    editor=assert(host._excerpt_card_editor)
    assert(host.settings:update_auth{account={user_vid='900001',name='Other'},
        cookies={wr_vid='900001',wr_skey='synthetic-session'}})
    stale_save=editor.export_buttons:getButtonById('save_excerpt').callback
    stale_save()
    assert(UI:getTopmostVisibleWidget()==editor,'obsolete account could still save a card')
    host:onSuspend()
    assert(not host._excerpt_card_editor)
    stale_save()
    decode()
end
