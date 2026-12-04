-- Confirmation lifetime, reader/download exclusion and cooperative cancellation.
package.path='./?.lua;'..package.path
local scheduled,shown,removed,patches,released={},nil,0,0,0
local changed,fail_step,patched_path=false,false
local delay_preview,clock,slow_root,changed_root=false,0
local root='/cache/900001'
local full=root..'/full.epub'
local metadata={mode='directory',dev=1,ino=1}
package.preload['libs/libkoreader-lfs']=function() return {symlinkattributes=function() return metadata end} end
package.preload['weread.lib.content']=function() return {book_resolved_dir=function(_settings,_id,book) return book.cache_dir end} end
package.preload['weread.lib.book_store']=function() return {clear_downloads=function(_settings,_id,_index,_expected,path)
    patches=patches+1;patched_path=path;return true
end} end
package.preload['weread.lib.plugin_util']=function() return {
    tr=function(value) return value end,T=function(value) return value end,file_exists=function() return true end,
} end
package.preload['ui/time']=function() return {monotonic=function() return clock end,to_s=function(value) return value end} end
package.preload['ui/uimanager']=function() return {
    show=function(_self,widget) shown=widget end,
    close=function(_self,widget) if widget.onCloseWidget then widget:onCloseWidget() end end,
    scheduleIn=function(_self,delay,callback) assert(delay>=.02);scheduled[#scheduled+1]=callback end,
    unschedule=function(_self,callback)
        for i=#scheduled,1,-1 do if scheduled[i]==callback then table.remove(scheduled,i) end end
    end,
} end
package.preload['ui/widget/confirmbox']=function() return {new=function(_self,options) return options end} end
local function scan(folder,_id,path,chapter)
    local files=(path==full or path==root..'/chapter.epub' and chapter=='2') and 1 or path and 0 or 70
    return {root=folder,files=files,bytes=files,metadata='fixture',owner=metadata,selected_path=path}
end
package.preload['weread.lib.book_cache_cleanup']=function() return {
    scan=scan,
    fingerprint=function(plan) return string.rep((changed or plan.root==changed_root) and 'b' or 'a',64) end,
    acquire=function(folder,id,path,chapter,checkpoint)
        local lease={owns=function() return true end,release=function() released=released+1 end}
        if folder==slow_root then
            local ok=pcall(function()
                for _=1,48 do clock=clock+.002;checkpoint() end
            end)
            if not ok then lease:release();return end
        end
        return lease,scan(folder,id,path,chapter)
    end,
    step=function(job,limit)
        if fail_step then return false end
        local amount=math.min(limit,job.plan.files-job.files);removed=removed+amount;job.files=job.files+amount
        return true,job.files==job.plan.files and 'done' or 'continue'
    end,
} end
package.preload['weread.lib.memory_worker']=function() return {new=function()
    return {
        start=function(self,task,done)
            self.deliver=function()
                local ok,result=pcall(task)
                done(ok and result or nil)
            end
            if not delay_preview then self.deliver() end
            return true
        end,
        cancel=function(self) self.cancelled=true end,
    }
end} end
local Model=require('weread.ui.book_cache_cleanup')
local checks=0
local function expect(value,message) checks=checks+1;assert(value,message) end
local function tick() table.remove(scheduled,1)() end
local function drain() while #scheduled>0 do tick() end end
local function fixture()
    scheduled={};shown=nil;removed=0;patches=0;released=0;changed=false;fail_step=false
    delay_preview,clock,slow_root,changed_root=false,0,nil,nil
    patched_path=nil
    package.loaded['apps/reader/readerui']=nil
    local books={['900001']={book_id='900001',cache_dir=root}}
    local host={ui={},settings={cache_dir='/cache'},info={},done=0,refreshes=0}
    function host.settings:get(key,fallback) return key=='books' and books or fallback end
    function host.settings:get_auth_scope() return {vid='900000',epoch=1} end
    function host.settings:auth_scope_matches() return not host.auth_changed end
    function host:clearBookAnnotationData() self.annotation_cleared=true;return true end
    function host:showBusy(_text,cancel) self.busy_message={};self.stop=cancel end
    function host:closeBusy() self.busy_message=nil end
    function host:showInfo(text) self.info[#self.info+1]=text end
    function host:showTransientInfo(text) self.info[#self.info+1]=text end
    function host:refreshCacheManagement(text) self.info[#self.info+1]=text end
    function host:refreshShelfCacheIndicators() self.refreshes=self.refreshes+1 end
    return host,books
end
local host=fixture();expect(Model.show(host,{'900001'},'Synthetic cache',function() host.done=host.done+1 end),'preview failed')
expect(removed==0 and released==0 and shown.text:find('Reading positions',1,true),'preview mutated content or omitted record retention')
shown.cancel_callback();expect(not host.book_cache_cleanup_job and removed==0,'cancelled confirmation removed content')
host=fixture();delay_preview=true
expect(Model.show(host,{'900001'}) and not shown and not host.busy_message,'preview waited on the interface')
local preview=assert(host.book_cache_cleanup_job.worker)
table.remove(scheduled,1)();expect(host.busy_message and host.stop,'slow preview could not be cancelled')
host.stop();preview.deliver()
expect(preview.cancelled and not shown and not host.book_cache_cleanup_job and removed==0,
    'a cancelled preview reopened confirmation')
host=fixture();delay_preview=true;Model.show(host,{'900001'})
preview=assert(host.book_cache_cleanup_job.worker)
host.discovery_epoch=1;preview.deliver()
expect(not shown and not host.book_cache_cleanup_job and #host.info==0,'a stale preview produced a dialog')
host=fixture();Model.show(host,{'900001'});local old=shown;old:onCloseWidget();old.ok_callback()
expect(removed==0 and not host.book_cache_cleanup_job,'closed dialog could still apply')
for _,change in ipairs({'account','epoch','session','view','document','global_reader','root','active','queued','scheduled'}) do
    local books;host,books=fixture();expect(Model.show(host,{'900001'}),'preview unavailable')
    if change=='account' then host.auth_changed=true
    elseif change=='epoch' then host.discovery_epoch=1
    elseif change=='session' then host._reader_session_gen=1
    elseif change=='view' then host._book_detail_view={}
    elseif change=='document' then host.ui.document={file='/unrelated/book.epub'}
    elseif change=='global_reader' then package.loaded['apps/reader/readerui']={instance={document={file=root..'/full.epub'}}}
    elseif change=='root' then books['900001'].cache_dir='/new/900001'
    else
        local job={book={book_id='900001'}}
        host.downloader=change=='active' and {_active_job=job} or change=='queued' and {_pending_start=job} or {_scheduled_start={pending=job}}
    end
    shown.ok_callback();drain();expect(removed==0 and not host.book_cache_cleanup_job,'stale confirmation applied: '..change)
end
host=fixture();host.ui.document={file=root..'/full.epub'}
expect(not Model.show(host,{'900001'}) and removed==0,'open document accepted for cleanup')
host=fixture();Model.show(host,{'900001'});changed=true;shown.ok_callback();drain()
expect(released==1 and removed==0 and not host.book_cache_cleanup_job,'changed preview held lease or deleted new cache')
local books;host,books=fixture()
books['900002']={book_id='900002',cache_dir='/cache/900002'}
Model.show(host,{'900001','900002'});slow_root=books['900002'].cache_dir
shown.ok_callback();tick()
expect(host.book_cache_cleanup_job.validation and removed==0 and released==0 and #scheduled==1,
    'slow validation did not yield with the first book leased and no removal')
host.stop()
expect(removed==0 and released==2 and #scheduled==0 and not host.book_cache_cleanup_job and #host.info==0,
    'cancelled validation leaked a lease or started removal')
host,books=fixture();books['900002']={book_id='900002',cache_dir='/cache/900002'}
Model.show(host,{'900001','900002'});slow_root=books['900002'].cache_dir
shown.ok_callback();tick();changed_root=slow_root;drain()
expect(removed==0 and released==2 and not host.book_cache_cleanup_job,'late validation mismatch removed a previously verified book')
host=fixture();Model.show(host,{'900001'},nil,function() host.done=host.done+1 end);shown.ok_callback()
expect(#scheduled==1 and removed==0,'confirmation blocked instead of scheduling')
tick();expect(removed==0 and #scheduled==1,'validation deleted before the next scheduled step')
tick();expect(removed==32 and #scheduled==1,'first chunk did not yield')
local late=scheduled[1]
host.stop();expect(removed==32 and patches==1 and released==1 and not host.annotation_cleared,'cancellation erased annotations or lost metadata reconciliation')
expect(#scheduled==0,'cancelled deletion left a callback queued');late()
expect(removed==32 and host.done==0,'cancelled scheduled chunk continued')
host=fixture();Model.show(host,{'900001'},nil,function() host.done=host.done+1 end);shown.ok_callback()
while #scheduled>0 do table.remove(scheduled,1)() end
expect(removed==70 and released==1 and patches==1 and host.done==1 and host.annotation_cleared,'completed cleanup failed to reconcile or signal success')
host=fixture();Model.show(host,{'900001'});shown.ok_callback();fail_step=true;drain()
expect(released==1 and removed==0 and not host.book_cache_cleanup_job and not host.annotation_cleared,'deletion failure leaked lease or claimed success')
host=fixture();Model.show(host,{'900001'});shown.ok_callback();tick();tick();host.discovery_epoch=1
drain();expect(removed==32 and released==1 and patches==1 and #host.info==0,'context change continued deletion or showed stale result')
host=fixture();Model.show(host,{'900001'});shown.ok_callback();Model.cancel(host)
expect(released==0 and removed==0 and not host.book_cache_cleanup_job and not host.busy_message and #scheduled==0,
    'leaving UI before validation acquired a lease or leaked a cleanup task')
local generation,clears='first',0
package.loaded['weread.lib.translation_resume']={new=function() return {
    tokens=function() return {['900001']={book_id='900001',generation=generation}} end,
    clear=function(_self,token) clears=clears+1;return token.generation==generation end,
} end}
host=fixture();host.client={};host.library_db={accountKey=function() return 'account' end,open=function() end}
Model.show(host,{'900001'});expect(shown.text:find('Interrupted translation',1,true),'preview omitted pending translated chapters')
shown.ok_callback();tick();tick();host.stop()
expect(clears==0,'cancelled cleanup removed resumable chapters')
host=fixture();host.client={};host.library_db={accountKey=function() return 'account' end,open=function() end}
Model.show(host,{'900001'});shown.ok_callback();while #scheduled>0 do table.remove(scheduled,1)() end
expect(clears==1,'completed cleanup kept the selected translation checkpoint')
host=fixture();host.client={};host.library_db={accountKey=function() return 'account' end,open=function() end}
Model.show(host,{'900001'});shown.ok_callback();generation='replacement'
while #scheduled>0 do table.remove(scheduled,1)() end
expect(clears==2 and host.info[#host.info]:find('stopped',1,true),'changed checkpoint was removed or cleanup claimed success')
host=fixture();host.library_db={accountKey=function() return 'account' end,open=function() end}
expect(Model.show(host,{'900001'},'Synthetic cache',nil,{path=full..'.missing'}) and not shown
    and not host.book_cache_cleanup_job and removed==0,
    'missing copy offered a deletion confirmation')
expect(Model.show(host,{'900001'},'Synthetic cache',function() host.done=host.done+1 end,{path=full}),
    'verified full copy did not offer a deletion confirmation')
expect(shown.text:find('Downloaded chapters',1,true) and not shown.text:find('Interrupted translation',1,true),
    'selective confirmation described full cleanup')
shown.ok_callback();while #scheduled>0 do table.remove(scheduled,1)() end
expect(removed==1 and released==1 and patches==1 and patched_path==full and host.done==1
    and not host.annotation_cleared and clears==2 and host.info[#host.info]=='Full-book copy removed',
    'selective cleanup lost its removal path or cleared notes or translations')
local chapter={path=root..'/chapter.epub',chapter_uid='2'}
host=fixture();host._saved_chapter_menu={}
expect(not Model.show(host,{'900001'},'Synthetic chapter',nil,{chapter_uid='2'}) and not shown,
    'chapter cleanup with no path offered to clear the whole book')
expect(Model.show(host,{'900001'},'Synthetic chapter',nil,chapter),'chapter preview did not open')
expect(shown.text:find('Other downloads',1,true),'chapter confirmation omitted retained content')
host._saved_chapter_menu={};shown.ok_callback();drain()
expect(removed==0 and not host.book_cache_cleanup_job,'replacement picker could confirm an old removal')
host=fixture();host._saved_chapter_menu={}
Model.show(host,{'900001'},'Synthetic chapter',function() host.done=host.done+1 end,chapter)
shown.ok_callback();drain()
expect(removed==1 and patches==1 and patched_path==chapter.path and host.done==1
    and not host.annotation_cleared and host.info[#host.info]=='Chapter copy removed',
    'chapter cleanup lost the selected path or cleared other content')
print(('book_cache_cleanup_ui_spec: %d checks'):format(checks))
