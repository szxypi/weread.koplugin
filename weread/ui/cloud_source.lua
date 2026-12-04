-- Manual read-only cloud navigation, bound to the current reader and session.
local Cloud=require('weread.lib.source_cloud')
local ChapterCache=require('weread.lib.chapter_cache_path')
local Access=require('weread.lib.read_access')
local Context=require('weread.lib.source_context')
local Handoff=require('weread.lib.cloud_source_handoff')
local Identity=require('weread.lib.book_file_identity')
local NetworkLink=require('weread.lib.network_link')
local Open=require('weread.ui.cached_chapter_open')
local ServicePolicy=require('weread.lib.service_policy')
local Source=require('weread.lib.position_source')
local UIManager=require('ui/uimanager')
local _=require('weread.lib.plugin_util').tr
local M={}
local offline_target='The chapter for the cloud position is unavailable offline. Your current location is kept.'
local function location(host,document)
    return Context.location(document,host.ui and host.ui.view and host.ui.view.view_mode)
end
local function source_current(host,job,allow_movement,ignore_access)
    if host._weread_suspended or not host.ui or host.ui.document~=job.document
        or job.document.file~=job.file or host._reader_session_gen~=job.session
        or tostring(host:detectWeReadBook() or '')~=job.book_id
        or not ignore_access and not Cloud.matches(host.settings,job.access) then return false end
    if host.progress_sync and not job.dispatching and host.progress_sync.navigation_generation~=job.navigation_generation then return false end
    local now=os.time()
    if now<job.started or now-job.started>(job.downloading and 1800 or 120)
        or Identity.read_document(job.document,job.book_id).file_id~=job.identity.file_id then return false end
    return allow_movement or Context.same_location(job.location,location(host,job.document))
end
local function current(host,job,allow_movement,ignore_access)
    return host.cloud_source_request==job and source_current(host,job,allow_movement,ignore_access)
end
local function close_busy(host,job)
    if job.busy and host.busy_message==job.busy then host:closeBusy() end
    job.busy=nil
end
function M.cancel(host)
    local incoming=host.cloud_source_incoming
    host.cloud_source_incoming=nil
    if incoming then UIManager:unschedule(incoming.task) end
    local job=host.cloud_source_request
    host.cloud_source_request=nil
    if not job then return end
    if host.cloud_source_worker then host.cloud_source_worker:cancel() end
    if job.checkpoint_attempted then require('weread.ui.cached_chapter_open').cancel(host,job) end
    if job.renewal then require('weread.ui.web_renewal').cancel(host,job.renewal) end
    if job.task then UIManager:unschedule(job.task) end
    if job.confirm then UIManager:close(job.confirm) end
    if job.downloading and host.downloader then
        require('weread.ui.download_recovery').cancel(host,false,job)
        if job.download then host.downloader:cancelJob(job.download,'cancelled') end
    end
    if job.staged then ChapterCache.discard_copy(job.staged) end
    if job.navigation and host.source_navigation and host.source_navigation.job==job.navigation then host.source_navigation:cancel() end
    close_busy(host,job)
    if host.source_position then host.source_position:resume('cloud_source') end
end
function M.network_disconnected(host,previous_navigation)
    local job=host.cloud_source_request
    if not job then return end
    local sync=host.progress_sync
    local local_navigation=job.navigation and host.source_navigation and host.source_navigation.job==job.navigation
    if sync and previous_navigation~=nil and job.navigation_generation==previous_navigation
        and sync.navigation_generation==previous_navigation+1 and (not job.navigating or local_navigation) and not job.downloading then
        -- The link event closes the report gate. It does not move the
        -- document or invalidate an already-read cloud target.
        job.navigation_generation=sync.navigation_generation
    end
    if not current(host,job) then M.cancel(host);return end
    job.sync_choice,job.disconnected=false,true
    if job.on_disconnect then job.on_disconnect() end
