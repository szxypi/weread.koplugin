-- Native cancellable article download. Network and conversion run in a child.
local Model=require('weread.lib.mp_download')
local Stage=require('weread.lib.mp_download_stage')
local NetworkLink=require('weread.lib.network_link')
local UIManager=require('ui/uimanager')
local _=require('weread.lib.plugin_util').tr
local M={}
local function scope(host,source)
    return {account=host.library_db and host.library_db:accountKey(),epoch=host.discovery_epoch or 0,
        document=host.ui and host.ui.document,file=host.ui and host.ui.document and host.ui.document.file,
        session=host._reader_session_gen,cache=host.settings.cache_dir,api_key=host.settings:get('api_key',''),source=source}
end
local function context_current(host,owner)
    return (not owner.source or host._mp_article_list_view==owner.source)
        and owner.account==(host.library_db and host.library_db:accountKey()) and owner.epoch==(host.discovery_epoch or 0)
        and owner.document==(host.ui and host.ui.document) and owner.file==(host.ui and host.ui.document and host.ui.document.file)
        and owner.session==host._reader_session_gen and owner.cache==host.settings.cache_dir and owner.api_key==host.settings:get('api_key','')
end
local function dispose(job,worker)
    job.stage:close()
    local function reap()
        if job.pid and worker and worker.runner and not worker.runner.done(job.pid) then
            UIManager:scheduleIn(.2,reap);return
        end
        job.stage:cleanup()
    end
    reap()
end
local function cancel_download(host)
    local job=host.mp_download_job;host.mp_download_job=nil
    if not job then return end
    local worker=host.mp_download_worker
    if job.stage and worker and worker.job then job.pid=worker.job.pid end
    if worker then worker:cancel() end
    if job.stage then dispose(job,worker) end
    if job.web_request then require('weread.ui.web_renewal').cancel(host,job.web_request) end
    if job.busy and job.busy==host.busy_message then host:closeBusy() end
end
function M.cancel(host)
    cancel_download(host)
    local batch=host._mp_batch_download
    if batch then batch.cancel() end
end
function M.network_disconnected(host)
    local batch=host._mp_batch_download
    if batch then batch.finish('offline');return end
    local job=host.mp_download_job
    if job then job.on_disconnect() end
end
local errors={
    verification='WeRead may require verification for public-account access. Complete any verification on the WeRead website, or try again later. Cached articles remain available.',
    login='WeRead login expired. Please sign in again and retry the download.',
    rate_limited='WeRead is limiting requests. Please try again later.',
    library='The article was downloaded, but its library record could not be saved. Please check available storage.',
}
function M.error_text(kind)
    return _(errors[kind] or 'Could not download this article. Check login, network and storage, then try again. The previous cache is kept.')
