-- Exercise the installed reader's mixed-format navigation with networking blocked.
return function(input,id,host,home,pump)
    local UI=require('ui/uimanager')
    local Reader=require('apps/reader/readerui')
    local Content=require('weread.lib.content')
    local Identity=require('weread.lib.book_file_identity')
    local Source=require('weread.lib.position_source')
    local tr=require('weread.lib.plugin_util').tr
    local link_connected=false
    require('ui/network/manager').isConnected=function() return link_connected end
    local Client=require('weread.lib.client')
    local request=Client.request
    local attempts=home..'/chapter-service-attempts-'..input.mode
    local response_status=503
    function Client:request(...)
        if not link_connected then return request(self,...) end
        local log=assert(io.open(attempts,'ab'));assert(log:write('attempt\n'));log:close()
        return nil,response_status,{}
    end
    local function expect_local_handoff()
        assert(link_connected and not require('libs/libkoreader-lfs').attributes(attempts),
            'connected reader used the unavailable service for a downloaded chapter')
    end
    local function press(button_id)
        local top=assert(UI:getTopmostVisibleWidget())
        local button=assert(top:getButtonById(button_id),button_id)
        assert(button.enabled~=false,button_id..' was disabled')
        UI:forceRePaint();button:onTapSelectButton()
    end
    local function quick(active,button_id)
        assert(active:onShowWeReadQuickMenu())
        pump(function()
            local top=UI:getTopmostVisibleWidget()
            return top and top.getButtonById and top:getButtonById(button_id)
        end)
        press(button_id)
    end
    if input.mode=='fallback_eink_checkpoint_adjacent' then
        local Plan=require('weread.lib.native_direct_batch_plan')
        local normalized={}
        for uid=37,40 do
            normalized[#normalized+1]={chapterUid=tostring(uid),chapterIdx=uid,title='Synthetic chapter '..uid}
        end
        local pid=tonumber(require('ffi').C.getpid())
        local found
        G_reader_settings:saveSetting('end_document_action','next_file')
        Client.request=function()
            assert(io.open(attempts,'w')):close()
            error('opening saved chapter attempted a network request')
        end
        local lfs=require('libs/libkoreader-lfs')
        local function bytes(path)
            local input_file=assert(io.open(path,'rb'))
            local value=assert(input_file:read('*a'));assert(input_file:close());return value
        end
        local function write(path,value)
            local output=assert(io.open(path,'wb'));assert(output:write(value));assert(output:close())
        end
        for _,kind in ipairs({'standard','selected'}) do
            local opener=found and found.weread or host
            opener:openFile(input.alternative)
            pump(function() return Reader.instance and Reader.instance.document.file==input.alternative end)
            local native=Reader.instance;local plugin=native.weread
            local books_now=plugin.settings:get('books',{});local book_now=assert(books_now[id])
            book_now.cached_chapters={}
            book_now.cached_full_book,book_now.cached_file,book_now.chapters=nil,nil,nil
            plugin.settings:set('books',books_now);assert(plugin.settings:flush())
            assert(plugin.library_db:putChapters(id,{}))
            local shared=Content.catalog_cache_path(plugin.settings,book_now)
            if lfs.attributes(shared) then assert(os.remove(shared)) end
            local scope=assert(plugin.settings:get_auth_scope())
            local store=Plan:new(plugin.library_db,scope,kind)
            local function live() return Reader.instance==native end
            local chapters=kind=='selected' and {normalized[3]} or normalized
            local seed=assert(Plan.standard_catalog(id,Identity.version(book_now.bookVersion),chapters))
            local dir=Content.book_resolved_dir(plugin.settings,id,book_now)
            local lease=assert(require('weread.lib.book_operation').prepare(dir))
            local plan=assert(store:begin(seed,nil,nil,live,store:catalogSlot(seed)))
            local selection=kind=='selected' and require('weread.lib.crypto').sha256_hex(store.account..':'..plan.digest)
            local workspace=assert(Content.open_full_download_workspace(plugin.settings,book_now,selection,nil,nil,plan.slot))
            workspace.checkpoint_scope=assert(store:checkpointScope(plan))
            assert(Content.save_download_catalog(workspace,normalized,true))
            assert(Content.save_full_download_css(workspace,''))
            local checkpoint_index=kind=='selected' and 1 or 3
            local marker='Readable next chapter from a '..kind..' paused download'
            local body=assert(Content.save_full_download_chapter(workspace,normalized[3],checkpoint_index,'<p>'..marker..'</p>',plan.version))
            local receipt=assert(Content.full_download_checkpoint_path(workspace,normalized[3],checkpoint_index))
            local original,proof=bytes(body),bytes(receipt)
            lease:release()
            local page=native:getCurrentPage()
            if kind=='standard' then
                local load=Content.load_completed_download_chapter
                Content.load_completed_download_chapter=function(...)
                    assert(tonumber(require('ffi').C.getpid())~=pid,'the saved text was checked on the interface')
                    require('socket').sleep(1)
                    return load(...)
                end
                quick(plugin,'next_chapter')
                pump(function() local job=plugin._cached_chapter_open;return job and job.cleanup and job.busy end)
                plugin._cached_chapter_open.busy:onTapClose()
                Content.load_completed_download_chapter=load
                assert(live() and native:getCurrentPage()==page and not plugin._cached_chapter_open
                    and not plugin._native_direct_navigation and not plugin.settings:get_book(id).cached_chapters['39'])
                write(body,original..'<!-- altered -->')
                quick(plugin,'next_chapter')
                pump(function() return plugin._native_direct_reading and plugin._native_direct_reading.menu end)
                assert(live() and native:getCurrentPage()==page and not plugin.settings:get_book(id).cached_chapters['39'])
                UI:close(plugin._native_direct_reading.menu)
                write(body,original)
            end
            native.rolling:onGotoPage(native.document:getPageCount())
            native.rolling:onGotoViewRel(1)
            pump(function() return Reader.instance and not live() end)
            found=Reader.instance;local found_host=found.weread
            assert(tostring(found_host:detectWeReadBook())==id
                and found_host.settings:get_book(id).cached_chapters['39']==found.document.file)
            local hits=assert(found.document:findAllText(marker,false,0,4,false,0));assert(#hits==1)
            assert(bytes(body)==original and bytes(receipt)==proof and not lfs.attributes(shared))
            assert(store:remove(id,plan,function() return true end),'reading changed the paused download record')
            assert(not lfs.attributes(attempts),'opening saved text performed a network request')
        end
        Client.request=request
        return
    end
    local cache=host.settings:get('cache');cache.auto_prefetch_next_chapter=false;host.settings:set('cache',cache)
    -- Keep the selected native copy's original page from the preceding process.
    local file=assert(io.open(home..'/anchor','rb'))
    local anchor=assert(file:read('*a'));assert(file:close())
    local book=assert(host.settings:get_book(id))
    local catalog,paths={},{}
    for uid=34,40 do
        local key=tostring(uid)
        local chapter={chapterUid=key,chapterIdx=uid,title='Synthetic chapter '..key,wordCount=4000}
        catalog[#catalog+1]=chapter
        if uid==35 or uid==36 or uid==38 or uid==39 then
            local text='<p>'..string.rep('Synthetic sentence in chapter '..key..'. ',450)..'</p>'
            local reference
            if uid==39 then
                text='<html><body>'..text..'<p>Standard chapter paragraph 50 has a distinct source.</p></body></html>'
                reference=assert(Source.capture(book,chapter,text,'web_xhtml'))
            end
            paths[key]=assert(Content.save_chapter_epub(host.settings,book,chapter,text,{},'',Identity.capture(book),reference))
        end
    end
    local combined=assert(Content.save_book_epub(host.settings,book,{catalog[6],catalog[7]},{
        ['39']='<p>'..string.rep('Combined EPUB chapter 39. ',250)..'</p>',
        ['40']='<p>'..string.rep('Combined EPUB chapter 40. ',250)..'</p>',
    },'mixed-offline',{},'',nil,Identity.capture(book)))
    book.cached_full_book,book.cached_file,book.cached_chapters=combined,nil,paths
    local books=host.settings:get('books',{});books[id]=book
    host.settings:set('books',books);host.settings:flush()
    assert(host.library_db:putChapters(id,catalog))
    local function open_standard(uid)
        local opener=Reader.instance and Reader.instance.weread or host
        opener:openFile(paths[uid])
        pump(function() return Reader.instance and Reader.instance.document.file==paths[uid] end)
        local reader=Reader.instance
        assert(tostring(reader.weread:detectWeReadBook())==id and reader.document:getPageCount()>=2)
        return reader,reader.weread
    end
    local function choose(reader,active)
        pump(function() return active._native_direct_reading and active._native_direct_reading.menu end)
        local menu=assert(active._native_direct_reading.menu)
        assert(Reader.instance==reader and #menu.item_table==1 and menu.title==tr('Choose a saved chapter copy'),
            'adjacent reading did not offer only the matching E-Ink chapter')
        return menu
    end
    local function expect_eink(menu,path)
        path=path or input.path
        menu:onMenuSelect(menu.item_table[1])
        pump(function() return Reader.instance and Reader.instance.document.file==path end)
        if path==input.path then
            assert(Reader.instance.document:isXPointerInCurrentPage(anchor),'E-Ink chapter lost its saved page')
        end
    end
    local function forget_standard(active,uid)
        local stored=active.settings:get('books',{})
        stored[id].cached_chapters[uid]=nil
        active.settings:set('books',stored);active.settings:flush()
    end

    local reader,active=open_standard('36')
    local standard_page=reader:getCurrentPage()
    quick(active,'next_chapter')
    local menu=choose(reader,active)
    UI:close(menu)
    assert(not active._native_direct_reading and reader:getCurrentPage()==standard_page)
    quick(active,'next_chapter')
    choose(reader,active)
    reader.rolling:onGotoPage(standard_page==1 and 2 or 1)
    assert(not active._native_direct_reading and Reader.instance==reader,
        'a page turn retained the E-Ink chapter chooser')
    link_connected=true
    quick(active,'next_chapter');expect_eink(choose(reader,active))
    expect_local_handoff()
    link_connected=false

    reader,active=open_standard('38')
    link_connected=true
    quick(active,'reader_progress')
    pump(function() return active._weread_reader_progress and active._weread_reader_progress.dialog end)
    press('progress_previous_chapter');expect_eink(choose(reader,active))
    expect_local_handoff()
    link_connected=false

    reader,active=open_standard('35')
    quick(active,'previous_chapter')
    pump(function() return active._saved_chapter_menu~=nil end)
    assert(Reader.instance==reader and not active._native_direct_reading
        and active._saved_chapter_menu.subtitle==tr('Chapter unavailable offline'),
        'a different E-Ink chapter replaced the unavailable target')
    UI:close(active._saved_chapter_menu)
    local fallback=0
    link_connected=true
    function active:downloadChapterAndRead(candidate,chapter,_complete,current)
        assert(tostring(candidate.book_id or candidate.bookId)==id and tostring(chapter.chapterUid)=='34' and current())
        fallback=fallback+1
    end
    quick(active,'previous_chapter')
    pump(function() return fallback>0 end)
    assert(fallback==1 and Reader.instance==reader and not active._native_direct_reading,
        'a genuine connected cache miss lost or repeated the download continuation')
    expect_local_handoff()
    link_connected=false

    reader,active=open_standard('36')
    G_reader_settings:saveSetting('end_document_action','next_file')
    reader.rolling:onGotoPage(reader.document:getPageCount())
    reader.rolling:onGotoViewRel(1)
    expect_eink(choose(reader,active))

    -- 37 and 38 are the downloaded native chapters. 38 is also available as
    -- a regular chapter in this fixture, so verify native still takes priority.
    reader=Reader.instance;active=reader.weread
    quick(active,'next_chapter')
    pump(function() return Reader.instance and Reader.instance.document.file==input.alternative end)
    reader,active=open_standard('39')
    reader.rolling:onGotoPage(2)
    local saved_page=reader:getCurrentPage()
    assert(saved_page==2)
    forget_standard(active,'38')
    quick(active,'previous_chapter');expect_eink(choose(reader,active),input.alternative)
    reader=Reader.instance;active=reader.weread
    local source_page=reader:getCurrentPage()
    local Archive=require('weread.lib.source_archive')
    local probe=Archive.epub_container_readable
    local pid=tonumber(require('ffi').C.getpid())
    function Archive.epub_container_readable(path)
        if path==paths['39'] then
            assert(tonumber(require('ffi').C.getpid())~=pid,'regular EPUB was checked on the interface')
            require('socket').sleep(.85)
        end
        return probe(path)
    end
    link_connected=true
    quick(active,'next_chapter')
    pump(function() return active._cached_chapter_open~=nil end)
    reader.rolling:onGotoPage(source_page==1 and 2 or 1)
    assert(not active._cached_chapter_open and not active._native_direct_navigation and Reader.instance==reader,
        'turning the E-Ink page did not cancel the pending EPUB open')
    Archive.epub_container_readable=probe
    reader.rolling:onGotoPage(source_page)
    quick(active,'reader_progress')
    pump(function() return active._weread_reader_progress and active._weread_reader_progress.dialog end)
    press('progress_next_chapter')
    pump(function() return Reader.instance and Reader.instance.document.file==paths['39'] end)
    assert(Reader.instance:getCurrentPage()==saved_page,'the regular chapter lost its saved page after the round trip')
    expect_local_handoff()
    link_connected=false

    reader=Reader.instance;active=reader.weread
    forget_standard(active,'39')
    quick(active,'previous_chapter');expect_eink(choose(reader,active),input.alternative)
    reader=Reader.instance
    link_connected=true
    reader.rolling:onGotoPage(reader.document:getPageCount())
    reader.rolling:onGotoViewRel(1)
    pump(function() return Reader.instance and Reader.instance.document.file==combined end)
    local Dom=require('weread.lib.source_dom')
    local target=assert(Dom.chapter_start(Reader.instance.document,id,'39'))
    pump(function() return Reader.instance.document:isXPointerInCurrentPage(target) end)
    expect_local_handoff()
    link_connected=false

    -- Search from each kind of reader using actual EPUB source records.
    local mixed=Reader.instance.weread
    local stored=mixed.settings:get('books',{})
    stored[id].cached_chapters['39']=paths['39']
    mixed.settings:set('books',stored);mixed.settings:flush()
    local Search=require('weread.ui.cached_book_search')
    local old_limit=Search.MAX_RESULTS
    local function search(plugin)
        quick(plugin,'search_cached')
        pump(function() return plugin._cached_book_search_owner and plugin._cached_book_search_owner.input end)
        local owner=assert(plugin._cached_book_search_owner,'mixed reader did not start the shared search')
        local input_widget=assert(owner.input)
        input_widget:setInputText('paragraph 50');input_widget.buttons[1][2].callback()
        pump(function() return not owner.job and (owner.finished or owner.limit) end)
        return owner
    end
    local function row(owner,needle)
        for _,item in ipairs(owner.menu.item_table) do if item.text:find(needle,1,true) then return item end end
        error('missing mixed search result or action: '..needle)
    end
    local standard_label=' · '..tr('Standard download')..' · '
    local eink_label=' · '..tr('E-Ink download')..' · '
    Search.MAX_RESULTS=2
    local results=search(mixed)
    assert(#results.value==2 and results.limit and results.value[1].chapter_uid=='39'
        and results.value[2].entry.chapter_uid=='37')
    assert(row(results,standard_label) and row(results,eink_label))
    local first=results.value
    results.menu:onMenuSelect(row(results,tr('Search next batch (keeps only the previous batch)')))
    pump(function() return not results.job and results.finished end)
    assert(results.previous==first and #results.value==1 and results.value[1].entry.chapter_uid=='38')
    results.menu:onMenuSelect(row(results,tr('Show previous result batch')))
    results.menu:onMenuSelect(row(results,eink_label))
    pump(function() return Reader.instance and Reader.instance.document.file==input.path end)
    local native_reader=Reader.instance
    local native_host=native_reader.weread
    pump(function() return not native_host._native_direct_search_incoming and not native_host._native_direct_search_open end)
    local hit=first[2]
    local identity=Identity.read_document(native_reader.document,id)
    local index=assert(Dom.open_direct_prepared(native_reader.document,id,hit.entry.chapter_uid,identity,{
        is_current=function() return Reader.instance==native_reader and native_reader.document.file==input.path end,
    }))
    local point=assert(index:locate_anchor(hit.match.anchor))
    assert(native_reader.document:isXPointerInCurrentPage(point.xpointer),'mixed result missed the E-Ink text')

    Search.MAX_RESULTS=old_limit
    quick(native_host,'search_cached')
    pump(function() return native_host._cached_book_search_owner and native_host._cached_book_search_owner.input end)
    local waiting=native_host._cached_book_search_owner
    waiting.input:setInputText('paragraph 50');waiting.input.buttons[1][2].callback()
    native_reader.rolling:onGotoPage(native_reader:getCurrentPage()==1 and 2 or 1)
    assert(not native_host._cached_book_search_owner,'turning the E-Ink page left an old mixed search running')
    results=search(native_host)
    assert(#results.value==3 and results.value[1].entry and results.value[3].chapter_uid=='39',
        'search from an E-Ink chapter omitted its regular download')
    results.menu:onMenuSelect(row(results,standard_label))
    pump(function() return Reader.instance and Reader.instance.document.file==paths['39'] end)
    local found=Reader.instance
    pump(function() return found.weread.progress_sync.source_anchor~=nil end)
    local anchor_record=assert(found.weread.progress_sync.source_anchor)
    assert(found.document:isXPointerInCurrentPage(anchor_record.xpointer)
        and found.document:getCurrentPage()>2,'mixed result missed the regular chapter text')

    -- The next chapter only exists in the combined file. Take it away and
    -- rate-limit a confirmed request while the current chapter stays open.
    assert(os.rename(combined,combined..'.hidden'))
    response_status=429;link_connected=true
    found.rolling:onGotoPage(found.document:getPageCount())
    local end_page=found:getCurrentPage()
    found.rolling:onGotoViewRel(1)
    local confirm
    pump(function()
        local top=UI:getTopmostVisibleWidget()
        if top and top.ok_text==tr('Download') then confirm=top;return true end
    end)
    assert(Reader.instance==found and found:getCurrentPage()==end_page)
    confirm.ok_callback();UI:close(confirm)
    local found_host=found.weread
    pump(function() return found_host._saved_chapter_menu~=nil end)
    local picker=found_host._saved_chapter_menu
    assert(UI:getTopmostVisibleWidget()==picker and Reader.instance==found and found:getCurrentPage()==end_page
        and not found_host.downloader._active_job and not found_host._full_download_recovery
        and picker.subtitle==tr('WeRead is limiting requests. Please try again later.'),
        'limited next chapter hid the downloaded choices or changed the current page')
    local alternatives=0
    for _,entry in ipairs(picker.item_table) do
        assert(entry.chapter_id~='40','the unavailable chapter appeared among saved chapters')
        if entry.chapter_id and entry.chapter_id~='39' and entry.select_enabled then alternatives=alternatives+1 end
    end
    assert(alternatives>0,'the fallback lost the other available chapters')
    UI:close(picker)
    assert(Reader.instance==found and found:getCurrentPage()==end_page)
    local log=assert(io.open(attempts,'r'));assert(log:read('*a')=='attempt\n');assert(log:close())
    assert(os.rename(combined..'.hidden',combined))
    link_connected=false

    Client.request=request
end