end
function M.on_view_changed(host)
    local incoming=host.cloud_source_incoming
    if incoming and not Context.same_location(incoming.location,location(host,incoming.document)) then M.cancel(host) end
    local job=host.cloud_source_request
    if not job or (job.navigation and host.source_navigation and host.source_navigation.committing) then return end
    if not current(host,job) then M.cancel(host) end
end
function M.navigation_cancelled(host,navigation)
    local job=host.cloud_source_request
    if job and job.navigation==navigation then M.cancel(host) end
end
local function receive(host,remote,file_id,access,sync_choice,baseline)
    M.cancel(host)
    local document=host.ui and host.ui.document
    local incoming={document=document,location=document and location(host,document),session=host._reader_session_gen,started=os.time()}
    incoming.task=function()
        if host.cloud_source_incoming~=incoming then return end
        host.cloud_source_incoming=nil
        local age=os.time()-incoming.started
        if age<0 or age>120 or host.ui.document~=document or host._reader_session_gen~=incoming.session
            or host.progress_sync.navigation_generation~=0 or not Cloud.matches(host.settings,access)
            or Identity.read_document(document,remote.book_id).file_id~=file_id
            or not Context.same_location(incoming.location,location(host,document)) then return end
        M.start(host,{remote=remote,file_id=file_id,access=access},{sync_choice=sync_choice==true,baseline=baseline})
    end
    host.cloud_source_incoming=incoming
    -- ReaderUI's after-open callback precedes installation of its new instance.
    UIManager:scheduleIn(0.1,incoming.task)
    return true
