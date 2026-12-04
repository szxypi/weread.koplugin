-- Check real synthetic EPUBs from the packaged detail page with the network blocked.
return function(host,view,id,pump,press,evidence)
    local UI=require('ui/uimanager')
    local Content=require('weread.lib.content')
    local Identity=require('weread.lib.book_file_identity')
    local Archive=require('weread.lib.source_archive')
    local Util=require('weread.lib.plugin_util')
    local tr,T=Util.tr,Util.T
    local settings=host.settings
    local record=assert(settings:get_book(id))
    local catalog=assert(host:ensureChaptersLoaded(record,true))
    local catalog_path=assert(Content.catalog_cache_path(settings,record))
    local function bytes(path)
        local file=assert(io.open(path,'rb'))
        local raw=file:read('*a');file:close()
        return raw
    end
    local request_path=evidence..'/offline-book-check-network'
    local request=host.client.request
    host.client.request=function()
        local file=assert(io.open(request_path,'wb'));file:close()
        error('offline book check made a network request')
    end
    local function inspect(expected)
        press(view,'Check offline chapters')
        pump(function() return not host._cached_chapter_open end)
        local menu=assert(view._shelf_popup,'offline check did not open a result menu')
        assert(menu.title==tr('Offline EPUB check') and menu.subtitle==expected,menu.subtitle)
        return menu
    end
    local function update(full,legacy,mappings)
        UI:close(view)
        local books=settings:get('books',{})
        local latest=books[id]
        latest.cached_full_book,latest.cached_file,latest.cached_chapters=full,legacy,mappings
        settings:set('books',books);settings:flush()
        view=assert(host:showBookMenu(settings:get_book(id)))
        pump(function() return not host._book_detail_cache_status end)
    end
    local full=assert(record.cached_full_book)
    local menu=inspect(T(tr('%1 of %2 chapters verified'),'6','6'))
    assert(#menu.item_table==6)
    for _,row in ipairs(menu.item_table) do assert(row.mandatory==tr('Ready offline')) end
    UI:close(menu)

    local partial_book={book_id=id,title=record.title,bookVersion=record.bookVersion,cache_dir=record.cache_dir}
    local partial=assert(Content.save_book_epub(settings,partial_book,{catalog[1],catalog[3],catalog[5]},
        {['1']='<p>Synthetic first chapter.</p>',['3']='<p>Synthetic third chapter.</p>',['5']='<p>Synthetic fifth chapter.</p>'},
        'offline-check-partial',{},nil,nil,Identity.capture(partial_book)))
    local damaged=partial..'.damaged.epub'
    local fixtures=assert(debug.getinfo(1,'S').source:match('^@(.*/)'))
    dofile(fixtures..'epub_member_damage.lua')(partial,damaged,'OEBPS/text/chapter-002.xhtml',false)
    local before=bytes(damaged)
    local separate=assert(record.cached_chapters['4'])
    update(damaged,damaged,{['4']=separate})
    menu=inspect(T(tr('%1 of %2 chapters verified'),'3','6'))
    local expected={'Ready offline','No saved EPUB','Could not verify','Ready offline','Ready offline','No saved EPUB'}
    assert(#menu.item_table==#expected)
    for index,label in ipairs(expected) do
        assert(menu.item_table[index].mandatory==tr(label),'wrong offline status at chapter '..index)
    end
    UI:forceRePaint();require('device').screen:shot(evidence..'/offline-book-check.png')
    UI:close(menu)

    local scan=Archive.epub_chapters_readable
    Archive.epub_chapters_readable=function(path,...)
        if path==damaged then require('socket').sleep(1) end
        return scan(path,...)
    end
    press(view,'Check offline chapters')
    local job=assert(host._cached_chapter_open)
    local responsive=false
    UI:scheduleIn(.1,function() responsive=true end)
    pump(function() return job.busy~=nil end)
    assert(responsive and not view._shelf_popup,'archive check blocked the interface')
    job.busy:onTapClose()
    assert(not host._cached_chapter_open and not view._shelf_popup,'cancelled offline check displayed a result')
    Archive.epub_chapters_readable=scan

    local observed=evidence..'/offline-book-check-observed'
    Archive.epub_chapters_readable=function(path,...)
        local result=scan(path,...)
        if path==damaged then
            local file=assert(io.open(observed,'wb'));file:close()
            require('socket').sleep(.7)
        end
        return result
    end
    press(view,'Check offline chapters')
    local lfs=require('libs/libkoreader-lfs')
    pump(function() return lfs.attributes(observed)~=nil end)
    local original=damaged..'.original'
    assert(os.rename(damaged,original))
    local replacement=assert(io.open(damaged,'wb'))
    assert(replacement:write(before));assert(replacement:close())
    pump(function() return not host._cached_chapter_open end)
    assert(not view._shelf_popup,'report used a replaced EPUB')
    assert(os.rename(original,damaged))
    Archive.epub_chapters_readable=scan

    assert(host.library_db:putChapters(id,{}))
    local parked=catalog_path..'.offline-check'
    assert(os.rename(catalog_path,parked))
    menu=inspect(T(tr('%1 local chapters verified'),'3'))
    assert(#menu.item_table==5 and menu.item_table[1].text==tr('No complete saved catalog. Only known local chapters were checked.'))
    assert(menu.item_table[2].text==catalog[1].title,'the local EPUB catalog did not provide a readable chapter name')
    UI:close(menu)
    assert(os.rename(parked,catalog_path))
    assert(host.library_db:putChapters(id,catalog))
    assert(bytes(damaged)==before,'offline check modified the damaged EPUB')
    assert(not io.open(request_path,'rb'),'offline check used the network')
    host.client.request=request
    update(full,record.cached_file,record.cached_chapters)
    assert(os.remove(damaged) and os.remove(partial))
    print('PASS: offline EPUB check reports complete, partial, CRC-damaged and unknown catalog states, and cancels without network')
    return view
end
