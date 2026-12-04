package.path='./?.lua;'..package.path
local state
package.preload['ui/uimanager']=function() return {} end
package.preload['weread.lib.plugin_util']=function() return {tr=function(value) return value end} end
package.preload['weread.ui.web_renewal']=function() return {
    run=function(_host,options,callback)
        state.renewals=(state.renewals or 0)+1;state.renewal={current=options.is_current,callback=callback};return true,state.renewal
    end,cancel=function() state.renewal_cancelled=true end,error_text=function() return 'fixed renewal failure' end}
end
package.preload['weread.lib.content']=function() return {book_resolved_dir=function(_settings,_id,book) return book.cache_dir or '/cache/mp' end} end
package.preload['weread.lib.mp_catalog']=function() return {MAX_RESULT=2*1024*1024,
    book_id=function(book)
        local id=book.book_id or book.bookId
        if id=='MP_WXS_42' and (not book.bookId or book.bookId==id) then return id end
    end,
    capture=function()
        if state.broken_ticket then error('private ticket detail') end
        return not state.invalid and not state.logged_out and {book_id='MP_WXS_42'}
    end,
    matches=function() return not state.auth_changed end,
    read=function() if state.worker_error then error('private error') end;return {ok=true,articles=state.new} end,
    read_latest=function() return {ok=true,articles=state.new} end,
    merge_latest=function(saved,rows) return {rows[1],saved[1]} end,
    rows=function(rows) if state.bad_rows then error('private invalid') end;return rows end} end
