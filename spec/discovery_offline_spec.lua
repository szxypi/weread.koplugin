package.path='./?.lua;./?/init.lua;'..package.path
local checks=0
local function expect(v,m) checks=checks+1;assert(v,m) end
local captures,writes,account,offline,read_query,read_cursor,available=0,0,'a',true,nil,nil,true
local closed,reads=0,0
local notice
local access_revision='new'
package.preload['ui/uimanager']=function() return {close=function() closed=closed+1 end,
    scheduleIn=function(_self,_delay,callback) notice=callback end,
    unschedule=function(_self,callback) if notice==callback then notice=nil end end} end
package.preload['weread.lib.plugin_util']=function() return {tr=function(s) return s end} end
package.preload['weread.lib.discovery_cache']=function() return {new=function() return {
    read=function(_self,query,cursor)
        reads=reads+1
        read_query,read_cursor=query,cursor
        if available then
            return {kind=query and query.kind or 'recommend',keyword=query and query.keyword,
                cursor=cursor or 0,cached=true,books={},history={},source_kind='native',
                _cache_view={key=query and query.keyword or 'recommend',generation='saved-generation'}}
        end
    end,
    write=function() writes=writes+1;return string.rep('a',32) end,
} end} end
package.preload['weread.lib.discovery_source']=function() return {
    capture=function()
        captures=captures+1
        if access_revision then return {revision=access_revision} end
        return nil,'native_required'
    end,
    matches=function() return true end,
    fetch=function(_client,request)
        expect(request.cursor==0 and not request.session_id and not request.source_revision,'refresh reused saved remote session')
        return {books={},next_cursor=0,has_more=false,source_kind='native',source_revision='new'}
    end,
} end
local Request=require('weread.ui.discovery_request')
local task,callback,message,rendered,started=nil,nil,nil,0,0
local cache_task,cache_done
local host={library_db={accountKey=function() return account end},settings={},client={},
    isNetworkConnected=function() return not offline end,
    isNetworkOnline=function() error('bookstore requested DNS on the UI thread') end,
    showBookstore=function(self)
        rendered=rendered+1
        self.shelf_view={_discovery_tab='store',_bookstore_state=self.discovery_state}
    end,showInfo=function(_self,text) message=text end,
    showBusy=function(self,_label,stop) self.busy_message={stop=stop} end,
    closeBusy=function(self) self.busy_message=nil end,
    runOnlineTask=function(_self,_label,fn,_delay,options)
        assert(options.link_only and options.silent_offline)
        started=started+1;fn();return true
    end,
    discovery_worker={start=function(_self,fn,done) task=fn;callback=done;return true end,cancel=function() end},
    discovery_cached_worker={start=function(_self,fn,done) cache_task=fn;cache_done=done;return true end,cancel=function() end}}
local function finish_cache()
    local load,done=assert(cache_task),assert(cache_done)
    cache_task,cache_done=nil,nil
    done(load())
end
host._book_detail_view={}
Request.load(host,'search','三体',0)
expect(host.discovery_loading and reads==0 and rendered==0 and not host.busy_message,
    'offline search read SQLite or repainted immediately')
finish_cache()
expect(closed==1 and not host._book_detail_view,'offline batch retained detail overlay')
expect(captures==0 and started==0 and rendered==1 and read_query.keyword=='三体','offline search required auth/network')
local saved=host.discovery_state
Request.load(host,'search',saved.keyword,20,false,false,saved)
expect(host.discovery_state==saved and read_cursor==0,'offline batch replaced the page before the worker')
finish_cache()
expect(read_cursor==20 and rendered==2 and captures==0,'offline next batch')
saved=host.discovery_state
local before_refresh=reads
Request.load(host,'search','三体',20,false,true,saved)
expect(host.discovery_state==saved and reads==before_refresh and captures==0 and rendered==2
    and message:find('Connect to Wi-Fi to refresh',1,true),'offline refresh reset the visible batch')
