-- Isolated ReaderUI processes share only their local test profile.
require('jit').off();require('ffi').log=function() end;require('setupkoenv')
local owner_test=os.getenv('WEREAD_DIRECT_OWNER_TMPFS')=='1'
assert(os.getenv('WEREAD_SYNTHETIC')=='1' or owner_test)
local home=assert(os.getenv('KO_HOME'));local plugin=home..'/plugins/weread.koplugin'
if owner_test then assert(home:match('^/dev/shm/')) end
package.path=plugin..'/?.lua;'..package.path
assert(dofile(assert(arg[1])..'/spec/koreader/offline_network_guard.lua')())
local json=require('json');local input=json.decode(assert(io.stdin:read('*a')))
G_reader_settings=require('luasettings'):open(home..'/settings.reader.lua');G_defaults=require('luadefaults'):open()
G_reader_settings:saveSetting('extra_plugin_paths',{home..'/plugins'})
local Device=require('device');require('document/canvascontext'):init(Device)
local Settings=require('weread.lib.settings');local settings=Settings:new()
if not owner_test then
    settings:set('account',{user_vid='12345678',name='Synthetic',login_method='qr'})
    settings:set('cookies',{wr_vid='12345678',wr_skey='synthetic'})
else
    local scope=settings:get_auth_scope()
    assert(scope and scope.vid==input.vid and settings:auth_scope_matches(scope))
end
local crash_reopen=input.stage=='crash_reopen'
local crash_checkpoint=input.stage=='crash_checkpoint'
local checkpoint_file=input.stage=='checkpoint_file_before' or input.stage=='checkpoint_file_flush'
local backup_mode=type(input.backup_mode)=='string' and input.backup_mode
local wake_backup=backup_mode=='wake'
local keep_older_on_close=input.stage=='keep_older_on_close'
assert(not owner_test or not (crash_checkpoint or crash_reopen or checkpoint_file))
if crash_checkpoint and backup_mode or checkpoint_file then
    settings:set('books',{['42']={book_id='42',title='Synthetic book',author='Fixture'}})
end
local manual=input.stage=='manual_offline' or input.stage=='manual_restore' or input.stage=='manual_discard' or crash_reopen
    or input.stage=='manual_conflict' or input.stage=='conflict_cancel_close' or input.stage=='reopen_replace' or keep_older_on_close
local reconnect_busy=input.stage=='reconnect_busy'
assert(not owner_test or not reconnect_busy)
local sync=settings:get('sync',{});sync.pull_on_open=not manual;sync.upload_on_close=false;sync.upload_interval_minutes=0
settings:set('sync',sync);settings:flush()
local Common=require('weread.ui.common')
local link_available=false
Common.isNetworkConnected=function()
    return link_available or input.stage~='save' and not manual and not crash_checkpoint and not reconnect_busy
        and not checkpoint_file
