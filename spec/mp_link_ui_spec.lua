package.path='./?.lua;'..package.path
local state
package.preload['ui/uimanager']=function() return {close=function(_self,widget)
    widget.closed=true;if widget.onCloseWidget then widget:onCloseWidget() end
end} end
package.preload['ui/widget/inputdialog']=function() return {new=function(_self,options)
    options.getInputText=function(self) return self.input end;return options
end} end
package.preload['weread.lib.plugin_util']=function() return {tr=function(value) return value end} end
package.preload['weread.lib.mp_link']=function() return {MAX_RESULT=65536,
    capture=function(_settings,url) if url=='valid' then return {source=url} end end,
    matches=function() return not state.changed end,
    title=function(value) return type(value)=='string' and value end,
    read=function() return {ok=true,book_id='MP_WXS_42',review_id='MP_WXS_42_article_1',title='Article title'} end} end
package.preload['weread.lib.mp_link_store']=function() return {
    identity=function(book,review) return book=='MP_WXS_42' and review=='MP_WXS_42_article_1' end,
    add=function(_db,account,book,review,title) state.saves=state.saves+1;state.rows={{book_id=book,review_id=review,title=title}};return account==state.account and not state.store_error end,
    list_saved=function(_db,account)
        state.reads=state.reads+1
        if account~=state.account then return end
        local rows={}
        for index,row in ipairs(state.rows) do rows[index]={book_id=row.book_id,review_id=row.review_id,title=row.title} end
        return rows
    end,
    list=function(_db,account) return account==state.account and state.rows end} end