available=false;saved=host.discovery_state
Request.load(host,'search','三体',40,false,false,saved)
finish_cache()
expect(host.discovery_state==saved and message:find('No saved books',1,true) and captures==0,'missing cache replaced current batch')
offline=false;available=true
Request.load(host,'search','三体',0,false,false,saved)
finish_cache()
expect(captures==0 and rendered==3,'online navigation reused remote session of saved batch')
saved=host.discovery_state
Request.load(host,'search','三体',20,false,true,saved)
expect(captures==1 and started==1,'explicit refresh did not return to network')
callback(task())
expect(writes==1 and host.discovery_state._cache_generation and not host.discovery_state.cached,'fresh result not saved')
local live=host.discovery_state
Request.load(host,'search','三体',0);local result=task();account='b';callback(result)
expect(writes==1 and host.discovery_state==live,'late account result saved cache')
account='a'
Request.load(host,'search','三体',0);result=task();Request.cancel(host);callback(result)
expect(writes==1,'cancelled result saved cache')
Request.load(host,'search','三体',0);callback({ok=false})
expect(host.discovery_state==live and captures==4,'failed refresh discarded current batch')
host.discovery_state=nil
Request.load(host,'search','三体',0);callback({ok=false})
finish_cache()
expect(host.discovery_state.cached and captures==5 and message:find('Cached books',1,true),'initial failure did not open matching saved batch')
local earlier_query=host.discovery_state
Request.load(host,'search','新词',0);callback({ok=false})
expect(host.discovery_loading and host.discovery_state==earlier_query and not host.busy_message,
    'network failure did not hand off to the local worker')
finish_cache()
expect(host.discovery_state~=earlier_query and host.discovery_state.cached and read_query.keyword=='新词' and read_cursor==0,
    'failed new search did not restore its own saved results')
local cached=host.discovery_state
Request.load(host,'search','限流',0);callback({ok=false,rate_limited=true})
expect(host.discovery_state==cached and cache_task,'rate limiting skipped local lookup for the selected search')
finish_cache()
expect(host.discovery_state~=cached and host.discovery_state.keyword=='限流' and message:find('requests are limited',1,true),
    'rate limiting did not restore the newly selected search or omitted the notice')
cached=host.discovery_state
available=false
Request.load(host,'search','无缓存',0);callback({ok=false})
finish_cache()
expect(host.discovery_state==cached,'missing cache replaced the visible query on network failure')
available=true
local later={kind='search',keyword='现有列表',account='a',source_kind='native',cursor=20,history={0},books={}}
host.discovery_state=later
before_refresh=reads
Request.load(host,'search',later.keyword,20,false,true,later);callback({ok=false})
expect(host.discovery_state==later and reads==before_refresh and message:find('Cached books',1,true),
    'failed explicit refresh replaced the active batch from storage')
host.runOnlineTask=function() return false end
Request.load(host,'search',later.keyword,20,false,true,later)
expect(host.discovery_state==later and reads==before_refresh and not host.discovery_loading
    and message:find('Connect to Wi-Fi to refresh',1,true),'link loss while starting refresh replaced the active batch')
Request.load(host,'search','断网',0)
finish_cache()
expect(not host.discovery_loading and host.discovery_state.cached and read_query.keyword=='断网',
    'link loss before background scheduling did not reopen the saved search')
local old={account='other'};local before=captures
Request.load(host,'recommend',nil,0,false,false,old)
expect(captures==before,'stale cached widget started request')

offline=true
saved=host.discovery_state
local owner={_discovery_tab='store',_bookstore_state=saved};host.shelf_view=owner
Request.load(host,'search','取消',0)
local cancelled_callback,late=cache_done,cache_task()
assert(notice)()
assert(host.busy_message.stop)()
cancelled_callback(late)
expect(not host.discovery_loading and not notice and host.discovery_state==saved,'cancelled cache replaced visible results')
Request.load(host,'search','账号切换',0)
local old_callback,old_value=cache_done,cache_task()
account='b';old_callback(old_value);account='a'
expect(not host.discovery_loading and host.discovery_state==saved,'offline result crossed accounts')
Request.load(host,'search','新弹窗',0)
owner._shelf_popup={}
finish_cache()
expect(not host.discovery_loading and host.discovery_state==saved,'offline result closed a newer popup')
owner._shelf_popup=nil
Request.load(host,'search','换页',0)
host.shelf_view={_discovery_tab='home'};owner._shelf_closed=true
finish_cache()
expect(not host.discovery_loading and host.discovery_state==saved,'offline result reopened the store after leaving')
host.shelf_view=owner;owner._shelf_closed=nil
Request.load(host,'search',saved.keyword,20,false,false,saved)
local original_generation=saved._cache_view.generation
saved._cache_view.generation='unavailable-generation'
finish_cache()
expect(host.discovery_state==saved and message:find('No saved books',1,true),'paging mixed different cache generations')
saved._cache_view.generation=original_generation
Request.load(host,'search','同一页重绘',0)
host.shelf_view={_discovery_tab='store',_bookstore_state=saved}
owner._shelf_closed=true;owner._discovery_redrawing=true
finish_cache()
expect(host.discovery_state~=saved and not host.discovery_loading,'cover redraw discarded the cache read')
host.discovery_state=nil
host.shelf_view={_discovery_tab='store',_bookstore_restore={}}
local shell=host.shelf_view
Request.load(host,'search','旧书城',0)
host.shelf_view={_discovery_tab='store',_bookstore_restore={}}
shell._shelf_closed=true;shell._discovery_redrawing=true
finish_cache()
expect(not host.discovery_state and not host.discovery_loading,'an old search replaced a newer blank bookstore')

