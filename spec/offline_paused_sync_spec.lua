package.path='./?.lua;'..package.path
local UI={tasks={},timers={}}
function UI:nextTick(fn) self.tasks[#self.tasks+1]=fn end
function UI:scheduleIn(delay,fn) self.timers[#self.timers+1]={delay=delay,run=fn} end
function UI:drain() while #self.tasks>0 do table.remove(self.tasks,1)() end end
function UI:show(widget) self.top=widget end
function UI:close(widget) if widget.onCloseWidget then widget:onCloseWidget() end end
function UI:unschedule() end
package.preload['ui/uimanager']=function() return UI end
package.preload['ui/widget/confirmbox']=function() return {new=function(_,value) return value end} end
package.preload['weread.lib.plugin_util']=function() return {tr=function(v) return v end,T=function(v) return v end} end
package.loaded['weread.ui.finish_change']={service=function() return {} end,pending=function() end}
package.loaded['weread.ui.shelf_flag_change']={pending=function() end}
local reading_pending,reading_error
package.loaded['weread.ui.reading_state_change']={pending=function() return reading_pending,reading_error end,
    cancel=function() end,block=function() return false end}
package.loaded['weread.ui.shelf_state']={show=function() end}
local last_finish,last_member,pump_result
package.loaded['weread.lib.finish_queue_sync']={new=function(_,options)
    last_finish={options=options,pumps=0};function last_finish:pump() self.pumps=self.pumps+1;return pump_result end
    function last_finish:cancel() self.job=nil end;return last_finish
end}
package.loaded['weread.lib.membership_queue_sync']={new=function(_,options)
    last_member={options=options,pumps=0};function last_member:pump() self.pumps=self.pumps+1;return pump_result end
    function last_member:cancel() self.job=nil end;return last_member
end}
local Finish=require('weread.ui.finish_offline')
local Member=require('weread.ui.membership_offline')
local Paused=require('weread.ui.offline_paused')
local checks=0;local function expect(v,label) checks=checks+1;assert(v,label) end
local function fixture(kind,claimed)
    UI.tasks={};last_finish,last_member,pump_result=nil,nil,true
    reading_pending,reading_error=nil,nil
    local s={account='one',online=true,entry={book_id='41',id='token',phase=claimed and 'dispatching' or 'queued'}}
    local host={library_db={},client={},shelf_membership={}}
    function host.library_db:accountKey() return s.account end
    function host.library_db:open() end
    function host.library_db:getShelfStatus() return {present=true,book={finishReading=0}} end
    function host:isNetworkConnected() return s.online end
    function host:showInfo() end
    function host.shelf_membership:pending() return nil end
    local store={get=function() return s.entry,s.error end,
        remove=function(_,record) if record~=s.entry then return false end;s.entry=nil;return true end}
    local sync={job={entry=s.entry,claim=claimed and s.entry or nil},cancel=function(self) self.job=nil end}
    if kind=='finish' then
        host._finish_offline_queue=store;host._finish_offline_sync=sync;host._finish_offline_account='one'
    else
        host._membership_offline_queue=store;host._membership_offline_sync=sync;host._membership_offline_account='one'
    end
    return host,s
end
local function queue_check(kind)
    local host,s=fixture(kind)
    host._finish_offline_sync,host._membership_offline_sync=nil,nil
    UI.timers={}
    s.reads=0;s.epoch=1;s.queued=true
    host.settings={get_auth_scope=function() return {vid=s.account,epoch=s.epoch} end,
        auth_scope_matches=function(_,scope) return scope.vid==s.account and scope.epoch==s.epoch end}
    function host.library_db:queuedOfflineShelfChanges()
        s.reads=s.reads+1
        if s.failure then return false,false,s.failure end
        return s.queued and kind=='finish',s.queued and kind=='membership'
    end
    return host,s
end
for _,kind in ipairs({'finish','membership'}) do
    local host,s=queue_check(kind)
    host._finish_offline_dialog={}
    Paused.check_queues(host);Paused.check_queues(host);Paused.wake(host);UI:drain()
    expect(s.reads==1 and not last_finish and not last_member,'first reconnect did not wait for the dialog')
    host._finish_offline_dialog=nil
    Paused.wake(host);Paused.wake(host);UI:drain()
    local active=kind=='finish' and last_finish or last_member
    expect(s.reads==2 and active and active.pumps==1 and not host._offline_queue_check,'dialog close lost or repeated the reconnect')
end
for _,change in ipairs({'account','authorization','removed','disconnected','cancelled'}) do
    local host,s=queue_check('finish')
    host._shelf_membership_ui={};Paused.check_queues(host)
    host._shelf_membership_ui=nil;Paused.wake(host)
    if change=='account' then s.account='other'
    elseif change=='authorization' then s.epoch=2
    elseif change=='removed' then s.queued=false
    elseif change=='disconnected' then s.online=false
    else Paused.cancel_queue_check(host) end
    UI:drain()
    expect(s.reads==(change=='removed' and 2 or 1) and not last_finish and not host._offline_queue_check,
        'stale deferred reconnect started a queue: '..change)
end
do
    local host,s=queue_check('membership');s.failure='busy'
    Paused.check_queues(host);Paused.check_queues(host)
    expect(s.reads==1 and #UI.timers==1 and UI.timers[1].delay==.25 and not last_member,'locked read did not yield')
    UI.timers[1].run()
    expect(s.reads==2 and #UI.timers==2 and UI.timers[2].delay==1 and not last_member,'locked read retry was not bounded')
    s.failure=nil;UI.timers[2].run()
    expect(s.reads==3 and last_member and last_member.pumps==1 and not host._offline_queue_check,'unlock did not resume the queue')
    for _,kind in ipairs({'finish','membership'}) do
        host,s=queue_check(kind);s.failure='busy'
        Paused.check_queues(host);UI.timers[1].run();UI.timers[2].run()
        expect(s.reads==3 and #UI.timers==3 and UI.timers[3].delay==4 and not last_finish and not last_member,
            'a lock past the early retries lost the reconnect: '..kind)
        s.failure=nil;UI.timers[3].run();UI.timers[3].run()
        local active=kind=='finish' and last_finish or last_member
        expect(s.reads==4 and active and active.pumps==1 and not host._offline_queue_check,
            'late unlock did not resume exactly once: '..kind)
    end
    host,s=queue_check('membership');s.failure='busy'
    Paused.check_queues(host);UI.timers[1].run();UI.timers[2].run();UI.timers[3].run()
    expect(s.reads==4 and #UI.timers==3 and not last_member and not host._offline_queue_check,'persistent lock kept polling')
    host,s=queue_check('finish');s.failure='storage'
    Paused.check_queues(host)
    expect(s.reads==1 and #UI.timers==0 and not last_finish and not host._offline_queue_check,'failed read was retried as a lock')
end
for _,change in ipairs({'account','authorization','library','disconnected','suspended','cancelled'}) do
    local host,s=queue_check('membership');s.failure='busy'
    Paused.check_queues(host);UI.timers[1].run();UI.timers[2].run()
    s.failure=nil
    if change=='account' then s.account='other'
    elseif change=='authorization' then s.epoch=2
    elseif change=='library' then host.library_db={}
    elseif change=='disconnected' then s.online=false
    elseif change=='suspended' then host._weread_suspended=true
    else Paused.cancel_queue_check(host) end
    UI.timers[3].run()
    expect(s.reads==3 and not last_finish and not last_member and not host._offline_queue_check,
        'stale lock retry read or dispatched a queue: '..change)
end
do
    local host=fixture('finish');host._finish_offline_sync=nil
    expect(Finish.can_resume_paused(host,'one') and Member.can_resume_paused(host,'one'),'baseline queue unexpectedly blocked')
    reading_pending={phase='pending'}
    expect(not Finish.can_resume_paused(host,'one') and not Member.can_resume_paused(host,'one'),'pending started status allowed offline write')
    reading_pending=nil;reading_error='storage'
    expect(not Finish.can_resume_paused(host,'one') and not Member.can_resume_paused(host,'one'),'unreadable started journal allowed offline write')
    reading_error=nil;host._reading_state_change_ui={}
    expect(not Finish.can_resume_paused(host,'one') and not Member.can_resume_paused(host,'one'),'active started change allowed offline write')
end
for _,kind in ipairs({'finish','membership'}) do
    local module=kind=='finish' and Finish or Member
    local host=fixture(kind)
    module.cancel_sync(host,true)
    expect(module.open(host,'41'),'dialog did not open: '..kind)
    UI:drain();expect(not last_finish and not last_member,'request resumed with dialog open: '..kind)
    UI.top.cancel_callback();UI:drain()
    local active=kind=='finish' and last_finish or last_member
    expect(active and active.pumps==1,'paused read did not resume after closing: '..kind)
    UI:drain();expect(active.pumps==1,'paused read resumed more than once: '..kind)
    for _,change in ipairs({'account','token','dispatching','storage','cancel'}) do
        local s;host,s=fixture(kind);module.cancel_sync(host,true);expect(module.open(host,'41'),'guard dialog did not open')
        UI:drain()
        if change=='account' then s.account='two'
        elseif change=='token' then s.entry.id='new'
        elseif change=='dispatching' then s.entry.phase='dispatching'
        elseif change=='storage' then s.error='storage'
        else module.cancel_sync(host) end
        UI.top.cancel_callback();UI:drain()
        expect(not last_finish and not last_member,'unsafe paused read resumed: '..kind..' '..change)
    end
    host=fixture(kind,true);module.cancel_sync(host,true);UI:drain()
    expect(not last_finish and not last_member,'possibly sent write resumed: '..kind)
    host=fixture(kind)
    local sync=kind=='finish' and host._finish_offline_sync or host._membership_offline_sync
    sync.job.claim={};module.cancel_sync(host,true);UI:drain()
    expect(not last_finish and not last_member,'claim was treated as an unsent read: '..kind)
    host=fixture(kind);module.cancel_sync(host,true);expect(module.open(host,'41'),'removal dialog did not open')
    UI:drain();UI.top.ok_callback();UI:drain()
    expect(not last_finish and not last_member,'removed offline intent was resumed: '..kind)
    host=fixture(kind);module.cancel_sync(host,true);UI:drain()
    local resumed=kind=='finish' and last_finish or last_member
    expect(resumed and resumed.pumps==1,'early exit did not resume cancelled preparation: '..kind)
    host=fixture(kind);pump_result=false;module.cancel_sync(host,true);UI:drain()
    resumed=kind=='finish' and last_finish or last_member
    require('weread.ui.offline_paused').wake(host);UI:drain()
    expect(resumed and resumed.pumps==1,'failed preparation was retried repeatedly: '..kind)
end
local host=fixture('finish');host._finish_offline_retry={timer=function() end}
Finish.cancel_sync(host,true);UI:drain()
expect(not last_finish,'interrupted preparation bypassed a pending backoff')
host._finish_offline_retry.timer=nil;require('weread.ui.offline_paused').wake(host);UI:drain()
expect(last_finish and last_finish.pumps==1,'preparation did not resume after backoff')
for _,kind in ipairs({'finish','membership'}) do
    local module=kind=='finish' and Finish or Member
    host=fixture(kind);module.cancel_sync(host)
    host._weread_suspended=true
    expect(not module.pump(host),'sleeping reconnect started '..kind..' sync')
    expect(not module.can_resume_paused(host,'one'),'sleeping dialog callback resumed '..kind..' sync')
    expect(not last_finish and not last_member,'sleeping queue reached network service: '..kind)
    host._weread_suspended=nil
    expect(module.pump(host),'wake did not resume '..kind..' sync')
    local active=kind=='finish' and last_finish or last_member
    expect(active and active.pumps==1 and active.options.allowed(),'wake failed queue scope check: '..kind)
    host._weread_suspended=true
    expect(not active.options.allowed(),'sleep did not invalidate in-flight permission: '..kind)
end
for _,kind in ipairs({'finish','membership'}) do
    local module=kind=='finish' and Finish or Member
    local protected,s=queue_check(kind)
    protected.settings.settings_file='/synthetic/weread.lua'
    function protected:isNetworkConnected() error('protected queue checked Wi-Fi') end
    Paused.check_queues(protected)
    expect(not module.pump(protected,true) and not module.can_resume_paused(protected,'one'),
        'protected queue admitted a forced or paused retry: '..kind)
    expect(s.reads==0 and s.entry.phase=='queued' and not last_finish and not last_member,
        'protected queue touched the pending record or started a preview: '..kind)
end
print('offline_paused_sync_spec: '..checks..' checks')