end
Common.isNetworkOnline=Common.isNetworkConnected
local loader=require('pluginloader');loader.enabled_plugins,loader.disabled_plugins,loader.loaded_plugins={},{},{}
for _,entry in ipairs(loader:_discover()) do if entry.name=='weread' then loader:_load{entry} end end
assert(#loader.enabled_plugins==1)
package.path=plugin..'/?.lua;'..package.path
local UI=require('ui/uimanager');local socket=require('socket');local Reader=require('apps/reader/readerui')
local function pump(predicate)
    local deadline=socket.gettime()+90
    while not predicate() do
        assert(socket.gettime()<deadline,'native offline reminder timed out: '..input.stage)
        UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
    end
end
Reader:showReader(assert(input.first or input.path))
pump(function()
    local reader=Reader.instance;local host=reader and reader.weread
    return host and host._native_direct_reconnect and host._native_direct_reconnect.entry
end)
local reader=Reader.instance;local host=reader.weread;local owner=host._native_direct_reconnect
local store=require('weread.lib.native_direct_pending');local scope=host.settings:get_auth_scope()
local function read() return store.read(host.library_db,host.settings,scope,owner.entry,function() return true end) end
local function estimate()
    local _,values=host.library_db:getShelfProgress({owner.entry.book_id},true)
    return values and values[owner.entry.book_id]
end
if checkpoint_file then
    local Context=require('weread.lib.source_context')
    local Reconnect=require('weread.ui.native_direct_reconnect')
    local function point() return assert(Context.location(reader.document,'page')).xpointer end
    local function turn(page) reader.rolling:onGotoPage(page);host:onPageUpdate() end
    local function backup() return assert(Settings:new():get_book('42').native_home_resume).xpointer end
    local function disk_pointer()
        return require('docsettings'):open(reader.document.file):readSetting('last_xpointer')
    end
    pump(function() return owner.reminder_loaded end)
    assert(reader.document:getPageCount()>=4 and not read())
    local schedule=UI.scheduleIn
    UI.scheduleIn=function(instance,delay,task,...)
        if task==owner.autosave_task then assert(delay==60 or delay==15);delay=.1 end
        return schedule(instance,delay,task,...)
    end
    turn(2)
    local anchor=point()
    pump(function() return owner.record~=nil end)
    assert(read().xpointer==anchor and backup()==anchor and disk_pointer()==anchor,
        'normal autosave did not save the first verified page')
    turn(4);assert(point()~=anchor and owner.autosave_task)
    local path=reader.document.file
    local original=path..'.original'
    local function replace()
        assert(os.rename(path,original))
        local file=assert(io.open(original,'rb'));local bytes=assert(file:read('*a'));assert(file:close())
        local replacement=assert(io.open(path,'wb'));assert(replacement:write(bytes));assert(replacement:close())
    end
    local flush=reader.doc_settings.flush
    if input.stage=='checkpoint_file_before' then replace()
    else
        reader.doc_settings.flush=function(instance,...)
            local value=assert(flush(instance,...))
            replace()
            return value
        end
    end
    local checkpoint=Reconnect.checkpoint(host,false,false,true)
    reader.doc_settings.flush=flush
    assert(checkpoint==false and read().xpointer==anchor and backup()==anchor,
        'the detached original advanced its offline reminder or Home backup')
    if input.stage=='checkpoint_file_before' then
        assert(disk_pointer()==anchor,'the detached original wrote the sidecar checkpoint')
    end
    link_available=true;host:onNetworkConnected()
    assert(not owner.task and not owner.dialog and read().xpointer==anchor and backup()==anchor,
        'reconnecting rewrote or opened the reminder for a detached original')
    UI.scheduleIn=schedule
    reader:onClose(false)
    assert(not Reader.instance and read().xpointer==anchor and backup()==anchor,
        'closing a detached original replaced the previously verified backup')
    assert(os.remove(path) and os.rename(original,path))
    print('WEREAD_CHECKPOINT_FILE='..json.encode{anchor=anchor,reminder=anchor})
elseif crash_checkpoint then
    assert(owner.reminder_loaded and not read(),'crash fixture started with a saved reminder')
    assert(reader.document:getPageCount()>=5,'crash fixture needs five pages')
    local Context=require('weread.lib.source_context')
    local function point() return assert(Context.location(reader.document,'page')).xpointer end
    local function turn(page) reader.rolling:onGotoPage(page);host:onPageUpdate() end
    local function disk_pointer()
        return require('docsettings'):open(reader.document.file):readSetting('last_xpointer')
    end
    local anchor,reminder
    if input.return_to_opening or backup_mode then
        local opening=reader:getCurrentPage()
        assert(opening==1,'a fresh chapter did not start on page one')
        anchor=point()
        local attempts=0
        if wake_backup then
            local patch=host.settings.patch_reading_state
            host.settings.patch_reading_state=function(instance,id,fields,durable)
                if durable and fields.native_home_resume then
                    attempts=attempts+1
                    if attempts<=2 then return false,'injected backup write failure' end
                end
                return patch(instance,id,fields,durable)
            end
        else
            reminder=reader.document:getNormalizedXPointer(reader.document:getPageXPointer(3))
            assert(reminder and not reader.document:isXPointerInCurrentPage(reminder))
            assert(store.save(host.library_db,host.settings,scope,owner.entry,reminder,function() return true end))
            require('weread.ui.native_direct_reconnect').bind(host,owner.entry,read(),nil,true)
        end
        local schedule=UI.scheduleIn
        UI.scheduleIn=function(instance,delay,task,...)
            if task==owner.autosave_task then
                assert(delay==60 or (wake_backup or backup_mode=='reconnect') and delay==15)
                delay=delay==60 and .1 or .4
            end
            return schedule(instance,delay,task,...)
        end
        turn(4);assert(owner.autosave_task)
        if wake_backup then
            local Event=require('ui/event')
            reminder=point()
            pump(function() return attempts==1 end)
            assert(disk_pointer()==reminder and read().xpointer==reminder and owner.autosave_task)
            local record=assert(owner.record)
            link_available=true;host:onNetworkConnected()
            UI:broadcastEvent(Event:new('Suspend'))
            assert(host._weread_suspended and attempts==2 and not owner.autosave_task and owner.record==record)
            UI:broadcastEvent(Event:new('Resume'))
            assert(not host._weread_suspended and owner.autosave_task)
            pump(function() return owner.dialog~=nil end)
            local dialog=owner.dialog
            pump(function() return attempts>=3 end)
            assert(attempts==3 and owner.dialog==dialog and not owner.home_backup_retry and not owner.autosave_task
                and owner.record==record,'the online wake changed the reminder or skipped its local backup')
        elseif backup_mode=='reconnect' then
            local flush=reader.doc_settings.flush
            reader.doc_settings.flush=function(instance,...)
                attempts=attempts+1
                if attempts==1 then return false end
                return flush(instance,...)
            end
            link_available=true;host:onNetworkConnected();host:onNetworkConnected()
            assert(attempts==1 and owner.autosave_task and not owner.task and not owner.dialog
                and read().xpointer==reminder,'reconnect did not wait while the latest page was unsaved')
            local retry=owner.autosave_task
            local previous=point()
            turn(5);host:onNetworkConnected()
            assert(point()~=previous and reader:getCurrentPage()==5 and owner.autosave_task==retry
                and attempts==1 and not owner.dialog,'an online page turn dropped or restarted the pending save')
            pump(function() return owner.dialog~=nil end)
            reader.doc_settings.flush=flush
            assert(attempts==2 and disk_pointer()==point() and read().xpointer==reminder,
                'retry did not save the local page independently of the earlier reminder')
            local dialog=owner.dialog
            UI:forceRePaint()
            assert(dialog:getContentSize().h<=Device.screen:getHeight() and dialog:getButtonById('reconnect_restore')
                and not dialog:getButtonById('reconnect_upload'),'the reconnect choice did not show two local positions')
            assert(dialog:getButtonById('reconnect_replace')):onTapSelectButton()
            assert(owner.dialog and owner.dialog.cancel_callback and read().xpointer==reminder,
                'replacement was not confirmed separately')
            owner.dialog:onClose()
            assert(not owner.dialog and reader:getCurrentPage()==5 and read().xpointer==reminder,
                'cancelling the replacement changed either position')
        elseif backup_mode=='suspend' then
            UI:broadcastEvent(require('ui/event'):new('Suspend'))
            assert(host._weread_suspended and not owner.autosave_task)
        else pump(function() return not owner.autosave_task end) end
        assert(disk_pointer()==point() and read().xpointer==reminder,'saving the new page replaced the prior reminder')
        if backup_mode then
            anchor=point()
            local backup=assert(Settings:new():get_book('42').native_home_resume)
            assert(backup.xpointer==anchor and backup.render_sha256 and (wake_backup or anchor~=reminder),
                'verified checkpoint did not preserve the newest local page independently')
        else
            turn(opening);assert(owner.autosave_task,'returning to the opening page skipped the timed save')
            reader.doc_settings:saveSetting('last_xpointer',anchor)
            pump(function() return not owner.autosave_task end)
        end
        UI.scheduleIn=schedule
    else
        local started=socket.gettime()
        turn(2);turn(4);turn(5)
        assert(owner.autosave_task and not owner.record and not read(),'page turns saved before the timer')
        anchor=point();reminder=anchor
        reader.doc_settings:saveSetting('last_xpointer',anchor)
        assert(disk_pointer()~=anchor,'crash fixture had already flushed the latest page')
        pump(function() return owner.record~=nil end)
        assert(socket.gettime()-started>=59,'timer saved before its deadline')
    end
    assert(disk_pointer()==anchor and read().xpointer==reminder,'timer did not flush the page and preserve the expected reminder')
    local marker=home..'/offline-checkpoint-ready'
    local file=assert(io.open(marker..'.tmp','w'))
    assert(file:write(json.encode{anchor=anchor,reminder=reminder}));assert(file:close())
    assert(os.rename(marker..'.tmp',marker))
    -- Remain alive with the document open. The supervisor ends this session
    -- abruptly so neither KOReader nor the plugin can save during close.
    pump(function() return false end)
elseif reconnect_busy then
    local function wait(seconds)
        local elapsed=false
        UI:scheduleIn(seconds,function() elapsed=true end)
        pump(function() return elapsed end)
    end
    local function turn(page)
        reader.rolling:onGotoPage(page);host:onPageUpdate()
        assert(reader:getCurrentPage()==page,'reader did not move to the expected page')
    end
    local function hold_reconnect(page)
        link_available=false;host:onNetworkDisconnected();turn(page)
        assert(owner.dirty,'offline turn did not create a local change')
        host:showBusy('Synthetic navigation check',function() end)
        local busy=assert(host.busy_message)
        link_available=true;host:onNetworkConnected();host:onNetworkConnected()
        local queued=assert(owner.task)
        local record=assert(read())
        wait(.35)
        assert(owner.task==queued and not owner.dialog and host.busy_message==busy
            and UI:getTopmostVisibleWidget()==busy,'the reconnect prompt was lost or displaced the busy window')
        return record
    end
    pump(function() return owner.reminder_loaded end)
    assert(not read())
    for _,size in ipairs({48,72,96}) do
        if reader.document:getPageCount()>=4 then break end
        assert(reader.font:onSetFontSize(size));UI:forceRePaint()
    end
    assert(reader.document:getPageCount()>=4)
    turn(1)
    local saved=hold_reconnect(2)
    host:closeBusy()
    pump(function() return owner.dialog~=nil end)
    local dialog=owner.dialog
    assert(not host.busy_message and dialog:getButtonById('reconnect_cloud') and dialog:getButtonById('reconnect_upload')
        and reader.document:isXPointerInCurrentPage(saved.xpointer),'the saved page was not offered after the busy window closed')
    UI:forceRePaint();assert(dialog:getContentSize().h<=Device.screen:getHeight(),'reconnect reminder exceeded the screen')
    dialog:getButtonById('reconnect_later'):onTapSelectButton();host:onNetworkConnected()
    assert(not owner.task and not owner.dialog and read().xpointer==saved.xpointer)

    saved=hold_reconnect(3)
    turn(4);host:closeBusy();wait(.65)
    assert(not owner.task and not owner.dialog and read().xpointer==saved.xpointer,
        'leaving the waiting page reopened or rewrote its reminder')
    reader:onClose(false)
elseif input.stage=='save' then
    for _,size in ipairs({48,72,96}) do
        if reader.document:getPageCount()>=3 then break end
        assert(reader.font:onSetFontSize(size));UI:forceRePaint()
    end
    assert(reader.document:getPageCount()>=3,'chapter does not cover multiple pages')
    reader.rolling:onGotoPage(1);host:onPageUpdate();owner.baseline=require('weread.lib.source_context').location(reader.document,'page')
    reader.rolling:onGotoPage(3);host:onPageUpdate()
    assert(owner.offline and owner.dirty,'offline turn was not detected')
    local anchor=assert(require('weread.lib.source_context').location(reader.document,'page')).xpointer
    local expected=3/reader.document:getPageCount()*100/3
    local entry=owner.entry;reader:onClose(false);assert(not Reader.instance)
    local value=assert(store.read(host.library_db,host.settings,scope,entry,function() return true end))
    assert(value.xpointer==anchor,'close did not preserve the offline position')
    local cache=require('weread.lib.native_direct_cache')
    local rows=assert(cache.list(host.settings,scope.vid,entry.book_id,function() return true end))
    assert(store.mark(host.library_db,host.settings,scope,entry.book_id,rows,function() return true end))
    local found=false
    for _,row in ipairs(rows) do if row.key==entry.key and row.copy==entry.copy then found=row.pending_offline==true end end
    assert(found,'saved chapter did not show its pending-position hint')
    if not owner_test then
        local saved=assert(estimate(),'verified offline page did not save a whole-book estimate')
        assert(math.abs(saved-expected)<1e-7,'offline estimate did not match the saved page and catalog weights')
        local FM=require('apps/filemanager/filemanager')
        if not FM.instance then FM:showFiles(home) end
        local browser=assert(FM.instance.weread)
        local id=entry.book_id
        assert(browser.library_db:cacheShelf({{bookId=id,title='Synthetic',readUpdateTime=os.time(),finishReading=0}},{}))
        assert(browser.library_db:putShelfProgress({{book_id=id,percent=91,exact_percent=91,fetched_at=os.time()}}))
        local label='≈'..math.floor(expected)..'%'
        local function check_view()
            local view=assert(browser.shelf_view)
            local cell=assert(view._item_rows[1]);local book=cell.book
            assert(book.bookId==id and book._shelf_progress==91 and book._shelf_progress_exact==91,
                'displayed estimate changed the cached cloud or filter value')
            local text=view.cover_mode and cell._progress_badge_text or view:itemStatus(book)
            assert(text and text:find(label,1,true),'native estimate was not labeled on the device view')
        end
        browser:showHome();check_view()
        browser:showBookshelf(false);check_view()
        browser.shelf_view.on_display_change('view_mode','list');check_view()
        browser:closeWeReadUI()
    end
elseif keep_older_on_close then
    local reminder=assert(read()).xpointer
    assert(not reader.document:isXPointerInCurrentPage(reminder),'older reminder was on the opening page')
    reader.rolling:onGotoPage(2);host:onPageUpdate()
    assert(owner.dirty and reader:getCurrentPage()==2 and not reader.document:isXPointerInCurrentPage(reminder))
    local pointer=reader.rolling.xpointer
    local path=reader.document.file
    reader:onClose(false)
    assert(not Reader.instance and read().xpointer==reminder,'closing replaced an older reminder')
    assert(require('docsettings'):open(path):readSetting('last_xpointer')==pointer,'closing did not preserve the newest page')
elseif manual then
    local record=assert(read())
    local restore=input.stage=='manual_restore' or crash_reopen and record.xpointer~=input.anchor
    if crash_reopen then
        assert(record.xpointer==input.reminder,'reopened profile lost its offline reminder')
        assert(reader.document:isXPointerInCurrentPage(input.anchor),'fresh reader did not open at the flushed page')
    end
    if input.stage=='manual_conflict' or input.stage=='conflict_cancel_close' then
        reader.rolling:onGotoPage(1);host:onPageUpdate()
    end
    if restore or input.stage=='reopen_replace' then
        assert(not reader.document:isXPointerInCurrentPage(record.xpointer),'manual restore did not start on another page')
    elseif input.stage=='manual_conflict' or input.stage=='conflict_cancel_close' then
        assert(not reader.document:isXPointerInCurrentPage(record.xpointer) and owner.dirty,'offline conflict was not established')
    else assert(reader.document:isXPointerInCurrentPage(record.xpointer),'offline chapter did not reopen at its saved page') end
    assert(host:onShowWeReadQuickMenu())
    pump(function()
        local top=UI:getTopmostVisibleWidget()
        return top and type(top.getButtonById)=='function' and top:getButtonById('native_offline_reminder')~=nil
    end)
    local quick=UI:getTopmostVisibleWidget()
    UI:forceRePaint();assert(quick:getContentSize().h<=Device.screen:getHeight(),'quick menu exceeded the screen')
    assert(quick:getButtonById('native_offline_reminder')):onTapSelectButton()
    pump(function() return owner.dialog~=nil end)
    if input.stage=='manual_conflict' or input.stage=='conflict_cancel_close' then
        assert(owner.dialog.ok_callback and owner.dialog.cancel_callback,'offline conflict did not request confirmation')
        owner.dialog:onClose();assert(read().xpointer==record.xpointer and owner.conflict,'cancel changed the prior reminder')
        assert(require('weread.ui.native_direct_reconnect').checkpoint(host)==false,'cancelled conflict was overwritten')
        if input.stage=='conflict_cancel_close' then
            reader:onClose(false);assert(read().xpointer==record.xpointer,'closing replaced the cancelled reminder')
            print('WEREAD_DIRECT_PENDING_READER='..json.encode{ok=true,stage=input.stage,network_blocked=true})
            os.exit(0)
        end
        assert(host:onShowWeReadQuickMenu())
        pump(function()
            local top=UI:getTopmostVisibleWidget()
            return top and type(top.getButtonById)=='function' and top:getButtonById('native_offline_reminder')~=nil
        end)
        assert(UI:getTopmostVisibleWidget():getButtonById('native_offline_reminder')):onTapSelectButton()
        pump(function() return owner.dialog and owner.dialog.ok_callback end)
        owner.dialog.ok_callback()
        pump(function() return owner.dialog and owner.dialog.getButtonById and owner.dialog:getButtonById('reconnect_later') end)
        local updated=assert(read());assert(updated.xpointer~=record.xpointer and reader.document:isXPointerInCurrentPage(updated.xpointer),
            'confirmed conflict did not save the current page')
        record=updated
    end
    if input.stage=='reopen_replace' then
        UI:forceRePaint();assert(owner.dialog:getContentSize().h<=Device.screen:getHeight(),'replacement menu exceeded the screen')
        assert(owner.dialog:getButtonById('reconnect_replace')):onTapSelectButton()
        assert(owner.dialog and owner.dialog.ok_callback,'replacement did not request confirmation')
        owner.dialog:onClose();assert(read().xpointer==record.xpointer,'cancelling replacement changed the reminder')
        assert(host:onShowWeReadQuickMenu())
        pump(function()
            local top=UI:getTopmostVisibleWidget()
            return top and type(top.getButtonById)=='function' and top:getButtonById('native_offline_reminder')~=nil
        end)
        assert(UI:getTopmostVisibleWidget():getButtonById('native_offline_reminder')):onTapSelectButton()
        pump(function() return owner.dialog and owner.dialog.getButtonById and owner.dialog:getButtonById('reconnect_replace') end)
        owner.dialog:getButtonById('reconnect_replace'):onTapSelectButton()
        assert(owner.dialog and owner.dialog.ok_callback);owner.dialog.ok_callback()
        pump(function() return owner.dialog and owner.dialog.getButtonById and owner.dialog:getButtonById('reconnect_later') end)
        local updated=assert(read());assert(updated.xpointer~=record.xpointer and reader.document:isXPointerInCurrentPage(updated.xpointer),
            'confirmed replacement did not preserve the reopened current page')
        record=updated
    end
    if restore then
        assert(owner.dialog:getButtonById('reconnect_restore')):onTapSelectButton()
        pump(function() return owner.dialog and owner.dialog:getButtonById('reconnect_later') end)
        assert(reader.document:isXPointerInCurrentPage(record.xpointer),'manual offline restore missed the saved page')
    end
    assert(not owner.dialog:getButtonById('reconnect_cloud') and not owner.dialog:getButtonById('reconnect_upload'),
        'offline manual reminder offered cloud actions')
    assert(owner.dialog:getButtonById('reconnect_discard') and owner.dialog:getButtonById('reconnect_later'),
        'offline manual reminder omitted local choices')
    if input.stage=='manual_discard' then
        owner.dialog:getButtonById('reconnect_discard'):onTapSelectButton()
        assert(owner.dialog and owner.dialog.ok_callback,'offline discard skipped confirmation')
        owner.dialog.ok_callback();assert(not read() and not estimate(),'offline confirmation did not remove the reminder and estimate')
        assert(reader.document:isXPointerInCurrentPage(record.xpointer),'offline removal moved the page')
        reader:onClose(false);assert(not read(),'closing recreated a removed offline reminder')
    else
        owner.dialog:getButtonById('reconnect_later'):onTapSelectButton();assert(read(),'manual review removed the reminder')
        reader:onClose(false)
    end
elseif input.stage=='discard_cancel' then
    pump(function() return owner.record and owner.dialog end)
    local button=assert(owner.dialog:getButtonById('reconnect_discard'));button:onTapSelectButton()
    assert(owner.dialog and owner.dialog.cancel_callback,'discard did not request confirmation')
    owner.dialog:onClose();assert(read(),'cancelling discarded the reminder')
    reader:onClose(false)
elseif input.stage=='different' then
    pump(function() return owner.record and owner.dialog end)
    local record=assert(read());assert(reader.document:isXPointerInCurrentPage(record.xpointer),'local page was not restored')
    local button=assert(owner.dialog:getButtonById('reconnect_later'));button:onTapSelectButton()
    assert(read(),'later removed an offline reminder')
    reader.rolling:onGotoPage(1);host:onPageUpdate();assert(read(),'moving the page deleted the reminder')
    reader:onClose(false)
elseif input.stage=='restore' then
    pump(function() return owner.record and owner.dialog end)
    local record=assert(read());assert(not reader.document:isXPointerInCurrentPage(record.xpointer),'different page was not saved')
    local restore=assert(owner.dialog:getButtonById('reconnect_restore'));restore:onTapSelectButton()
    pump(function() return owner.dialog and owner.dialog:getButtonById('reconnect_cloud') end)
    assert(reader.document:isXPointerInCurrentPage(record.xpointer),'offline anchor was not restored')
    local button=assert(owner.dialog:getButtonById('reconnect_later'));button:onTapSelectButton()
    assert(read(),'later removed the restored reminder')
    reader.rolling:onGotoPage(1);host:onPageUpdate();assert(read(),'moving after restore removed the reminder')
    reader:onClose(false)
elseif input.stage=='discard' then
    pump(function() return owner.record and owner.dialog end)
    local record=assert(read());assert(reader.document:isXPointerInCurrentPage(record.xpointer),'local page was not restored')
    UI:forceRePaint();assert(owner.dialog:getContentSize().h<=Device.screen:getHeight(),'reminder menu exceeded the screen')
    local button=assert(owner.dialog:getButtonById('reconnect_discard'));button:onTapSelectButton()
    assert(owner.dialog and owner.dialog.ok_callback,'discard did not request confirmation')
    owner.dialog.ok_callback();assert(not read(),'confirmed removal did not clear the reminder')
    assert(reader.document:isXPointerInCurrentPage(record.xpointer),'removing the reminder moved the page')
    reader:onClose(false)
elseif input.stage=='cleared' then
    assert(not read() and not owner.record and not estimate(),'a removed reminder returned after restart')
    reader:onClose(false)
else error('unknown stage') end
print('WEREAD_DIRECT_PENDING_READER='..json.encode{ok=true,stage=input.stage,network_blocked=true})