offline=false;host.shelf_view=nil
host.runOnlineTask=function(_self,_label,fn) started=started+1;fn();return true end
later._cache_view={key=later.keyword,generation='saved-generation'}
later.source_revision='new'
host.discovery_state=later
Request.load(host,'search',later.keyword,0,true,false,later)
callback({ok=false,rate_limited=true})
expect(host.discovery_loading and host.discovery_state==later and cache_task,
    'rate-limited pagination did not look for the saved previous batch')
finish_cache()
expect(host.discovery_state.cached and host.discovery_state.cursor==0 and read_query.source_kind=='native',
    'rate-limited pagination did not restore the matching source and batch')

local before_network=started
for _,revision in ipairs({'changed',false}) do
    access_revision=revision;host.discovery_state=later
    Request.load(host,'search',later.keyword,0,true,false,later)
    expect(cache_task and started==before_network and host.discovery_state==later,
        'stale or unavailable search authorization prevented a local batch read')
    finish_cache()
    expect(host.discovery_state.cached and host.discovery_state.cursor==0,
        'stale or unavailable search authorization blocked a saved batch')
end
access_revision='changed';host.discovery_state=later
later._cache_view.generation='replaced-generation'
Request.load(host,'search',later.keyword,0,true,false,later)
finish_cache()
expect(host.discovery_state==later and started==before_network and message:find('access changed',1,true),
    'access change spliced in a replacement cache or hid the failed pagination')

access_revision='new';host.discovery_state=later;later._cache_view.generation='saved-generation'
local stopped=0
host.discovery_worker.cancel=function() stopped=stopped+1 end
Request.load(host,'search',later.keyword,0,true,false,later)
local from_network=callback
offline=true
Request.network_disconnected(host)
expect(stopped==1 and host.discovery_loading and not host.busy_message and cache_task,
    'disconnect did not stop HTTP and start the saved previous batch')
Request.network_disconnected(host)
from_network({ok=true,page={books={},source_kind='native'}})
expect(host.discovery_state==later and host.discovery_loading and stopped==1,
    'a repeated disconnect or late HTTP completion replaced the cache handoff')
finish_cache()
expect(host.discovery_state.cached and host.discovery_state.cursor==0 and not host.discovery_loading,
    'disconnect did not reopen the selected batch')

offline=false;host.discovery_state=later
local scheduled
host.runOnlineTask=function(_self,_label,fn) scheduled=fn;return true end
Request.load(host,'search',later.keyword,20,false,true,later)
local prior_task=task
offline=true;Request.network_disconnected(host);scheduled()
expect(task==prior_task and host.discovery_state==later and not host.discovery_loading
    and message:find('Connect to Wi-Fi to refresh',1,true),'disconnect let a queued refresh start or reset its page')

offline=false
Request.load(host,'search','account changed',0)
account='other';Request.network_disconnected(host);account='a';scheduled()
expect(host.discovery_state==later and not host.discovery_loading and not cache_task,
    'disconnect opened another account cache')

host.settings.settings_file='/synthetic/previous-weread.lua'
host.isNetworkConnected=function() error('protected cache search read the physical link') end
host.runOnlineTask=function() error('protected cache search started an online job') end
local protected_messages=0
host.showWeReadDeviceProtection=function() protected_messages=protected_messages+1 end
Request.load(host,'search','三体',0)
expect(cache_task and not host.busy_message,'protected discovery did not start a local cache job')
finish_cache()
local protected_view=host.discovery_state
expect(protected_view.cached and protected_view._cached_covers_only,'protected discovery did not restore the local batch')
Request.load(host,'search',protected_view.keyword,0,false,true,protected_view)
expect(host.discovery_state==protected_view and not cache_task and protected_messages==1,
    'protected refresh changed the saved page or asked for Wi-Fi')
print('discovery_offline_spec: '..checks..' checks')
