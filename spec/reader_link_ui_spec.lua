package.path='./?.lua;'..package.path
local tasks={}
package.preload['ui/uimanager']=function() return {close=function(_ui,widget)
    if widget.onCloseWidget then widget:onCloseWidget() end
end,show=function() end,
    scheduleIn=function(_self,delay,task) assert(delay>=0.1);tasks[#tasks+1]=task end} end
package.preload['weread.ui.cached_chapter_open']=function() return {
    start=function(host,entry,current,task,complete,callbacks)
        host._cached_chapter_open={entry=entry,callbacks=callbacks,finish=function()
            if not host._cached_chapter_open or host._cached_chapter_open.entry~=entry then return end
            host._cached_chapter_open=nil
            if current() then complete(task()) else callbacks.on_stale() end
        end}
        return true
    end,
    cancel=function(host,entry)
        local work=host._cached_chapter_open
        if work and work.entry==entry then host._cached_chapter_open=nil;work.callbacks.on_cancel() end
    end,
} end
package.preload['weread.lib.plugin_util']=function() return {tr=function(text) return text end} end
package.preload['ui/widget/inputdialog']=function() return {new=function(_self,options)
    options.getInputText=function(self) return self.input end
    return options
end} end
local Protocol=require('weread.lib.protocol')
local url=Protocol.reader_url('900001')
local record={reader_url=url,metadata={bookId='900001',title='Synthetic',wordCount=12000}}
local store
package.preload['weread.lib.reader_link_store']=function() return {new=function() return store end} end
local Request=require('weread.ui.reader_link')
local checks=0
local function expect(value,label) checks=checks+1;assert(value,label) end
local function show_list(_host,_title,rows,_empty,options)
    local widget={key_events={},subtitle=options and options.subtitle}
    function widget:switchItemTable(_new_title,items,index,match,subtitle)
        self.item_table,self.subtitle=items,subtitle
        for i,item in ipairs(items) do
            item.idx=i
            if match and item.book_id==match.book_id then index=i end
        end
        self.focus=index or 1
    end
    widget:switchItemTable(nil,rows,1,nil,widget.subtitle)
    function widget:getFocusItem() return self.item_table[self.focus] end
    function widget:getFirstVisibleItemIndex() return 1 end
    return widget
end
local function fixture()
    local state={account='a',epoch=0,online=true,notices={},opened=0,stored=0,cancelled=0,valid=true}
    local auth={vid='900000',epoch=1}
    local settings={get_auth_scope=function() return auth end,auth_scope_matches=function() return state.valid end,
        get=function(_self,key,default) if key=='cookies' then return {wr_vid='900000',wr_skey='synthetic-import-cookie'} end;return default end}
    local jobs={}
    local host={settings=settings,client={},ui={},discovery_epoch=0,
        library_db={accountKey=function() return state.account end},
        isNetworkOnline=function() return state.online end,
        requireLogin=function() state.login=true end,
        showInfo=function(_self,text) state.info=text end,showTransientInfo=function(_self,text) state.notices[#state.notices+1]=text end,
        showBusy=function(self,_text,cancel) self.busy_message={};state.dismiss=cancel end,
        closeBusy=function(self) self.busy_message=nil end,
        closeWeReadUI=function(self) Request.close(self);self.discovery_epoch=self.discovery_epoch+1 end,
        showBookRecord=function(_self,book,options) state.opened=state.opened+1;state.book=book;state.options=options end,
        showInputDialog=function() end,showList=show_list,
        reader_link_worker={start=function(_self,task,callback) jobs[#jobs+1]={task=task,callback=callback};return true end,
            cancel=function() state.cancelled=state.cancelled+1 end}}
    store={find=function() return state.cached end,get=function() return state.cached end,
        list=function(_self,offset) state.offset=offset;return state.list or {books={}} end,
        search=function(_self,query,after) state.search=query;state.cursor=after;return state.results or {books={}} end,
        put=function(_self,value) state.stored=state.stored+1;state.value=value;return state.save_ok~=false end}
    local function deliver(index,value) jobs[index or #jobs].callback(value or record) end
    return host,state,jobs,deliver,auth
end
local function complete_list(host)
    local worker=assert(host._cached_chapter_open)
    worker.finish()
    return host._reader_link_menu
end
local function choose(widget,label)
    for _,item in ipairs(widget.item_table) do if item.text==label then return item.callback() end end
    error('menu item missing: '..label)
end
local host,state,jobs,deliver=fixture()
local auth
expect(Request.start(host,url..'?wvid=discarded') and #jobs==1 and state.stored==0,'new import did not defer work')
deliver()
expect(state.stored==1 and state.opened==1 and state.book.book_id=='900001' and state.book.reader_url==url and state.options.verified_metadata
    and not host.reader_link_context and not host.busy_message,'verified metadata not saved/opened once')
expect(state.value.reader_url==url and not state.book.token,'private sharing data persisted')
for _,change in ipairs({'account','cookie','epoch','document','session','deadline','cancel'}) do
    host,state,jobs,deliver,auth=fixture();assert(Request.start(host,url))
    if change=='account' then state.account='b'
    elseif change=='cookie' then auth.epoch=2
    elseif change=='epoch' then host.discovery_epoch=1
    elseif change=='document' then host.ui.document={}
    elseif change=='session' then host._reader_session_gen=1
    elseif change=='deadline' then host.reader_link_context.started=os.time()-121
    else state.dismiss() end
    deliver()
    expect(#jobs==1 and state.stored==0 and state.opened==0 and not host.reader_link_context and not host.busy_message,'stale import applied: '..change)
end
host,state,jobs,deliver=fixture();assert(Request.start(host,url));local old=jobs[1];assert(Request.start(host,url))
local busy=host.busy_message;old.callback(record)
expect(host.busy_message==busy and host.reader_link_context and state.opened==0,'old callback cancelled new import')
deliver();expect(state.opened==1 and state.stored==1,'latest import lost')
host,state,jobs=fixture();state.cached=record;state.online=false
expect(Request.start(host,url) and #jobs==0 and state.opened==1 and state.stored==0,'offline saved link required network')
host,state,jobs=fixture();state.cached=record;state.online=false
Request.actions(host,'900001',1);choose(host._reader_link_actions,'Refresh imported book')
expect(host._reader_link_actions and state.opened==0 and #jobs==0,'offline refresh did not restore saved actions')
choose(host._reader_link_actions,'Imported books')
complete_list(host)
expect(state.offset==20,'offline refresh lost the import list page')
local pasted=Protocol.reader_url('900001','2')..'?wvid=kept-in-input#chapter'
host,state,jobs=fixture();state.account=nil
host.isNetworkLinkAvailable=function() return false end
host.isNetworkOnline=function() error('offline import blocked on an Internet probe') end
expect(not Request.start(host,pasted,false,2) and host._reader_link_input.input==pasted and not state.login and #jobs==0,
    'offline submission dropped pasted text or asked for login')
host,state,jobs,deliver=fixture();expect(Request.start(host,pasted,false,2))
state.online=false;Request.network_disconnected(host)
local input=assert(host._reader_link_input)
expect(input.input==pasted and not host.reader_link_context and not host.busy_message and state.cancelled==1,
    'disconnect did not cancel the worker and restore pasted text')
Request.network_disconnected(host);deliver()
expect(host._reader_link_input==input and state.opened==0 and state.stored==0 and #jobs==1,
    'repeated disconnect or delayed response changed the restored draft')
input.buttons[2][1].callback();complete_list(host);expect(state.offset==40,'restored draft returned to the wrong list page')
host,state,jobs,deliver=fixture();state.cached=record
expect(Request.start(host,url,true,1));state.online=false;Request.network_disconnected(host);deliver()
local actions=assert(host._reader_link_actions)
expect(#jobs==1 and state.stored==0 and state.opened==0,'interrupted refresh committed metadata')
choose(actions,'Open book');expect(state.opened==1 and #jobs==1,'saved copy could not open after refresh was interrupted')
for _,change in ipairs({'account','cookie','suspend'}) do
    host,state,_,deliver,auth=fixture();expect(Request.start(host,pasted))
    if change=='account' then state.account='b'
    elseif change=='cookie' then auth.epoch=2
    else host._weread_suspended=true end
    Request.network_disconnected(host);deliver()
    expect(not host._reader_link_input and not host.reader_link_context and not host.busy_message and state.stored==0,
        'disconnect restored an obsolete link input: '..change)
end
host,state,jobs,deliver=fixture();state.save_ok=false;assert(Request.start(host,url));deliver()
expect(#jobs==1 and state.opened==0 and state.notices[1]:find('storage',1,true) and not host.reader_link_context
    and host._reader_link_input.input==url,'failed persistence lost the link or reported success')
host,state,jobs,deliver=fixture();assert(Request.start(host,url));deliver(nil,{reader_url=Protocol.reader_url('900002'),metadata={bookId='900002',title='Other'}})
expect(#jobs==1 and state.stored==0 and state.opened==0,'worker result from another link accepted')
host,state,jobs=fixture()
expect(not Request.start(host,'https://evil.test') and state.info and #jobs==0,'invalid URL started worker')
host,state,jobs=fixture();state.account=nil
expect(not Request.start(host,url) and state.login and #jobs==0,'unidentified account persisted imported data')

host,state,jobs=fixture();state.online=false
state.cached=record
local entry={book_id='900001',title='Synthetic'}
state.list={books={entry},has_more=true}
expect(Request.list(host,2) and not host._reader_link_menu and not state.offset,'list read synchronously')
local widget=complete_list(host)
expect(state.offset==40 and #jobs==0 and widget.key_events.ReaderLinkSearch[1][1]=='Menu','list did not stay local or bind its search')
widget.focus=2
widget:onReaderLinkSearch()
local prompt=assert(widget._shelf_popup)
prompt.input='　synthetic ９００００１　'
prompt.buttons[1][2].callback()
local original=widget.item_table
local pending=assert(host._cached_chapter_open)
expect(widget.item_table==original and not state.search,'opening search removed unfiltered results or ran synchronously')
pending.callbacks.on_cancel();host._cached_chapter_open=nil
pending.finish()
expect(widget.item_table==original and not host._reader_link_list_job,'cancelled search replaced current results')
widget:onLeftButtonTap();prompt=assert(widget._shelf_popup);prompt.input='Ｓｙｎｔｈｅｔｉｃ'
prompt.buttons[1][2].callback()
local anchor={imported_at='25',book_id='900001'}
state.results={books={entry},has_more=true,after=anchor}
expect(complete_list(host)==widget and state.search==prompt.input and widget.subtitle==prompt.input,'search did not replace rows in the same menu')
local stale=widget.item_table[2]
choose(widget,'Next batch')
state.results={books={entry},has_more=false}
expect(complete_list(host)==widget and state.cursor==anchor,'next result batch did not use the confirmed cursor')
stale.callback()
expect(not host._reader_link_actions,'stale row opened actions after batch switch')
choose(widget,'Synthetic');choose(host._reader_link_actions,'Refresh imported book')
expect(host._reader_link_actions and #jobs==0,'offline refresh from search performed network work')
choose(host._reader_link_actions,'Imported books')
widget=complete_list(host)
expect(widget.subtitle==prompt.input and state.cursor==anchor,'return after offline refresh lost the filtered batch')
widget:onLeftButtonTap();widget._shelf_popup.buttons[1][1].callback()
expect(complete_list(host)==widget and widget.subtitle=='' and state.offset==40 and widget.focus==2,'clear did not restore the original batch and focus')
widget:onLeftButtonTap();widget._shelf_popup.input='missing';widget._shelf_popup.buttons[1][2].callback()
state.results={books={}}
expect(complete_list(host).item_table[2].text=='No matching books.' and not widget.item_table[2].select_enabled,'empty search did not show no matches')
widget:onLeftButtonTap();widget._shelf_popup.input='other';widget._shelf_popup.buttons[1][2].callback()
state.account='b';complete_list(host)
expect(widget.subtitle=='missing' and not host._reader_link_list_job and #jobs==0,'late search applied after account changed')
print(('reader_link_ui_spec: %d checks'):format(checks))
