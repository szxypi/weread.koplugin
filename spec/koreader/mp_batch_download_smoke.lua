return function(host,count,home,pump,control,active)
    local UI=require('ui/uimanager')
    local Identity=require('weread.lib.mp_cache_identity')
    local Store=require('weread.lib.mp_saved_article_store')
    local Util=require('weread.lib.plugin_util')
    local tr,T=Util.tr,Util.T
    local settings,library=host.settings,host.library_db
    local article_route='/web/mp/content'
    local writes=count('/web/book/read')
    local articles={}
    for index,id in ipairs({'cache-fixture-a/b','cache-fixture-a_b','cache-fixture-c','cache-fixture-d'}) do
        articles[index]={reviewId=id,title='合成批量文章 '..index}
    end
    for index=5,45 do
        articles[index]={reviewId='batch-fixture-'..index,title=(index==45 and '其他文章 ' or '合成批量文章 ')..index}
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
    local function filter_action(source,label)
        source:onLeftButtonTap()
        local filter=assert(source._shelf_popup)
        for _,row in ipairs(filter.buttons) do
            if row[1].text==tr(label) then return row[1].callback() end
        end
        error('Missing article filter action')
    end
    local function find_titles(menu,text)
        filter_action(menu,'Find article titles')
        local dialog=assert(menu._shelf_popup)
        dialog:setInputText(text);dialog.buttons[1][3].callback()
    end
    local function choose(source,selection)
        filter_action(source,'Save articles for offline reading')
        local menu=assert(source._shelf_popup)
        assert(menu.title==tr('Save articles for offline reading') and menu.item_table[2].article==articles[1])
        for _,index in ipairs(selection) do menu:onMenuSelect(menu.item_table[index+1]) end
        return menu
    end
    local function confirm(menu,shortcut)
        if shortcut then
            menu:onLeftButtonTap()
            assert(menu._shelf_popup).buttons[1][1].callback()
        else menu:onMenuSelect(menu.item_table[1]) end
        return assert(menu._shelf_popup).ok_callback
    end
    local function begin(source,selection,shortcut)
        local menu=choose(source,selection)
        confirm(menu,shortcut)()
        return assert(host._mp_batch_download),menu
    end
    local function finished(source,picker)
        pump(function() return not host._mp_batch_download end)
        assert(not host.busy_message and host._mp_article_list_view==source and source._shelf_popup==picker,
            'article list did not retain the expected selection window')
        local message=assert(UI:getTopmostVisibleWidget().text)
        UI:close(UI:getTopmostVisibleWidget())
        assert(UI:getTopmostVisibleWidget()==(picker or source),'batch did not return to its original window')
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
    find_titles(source,'合成批量')
    source.itemnumber=source.perpage+2;source:onGotoPage(2);source.itemnumber=nil
    local subtitle,source_focus=source.subtitle,assert(source:getFocusItem()).idx
    assert(subtitle:find('合成批量',1,true) and #source.item_table==48)
    before=count(article_route)
    local picker=choose(source,{1,2})
    assert(#picker.item_table==45 and picker.subtitle==subtitle,'batch did not inherit the title search')
    filter_action(picker,'Clear title search')
    assert(#picker.item_table==46)
    picker.itemnumber=picker.perpage+2;picker:onGotoPage(2);picker.itemnumber=nil
    local unfiltered_focus=assert(picker:getFocusItem())
    local unfiltered_entry,unfiltered_index=unfiltered_focus.entry,unfiltered_focus.idx
    find_titles(picker,'合成批量文章 3')
    assert(picker.item_table[2].article==articles[3])
    picker:onMenuSelect(unfiltered_entry)
    picker:onMenuSelect(picker.item_table[2])
    assert(picker.item_table[1].text==T(tr('Save selected articles (%1)'),3) and picker.item_table[2].selected
        and count(article_route)==before,'title search lost hidden selections or made a request')
    local narrow_items=picker.item_table
    filter_action(picker,'Find article titles')
    local abandoned=assert(picker._shelf_popup)
    abandoned:setInputText('其他文章');abandoned.buttons[1][1].callback()
    assert(picker.item_table==narrow_items and picker.subtitle==T(tr('Search: %1'),'合成批量文章 3'))
    find_titles(picker,'没有这样的文章')
    assert(picker.item_table[2].text==tr('No matching articles.') and picker.item_table[2].select_enabled==false
        and picker.item_table[1].text==T(tr('Save selected articles (%1)'),3))
    filter_action(picker,'Clear title search')
    assert(picker.page==2 and picker:getFocusItem().idx==unfiltered_index
        and picker:getFocusItem().entry==unfiltered_entry and count(article_route)==before,
        'clearing title search did not restore the batch picker page and focus')
    find_titles(picker,'合成批量')
    picker.itemnumber=picker.perpage+2;picker:onGotoPage(2);picker.itemnumber=nil
    local picker_focus=assert(picker:getFocusItem()).idx
    local picker_subtitle=picker.subtitle
    local old_confirm=confirm(picker,true)
    old_confirm()
    wait_article(channel,1)
    pump(function() return path(channel,1) end)
    local first_stamp=require('weread.ui.cached_chapter_open').stamp(assert(path(channel,1)))
    control{match=article_route,status=503,times=1,delay=4}
    wait_article(channel,2)
    pump(function() return active(article_route) end)
    local stage=host.mp_download_job.stage.directory
    UI:getTopmostVisibleWidget().buttons[1][1].callback()
    assert(finished(source,picker):find('1/3',1,true) and not path(channel,2) and not path(channel,3))
    assert(picker.page==2 and picker:getFocusItem().idx==picker_focus and picker.subtitle==picker_subtitle
        and picker.item_table[1].text==T(tr('Continue saving selected articles (%1)'),3)
        and picker.item_table[2].selected and picker.item_table[3].selected and picker.item_table[4].selected
        and source.page==2 and source:getFocusItem().idx==source_focus and source.subtitle==subtitle,
        'cancel discarded the selected articles, filter or page focus')
    pump(function() return not active(article_route) and not require('libs/libkoreader-lfs').symlinkattributes(stage) end)
    control{match='',times=0,delay=0}
    before=count(article_route)
    old_confirm()
    assert(not host._mp_batch_download and count(article_route)==before,'stale confirmation replayed the batch')
    confirm(picker,true)()
    local batch=assert(host._mp_batch_download)
    successful.finish('cancelled')
    assert(host._mp_batch_download==batch,'a stale dialog stopped a newer batch')
    assert(finished(source):find('3/3',1,true) and count(article_route)==before+2 and path(channel,2) and path(channel,3)
        and require('weread.ui.cached_chapter_open').stamp(assert(path(channel,1)))==first_stamp
        and source.page==2 and source:getFocusItem().idx==source_focus and source.subtitle==subtitle,
        'resume did not reuse the confirmed copy or retain the filtered source page')

    channel=book('3');source=show(channel)
    local _,limited_picker=begin(source,{1,2,3});wait_article(channel,1)
    pump(function() return path(channel,1) end)
    control{match=article_route,status=429,times=1,delay=0}
    before=count(article_route)
    assert(finished(source,limited_picker):find('1/3',1,true) and count(article_route)==before+1
        and not path(channel,2) and not path(channel,3),'rate-limited batch continued')
    control{match='',times=0,delay=0}
    before=count(article_route)
    confirm(limited_picker,true)()
    assert(finished(source):find('3/3',1,true) and count(article_route)==before+2
        and path(channel,2) and path(channel,3),'rate-limited batch did not resume from its saved copies')

    channel=book('4');source=show(channel)
    local _,offline_picker=begin(source,{1,2,3});wait_article(channel,1)
    pump(function() return path(channel,1) end)
    control{match=article_route,status=503,times=1,delay=4}
    wait_article(channel,2)
    pump(function() return active(article_route) end)
    local connected=host.isNetworkConnected
    host.isNetworkConnected=function() return false end
    host:onNetworkDisconnected()
    assert(finished(source,offline_picker):find('1/3',1,true) and not path(channel,2) and not path(channel,3))
    before=count(article_route)
    confirm(offline_picker,true)()
    assert(not host._mp_batch_download and source._shelf_popup==offline_picker
        and count(article_route)==before,'offline resume discarded its selection or made a request')
    UI:close(UI:getTopmostVisibleWidget())
    -- Mock counters include the cancelled HTTP request after it leaves the server.
    pump(function() return not active(article_route) and count(article_route)==before+1 end)
    before=count(article_route)
    host.isNetworkConnected=connected
    host:onNetworkConnected()
    control{match='',times=0,delay=0}
    assert(not host._mp_batch_download and count(article_route)==before,'reconnection automatically retried the batch')
    confirm(offline_picker,true)()
    assert(finished(source):find('3/3',1,true) and count(article_route)==before+2
        and path(channel,2) and path(channel,3),'disconnected batch did not resume from its saved copies')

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

    channel=book('7');source=show(channel)
    picker=choose(source,{1,2})
    local foreign_resume=confirm(picker,true)
    local foreign_dialog=assert(picker._shelf_popup)
    before=count(article_route)
    library.accountKey=function() return 'different-account' end
    foreign_resume()
    library.accountKey=account_key
    assert(UI:getTopmostVisibleWidget()==foreign_dialog,'stale account action changed the visible confirmation')
    local replacement=show(channel)
    foreign_resume()
    assert(UI:getTopmostVisibleWidget()==replacement and not host._mp_batch_download
        and not replacement._shelf_popup and count(article_route)==before,
        'an old selection was accepted for a different account or after reopening the article list')

    channel=book('8');source=show(channel)
    picker=choose(source,{1,2})
    local move_resume=confirm(picker,true)
    local indexes=settings:get_book_indexes()
    indexes[channel.book_id]={cache_dir=channel.cache_dir..'-moved'}
    move_resume()
    indexes[channel.book_id]=nil
    assert(UI:getTopmostVisibleWidget()==picker,'confirmed stale cache target left a blocking notification')
    assert(not host._mp_batch_download and not active(article_route) and count(article_route)==before,
        'an old selection was accepted after its cache target moved')

    assert(opened==0 and writes==count('/web/book/read'),'batch opened a reader or sent reading data')
    host.openFile=open_file
    host:closeWeReadUI()
    local report={result='PASS',synthetic_only=true,cached_copy_preserved=true,registered=true,cancel_and_resume=true,
        rate_limit_stops=true,disconnect_stops=true,closed_view_stops=true,account_change_stops=true,
        stale_button_ignored=true,reader_opened=false,reading_writes=0,selected_and_focused=true,
        rate_limit_resume=true,disconnect_resume=true,offline_resume_no_request=true,moved_target_rejected=true,
        local_title_filter=true,selection_across_filters=true}
    local file=assert(io.open(home..'/../evidence/mp-batch-download.json','w'))
    file:write(host.client:json_encode(report));file:close()
    print('PASS: native offline article selection and paced downloads, cache reuse, registration and cancel/network/owner guards')
end
