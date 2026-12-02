-- Real PluginLoader, native Menu/TextViewer and file-backed private tmpfs cache.
require('ffi').log=function() end
require('setupkoenv')
local ffi,json=require('ffi'),require('json');require('ffi/posix_h')
local mode=arg[1]
local report={result='UNVERIFIED',mode=mode,phase='init',anonymous_credentials=false,transport_guard=false,worker_heartbeat=false,
    native_filemanager=false,file_sqlite=false,account_isolation=false,cache_session_free=false,all_quotes=false,
    workers_reaped=false,credential_audit=false,search_checked=false,sort_checked=false,screenshots=0,pages=0,quotes=0,requests=0,forbidden=0,failed_line=0,fault_cases=0}
local plugin,memory,counters,output,export_result;local descriptors={}
local ok,reason=pcall(function()
    local home=assert(os.getenv('KO_HOME'));assert(home:match('^/dev/shm/weread%-marks%-[%w_]+/profile$'))
    assert(mode=='live' or mode=='reopen')
    local raw=assert(io.stdin:read(8*1024*1024+1));assert(#raw<=8*1024*1024)
    local input=json.decode(raw);local grant=assert(input.credentials)
    local synthetic=os.getenv('WEREAD_MARKS_SYNTHETIC')=='1'
    assert((input.synthetic==true)==synthetic)
    if synthetic then assert(grant.vid=='900000' and grant.accessToken=='synthetic-mark-access'
        and grant.refreshToken=='synthetic-mark-refresh' and grant.deviceId==string.rep('1',32)) end
    local thoughts=input.variant=='thoughts';assert(thoughts==(os.getenv('WEREAD_PERSONAL_THOUGHTS')=='1'))
    local owner_export=input.owner_export==true
    if owner_export then assert(not synthetic and not thoughts and mode=='reopen'
        and os.getenv('WEREAD_OWNER_EXPORT')=='1' and type(input.other_thoughts)=='table') end
    local source=home..'/plugins/weread.koplugin';package.path=source..'/?.lua;'..package.path
    local Data=require(thoughts and 'weread.lib.my_cloud_thoughts' or 'weread.lib.my_cloud_marks');assert(Data.display_id(input.book_id))
    local imported=not Data.id(input.book_id)
    local codec={json_encode=function(_self,v) return json.encode(v) end,json_decode=function(_self,v) return json.decode(v) end}
    local expected=Data.project(codec,input.source,input.book_id,input.owner,input.now)
    assert(input.owner==grant.vid)
    G_defaults=require('luadefaults'):open();G_reader_settings=require('luasettings'):open(home..'/settings.reader.lua')
    G_reader_settings:saveSetting('language','zh_CN');require('gettext').changeLang('zh_CN')
    G_reader_settings:saveSetting('extra_plugin_paths',{home..'/plugins'})
    local Device=require('device');require('document/canvascontext'):init(Device)
    local screen_shot=Device.screen.shot
    Device.screen.shot=function(self,path)
        assert(synthetic and os.getenv('WEREAD_MARKS_SHOTS') and path:sub(1,#os.getenv('WEREAD_MARKS_SHOTS')+1)==os.getenv('WEREAD_MARKS_SHOTS')..'/')
        report.screenshots=report.screenshots+1;return screen_shot(self,path)
    end
    local function shot(name)
        if synthetic and os.getenv('WEREAD_MARKS_SHOTS') then
            Device.screen:shot(os.getenv('WEREAD_MARKS_SHOTS')..'/'..mode..'-'..name..'.png')
        end
    end
    pcall(ffi.cdef,'int memfd_create(const char *, unsigned int); void *mmap(void *, unsigned long, int, int, int, long); int munmap(void *, unsigned long);')
    local function anonymous(data)
        local fd=tonumber(ffi.C.memfd_create('weread-marks',1));assert(fd>=0);descriptors[#descriptors+1]=fd
        local bytes='return '..require('dump')(data,nil,true);local offset=0
        while offset<#bytes do
            local n=tonumber(ffi.C.write(fd,ffi.cast('const char *',bytes)+offset,#bytes-offset));assert(n>0);offset=offset+n
        end
        return '/proc/self/fd/'..fd
    end
    local auth={auth_schema_version=1,auth_epoch=1,account={user_vid=grant.vid,name=''},cookies={},api_key=''}
    local scope_path=anonymous(auth);local saved={}
    for key,v in pairs(grant) do saved[key]=v end
    saved.epoch,saved.verified_at,saved.book_count=1,os.time(),0
    local grant_path=anonymous{revision=1,authorization=saved}
    local Settings=require('weread.lib.settings');local new_settings=Settings.new
    function Settings:new()
        local value=new_settings(self);assert(not value.mock_endpoint)
        local flush=value.store.flush
        value.store.flush=function(store,...)
            local held={};local fields={'account','cookies','api_key','wr_ticket','wr_wrpa','device_fingerprint'}
            for _i,key in ipairs(fields) do held[key]=store.data[key];store.data[key]=nil end
            local result={pcall(flush,store,...)}
            for _i,key in ipairs(fields) do store.data[key]=held[key] end
            assert(result[1]);return unpack(result,2)
        end
        for key,v in pairs(auth) do value.store:saveSetting(key,v) end
        value.settings_file=scope_path;return value
    end
    local Credentials=require('weread.lib.native_credentials');local new_credentials=Credentials.new
    function Credentials:new(settings,...)
        local value=new_credentials(self,settings,...);value.path=grant_path;return value
    end
    report.anonymous_credentials=true
    memory=ffi.C.mmap(nil,4096,3,0x21,-1,0);assert(memory~=ffi.cast('void *',-1));counters=ffi.cast('int *',memory)
    local parent=tonumber(ffi.C.getpid())
    local target=thoughts and 'https://i.weread.qq.com/review/list?bookId='..input.book_id..'&listType=11&listMode=0&mine=1&synckey=0&count=20'
        or 'https://i.weread.qq.com/book/bookmarklist?bookId='..input.book_id..'&synckey=0'
    local targets={[target]=20};local request_budget=1
    if thoughts then
        local count,total=20,#expected.reviews
        while count<total do count=math.min(5000,count*2);request_budget=request_budget+1;targets[target:gsub('count=20$','count='..count)]=count end
    end
    local function allowed(options)
        local headers=options.headers or {}
        return mode=='live' and targets[options.url]~=nil and options.method=='GET' and options.body==nil
            and options.skip_cookie==true and options.persist_response_cookies==false and options.sensitive==true
            and headers.vid==grant.vid and headers.accessToken==grant.accessToken and not headers.Cookie and not headers.Authorization
    end
    local valid={url=target,method='GET',skip_cookie=true,persist_response_cookies=false,sensitive=true,
        headers={vid=grant.vid,accessToken=grant.accessToken}}
    assert(allowed(valid)==(mode=='live'))
    for _i,key in ipairs({'url','method','body','cookie','owner','token','authorization','skip','persist','sensitive'}) do
        local test={};for name,v in pairs(valid) do test[name]=v end
        test.headers={vid=grant.vid,accessToken=grant.accessToken}
        if key=='url' then test.url='https://i.weread.qq.com/login' elseif key=='method' then test.method='POST'
        elseif key=='body' then test.body='{}' elseif key=='cookie' then test.headers.Cookie='forbidden'
        elseif key=='owner' then test.headers.vid='0' elseif key=='token' then test.headers.accessToken='forbidden'
        elseif key=='authorization' then test.headers.Authorization='forbidden' elseif key=='skip' then test.skip_cookie=false
        elseif key=='persist' then test.persist_response_cookies=true else test.sensitive=false end
        assert(not allowed(test))
    end
    report.transport_guard=true
    local Client=require('weread.lib.client');local request=Client.request
    function Client:request(options)
        if not allowed(options) or not synthetic and counters[0]>=request_budget or tonumber(ffi.C.getpid())==parent then
            counters[1]=counters[1]+1;error('own marks read scope rejected',0)
        end
        counters[0]=counters[0]+1
        if synthetic then
            require('socket').sleep(.35)
            if counters[2]==1 then return '{}',503 end
            local value=json.decode(json.encode(input.source))
            if thoughts then
                local count=targets[options.url]
                while #value.reviews>count do table.remove(value.reviews) end
                -- Real service returned false hasMore even for an incomplete prefix.
                value.hasMore=0
            end
            if counters[2]==2 then value.bookId='900099' end
            return json.encode(value),200
        end
        return request(self,options)
    end
    local fetch=Data.fetch
    function Data.fetch(client,id,access,options) options=options or {};options.now=input.now;return fetch(client,id,access,options) end
    local Worker=require('weread.lib.memory_worker');local start=Worker.start;local workers={}
    function Worker:start(...)
        local result={start(self,...)}
        if self.job then workers[#workers+1]={pid=self.job.pid,runner=self.runner} end
        return unpack(result)
    end
    local Loader=require('pluginloader');Loader.enabled_plugins,Loader.disabled_plugins,Loader.loaded_plugins={},{},{}
    for _i,entry in ipairs(Loader:_discover()) do if entry.name=='weread' then Loader:_load{entry} end end
    assert(#Loader.enabled_plugins==1)
    local FM=require('apps/filemanager/filemanager');FM:showFiles(home);plugin=assert(FM.instance.weread)
    assert(plugin.ui==FM.instance and not plugin.ui.document);report.native_filemanager=true
    if owner_export then
        local Store=require('weread.lib.my_cloud_marks_store')
        if os.getenv('WEREAD_OWNER_EXPORT_SEED')=='1' then
            assert(Store:new(plugin.library_db,plugin.client):write(expected))
            assert(Store:new(plugin.library_db,plugin.client,'thoughts'):write(input.other_thoughts))
        else assert(os.getenv('WEREAD_OWNER_EXPORT_SEED')=='0') end
        local get_book=plugin.settings.get_book
        function plugin.settings:get_book(id)
            if id==input.book_id then return {title='Synthetic export',author=''} end
            return get_book(self,id)
        end
        assert(dofile(assert(os.getenv('WEREAD_OWNER_EXPORT_GUARD')))())
        report.export_ui_checked=false
    end
    plugin.isNetworkOnline=function() return mode=='live' end;plugin.isNetworkConnected=plugin.isNetworkOnline
    local online=plugin.isNetworkOnline
    local function unexpected_probe() error('cloud notes probed Internet on the UI thread') end
    plugin.fetchVisibleShelfCovers=function() end
    local UI,socket=require('ui/uimanager'),require('socket')
    local function tick() UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01) end
    local function wait(predicate)
        local deadline=socket.gettime()+60
        while not predicate() do assert(socket.gettime()<deadline);tick() end
    end
    local function same(a,b)
        if type(a)~=type(b) then return false end
        if type(a)~='table' then return a==b end
        for key,v in pairs(a) do if not same(v,b[key]) then return false end end
        for key in pairs(b) do if a[key]==nil then return false end end
        return true
    end
    report.phase='open'
    local tr=require('weread.lib.plugin_util').tr
    local function detail_action()
        plugin:showBookMenu{book_id=input.book_id,title='所选书籍',chapters={}}
        local detail=assert(plugin._book_detail_view)
        for _,button in ipairs(detail._action_buttons) do
            if button.text==tr(thoughts and 'My cloud thoughts' or 'My cloud highlights') then return detail,button.callback end
        end
        error('missing notes action')
    end
    local detail,open=detail_action()
    local Cache=require('weread.lib.my_cloud_marks_store')
    local read=Cache.read
    plugin.isNetworkOnline=unexpected_probe
    if synthetic and mode=='reopen' then
        Cache.read=function(store,id)
            if id==input.book_id then
                assert(tonumber(ffi.C.getpid())~=parent,'the book detail read cached notes on the interface thread')
                counters[3]=counters[3]+1
                while counters[4]==0 do socket.sleep(.01) end
            end
            return read(store,id)
        end
        open()
        local job=assert(plugin.saved_note_open)
        local pid=job.worker.job.pid
        assert(not plugin.busy_message and not plugin._my_marks_owner)
        local beat=false;UI:scheduleIn(.1,function() beat=true end)
        wait(function() return beat and counters[3]==1 and plugin.busy_message~=nil end)
        detail:onClose()
        assert(not plugin.saved_note_open and not plugin._my_marks_loading_source and not plugin.busy_message)
        wait(function() return job.worker.runner.done(pid) end)
        open();assert(not plugin._my_marks_loading_source,'old detail started a new local read')
        detail,open=detail_action()
        counters[4]=1
    end
    open()
    wait(function() return not plugin._my_marks_loading_source end)
    if synthetic and mode=='reopen' then assert(counters[3]==2,'each detail action must read the cache once in a worker') end
    Cache.read=read
    plugin.isNetworkOnline=online
    local owner=assert(plugin._my_marks_owner);local menu=assert(plugin._my_marks_menu)
    if mode=='live' then
        assert(owner.context and owner.worker.job)
        local heartbeat=false;UI:scheduleIn(.1,function() heartbeat=true end);wait(function() return heartbeat end)
        report.worker_heartbeat=true
        wait(function() return not owner.context end)
    else assert(not owner.context and not owner.worker);report.worker_heartbeat=true end
    assert(same(owner.value,expected))
    if imported then
        local notice=false
        local label=thoughts and 'Imported book private thoughts can be edited and deleted after verification.'
            or 'Imported book highlights support private thoughts, saving, deletion, style and color changes after verification.'
        for _i,item in ipairs(menu.item_table) do
            if item.text==tr(label) then
                notice=item.select_enabled==false
            end
        end
        assert(notice,'imported-book read-only notice was missing')
    end
    report.phase='views'
    for page=1,menu.page_num do menu:onGotoPage(page);UI:forceRePaint();report.pages=report.pages+1 end
    if imported then menu:onGotoPage(1);UI:forceRePaint() end
    shot('all-marks')
    local items=menu.item_table;local shown={}
    for _i,row in ipairs(thoughts and expected.reviews or expected.updated) do
        local item,position
        for index,candidate in ipairs(items) do
            if candidate.my_note_id==(thoughts and row.reviewId or row.bookmarkId) then item,position=candidate,index end
        end
        assert(item and item.callback and item.select_enabled~=false)
        local image_row
        if synthetic and thoughts and row.reviewId=='synthetic-thought-1' then
            for _,record in ipairs(owner.value.reviews) do if record.reviewId==row.reviewId then image_row=record end end
            assert(image_row and image_row.isPrivate==1 and image_row.abstract)
            image_row.range='12-24';image_row.attachment_state='available'
            image_row.attachment_urls='https://weread-picture-1258476243.file.myqcloud.com/synthetic.png'
            image_row.attachment_digest=string.rep('c',64)
            assert(require('weread.lib.my_thought_target').can_locate(image_row))
        end
        menu:onGotoPage(menu:getPageNumber(position));menu:onMenuSelect(item)
        local popup=assert(menu._shelf_popup);assert(type(popup.text)=='string')
        if image_row then
            local buttons=assert(popup.button_table)
            assert(buttons:getButtonById('thought_image_1') and buttons:getButtonById('open_thought_quote'),
                'image and quote actions must both remain available')
            assert(not buttons:getButtonById('thought_edit'),'attachment thought editing must be guarded')
            if owner.mark_writable then assert(buttons:getButtonById('thought_delete'),'verified attachment deletion was hidden') end
            UI:close(popup);tick();image_row.attachment_digest=nil;item.callback();popup=assert(menu._shelf_popup)
            assert(not popup.button_table:getButtonById('thought_delete') and popup.text:find(
                tr('Cannot safely delete this thought because its attachments could not be verified. Refresh the thought list and try again.'),1,true))
            image_row.range=nil;image_row.attachment_state=nil;image_row.attachment_urls=nil
        end
        if imported then
            local buttons=popup.button_table
            if thoughts and row.isPrivate~=1 and buttons then
                assert(not buttons:getButtonById('thought_edit') and not buttons:getButtonById('thought_delete'),
                    'unverified imported public thought editing was exposed')
            end
            if not thoughts and row.type==1 then
                assert(buttons and buttons:getButtonById('delete_highlight'),'imported-book highlight deletion was hidden')
                assert((not not buttons:getButtonById('change_highlight_style'))==require('weread.lib.mark_style').editable(row),
                    'imported-book highlight style action did not follow verified state')
                assert((not not buttons:getButtonById('change_highlight_color'))==require('weread.lib.mark_color').editable(row),
                    'imported-book highlight color action did not follow verified state')
            elseif not thoughts and row.type==0 and buttons then
                assert((not not buttons:getButtonById('open_bookmark'))==require('weread.lib.my_bookmark_target').can_locate(row,true),
                    'imported-book bookmark action did not follow verified preview')
            end
        end
        local content=thoughts and row.content or row.markText
        if content and content~='' then assert(popup.text:find(content,1,true))
        elseif thoughts then assert(popup.text:find(tr('No thought text was returned.'),1,true)) end
        if row.abstract and row.abstract~='' then assert(popup.text:find(row.abstract,1,true)) end
        UI:forceRePaint();report.quotes=report.quotes+1
        local shot_kind=thoughts and ((row.abstract and row.abstract~='') and 'with-quote' or 'without-quote') or row.type
        if not shown[shot_kind] and (thoughts or row.type==0 or row.type==1) then
            shot(thoughts and shot_kind or row.type==1 and 'highlight' or 'bookmark');shown[shot_kind]=true
        end
        UI:close(popup);tick();assert(not menu._shelf_popup)
    end
    assert(report.quotes==#(thoughts and expected.reviews or expected.updated));report.all_quotes=true
    if not synthetic and os.getenv('WEREAD_EXCERPT_OWNER_READONLY')=='1' then
        local excerpt=require('weread.ui.excerpt_notes');local chosen,text
        for _,row in ipairs(thoughts and expected.reviews or expected.updated) do
            local value=excerpt.text(owner,row)
            if type(value)=='string' and #value>0 and #value<=4096 and require('weread.lib.search_query').trim(value)~='' then
                chosen,text=row,value;break
            end
        end
        assert(chosen,'no eligible saved note')
        local id=thoughts and chosen.reviewId or chosen.bookmarkId
        local item;for _,candidate in ipairs(menu.item_table) do if candidate.my_note_id==id then item=candidate;break end end
        assert(item);local before=counters[0];item.callback();local viewer=assert(menu._shelf_popup);UI:forceRePaint()
        assert(viewer.button_table:getButtonById('excerpt_card')):onTapSelectButton()
        wait(function() return plugin._excerpt_card_editor~=nil end)
        local card=assert(plugin._excerpt_card_editor)
        assert(card.context.text==require('weread.lib.search_query').trim(text) and menu._shelf_popup==card)
        UI:forceRePaint();UI:close(card);tick()
        assert(not menu._shelf_popup and not plugin._excerpt_card_editor and counters[0]==before)
        report.excerpt_checked=true
    end
    if synthetic then
        local original_requests=counters[0]
        local rows=thoughts and {expected.reviews[1],expected.reviews[2]} or {expected.updated[2]}
        local directory=plugin.settings.data_dir..'/exports/cards'
        local lfs=require('libs/libkoreader-lfs')
        local function png_count()
            if lfs.attributes(directory,'mode')~='directory' then return 0 end
            local n=0;for name in lfs.dir(directory) do if name:match('%.png$') then n=n+1 end end;return n
        end
        for index,row in ipairs(rows) do
            local id=thoughts and row.reviewId or row.bookmarkId
            local item;for _,candidate in ipairs(menu.item_table) do if candidate.my_note_id==id then item=candidate;break end end
            assert(item);item.callback();local viewer=assert(menu._shelf_popup)
            UI:forceRePaint()
            local action=assert(viewer.button_table:getButtonById('excerpt_card'))
            assert(action.dimen and action.dimen.y>=0 and action.dimen.y+action.dimen.h<=Device.screen:getHeight(),
                'excerpt action is outside the screen')
            action:onTapSelectButton()
            wait(function() return plugin._excerpt_card_editor~=nil end)
            local card=assert(plugin._excerpt_card_editor)
            assert(menu._shelf_popup==card and card.context.book_title=='所选书籍')
            local wanted=thoughts and (row.abstract and row.abstract~='' and row.abstract or row.content) or row.markText
            assert(card.context.text==require('weread.lib.search_query').trim(wanted),'wrong note used for excerpt')
            assert(card.frame:getSize().w<=Device.screen:getWidth() and card.frame:getSize().h<=Device.screen:getHeight())
            if mode=='live' and index==1 then
                local before=png_count();card:_save_png();assert(png_count()==before+1)
                local info=UI:getTopmostVisibleWidget();assert(info~=card);UI:close(info)
                local account=plugin.library_db.accountKey;plugin.library_db.accountKey=function() return 'foreign' end
                card:_save_png();plugin.library_db.accountKey=account
                assert(png_count()==before+1,'old account saved an excerpt')
            end
            local share
            if index==1 then
                local transfer=require('weread.lib.excerpt_transfer');local transfer_start=transfer.start
                transfer.start=function(png,options)
                    options.address='127.0.0.1';options.allow_loopback=true
                    return transfer_start(png,options)
                end
                assert(card.export_buttons:getButtonById('share_excerpt')):onTapSelectButton()
                share=assert(plugin._excerpt_share,'saved note did not open phone transfer')
                assert(menu._shelf_popup==card,'phone transfer displaced its note editor')
                local client=assert(socket.tcp());client:settimeout(1)
                local port=assert(tonumber(share.server.url:match(':(%d+)/')))
                assert(client:connect('127.0.0.1',port));client:settimeout(0)
                local route=assert(share.server.url:match('^http://[^/]+(/.+)$'))
                assert(client:send('GET '..route..'card.png HTTP/1.1\r\nHost: local\r\n\r\n'))
                local result=''
                for _=1,1000 do
                    share.server:poll()
                    local data,err,partial=client:receive(65536);result=result..(data or partial or '')
                    if err=='closed' then break end
                end
                client:close()
                assert(result:find('200 OK',1,true) and result:find('\137PNG\r\n\26\n',1,true),
                    'phone did not receive saved-note PNG')
                local account=plugin.library_db.accountKey
                plugin.library_db.accountKey=function() return 'foreign' end
                share.task()
                plugin.library_db.accountKey=account
                assert(not plugin._excerpt_share and share.server.stopped,'account change left sharing active')
                assert(card.export_buttons:getButtonById('share_excerpt')):onTapSelectButton()
                share=assert(plugin._excerpt_share,'phone transfer did not restart after account restoration')
                transfer.start=transfer_start
            end
            UI:close(card);tick();assert(not menu._shelf_popup and not plugin._excerpt_card_editor)
            if share then assert(not plugin._excerpt_share and share.server.stopped,'closing note kept sharing') end
        end
        if not thoughts then
            local item;for _,candidate in ipairs(menu.item_table) do if candidate.my_note_id==expected.updated[1].bookmarkId then item=candidate;break end end
            assert(item);item.callback();local viewer=assert(menu._shelf_popup)
            assert(not viewer.button_table or not viewer.button_table:getButtonById('excerpt_card'),'bookmark preview offered as an excerpt')
            UI:close(viewer);tick()
        end
        -- Replacing the viewer before its queued action executes must not
        -- open a stale card over the replacement popup.
        local selected=rows[1];local selected_id=thoughts and selected.reviewId or selected.bookmarkId
        local item;for _,candidate in ipairs(menu.item_table) do if candidate.my_note_id==selected_id then item=candidate;break end end
        assert(item);item.callback();local viewer=assert(menu._shelf_popup);UI:forceRePaint()
        assert(viewer.button_table:getButtonById('excerpt_card')):onTapSelectButton()
        local replacement=require('ui/widget/buttondialog'):new{buttons={{{text='Synthetic close',callback=function() end}}}}
        require('weread.ui.shelf_popup').show(menu,replacement);tick()
        assert(menu._shelf_popup==replacement and not plugin._excerpt_card_editor,'stale card replaced a newer popup')
        require('weread.ui.shelf_popup').close(menu)
        item.callback();viewer=assert(menu._shelf_popup);UI:forceRePaint()
        assert(viewer.button_table:getButtonById('excerpt_card')):onTapSelectButton()
        wait(function() return plugin._excerpt_card_editor~=nil end)
        plugin:cancelMyCloudMarks()
        assert(not plugin._excerpt_card_editor and not plugin._my_marks_owner,'closing notes left card open')
        open();wait(function() return not plugin._my_marks_loading_source end)
        owner=assert(plugin._my_marks_owner);menu=assert(plugin._my_marks_menu)
        assert(same(owner.value,expected),'reopening notes changed the saved snapshot')
        assert(png_count()==1 and counters[0]==original_requests,'excerpt changed cache or used network')
    end
    for _,filter in ipairs(thoughts and {'Thoughts with quoted text','Other thoughts','All my thoughts'} or {'Highlights only','Bookmarks only','All cloud marks'}) do
        for _,item in ipairs(menu.item_table) do if item.text==tr(filter) then menu:onMenuSelect(item);break end end
        UI:forceRePaint()
    end
    if synthetic then
        local function item(label)
            for _,row in ipairs(menu.item_table) do if row.text==tr(label) then return row end end
            error('missing synthetic search action')
        end
        local function search(text)
            menu:onMenuSelect(item('Search saved notes'));local dialog=assert(menu._shelf_popup)
            dialog:setInputText(text);dialog.buttons[1][2].callback();tick()
        end
        local function sort(index)
            menu:onMenuSelect(item('Sort saved notes'));local dialog=assert(menu._shelf_popup)
            if index==2 then UI:forceRePaint();shot('sort-menu') end
            dialog.buttons[index][1].callback();tick()
        end
        local function ids()
            local result={};for _,row in ipairs(menu.item_table) do if row.my_note_id then result[#result+1]=row.my_note_id end end
            return result
        end
        local function pick_chapter(uid)
            menu:onMenuSelect(item('Filter by chapter'))
            local picker=assert(menu._shelf_popup)
            local labels={}
            local selected
            for index,row in ipairs(picker.item_table) do
                labels[row.uid or false]=row.text
                if row.uid==uid then selected=row;picker:onGotoPage(picker:getPageNumber(index)) end
            end
            local chapter_label=require('weread.lib.plugin_util').T
            assert(labels[7]:find(chapter_label(tr('Chapter ID %1'),'7'),1,true)
                and labels[8]:find(chapter_label(tr('Chapter ID %1'),'8'),1,true)
                and labels[23]==chapter_label(tr('Chapter ID %1'),'23') and labels[false]==tr('Entire book'))
            UI:forceRePaint()
            picker:onMenuSelect(assert(selected));tick()
            assert(not menu._shelf_popup and owner.chapter_uid==uid)
            return picker,selected
        end
        local before_requests=counters[0]
        assert(not owner.search and not owner.needle)
        local prefix=thoughts and 'synthetic-thought-' or 'synthetic-mark-'
        sort(2);local ordered=ids()
        assert(ordered[1]==prefix..'43' and ordered[#ordered]==prefix..'44')
        sort(3);ordered=ids()
        assert(ordered[1]==prefix..'0' and ordered[#ordered]==prefix..'44')
        sort(4);ordered=ids()
        assert(ordered[1]==prefix..'0' and ordered[2]==prefix..'11' and ordered[3]==prefix..'22'
            and ordered[4]==prefix..'33' and ordered[#ordered]==prefix..'44')
        assert(counters[0]==before_requests);report.sort_checked=true
        local old_picker,old_choice=pick_chapter(23);local chapter_rows=ids()
        assert(#chapter_rows==1 and chapter_rows[1]==prefix..'44')
        pick_chapter(8);chapter_rows=ids()
        assert(#chapter_rows==2 and chapter_rows[1]==prefix..'10' and chapter_rows[2]==prefix..'9')
        old_picker:onMenuChoice(old_choice);assert(owner.chapter_uid==8)
        search('　STRASSE　')
        assert(#ids()==0 and item('No matching notes in this view.').select_enabled==false)
        pick_chapter(7)
        local results={};for _,row in ipairs(menu.item_table) do if row.my_note_id then results[#results+1]=row end end
        assert(#results==1 and results[1].my_note_id==(thoughts and 'synthetic-thought-3' or 'synthetic-mark-3'))
        -- The filtered view exports both complete saved snapshots, never just
        -- the single visible match. All content here is synthetic and local.
        local Store=require('weread.lib.my_cloud_marks_store')
        local arr=function() return plugin.client:json_decode('[]') end
        local other
        if thoughts then
            other={schema=1,book_id=input.book_id,fetched_at=input.now,updated=arr(),chapters=arr()}
            other.updated[1]={bookmarkId='synthetic-other-mark',type=1,chapterUid=7,markText='Synthetic other mark'}
            assert(Store:new(plugin.library_db,plugin.client):write(other))
        else
            other={schema=1,book_id=input.book_id,fetched_at=input.now,reviews=arr()}
            other.reviews[1]={reviewId='synthetic-other-thought',content='Synthetic other thought',isPrivate=1}
            assert(Store:new(plugin.library_db,plugin.client,'thoughts'):write(other))
        end
        local before_export=counters[0]
        for _,format in ipairs({'markdown','json','txt'}) do
            menu:onMenuSelect(item('Export saved cloud notes'));local picker=assert(menu._shelf_popup)
            if format=='json' then picker.ok_callback()
            else picker.other_buttons[1][format=='txt' and 2 or 1].callback() end
            local job=assert(owner.export_job);local path=job.output.path
            assert(owner.export_worker.job and owner.export_worker.job.pid~=parent,'export did not run in a worker')
            wait(function() return not owner.export_job end)
            local exported=assert(io.open(path,'rb'));local bytes=exported:read('*a');exported:close()
            if format=='json' then
                local value=plugin.client:json_decode(bytes)
                assert(value.source=='WeRead' and value.snapshots.marks.available and value.snapshots.thoughts.available)
                assert(#value.marks==(thoughts and 1 or 45) and #value.thoughts==(thoughts and 45 or 1))
                assert(not value.marks[1].bookmarkId and not value.thoughts[1].reviewId,'private note IDs were exported')
            else
                assert(bytes:find(thoughts and 'Synthetic other mark' or 'Synthetic other thought',1,true))
                assert(not bytes:find('synthetic%-other%-mark') and not bytes:find('synthetic%-other%-thought'))
            end
            if format=='txt' then
                local info=assert(require('libs/libkoreader-lfs').symlinkattributes(path))
                assert(path:match('%.txt$') and info.mode=='file' and info.permissions=='rw-------')
                local document=assert(require('document/documentregistry'):openDocument(path))
                assert(document:loadDocument(),'KOReader could not open the exported TXT')
                document:setFontFace('Noto Sans');document:render()
                local chapter=thoughts and '合成想法章节' or '合成章节：长名称与中文分页'
                local hits=document:findAllText(chapter,false,0,4,false,0) or {}
                assert(hits[1],'KOReader did not decode the Chinese chapter title as UTF-8')
                document:close()
            end
            assert(counters[0]==before_export and owner.search and owner.chapter_uid==7,'export changed filter or accessed network')
            local info=UI:getTopmostVisibleWidget();if info and info~=menu then UI:close(info) end
        end
        local search_db=assert(plugin.library_db:open())
        local saved_payload=search_db:rowexec('SELECT payload FROM '..(thoughts and 'my_cloud_thoughts' or 'my_cloud_marks'))
        search_db:close();assert(type(saved_payload)=='string' and not saved_payload:find('STRASSE',1,true))
        UI:forceRePaint();shot('search-results')
        menu:onMenuSelect(item(thoughts and 'Other thoughts' or 'Bookmarks only'))
        assert(item('No matching notes in this view.').select_enabled==false)
        menu:onMenuSelect(item(thoughts and 'All my thoughts' or 'All cloud marks'))
        pick_chapter(nil)
        menu:onMenuSelect(item('Search saved notes'));local dialog=assert(menu._shelf_popup)
        dialog.buttons[1][1].callback();tick()
        assert(not owner.search and not owner.needle)
        assert(owner.sort=='chapter');sort(1);assert(owner.sort=='original')
        local restored=0;for _,row in ipairs(menu.item_table) do if row.my_note_id then restored=restored+1 end end
        assert(restored==#(thoughts and expected.reviews or expected.updated) and counters[0]==before_requests)
        if not thoughts and mode=='reopen' then
            plugin:showMyCloudBookmarks(input.book_id,{})
            wait(function() return not plugin._my_marks_loading_source end)
            owner=assert(plugin._my_marks_owner);menu=assert(plugin._my_marks_menu)
            assert(owner.bookmarks and #ids()==5)
            menu:onMenuSelect(item('Filter by chapter'));local picker=assert(menu._shelf_popup)
            assert(#picker.item_table==3,'bookmark selector offered a chapter with no saved bookmarks')
            local selected
            for _,row in ipairs(picker.item_table) do if row.uid==8 then selected=row end end
            UI:forceRePaint();picker:onMenuSelect(assert(selected));tick()
            assert(owner.chapter_uid==8 and #ids()==1 and ids()[1]=='synthetic-mark-10' and counters[0]==before_requests)
            plugin:cancelMyCloudMarks();open()
            wait(function() return not plugin._my_marks_loading_source end)
            owner=assert(plugin._my_marks_owner);menu=assert(plugin._my_marks_menu)
            assert(not owner.bookmarks and same(owner.value,expected) and #ids()==45)
        end
        UI:forceRePaint();report.search_checked=true
    else
        -- Real text stays in this private process; no query or screenshot is exported.
        local Search=require('weread.lib.shelf_search');local Query=require('weread.lib.search_query');local Protocol=require('weread.lib.protocol')
        local function action(label)
            for _,row in ipairs(menu.item_table) do if row.text==tr(label) then return row end end
            error('missing private sort action')
        end
        local records,indexes={},{}
        for index,row in ipairs(thoughts and expected.reviews or expected.updated) do
            local id=thoughts and row.reviewId or row.bookmarkId
            records[id],indexes[id]=row,index
        end
        local before_sort=counters[0]
        for index=2,4 do
            menu:onMenuSelect(action('Sort saved notes'));local dialog=assert(menu._shelf_popup)
            dialog.buttons[index][1].callback();tick();UI:forceRePaint()
            local seen,previous,previous_index,count={},nil,nil,0
            for _,entry in ipairs(menu.item_table) do if entry.my_note_id then
                local id=entry.my_note_id;local row=assert(records[id]);assert(not seen[id]);seen[id]=true;count=count+1
                local value
                if index==4 then value=row.chapterIdx else value=row.createTime;if value==0 then value=nil end end
                if previous_index then
                    if previous==nil then assert(value==nil)
                    elseif value~=nil then
                        if value==previous then assert(indexes[id]>previous_index)
                        elseif index==2 then assert(previous>value) else assert(previous<value) end
                    end
                end
                previous,previous_index=value,indexes[id]
            end end
            assert(count==#(thoughts and expected.reviews or expected.updated) and counters[0]==before_sort)
        end
        menu:onMenuSelect(action('Sort saved notes'));menu._shelf_popup.buttons[1][1].callback();tick()
        report.sort_checked=true
        local chosen,query
        for _,row in ipairs(thoughts and expected.reviews or expected.updated) do
            for _,value in ipairs({row.content or '',row.markText or '',row.abstract or '',row.chapterName or ''}) do
                local candidate=Query.trim(Protocol.utf8_substr(Query.trim(value),4))
                local needle=Search.prepare(candidate)
                if needle and Search.contains(value,needle) then chosen=row;query=candidate;break end
            end
            if chosen then break end
        end
        if chosen then
            local function item(label)
                for _,row in ipairs(menu.item_table) do if row.text==tr(label) then return row end end
                error('missing private search action')
            end
            local before_requests=counters[0];menu:onMenuSelect(item('Search saved notes'))
            local dialog=assert(menu._shelf_popup);dialog:setInputText(query);dialog.buttons[1][2].callback();tick()
            local found=false;for _,row in ipairs(menu.item_table) do
                if row.my_note_id==(thoughts and chosen.reviewId or chosen.bookmarkId) then found=true end
            end
            assert(found and counters[0]==before_requests);UI:forceRePaint()
            menu:onMenuSelect(item('Search saved notes'));dialog=assert(menu._shelf_popup);dialog.buttons[1][1].callback();tick()
            assert(not owner.search and not owner.needle and counters[0]==before_requests);report.search_checked=true
        end
        if owner_export then
            local before=counters[0];local values={}
            for _,format in ipairs({'markdown','json'}) do
                menu:onMenuSelect(action('Export saved cloud notes'));local picker=assert(menu._shelf_popup)
                if format=='markdown' then picker.other_buttons[1][1].callback() else picker.ok_callback() end
                local job=assert(owner.export_job);local path=job.output.path
                assert(owner.export_worker.job and owner.export_worker.job.pid~=parent)
                wait(function() return not owner.export_job end)
                local file=assert(io.open(path,'rb'));local bytes=assert(file:read('*a'));assert(file:close())
                assert(os.remove(path));values[format]=bytes
                local info=UI:getTopmostVisibleWidget();if info and info~=menu then UI:close(info) end
            end
            assert(counters[0]==before and counters[1]==0)
            export_result={result='PASS',count=#expected.updated+#input.other_thoughts.reviews,
                json=plugin.client:json_decode(values.json),markdown=values.markdown}
            report.export_ui_checked=true
        end
    end
    assert(same(Cache:new(plugin.library_db,plugin.client,input.variant):read(input.book_id),expected))
    local db=assert(plugin.library_db:open());local _,name,path=db:rowexec('PRAGMA database_list')
    assert(name=='main' and path==plugin.library_db:databasePath());local payload=db:rowexec('SELECT payload FROM '..(thoughts and 'my_cloud_thoughts' or 'my_cloud_marks'));db:close()
    for _,field in ipairs({'accessToken','refreshToken','source_revision','synckey','userVid'}) do assert(not payload:find('"'..field..'"',1,true)) end
    report.file_sqlite,report.cache_session_free=true,true
    local other=require('weread.lib.library_db'):new{data_dir=plugin.settings.data_dir,get=function(_self,key,default)
        return key=='account' and {user_vid=grant.vid=='900099' and '900098' or '900099'} or default
    end}
    assert(other:databasePath()~=plugin.library_db:databasePath() and not Cache:new(other,plugin.client,input.variant):read(input.book_id));report.account_isolation=true
    if synthetic and mode=='live' then
        local baseline=owner.value
        local function refresh()
            plugin.isNetworkOnline=unexpected_probe
            menu:onMenuSelect(menu.item_table[1]);plugin.isNetworkOnline=online
            assert(owner.context and owner.worker.job)
        end
        local function finished() wait(function() return not owner.context end) end
        local function clear_notice()
            local top=UI:getTopmostVisibleWidget();if top~=menu then UI:close(top) end
        end
        for fault=1,2 do
            counters[2]=fault;refresh();finished();assert(same(owner.value,baseline));clear_notice();report.fault_cases=report.fault_cases+1
        end
        counters[2]=0
        local write=owner.store.write;owner.store.write=function() return false end
        refresh();finished();owner.store.write=write;assert(same(owner.value,baseline));clear_notice();report.fault_cases=report.fault_cases+1
        local before=counters[0];refresh();local pid=owner.worker.job.pid;wait(function() return counters[0]>before end);plugin.busy_message:onTapClose();assert(not owner.context)
        wait(function() return owner.worker.runner.done(pid) end);assert(same(owner.value,baseline));report.fault_cases=report.fault_cases+1
        before=counters[0];refresh();pid=owner.worker.job.pid;wait(function() return counters[0]>before end);detail:onClose();assert(not plugin._my_marks_owner and not owner.context)
        wait(function() return owner.worker.runner.done(pid) end);report.fault_cases=report.fault_cases+1
        -- The old detail action must also stay stale after parent replacement.
        open();assert(not plugin._my_marks_owner);report.fault_cases=report.fault_cases+1
    end
    -- Close through the parent detail and reject a queued old entry callback.
    local stale=menu.item_table[1].callback;detail:onClose();assert(not plugin._my_marks_menu and not plugin._my_marks_owner)
    stale();assert(not plugin._my_marks_menu and not plugin.busy_message)
    plugin:closeWeReadUI();plugin.settings:flush();G_reader_settings:flush()
    for _,worker in ipairs(workers) do wait(function() return worker.runner.done(worker.pid) end) end
    report.workers_reaped=true;report.phase='audit'
    local lfs=require('libs/libkoreader-lfs')
    local function audit(directory)
        for entry in lfs.dir(directory) do
            if entry~='.' and entry~='..' and not (directory==home and entry=='plugins') then
                local filename=directory..'/'..entry;local info=assert(lfs.symlinkattributes(filename))
                if info.mode=='directory' then audit(filename)
                else
                    assert(info.mode=='file' and info.size<=16*1024*1024)
                    local f=assert(io.open(filename,'rb'));local bytes=f:read('*a');f:close()
                    for _,key in ipairs({'accessToken','refreshToken','deviceId'}) do assert(not bytes:find(grant[key],1,true)) end
                end
            end
        end
    end
    audit(home);report.credential_audit=true
    assert((synthetic or counters[0]==(mode=='live' and request_budget or 0)) and counters[1]==0)
    report.phase,report.result='complete','PASS';output={model=expected,native=owner.value,requests=tonumber(counters[0]),ui=report,owner_export=export_result}
end)
if plugin then pcall(plugin.closeWeReadUI,plugin) end
if counters then report.requests,report.forbidden=tonumber(counters[0]),tonumber(counters[1]);ffi.C.munmap(memory,4096) end
for _,fd in ipairs(descriptors) do ffi.C.close(fd) end
if not ok then
    report.failed_line=tonumber(type(reason)=='string' and reason:match('my_cloud_marks_probe%.lua:(%d+):')) or 0
    if os.getenv('WEREAD_MARKS_SYNTHETIC')=='1' and os.getenv('WEREAD_MARKS_SHOTS') then
        local file=io.open(os.getenv('WEREAD_MARKS_SHOTS')..'/synthetic-failure.txt','wb')
        if file then file:write(tostring(reason));file:close() end
    end
end
io.stdout:write('\nWEREAD_MY_MARKS_RESULT='..json.encode(output or {ui=report})..'\n')
os.exit(ok and 0 or 1)
