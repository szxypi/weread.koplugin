-- Real plugin details -> native catalog -> ReaderUI; private data stays in tmpfs.
require('jit').off();require('ffi').log=function() end;require('setupkoenv')
assert(os.getenv('WEREAD_DIRECT_OWNER_TMPFS')=='1')
local home=assert(os.getenv('KO_HOME'));assert(home:match('^/dev/shm/'))
local plugin=home..'/plugins/weread.koplugin';package.path=plugin..'/?.lua;'..package.path
G_reader_settings=require('luasettings'):open(home..'/settings.reader.lua');G_defaults=require('luadefaults'):open()
G_reader_settings:saveSetting('extra_plugin_paths',{home..'/plugins'})
local Device=require('device');require('document/canvascontext'):init(Device)
local json=require('json');local input=json.decode(assert(io.stdin:read('*a')))
local live_cloud=input.live_cloud_resume==true
local saved_fallback=input.saved_fallback
local disconnect_phase=input.disconnect_phase
local batch_disconnect=input.batch_disconnect
if saved_fallback then
    assert(input.mock_endpoint and (input.exact_resume or batch_disconnect) and os.getenv('WEREAD_SYNTHETIC')=='1'
        and (input.read_entry=='shelf' or input.read_entry=='details' or batch_disconnect and input.read_entry=='reader')
        and saved_fallback.uid~=input.uid)
end
if disconnect_phase then assert(saved_fallback and (disconnect_phase=='catalog' or disconnect_phase=='chapter')) end
if batch_disconnect then assert(disconnect_phase=='catalog') end
if input.close_pending then
    assert(input.mock_endpoint and input.read_entry=='catalog' and os.getenv('WEREAD_SYNTHETIC')=='1')
    require('weread.ui.native_home_resume').record=function() return false end