local Catalog=require('weread.ui.mp_catalog')
local checks=0
local function expect(value,label) checks=checks+1;assert(value,label) end
local function fixture()
    state={account='one',jobs={},cached={{reviewId='old'}},new={{reviewId='new'}},record={progress=.2,pending_upload_position={offset=4},cache_dir='/cache/mp'},saves=0}
    local host={client={},ui={document={file='current'}},discovery_epoch=0,_reader_session_gen=1,
        library_db={accountKey=function() return state.account end},
        settings={cache_dir='/cache',get=function(_self,key,default)
            if key=='books' then return {MP_WXS_42=state.record} end
            if key=='auth_epoch' then return state.auth_epoch or 0 end
            return default
        end,
            get_auth_scope=function() return state.account end,auth_scope_matches=function(_self,auth) return auth==state.account and not state.stale end},
        requireLogin=function() state.login_calls=(state.login_calls or 0)+1;return not state.logged_out end,
        isNetworkConnected=function() return not state.offline end,
        showOffline=function() state.notice='offline' end,closeWeReadUI=function(self) Catalog.cancel(self);self.discovery_epoch=self.discovery_epoch+1 end,
        showBusy=function(self,_text,fn) self.busy_message={};state.dismiss=fn end,closeBusy=function(self) self.busy_message=nil end,
        showInfo=function(_self,text) state.notice=text end,getCachedMPArticles=function() return state.cached,state.record end,
        showMPArticleList=function(_self,book,rows) state.shown={book=book,rows=rows} end,
        cacheMPArticles=function(_self,id,rows,options)
            expect(id=='MP_WXS_42','cache account changed')
            if state.store_failed then error('private SQLite detail') end
            state.saves=state.saves+1;state.cached=rows;state.record.mp_articles=rows;state.latest=options and options.latest
        end,
        mp_catalog_worker={start=function(_self,task,callback) if state.start_failed then return false end;state.jobs[#state.jobs+1]={task=task,callback=callback};return true end,
            cancel=function() state.cancelled=true end}}
    local book={book_id='MP_WXS_42',title='Captured',cache_dir='/cache/mp'}
    local function deliver(index,result) local job=state.jobs[index or #state.jobs];job.callback(result or job.task()) end
    return host,book,deliver
end
local host,book,deliver=fixture();expect(Catalog.start(host,book),'did not start');book.title='mutated';state.record.progress=.8;state.record.pending_upload_position.offset=12;deliver()
expect(state.saves==1 and state.shown.rows==state.new and state.shown.book.title=='Captured' and not host.busy_message and not host.mp_catalog_job,'success lost snapshot or loading')
expect(state.record.progress==.8 and state.record.pending_upload_position.offset==12,'fresh local state overwritten')
host,book,deliver=fixture();local menu={page=3,_mp_catalog_current=function(id) return id=='MP_WXS_42' end};host._mp_article_list_view=menu
expect(Catalog.start(host,book,{latest=true,source=menu}) and host.discovery_epoch==0,'refresh closed its existing article list')
state.offline=true;Catalog.network_disconnected(host);deliver()
expect(state.cancelled and not state.shown and state.saves==0 and menu.page==3 and host._mp_article_list_view==menu
    and not host.busy_message and not host.mp_catalog_job,'disconnect discarded the displayed catalog or applied a late result')
state.offline=false;expect(Catalog.start(host,book,{latest=true,source=menu}),'reconnect could not refresh the retained list')
deliver();expect(state.saves==1 and state.shown.rows==state.cached and #state.cached==2,'successful refresh from the retained list lost saved rows')
host,book,deliver=fixture();Catalog.start(host,book);state.offline=true;deliver()
expect(state.shown and state.shown.rows==state.cached and state.saves==0 and not host.busy_message,
    'a late catalog result was saved after link loss')
host,book,deliver=fixture();host._mp_article_list_view=menu;Catalog.start(host,book,{source=menu})
host._mp_article_list_view={};deliver()
expect(not state.shown and state.saves==0 and not host.mp_catalog_job,'a refresh reopened a closed source list')
host,book,deliver=fixture();state.new={{reviewId='latest'}};expect(Catalog.start(host,book,{latest=true}),'latest request did not start')
deliver();expect(state.latest and #state.cached==2 and state.cached[1].reviewId=='latest' and state.cached[2].reviewId=='old','latest lost saved articles')
host,book,deliver=fixture();state.new={{reviewId='latest'}};Catalog.start(host,book,{latest=true})
state.cached={{reviewId='added-while-loading'}};deliver()
expect(state.cached[2].reviewId=='added-while-loading','latest overwrote a concurrent catalog update')
for _,change in ipairs({'account','epoch','document','file','session','cache','auth','auth_epoch','library','move','timeout','clock'}) do
    host,book,deliver=fixture();Catalog.start(host,book)
    if change=='account' then state.account='two' elseif change=='epoch' then host.discovery_epoch=5
    elseif change=='document' then host.ui.document={file='current'} elseif change=='file' then host.ui.document.file='other'
    elseif change=='session' then host._reader_session_gen=2 elseif change=='cache' then host.settings.cache_dir='/other'
    elseif change=='auth' then state.auth_changed=true elseif change=='move' then state.record.cache_dir='/moved'
    elseif change=='auth_epoch' then state.auth_epoch=2 elseif change=='library' then host.library_db={accountKey=host.library_db.accountKey}
    elseif change=='timeout' then host.mp_catalog_job.started=os.time()-121 else host.mp_catalog_job.started=os.time()+2 end
    deliver();expect(state.saves==0 and not state.shown and not host.mp_catalog_job,'stale response applied: '..change)
end
for _,kind in ipairs({'verification','login','unavailable','private-error'}) do
    host,book,deliver=fixture();Catalog.start(host,book);deliver(1,{ok=false,kind=kind})
    if kind=='login' then state.renewal.callback(false,'renewal_unconfirmed') end
    expect(state.saves==0 and state.shown.rows==state.cached and not host.busy_message and not state.notice:find('private-error',1,true),'failure erased cache/leaked details')
    if kind=='verification' then expect(not state.notice:find('QR code',1,true),'verification rejection demanded another scan') end
end
host,book,deliver=fixture();Catalog.start(host,book);state.dismiss();deliver();expect(state.saves==0 and not state.shown and not host.mp_catalog_job,'dismissed response applied')
host,book,deliver=fixture();Catalog.start(host,book);local cancel=state.dismiss;Catalog.start(host,book);local newest=host.mp_catalog_job;cancel();deliver(1)
expect(host.mp_catalog_job==newest and host.busy_message and state.saves==0,'old callback affected new task');deliver(2);expect(state.saves==1,'new task could not finish')
for _,problem in ipairs({'logged_out','offline','invalid','start_failed','bad_rows','store_failed'}) do
    host,book,deliver=fixture();state[problem]=true;Catalog.start(host,book);if #state.jobs>0 then deliver() end
    expect(state.saves==0 and not host.mp_catalog_job,'invalid request saved: '..problem)
end
for _,problem in ipairs({'logged_out','offline','broken_ticket'}) do
    host,book=fixture();state[problem]=true
    book.bookId,book.book_id=book.book_id,nil -- cloud shelf rows can supply only bookId
    expect(not Catalog.start(host,book) and state.shown and state.shown.rows==state.cached
        and state.saves==0 and #state.jobs==0 and not state.login_calls and host.discovery_epoch==0,
        'unavailable refresh discarded a saved catalog or requested login: '..problem)
    expect(state.notice and not state.notice:find('private ticket detail',1,true),'refresh exposed credential information')
end
host,book=fixture();host._mp_article_list_view=menu;state.logged_out=true
expect(not Catalog.start(host,book,{latest=true,source=menu}) and not state.login_calls and not state.shown
    and host._mp_article_list_view==menu and menu.page==3,'missing Web cookie replaced an open list with login')
host,book=fixture();host._mp_article_list_view=menu;book.book_id='MP_WXS_99'
expect(not Catalog.start(host,book,{latest=true,source=menu}) and not state.login_calls and not state.notice and #state.jobs==0,
    'another public account was able to use this source list')
host,book=fixture();local current_list={page=3,_mp_catalog_current=function(id) return id==book.book_id end}
host._mp_article_list_view=current_list;state.broken_ticket=true
expect(not Catalog.start(host,book) and not state.shown and host._mp_article_list_view==current_list and current_list.page==3
    and host.discovery_epoch==0,'direct refresh with unreadable credentials lost the open list position')
for _,problem in ipairs({'foreign_cache','stale_account','no_account','mismatched_id'}) do
    host,book=fixture();state.offline=true
    if problem=='foreign_cache' then state.record._library_account_key='two'
    elseif problem=='stale_account' then state.stale=true
    elseif problem=='no_account' then state.account=nil
    else book.bookId='MP_WXS_99' end
    expect(not Catalog.start(host,book) and not state.shown and not state.login_calls and #state.jobs==0,
        'unavailable refresh restored an unverified catalog: '..problem)
end
host,book=fixture();state.cached=nil;state.logged_out=true
expect(not Catalog.start(host,book) and state.login_calls==1 and not state.shown,'uncached online opener lost the login action')
host,book,deliver=fixture();Catalog.start(host,book);deliver(1,{ok=false,kind='login'})
state.broken_ticket=true;state.renewal.callback(true)
expect(state.shown and state.shown.rows==state.cached and #state.jobs==1 and not host.busy_message and not host.mp_catalog_job,
    'failed credential capture after renewal lost the saved catalog')
host,book,deliver=fixture();state.new={};Catalog.start(host,book);deliver();expect(state.saves==1 and #state.shown.rows==0,'valid empty page kept stale entries')
host,book,deliver=fixture();state.cached={};Catalog.start(host,book);deliver(1,{ok=false,kind='verification'})
expect(state.saves==0 and state.shown and #state.shown.rows==0,'saved empty list not restored on failure')
host,book,deliver=fixture();Catalog.start(host,book);deliver(1,{ok=false,kind='login'})
expect(state.renewals==1 and state.renewal.current() and host.mp_catalog_job and not state.shown,'login error did not wait for scoped renewal')
state.renewal.callback(true);expect(#state.jobs==2,'confirmed renewal did not re-read catalog');deliver(2)
expect(state.saves==1 and state.renewals==1,'recovered catalog not saved once')
host,book,deliver=fixture();Catalog.start(host,book);deliver(1,{ok=false,kind='login'});state.renewal.callback(true);deliver(2,{ok=false,kind='login'})
expect(state.renewals==1 and state.saves==0 and state.shown.rows==state.cached,'persistent login error renewed repeatedly')
host,book,deliver=fixture();Catalog.start(host,book);deliver(1,{ok=false,kind='login'});local pending=state.renewal
Catalog.cancel(host);pending.callback(true);expect(state.renewal_cancelled and #state.jobs==1 and state.saves==0,'cancelled renewal restarted catalog')
host,book,deliver=fixture();host._mp_article_list_view=menu;Catalog.start(host,book,{source=menu})
deliver(1,{ok=false,kind='login'});pending=state.renewal
state.offline=true;Catalog.network_disconnected(host);state.offline=false;pending.callback(true)
expect(state.renewal_cancelled and #state.jobs==1 and not state.shown and state.saves==0 and not host.busy_message,
    'disconnect left a renewal running or rebuilt the saved article list')
print('PASS: MP catalog UI scope, cancel, fallback and empty page ('..checks..' checks)')