end
function M.start(host,book,article,options)
    local source=options and options.source
    local batch=options and options.batch
    if source and (host._mp_article_list_view~=source or host.busy_message and not batch) then return false end
    if batch and (host._mp_batch_download~=batch or not batch.current()) then return false end
    if not NetworkLink.available(host) then host:showOffline(_('Download article and read'));return false end
    if not batch and not host:requireLogin(true,false) then return false end
    if not source then host:closeWeReadUI() end
    local function fail(kind)
        if batch then batch.finish(kind or 'failed') else host:showInfo(M.error_text(kind)) end
        return false
    end
    local owner=scope(host,source)
    local captured,input=pcall(Model.capture,host.settings,book,article)
    if not captured or not input then return fail() end
    local created,stage=pcall(host.create_mp_stage or Stage.create,input.root,input.key,options)
    if not created or not stage then return fail() end
    local job={owner=owner,input=input,stage=stage,started=os.time()};host.mp_download_job=job
    local function target_current()
        local record=host.settings:get('books',{})[input.book_id]
        return context_current(host,owner) and (not batch or batch.current()) and (type(record)~='table' or not record.cache_dir
            or record.cache_dir=='' or record.cache_dir==input.root)
    end
    local function stop(kind) cancel_download(host);return fail(kind) end
    job.on_disconnect=function()
        if target_current() and (job.web_request or Model.matches(host.settings,input)) then stop()
        else M.cancel(host) end
    end
    if not batch then
        host:showBusy(_('Downloading article…\nTap or press a key to cancel.'),function() if host.mp_download_job==job then M.cancel(host) end end)
        job.busy=host.busy_message
    end
    if not host.mp_download_worker then
        local ok,worker=pcall(function() return require('weread.lib.memory_worker'):new{scheduler=UIManager,codec=host.client} end)
        if not ok then stop();return false end;host.mp_download_worker=worker
    end
    local labels={missing=_('Image unavailable')}
    local run
    run=function()
    local active_stage=job.stage
    local ok,started=pcall(host.mp_download_worker.start,host.mp_download_worker,function()
        local good,value=pcall(Model.write,host.client,input,active_stage,labels)
        if good then return value end
        return {ok=false,kind=value=='mp_download/login' and 'login' or value=='mp_download/verification' and 'verification'
            or value=='mp_download/rate_limited' and 'rate_limited' or nil}
    end,function(result)
        if host.mp_download_job~=job then return end
        local age=os.time()-job.started
        -- Refuse a concurrent book-cache move before publishing or saving a pin.
        if not target_current() or not Model.matches(host.settings,input) or age<0 or age>120 then M.cancel(host);return end
        if (batch or type(result)~='table' or result.ok~=true) and not NetworkLink.available(host) then
            if batch then batch.finish('offline') else job.on_disconnect() end
            return
        end
        if type(result)=='table' and result.ok~=true and result.kind=='login'
            and not job.renew_attempted and (not batch or not batch.renew_attempted) then
            job.renew_attempted=true
            if batch then batch.renew_attempted=true end
            active_stage:cleanup();job.stage=nil
            local started,request=require('weread.ui.web_renewal').run(host,{is_current=function()
                return host.mp_download_job==job and target_current()
                    and input.images==(host.settings:get('cache',{}).download_mp_images==true)
            end},function(ok,reason)
                if host.mp_download_job~=job then return end
                if reason=='session_changed' then M.cancel(host);return end
                if not NetworkLink.available(host) then
                    if batch then batch.finish('offline') else job.on_disconnect() end
                    return
                end
                if not ok then
                    if batch then stop('login');return end
                    M.cancel(host);host:showInfo(require('weread.ui.web_renewal').error_text(reason));return
                end
                local fresh=Model.refresh_access(host.settings,input)
                if not fresh or not target_current() then M.cancel(host);return end
                local prepared,replacement=pcall(host.create_mp_stage or Stage.create,fresh.root,fresh.key,options)
                if not prepared or not replacement then stop();return end
                if not stage:same_target(replacement) then replacement:cleanup();M.cancel(host);return end
                input=fresh;job.input=fresh;job.stage=replacement;job.started=os.time();job.web_request=nil;run()
            end)
            if host.mp_download_job==job then
                if started then job.web_request=request else stop() end
            end
            return
        end
        if type(result)~='table' or result.ok~=true then stop(type(result)=='table' and result.kind);return end
        local committed,path=pcall(active_stage.commit,active_stage,result)
        if not committed or not path then stop();return end
        host.mp_download_job=nil
        if host.busy_message==job.busy then host:closeBusy() end
        -- Re-read and merge only the resolved directory; keep progress and intent.
        local saved=pcall(function()
            local records=host.settings:get('books',{})
            local record=records[input.book_id] or {}
            record.cache_dir=input.root;records[input.book_id]=record
            host.settings:set('books',records);host.settings:flush()
        end)
        if not saved then
            fail('library')
            return
        end
        if owner.account then
            local indexed,written=pcall(require('weread.lib.mp_saved_article_store').record,
                host.library_db,owner.account,book,article,input.key)
            if not indexed or not written then
                if batch then fail('library');return end
                host:openFile(path,function(reader)
                    (reader and reader.weread or host):showInfo(_('The article was downloaded, but its library record could not be saved. Please check available storage.'))
                end)
                return
            end
        end
        if batch then batch.saved();return end
        require('weread.ui.mp_reader_saved').open_and_remember(host,book,article,path)
    end)
    if not ok or not started then stop();return false end
    job.pid=host.mp_download_worker.job and host.mp_download_worker.job.pid
    return true
    end
    return run()
end
return M
