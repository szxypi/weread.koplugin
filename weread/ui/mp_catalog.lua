-- Cancellable native MP refresh; one confirmed Web renewal may recover a login error.
local Model=require('weread.lib.mp_catalog')
local Content=require('weread.lib.content')
local NetworkLink=require('weread.lib.network_link')
local UIManager=require('ui/uimanager')
local _=require('weread.lib.plugin_util').tr
local M={}
local function scope(host,source)
    return {settings=host.settings,library=host.library_db,auth_epoch=host.settings:get('auth_epoch',0),
        account=host.library_db and host.library_db:accountKey(),epoch=host.discovery_epoch or 0,
        document=host.ui and host.ui.document,file=host.ui and host.ui.document and host.ui.document.file,
        session=host._reader_session_gen,cache=host.settings.cache_dir,api_key=host.settings:get('api_key',''),source=source}
end
local function context_current(host,owner)
    return (not owner.source or host._mp_article_list_view==owner.source)
        and owner.settings==host.settings and owner.library==host.library_db and owner.auth_epoch==host.settings:get('auth_epoch',0)
        and owner.account==(host.library_db and host.library_db:accountKey()) and owner.epoch==(host.discovery_epoch or 0)
        and owner.document==(host.ui and host.ui.document) and owner.file==(host.ui and host.ui.document and host.ui.document.file)
        and owner.session==host._reader_session_gen and owner.cache==host.settings.cache_dir and owner.api_key==host.settings:get('api_key','')
end
function M.cancel(host)
    local job=host.mp_catalog_job;host.mp_catalog_job=nil
    if not job then return end
    if host.mp_catalog_worker then host.mp_catalog_worker:cancel() end
    if job.web_request then require('weread.ui.web_renewal').cancel(host,job.web_request) end
    if job.busy and host.busy_message==job.busy then host:closeBusy() end
end
function M.network_disconnected(host)
    local job=host.mp_catalog_job
    if job then job.on_disconnect() end
end
local function list_current(host,menu,id)
    return menu and menu==host._mp_article_list_view and menu._mp_catalog_current and menu._mp_catalog_current(id)
end
local function restore(host,book,source)
    local id=Model.book_id(book)
    if not id then return false end
    if source then return list_current(host,source,id) end
    if list_current(host,host._mp_article_list_view,id) then return true end
    local settings,owner=host.settings,scope(host)
    local auth=settings:get_auth_scope()
    if not owner.account or not auth or not settings:auth_scope_matches(auth)
        or book._library_account_key and book._library_account_key~=owner.account then return false end
    local cached,saved=host:getCachedMPArticles(id)
    if type(cached)~='table' or not context_current(host,owner) or not settings:auth_scope_matches(auth)
        or saved and saved._library_account_key and saved._library_account_key~=owner.account then return false end
    host:showMPArticleList({book_id=id,title=book.title or saved and saved.title,author=book.author or saved and saved.author,
        cache_dir=Content.book_resolved_dir(settings,id,saved or book)},cached)
    return true
end
local function failed(host,book,kind,source)
    restore(host,book,source)
    host:showInfo(kind=='verification' and _('WeRead may require verification for public-account access. Complete any verification on the WeRead website, or try again later. Cached articles remain available.')
        or kind=='login' and _('WeRead could not refresh the public-account credential. Please scan the QR code again.')
        or _('Could not refresh the article list. Saved articles are kept. Please check the network and try again.'))