end
if input.prefer_eink_chapters then assert(input.mock_endpoint and input.read_entry and os.getenv('WEREAD_SYNTHETIC')=='1') end
if live_cloud then
    assert(not input.mock_endpoint and input.read_entry=='shelf')
    if input.exact_resume then
        assert(not input.start_unread and type(input.cloud_excerpt)=='string'
            and #input.cloud_excerpt>=12 and #input.cloud_excerpt<=512)
    else
        assert(input.start_unread==true and input.cloud_chapter_uid=='0' and not input.cloud_excerpt)
    end
end
if input.missing_resume_source then assert(live_cloud and input.exact_resume) end
if input.native_txt then assert(live_cloud and input.exact_resume) end
if input.time_trial_txt then assert(input.book_version==0 and not input.exact_resume and not input.read_entry) end
if input.missing_txt_resume_source or input.wrong_cloud_offset then
    assert(input.mock_endpoint and input.exact_resume and input.plain_text and os.getenv('WEREAD_SYNTHETIC')=='1')
end
local Settings=require('weread.lib.settings');local settings=Settings:new()
settings:set('account',{user_vid=input.credentials.vid,name='Synthetic',login_method='qr'})
local web_fixture=input.prefer_eink_chapters and {
    wr_vid = input.credentials.vid,
    wr_skey = 'synthetic-web-access',
} or {}
settings:set('cookies',web_fixture)
local sync=settings:get('sync');sync.pull_on_open=false;sync.upload_on_close=false;sync.upload_interval_minutes=0;settings:set('sync',sync)
local cache=settings:get('cache');cache.show_annotations=false;cache.auto_prefetch_next_chapter=false
cache.download_book_images=false;cache.download_underlines_and_thoughts=false;settings:set('cache',cache)
local report=settings:get('read_report');report.enabled=false;settings:set('read_report',report);settings:flush()
local store={read=function() return input.credentials,1,nil,false end}
local Access=require('weread.lib.native_read_access');local capture=Access.capture
Access.capture=function(s,existing) return capture(s,existing or store) end
local Common=require('weread.ui.common')
local offline=input.offline==true
Common.isNetworkOnline=function() return not offline end;Common.isNetworkConnected=Common.isNetworkOnline
local function count_reads(name)
    local stream=io.open(home..'/'..name,'rb')
    if not stream then return end
    local reads=#assert(stream:read('*a'));assert(stream:close());return reads
end
local function diagnostic(name,value)
    local file=assert(io.open(home..'/native-home-'..name,'wb'));assert(file:write(value));assert(file:close())
end
local Archive=require('weread.lib.native_chapter_archive');local archive_read=Archive.read
Archive.read=function(...)
    local ok,value=pcall(archive_read,...)
    if not ok then
        local reasons={['E-Ink ZIP 文件名无效']='filename',['E-Ink ZIP 条目超限或不支持']='entry_limit',
            ['E-Ink ZIP 密码校验失败']='password',['E-Ink ZIP 内容校验失败']='checksum',
            ['E-Ink 章节清单未返回当前章节']='manifest_chapter',['E-Ink 未返回唯一章节正文']='body_selection',
            ['E-Ink 章节清单无法解析']='manifest_parse',['E-Ink 章节清单正文为空或超限']='body_limit'}
        local code='other'
        if type(value)=='string' then for pattern,reason in pairs(reasons) do
            if value:find(pattern,1,true) then code=reason;break end
        end end
        diagnostic('archive',code);error('archive verification failed',0)
    end
    diagnostic('archive','ok')
    return value
end
local Client=require('weread.lib.client');local previous=Client.request
Client.request=function(self,options)
    local count=assert(io.open(home..'/request-count','ab'));assert(count:write('1'));assert(count:close())
    assert(not offline,'offline reading used the network')
    local url,headers=options.url,options.headers or {};local base='https://i.weread.qq.com'
    local query=input.store_search_keyword and require('weread.lib.protocol').sorted_query{
        keyword=input.store_search_keyword,scope=10,count=20,maxIdx=0}
    assert(options.skip_cookie and options.persist_response_cookies==false and options.sensitive)
    if query and url==base..'/store/search?'..query then assert(options.method=='GET')
    elseif url==base..'/book/info?bookId='..input.book_id then assert(options.method=='GET')
    elseif input.cloud_chapter_uid and url==base..'/book/getProgress?bookId='..input.book_id then
        assert((live_cloud or input.mock_endpoint and os.getenv('WEREAD_SYNTHETIC')=='1') and options.method=='GET')
        assert(self.settings.mock_endpoint==input.mock_endpoint)
        local cloud=assert(io.open(home..'/cloud-count','ab'));assert(cloud:write('1'));assert(cloud:close())
    elseif url==base..'/book/chapterInfos' then
        local body=json.decode(options.body)
        assert(options.method=='POST' and #body.bookIds==1 and body.bookIds[1]==input.book_id
            and body.synckeys[1]==0 and body.updateTimes[1]==0 and body.maxfreeIdx[1]==0)
    elseif url:find(base..'/book/chapterdownload?',1,true)==1 then
        local chapter_fields=(input.plain_text or input.native_txt or input.time_trial_txt)
            and 'chapters='..input.uid..'&bookType=txt&bookVersion=0&'
            or 'chapters=0%2C'..input.uid..'&bookType=epub&'
        assert(options.method=='GET' and url:find('bookId='..input.book_id..'&',1,true)
            and url:find(chapter_fields,1,true)
            and url:find('stopAutoPayWhenBNE=1',1,true) and url:find('preview=0',1,true))
        if input.missing_resume_source then
            local chapter=assert(io.open(home..'/chapter-count','ab'));assert(chapter:write('1'));assert(chapter:close())
        end
    else
        assert(options.method=='GET' and require('weread.lib.native_chapter_remote').allowed(url)==url
            and not headers.vid and not headers.accessToken and not headers.Cookie)
    end
    if url:find(base,1,true)==1 then
        assert(headers.vid==input.credentials.vid and headers.accessToken==input.credentials.accessToken)
    end
    local bytes,first=0,''
    if options.diagnostic_api=='native_chapter_download' and type(options.sink)=='function' then
        local sink=options.sink
        options.sink=function(chunk,...)
            if type(chunk)=='string' then
                bytes=bytes+#chunk
                if #first<4 then first=(first..chunk):sub(1,4) end
            end
            return sink(chunk,...)
        end
    end
    local ok,a,b,c=pcall(previous,self,options)
    if options.diagnostic_api=='native_chapter_download' then
        local status=ok and tonumber(b)
        diagnostic('download',status==200 and 'http_200' or status==401 and 'http_401'
            or status==429 and 'http_429' or ok and 'http_other' or 'transport')
        local kind=bytes==0 and 'empty' or first:sub(1,2)=='PK' and 'zip'
            or first:match('^%s*{') and 'json' or 'other'
        local keys=0
        if type(c)=='table' then for key in pairs(c) do
            if type(key)=='string' and key:lower()=='encryptkey' then keys=keys+1 end
        end end
        diagnostic('payload',kind..(keys==1 and '_key' or keys==0 and '_nokey' or '_duplicate'))
    end
    if not ok then error('guarded request failed',0) end
    return a,b,c
end
local Loader=require('pluginloader');Loader.enabled_plugins,Loader.disabled_plugins,Loader.loaded_plugins={},{},{}
for _,item in ipairs(Loader:_discover()) do if item.name=='weread' then Loader:_load{item} end end
assert(#Loader.enabled_plugins==1)
local UI=require('ui/uimanager');local socket=require('socket')
local FM=require('apps/filemanager/filemanager');local Reader=require('apps/reader/readerui')
local stage='setup'
local function pump(fn)
    local deadline=socket.gettime()+(input.mock_endpoint and 25 or 90)
    while not fn() do
        if socket.gettime()>=deadline then print('WEREAD_DIRECT_HOME_STAGE='..stage);error('full native home timeout') end
        UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
    end
end
FM:showFiles(home);local host=assert(FM.instance.weread)
host.settings.mock_endpoint=input.mock_endpoint
if input.prefer_eink_chapters then
    local preference
    local label=require('weread.lib.plugin_util').tr('Prefer reading E-Ink chapters')
    for _,item in ipairs(host:getSettingsMenuItems()) do if item.text==label then preference=item;break end end
    assert(preference and not preference.checked_func())
    preference.callback()
    assert(preference.checked_func() and Settings:new():get('prefer_eink_chapters')==true)
    assert(require('weread.lib.shelf_source').web_access(host.settings),'fixture did not have both authorizations')
end
local failure,ui_failed,resume_message,cloud_xpointer
local direct=input.exact_resume or input.start_unread
if direct then
    assert(live_cloud or input.mock_endpoint and os.getenv('WEREAD_SYNTHETIC')=='1')
    host.showInfo=function() ui_failed=true end
    local show_list=host.showList
    host.showList=function(self,title,...)
        assert(title~=require('weread.lib.plugin_util').tr('E-Ink chapters'),
            'direct continuation opened a chapter selector')
        return show_list(self,title,...)
    end
end
if input.exact_resume then
    local CloudOpen=require('weread.ui.native_direct_cloud_open');local receive=CloudOpen.receive
    CloudOpen.receive=function(next_host,...)
        if input.missing_resume_source or input.missing_txt_resume_source then
            local path=assert(next_host.ui.document.file)
            assert(path:sub(1,#home+1)==home..'/' and require('weread.lib.native_direct_path').contains(next_host.settings,path))
            local source=input.missing_txt_resume_source and 'native-plain-source.txt' or 'native-source.txt'
            assert(os.remove(assert(path:match('^(.*)/[^/]+$'))..'/'..source))
        end
        next_host.settings.mock_endpoint=input.mock_endpoint
        next_host.showInfo=function(_,message) resume_message=message end
        return receive(next_host,...)
    end
    local geometry=require('weread.lib.reader_position');local goto_xpointer=geometry.goto_xpointer
    geometry.goto_xpointer=function(reader,point)
        cloud_xpointer=point
        return goto_xpointer(reader,point)
    end
end
local shelf_owner,reader_origin,reader_pointer
if input.read_entry then
    assert(live_cloud or os.getenv('WEREAD_SYNTHETIC')=='1')
    if not input.prefer_eink_chapters then assert(not next(host.settings:get('cookies',{}))) end
    host.qr_login.start=function() error('native-only reading tried to start Web login') end
    if input.cloud_chapter_uid then G_reader_settings:saveSetting('items_per_page',1) end
end
if input.read_entry=='reader' then
    assert(batch_disconnect)
    host.settings:set('books',{[input.book_id]={book_id=input.book_id,title='Synthetic book',author='Fixture'}})
    host.settings:flush()
    Reader:showReader(saved_fallback.path)
    stage='reader before download'
    pump(function() return Reader.instance and Reader.instance.document and Reader.instance.weread end)
    reader_origin=Reader.instance;host=reader_origin.weread
    host.settings.mock_endpoint=input.mock_endpoint
    reader_origin.rolling:onGotoPage(2);UI:forceRePaint()
    reader_pointer=assert(reader_origin.document:getXPointer())
    assert(host:onShowWeReadQuickMenu())
    stage='download button in reader';local button
    pump(function()
        local dialog=UI:getTopmostVisibleWidget()
        button=dialog and type(dialog.getButtonById)=='function' and dialog:getButtonById('download_chapters')
        return button
    end)
    UI:forceRePaint();button:onTapSelectButton()
elseif input.read_entry=='shelf' then
    local shelf_settings=host.settings:get('shelf')
    shelf_settings.tap_to_read=true;host.settings:set('shelf',shelf_settings);host.settings:flush()
    host:applyShelfSnapshot({{bookId=input.book_id,title='Synthetic book',author='Fixture'}},{})
    if input.require_cached then
        local book=host.settings:get_book(input.book_id)
        assert(host:nativeChapterCachePresent(input.book_id) and not (book and book.native_home_resume),
            'partial-download fixture already has a resume record or is missing its saved chapter')
    end
    host:showShelfView('books',nil,nil,{skip_cover_fetch_once=true,skip_progress_fetch_once=true})
    shelf_owner=assert(host.shelf_view)
    local row=assert(shelf_owner._item_rows[1]);assert(tostring(row.book.bookId)==input.book_id)
    UI:forceRePaint()
    local pos=require('ui/geometry'):new{x=row.dimen.x+math.floor(row.dimen.w/2),y=row.dimen.y+math.floor(row.dimen.h/2)}
    assert(row:handleEvent(require('ui/event'):new('Gesture',{ges='tap',pos=pos})))
elseif input.store_search_keyword then
    host.fetchVisibleShelfCovers=function() end
    if input.quick_search then
        local entry
        for _,item in ipairs(host:getMainMenuItems()) do
            if item.text==require('weread.lib.plugin_util').tr('Search') then entry=item end
        end
        assert(entry and type(entry.callback)=='function');entry.callback()
    else
        host:showBookstore()
        local search
        for _,item in ipairs(host.shelf_view._action_buttons or {}) do
            if item.text==require('weread.lib.plugin_util').tr('Search WeRead') then search=item end
        end
        assert(search);search.callback()
    end
    stage='search_dialog';pump(function() local top=UI:getTopmostVisibleWidget();return top and type(top.setInputText)=='function' end)
    local dialog=UI:getTopmostVisibleWidget();dialog:setInputText(input.store_search_keyword);dialog.buttons[1][2].callback()
    stage='search_results';pump(function() return not host.discovery_loading and host.discovery_state and host.discovery_state.kind=='search' end)
    assert(host.discovery_state.source_kind=='native')
    local page=assert(host.shelf_view);local position
    for i,row in ipairs(page.books) do if tostring(row.bookId)==input.book_id then assert(not position);position=i end end
    assert(position and page.paged)
    local target_page=math.floor((position-1)/page.page_size)+1
    if target_page~=page.page then page.on_page_changed(target_page);page=assert(host.shelf_view) end
    local selected
    for _,row in ipairs(page:getVisibleBooks()) do if tostring(row.bookId)==input.book_id then selected=row end end
    assert(selected);page.on_select(selected,'books')
    stage='details';pump(function() return host._book_detail_view~=nil end)
else
    host:showBookRecord({book_id=input.book_id,title='Synthetic book',author='Fixture'},{verified_metadata=true})
end
if not shelf_owner and not reader_origin then
    local view=assert(host._book_detail_view);local button
    local actions=input.read_entry and view._footer_actions or view._action_buttons
    local text=require('weread.lib.plugin_util').tr(batch_disconnect and '⇩ E-Ink download'
        or input.read_entry=='catalog' and '☷ Chapter list'
        or input.read_entry=='details' and '▤ Read' or 'Read E-Ink chapter')
    for _,item in ipairs(actions) do if item.text==text then button=item end end
    assert(button and button.enabled~=false)
    if input.read_entry then UI:forceRePaint();button:onTapFooterAction()
    else button.callback() end
end
local function choose_chapter()
    stage='catalog';pump(function() return host._native_direct_reading and host._native_direct_reading.menu end)
    local ctx=assert(host._native_direct_reading);local index
    if shelf_owner then
        assert(ctx.shelf_owner==shelf_owner and not host._book_detail_view,'shelf tap opened details')
        require('weread.ui.shelf_popup').redrawForMetadata(host,shelf_owner,function()
            error('shelf refresh replaced the native chapter selector')
        end)
    end
    if input.offline then
        assert(ctx.offline and not ctx.catalog and #ctx.menu.item_table==1,'offline shelf did not list the saved chapter')
        index=1
    else
        for i,row in ipairs(ctx.catalog.chapters) do if row.chapterUid==input.uid then assert(not index and row.downloadable);index=i end end
    end
    assert(index and ctx.menu.item_table[index].select_enabled)
    if input.cloud_chapter_uid then
        local prefix=require('weread.lib.plugin_util').tr('Cloud reading chapter')..' · '
        assert(input.uid==input.cloud_chapter_uid and (live_cloud or index==2) and ctx.menu.page==ctx.menu:getPageNumber(index)
            and ctx.menu.item_table[index].text:find(prefix,1,true)==1,'the catalog did not locate the cloud chapter')
    end
    local worker=assert(host._native_direct_worker);local worker_start=worker.start
    worker.start=function(self,task,callback,...)
        return worker_start(self,task,function(value)
            local allowed={not_entitled=true,auth_expired=true,rate_limited=true,service_rejected=true,session_changed=true,
                catalog_changed=true,unavailable=true,invalid_source=true,invalid_image=true,remote_unsupported=true,storage=true}
            if type(value)=='table' and allowed[value.error] then failure=value.error end
            local resources={missing=true,unsupported=true,ambiguous=true,inline_style=true,css=true,css_import=true,css_url=true,
                html=true,body=true,link_tag=true,style_tag=true,unsupported_markup=true,background_attribute=true,
                other_source_attribute=true,multiple_styles=true,source=true,source_changed=true,asset=true,assets=true,
                remote_limit=true,missing_limit=true,options=true,unavailable=true}
            local resource=type(value)=='table' and type(value.error)=='string' and value.error:match('^native_resources/([a-z_]+)$')
            if resource and resources[resource] then failure='resource_'..resource end
            return callback(value)
        end,...)
    end
    host.showInfo=function() ui_failed=true end
    ctx.menu:onMenuSelect(ctx.menu.item_table[index])
end
local requests_before_saved
if saved_fallback then
    local requests_at_disconnect
    if disconnect_phase then
        stage='waiting for the held '..disconnect_phase..' request'
        local lfs=require('libs/libkoreader-lfs')
        pump(function() return lfs.attributes(home..'/held-read-request') end)
        local ctx=assert(host._native_direct_reading)
        local worker=assert(host._native_direct_worker)
        local old_job=assert(worker.job)
        assert(ctx.phase==disconnect_phase and host:isNetworkConnected())
        requests_at_disconnect=count_reads('request-count')
        offline=true;host:onNetworkDisconnected()
        if batch_disconnect then
            assert(host._native_direct_reading==ctx and not worker.job and not ctx.busy and ctx.confirm,
                'disconnect left the held download catalog active')
            local dialog=ctx.confirm;local tr=require('weread.lib.plugin_util').tr
            assert(dialog.choice1_text==tr('Saved E-Ink chapters') and dialog.choice2_text==tr('Retry'))
            host:onNetworkDisconnected()
            assert(ctx.confirm==dialog and not worker.job,'duplicate disconnect replaced the download retry dialog')
            dialog.choice2_callback()
            assert(ctx.confirm and ctx.confirm~=dialog and not worker.job,'offline Retry started the catalog request')
            ctx.confirm.choice1_callback()
        else
            assert(host._native_direct_reading==ctx and worker.job and worker.job~=old_job
                and ctx.phase==(disconnect_phase=='catalog' and 'offline_list' or 'saved_matches'),
                'disconnect left the held read request active')
            local local_job=worker.job
            host:onNetworkDisconnected()
            assert(worker.job==local_job,'duplicate disconnect replaced the local job')
        end
    end
    stage='saved chapter after interrupted request'
    pump(function()
        local ctx=host._native_direct_reading
        return ui_failed or ctx and ctx.offline and ctx.menu
    end)
    local ctx=assert(host._native_direct_reading)
    assert(not ui_failed and Reader.instance==reader_origin and ctx.offline and not ctx.cloud_target
        and host:isNetworkConnected()==(not disconnect_phase) and (not shelf_owner or ctx.shelf_owner==shelf_owner))
    assert(ctx.menu.title==require('weread.lib.plugin_util').tr('Saved E-Ink chapters')
        and #ctx.menu.item_table==1 and ctx.menu.item_table[1].select_enabled)
    requests_before_saved=count_reads('request-count')
    assert(not disconnect_phase or requests_before_saved==requests_at_disconnect,'local recovery requested the service')
    if reader_origin then
        assert(reader_origin.document:getXPointer()==reader_pointer,'saved picker moved the original reader page')
    end
    ctx.menu:onMenuSelect(ctx.menu.item_table[1])
elseif not direct then choose_chapter() end
stage='reader';pump(function()
    return ui_failed or Reader.instance and Reader.instance~=reader_origin and Reader.instance.weread and Reader.instance.document
end)
if ui_failed then print('WEREAD_DIRECT_HOME_REASON='..(failure or 'unavailable'));error('chapter preparation failed') end
local reader=Reader.instance;local path=reader.document.file
assert(require('weread.lib.native_direct_path').contains(reader.weread.settings,path))
if input.start_unread then
    assert(reader.document:getCurrentPage()==1,'unread book did not open at its first page')
end
if input.plain_text then
    assert(input.mock_endpoint and os.getenv('WEREAD_SYNTHETIC')=='1')
    local doc=reader.document
    local xhtml=assert(doc:getDocumentFileContent('OEBPS/text/chapter.xhtml'))
    assert(xhtml:find('<p class="wr-txt-line">&#160;&#160;&#160;&#160;原文 &amp; &lt;tag&gt;&#160;&#160;</p>\n'
        ..'<p class="wr-txt-line">&#160;</p>\n<p class="wr-txt-line">Synthetic plain text line 0',1,true))
    assert(not xhtml:find('\239\187\191',1,true))
    assert(doc:getDocumentFileContent('OEBPS/style.css'):find('white-space: pre-wrap',1,true))
    local p=input.txt_start_fixture and '/body/DocFragment[1]/body/p[2]/text().'
        or '/body/DocFragment[1]/body/p[1]/text().'
    local quote=doc:getTextFromXPointers(p..'4',p..'14')
    doc:clearSelection()
    assert(quote=='原文 & <tag>','KOReader did not render the plain text or preserve its indentation')
end
if saved_fallback then
    assert(path==saved_fallback.path and not reader.weread._native_direct_cloud_open,
        'the saved chapter acquired the failed cloud position')
    if reader_origin then assert(reader.document:isXPointerInCurrentPage(reader_pointer),'saved chapter lost the original page') end
elseif input.exact_resume then
    stage='cloud_position';pump(function()
        return resume_message~=nil or cloud_xpointer and not reader.weread._native_direct_cloud_open
    end)
    local doc=reader.document
    if input.wrong_cloud_offset then
        assert(resume_message==require('weread.lib.plugin_util').tr(
            'The cloud position could not be located in this chapter. Your current page is kept.'))
        assert(not cloud_xpointer and doc:getCurrentPage()==1,'mismatched offset moved the reader')
    else
        assert(not resume_message,resume_message)
        assert(cloud_xpointer and doc:isXPointerInCurrentPage(cloud_xpointer))
        local normalize=require('weread.lib.source_dom').normalize
        local quote=assert(normalize(input.cloud_excerpt or 'Chapter '..input.uid..', synthetic paragraph 70'))
        local last=cloud_xpointer
        for _i=1,#quote*2 do
            local following=doc:getNextVisibleChar(last)
            if not following or following==last then break end
            last=following
        end
        assert(assert(normalize(doc:getTextFromXPointers(cloud_xpointer,last))):sub(1,#quote)==quote,
            'the reader did not open at the original cloud text')
    end
end
if input.store_search_keyword and not input.prefer_eink_chapters then
    local css=assert(reader.document:getDocumentFileContent('OEBPS/style.css'))
    assert(type(input.inline_style)=='string' and #input.inline_style>0 and css:find(input.inline_style,1,true),
        'inline stylesheet not present in rendered EPUB')
end
local active=reader.weread;local scope=active.settings:get_auth_scope()
local entry,reads_before_close
if input.close_pending then
    stage='new_chapter_disconnect'
    assert(not active.settings:get_book(input.book_id).native_home_resume)
    entry=assert(require('weread.lib.native_direct_cache').identify(active.settings,scope.vid,path,function() return true end))
    reads_before_close=count_reads('request-count')
    offline=true;active:onNetworkDisconnected()
else
    stage='home_record';pump(function() local book=active.settings:get_book(input.book_id)
        return book and book.native_home_resume and book.native_home_resume.entry end)
    entry=active.settings:get_book(input.book_id).native_home_resume.entry
end
assert(entry.book_id==input.book_id and entry.chapter_uid==(saved_fallback and saved_fallback.uid or input.uid)
    and entry.book_version==input.book_version
    and entry.source_sha256==input.source_sha256 and not reader.weread:detectWeReadBook())
local anchor
if reader_origin or live_cloud or input.preserve_cloud_position
    or input.plain_text and input.exact_resume and not input.wrong_cloud_offset then
    anchor=assert(reader.document:getXPointer())
else
    if reader.document:getPageCount()<2 then assert(reader.font:onSetFontSize(48));UI:forceRePaint() end
    assert(reader.document:getPageCount()>=2)
    local first=assert(reader.document:getXPointer());reader.rolling:onGotoPage(2);UI:forceRePaint()
    anchor=assert(reader.document:getXPointer());assert(anchor~=first)
end
if input.quick_search then
    active.settings.mock_endpoint=input.mock_endpoint
    assert(active.settings:get('api_key','')=='' and not next(active.settings:get('cookies',{})),
        'quick search fixture unexpectedly contains a gateway key or Web cookies')
    active.fetchVisibleShelfCovers=function() end
    assert(active:onShowWeReadQuickMenu())
    local quick_button
    stage='quick_menu';pump(function()
        local top=UI:getTopmostVisibleWidget()
        if top and type(top.buttons)=='table' then
            for _,row in ipairs(top.buttons) do for _,item in ipairs(row) do
                if item.text==require('weread.lib.plugin_util').tr('Search bookstore') then quick_button=item end
            end end
        end
        return quick_button~=nil
    end)
    assert(quick_button.enabled~=false);quick_button.callback()
    stage='quick_input';pump(function() return active.shelf_view and active.shelf_view._shelf_popup end)
    local input_dialog=active.shelf_view._shelf_popup
    assert(type(input_dialog.setInputText)=='function');input_dialog:setInputText(input.store_search_keyword)
    input_dialog.buttons[1][2].callback()
    stage='quick_results';pump(function() return not active.discovery_loading and active.discovery_state
        and active.discovery_state.kind=='search' end)
    assert(active.discovery_state.source_kind=='native' and active.discovery_state.keyword==input.store_search_keyword)
    local found=false
    for _,book in ipairs(active.discovery_state.books) do if tostring(book.bookId)==input.book_id then found=true end end
    assert(found,'quick search did not return the selected book')
    active:closeWeReadUI();UI:forceRePaint()
    assert(Reader.instance==reader and reader.document.file==path and reader.document:isXPointerInCurrentPage(anchor),
        'closing bookstore search changed the open reading page')
end
local file=assert(io.open(home..'/anchor','wb'));assert(file:write(anchor));assert(file:close())
if live_cloud then
    local before=count_reads('request-count')
    offline=true;stage='close_home'
    assert(reader.weread:onShowWeReadQuickMenu())
    local button
    pump(function()
        local dialog=UI:getTopmostVisibleWidget()
        button=dialog and type(dialog.getButtonById)=='function' and dialog:getButtonById('close_book')
        return button
    end)
    assert(button.text==require('weread.lib.plugin_util').tr('Close book and return home'))
    UI:forceRePaint();button:onTapSelectButton()
    pump(function()
        local next_host=FM.instance and FM.instance.weread
        return not Reader.instance and next_host and next_host.shelf_view and next_host.shelf_view._discovery_tab=='home'
    end)
    assert(count_reads('request-count')==before)
else
    while UI:getTopmostVisibleWidget() and UI:getTopmostVisibleWidget()~=reader do UI:close(UI:getTopmostVisibleWidget()) end
    reader.weread:onFlushSettings();reader:onClose(false)
end
assert(not Reader.instance)
local requests=count_reads('request-count') or 0
assert(input.offline~=true or requests==0)
assert(not saved_fallback or requests==requests_before_saved,'the saved choice made a new network request')
if input.close_pending then
    local reminders=require('weread.lib.native_direct_pending')
    local reminder=assert(reminders.read(active.library_db,active.settings,scope,entry,function() return true end),
        'closing a newly downloaded chapter lost the offline reminder')
    assert(reminder.xpointer==anchor and active.settings:get_book(input.book_id).native_home_resume.entry.file_id==entry.file_id)
    assert(requests==reads_before_close,'closing the new chapter made an offline request')
end
print('WEREAD_DIRECT_HOME_FULL='..json.encode{ok=true,path=path,requests=requests,source_matches=true,
    store_search=input.store_search_keyword~=nil,quick_search=input.quick_search==true,
    cloud_position_verified=input.exact_resume==true and not (input.wrong_cloud_offset or saved_fallback),
    saved_fallback_verified=saved_fallback~=nil or nil,disconnect_verified=disconnect_phase~=nil or nil,
    first_page_verified=input.start_unread==true,
    cloud_reads=count_reads('cloud-count'),chapter_reads=count_reads('chapter-count'),home_return_verified=live_cloud})
