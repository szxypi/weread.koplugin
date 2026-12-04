-- Installed-plugin probe. Publish real chapter EPUBs before taking the details offline.
return function(host,view,id,pump,press,evidence)
    local UI=require('ui/uimanager')
    local lfs=require('libs/libkoreader-lfs')
    local Cache=require('weread.lib.native_direct_cache')
    local Catalog=require('weread.lib.native_direct_catalog_store')
    local Crypto=require('weread.lib.crypto')
    local Identity=require('weread.lib.book_file_identity')
    local Util=require('weread.lib.plugin_util')
    local tr,T=Util.tr,Util.T
    local settings=host.settings
    local scope=assert(settings:get_auth_scope())
    local saved=assert(settings:get_book(id))
    local version=math.max(Identity.version(saved.bookVersion),1)
    local id_only='900091'
    local function live() return true end
    local function write(path,text)
        local file=assert(io.open(path,'wb'));assert(file:write(text));assert(file:close())
    end
    local function publish(book,edition,digest,chapter,account)
        local xhtml='<p>'..chapter.title..'</p>'
        return assert(Cache.publish(settings,account or scope.vid,{book_id=book,title='Synthetic E-Ink edition',author='Synthetic'},
            chapter,{book_id=book,chapter_uid=chapter.chapterUid,book_version=edition,source_channel='eink',
                coordinate_source_authoritative=false,missing_images=0,xhtml=xhtml,assets={},css='',
                source_sha256=Crypto.sha256_hex(xhtml),catalog_sha256=digest,reading_catalog_sha256=digest},live))
    end
    local digest=Crypto.sha256_hex('complete fixture catalog')
    local chapters={}
    for index=1,3 do
        chapters[index]={chapterUid=tostring(50+index),chapterIdx=index-1,title='E-Ink chapter '..index,
            catalog_order=index,catalog_count=3,catalog_prev=index>1 and tostring(49+index) or nil,
            catalog_next=index<3 and tostring(51+index) or nil}
    end
    assert(Catalog.save(host.library_db,settings,host.client,scope,
        {book_id=id,version=version,reading_digest=digest,chapters=chapters},live))
    local copies={}
    for index,chapter in ipairs(chapters) do copies[index]=publish(id,version,digest,chapter) end
    publish(id,version-1,digest,chapters[2])
    publish(id,version,digest,chapters[2],'900092')
    local local_chapter={chapterUid='71',chapterIdx=0,title='Local E-Ink chapter'}
    local local_digest=Crypto.sha256_hex('local fixture catalog without a saved copy')
    publish(id_only,3,local_digest,local_chapter)
    local missing_entry=publish(id_only,3,local_digest,{chapterUid='72',chapterIdx=1,title='Index lost'})
    local index_path=assert(missing_entry.path:match('^(.+)/'))..'/entry.txt'
    assert(os.remove(index_path))

    local request_path=evidence..'/offline-eink-check-network'
    local request=host.client.request
    host.client.request=function()
        write(request_path,'unexpected request')
        error('offline E-Ink check made a network request')
    end
    local function action(label)
        for _,item in ipairs(view.data.actions) do if item.text==tr(label) then return item end end
    end
    local function inspect(subtitle,states)
        press(view,'Check offline E-Ink chapters')
        pump(function() return not host._cached_chapter_open end)
        local menu=assert(view._shelf_popup,'offline E-Ink check did not open a result menu')
        assert(menu.title==tr('Offline E-Ink chapter check') and menu.subtitle==subtitle,menu.subtitle)
        assert(#menu.item_table==#states)
        for index,label in ipairs(states) do
            assert(menu.item_table[index].mandatory==(label and tr(label) or nil),'unexpected E-Ink status at chapter '..index)
        end
        return menu
    end
    local function dismiss_notices()
        while UI:getTopmostVisibleWidget() and UI:getTopmostVisibleWidget()~=view do
            UI:close(UI:getTopmostVisibleWidget())
        end
    end
    local function open(book)
        dismiss_notices()
        UI:close(view)
        view=assert(host:showBookMenu(book))
        pump(function() return not host._book_detail_cache_status end)
    end
    open(saved)
    assert(action('Check offline chapters') and action('Check offline E-Ink chapters'),'both formats need separate checks')
    local directory=assert(Cache.book_directory(settings,scope.vid,id))
    local parent,name=directory:match('^(.+)/([^/]+)$')
    local presence=parent..'/.native-presence-'..name
    assert(os.remove(presence))
    local menu=inspect(T(tr('%1 of %2 chapters verified'),'3','3'),{'Ready offline','Ready offline','Ready offline'})
    UI:close(menu)
    assert(not lfs.attributes(presence),'coverage repaired the download presence badge')
    assert(os.remove(copies[2].path))
    local damaged=assert(io.open(copies[3].path,'ab'))
    assert(damaged:write('damaged EPUB bytes'));assert(damaged:close())
    menu=inspect(T(tr('%1 of %2 chapters verified'),'1','3'),{'Ready offline','No saved E-Ink chapter','Could not verify'})
    UI:forceRePaint();require('device').screen:shot(evidence..'/offline-eink-chapter-check.png')
    UI:close(menu)
    assert(not lfs.attributes(presence),'coverage changed the download presence badge')

    local check=Cache.check_saved
    Cache.check_saved=function(...)
        require('socket').sleep(1)
        return check(...)
    end
    press(view,'Check offline E-Ink chapters')
    local job=assert(host._cached_chapter_open)
    local responsive=false
    UI:scheduleIn(.1,function() responsive=true end)
    pump(function() return job.busy~=nil end)
    assert(responsive and not view._shelf_popup,'E-Ink verification blocked the interface')
    job.busy:onTapClose()
    assert(not host._cached_chapter_open and not view._shelf_popup,'cancelled E-Ink check opened a result')
    Cache.check_saved=check

    local observed=evidence..'/offline-eink-check-observed'
    Cache.check_saved=function(...)
        local status,proof=check(...)
        if status==2 then
            write(observed,'verified')
            require('socket').sleep(.7)
        end
        return status,proof
    end
    press(view,'Check offline E-Ink chapters')
    pump(function() return lfs.attributes(observed)~=nil end)
    local first_receipt=assert(copies[1].path:match('^(.+)/'))..'/receipt.txt'
    assert(os.rename(first_receipt,first_receipt..'.parked'))
    write(first_receipt,'late replaced download receipt')
    pump(function() return not host._cached_chapter_open end)
    assert(not view._shelf_popup,'E-Ink coverage used a replaced download receipt')
    assert(os.rename(first_receipt..'.parked',first_receipt))
    Cache.check_saved=check

    open({bookId=id_only,title='E-Ink only',author='Synthetic'})
    assert(not action('Check offline chapters') and action('Check offline E-Ink chapters'),'E-Ink-only details need a local check')
    menu=inspect(T(tr('%1 local chapters verified'),'1'),{
        false,'Ready offline',
    })
    assert(menu.item_table[1].text==tr('No complete saved catalog. Only known local chapters were checked.'))
    UI:close(menu)
    assert(not lfs.attributes(index_path),'coverage rebuilt an absent copy index')

    local conflicting_digest=Crypto.sha256_hex('another E-Ink source for the same version')
    publish(id_only,3,conflicting_digest,local_chapter)
    publish(id_only,3,local_digest,{chapterUid='73',chapterIdx=2,title='Independent E-Ink chapter'})
    menu=inspect(T(tr('%1 local chapters verified'),'1'),{false,'Could not verify','Ready offline'})
    UI:close(menu)
    assert(not lfs.attributes(request_path),'offline E-Ink check used the network')
    host.client.request=request
    open(settings:get_book(id))
    print('PASS: offline E-Ink checks complete, missing, damaged and local-only chapters without repairing or contacting the network')
    return view
end
