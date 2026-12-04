package.path='./?.lua;'..package.path
local checks=0
local function expect(value,label) checks=checks+1;assert(value,label) end
local queue,warnings={},{}
package.preload['ui/uimanager']=function() return {
    close=function() end,scheduleIn=function(_self,delay,callback) assert(delay>=.1);queue[#queue+1]=callback end,
} end
for _,name in ipairs({'ui/bidi','ui/widget/textviewer','ui/widget/confirmbox','ui/widget/inputdialog',
        'weread.lib.content','weread.lib.book_reviews','weread.ui.book_reviews_view'}) do
    package.preload[name]=function() return {} end
end
package.preload['weread.lib.plugin_util']=function() return {
    tr=function(text) return text end,T=function(text) return text end,log_error=tostring,display_error=tostring,
    file_exists=function() return false end,
} end
package.preload['weread.lib.logger']=function() return {
    warn=function(value) warnings[#warnings+1]=value end,
    scoped=function() return {} end,
} end
local Library=require('weread.ui.library')
local Lifecycle=require('weread.lib.reader_lifecycle')
local function tick() local callback=table.remove(queue,1);assert(callback,'missing poll');callback() end
local function fixture()
    queue,warnings={},{}
    local workers,files,sources={},{},{}
    local link_online,link_checks=true,0
    local busy=false
    local host={shelf_cover_generation=1,isNetworkOnline=function() error('cover loading resolved DNS on the UI thread') end,
        isNetworkLinkAvailable=function() link_checks=link_checks+1;return link_online end}
    for key,value in pairs(Library) do host[key]=value end
    local count,reads,redraws,downloads=0,0,0,0
    local worker_prunes,ui_prunes,in_worker=0,0,false
    local runner={}
    runner.run=function(task)
        for _,worker in pairs(workers) do assert(worker.reaped,'new cover overlapped a retiring child') end
        count=count+1;workers[count]={task=task,kills=0};return count,count+100
    end
    runner.write_all=function(fd,value) workers[fd-100].result=value end
    runner.is_done=function(pid)
        if workers[pid].done then workers[pid].reaped=true;return true end
        return false
    end
    runner.terminate=function(pid)
        local worker=workers[pid];worker.kills=worker.kills+1
        if worker.fail_kill then worker.fail_kill=false;error('synthetic termination failure') end
    end
    runner.read_all=function(fd) reads=reads+1;return workers[fd-100].result end
    host.shelf_cover_subprocess=runner
    local cache={MAX_IMAGE_BYTES=3*1024*1024,pathFor=function(_self,book) return files[book] end,
        sourcePathFor=function(_self,book) return sources[book] end,thumbnailFromCached=function(_self,book)
            if busy then return nil,'busy' end
            if sources[book] then files[book]='/cache/'..book.bookId end
            return files[book]
        end,
        store=function(_self,book) files[book]='/cache/'..book.bookId;return files[book] end,
        prune=function()
            if in_worker then worker_prunes=worker_prunes+1 else ui_prunes=ui_prunes+1 end
        end}
    host.getShelfCoverCache=function() return cache end
    host.client={get_binary=function() downloads=downloads+1;return 'synthetic bitmap' end}
    local function view() return {page=1,page_size=2} end
    local function book(id) return {bookId=id,cover='https://example.invalid/'..id} end
    local first,tail=book('first'),book('tail')
    local options={on_redraw=function() redraws=redraws+1 end}
    local function start(target,items,prepared)
        host.shelf_view=target;host:fetchVisibleShelfCovers(target,items or {first,tail},options,prepared)
        return host.shelf_cover_job
    end
    local function finish(job,success)
        if success then
            in_worker=true
            workers[job.pid].task(job.pid,job.read_fd)
            in_worker=false
        end
        workers[job.pid].done=true;tick()
    end
    return {host=host,workers=workers,files=files,sources=sources,start=start,finish=finish,view=view,first=first,tail=tail,
        set_link=function(value) link_online=value end,
        set_busy=function(value) busy=value end,
        stats=function() return {runs=count,reads=reads,redraws=redraws,downloads=downloads,link_checks=link_checks,
            worker_prunes=worker_prunes,ui_prunes=ui_prunes} end}
end

local cached=fixture();cached.files[cached.first]='/cached/first';cached.files[cached.tail]='/cached/tail'
expect(not cached.start(cached.view()) and cached.stats().link_checks==0,'cached covers checked network state')
local offline=fixture();offline.set_link(false)
expect(not offline.start(offline.view()) and offline.stats().runs==0,'offline covers started network workers')
offline.sources[offline.first]='/cached/full-size'
local conversion=offline.start(offline.view(),{offline.first});expect(conversion,'offline cover conversion did not start')
offline.finish(conversion,true)
expect(offline.stats().downloads==0 and offline.stats().redraws==1,'offline source conversion requested network or missed redraw')
expect(offline.stats().worker_prunes==1 and offline.stats().ui_prunes==0,'offline conversion pruned on the UI thread')

local contended=fixture()
contended.sources[contended.first]='/cached/full-size'
contended.set_busy(true)
contended.finish(assert(contended.start(contended.view(),{contended.first})),true)
expect(contended.stats().downloads==0 and contended.stats().redraws==0 and #warnings==0,
    'a busy cached source triggered a redundant download or failure')
contended.finish(assert(contended.start(contended.view(),{contended.first})),true)
expect(contended.stats().downloads==0 and not contended.host.shelf_cover_job,
    'write contention left a worker in the UI')
contended.set_busy(false)
contended.finish(assert(contended.start(contended.view(),{contended.first})),true)
expect(contended.stats().downloads==0 and contended.stats().redraws==1,
    'the next cover load did not reuse its legacy source')

local f=fixture();local host=f.host;local job=f.start(f.view())
host:closeWeReadUI()
expect(job.cancelled and host.shelf_cover_job==job and job.read_fd~=nil,'closing discarded an unreaped job')
host:closeWeReadUI()
expect(f.workers[job.pid].kills==1 and not host.shelf_cover_pending,'repeated close killed twice or kept queued work')
f.finish(job)

f=fixture();host=f.host;job=f.start(f.view());host:cancelShelfCovers();tick()
expect(f.workers[job.pid].kills==2 and host.shelf_cover_job==job,'live child did not retry a missed cancellation signal')
f.finish(job)
expect(f.stats().reads==1 and not host.shelf_cover_job,'retried cancellation lost its pipe or ownership')
expect(not host.shelf_cover_job and f.stats().reads==1 and f.stats().runs==1,'cancelled child was not reaped/drained once')
expect(f.stats().redraws==0 and #warnings==0,'expected cancellation redrew the page or logged a failure')

f=fixture();host=f.host;job=f.start(f.view());host:cancelShelfCovers()
local next_view=f.view();f.start(next_view,{f.tail})
expect(host.shelf_cover_job==job and host.shelf_cover_pending.view==next_view,'reopen started before old child was reaped')
f.finish(job);local next_job=host.shelf_cover_job
expect(next_job and next_job~=job and f.stats().runs==2,'reopen did not start newest queued page')
f.finish(next_job,true)
expect(f.stats().downloads==1 and f.stats().redraws==1 and f.files[f.tail],'reopened cover did not render through the new batch')

f=fixture();host=f.host;job=f.start(f.view())
f.finish(job,true)
expect(f.stats().worker_prunes==0 and f.stats().redraws==0,'nonfinal cover pruned or redrew the batch early')
host.client.get_binary=function() error('synthetic final download failure') end
f.finish(host.shelf_cover_job,true)
expect(f.stats().worker_prunes==1 and f.stats().ui_prunes==0 and f.stats().redraws==1,
    'failed last download did not prune earlier successful covers in the worker')

f=fixture();host=f.host;job=f.start(f.view())
f.finish(job,true)
f.finish(host.shelf_cover_job)
expect(f.stats().worker_prunes==0 and f.stats().ui_prunes==1 and f.stats().redraws==1,
    'lost last worker receipt skipped the cleanup fallback')

f=fixture();host=f.host;job=f.start(f.view());local second=f.view();f.start(second,{f.tail})
local third=f.view();f.start(third,{f.tail})
expect(job.cancelled and f.workers[job.pid].kills==1 and host.shelf_cover_pending.view==third,'page switch did not keep only latest work')
host:cancelShelfCovers(true)
expect(host.shelf_cover_resume.view==third and not host.shelf_cover_pending,'suspend lost the newest visible page')
host:resumeShelfCovers()
expect(not host.shelf_cover_resume and host.shelf_cover_pending.view==third,'resume bypassed retiring writer or retained replay')
f.finish(job);f.finish(host.shelf_cover_job,true)
expect(f.stats().downloads==1 and f.stats().redraws==1,'resume fetched a stale page or duplicated work')
host:resumeShelfCovers()
expect(f.stats().runs==2,'repeated wake replayed completed covers')

f=fixture();host=f.host;job=f.start(f.view(),{f.first})
local prepared_view=f.view()
f.start(prepared_view,{f.tail},{page=prepared_view.page,page_size=prepared_view.page_size,plan={missing={f.tail},online=true}})
expect(host.shelf_cover_pending and f.stats().runs==1,'prepared cover started alongside a retiring worker')
f.files[f.tail]='/cached/during-cancellation';f.set_link(false);f.finish(job)
expect(f.stats().runs==1 and f.stats().link_checks==1 and not host.shelf_cover_job,
    'queued work reused an outdated cache or link check')

for _,event in ipairs({'closeWeReadUI','onWeReadAccountChanged'}) do
    f=fixture();host=f.host;job=f.start(f.view());host:cancelShelfCovers(true)
    host[event](host);host:resumeShelfCovers();f.finish(job)
    expect(not host.shelf_cover_resume and not host.shelf_cover_job and f.stats().runs==1,event..' left resumable work')
end

f=fixture();local target=f.view();job=f.start(target,{f.first})
f.start(target,{f.first})
expect(f.workers[job.pid].kills==0,'same-page duplicate cancelled useful work')
f.finish(job,true)
expect(f.stats().runs==1 and f.stats().downloads==1,'same-page duplicate spawned another worker')

f=fixture();host=f.host;job=f.start(f.view());f.files[f.first]='/cache/committed-before-close'
host:cancelShelfCovers();f.workers[job.pid].result='ok';f.finish(job)
expect(f.files[f.first] and f.stats().redraws==0 and f.stats().runs==1,'cancel race deleted valid cache or continued stale batch')

f=fixture();host=f.host;job=f.start(f.view());f.workers[job.pid].fail_kill=true
host:cancelShelfCovers()
expect(job.cancelled and not job.termination_requested and host.shelf_cover_job==job,'failed signal discarded ownership')
host:cancelShelfCovers();host:cancelShelfCovers()
expect(f.workers[job.pid].kills==2 and #warnings==1,'failed signal could not retry once or successful signal repeated')
f.finish(job)

f=fixture();host=f.host;job=f.start(f.view(),{f.first});job.started_at=os.time()-31
tick();tick()
expect(f.workers[job.pid].kills==2 and host.shelf_cover_job==job,'timeout stopped retrying or dropped an unreaped child')
f.finish(job)
expect(not host.shelf_cover_job and f.stats().reads==1,'timed-out worker did not drain once')

f=fixture();host=f.host;f.set_link(false)
f.files[f.first]='/cache/already-drawn'
local offline_page=f.view()
expect(not f.start(offline_page) and f.stats().runs==0,'offline page started a network worker')
f.set_link(true);Lifecycle.onNetworkConnected(host)
job=host.shelf_cover_job
expect(job,'network recovery did not schedule the visible missing cover')
Lifecycle.onNetworkConnected(host)
expect(host.shelf_cover_job==job and not host.shelf_cover_pending,'duplicate connection started or queued cover work')
f.finish(job,true)
expect(f.stats().downloads==1 and f.stats().redraws==1 and f.files[f.first]=='/cache/already-drawn',
    'connected page did not fill the missing cover while keeping saved artwork')

f=fixture();host=f.host;job=f.start(f.view())
f.set_link(false);Lifecycle.onNetworkDisconnected(host)
expect(job.cancelled and f.workers[job.pid].kills==1,'disconnect left an online cover worker active')
Lifecycle.onNetworkDisconnected(host)
f.finish(job)
expect(f.stats().runs==1 and f.stats().downloads==0,'disconnection continued the old batch')
local next_page=f.view();f.start(next_page,{f.tail})
f.set_link(true);Lifecycle.onNetworkConnected(host)
f.finish(assert(host.shelf_cover_job),true)
expect(f.files[f.tail] and not f.files[f.first] and f.stats().downloads==1,
    'reconnection requested covers for the replaced page')

f=fixture();host=f.host;job=f.start(f.view(),{f.first})
f.set_link(false);Lifecycle.onNetworkDisconnected(host)
f.set_link(true);Lifecycle.onNetworkConnected(host)
expect(host.shelf_cover_job==job and host.shelf_cover_pending and f.stats().runs==1,
    'fast reconnect overlapped the retiring cover writer')
f.finish(job);f.finish(assert(host.shelf_cover_job),true)
expect(f.stats().runs==2 and f.stats().downloads==1 and f.stats().redraws==1,'queued reconnect did not finish once')

f=fixture();host=f.host;job=f.start(f.view(),{f.first})
f.set_link(false);Lifecycle.onNetworkDisconnected(host)
f.files[f.first]='/cache/committed-before-disconnect'
f.finish(job)
f.set_link(true);Lifecycle.onNetworkConnected(host)
expect(f.stats().runs==1 and f.stats().downloads==0 and f.stats().redraws==1,
    'a cover committed just before disconnection was requested again or left undrawn')

f=fixture();host=f.host;f.set_link(false);f.start(f.view())
host:closeWeReadUI();f.set_link(true);Lifecycle.onNetworkConnected(host)
expect(f.stats().runs==0 and not host.shelf_cover_job,'closed offline shelf requested covers on reconnect')

f=fixture();host=f.host;f.set_link(false)
local stale=f.view();f.start(stale)
stale._finish_current=function() return false end
f.set_link(true);Lifecycle.onNetworkConnected(host)
expect(f.stats().runs==0 and not host.shelf_cover_resume,'outdated account view started cover work after reconnect')

f=fixture();host=f.host;f.set_link(false);f.sources[f.first]='/cache/local-source'
job=f.start(f.view(),{f.first})
Lifecycle.onNetworkDisconnected(host)
expect(not job.cancelled and f.workers[job.pid].kills==0,'disconnection cancelled an offline thumbnail conversion')
f.finish(job,true)
expect(f.stats().downloads==0 and f.files[f.first],'offline conversion did not finish after link loss')

local account_cancelled
local account_ok,account_reason=pcall(Library.onWeReadAccountChanged,{downloader={cancelPrefetch=function(_,reason)
    account_cancelled=reason;error('prefetch-account-reached',0)
end}})
expect(not account_ok and account_reason=='prefetch-account-reached' and account_cancelled=='account_changed',
    'account switch omitted chapter prefetch cancellation')
local suspend_cancelled
local suspend_ok,suspend_reason=pcall(Lifecycle.onSuspend,{downloader={cancelPrefetch=function(_,reason)
    suspend_cancelled=reason;error('prefetch-suspend-reached',0)
end}})
expect(not suspend_ok and suspend_reason=='prefetch-suspend-reached' and suspend_cancelled=='suspended',
    'suspend omitted chapter prefetch cancellation')
for _,event in ipairs({'onReaderReady','onCloseDocument','onSuspend'}) do
    local argument,called
    local ok,reason=pcall(Lifecycle[event],{cancelShelfCovers=function(_self,resume) argument=resume;called=true;error('hook-reached',0) end})
    expect(not ok and reason=='hook-reached' and called and argument==(event=='onSuspend' and true or nil),event..' omitted cover cancellation')
end
local ok,reason=pcall(Lifecycle.onResume,{resumeShelfCovers=function() error('resume-reached',0) end})
expect(not ok and reason=='resume-reached','wake omitted deferred cover work')

f=fixture()
f.host.settings={settings_file='/synthetic/previous-weread.lua'}
local protected_view=f.view()
expect(not f.start(protected_view) and f.stats().link_checks==0 and f.stats().runs==0
    and not f.host.shelf_cover_resume,'protected shelf scheduled a missing cover or checked Wi-Fi')
f.sources[f.first]='/cache/protected-original'
job=assert(f.start(protected_view,{f.first}))
f.finish(job,true)
expect(f.files[f.first] and f.stats().downloads==0 and not f.host.shelf_cover_resume,
    'protected shelf did not reuse an available full-size image locally')
print(('shelf_cover_cancel_spec: %d checks'):format(checks))