package.preload['weread.lib.content']=function() return {mp_article_cached_path=function() return state.cached and '/cached' end} end
package.preload['weread.ui.mp_record_recovery']=function() return {open=function(_host,_book,_article,_path,options)
    assert(options.context_valid());state.opened=true
end} end
package.preload['weread.ui.cached_chapter_open']=function() return {
    stamp=function(path) return path and (state.stamp or 'stable') end,
    start=function(_host,job,current,task,done,options)
        state.local_job={job=job,current=current,task=task,done=done,options=options};return true
    end,
    cancel=function(_host,job)
        local active=state.local_job
        if not active or active.job~=job then return end
        state.local_job=nil;active.options.on_cancel()
    end,
} end
package.preload['weread.ui.shelf_state']=function() return {show=function(_host,id) state.managed=id end} end
local Module=require('weread.ui.mp_link')
local n=0
local function expect(value,label) n=n+1;assert(value,label) end
local function fixture()
    state={account='one',rows={},jobs={},saves=0,reads=0,alive=true,books={},focus=1}
    local host={settings={get=function(_self,key,default) if key=='books' then return state.books end;return default end},
        library_db={accountKey=function() return state.account end,getBookTitles=function() return state.account_titles or {} end},client={},
        isNetworkConnected=function() return not state.offline end,showOffline=function() state.notice='offline' end,
        showBusy=function(self,_text,cancel) self.busy_message={};state.dismiss=cancel end,
        closeBusy=function(self) self.busy_message=nil end,showInfo=function(_self,text) state.notice=text end,
        showList=function(_self,_title,items)
            state.items=items
            return {item_table=items,getFocusItem=function() return {entry=true,idx=state.focus} end,
                getFirstVisibleItemIndex=function() return 1 end,
                switchItemTable=function(self,_new_title,updated,position,_match,query)
                    state.items,self.item_table,state.position,state.query=updated,updated,position,query
                end}
        end,
        showInputDialog=function(_self,dialog) state.dialog=dialog end,
        downloadMPArticleAndRead=function() state.downloaded=true end,
        mp_link_worker={start=function(_self,task,callback) state.jobs[#state.jobs+1]={task=task,callback=callback};return not state.start_error end,
            cancel=function() state.cancelled=true end}}
    local function current() return state.alive end
    local function deliver(result) local job=state.jobs[#state.jobs];job.callback(result or job.task()) end
    return host,current,deliver
end
local function deliver_local()
    local job=assert(state.local_job);state.local_job=nil
    if job.current() then job.done(job.task()) else job.options.on_stale() end
end
local host,current,deliver=fixture()
expect(Module.start(host,{},current,'valid'),'lookup did not start');deliver()
expect(state.reads==0 and not state.items and state.local_job,'imported rows were read before the background runner');deliver_local()
expect(state.saves==1 and #state.items==1 and state.items[1].text=='Article title' and not host.mp_link_job and not host.busy_message,'lookup did not save title and show')
state.items[1].callback();deliver_local();expect(state.downloaded,'selected article did not enter native download')
state.downloaded=nil;state.cached=true;state.items[1].callback();deliver_local();expect(state.opened and not state.downloaded,'cache not reopened')
local old_item=state.items[1];host._mp_link_menu.onCloseWidget(host._mp_link_menu);state.opened=false;old_item.callback()
expect(not state.opened and not state.downloaded,'closed article list remained active')
Module.accounts(host,{},current);expect(#state.items==1 and state.items[1].post_text=='Article title','imported account missing')
state.items[1].callback();expect(state.managed=='MP_WXS_42','account status not opened')
local old_account=state.items[1];state.managed=nil;state.account='two';old_account.callback();expect(not state.managed,'stale account action remained active')
for _,change in ipairs({'account','view','credentials','expired'}) do
    host,current,deliver=fixture();Module.start(host,{},current,'valid')
    if change=='account' then state.account='two' elseif change=='view' then state.alive=false
    elseif change=='credentials' then state.changed=true else host.mp_link_job.started=os.time()-121 end
    deliver();expect(state.saves==0 and not state.items and not host.mp_link_job,'stale request committed: '..change)
end
host,current,deliver=fixture();Module.start(host,{},current,'valid');state.dismiss();deliver()
expect(state.saves==0 and not host.mp_link_job,'cancelled request committed')
host,current,deliver=fixture();Module.start(host,{},current,'valid');deliver({ok=true,book_id='bad',review_id='bad'})
expect(state.saves==0 and state.notice,'untrusted worker result saved')
host,current,deliver=fixture();state.store_error=true;Module.start(host,{},current,'valid');deliver()
expect(state.notice and not state.items,'storage failure opened article')
host,current=fixture();expect(not Module.start(host,{},current,'bad') and state.notice,'bad URL started')

host,current=fixture()
local owner={}
state.offline=true
state.rows={{book_id='MP_WXS_42',review_id='MP_WXS_42_article_1',title='Original title'},
    {book_id='MP_WXS_86',review_id='MP_WXS_86_second',title='Pepper notes'},
    {book_id='MP_WXS_43',review_id='MP_WXS_43_third',title='Maps'}}
state.books={MP_WXS_42={title='Kitchen Journal',mp_articles={{reviewId='MP_WXS_42_article_1',title='Café bread'}}},
    MP_WXS_86={title='Foreign Journal',_library_account_key='two',mp_articles={{reviewId='MP_WXS_86_second',title='Wrong title'}}}}
state.account_titles={MP_WXS_42='Local Journal'}
expect(Module.list(host,owner,current) and state.local_job and state.reads==0,'list read did not leave the UI thread')
deliver_local()
local menu=host._mp_link_menu
expect(owner._shelf_popup==menu and #state.items==3 and state.items[1].text=='Café bread'
    and state.items[1].post_text=='Local Journal' and state.items[2].post_text=='Public Account',
    'verified display titles missing or foreign metadata exposed')
state.focus=3;local former=state.items[1]
menu:onImportedArticleSearch();state.dialog.input='bread JOURNAL article_1';state.dialog.buttons[1][2].callback()
expect(#state.items==1 and state.items[1].text=='Café bread' and state.reads==1,'title, public account and ID did not match together')
former.callback();expect(not state.local_job,'an action from the old rows survived a filter')
state.items[1].callback();deliver_local()
expect(not state.downloaded and state.notice=='This article is not saved on this device. Connect to download it.','offline cache miss started a download')
state.cached=true;state.items[1].callback();deliver_local();expect(state.opened,'filtered row could not open saved article')
menu:onImportedArticleSearch();state.dialog.buttons[1][1].callback()
expect(#state.items==3 and state.query=='' and state.position==3,'clearing search did not restore the original selection')
menu:onImportedArticleSearch();state.dialog.input='Journal Maps';state.dialog.buttons[1][2].callback()
expect(#state.items==1 and not state.items[1].select_enabled,'terms matched across different articles')
menu:onImportedArticleSearch();local stale=state.dialog;state.account='two'
stale.input='Pepper';stale.buttons[1][2].callback()
expect(not state.items[1].select_enabled,'search crossed an account change')
Module.cancel(host);expect(not host._mp_link_menu and not owner._shelf_popup and not menu._shelf_popup,'closing left a popup attached')

host,current=fixture();Module.list(host,{},current);Module.cancel(host)
expect(not state.local_job and not host._mp_link_list_job and not host._mp_link_menu and state.reads==0,'opening list was not cancellable')
host,current=fixture();Module.list(host,{},current);state.alive=false;deliver_local()
expect(not host._mp_link_list_job and not host._mp_link_menu and state.reads==0,'late list opened over another view')
print('PASS: imported article UI ('..n..' checks)')
