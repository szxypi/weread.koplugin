return function(host,count,home,pump,control,active)
    local UI=require('ui/uimanager')
    local Identity=require('weread.lib.mp_cache_identity')
    local Store=require('weread.lib.mp_saved_article_store')
    local tr=require('weread.lib.i18n').tr
    local settings,library=host.settings,host.library_db
    local article_route='/web/mp/content'
    local writes=count('/web/book/read')
    local articles={}
    for index,id in ipairs({'cache-fixture-a/b','cache-fixture-a_b','cache-fixture-c','cache-fixture-d'}) do
        articles[index]={reviewId=id,title='合成批量文章 '..index}
    end
    local function book(suffix)
        return {book_id='MP_WXS_900120'..suffix,title='合成批量公众号',cache_dir=settings.data_dir..'/mp-batch-'..suffix,
            mp_articles=articles}
    end
    local function path(channel,index)
        local key=Identity.key(channel,articles[index])
        if Identity.valid(channel.cache_dir,key) then return Identity.path(channel.cache_dir,key) end
    end
    local function show(channel)
        host:closeWeReadUI()
        return host:showMPArticleList(channel,articles)
    end
    local function begin(source,selection,shortcut)
        source:onLeftButtonTap()
        local filter=assert(source._shelf_popup)
        for _,row in ipairs(filter.buttons) do
            if row[1].text==tr('Save articles for offline reading') then row[1].callback();break end
        end
        local menu=assert(source._shelf_popup)
        assert(menu.title==tr('Save articles for offline reading') and menu.item_table[2].article==articles[1])
        for _,index in ipairs(selection) do menu:onMenuSelect(menu.item_table[index+1]) end
        if shortcut then menu:onLeftButtonTap() else menu:onMenuSelect(menu.item_table[1]) end
        local confirm=assert(menu._shelf_popup)
        confirm.ok_callback()
        return assert(host._mp_batch_download)
    end
    local function finished(source)
        pump(function() return not host._mp_batch_download end)
        assert(not host.busy_message and host._mp_article_list_view==source and not source._shelf_popup)
        local message=assert(UI:getTopmostVisibleWidget().text)
        UI:close(UI:getTopmostVisibleWidget())
        return message
    end
    local function wait_article(channel,index)
        local key=Identity.key(channel,articles[index])
        pump(function() return host.mp_download_job and host.mp_download_job.input.key==key end)
    end

    local opened=0
    local open_file=host.openFile
    host.openFile=function() opened=opened+1 end
    local channel=book('1')
    assert(require('weread.lib.content').save_mp_article_html(settings,channel,articles[1],'<p>批量原有正文</p>'))
    local previous=assert(path(channel,1))
    local old_stamp=require('weread.ui.cached_chapter_open').stamp(previous)
    local source=show(channel)
    local before=count(article_route)
    local successful=begin(source,{3,1,2},true)
    local message=finished(source)
    assert(message:find('3/3',1,true) and count(article_route)==before+2,'batch did not skip one previously cached article')
    assert(require('weread.ui.cached_chapter_open').stamp(previous)==old_stamp and path(channel,2) and path(channel,3))
    local records=assert(Store.list(library,library:accountKey(),channel.book_id))
    assert(#records[channel.book_id].articles==3 and source.item_table[3].mandatory==tr('Cached'),
        'batch content was not registered for normal offline discovery')

    channel=book('2');source=show(channel)
    begin(source,{1,2,3})
    wait_article(channel,1)
    pump(function() return path(channel,1) end)
    control{match=article_route,status=503,times=1,delay=4}
    wait_article(channel,2)
    pump(function() return active(article_route) end)
    local stage=host.mp_download_job.stage.directory
    UI:getTopmostVisibleWidget().buttons[1][1].callback()
    assert(finished(source):find('1/3',1,true) and not path(channel,2) and not path(channel,3))
    pump(function() return not active(article_route) and not require('libs/libkoreader-lfs').symlinkattributes(stage) end)
    control{match='',times=0,delay=0}
    before=count(article_route)
    local batch=begin(source,{1,2,3})
    successful.finish('cancelled')
    assert(host._mp_batch_download==batch,'a stale dialog stopped a newer batch')
    assert(finished(source):find('3/3',1,true) and count(article_route)==before+2 and path(channel,2) and path(channel,3))

    channel=book('3');source=show(channel)
    begin(source,{1,2,3});wait_article(channel,1)
    pump(function() return path(channel,1) end)
    control{match=article_route,status=429,times=1,delay=0}
    before=count(article_route)
    assert(finished(source):find('1/3',1,true) and count(article_route)==before+1
        and not path(channel,2) and not path(channel,3),'rate-limited batch continued')
    control{match='',times=0,delay=0}

    channel=book('4');source=show(channel)
    begin(source,{1,2,3});wait_article(channel,1)
    pump(function() return path(channel,1) end)
    control{match=article_route,status=503,times=1,delay=4}
    wait_article(channel,2)
    pump(function() return active(article_route) end)
    local connected=host.isNetworkConnected
    host.isNetworkConnected=function() return false end
    host:onNetworkDisconnected()
    assert(finished(source):find('1/3',1,true) and not path(channel,2) and not path(channel,3))
    host.isNetworkConnected=connected
    pump(function() return not active(article_route) end)
    control{match='',times=0,delay=0}

    channel=book('5');source=show(channel)
    control{match=article_route,status=503,times=1,delay=4}
    before=count(article_route)
    begin(source,{1,2});wait_article(channel,1)
    pump(function() return active(article_route) end)
    UI:close(source)
    assert(not host._mp_batch_download and not host.busy_message and not host.mp_download_job,'closed article list retained a batch')
    pump(function() return not active(article_route) end)
    assert(count(article_route)==before+1 and not path(channel,1) and not path(channel,2))
    control{match='',times=0,delay=0}

    channel=book('6');source=show(channel)
    control{match=article_route,status=429,times=1,delay=.65}
    before=count(article_route)
    local foreign=begin(source,{1,2});wait_article(channel,1)
    pump(function() return active(article_route) end)
    local account_key=library.accountKey
    library.accountKey=function() return 'different-account' end
    pump(function() return not host._mp_batch_download end)
    library.accountKey=account_key
    assert(not foreign.current() and count(article_route)==before+1 and not path(channel,1) and not path(channel,2),
        'changed account accepted a late result or started the next article')
    control{match='',times=0,delay=0}

    assert(opened==0 and writes==count('/web/book/read'),'batch opened a reader or sent reading data')
    host.openFile=open_file
    host:closeWeReadUI()
    local report={result='PASS',synthetic_only=true,cached_copy_preserved=true,registered=true,cancel_and_resume=true,
        rate_limit_stops=true,disconnect_stops=true,closed_view_stops=true,account_change_stops=true,
        stale_button_ignored=true,reader_opened=false,reading_writes=0}
    local file=assert(io.open(home..'/../evidence/mp-batch-download.json','w'))
    file:write(host.client:json_encode(report));file:close()
    print('PASS: native offline article selection and paced downloads, cache reuse, registration and cancel/network/owner guards')
end
