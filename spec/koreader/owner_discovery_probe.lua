-- Actual FileManager plugin, statistics UI and SQLite; private tmpfs only.
require('ffi').log=function() end
require('setupkoenv')
local ffi=require('ffi');require('ffi/posix_h')
local json=require('json')
local mode=arg[1]
local report={result='UNVERIFIED',phase='init',mode=mode,anonymous_credentials=false,transport_guard_selftest=false,
    file_backed_sqlite=false,ui_projection_matches=false,workers_reaped=false,credential_file_audit=false,
    native_filemanager_host=false,cache_account_scoped=false,cache_session_free=false,pagination_matches=false,saved_searches_verified=false,
    worker_http_child=false,validated_views=0,samples=0,profile_files_audited=0,screenshots=0,forbidden_requests=0,
    failed_line=0,gateway_read_posts=0,request_counts=json.decode('[0]'),batch_sizes=json.decode('[]')}
local private={sources=json.decode('[]'),views=json.decode('[]')}
local plugin,counters,memory
local descriptors={}
local ok,reason=pcall(function()
    assert(mode=='live' or mode=='reopen')
    local home=assert(os.getenv('KO_HOME'))
    assert(ffi.os=='Linux' and home:match('^/dev/shm/weread%-discovery%-[%w_]+/profile$'))
    local lfs=require('libs/libkoreader-lfs')
    assert((lfs.symlinkattributes(home..'/weread')~=nil)==(mode=='reopen'))
    local raw=assert(io.stdin:read(2*1024*1024+1));assert(#raw<=2*1024*1024)
    local input=json.decode(raw);local grant=assert(input.credentials)
    local skill_key=input.skill_key
    if skill_key then
        assert(type(skill_key)=='string' and #skill_key>=12 and #skill_key<=4096 and skill_key:match('^wrk%-%g+$'))
    end
    assert(type(grant.vid)=='string' and grant.vid:match('^[1-9]%d*$') and #grant.vid<=20)
    for _i,key in ipairs({'accessToken','refreshToken','deviceId'}) do assert(type(grant[key])=='string' and #grant[key]>=8) end
    assert(type(input.samples)=='table' and #input.samples>=3 and #input.samples<=6)
    assert(input.keyword=='三体' and input.book_id:match('^[1-9]%d*$') and #input.book_id<=20)
    local mock=os.getenv('WEREAD_DISCOVERY_MOCK')
    assert((input.mock_port~=nil)==(mock~=nil))
    if mock then
        assert(tonumber(mock)==input.mock_port and grant.vid=='900000' and grant.accessToken=='mock-native-access'
            and grant.refreshToken=='mock-native-refresh' and grant.deviceId=='eink334691225'..string.rep('1',19))
        assert(not skill_key or skill_key=='wrk-xxxxxxxx')
    end
    local source=home..'/plugins/weread.koplugin';package.path=source..'/?.lua;'..package.path
    G_defaults=require('luadefaults'):open()
    G_reader_settings=require('luasettings'):open(home..'/settings.reader.lua')
    G_reader_settings:saveSetting('language','zh_CN');require('gettext').changeLang('zh_CN')
    G_reader_settings:saveSetting('extra_plugin_paths',{home..'/plugins'})
    local Device=require('device');require('document/canvascontext'):init(Device)
    Device.screen.shot=function() report.screenshots=report.screenshots+1;error('private screenshots disabled',0) end
    pcall(ffi.cdef,'int memfd_create(const char *, unsigned int);')
    local function anonymous(data)
        local fd=tonumber(ffi.C.memfd_create('weread-discovery-probe',1));assert(fd>=0);descriptors[#descriptors+1]=fd
        local bytes='return '..require('dump')(data,nil,true);local offset=0
        while offset<#bytes do
            local n=tonumber(ffi.C.write(fd,ffi.cast('const char *',bytes)+offset,#bytes-offset));assert(n>0);offset=offset+n
        end
        return '/proc/self/fd/'..fd
    end
    local auth={auth_schema_version=1,auth_epoch=1,account={user_vid=grant.vid,name=''},cookies={},api_key=skill_key or ''}
    local scope_path=anonymous(auth);local saved={}
    for key,value in pairs(grant) do saved[key]=value end
    saved.epoch,saved.verified_at,saved.book_count=1,os.time(),0
    local grant_path=anonymous({revision=1,authorization=saved})
    local Settings=require('weread.lib.settings');local new_settings=Settings.new
    function Settings:new()
        local value=new_settings(self);assert(not value.mock_endpoint)
        if mock then value.mock_endpoint='http://127.0.0.1:'..mock end
        local flush=value.store.flush
        value.store.flush=function(store,...)
            local held={};local fields={'account','cookies','api_key','wr_ticket','wr_wrpa','device_fingerprint'}
            for _i,key in ipairs(fields) do held[key]=store.data[key];store.data[key]=nil end
            local result={pcall(flush,store,...)}
            for _i,key in ipairs(fields) do store.data[key]=held[key] end
            assert(result[1]);return unpack(result,2)
        end
        for key,item in pairs(auth) do value.store:saveSetting(key,item) end
        value.settings_file=scope_path
        assert(value.store.file==home..'/settings/weread.lua')
        return value
    end
    local Credentials=require('weread.lib.native_credentials');local new_credentials=Credentials.new
    function Credentials:new(settings,...)
        local value=new_credentials(self,settings,...);value.path=grant_path;return value
    end
    report.anonymous_credentials=true
    pcall(ffi.cdef,'void *mmap(void *, unsigned long, int, int, int, long); int munmap(void *, unsigned long);')
    memory=ffi.C.mmap(nil,4096,3,0x21,-1,0);assert(memory~=ffi.cast('void *',-1));counters=ffi.cast('int *',memory)
    local parent=tonumber(ffi.C.getpid());local allowed={}
    local Protocol=require('weread.lib.protocol')
    local function url(kind,cursor,session)
        local params={maxIdx=cursor,count=20};local path
        if kind=='search' then path='/store/search';params.keyword=input.keyword;params.scope=10
        elseif kind=='similar' then path='/book/detailinfo';params.bookId=input.book_id;params.listtypes=2;params.synckey=0;params.sessionId=session
        else assert(kind=='recommend');path='/book/recommend' end
        return 'https://i.weread.qq.com'..path..'?'..Protocol.sorted_query(params)
    end
    report.request_counts={}
    for index,row in ipairs(input.samples) do
        report.request_counts[index]=0
        if row.cursor==0 or row.kind~='similar' then allowed[url(row.kind,row.cursor)]={slot=index-1,limit=1} end
    end
    local function classify(options)
        local headers=options.headers or {};local rule=allowed[options.url]
        if mode~='live' or options.skip_cookie~=true or options.persist_response_cookies~=false
            or options.sensitive~=true or headers.Cookie then return end
        if rule and options.method=='GET' and options.body==nil and headers.vid==grant.vid
            and headers.accessToken==grant.accessToken and not headers.Authorization then return rule end
        if skill_key and options.url=='https://i.weread.qq.com/api/agent/gateway' and options.method=='POST'
            and headers.Authorization=='Bearer '..skill_key and headers['Content-Type']=='application/json'
            and type(options.body)=='string' and #options.body<=200 then
            for key in pairs(headers) do if key~='Authorization' and key~='Content-Type' then return end end
            local decoded,body=pcall(json.decode,options.body)
            if not decoded or type(body)~='table' then return end
            local expected={api_name='/book/recommend',skill_version=Protocol.SKILL_VERSION,count=20,maxIdx=0}
            for key,value in pairs(body) do if value~=expected[key] then return end;expected[key]=nil end
            if not next(expected) then return {slot=66,limit=1} end
        end
    end
    local first=next(allowed)
    local valid={url=first,method='GET',skip_cookie=true,persist_response_cookies=false,sensitive=true,
        headers={vid=grant.vid,accessToken=grant.accessToken}}
    assert((classify(valid)~=nil)==(mode=='live'))
    for _i,change in ipairs({'url','method','body','cookie','owner','token','authorization','skip','persist','sensitive'}) do
        local test={};for key,item in pairs(valid) do test[key]=item end
        test.headers={vid=grant.vid,accessToken=grant.accessToken}
        if change=='url' then test.url='https://i.weread.qq.com/login' elseif change=='method' then test.method='POST'
        elseif change=='body' then test.body='{}' elseif change=='cookie' then test.headers.Cookie='forbidden'
        elseif change=='owner' then test.headers.vid='0' elseif change=='token' then test.headers.accessToken='invalid'
        elseif change=='authorization' then test.headers.Authorization='forbidden' elseif change=='skip' then test.skip_cookie=false
        elseif change=='persist' then test.persist_response_cookies=true else test.sensitive=false end
        assert(not classify(test))
    end
    if skill_key then
        local test={url='https://i.weread.qq.com/api/agent/gateway',method='POST',skip_cookie=true,
            persist_response_cookies=false,sensitive=true,
            headers={Authorization='Bearer '..skill_key,['Content-Type']='application/json'},
            body=json.encode{api_name='/book/recommend',skill_version=Protocol.SKILL_VERSION,count=20,maxIdx=0}}
        assert((classify(test)~=nil)==(mode=='live'))
        test.headers.accessToken=grant.accessToken
        assert(not classify(test))
        test.headers.accessToken=nil
        test.body=json.encode{api_name='/shelf/sync',skill_version=Protocol.SKILL_VERSION,count=20,maxIdx=0}
        assert(not classify(test))
    end
    report.transport_guard_selftest=true
    local Client=require('weread.lib.client');local request=Client.request
    function Client:request(options)
        local rule=classify(options)
        if not rule or counters[rule.slot]>=rule.limit or tonumber(ffi.C.getpid())==parent then
            counters[64]=counters[64]+1;error('discovery read scope rejected',0)
        end
        counters[rule.slot]=counters[rule.slot]+1;counters[65]=1
        return request(self,options)
    end
    local Source=require('weread.lib.discovery_source');local project=Source.project
    function Source.project(client,kind,data,cursor)
        local value=project(client,kind,data,cursor);value._probe_source=data;return value
    end
    local Worker=require('weread.lib.memory_worker');local start=Worker.start;local pids={}
    function Worker:start(...)
        local result={start(self,...)}
        if self.job and self.job.pid then pids[#pids+1]={pid=self.job.pid,runner=self.runner};assert(#pids<=32) end
        return unpack(result)
    end
    local Loader=require('pluginloader');Loader.enabled_plugins,Loader.disabled_plugins,Loader.loaded_plugins={},{},{}
    for _i,entry in ipairs(Loader:_discover()) do if entry.name=='weread' then Loader:_load{entry} end end
    assert(#Loader.enabled_plugins==1)
    local FM=require('apps/filemanager/filemanager');FM:showFiles(home..'/books');local browser=assert(FM.instance)
    plugin=assert(browser.weread);assert(plugin.ui==browser and not browser.document)
    report.native_filemanager_host=true
    plugin.isNetworkConnected=function() return mode=='live' end
    plugin.isNetworkOnline=function() error('bookstore used a synchronous Internet check') end
    assert(Credentials:new(plugin.settings):read().vid==grant.vid)
    local UI=require('ui/uimanager');local socket=require('socket')
    local function same(a,b)
        if type(a)~=type(b) then return false end
        if type(a)=='number' then return math.abs(a-b)<=1e-9 end
        if type(a)~='table' then return a==b end
        for key,item in pairs(a) do if not same(item,b[key]) then return false end end
        for key in pairs(b) do if a[key]==nil then return false end end
        return true
    end
    local function fields(actual,expected)
        for key,item in pairs(expected) do assert(same(actual[key],item),'private bookstore view mismatch') end
    end
    local function paint(view)
        local size=view[1]:getSize();assert(size.h==Device.screen:getHeight() and size.w<=Device.screen:getWidth())
        UI:forceRePaint();report.validated_views=report.validated_views+1
    end
    -- Cover images are a separate case: this probe checks native book cards,
    -- field bindings, query batches and SQLite without additional cover GETs.
    plugin.fetchVisibleShelfCovers=function() end
    plugin:showBookstore()
    local function press(label)
        for _,button in ipairs(plugin.shelf_view._action_buttons) do
            if button.text==require('weread.lib.plugin_util').tr(label) then button.callback();return end
        end
        error('missing bookstore action',0)
    end
    local function wait(predicate)
        local deadline=socket.gettime()+80
        while plugin.discovery_loading or predicate and not predicate() do
            assert(socket.gettime()<deadline);UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
        end
    end
    wait()
    local function check_terminal_recommendations(state)
        assert(not state.has_more and #state.books>0 and (mode=='reopen' or state.source_kind=='gateway'))
        local next_batch=require('weread.lib.plugin_util').tr('Next batch')
        local book_index=0
        for page=1,plugin.shelf_view.page_count do
            local view=plugin.shelf_view
            assert(view.page==page and plugin.discovery_state==state)
            for _,button in ipairs(view._action_buttons) do assert(button.text~=next_batch) end
            for _,cell in ipairs(view._item_rows) do
                book_index=book_index+1
                assert(cell.book==state.books[book_index])
            end
            UI:forceRePaint()
            if page<view.page_count then
                assert(view:turnShelfPage(1))
                wait(function() return plugin.shelf_view~=view end)
            end
        end
        assert(book_index==#state.books)
        while plugin.shelf_view.page>1 do
            local view=plugin.shelf_view
            assert(view:turnShelfPage(-1))
            wait(function() return plugin.shelf_view~=view end)
            assert(plugin.shelf_view.page==view.page-1)
        end
    end
    local function verify(sample)
        local state=assert(plugin.discovery_state);assert(state.kind==sample.kind and state.cursor==sample.cursor)
        assert(state.cached==(mode=='reopen') or mode=='live' and state.cached==nil)
        assert(#state.books==#sample.expected.books and #plugin.shelf_view.books==#state.books)
        if skill_key and sample.kind=='recommend' then check_terminal_recommendations(state) end
        local view={kind=state.kind,cursor=state.cursor,next_cursor=state.next_cursor,has_more=state.has_more,
            cached=state.cached==true,books=json.decode('[]')}
        for index,book in ipairs(state.books) do
            local row={}
            for _,key in ipairs({'bookId','title','author','cover','category','searchIdx'}) do row[key]=book[key] end
            fields(plugin.shelf_view.books[index],row);view.books[#view.books+1]=row
        end
        private.views[#private.views+1]=view
        if mode=='live' then
            private.sources[#private.sources+1]={kind=state.kind,cursor=state.cursor,source=assert(state._probe_source)}
        end
        assert(state.next_cursor==sample.expected.next_cursor)
        if mode=='live' then assert(state.has_more==sample.expected.has_more)
        else
            local next_saved=false
            for _,other in ipairs(input.samples) do
                if other.kind==sample.kind and other.cursor==sample.expected.next_cursor and other.cursor>sample.cursor then next_saved=true end
            end
            assert(state.has_more==(sample.expected.has_more and next_saved))
        end
        paint(plugin.shelf_view)
    end
    local search=assert(input.samples[1]);assert(search.kind=='search' and search.cursor==0)
    local CacheUI=require('weread.ui.discovery_cache')
    local read_cache,slow_cursor=CacheUI.read,nil
    if mode=='reopen' then
        -- The live stage ends on the first batch selected from saved searches.
        assert(plugin.discovery_state.cached and plugin.discovery_state.kind==search.kind)
        verify(search)
        CacheUI.read=function(host,query,cursor,...)
            if query then
                assert(tonumber(ffi.C.getpid())~=parent,'offline bookstore queried the cache on the interface')
                if query.kind=='search' and cursor==slow_cursor then socket.sleep(.9) end
            end
            return read_cache(host,query,cursor,...)
        end
    end
    for index,sample in ipairs(input.samples) do
        report.phase=sample.kind
        if sample.cursor==0 then
            if sample.kind=='search' then
                press('Search WeRead');wait(function() return UI:getTopmostVisibleWidget().setInputText~=nil end)
                local dialog=UI:getTopmostVisibleWidget();dialog:setInputText(input.keyword);dialog.buttons[1][2].callback()
            elseif sample.kind=='similar' then plugin:showSimilarBooks{bookId=input.book_id,title=input.book_title}
            else press('For you') end
        else
            if mode=='reopen' and sample.kind=='search' then
                local visible,view=plugin.discovery_state,plugin.shelf_view
                local current_page=view.page
                slow_cursor=sample.cursor
                press('Next batch')
                local deadline=socket.gettime()+5
                while not plugin.discovery_loading do
                    assert(plugin.discovery_state==visible and plugin.shelf_view==view and socket.gettime()<deadline)
                    UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
                end
                assert(plugin.discovery_state==visible and plugin.shelf_view==view and not plugin.busy_message)
                local responsive=false
                UI:scheduleIn(.1,function() responsive=true end)
                while not responsive or not plugin.busy_message do
                    assert(plugin.discovery_loading and socket.gettime()<deadline,'offline page read stopped or blocked the interface')
                    UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
                end
                assert(plugin.discovery_state==visible and plugin.shelf_view==view)
                plugin.busy_message:onTapClose()
                assert(not plugin.discovery_loading and not plugin.discovery_request_context
                    and plugin.discovery_state==visible and plugin.shelf_view==view and view.page==current_page)
                slow_cursor=nil
            end
            if mode=='live' and sample.kind=='similar' then
                local session=assert(plugin.discovery_state.session_id);assert(#session>0 and #session<=512)
                allowed[url(sample.kind,sample.cursor,session)]={slot=index-1,limit=1}
            end
            press('Next batch')
        end
        wait(function() return plugin.discovery_state and plugin.discovery_state.kind==sample.kind and plugin.discovery_state.cursor==sample.cursor end)
        verify(sample);report.batch_sizes[index]=#sample.expected.books
        if mode=='reopen' and sample.cursor>0 then
            press('Previous batch');wait(function() return plugin.discovery_state.cursor==0 end)
            verify(input.samples[index-1])
        end

    end
    report.samples=#input.samples;report.ui_projection_matches=true;report.pagination_matches=true
    -- Reopen the real account's saved search through the native history menu.
    -- No private keyword, result or screenshot leaves this isolated profile.
    plugin.shelf_view.on_search();local input_dialog=assert(plugin.shelf_view._shelf_popup)
    input_dialog.buttons[1][3].callback()
    wait(function() return plugin._discovery_menu~=nil end)
    local menu=assert(plugin._discovery_menu);local chosen
    for _,item in ipairs(menu.item_table) do if item.text==input.keyword then chosen=item;break end end
    assert(chosen,'saved search was not listed');menu:onMenuSelect(chosen)
    wait(function() return not plugin.saved_searches_job end)
    assert(plugin.discovery_state.cached and plugin.discovery_state.kind=='search' and plugin.discovery_state.cursor==0)
    assert(#plugin.discovery_state.books==#search.expected.books)
    for index,book in ipairs(search.expected.books) do fields(plugin.discovery_state.books[index],book) end
    UI:forceRePaint();report.saved_searches_verified=true
    CacheUI.read=read_cache
    local db=assert(plugin.library_db:open());local stmt=db:prepare('SELECT payload FROM discovery_cache');local row=stmt:step()
    local records=0
    while row do
        records=records+1
        assert(not row[1]:find('session_id',1,true) and not row[1]:find('source_revision',1,true))
        row=stmt:step()
    end
    stmt:close();db:close();assert(records==3);report.cache_session_free=true
    plugin:closeWeReadUI();plugin.settings:flush();G_reader_settings:flush()
    for _i,worker in ipairs(pids) do assert(worker.runner.done(worker.pid)) end
    assert(not plugin.discovery_loading and not plugin.discovery_request_context);report.workers_reaped=true
    local persisted_db=assert(plugin.library_db:open());local _,name,file=persisted_db:rowexec('PRAGMA database_list')
    assert(name=='main' and file==plugin.library_db:databasePath() and lfs.symlinkattributes(file,'mode')=='file');persisted_db:close()
    report.file_backed_sqlite=true
    local other=require('weread.lib.library_db'):new{data_dir=plugin.settings.data_dir,get=function(_self,key,default)
        if key=='account' then return {user_vid=grant.vid=='90009999' and '90009998' or '90009999'} end
        return default
    end}
    assert(other:databasePath()~=plugin.library_db:databasePath() and not require('weread.lib.discovery_cache'):new(other,plugin.client):read())
    report.cache_account_scoped=true
    report.phase='audit'
    local function audit(path)
        for entry in lfs.dir(path) do
            if entry~='.' and entry~='..' and not (path==home and entry=='plugins') then
                local filename=path..'/'..entry;local info=assert(lfs.symlinkattributes(filename))
                if info.mode=='directory' then audit(filename)
                elseif info.mode=='file' then
                    report.profile_files_audited=report.profile_files_audited+1;assert(report.profile_files_audited<=512 and info.size<=4*1024*1024)
                    local handle=assert(io.open(filename,'rb'));local bytes=handle:read('*a');handle:close()
                    for _i,key in ipairs({'accessToken','refreshToken','deviceId'}) do assert(not bytes:find(grant[key],1,true)) end
                    if skill_key then assert(not bytes:find(skill_key,1,true)) end
                else error('unexpected profile entry',0) end
            end
        end
    end
    audit(home);report.credential_file_audit=true
    assert(counters[64]==0)
    assert(counters[66]==(skill_key and mode=='live' and 1 or 0))
    for index in ipairs(input.samples) do assert(counters[index-1]==(mode=='live' and 1 or 0)) end
    report.phase,report.result='complete','PASS'
end)
if plugin then pcall(plugin.closeWeReadUI,plugin) end
if counters then
    for index=1,#report.request_counts do report.request_counts[index]=tonumber(counters[index-1]) end
    report.forbidden_requests=tonumber(counters[64]);report.worker_http_child=counters[65]==1
    report.gateway_read_posts=tonumber(counters[66])
    ffi.C.munmap(memory,4096)
end
for _i,fd in ipairs(descriptors) do ffi.C.close(fd) end
if not ok then
    report.result='UNVERIFIED';report.failed_line=tonumber(type(reason)=='string' and reason:match('owner_discovery_probe%.lua:(%d+):')) or 0
end
io.stdout:write('\nWEREAD_OWNER_DISCOVERY_PRIVATE='..json.encode(private))
io.stdout:write('\nWEREAD_OWNER_DISCOVERY_RESULT='..json.encode(report)..'\n')
os.exit(ok and 0 or 1)