end
function M.start(host,resume,options)
    M.cancel(host)
    if not ServicePolicy.allows_legacy(host.settings) then host:showWeReadDeviceProtection();return false end
    local id=tostring(host:detectWeReadBook() or '')
    local document=host.ui and host.ui.document
    local access=Cloud.capture(host.settings)
    local remote=resume and Cloud.remote(resume.remote)
    if resume and (not remote or remote.book_id~=id or not Cloud.matches(host.settings,resume.access)) then return false end
    if not access or not access.web then
        if host.qr_login then
            host:showTransientInfo(_('Please scan the QR code to log in first.'),2)
            UIManager:scheduleIn(0.2,function() host.qr_login:start() end)
        else host:requireLogin(true,false) end
        return false
    end
    if not resume and not NetworkLink.available(host) then host:showOffline(_('Cloud reading position'));return false end
    local identity=document and Identity.read_document(document,id)
    local at=document and location(host,document)
    if not identity or not identity.file_id or not at or not host.source_navigation then
        host:showInfo(_('This file has no matching original text. Download the target chapter or full book and try again.'));return false
    end
    if resume and identity.file_id~=resume.file_id then return false end
    if (host.read_report and host.read_report.job) or (host.source_position
        and (not host.source_position.can_prepare() or host.source_position.is_busy())) then
        host:showInfo(_('Reading position is temporarily unavailable. Please try again shortly.'));return false
    end
    host.source_navigation:cancel()
    local baseline
    if host.progress_sync then
        local ok
        ok,baseline=pcall(host.progress_sync.begin_cloud_source_navigation,host.progress_sync,options and options.baseline)
        if not ok then host:showInfo(_('Could not verify the cloud reading position. Your current location is kept.'));return false end
        if not baseline then
            if resume then host.progress_sync:reject_cloud_page() end
            host:showInfo(_('Local progress changed. Sync again to compare positions.'))
            return false
        end
    end
    host.cloud_source_sequence=(host.cloud_source_sequence or 0)+1
    local job={document=document,file=document.file,identity=identity,book_id=id,access=access,location=at,
        session=host._reader_session_gen,started=os.time(),sequence=host.cloud_source_sequence,
        navigation_generation=host.progress_sync and host.progress_sync.navigation_generation,
        auth_scope=host.settings.get_auth_scope and host.settings:get_auth_scope(),
        api_key=host.settings:get('api_key',''),
        sync_choice=options and options.sync_choice==true or false,baseline=baseline}
    host.cloud_source_request=job
    if host.source_position then host.source_position:pause('cloud_source') end
    local function busy()
        host:showBusy(_('Checking cloud reading position...'),function() if host.cloud_source_request==job then M.cancel(host) end end)
        job.busy=host.busy_message
    end
    local function finish(reason,success)
        if host.cloud_source_request~=job then return end
        job.navigation=nil
        M.cancel(host)
        if success then
            local verified=job.sync_choice and host.progress_sync and host.progress_sync.verified
            host:showTransientInfo(id:sub(1,3)=='CB_' and _('Approximate cloud position opened. Sync again to compare positions.')
                or verified and _('Cloud reading position opened and sync comparison saved.')
                or _('Cloud reading position opened. Progress reporting is waiting for verification.'),3)
        elseif reason=='local_intent_changed' then host:showInfo(_('Local progress changed. Sync again to compare positions.'))
        elseif reason=='cloud_intent_changed' then
            host:showInfo(_('Cloud position opened, and newer local progress was kept. Sync again to compare positions.'))
        elseif reason=='offline_target' then host:showInfo(_(offline_target))
        elseif reason=='offline_position' then host:showInfo(_('Connection interrupted while checking the cloud position. Your current location is kept.'))
        elseif reason=='cloud_changed' then host:showInfo(_('Cloud reading chapter changed during download. Please try again.'))
        elseif reason=='web_expired' then host:showInfo(_('WeRead login expired. Please sign in again and retry.'))
        elseif reason=='rate_limited' then host:showInfo(_('WeRead is limiting requests. Please try again later.'))
        elseif reason=='source_changed' or reason=='source_unavailable' then
            host:showInfo(_('This file has no matching original text. Download the target chapter or full book and try again.'))
        elseif job.navigating or job.switching then host:showInfo(_('Could not locate the cloud position in this file. Please check the current page.'))
        else host:showInfo(_('Could not verify the cloud reading position. Your current location is kept.')) end
    end
    if not host.cloud_source_worker then
        local ok,worker=pcall(function() return require('weread.lib.memory_worker'):new{scheduler=UIManager,codec=host.client,max_bytes=65536} end)
        if not ok then finish('worker_unavailable');return false end
        host.cloud_source_worker=worker
    end
    local input={file=job.file,identity=identity,book_id=id,request_id=job.sequence,
        retained=host.isRetainedChapter and host:isRetainedChapter() or false}
    local handle,run,resolve_local
    local function online()
        return not job.disconnected and NetworkLink.available(host)
    end
    local function offline_reason()
        return job.remote and 'offline_target' or 'offline_position'
    end
    local function scoped()
        return current(host,job,false,true) and job.auth_scope
            and host.settings:auth_scope_matches(job.auth_scope) and host.settings:get('api_key','')==job.api_key
    end
    local function renew(task,phase,done)
        if not current(host,job) or not scoped() then M.cancel(host);return end
        if job.renewed then finish('web_expired');return end
        job.renewed=true
        close_busy(host,job)
        host:showBusy(_('Renewing WeRead login…\nTap or press a key to cancel.'),function()
            if host.cloud_source_request==job then M.cancel(host) end
        end)
        job.busy=host.busy_message
        local Renewal=require('weread.ui.web_renewal')
        local called,started,request=pcall(Renewal.run,host,{is_current=function()
            return scoped() and online()
        end},function(ok,receipt)
            if host.cloud_source_request~=job then return end
            job.renewal=nil
            if not scoped() or receipt=='session_changed' then M.cancel(host);return end
            if not ok then
                M.cancel(host);host:showInfo(Renewal.error_text(receipt));return
            end
            local verified,fresh=pcall(require('weread.lib.web_authorization').capture,host.settings)
            if not verified or type(receipt)~='table' or type(receipt.revision)~='string'
                or #receipt.revision~=64 or not receipt.revision:match('^[0-9a-f]+$')
                or type(fresh)~='table' or fresh.revision~=receipt.revision or type(fresh.scope)~='table'
                or fresh.scope.vid~=job.auth_scope.vid or fresh.scope.epoch~=job.auth_scope.epoch then
                M.cancel(host);return
            end
            local renewed=Cloud.capture(host.settings)
            if not renewed or not renewed.web then M.cancel(host);return end
            job.access=renewed
            close_busy(host,job);busy();run(task,phase,done)
        end)
        if host.cloud_source_request==job then
            if called and started then job.renewal=request else finish('web_expired') end
        elseif called and started and request then Renewal.cancel(host,request) end
    end
    run=function(task,phase,done)
        if phase and not online() then finish(offline_reason());return false end
        local work={phase=phase};job.work=work
        local ok,started=pcall(host.cloud_source_worker.start,host.cloud_source_worker,function()
            local valid,result=pcall(task)
            return valid and result or {error=result=='source_cloud/web_expired' and 'web_expired'
                or result=='source_cloud/rate_limited' and 'rate_limited' or 'cloud_unavailable',request_id=job.sequence}
        end,function(result)
            if job.work~=work then return end
            if not current(host,job) then if host.cloud_source_request==job then M.cancel(host) end return end
            job.work=nil
            if phase and type(result)=='table' and result.error=='web_expired' then renew(task,phase,done);return end
            if type(result)=='table' and result.error=='rate_limited' then finish('rate_limited');return end
            if done then done(result) else handle(result) end
        end)
        if not ok or not started then finish('worker_unavailable');return false end
        return true
    end
    local function download(result)
        local confirm
        close_busy(host,job)
        confirm=require('ui/widget/confirmbox'):new{
            keep_dialog_open=true,
            text=require('ffi/util').template(_('Cloud position is in "%1". No matching downloaded file is available.\n\nDownload this chapter and open the verified position?'),
                require('weread.lib.protocol').utf8_substr(result.chapter.title or '',80))..'\n\n'.._('The old file and notes are kept.'),
            ok_text=_('Download target chapter'),cancel_text=_('Cancel'),
            cancel_callback=function()
                if host.cloud_source_request==job and job.confirm==confirm then
                    -- ConfirmBox closes itself after cancel/back; do not close twice.
                    job.confirm=nil;M.cancel(host)
                end
            end,
            ok_callback=function()
                if not current(host,job) then if host.cloud_source_request==job then M.cancel(host) end return end
                if job.confirm~=confirm then return end
                if not online() then finish('offline_target');return end
                UIManager:close(confirm);job.confirm=nil
                local downloader=host.downloader
                if not downloader or downloader._active_job or downloader._scheduled_start or downloader._pending_start then
                    finish('download_unavailable');return
                end
                job.started,job.downloading=os.time(),true
                local saved,conflict=Access.load_cached_book(host.settings,id)
                if conflict then finish('source_changed');return end
                saved=saved or {book_id=id,title=''}
                local first,alternate=Access.cached_chapter_candidates(saved.cached_chapters,result.remote.chapter_uid)
                local ok,started=pcall(require('weread.ui.download_recovery').start,host,saved,{result.chapter},'chapter',{
                    single_chapter=true,silent_completion=true,offer_read=false,stage_chapter_copy=true,
                    recovery_owner=job,
                    recovery_current=function() return current(host,job,false,true) end,
                    on_recovery_auth_updated=function()
                        if not current(host,job,false,true) then return false end
                        local fresh=Cloud.capture(host.settings)
                        if not fresh or not fresh.web then return false end
                        job.access=fresh
                        return true
                    end,
                    on_complete=function(success,value)
                        if not current(host,job) then if host.cloud_source_request==job then M.cancel(host) end return end
                        job.download=nil
                        if not success then
                            if value=='cancelled' then M.cancel(host) else finish('download_unavailable') end
                            return
                        end
                        if type(value)~='table' or type(value.path)~='string' or type(value.target)~='string' then
                            finish('download_unavailable');return
                        end
                        value.claimed,job.staged=true,value
                        job.previous_target,job.previous_alternate=first,alternate
                        job.download_book=saved
                        local path=value.path
                        job.task=function()
                            job.task=nil
                            if not current(host,job) then if host.cloud_source_request==job then M.cancel(host) end return end
                            job.downloading,job.started=false,os.time()
                            busy()
                            run(function()
                                local fresh=Cloud.fetch(host.client,id,job.access)
                                if fresh.chapter_uid~=result.remote.chapter_uid then return {error='cloud_changed',request_id=job.sequence} end
                                local bound=Cloud.bind_file(path,fresh,job.sequence,nil,Open.stamp)
                                bound.remote=fresh;bound.request_id=job.sequence
                                return bound
                            end,'download_check')
                        end
                        UIManager:scheduleIn(0.1,job.task)
                    end,
                })
                if host.cloud_source_request==job then job.download=downloader._active_job end
                if not ok or not started then finish('download_unavailable') end
            end,
        }
        job.confirm=confirm
        UIManager:show(confirm)
    end
    local function lookup_chapter(result)
        return run(function()
            result.chapter=Cloud.download_chapter(host.client,job.remote,job.access)
            return result
        end,'catalog')
    end
    local function open_checkpoint(result)
        job.checkpoint_attempted=true
        close_busy(host,job)
        local candidates=result.checkpoints
        result.checkpoints=nil
        local function active() return current(host,job) end
        local function cancel() if host.cloud_source_request==job then M.cancel(host) end end
        local started=require('weread.ui.checkpoint_reading').open(host,{book_id=id},result.remote.chapter_uid,candidates,active,{
            owner=job,on_cancel=cancel,on_stale=cancel,
            on_unavailable=function()
                if not online() then return finish('offline_target') end
                busy()
                return lookup_chapter(result)
            end,
            bind=function(path)
                local bound=Cloud.bind_file(path,result.remote,job.sequence,nil,Open.stamp)
                if bound.position and bound.identity then return bound end
            end,
            on_ready=function(path,bound)
                if not Open.matches_opened_file(path,bound.file_stamp) then return finish('source_changed') end
                bound.file_stamp=Open.stamp(path)
                bound.file,bound.remote=path,result.remote
                return handle(bound)
            end,
        })
        if started==false then cancel() end
        return started
    end
    handle=function(result)
        if type(result)~='table' or result.request_id~=job.sequence then finish('target_unavailable');return end
        local position=result.position
        if position and host.progress_sync and not host.progress_sync:cloud_choice_current(job.baseline) then
            finish('local_intent_changed');return
        end
        if position and result.file and result.file~=job.file and not resume then
            local staged=job.staged
            local stamp,source_stamp=result.file_stamp,Open.stamp(job.file)
            if not source_stamp or not stamp or Open.stamp(result.file)~=stamp
                or staged and result.file~=staged.path then finish('source_changed');return end
            local path=staged and staged.target or result.file
            local transfer=Handoff.prepare(host,job,path,result.identity,result.remote,function(next_host,selected_remote,file_id,selected_access)
                if not Open.matches_opened_file(path,stamp) then return false end
                return receive(next_host,selected_remote,file_id,selected_access,job.sync_choice and NetworkLink.available(next_host),
                    job.baseline)
            end)
            if not transfer then finish('source_changed');return end
            if staged then
                local saved,conflict=Access.load_cached_book(host.settings,id)
                local first,alternate=Access.cached_chapter_candidates(saved and saved.cached_chapters,position.chapter_uid)
                if conflict or first~=job.previous_target or alternate~=job.previous_alternate
                    or not ChapterCache.publish_copy(staged) then finish('source_changed');return end
                if not Open.matches_opened_file(path,stamp) then finish('source_changed');return end
                stamp=Open.stamp(path)
                local called,recorded=pcall(host.settings.record_download,host.settings,id,saved or job.download_book,staged.change)
                if not called or recorded~=true then finish('download_unavailable');return end
                job.staged=nil
            end
            local settings,library,sync=host.settings,host.library_db,host.progress_sync
            local epoch=host.discovery_epoch or 0
            local function dispatch_guard(closed)
                if host.cloud_source_request or host.settings~=settings or host.library_db~=library
                    or host.progress_sync~=sync or (host.discovery_epoch or 0)~=epoch+(closed and 1 or 0)
                    or closed and (host.shelf_view or host._book_detail_view) or not source_current(host,job) then return false end
                if sync and not sync:cloud_choice_current(job.baseline) then
                    host:showInfo(_('Local progress changed. Sync again to compare positions.'));return false
                end
                local saved,conflict=Access.load_cached_book(settings,id)
                if not conflict and saved and (saved.cached_full_book==path or saved.cached_file==path
                    or Access.is_cached_chapter(saved.cached_chapters,position.chapter_uid,path))
                    and stamp and Open.stamp(path)==stamp and Open.stamp(job.file)==source_stamp then return true end
                host:showInfo(_('This file has no matching original text. Download the target chapter or full book and try again.'))
                return false
            end
            job.switching=true
            M.cancel(host)
            local called=pcall(host.openFile,host,path,transfer,nil,nil,{dispatch_guard=dispatch_guard})
            if not called then host:showInfo(_('Could not locate the cloud position in this file. Please check the current page.')) end
            return
        end
        if not position and not resume and not job.downloading and not job.download_attempted and Cloud.remote(result.remote) then
            if result.checkpoints and not job.checkpoint_attempted then return open_checkpoint(result) end
            if not online() then return finish('offline_target') end
            if result.chapter then job.download_attempted=true;download(result);return end
        end
        local snapshot=type(position)=='table' and Source.document_metadata(document,id,position.chapter_uid,position.render_path)
        if not snapshot or snapshot.metadata~=result.metadata then finish(result.error or 'target_unavailable');return end
        job.dispatching,job.navigating,job.started=true,true,os.time()
        local called,opened=pcall(host.openSourcePosition,host,position,function(applied,reason)
            if not current(host,job,true) then if host.cloud_source_request==job then M.cancel(host) end return end
            if applied and host.progress_sync then
                local saved,accepted,save_reason=pcall(host.progress_sync.accept_cloud_source_target,host.progress_sync,applied,
                    job.sync_choice and NetworkLink.available(host),result.remote,job.baseline)
                if not saved or accepted~=true then
                    if save_reason=='cloud_intent_changed' then finish(save_reason);return end
                    job.navigation=nil;M.cancel(host)
                    host:showInfo(_('Cloud position opened, but sync state could not be saved. Check storage before syncing.'));return
                end
            end
            finish(reason,applied~=nil)
        end)
        job.dispatching=nil
        if not called or not opened then finish('target_unavailable');return end
        if host.cloud_source_request==job then
            job.navigation=host.source_navigation.job
            job.navigation_generation=host.progress_sync and host.progress_sync.navigation_generation
        end
    end
    resolve_local=function()
        return run(function()
            local result=Cloud.resolve(host.client,input,job.remote,job.access,nil,true,Open.stamp)
            if not result.position and result.remote and job.auth_scope and host.library_db and host.library_db.getProfileState then
                result.checkpoints=require('weread.ui.checkpoint_reading').find(host,id,result.remote.chapter_uid,job.auth_scope,
                    function() return Cloud.matches(host.settings,job.access) end)
            end
            return result
        end,nil,function(result)
            if type(result)=='table' and result.request_id==job.sequence
                and not result.position and result.remote and not result.checkpoints then
                return lookup_chapter(result)
            end
            handle(result)
        end)
    end
    job.on_disconnect=function()
        local work=job.work
        if job.confirm or job.staged or job.downloading or job.renewal then finish(offline_reason());return end
        if not work or not work.phase then return end
        if work.phase=='catalog' then
            job.work=nil;host.cloud_source_worker:cancel()
            return resolve_local()
        end
        finish(offline_reason())
    end
    busy()
    if resume then
        job.remote=remote
        return run(function() return Cloud.bind(input,remote) end)
    end
    return run(function() return {remote=Cloud.fetch(host.client,id,job.access)} end,'position',function(result)
        local latest=type(result)=='table' and Cloud.remote(result.remote)
        if not latest or latest.book_id~=id then finish('target_unavailable');return end
        job.remote=latest
        resolve_local()
    end)
end
return M
