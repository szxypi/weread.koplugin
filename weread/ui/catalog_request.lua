-- Load a book's chapter list off the UI thread; renew one definite Web 401.
local UIManager=require('ui/uimanager')
local Catalog=require('weread.lib.chapter_catalog')
local Content=require('weread.lib.content')
local ReaderContext=require('weread.lib.reader_context')
local Source=require('weread.lib.shelf_source')
local WorkerSettings=require('weread.lib.worker_settings')
local _=require('weread.lib.plugin_util').tr
local M={}

local function chapter_id(chapter)
    if type(chapter)~='table' then return end
    local ok,id=pcall(ReaderContext.identifier,chapter.chapterUid or chapter.chapterId,true)
    if not ok then return end
    if chapter.title~=nil and (type(chapter.title)~='string' or #chapter.title>8192 or chapter.title:find('[%z%c]')) then return end
    if chapter.tar~=nil and (type(chapter.tar)~='string' or #chapter.tar>8192 or chapter.tar:find('[%z%c]')) then return end
    return id
end

local function valid_catalog(chapters)
    if type(chapters)~='table' or #chapters>Catalog.MAX_CHAPTERS then return false end
    local count,seen=0,{}
    for key in pairs(chapters) do
        if type(key)~='number' or key%1~=0 or key<1 or key>#chapters then return false end
        count=count+1
    end
    if count~=#chapters then return false end
    for _,chapter in ipairs(chapters) do
        local id=chapter_id(chapter)
        if not id or seen[id] then return false end
        seen[id]=true
    end
    return true
end

local function release(host,ctx)
    host._catalog_request=nil
    local worker=ctx.worker or host._catalog_request_worker
    if worker then worker:cancel() end
    if ctx.notice then UIManager:unschedule(ctx.notice) end
    if ctx.request then require('weread.ui.web_renewal').cancel(host,ctx.request) end
    if ctx.busy and host.busy_message==ctx.busy then host:closeBusy() end
end

function M.cancel(host,view)
    local ctx=host._catalog_request
    if not ctx or view and ctx.chapter_view~=view then return end
    release(host,ctx)
    if ctx.on_cancel then ctx.on_cancel() end
end

function M.network_disconnected(host)
    local ctx=host._catalog_request
    if ctx and ctx.on_network_disconnected then ctx.on_network_disconnected() end
end

-- The read-only catalog can belong to an ordinary download or a paused plan.
function M.start_saved(host,book,current,callback,on_missing)
    local Access=require('weread.lib.read_access')
    local valid,id=pcall(ReaderContext.book_id,book)
    local codec=host.client
    if not valid or not codec or type(codec.json_encode)~='function' or type(codec.json_decode)~='function' then return false end
    local scope=host.settings.get_auth_scope and host.settings:get_auth_scope()
    M.cancel(host)
    local ok,worker=pcall(function() return require('weread.lib.memory_worker'):new{
        scheduler=UIManager,fast_start=true,
    } end)
    if not ok or not worker then on_missing();return true end
    local ctx={worker=worker}
    host._catalog_request=ctx
    local function live()
        local same,book_id=pcall(ReaderContext.book_id,book)
        return host._catalog_request==ctx and not host._weread_suspended and current()
            and same and book_id==id and (not scope or host.settings:auth_scope_matches(scope))
    end
    ctx.notice=function()
        if not live() then
            if host._catalog_request==ctx then M.cancel(host) end
            return
        end
        if host.busy_message then return end
        host:showBusy(_('Checking saved chapters…'),function()
            if host._catalog_request==ctx then M.cancel(host) end
        end)
        ctx.busy=host.busy_message
    end
    UIManager:scheduleIn(.35,ctx.notice)
    local transfer=require('weread.lib.search_catalog_transfer')
    local seen={}
    local receive,finish=transfer.reader(codec,nil,function(chapter)
        local uid=chapter_id(chapter)
        if not uid or seen[uid] then return false end
        seen[uid]=true
        return true
    end)
    local function complete(success)
        if host._catalog_request~=ctx then return end
        local owned=live()
        M.cancel(host)
        if not owned then return end
        local result=finish(success)
        local chapters=result and result.chapters
        if not chapters or #chapters==0 then on_missing();return end
        if not result.catalog_from_download then
            book.chapters=chapters
            callback(chapters)
            return
        end
        local saved_text={}
        for _,chapter in ipairs(chapters) do
            if chapter.saved_text then
                saved_text[chapter.chapterUid]=true
                chapter.saved_text=nil
            end
        end
        callback(chapters,nil,saved_text)
    end
    local function usable(chapters)
        return type(chapters)=='table' and #chapters>0 and valid_catalog(chapters)
    end
    local function read_local(source,db)
        local rows=db and db.getChapters and db:getChapters(id)
        if usable(rows) then return rows end
        if not live() then return end
        rows=Content.load_catalog_cache(codec,host.settings,source)
        if usable(rows) then return rows end
    end
    local function scan(send)
        if not live() then return end
        local saved,conflict=Access.load_cached_book(host.settings,id)
        if conflict then return end
        local source=saved or book
        local db=host.library_db
        local chapters=read_local(source,db)
        local recovered
        if not chapters then
            local Checkpoint=require('weread.ui.checkpoint_reading')
            if scope and db and db.getProfileState and live() and Checkpoint.has_workspace(host,source) then
                local checkpoints
                checkpoints,chapters=Checkpoint.available(host,id,source,live,nil,{include_catalog=true})
                if usable(chapters) then
                    recovered=true
                    for _,chapter in ipairs(chapters) do
                        chapter.saved_text=checkpoints[chapter.chapterUid] and true or nil
                    end
                else chapters=nil end
            end
        end
        if live() then transfer.write(codec,{chapters=chapters,catalog_from_download=recovered},send) end
    end
    local called,started=pcall(worker.start_stream,worker,scan,receive,complete)
    if not called or not started then complete(false) end
    return true
end

function M.start(host,book,callback,options)
    options=options or {}
    local function report_unavailable(message,disconnected)
        local notice=_(message or 'Could not load this book’s chapter list. Check your connection and login, then try again.')
        if not options.on_unavailable or not options.on_unavailable(notice,disconnected) then host:showInfo(notice) end
    end
    M.cancel(host)
    local valid,id=pcall(ReaderContext.book_id,book)
    local scope=host.settings:get_auth_scope()
    if not valid or not scope or not Source.web_access(host.settings) then
        report_unavailable()
        return false
    end
    local ctx={scope=scope,chapter_view=options.chapter_view,api_key=host.settings:get('api_key',''),
        fingerprint=WorkerSettings.fingerprint(host.settings),on_cancel=options.on_cancel}
    host._catalog_request=ctx
    local function cancel()
        if host._catalog_request==ctx then M.cancel(host) end
    end
    local function current()
        if host._catalog_request~=ctx or host._weread_suspended then return false end
        local same,book_id=pcall(ReaderContext.book_id,book)
        local page_ok,page=true,true
        if options.current then page_ok,page=pcall(options.current) end
        return same and book_id==id and page_ok and page==true and host._catalog_request==ctx
            and (not ctx.chapter_view or host._chapter_list_view==ctx.chapter_view and not ctx.chapter_view._catalog_closed)
            and host.settings:auth_scope_matches(scope) and host.settings:get('api_key','')==ctx.api_key
    end
    local function fail(message,disconnected)
        if host._catalog_request~=ctx then return end
        if not current() then cancel();return end
        release(host,ctx)
        report_unavailable(message,disconnected)
    end
    ctx.on_network_disconnected=function()
        fail('Connection interrupted while loading the chapter list.',true)
    end
    host:showBusy(_('Loading chapter list...'),cancel)
    ctx.busy=host.busy_message
    if not host._catalog_request_worker then
        local made,worker=pcall(function() return require('weread.lib.memory_worker'):new{
            scheduler=UIManager,codec=host.client,max_bytes=8*1024*1024} end)
        if not made then fail();return false end
        host._catalog_request_worker=worker
    end
    local launch,recover
    recover=function()
        if not current() or WorkerSettings.fingerprint(host.settings)~=ctx.fingerprint then cancel();return end
        if ctx.attempted then fail('WeRead login expired. Please sign in again and retry.');return end
        ctx.attempted=true
        local Renewal=require('weread.ui.web_renewal')
        local called,started,request=pcall(Renewal.run,host,{is_current=function()
            if not current() then return false end
            if options.link_only then return require('weread.lib.network_link').available(host) end
            return not host.isNetworkOnline or host:isNetworkOnline()
        end},function(ok,receipt)
            if host._catalog_request~=ctx then return end
            ctx.request=nil
            if not current() or receipt=='session_changed' then cancel();return end
            if not ok then fail(Renewal.error_text(receipt));return end
            local verified,fresh=pcall(require('weread.lib.web_authorization').capture,host.settings)
            if not verified or type(receipt)~='table' or type(receipt.revision)~='string'
                or #receipt.revision~=64 or not receipt.revision:match('^[0-9a-f]+$')
                or type(fresh)~='table' or fresh.revision~=receipt.revision or type(fresh.scope)~='table'
                or fresh.scope.vid~=scope.vid or fresh.scope.epoch~=scope.epoch
                or not Source.web_access(host.settings) then cancel();return end
            ctx.fingerprint=WorkerSettings.fingerprint(host.settings)
            launch()
        end)
        if host._catalog_request==ctx then
            if called and started then ctx.request=request else fail() end
        elseif called and started and request then Renewal.cancel(host,request) end
    end
    launch=function()
        ctx.generation=(ctx.generation or 0)+1
        local generation=ctx.generation
        local ok,started=pcall(host._catalog_request_worker.start,host._catalog_request_worker,function()
            local good,value=pcall(function()
                local auth_result=WorkerSettings.capture(host.settings)
                local copy={book_id=id,title=book.title,author=book.author,reader_url=book.reader_url}
                local client=require('weread.lib.book_reading_client').wrap(host.client,copy)
                Content.ensure_reader_state(client,copy)
                local chapters,version=Content.fetch_catalog(client,copy)
                if not valid_catalog(chapters) then error('invalid_catalog',0) end
                return {book_id=id,chapters=chapters,version=version,auth=auth_result()}
            end)
            if good then return value end
            return {error=value=='book_reading/web_expired' and 'web_expired'
                or value=='download_read/rate_limited' and 'rate_limited' or 'unavailable'}
        end,function(result)
            if host._catalog_request~=ctx or ctx.generation~=generation then return end
            if not current() or WorkerSettings.fingerprint(host.settings)~=ctx.fingerprint then cancel();return end
            if type(result)=='table' and result.error=='web_expired' then recover();return end
            if type(result)=='table' and result.error=='rate_limited' then
                fail('WeRead is limiting requests. Download stopped. Please try again later.');return
            end
            if type(result)~='table' or result.book_id~=id or not valid_catalog(result.chapters) then fail();return end
            if result.auth and not WorkerSettings.merge(host.settings,ctx.fingerprint,result.auth) then fail();return end
            local chapters=result.chapters
            release(host,ctx)
            if not pcall(callback,chapters,result.version) then
                report_unavailable()
            end
        end)
        if not ok or not started then fail();return false end
        return true
    end
    return launch(),cancel
end

return M
