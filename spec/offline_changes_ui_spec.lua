package.path='./?.lua;'..package.path
local UI={scheduled={}}
function UI:close(view) if view.onCloseWidget then view:onCloseWidget() end end
function UI:scheduleIn(delay,callback) self.scheduled[callback]=delay end
function UI:unschedule(callback) self.scheduled[callback]=nil end
package.preload['ui/uimanager']=function() return UI end
local pending={}
local Worker={}
function Worker:new() return setmetatable({},{__index=self}) end
function Worker:start(task,done)
    pending[#pending+1]={worker=self,task=task,done=done}
    return true
end
function Worker:cancel() self.cancelled=true end
package.loaded['weread.lib.memory_worker']=Worker
local in_worker=false
local function drain()
    while #pending>0 do
        local job=table.remove(pending,1)
        local ok,result
        if not job.worker.cancelled then in_worker=true;ok,result=pcall(job.task);in_worker=false end
        job.done(ok and result or nil)
    end
end
package.preload['weread.ui.shelf_popup']=function() return {
    current=function(owner,view) return owner._shelf_popup==view end,
    close=function(owner) local view=owner._shelf_popup;owner._shelf_popup=nil;if view then UI:close(view) end end,
    show=function(owner,view,show) owner._shelf_popup=view;if show then show(view) end end,
} end
local state
package.preload['weread.lib.plugin_util']=function() return {tr=function(v) return v end,
    T=function(text,...)
        state.formats=state.formats+1
        for i=1,select('#',...) do text=text:gsub('%%'..i,tostring(select(i,...))) end
        return text
    end} end
local function module(kind)
    return {list=function() state.reads=state.reads+1;if state.error==kind then return nil,'storage' end;return state[kind] end,
        get=function(_host,id)
            assert(in_worker,'entry was rechecked on the interface')
            state.gets=state.gets+1
            if state.get_error==kind then return nil,'storage' end
            for _,v in ipairs(state[kind]) do if v.book_id==id then return v end end end}
end
package.loaded['weread.ui.finish_offline']=module('finished')
package.loaded['weread.ui.membership_offline']=module('members')
package.loaded['weread.ui.shelf_flag_offline']={cancel=function() end,
    started=function() return nil end,
    queue=function(_,kind) return {list=function() return state[kind] or {} end} end,
    get=function(_,id,kind) for _,value in ipairs(state[kind] or {}) do if id==value.book_id then return value end end end,
    action=function(kind,desired)
        if kind=='reading' then return desired and 'Mark as started' or 'Mark as not started' end
        return kind=='pinned' and (desired and 'Pin in WeRead' or 'Unpin in WeRead') or 'Make private'
    end}
local Store=require('weread.lib.thought_edit_store')
function Store:peek()
    assert(in_worker,'note journal was read on the interface')
    local kind=self.marks and 'mark' or 'thought'
    if state.note_error==kind then return nil,'storage' end
    return state[kind] or {phase='idle',account=state.account}
end
package.loaded['ui/widget/confirmbox']={new=function(_,options) return options end}
package.loaded['ui/widget/buttondialog']=package.loaded['ui/widget/confirmbox']
package.loaded['ui/widget/inputdialog']=package.loaded['ui/widget/confirmbox']
for _,kind in ipairs({'mark','thought'}) do
    package.loaded['weread.ui.'..kind..'_editor']={check=function(host,owner,current,redraw,intent)
        assert(not in_worker and current() and owner.id==intent.book_id and owner.account==state.account)
        state.review_kind,state.review_intent=kind,intent
        state[kind]=nil;redraw()
    end,cancel=function() end}
end
for _,name in ipairs({'finish_change','reading_state_change','shelf_flag_change'}) do
    package.loaded['weread.ui.'..name]={pending=function()
        assert(in_worker);state.gets=state.gets+1
        return state[name],state.journal_error==name and 'storage' or nil
    end}
end
local ShelfState=require('weread.ui.shelf_state')
ShelfState.show=function(_host,id,snapshot)
    assert(not in_worker and snapshot.book_id==id and snapshot.account==state.account and not snapshot.book)
    state.selected=id;state.snapshot=snapshot
end
local Changes=require('weread.ui.offline_changes')
local checks=0;local function expect(v,label) checks=checks+1;assert(v,label) end
local function entry(id,kind,phase,time,title)
    return {book_id=id,id=kind..id,phase=phase,created_at=time,before=false,desired=true,title=title}
end
local function fixture()
    state={account='first',reads=0,formats=0,gets=0,finished={entry('41','f','queued',2)},members={entry('42','m','queued',1,'Saved title')}}
    local host={client={},library_db={},ui={document={}},shelf_regular={{bookId='41',title='Shelf title'}},settings={}}
    function host.library_db:accountKey() return state.account end
    function host.library_db:open() end
    function host.library_db:getShelfStatus()
        assert(in_worker,'full status snapshot read on the interface')
        state.gets=state.gets+1
        return {present=false,book={isTop=1,secret=false,token='keep-local'},cached_at=1000}
    end
    function host.settings:get() error('the list loaded every book') end
    function host.settings:get_auth_scope() return state.account end
    function host.settings:auth_scope_matches(scope) return state.account==scope end
    function host:showInfo(message) state.info=message end
    function host:showInputDialog() end
    function host:showBusy(_,cancel) self.busy_message={cancel=cancel} end
    function host:closeBusy() self.busy_message=nil end
    function host:showList(title,items,_,options)
        state.items=items
        return {title=title,item_table=items,page=1,items_per_page=6,onMenuChoice=function(_,item) options.on_choice(item) end,
            onGotoPage=function(menu,page) menu.page=page;return true end,
            getPageNumber=function(menu,index) return math.ceil(index/menu.items_per_page) end,
            getFocusItem=function() return {entry={},idx=2} end,getFirstVisibleItemIndex=function() return 1 end,
            switchItemTable=function(menu,_,rows,index,_,query)
                menu.item_table=rows;state.items=rows;menu.subtitle=query;menu.restored_index=index;menu.restored_focus=menu.itemnumber
            end}
    end
    function host:isNetworkConnected() error('local list must not use network') end
    return host
end
local function shelf_journal(kind,id,desired,phase)
    return {account=state.account,id=kind..'-journal',revision=8,phase=phase or 'pending',
        metadata={book_id=id,before=not desired,desired=desired,kind=kind,position_hash='private-position'}}
end
local function show(host)
    local opened=Changes.show(host);drain()
    state.gets=0
    return opened
end
local host=fixture();host.shelf_view={}
expect(Changes.show(host),'list did not open')
expect(state.reads==0 and state.items[1].text=='Loading offline changes…' and not state.items[1].select_enabled,
    'opening waited for the local queue or allowed selecting an unloaded row')
drain();state.gets=0
expect(state.formats==0 and not rawget(state.items[1],'callback') and getmetatable(state.items[1])==getmetatable(state.items[2]),
    'opening the menu formatted rows or allocated callbacks before display')
expect(#state.items==2 and state.items[1].text=='Saved title' and state.items[2].text=='Shelf title','sort or identity failed')
expect(state.items[1].mandatory=='Add to shelf · Pending sync' and state.items[2].mandatory=='Mark finished · Pending sync','action labels lost')
expect(host.shelf_view._shelf_popup==host._offline_changes_menu,'shelf did not own list')
host._offline_changes_menu:onMenuChoice(state.items[1])
host._offline_changes_menu:onMenuChoice(state.items[1])
expect(#pending==1 and state.gets==0 and not state.selected and not host.busy_message,
    'selection read storage in the interface, repeated a job, or showed an early dialog')
drain()
expect(state.selected=='42' and not host._offline_changes_menu and not rawget(state.items[1],'callback'),
    'native selection did not open current shelf status or allocated a row callback')
expect(state.gets==6 and state.snapshot.present==false and state.snapshot.pinned==true and state.snapshot.private==false
    and state.snapshot.member_offline.desired==true and not state.snapshot.member_offline.id and not next(UI.scheduled),
    'the handoff reread a queue or returned unexpected snapshot fields')
host=fixture();state.members[1].title='';expect(show(host),'missing-title list failed')
expect(state.items[1].text=='Book ID: 42','missing title was guessed')
host=fixture();host.shelf_regular=nil;state.members[1].title=''
state.finished[2]=entry('43','f','queued',3)
host.discovery_state={account='first',books={{bookId='43',title='Current discovery title'}}}
local batches=0
function host.library_db:getShelfTitles(ids)
    batches=batches+1;table.sort(ids)
    assert(table.concat(ids,',')=='41,43','already resolved book was sent to SQLite')
    return {['41']='Cached shelf title'}
end
function host.settings:book_title_lookup() return function(id) if id=='42' then return 'Local priority' end end end
expect(show(host) and batches==1 and state.items[1].text=='Local priority' and state.items[2].text=='Cached shelf title'
    and state.items[3].text=='Current discovery title','batch lookup lost title priority or an available fallback')
host=fixture()
function host.settings:book_title_lookup()
    return function(id) assert(id=='41');return 'Local title' end
end
expect(show(host) and state.items[2].text=='Local title' and state.items[1].text=='Saved title',
    'one-book metadata lookup missed a title or replaced the saved queue label')
host=fixture();state.finished[1].title='Already saved'
local looked_up=false
function host.settings:book_title_lookup() looked_up=true end
expect(show(host) and state.items[2].text=='Already saved' and not looked_up,'all titled requests triggered a metadata scan')
host=fixture();show(host);local stale=state.items[1].callback;state.account='second';stale()
expect(not state.selected,'old-account selection survived account change')
host=fixture();show(host);stale=state.items[1].callback;state.members[1]=entry('42','replacement','queued',1,'New title');stale();drain()
expect(not state.selected and state.info:find('list was refreshed',1,true) and state.items[1].text=='New title','replaced record was selected')
stale();expect(not next(pending) and not state.selected,'superseded callback restarted the list')
host=fixture();show(host);stale=state.items[1].callback;state.members[1].phase='dispatching';stale();drain()
expect(not state.selected and state.items[1].mandatory=='Add to shelf · Needs review',
    'a request whose write may have been sent still appeared as pending')
host=fixture();show(host);state.items[1].callback();state.members[1].created_at=3;drain()
expect(not state.selected and state.items[1].text=='Shelf title','selection applied a retired timestamp')
host=fixture();state.members[1].created_at=9007199254740990;show(host)
expect(state.items[2].offline_record.value.created_at=='9007199254740990','large timestamp was not preserved across the pipe')
state.items[2].callback();drain();expect(state.selected=='42','a valid large timestamp prevented selection')
host=fixture();show(host);stale=state.items[1].callback;state.members={};stale();drain()
expect(not state.selected and state.items[1].text=='Shelf title','completed record was selected')
host=fixture();state.finished={};state.members={};expect(show(host) and state.items[1].text=='No offline changes.','empty list misreported')
host=fixture();state.error='finished'
expect(show(host) and state.items[1].text=='Saved title' and state.items[2].text=='Could not read saved shelf changes.',
    'unreadable queue hid a change from another queue')
host=fixture();show(host);state.get_error='members';state.items[1].callback();drain()
expect(state.info=='Could not read offline changes.' and host._offline_changes_menu and not state.selected,'read error acted on stale item')
host=fixture();state.members[1].phase='dispatching';show(host)
expect(state.items[1].mandatory=='Add to shelf · Needs review','uncertain write was shown as queued')
host=fixture();show(host);stale=state.items[1].callback;Changes.cancel(host);stale()
expect(not state.selected,'closed list retained callback')
host=fixture();Changes.show(host);local worker=host._offline_changes_menu._offline_worker
Changes.cancel(host);drain()
expect(worker.cancelled and not host._offline_changes_menu and state.reads==0,'closing the menu kept its pending read alive')
host=fixture();Changes.show(host);state.account='second';drain()
expect(state.items[1].text=='Loading offline changes…' and not state.items[1].callback,
    'an old-account read displayed its result')
host=fixture();show(host);local menu=host._offline_changes_menu
menu:onMenuChoice(state.items[1]);worker=menu._offline_worker
local notice=menu._offline_notice
expect(UI.scheduled[notice]==.35 and not host.busy_message,'the selection notice was not delayed')
notice();host.busy_message.cancel();drain()
expect(worker.cancelled and host._offline_changes_menu==menu and not state.selected and state.gets==0 and not next(UI.scheduled),
    'cancelling selection closed the list or left the local read active')
menu:onMenuChoice(state.items[1]);drain()
expect(state.selected=='42' and not host._offline_changes_menu,'cancelled selection could not be restarted')
for _,change in ipairs({'close','file','account','suspend'}) do
    host=fixture();host.ui.document.file='first.epub';show(host);menu=host._offline_changes_menu
    menu:onMenuChoice(state.items[1]);local job=assert(table.remove(pending,1))
    in_worker=true;local result=job.task();in_worker=false
    if change=='close' then Changes.cancel(host)
    elseif change=='file' then host.ui.document.file='second.epub'
    elseif change=='account' then state.account='second'
    else host._weread_suspended=true end
    job.done(result)
    expect(not state.selected and not next(UI.scheduled),'stale status opened after '..change)
end
local function note(kind,phase)
    return {account=state.account,id=kind..'-note',revision=4,phase=phase,metadata={book_id='44',
        operation=kind=='mark' and 'bookmark_create' or 'edit',request_hash='private-digest'}}
end
host=fixture();state.mark=note('mark','prepared');state.thought=note('thought','pending')
function host.library_db:getBookTitles(ids)
    assert(in_worker and #ids==1 and ids[1]=='44');return {['44']='Cached notes title'}
end
expect(show(host) and #state.items==4 and state.items[3].text=='Cached notes title'
    and state.items[3].mandatory=='Thought change · Needs review'
    and state.items[4].mandatory=='Bookmark change · Unsent','note recovery did not show with shelf changes')
expect(state.items[3].offline_record.value.metadata==nil and state.items[4].offline_record.value.revision==4,
    'note recovery sent unnecessary journal fields or lost the revision')
menu=host._offline_changes_menu;menu:onMenuChoice(state.items[4]);local note_dialog=menu._shelf_popup
expect(note_dialog.ok_text=='Cancel unsent change' and not state.review_intent,
    'choosing an unsent row cancelled it without confirmation')
note_dialog.ok_callback();drain()
expect(state.review_kind=='mark' and state.review_intent.id=='mark-note' and #state.items==3,'local cancellation did not refresh the list')
menu:onMenuChoice(state.items[3]);note_dialog=menu._shelf_popup;state.account='switched'
note_dialog.ok_callback()
expect(state.review_kind=='mark','note action survived account switch')
Changes.cancel(host)
host=fixture();state.note_error='thought';state.mark=note('mark','pending')
expect(show(host) and #state.items==4 and state.items[3].mandatory=='Bookmark change · Needs review'
    and state.items[4].text=='Could not read saved note changes.','corrupt thought journal hid unrelated work')
host=fixture();state.pinned={entry('42','p','queued',3,'Pin draft')};state.private={entry('41','p','dispatching',4,'Privacy draft')}
expect(show(host) and state.items[3].mandatory=='Pin in WeRead · Awaiting confirmation'
    and state.items[4].mandatory=='Make private · Needs review','saved shelf flags lost their manual review state')
state.items[3].callback();drain()
expect(state.snapshot.book_id=='42' and state.snapshot.pinned_offline.desired==true,'saved pin opened a different request')
host=fixture();state.reading_state_change=shelf_journal('reading','44',true)
expect(show(host) and #state.items==3 and state.items[3].text=='Book ID: 44'
    and state.items[3].mandatory=='Mark as started · Needs review','interrupted started-reading action was hidden')
local journal_row=state.items[3]
expect(journal_row.offline_record.value.position_hash==nil and journal_row.offline_record.value.revision=='8',
    'pending operation exposed request metadata or lost its revision')
journal_row.callback();state.reading_state_change.revision=9;drain()
expect(not state.selected and state.info:find('list was refreshed',1,true)
    and state.items[3].offline_record.value.revision=='9','changed journal was not rechecked')
state.items[3].callback();drain()
expect(state.selected=='44' and state.snapshot.reading_pending and state.snapshot.pending_intent.revision=='9',
    'pending started-reading action opened the wrong shelf status')

host=fixture();state.finished[1].phase='dispatching';state.finished[1].title='Queued and sent'
state.finish_change=shelf_journal('finish','41',true)
state.shelf_flag_change=shelf_journal('pinned','43',false,'prepared')
host.shelf_membership={pending=function()
    assert(in_worker);return {id='membership-journal',revision=4,phase='pending',book_id='45',operation='remove'}
end}
expect(show(host) and #state.items==4 and state.items[2].text=='Queued and sent'
    and state.items[2].mandatory=='Mark finished · Needs review'
    and state.items[3].mandatory=='Remove from shelf · Needs review'
    and state.items[4].mandatory=='Unpin in WeRead · Unsent','journal-only changes were hidden or a sent change was duplicated')
state.items[3].callback();drain()
expect(state.selected=='45' and state.snapshot.membership_pending and state.snapshot.pending_intent.kind=='membership',
    'uncertain membership change did not open its own book')
host=fixture();state.shelf_flag_change=shelf_journal('pinned','CB_import',true)
state.shelf_flag_change.metadata.before='missing'
expect(show(host) and state.items[3].mandatory=='Pin in WeRead · Needs review','missing old pin flag hid a pending change')
host=fixture();state.reading_state_change=shelf_journal('reading','44',true,'prepared')
expect(show(host),'could not open unsent shelf change')
local prepared=state.items[3]
prepared.callback()
expect(host._offline_changes_menu._shelf_popup and host._offline_changes_menu._shelf_popup.ok_text=='Cancel unsent change',
    'an unsent shelf change offered no offline cancellation')
Changes.cancel(host)
host=fixture();state.journal_error='finish_change';state.shelf_flag_change=shelf_journal('private','43',true)
expect(show(host) and #state.items==4 and state.items[3].mandatory=='Make private · Needs review'
    and state.items[4].text=='Could not read saved shelf changes.','one unreadable journal hid other changes')

local position_reads=0
package.loaded['weread.lib.pending_reading_positions']={read=function(_,account)
    assert(in_worker and account=='first','position inventory ran inline or for a changed account')
    position_reads=position_reads+1
    return {rows=state.positions or {{book_id='41',chapter_uid='7',title='Saved position',kind='pending'}},partial=true}
end,cancel_prepared=function(_,scope,row,current)
    assert(in_worker and scope=='first' and row.kind=='unsent' and current(),'unguarded or inline cancellation')
    state.position_cancels=(state.position_cancels or 0)+1
    return state.position_status or 'cancelled'
end,cancel_checkpoint=function(_,scope,row,current)
    assert(in_worker and scope=='first' and row.kind=='pending' and row.checkpoint_cancel_id and current())
    state.ordinary_cancelled=true
    return state.position_status or 'cancelled'
end}
package.loaded['weread.lib.native_position_guard']={new=function()
    local gate={closed=false}
    function gate:valid() return not self.closed end
    function gate:close() self.closed=true end
    state.position_gate=gate
    return gate
end}
host=fixture()
expect(show(host),'could not open offline changes for the position inventory')
menu=host._offline_changes_menu
menu:onLeftButtonTap()
local controls=assert(menu._shelf_popup)
expect(controls.buttons[1][1].text=='Search offline changes' and controls.buttons[2][1].text=='Pending reading positions',
    'the offline menu lost either search or positions')
controls.buttons[2][1].callback();controls.buttons[2][1].callback();menu:onLeftButtonHold()
expect(#pending==1 and position_reads==0 and not menu._shelf_popup,'position scan blocked or repeated')
drain()
local positions=assert(menu._shelf_popup)
expect(positions.title=='Pending reading positions' and #positions.item_table==2
    and positions.item_table[1].text=='Saved position' and positions.item_table[1].mandatory=='Pending sync'
    and not positions.item_table[2].select_enabled,'position inventory lost rows or its partial result')
positions:onMenuChoice(positions.item_table[1])
expect(state.info:find('Chapter ID 7',1,true) and not state.selected,'opening a saved position invoked a write or navigation')
require('weread.ui.shelf_popup').close(menu)
menu:onLeftButtonHold();state.account='switched';drain()
expect(not menu._shelf_popup and position_reads==1,'changed account received a delayed position scan')
Changes.cancel(host)

host=fixture()
state.positions={{book_id='41',chapter_uid='3',title='Saved position',kind='pending',
    checkpoint_cancel_id=string.rep('a',32),resume_stamp=string.rep('b',64)}}
expect(show(host))
menu=host._offline_changes_menu
menu:onLeftButtonHold();drain()
positions=assert(menu._shelf_popup)
expect(positions.item_table[1].mandatory=='Unsent','ordinary owned checkpoint lacked the unsent label')
positions:onMenuChoice(positions.item_table[1])
local ordinary=assert(positions._shelf_popup)
expect(ordinary.ok_text=='Continue on this device' and ordinary.other_buttons[1][1].text=='Cancel unsent change',
    'ordinary cancellation hid the local resume button')
ordinary.other_buttons[1][1].callback()
assert(positions._shelf_popup).ok_callback()
drain()
expect(state.ordinary_cancelled and positions.item_table[1].text=='Could not read some saved reading positions.',
    'ordinary cancellation did not remove only its own row')
Changes.cancel(host)

host=fixture()
state.positions={{book_id='41',chapter_uid='3',title='Saved position',kind='unsent',cancel_stamp=string.rep('a',64)},
    {book_id='41',chapter_uid='7',title='Saved position',kind='pending'},
    {book_id='42',chapter_uid='8',title='Separate book',kind='review'}}
expect(show(host))
menu=host._offline_changes_menu
menu:onLeftButtonHold();drain()
positions=assert(menu._shelf_popup)
positions:onLeftButtonTap()
assert(positions._shelf_popup).buttons[1][1].callback()
local filter=assert(positions._shelf_popup)
function filter:getInputText() return '41' end
filter.buttons[1][2].callback()
local function unsent_prompt()
    positions:onMenuChoice(positions.item_table[1])
    local prompt=positions._shelf_popup
    expect(prompt and prompt.ok_text=='Cancel unsent change','unsent native position has no cancellation')
    return prompt
end
local Popup=require('weread.ui.shelf_popup')
local previous=unsent_prompt();Popup.close(positions);previous.ok_callback()
expect(#pending==0 and not state.position_cancels,'dismissed confirmation cancelled a position')
host._native_direct_position={}
unsent_prompt().ok_callback()
expect(#pending==0 and state.info=='Another synchronization is running. Try again after it finishes.',
    'native position cancellation interrupted an ongoing sync')
host._native_direct_position=nil
state.position_status='changed'
unsent_prompt().ok_callback();drain()
expect(state.position_cancels==1 and state.position_gate.closed and positions.item_table[1].position.kind=='unsent'
    and state.info=='The saved offline position changed. Please open it again.','replacement removed the wrong row')
state.position_status=nil
local confirm=unsent_prompt();confirm.ok_callback();confirm.ok_callback()
positions:onLeftButtonTap()
expect(#pending==1 and not positions._shelf_popup and state.position_cancels==1,
    'duplicate confirmation or search invalidated the worker')
drain()
expect(state.position_cancels==2 and state.position_gate.closed and positions.subtitle=='41'
    and positions.restored_focus==1 and positions.item_table[1].position.kind=='pending',
    'cancelling the unsent journal removed another point or lost the filter')
Changes.cancel(host)

host=fixture()
state.positions={{book_id='41',chapter_uid='3',kind='unsent',cancel_stamp=string.rep('a',64)}}
expect(show(host));menu=host._offline_changes_menu;menu:onLeftButtonHold();drain()
positions=assert(menu._shelf_popup)
unsent_prompt().ok_callback();Popup.close(menu);drain()
expect(state.position_gate.closed and not state.position_cancels and not menu._offline_worker,
    'closing the position inventory allowed a delayed local mutation')
Changes.cancel(host)

host=fixture()
state.positions={{book_id='41',chapter_uid='3',kind='unsent',cancel_stamp=string.rep('a',64)},
    {book_id='42',chapter_uid='7',kind='pending',resume_stamp=string.rep('b',64)}}
local position_open=package.loaded['weread.ui.pending_position_open']
local cached_open=package.loaded['weread.ui.cached_chapter_open']
package.loaded['weread.ui.pending_position_open']={open=function(candidate,owner,account,row,current)
    assert(candidate==host and owner==positions and account==state.account and row.book_id=='42' and current())
    state.complete_local_open=function()
        if current() then state.local_opened=true end
    end
end}
package.loaded['weread.ui.cached_chapter_open']={cancel=function(candidate,owner)
    assert(candidate==host and owner==positions)
    state.local_open_cancelled=true
end}
expect(show(host));menu=host._offline_changes_menu;menu:onLeftButtonHold();drain()
positions=assert(menu._shelf_popup);positions.items_per_page=1
positions:onMenuChoice(positions.item_table[2])
expect(not positions._shelf_popup,'an offscreen saved position accepted selection')
local retired_confirmation=unsent_prompt()
positions:onGotoPage(2);positions:onGotoPage(1)
retired_confirmation.ok_callback()
expect(#pending==0 and not positions._shelf_popup,'paging away did not retire an old cancellation confirmation')
unsent_prompt().ok_callback()
positions:onGotoPage(2);positions:onGotoPage(1);drain()
expect(state.position_gate.closed and not state.position_cancels and not menu._offline_worker,
    'paging away let a cancellation worker change the previous page')
positions:onGotoPage(2)
positions:onMenuChoice(positions.item_table[2]);positions._shelf_popup.ok_callback()
assert(state.complete_local_open)
state.local_open_cancelled=nil
positions:onGotoPage(1);positions:onGotoPage(2);state.complete_local_open()
expect(state.local_open_cancelled and not state.local_opened,'a retired archive check could still navigate the reader')
positions:onMenuChoice(positions.item_table[2]);positions._shelf_popup.ok_callback()
positions:onGotoPage(2);state.complete_local_open()
expect(state.local_opened,'reselecting the visible position no longer opens the reader')
Changes.cancel(host)
package.loaded['weread.ui.pending_position_open']=position_open
package.loaded['weread.ui.cached_chapter_open']=cached_open

host=fixture()
state.positions={{book_id='41',chapter_uid='3',kind='review',review_stamp=string.rep('a',64)},
    {book_id='42',chapter_uid='7',kind='review'}}
package.loaded['weread.ui.native_position_review']={open_inventory=function(candidate,owner,record,selected,archived)
    assert(candidate==host and owner==positions and selected() and record==state.positions[1])
    state.inspect_archive=archived
end,close_inventory=function(candidate,owner)
    assert(candidate==host and owner==positions)
    state.inspect_closed=true
end}
expect(show(host));menu=host._offline_changes_menu;menu:onLeftButtonHold();drain()
positions=assert(menu._shelf_popup)
positions:onMenuChoice(positions.item_table[2])
expect(not state.inspect_archive and state.info:find('Chapter ID 7',1,true),'standard review row invoked native journal')
positions:onMenuChoice(positions.item_table[1])
expect(state.inspect_archive and #positions.item_table==3,'pending native row did not open cloud review')
state.inspect_archive()
expect(#positions.item_table==2 and positions.item_table[1].position.book_id=='42','archive removed more than the chosen native row')
Changes.cancel(host)
expect(state.inspect_closed,'closing the inventory did not cancel the owned review')
package.loaded['weread.ui.native_position_review']=nil

local function search(list,keyword)
    list:onOfflineBookSearch()
    local input=assert(list._shelf_popup)
    function input:getInputText() return keyword end
    input.buttons[1][keyword=='' and 1 or 2].callback()
end
host=fixture();state.thought=note('thought','prepared');state.note_error='mark'
function host.library_db:getBookTitles() return {['44']='Cached notes title'} end
expect(show(host),'could not open changes for offline search')
menu=host._offline_changes_menu
local unfiltered_row=state.items[1]
search(menu,'\227\128\128shelf 41 ')
expect(#state.items==2 and state.items[1].text=='Shelf title' and menu.subtitle=='shelf 41' and not state.items[2].select_enabled,
    'offline search did not combine title and identifier or lost partial state')
menu:onMenuChoice(unfiltered_row);drain()
expect(not state.selected and not state.info,'a filtered-away change could still be selected')
search(menu,'cached 44')
expect(#state.items==2 and state.items[1].mandatory=='Thought change · Unsent','search did not locate saved note metadata')
menu:onMenuChoice(state.items[1])
expect(menu._shelf_popup and menu._shelf_popup.ok_text=='Cancel unsent change' and not state.review_intent,
    'a filtered unsent note skipped confirmation or lost its action')
require('weread.ui.shelf_popup').close(menu)
search(menu,'no matching book')
expect(state.items[1].text=='No matching books.' and not state.items[1].select_enabled,'search did not distinguish no matches')
search(menu,'')
expect(#state.items==4 and menu.subtitle=='' and menu.restored_index==2 and menu.restored_focus==2,
    'clearing did not restore the unfiltered menu selection')
menu:onMenuChoice(unfiltered_row);drain()
expect(not state.selected,'restored display reactivated a retired callback')
menu:onLeftButtonHold();drain();positions=assert(menu._shelf_popup)
local position_item=positions.item_table[1]
search(positions,'saved 41')
expect(positions.item_table[1].text=='Saved position' and positions.subtitle=='saved 41','position lookup missed a title and ID match')
positions:onMenuChoice(position_item)
expect(not state.info,'a position removed by repaint could act on old rows')
positions:onMenuChoice(positions.item_table[1])
expect(state.info:find('Chapter ID 7',1,true),'a filtered reading position did not preserve its details')
positions:onLeftButtonTap()
assert(positions._shelf_popup).buttons[2][1].callback()
local status_picker=assert(positions._shelf_popup)
expect(status_picker.buttons[2][1].text=='Pending sync' and status_picker.buttons[4][1].text=='Needs review')
local same_rows=positions.item_table
state.account='second'
status_picker.buttons[4][1].callback()
expect(positions.item_table==same_rows and positions._shelf_popup==status_picker,
    'an old-account status picker changed the current list')
Changes.cancel(host)
print('offline_changes_ui_spec: '..checks..' checks')