end
function M.start(host,book,options)
    options=options or {}
    local latest,source=options.latest==true,options.source
    if source and (host.busy_message or not list_current(host,source,Model.book_id(book))) then return false end
    if not NetworkLink.available(host) then
        restore(host,book,source)
        host:showOffline(_(latest and 'Refresh latest article' or 'Refresh article list'))
        return false
    end
    local captured,input=pcall(Model.capture,host.settings,book)
    if not captured or not input then
        if restore(host,book,source) or host:requireLogin(true,false) then
            host:showInfo(_('Could not read the public-account credential. Please check your login.'))
        end
        return false
    end
    if not source then
        host:closeWeReadUI()
        if not Model.matches(host.settings,input) then return false end
    end
    local owner=scope(host,source)
    local selected={book_id=input.book_id,title=type(book.title)=='string' and book.title or _('Public Account'),
        author=book.author,cache_dir=Content.book_resolved_dir(host.settings,input.book_id,book)}
    local job={owner=owner,input=input,book=selected,started=os.time()};host.mp_catalog_job=job
    local function target_current()
        local record=host.settings:get('books',{})[input.book_id]
        return context_current(host,owner) and (type(record)~='table' or not record.cache_dir
            or record.cache_dir=='' or record.cache_dir==selected.cache_dir)
    end
    local function stop(kind)
        M.cancel(host);failed(host,selected,kind,source)
    end
    job.on_disconnect=function()
        if target_current() and (job.web_request or Model.matches(host.settings,input)) then stop()
        else M.cancel(host) end
    end
    host:showBusy(_('Loading articles…\nTap or press a key to cancel.'),function() if host.mp_catalog_job==job then M.cancel(host) end end)
    job.busy=host.busy_message
    if not host.mp_catalog_worker then
        local ok,worker=pcall(function() return require('weread.lib.memory_worker'):new{scheduler=UIManager,codec=host.client,max_bytes=Model.MAX_RESULT} end)
        if not ok then stop();return false end;host.mp_catalog_worker=worker
    end
    local run
    run=function()
    local ok,started=pcall(host.mp_catalog_worker.start,host.mp_catalog_worker,function()
        return (latest and Model.read_latest or Model.read)(host.client,input)
    end,function(result)
        if host.mp_catalog_job~=job then return end
        local age=os.time()-job.started
        if not target_current() or not Model.matches(host.settings,input) or age<0 or age>120 then M.cancel(host);return end
        if not NetworkLink.available(host) then job.on_disconnect();return end
        if type(result)=='table' and result.ok~=true and result.kind=='login' and not job.renew_attempted then
            job.renew_attempted=true
            local started,request=require('weread.ui.web_renewal').run(host,{is_current=function()
                return host.mp_catalog_job==job and target_current()
            end},function(ok,reason)
                if host.mp_catalog_job~=job then return end
                if reason=='session_changed' then M.cancel(host);return end
                if not NetworkLink.available(host) then job.on_disconnect();return end
                if not ok then
                    M.cancel(host);restore(host,selected,source)
                    host:showInfo(require('weread.ui.web_renewal').error_text(reason));return
                end
                local valid,fresh=pcall(Model.capture,host.settings,selected)
                if not target_current() then M.cancel(host);return end
                if not valid or not fresh then stop('login');return end
                input=fresh;job.input=fresh;job.started=os.time();job.web_request=nil;run()
            end)
            if host.mp_catalog_job==job then
                if started then job.web_request=request else stop('login') end
            end
            return
        end
        if type(result)~='table' or result.ok~=true then stop(type(result)=='table' and result.kind);return end
        local valid,articles=pcall(Model.rows,result.articles,input.book_id)
        if not valid then stop();return end
        if latest then
            valid,articles=pcall(Model.merge_latest,host:getCachedMPArticles(input.book_id),articles,input.book_id)
            if not valid then stop();return end
        end
        M.cancel(host)
        -- cacheMPArticles re-reads the latest record instead of replacing it with
        -- the pre-request book, so concurrent progress and pending intent survive.
        local saved=pcall(host.cacheMPArticles,host,input.book_id,articles,{latest=latest})
        if not saved then
            restore(host,selected,source)
            host:showInfo(_('Could not save the refreshed article list. Please check available storage.'));return
        end
        host:showMPArticleList(selected,articles)
    end)
    if not ok or not started then stop();return false end
    return true
    end
    return run()
end
return M
