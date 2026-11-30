package.path='./?.lua;'..package.path
local scheduled_notice
package.preload['ui/uimanager']=function() return {
    scheduleIn=function(_,_,notice) scheduled_notice=notice end,
    unschedule=function(_,notice) if scheduled_notice==notice then scheduled_notice=nil end end,
} end
package.preload['weread.lib.plugin_util']=function() return {tr=function(text) return text end} end
local Catalog=require('weread.lib.category_catalog')
local UI=require('weread.ui.category_catalog')
local source={data={{CategoryId='100',title='Literature'}}}
local checks=0
local function expect(value,message) checks=checks+1;assert(value,message) end
local function fixture()
    local state={account=nil,jobs={},notices={},writes=0,reads=0,cancels=0,online=true}
    local host={settings={get=function(_self,_key,default) return default end},client={get_store_categories=function() return source end},
        library_db={accountKey=function() return state.account end},
        isNetworkConnected=function() return state.online end,
        isNetworkOnline=function() error('category directory requested DNS on the UI thread') end,
        runOnlineTask=function(_self,_label,callback,_delay,options)
            assert(options.link_only and options.silent_offline)
            state.scheduled=callback;return not state.offline_schedule
        end,
        showBusy=function(self,_label,cancel) self.busy_message={};state.dismiss=cancel end,
        closeBusy=function(self) self.busy_message=nil end,
        showInfo=function(_self,text) state.notices[#state.notices+1]=text end,
        showTransientInfo=function(_self,text) state.notices[#state.notices+1]=text end,
        showDiscoveryCategoryPicker=function(_self,value) state.shown=value end,
        category_catalog_store={read=function()
            assert(state.in_worker,'public category cache read on the interface')
            state.reads=state.reads+1;return state.saved
        end,
            write=function(_self,value) state.writes=state.writes+1;if state.write_error then error('private storage path') end
                if state.write_failed then return false end;state.saved=value;return true end},
        category_catalog_worker={start=function(_self,task,callback)
            if state.start_error then error('private spawn failure') end
            if state.start_failed then return false end
            state.jobs[#state.jobs+1]={task=task,callback=callback};return true
        end,cancel=function() state.cancels=state.cancels+1 end}}
    local function deliver(index,result)
        local job=state.jobs[index or #state.jobs]
        if not result then
            state.in_worker=true;result=job.task();state.in_worker=nil
        end
        job.callback(result)
    end
    local function start(refresh)
        local first=#state.jobs+1
        local started=UI.open(host,refresh)
        if state.jobs[first] then deliver(first) end
        return started
    end
    return host,state,deliver,start
end
local host,state,deliver,start=fixture()
local _
expect(UI.open(host) and host.discovery_loading and #state.jobs==1 and state.reads==0 and not host.busy_message,
    'public load blocked on cache or showed a busy dialog before waiting')
deliver()
state.scheduled();expect(#state.jobs==2 and not state.shown,'network ran before worker boundary')
deliver();expect(state.shown and state.saved and state.writes==1 and not host.busy_message and not host.discovery_loading,'success did not save/show/clean up')
state.shown=nil;host.discovery_categories=nil;state.online=false
expect(start() and state.shown.categories[1].id=='100' and #state.jobs==3 and not scheduled_notice,
    'offline reopen did not use persisted public cache')
local validate=Catalog.validate
Catalog.validate=function() error('a warm validated hierarchy was revalidated') end
expect(UI.open(host) and #state.jobs==3,'a warm validated hierarchy was reloaded')
Catalog.validate=validate
expect(not UI.open(host,true) and #state.notices==1 and state.shown,'offline refresh dropped saved choices')
host.discovery_categories={invalid=true};state.shown=nil
expect(start() and state.shown.categories[1].id=='100','invalid in-memory cache prevented valid persisted fallback')
for _,change in ipairs({'account','epoch','session','deadline'}) do
    host,state,deliver,start=fixture();start();state.scheduled()
    if change=='account' then state.account='other'
    elseif change=='epoch' then host.discovery_epoch=1
    elseif change=='session' then host._reader_session_gen=1
    else host.category_catalog_request.started=os.time()-121 end
    deliver()
    expect(not state.shown and state.writes==0 and not host.busy_message and #state.notices==0,change..' accepted stale result')
end
host,state,_,start=fixture();start();host.discovery_epoch=1;state.scheduled()
expect(#state.jobs==1 and not host.discovery_loading,'closed view still launched network worker')
host,state,deliver,start=fixture();start();state.scheduled()
local retired=#state.jobs;local old_dismiss=state.dismiss;old_dismiss()
start();state.scheduled();local busy=host.busy_message;old_dismiss();deliver(retired)
expect(host.category_catalog_request and host.busy_message==busy and state.writes==0,'old cancel/result canceled replacement')
deliver();expect(state.writes==1 and state.shown~=nil,'replacement load did not complete')
for _,failure in ipairs({'start_failed','start_error'}) do
    host,state,_,start=fixture();start();state[failure]=true;state.scheduled()
    expect(not host.discovery_loading and not host.busy_message and #state.notices==1,failure..' leaked lock/dialog')
    expect(not state.notices[1]:find('private',1,true),failure..' exposed exception')
end
for _,failure in ipairs({'write_failed','write_error'}) do
    _,state,deliver,start=fixture();state[failure]=true;start();state.scheduled();deliver()
    expect(state.shown~=nil and not state.saved and #state.notices==1,failure..' discarded usable current list or claimed offline save')
end
_,state,deliver,start=fixture();state.saved=Catalog.project(source)
local saved=state.saved;start(true);state.scheduled();deliver(nil,{ok=true,catalog={}})
expect(state.saved==saved and state.writes==0 and state.shown.categories[1].id=='100' and #state.notices==1,'invalid refresh replaced persisted cache or lost choices')
_,state,_,start=fixture();state.online=false
expect(start() and not state.shown and not state.scheduled and #state.notices==1,'guest offline state launched or invented categories')
_,state,_,start=fixture();state.offline_schedule=true
expect(start() and not host.discovery_loading and not host.busy_message,'failed schedule retained loading state')
state.saved=Catalog.project(source)
expect(start(true) and state.shown and #state.jobs==2 and not host.busy_message,
    'link loss before scheduling did not restore saved categories')
host,state,_,start=fixture();start();state.scheduled();host.discovery_request_context={};UI.cancel(host)
expect(host.discovery_loading,'category cancellation cleared another bookstore request lock')
host,state,deliver=fixture();state.saved=Catalog.project(source);state.online=false
expect(UI.open(host) and scheduled_notice and not host.busy_message,'slow cache did not defer notice')
scheduled_notice();expect(host.busy_message and state.dismiss,'slow cache did not offer cancellation')
state.dismiss();deliver()
expect(not state.shown and not host.discovery_loading and not scheduled_notice,'cancelled cached directory reopened')
expect(UI.open(host));host.shelf_view={};deliver()
expect(not state.shown and not host.discovery_loading,'cached directory reopened after navigation')
local owner={_discovery_tab='store'}
host.shelf_view=owner
expect(UI.open(host))
owner._shelf_closed=true;owner._discovery_redrawing=true
host.shelf_view={_discovery_tab='store'}
deliver()
expect(state.shown and not host.discovery_loading,'category load was discarded by a redraw of its own page')
host,state,deliver=fixture();state.saved=Catalog.project(source)
expect(UI.open(host,true))
UI.network_disconnected(host)
expect(host.discovery_loading and #state.jobs==1,'disconnect cancelled the local directory read')
deliver();state.scheduled()
local delayed=state.jobs[#state.jobs]
state.online=false;UI.network_disconnected(host)
expect(state.shown==state.saved and not host.discovery_loading and not host.busy_message
    and #state.notices==1 and state.notices[1]:find('Showing saved',1,true),'disconnect did not restore the saved directory')
delayed.callback(delayed.task())
expect(state.writes==0 and #state.notices==1,'late HTTP result replaced saved categories')
print('PASS: public category UI ('..checks..' checks)')
