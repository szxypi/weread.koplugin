package.path='./?.lua;'..package.path
local UI={show=function() end,close=function(_,view) if view.onCloseWidget then view:onCloseWidget() end end,
    nextTick=function(_,callback) callback() end}
function UI:scheduleIn(delay,callback) assert(delay==.35);self.notice=callback end
function UI:unschedule(callback) if self.notice==callback then self.notice=nil end end
package.preload['ui/uimanager']=function() return UI end
package.preload['ui/widget/inputdialog']=function() return {new=function(_,data)
    function data:getInputText() return self.input end;return data
end} end
package.preload['weread.lib.plugin_util']=function() return {tr=function(v) return v end,T=function(value,...)
    local args={...};return (value:gsub('%%(%d+)',function(n) return tostring(args[tonumber(n)] or '') end))
end} end
local mark={schema=1,book_id='1',updated={{bookmarkId='m1',markText='Needle in original',type=1}},chapters={}}
local thought={schema=1,book_id='2',reviews={{reviewId='t2',content='Another needle'}}}
local snapshots={marks={['1']=mark},thoughts={['2']=thought}}
package.preload['weread.lib.my_cloud_marks_store']=function()
    local store={MAX_BOOKS=64}
    function store:new(_,_,variant)
        local rows=snapshots[variant or 'marks']
        return {list_ids=function() local ids={};for id in pairs(rows) do ids[#ids+1]=id end;return ids end,
            read=function(_,id) return rows[id] end}
    end
    function store.with_read_snapshot(library,codec,task)
        return task(store:new(library,codec),store:new(library,codec,'thoughts'))
    end
    return store
end
package.preload['weread.ui.my_cloud_marks']=function()
    return {open_saved=function(host,book,kind,note,_,valid,done)
        if not valid() then return false end
        done(host:open_saved(book,kind,note));return true
    end,cancel_saved=function() end}
end
local Search=require('weread.ui.notebook_search')
local function setup()
    UI.notice=nil
    local state={current=true,notices={},online_calls=0,cancelled=0}
    local owner={value={books={{bookId='1',title='First book'},{bookId='2',title='Second book'}}},menu={}}
    local host={settings={},client={},library_db={}}
    function host.settings:get_book() return nil end
    function host:showInfo(text) state.notices[#state.notices+1]=text end
    function host:showInputDialog(dialog) UI:show(dialog) end
    function host:showBusy(_,cancel) self.busy_message={cancel=cancel} end
    function host:closeBusy() self.busy_message=nil end
    function host:showList(title,items,_,options)
        local menu={title=title,item_table=items,subtitle=options.subtitle,left_icon=options.left_icon,page=1}
        menu.onGotoPage=function(widget,page) widget.page=page end
        state.result=menu
        return menu
    end
    function host:open_saved(id,kind,note)
        local snapshot=snapshots[kind][id]
        for _,row in ipairs(snapshot and (snapshot.updated or snapshot.reviews) or {}) do
            if (row.bookmarkId or row.reviewId)==note then
                state.opened=id;state.opened_note=note;state.opened_kind=kind
                self._my_marks_owner={menu={onCloseWidget=function() self._my_marks_owner=nil end}}
                return true
            end
        end
        return false
    end
    package.loaded['weread.lib.memory_worker']={new=function() return {start=function(_,task,callback)
        state.task,state.callback=task,callback;return true end,cancel=function() state.cancelled=state.cancelled+1 end} end}
    local function current() return state.current end
    return host,owner,state,current
end
local function start(host,owner,state,current,term,filter)
    assert(Search.prompt(host,owner,current));local dialog=owner.menu._shelf_popup
    local button=filter and dialog.buttons[2][filter=='marks' and 1 or 2] or dialog.buttons[1][2]
    dialog.input=term;button.callback();assert(state.task and UI.notice and not host.busy_message)
    state.callback(state.task());assert(not host.busy_message and not UI.notice)
    return assert(state.result)
end
local host,owner,state,current=setup()
local menu=start(host,owner,state,current,'  NEEDLE ')
assert(#menu.item_table==5 and menu.item_table[1].select_enabled==false and menu.item_table[2].select_enabled==false and menu.item_table[3].select_enabled==false)
assert(menu.item_table[4].text=='Needle in original' and menu.item_table[4].mandatory:find('First book',1,true)
    and menu.item_table[5].text=='Another needle' and menu.item_table[5].mandatory:find('Second book',1,true))
assert(state.online_calls==0 and owner.menu._shelf_popup==menu)
menu.item_table[5].callback()
local child=assert(host._my_marks_owner)
assert(state.opened=='2' and state.opened_note=='t2' and owner.menu._shelf_popup==menu
    and menu._shelf_popup==child.menu and owner.child==child,'opening a saved note discarded the search results or book context')
menu.item_table[4].callback();assert(state.opened=='2','a result opened over the current note')
UI:close(child.menu)
assert(owner.menu._shelf_popup==menu and not menu._shelf_popup and not owner.child,
    'closing the note did not return to the same results or retained the closed note')
menu.item_table[4].callback();assert(state.opened=='1' and state.opened_note=='m1')
UI:close(menu)
assert(not owner.menu._shelf_popup and not host._my_marks_owner and not owner.child,'closing results left an orphaned note')
menu.item_table[5].callback();assert(state.opened=='1','closed results callback opened a stale note')
host,owner,state,current=setup();menu=start(host,owner,state,current,'needle')
snapshots.marks['1']=nil;menu.item_table[4].callback()
assert(not state.opened and #state.notices==1 and owner.menu._shelf_popup==menu,'removed cache replaced the results or triggered a stale open')
snapshots.marks['1']=mark
host,owner,state,current=setup();assert(Search.prompt(host,owner,current));local dialog=owner.menu._shelf_popup
dialog.input='   ';dialog.buttons[1][2].callback();assert(owner.menu._shelf_popup==dialog and #state.notices==1)
dialog.input='needle';dialog.buttons[1][2].callback();local late=state.callback
state.current=false;late(state.task());assert(not state.result and not host.busy_message,'changed owner accepted results')
host,owner,state,current=setup();assert(Search.prompt(host,owner,current));dialog=owner.menu._shelf_popup
dialog.input='needle';dialog.buttons[1][2].callback();late=state.callback;UI.notice();host.busy_message.cancel();late(state.task())
assert(not state.result and not owner.note_search_job and state.cancelled>0,'cancelled search returned late results')
host,owner,state,current=setup();assert(Search.prompt(host,owner,current));dialog=owner.menu._shelf_popup
dialog.input='needle';dialog.buttons[1][2].callback();late=state.callback
local other_popup={};owner.menu._shelf_popup=other_popup;late(state.task())
assert(owner.menu._shelf_popup==other_popup and not state.result and not UI.notice and not host.busy_message,
    'a search result replaced a newer popup')
local many={};for i=1,205 do many[i]={bookmarkId='i'..i,markText='matching note'} end
snapshots.marks['1']={updated=many,chapters={}};snapshots.thoughts['2']=nil
host,owner,state,current=setup()
owner.value.books={}
local title_reads=0
function host.settings:get_book(id)
    assert(id=='1');title_reads=title_reads+1
    return {title='Book outside the notebook catalog'}
end
menu=start(host,owner,state,current,'matching')
assert(title_reads==1,'result titles were loaded more than once for a book')
local function find_row(view,label) for _,row in ipairs(view.item_table) do if row.text==label then return row end end end
assert(find_row(menu,'More results') and not find_row(menu,'Previous results'))
find_row(menu,'More results').callback()
assert(owner.menu._shelf_popup==menu,'requesting the next batch removed the previous results')
local next_result=state.callback
UI.notice();host.busy_message.cancel();next_result(state.task())
assert(owner.menu._shelf_popup==menu and not owner.note_search_job,'cancelling pagination replaced the previous results')
find_row(menu,'More results').callback();state.callback(state.task());menu=state.result
assert(find_row(menu,'Previous results') and not find_row(menu,'More results'))
local found={};for _,row in ipairs(menu.item_table) do if row.saved_note_id then found[#found+1]=row.saved_note_id end end
assert(#found==5 and found[1]=='i201' and found[5]=='i205')
assert(title_reads==2,'a new batch did not read the current title once')
find_row(menu,'Previous results').callback();state.callback(state.task());menu=state.result
assert(find_row(menu,'More results'))
find_row(menu,'More results').callback();many[10].markText='no match';state.callback(state.task())
assert(state.notices[#state.notices]=='Saved notes changed. Search again to see current results.' and owner.menu._shelf_popup==menu)
find_row(menu,'More results').callback();next_result=state.callback
UI:close(menu);next_result(state.task())
assert(not owner.menu._shelf_popup and not owner.note_search_job and not UI.notice,'closing results reopened a pending batch')
snapshots.marks['1']=mark;snapshots.thoughts['2']=thought
host,owner,state,current=setup()
mark.updated[2]={bookmarkId='bookmark',type=0,markText='Bookmark with needle'}
menu=start(host,owner,state,current,'needle','marks')
assert(menu.subtitle=='Highlights and bookmarks' and #menu.item_table==5 and menu.item_table[4].saved_note_id=='m1'
    and menu.item_table[4].mandatory=='Highlight · First book' and menu.item_table[5].saved_note_id=='bookmark'
    and menu.item_table[5].mandatory=='Bookmark · First book')
menu.item_table[5].callback();assert(state.opened_kind=='marks' and state.opened_note=='bookmark')
UI:close(menu)
menu=start(host,owner,state,current,'needle','thoughts')
assert(menu.subtitle=='Thoughts' and #menu.item_table==4 and menu.item_table[4].saved_note_id=='t2')
menu.item_table[4].callback();assert(state.opened_kind=='thoughts' and state.opened_note=='t2')
UI:close(menu)
menu=start(host,owner,state,current,'needle')
assert(menu.subtitle==nil and #menu.item_table==6,'a new search did not default to all notes')
UI:close(menu)
mark.updated[2]=nil

host,owner,state,current=setup()
local many_thoughts={}
for i=1,205 do many_thoughts[i]={reviewId='q'..i,content='matching note'} end
snapshots.marks['1']={updated=many,chapters={}}
snapshots.thoughts['2']={reviews=many_thoughts}
menu=start(host,owner,state,current,'matching','thoughts')
find_row(menu,'More results').callback()
assert(owner.menu._shelf_popup==menu)
local found_batch=state.task()
assert(found_batch.filter=='thoughts' and #found_batch.items==5 and found_batch.items[1].item_id=='q201')
found_batch.items[1].kind='marks';state.callback(found_batch)
assert(owner.menu._shelf_popup==menu and state.notices[#state.notices]=='Could not search saved notes.',
    'a response with a note outside the selected filter replaced the current results')
find_row(menu,'More results').callback();state.callback(state.task());menu=state.result
assert(menu.subtitle=='Thoughts' and find_row(menu,'Previous results') and not find_row(menu,'More results'))
find_row(menu,'Previous results').callback();state.callback(state.task())
assert(state.result.subtitle=='Thoughts' and find_row(state.result,'More results'))

local function enter(input)
    local default
    for _,row in ipairs(input.buttons) do
        for _,button in ipairs(row) do
            if button.is_enter_default then assert(not default);default=button end
        end
    end
    return assert(default)
end
local function only_note(view,id)
    local total=0
    for _,item in ipairs(view.item_table) do
        if item.saved_note_id then assert(item.saved_note_id==id);total=total+1 end
    end
    return total==1
end

many_thoughts[205].content='matching note revised'
many[205].markText='matching note revised in mark'
menu=state.result
find_row(menu,'More results').callback();state.callback(state.task());menu=state.result
menu:onGotoPage(2);menu.itemnumber=6
local before=state.task
assert(menu.left_icon=='appbar.search' and menu:onLeftButtonTap())
local refinement=assert(menu._shelf_popup)
assert(refinement.input=='matching' and enter(refinement).text=='Search thoughts')
refinement.input='unsubmitted';refinement.buttons[1][1].callback()
assert(owner.menu._shelf_popup==menu and not menu._shelf_popup and state.task==before
    and menu.page==2 and menu.itemnumber==6 and find_row(menu,'Previous results'),
    'closing refinement changed the original batch or focus')

menu:onLeftButtonTap();refinement=assert(menu._shelf_popup);refinement.input='revised';enter(refinement).callback()
assert(owner.note_search_job and owner.menu._shelf_popup==menu and menu.page==2 and menu.itemnumber==6)
local interrupted=state.callback
UI.notice();host.busy_message.cancel();interrupted(state.task())
assert(owner.menu._shelf_popup==menu and menu.page==2 and menu.itemnumber==6
    and not owner.note_search_job and not host.busy_message,'cancelled refinement replaced the old results')

menu:onLeftButtonTap();refinement=assert(menu._shelf_popup)
local old_submit=enter(refinement).callback
before=state.task
menu:onGotoPage(1);menu:onGotoPage(2);old_submit()
assert(not menu._shelf_popup and state.task==before and not owner.note_search_job,
    'changing result page while refining accepted a stale action')
menu:onLeftButtonTap();refinement=assert(menu._shelf_popup);refinement.input='revised';enter(refinement).callback()
interrupted=state.callback
menu:onGotoPage(1);interrupted(state.task())
assert(owner.menu._shelf_popup==menu and not owner.note_search_job,
    'a refinement from a different page replaced the current results')

menu:onLeftButtonTap();refinement=assert(menu._shelf_popup);refinement.input='revised';enter(refinement).callback()
assert(state.task().filter=='thoughts')
state.callback(state.task());local refined=state.result
assert(refined~=menu and owner.menu._shelf_popup==refined and menu._shelf_closed
    and refined.subtitle=='Thoughts' and only_note(refined,'q205')
    and not find_row(refined,'Previous results'),'refinement lost its filter or reused the old cursor')
menu:onLeftButtonTap()
assert(not menu._shelf_popup,'retired results opened a refinement popup')
refined:onLeftButtonTap();refinement=assert(refined._shelf_popup)
assert(refinement.input=='revised')
refinement.buttons[2][1].callback();state.callback(state.task());menu=state.result
assert(menu.subtitle=='Highlights and bookmarks' and only_note(menu,'i205'),
    'explicitly changing scope while refining reused the previous filter')
menu:onLeftButtonTap();refinement=assert(menu._shelf_popup)
assert(enter(refinement).text=='Search marks')
before=state.task;state.current=false;enter(refinement).callback()
assert(state.task==before and not owner.note_search_job,'a refinement submitted for a retired account')
print('PASS: cross-book note search UI, saved scope, refinement and cancellation')
