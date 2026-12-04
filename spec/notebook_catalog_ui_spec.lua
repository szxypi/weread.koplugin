package.path='./?.lua;'..package.path
local UI={close=function(_self,view) view.closed=true;if view.onCloseWidget then view:onCloseWidget() end end,
    show=function(self,view) self.top=view end,nextTick=function(_self,callback) callback() end,pending={}}
function UI:scheduleIn(delay,callback) self.pending[callback]=delay end
function UI:unschedule(callback) self.pending[callback]=nil end
package.preload['ui/uimanager']=function() return UI end
package.preload['ui/widget/buttondialog']=function() return {new=function(_self,data) return data end} end
package.preload['ui/widget/confirmbox']=function() return {new=function(_self,data) return data end} end
package.preload['ui/widget/inputdialog']=function() return {new=function(_self,data)
    function data:getInputText() return self.input end
    return data
end} end
package.preload['weread.lib.plugin_util']=function()
    return {tr=function(value) return value end,T=function(value,id) return (value:gsub('%%1',id)) end}
end
local Data=require('weread.lib.notebook_catalog');local Store=require('weread.lib.notebook_catalog_store')
local Saved=require('weread.lib.my_cloud_marks_store')
local Catalog=require('weread.ui.notebook_catalog')
local checks=0
local function expect(value,label) checks=checks+1;assert(value,label) end
local function snapshot() return {schema=1,fetched_at=1000,books={{bookId='900001',title='Synthetic book',author='Author',noteCount=2,reviewCount=1,bookmarkCount=3},
    {bookId='unsupported',title='Unsupported',author=''}}} end
local function fixture(saved)
    local value={account='account',scope={vid='900000',epoch=1},online=false,saved=saved,has_saved_notes=false,notices={},writes=0,valid=true,revision=1}
    local host={_reader_session_gen=1,ui={document={}},settings={},client={}}
    host.settings.get_auth_scope=function() return value.scope end
    host.settings.auth_scope_matches=function(_self,scope) return value.valid and scope==value.scope end
    host.library_db={accountKey=function() return value.account end}
    host.closeWeReadUI=function(self) Catalog.cancel(self);self.discovery_epoch=(self.discovery_epoch or 0)+1 end
    host.cancelMyCloudMarks=function(self) self._my_marks_owner=nil;value.child_closed=true end
    for _,entry in ipairs({'showMyCloudMarks','showMyCloudThoughts','showMyCloudBookmarks'}) do
        host[entry]=function(self,id,options)
            assert(options.current() and options.source==self._notebook_menu)
            value.opened={entry,id};self._my_marks_owner={};options.on_open(self._my_marks_owner)
        end
    end
    host.isNetworkOnline=function() return value.online end
    host.isNetworkLinkAvailable=function()
        value.link_checks=(value.link_checks or 0)+1;return value.online
    end
    host.showInfo=function(_self,text) value.notices[#value.notices+1]=text end;host.showOffline=host.showInfo
    host.showInputDialog=function(_self,dialog) UI:show(dialog) end
    host.showList=function(_self,title,items,_empty,options)
        return {item_table=items,title=title,switchItemTable=function(self,_title,rows,index)
                self.item_table=rows;self.focus_index=index
            end,
            onMenuSelect=function(_menu,item)
                if item.select_enabled~=false then
                    if options.on_choice then options.on_choice(item)
                    elseif item.callback then item.callback() end
                end
            end}
    end
    host.showBusy=function(self,_text,cancel) self.busy_message={cancel=cancel} end
    host.closeBusy=function(self) self.busy_message=nil end
    Store.new=function() return {read=function()
        assert(value.reading_cache,'notebook cache read on the interface')
        value.cache_reads=(value.cache_reads or 0)+1;return value.saved
    end,write=function(_self,row)
        if value.save_fail then return false end;value.saved=row;value.writes=value.writes+1;return true end} end
    Saved.has_saved_snapshots=function(library)
        assert(library==host.library_db and value.reading_cache,'saved notes checked outside their account worker')
        value.saved_note_checks=(value.saved_note_checks or 0)+1
        return value.has_saved_notes
    end
    Data.capture=function() if value.native_missing then return nil end;return {native={scope=value.scope,revision=value.revision,credentials={}},base_revision='a'} end
    Data.matches=function(_settings,access) return access.native.revision==value.revision and value.valid end
    Data.validate=function(_client,row) assert(type(row)=='table' and row.schema==1);return row end
    package.loaded['weread.lib.memory_worker']={new=function(_self,options) return {start=function(_worker,task,callback)
        if options.max_bytes==Store.MAX_PAYLOAD+65536 then
            if value.fail_cache_start then return false end
            value.cache_task,value.cache_complete=task,callback;return true
        end
        value.task=task;value.complete=callback;value.started=(value.started or 0)+1;return true end,
        cancel=function() value.cancelled=(value.cancelled or 0)+1 end} end}
    return host,value
end
local function saved_result(value)
    value.reading_cache=true;local result=value.cache_task();value.reading_cache=false
    return result
end
local function open_catalog(host,value,options)
    value.cache_task=nil
    local opened=Catalog.show(host,options)
    if opened and value.cache_task then value.cache_complete(saved_result(value)) end
    return opened
end
local function row(menu,label) for _,item in ipairs(menu.item_table) do if item.text==label then return item end end;error('missing '..label) end
local function listed(menu)
    local names={};for _,item in ipairs(menu.item_table) do if item.notebook_id then names[#names+1]=item.text end end
    return table.concat(names,',')
end
local host,value=fixture(snapshot());expect(Catalog.show(host),'cached catalog did not open')
local menu=host._notebook_menu
expect(value.cache_task and not value.cache_reads and menu.item_table[1].text=='Loading saved notebooks…'
    and not menu.item_table[1].select_enabled and not host.busy_message,'local read blocked the menu or opened another dialog')
value.cache_complete(saved_result(value))
expect(not value.link_checks and not value.started and not value.saved_note_checks
    and row(menu,'Synthetic book').mandatory=='Author','cached catalog not shown offline')
expect(row(menu,'Save all notebook notes for offline use'),'offline notebook-save entry missing')
menu:onMenuSelect(row(menu,'Save all notebook notes for offline use'))
expect(not value.started and #value.notices==1 and not menu._shelf_popup,'offline save attempted a request')
row(menu,'Save only missing notebook notes').callback()
expect(not value.started and #value.notices==2 and not menu._shelf_popup,'offline missing-only save attempted a request')
row(menu,'Save images from saved thoughts').callback()
expect(not value.started and #value.notices==3 and not menu._shelf_popup,'offline image save attempted a request')
row(menu,'Clear saved thought and review images').callback();local clear=assert(menu._shelf_popup)
expect(clear.text:find('review images',1,true) and not value.started,'image clear skipped confirmation')
UI:close(clear)
local book_row=row(menu,'Synthetic book')
menu:onMenuSelect(book_row);local popup=menu._shelf_popup
expect(not book_row.callback,'book row allocated its own callback')
expect(popup.buttons[1][1].text=='My cloud highlights (2)' and popup.buttons[2][1].text=='My cloud thoughts (1)' and popup.buttons[3][1].text=='My cloud bookmarks (3)','counts or actions missing')
popup.buttons[2][1].callback();expect(value.opened[1]=='showMyCloudThoughts' and value.opened[2]=='900001','thought action wrong')
Catalog.cancel(host);expect(value.child_closed and not host._notebook_menu,'owned child not closed')
host,value=fixture();value.online=true
expect(open_catalog(host,value,{search=true}),'direct saved note search did not open')
expect(host._notebook_menu._shelf_popup and host._notebook_menu._shelf_popup.title=='Search all saved notes'
    and not value.started,'direct search was displaced by an automatic refresh')
Catalog.cancel(host)
host,value=fixture(snapshot());open_catalog(host,value);menu=host._notebook_menu
menu:onMenuSelect(row(menu,'Unsupported'));expect(#value.notices==1 and not menu._shelf_popup,'unsupported book opened')
value.online=true;row(menu,'Refresh my notebooks').callback();local old=menu.item_table
local old_book=row(menu,'Synthetic book')
menu:onMenuSelect(old_book);local changed=snapshot();changed.books[1].title='Updated';value.complete(changed)
expect(value.writes==1 and menu.item_table==old and menu._shelf_popup,'refresh disturbed popup')
UI:close(menu._shelf_popup);expect(row(menu,'Updated'),'deferred refresh missing')
menu:onMenuSelect(old_book);expect(not menu._shelf_popup,'replaced book row opened after refresh')
local stale=row(menu,'Updated');Catalog.cancel(host);menu:onMenuSelect(stale);expect(not menu._shelf_popup,'stale row opened')
local search_snapshot={schema=1,fetched_at=1000,books={
    {bookId='900001',title='Alpha book',author='Other',noteCount=1,reviewCount=0,bookmarkCount=0},
    {bookId='900002',title='Beta book',author='ALPHA author',noteCount=0,reviewCount=3,bookmarkCount=0},
    {bookId='900003',title='Gamma book',author='Writer',noteCount=1,reviewCount=2,bookmarkCount=0},
    {bookId='900004',title='Unknown count',author='Writer'},
}}
host,value=fixture(search_snapshot);open_catalog(host,value);menu=host._notebook_menu
local hidden_row=row(menu,'Gamma book')
local function search(text)
    row(menu,'Search notebooks').callback();local dialog=menu._shelf_popup
    dialog.input=text;dialog.buttons[1][2].callback()
end
local Search=require('weread.lib.shelf_search')
local function filter_category(label)
    local control=row(menu,'Filter notebooks')
    menu:onMenuSelect(control)
    for _,buttons in ipairs(assert(menu._shelf_popup).buttons) do
        local button=buttons[1]
        if button.text==label or button.text==label..' ✓' then button.callback();return end
    end
    error('missing filter '..label)
end
filter_category('With highlights')
expect(listed(menu)=='Alpha book,Gamma book','highlight filter included missing or zero counts')
row(menu,'Sort notebooks').callback();menu._shelf_popup.buttons[2][1].callback()
expect(listed(menu)=='Gamma book,Alpha book','note category lost count sorting')
search('alpha')
expect(listed(menu)=='Alpha book','keyword did not narrow highlights')
filter_category('With thoughts or reviews')
expect(listed(menu)=='Beta book','thought filter discarded the search')
filter_category('With bookmarks')
expect(listed(menu)=='' and row(menu,'No matching notebooks.'),'zero bookmarks were treated as present')
filter_category('All')
expect(listed(menu)=='Beta book,Alpha book','clearing category reset sorting or search')
search('')
row(menu,'Sort notebooks').callback();menu._shelf_popup.buttons[1][1].callback()
expect(listed(menu)=='Alpha book,Beta book,Gamma book,Unknown count' and not value.link_checks and value.writes==0,
    'restoring all notebooks lost legacy rows or triggered network/storage')
local original_matches=Search.matches
local matches=0
function Search.matches(...)
    matches=matches+1
    return original_matches(...)
end
search('  alpha  ')
expect(row(menu,'Alpha book') and row(menu,'Beta book') and not pcall(row,menu,'Gamma book'),'search missed title/author or retained unrelated book')
menu:onMenuSelect(hidden_row);expect(not menu._shelf_popup,'stale row escaped search filter')
expect(not value.started and value.writes==0,'offline search accessed network or saved query')
local old_alpha=row(menu,'Alpha book')
row(menu,'Sort notebooks').callback();popup=menu._shelf_popup;popup.buttons[2][1].callback()
expect(listed(menu)=='Beta book,Alpha book','sort did not compose with search')
menu:onMenuSelect(old_alpha);expect(not menu._shelf_popup,'retired row opened after sort')
menu:onMenuSelect(row(menu,'Alpha book'));expect(menu._shelf_popup.title=='Alpha book','sorted row routed to another title')
UI:close(menu._shelf_popup)
row(menu,'Sort notebooks').callback();popup=menu._shelf_popup;popup.buttons[1][1].callback()
expect(listed(menu)=='Alpha book,Beta book','sort did not restore filtered original order')
row(menu,'Sort notebooks').callback();popup=menu._shelf_popup;popup.buttons[2][1].callback()
search('ALPHA')
expect(matches==#search_snapshot.books and listed(menu)=='Beta book,Alpha book',
    'sort toggle or equivalent query rescanned the same notebook snapshot')
search('writer');expect(listed(menu)=='Gamma book,Unknown count','unknown count sorted ahead of known count')
search('missing');expect(row(menu,'No matching notebooks.').select_enabled==false,'empty search did not show message')
row(menu,'Search notebooks').callback();popup=menu._shelf_popup;popup.buttons[1][1].callback()
expect(listed(menu)=='Beta book,Gamma book,Alpha book,Unknown count','count sort or stable ties changed')
expect(host._notebook_owner.value.books[1].title=='Alpha book' and host._notebook_owner.value.books[2].title=='Beta book',
    'sorting mutated the saved list')
row(menu,'Sort notebooks').callback();popup=menu._shelf_popup;popup.buttons[1][1].callback()
expect(listed(menu)=='Alpha book,Beta book,Gamma book,Unknown count','original order not restored')
search('a long search query longer than display')
expect(row(menu,'Search notebooks').mandatory=='a long search qu…','long search occupied entire row')
row(menu,'Search notebooks').callback();popup=menu._shelf_popup;popup.input=string.rep('x',1025);popup.buttons[1][2].callback()
expect(menu._shelf_popup==popup and #value.notices==1,'too-long query closed input')
Catalog.cancel(host);popup.input='Alpha';popup.buttons[1][2].callback();expect(not host._notebook_menu,'stale search reopened closed menu')
host,value=fixture(search_snapshot);value.online=true;open_catalog(host,value);menu=host._notebook_menu
search('alpha')
row(menu,'Sort notebooks').callback();popup=menu._shelf_popup;popup.buttons[2][1].callback()
local previous_matches=matches
row(menu,'Refresh my notebooks').callback();row(menu,'Search notebooks').callback();popup=menu._shelf_popup
local refreshed={schema=1,fetched_at=1001,books={{bookId='900005',title='New alpha',author='Writer',noteCount=3,reviewCount=0,bookmarkCount=0}}}
value.complete(refreshed);expect(menu._shelf_popup==popup and row(menu,'Alpha book'),'refresh displaced search input')
popup.input='alpha';popup.buttons[1][2].callback()
expect(listed(menu)=='New alpha' and matches==previous_matches+1 and value.writes==1,
    'current search and sort were not rebuilt from the refreshed snapshot')
Search.matches=original_matches
Catalog.cancel(host)
do
    host,value=fixture(search_snapshot);open_catalog(host,value);menu=host._notebook_menu
    filter_category('With thoughts or reviews')
    value.online=true
    row(menu,'Refresh my notebooks').callback()
    value.complete({schema=1,fetched_at=1002,books={{bookId='900007',title='Older book',author='',bookmarkCount=1}}})
    expect(listed(menu)=='Older book' and row(menu,'Filter notebooks').mandatory=='All',
        'refresh to a partial snapshot retained an unavailable category')
    row(menu,'Filter notebooks').callback();local dialog=assert(menu._shelf_popup)
    expect(#dialog.buttons==2 and dialog.buttons[2][1].text=='With bookmarks',
        'partial catalog offered a category with no reported counts')
    value.account='different';dialog.buttons[2][1].callback()
    expect(host._notebook_owner.filter=='all','filter dialog acted after an account switch')
    Catalog.cancel(host)
end
do
    local by_text={schema=1,fetched_at=1000,books={
        {bookId='900001',title=' Zulu',author=''},
        {bookId='900002',title='Beta',author='z author'},
        {bookId='900003',title='alpha',author=' Anna '},
        {bookId='900004',title='ALPHA',author='ANNA'},
        {bookId='900005',title='Gamma',author='　'},
    }}
    host,value=fixture(by_text);open_catalog(host,value);menu=host._notebook_menu
    expect(not pcall(row,menu,'Filter notebooks'),'an older catalog without any counts offered a category filter')
    local function sort(group,direction)
        menu:onMenuSelect(row(menu,'Sort notebooks'));menu._shelf_popup.buttons[group][direction].callback()
    end
    menu.getFocusItem=function() return {entry=row(menu,'Beta')} end
    sort(3,1)
    expect(listed(menu)=='alpha,ALPHA,Beta,Gamma, Zulu' and menu.item_table[menu.focus_index].notebook_id=='900002',
        'title sort lost stable ties, case folding or the focused book')
    sort(3,2);expect(listed(menu)==' Zulu,Gamma,Beta,alpha,ALPHA','descending title sort reversed the equal keys')
    sort(4,1);expect(listed(menu)=='alpha,ALPHA,Beta, Zulu,Gamma','ascending author sort mishandled blank authors or tied names')
    sort(4,2);expect(listed(menu)=='Beta,alpha,ALPHA, Zulu,Gamma','descending author sort moved blank authors ahead')
    menu.getFocusItem=nil
    search('alpha');sort(3,1)
    expect(listed(menu)=='alpha,ALPHA' and row(menu,'Search notebooks').mandatory=='alpha'
        and row(menu,'Sort notebooks').mandatory=='Title A-Z','sorting reset the active notebook search')
    local stale_sort=row(menu,'Sort notebooks')
    sort(3,2);stale_sort.callback()
    expect(not menu._shelf_popup and not value.started and not value.link_checks and value.writes==0,
        'retired sort control ran or sorting touched online state or storage')
    row(menu,'Sort notebooks').callback();local choose=menu._shelf_popup.buttons[4][1].callback
    value.account='different';choose()
    expect(host._notebook_owner.sort=='title_desc','sort dialog accepted an account switch')
    Catalog.cancel(host)
end
do
    local large={schema=1,fetched_at=1000,books={}}
    for index=1,150 do
        large.books[index]={bookId=tostring(940000+index),title='Guide '..index,author='General author'}
    end
    large.books[2]={bookId='940002',title='Alpha guide',author='Other',noteCount=1,reviewCount=0,bookmarkCount=0}
    large.books[150]={bookId='940150',title='Last guide',author='Alpha author',noteCount=2,reviewCount=0,bookmarkCount=0}
    host,value=fixture(large);open_catalog(host,value);menu=host._notebook_menu
    local owner=host._notebook_owner
    local all=menu.item_table
    local matched,inside_worker=0,false
    Search.matches=function(...)
        assert(inside_worker,'large notebook filter matched books on the interface')
        matched=matched+1
        return original_matches(...)
    end
    local function finish()
        inside_worker=true;local result=value.task();inside_worker=false
        value.complete(result)
    end
    search('alpha guide')
    local notice=assert(owner.context.notice);local cancelled=value.complete
    local local_search=owner.context
    Catalog.network_disconnected(host)
    expect(owner.context==local_search,'disconnect cancelled the local notebook search')
    expect(not owner.search and menu.item_table==all and UI.pending[notice]==.35 and not host.busy_message,
        'pending search redrew the UI or showed a premature dialog')
    notice();host.busy_message.cancel()
    cancelled({flags=string.rep('1',150)})
    expect(not owner.context and not UI.pending[notice] and menu.item_table==all and not owner.search,
        'cancelled search applied its filter')
    search('alpha guide');notice=owner.context.notice
    finish()
    expect(matched==150 and listed(menu)=='Alpha guide,Last guide' and not UI.pending[notice] and not host.busy_message,
        'background results did not preserve multiword matching or order')
    search('ALPHA GUIDE')
    row(menu,'Sort notebooks').callback();menu._shelf_popup.buttons[2][1].callback()
    expect(value.started==2 and matched==150 and listed(menu)=='Last guide,Alpha guide' and owner.search=='ALPHA GUIDE',
        'equivalent search or sorting rescanned a large snapshot')
    search('bad wire result');local kept=menu.item_table
    value.complete({flags=string.rep('2',150)})
    expect(menu.item_table==kept and owner.search=='ALPHA GUIDE' and #value.notices==1 and not owner.context,
        'invalid worker flags replaced the committed result')
    value.online=true;row(menu,'Refresh my notebooks').callback()
    local next_catalog={schema=1,fetched_at=1001,books={unpack(large.books)}}
    next_catalog.books[2]={bookId='940002',title='Renamed guide',author='Other'}
    value.complete(next_catalog)
    expect(owner.context and menu.item_table==kept and owner.search=='ALPHA GUIDE' and owner.value==next_catalog,
        'refresh applied the old filter to a different catalog')
    finish()
    expect(listed(menu)=='Last guide' and matched==300,'refresh did not reapply the filter on the worker')
    row(menu,'Refresh my notebooks').callback()
    next_catalog={schema=1,fetched_at=1002,books=large.books}
    value.complete(next_catalog)
    owner.context.notice();host.busy_message.cancel()
    expect(row(menu,'Alpha guide') and not owner.search and not owner.context and value.writes==2,
        'cancelling a refreshed filter did not show the newly saved unfiltered books')
    search('alpha guide');local superseded=value.complete
    search('Renamed guide');local latest=owner.context
    superseded({flags=string.rep('1',150)})
    expect(owner.context==latest and not owner.search,'retired filter overwrote a newer query')
    finish()
    expect(row(menu,'No matching notebooks.') and owner.search=='Renamed guide' and not next(UI.pending),
        'latest search did not commit its own results')
    Search.matches=original_matches
    Catalog.cancel(host)

    local long_text={schema=1,fetched_at=1000,books={}}
    for index=1,9 do
        long_text.books[index]={bookId=tostring(940000+index),title=string.rep('a',4096),author=string.rep('b',4096)}
    end
    host,value=fixture(long_text);open_catalog(host,value);menu=host._notebook_menu
    search('aaa')
    expect(host._notebook_owner.context and value.started==1,'small list above the text limit ran inline')
    local stale_done=value.complete
    value.account='other';stale_done({flags=string.rep('1',9)})
    expect(not host._notebook_owner.search and not host._notebook_owner.context and not next(UI.pending),
        'stale account accepted notebook search results')
    Catalog.cancel(host)
end
for _,change in ipairs({'account','epoch','session','document','scope','revision','close','cancel'}) do
    host,value=fixture(snapshot());value.online=true;open_catalog(host,value);menu=host._notebook_menu
    row(menu,'Refresh my notebooks').callback();local callback=value.complete
    if change=='account' then value.account='other' elseif change=='epoch' then host.discovery_epoch=host.discovery_epoch+1
    elseif change=='session' then host._reader_session_gen=2 elseif change=='document' then host.ui.document={}
    elseif change=='scope' then value.valid=false elseif change=='revision' then value.revision=2
    elseif change=='close' then menu:onCloseWidget() else host.busy_message.cancel() end
    callback(snapshot());expect(value.writes==0 and #value.notices==0 and not host.busy_message,change..' applied stale result')
end
host,value=fixture(snapshot());value.online=true;value.save_fail=true;open_catalog(host,value);menu=host._notebook_menu
row(menu,'Refresh my notebooks').callback();changed=snapshot();changed.books[1].title='Unsaved';value.complete(changed)
expect(value.writes==0 and row(menu,'Synthetic book') and #value.notices==1,'save failure replaced cache')
local retained_rows=menu.item_table
row(menu,'Refresh my notebooks').callback();value.complete({error='unavailable'})
expect(menu.item_table==retained_rows and row(menu,'Synthetic book') and not host.busy_message and #value.notices==2,
    'network failure closed or redrew the cached notebook list')
host,value=fixture(snapshot());value.online=true
expect(Catalog.show(host),'local catalog load did not start')
Catalog.network_disconnected(host)
expect(host._notebook_owner.context and not value.cancelled,'disconnect cancelled the local catalog load')
value.cache_complete(saved_result(value));menu=host._notebook_menu
retained_rows=menu.item_table
row(menu,'Refresh my notebooks').callback();local late_refresh=value.complete
value.online=false;Catalog.network_disconnected(host)
late_refresh(changed)
expect(value.cancelled==1 and value.writes==0 and #value.notices==1 and menu.item_table==retained_rows
    and not host.busy_message and not host._notebook_owner.context,'disconnect did not preserve the displayed notebook catalog')
value.online=true;row(menu,'Refresh my notebooks').callback();value.online=false;value.complete(changed)
expect(value.writes==0 and menu.item_table==retained_rows and not host.busy_message,
    'catalog accepted a result after link loss before the event arrived')
Catalog.cancel(host)
host,value=fixture()
host.isNetworkOnline=function() error('catalog list probed Internet on the UI thread') end
open_catalog(host,value);menu=host._notebook_menu
expect(value.link_checks==1 and not value.started and #value.notices==0,'offline cold open did not stay quiet')
row(menu,'Refresh my notebooks').callback()
expect(value.link_checks==2 and not value.started and #value.notices==1,'offline refresh did not explain the missing link')
Catalog.cancel(host)
value.online=true;value.link_checks=0;value.notices={};open_catalog(host,value)
expect(value.link_checks==1 and value.started==1,'initial online fetch did not start after one link check')
value.complete({error='failed'});expect(value.writes==0 and #value.notices==1,'failed response saved')
host,value=fixture(snapshot());value.online=true;open_catalog(host,value);menu=host._notebook_menu
local renewals=0
host.native_renewal={start=function(_self,options,complete)
    renewals=renewals+1;expect(options.expected_revision==1,'renewed unrelated grant')
    value.revision=value.revision+2;complete(true);return true,{}
end}
row(menu,'Refresh my notebooks').callback();value.complete({native_expired=true})
expect(renewals==1 and value.started==2 and host._notebook_owner.context,'expiry did not recover once')
value.complete({native_expired=true})
expect(renewals==1 and value.writes==0 and not host._notebook_owner.context and #value.notices==1,'repeated expiry renewed again')
host,value=fixture(snapshot());value.online=true;open_catalog(host,value);menu=host._notebook_menu
local renewal_job,renewed={},nil
host.native_renewal={start=function(_self,_options,complete) renewed=complete;return true,renewal_job end,
    cancel=function(_self,job) expect(job==renewal_job,'disconnect cancelled an unrelated renewal') end}
row(menu,'Refresh my notebooks').callback();value.complete({native_expired=true})
expect(renewed and host._notebook_owner.context.renewing,'catalog did not wait for renewal')
value.online=false;Catalog.network_disconnected(host)
value.online=true;value.revision=3;renewed(true)
expect(value.started==1 and value.writes==0 and not host.busy_message and not host._notebook_owner.context,
    'late renewal restarted a disconnected catalog refresh')
Catalog.cancel(host)
local original_editor=package.loaded['weread.ui.thought_editor'];local draft_owner
local original_marks=package.loaded['weread.ui.mark_editor'];local annotation_owner
package.loaded['weread.ui.thought_editor']={cancel=function() end,drafts=function(selected,owner,is_current)
    if is_current(selected,owner) then draft_owner=owner end end}
package.loaded['weread.ui.mark_editor']={cancel=function() end,drafts=function(selected,owner,is_current,_render,all_books)
    if is_current(selected,owner) and all_books then annotation_owner=owner end end}
host,value=fixture();open_catalog(host,value);menu=host._notebook_menu
local draft_action=row(menu,'Local thought drafts').callback;draft_action()
expect(draft_owner==host._notebook_owner and not value.started,'notebook did not open local drafts offline')
local annotation_action=row(menu,'Local bookmark and highlight drafts').callback;annotation_action()
expect(annotation_owner==host._notebook_owner and not value.started,'notebook did not open cross-book annotation drafts offline')
draft_owner=nil;Catalog.cancel(host);draft_action();expect(not draft_owner,'closed notebook retained draft action')
annotation_owner=nil;annotation_action();expect(not annotation_owner,'closed notebook retained annotation draft action')
package.loaded['weread.ui.thought_editor']=original_editor
package.loaded['weread.ui.mark_editor']=original_marks

local old_snapshot=Saved.with_read_snapshot
Saved.with_read_snapshot=function(_library,_client,task)
    return task({list_ids=function() return {'900099','900100'} end},
        {list_ids=function() return {'900100'} end})
end
local Notes=require('weread.ui.my_cloud_marks')
local old_open=Notes.open_saved_book
host,value=fixture();value.online=true;value.has_saved_notes=true
open_catalog(host,value);menu=host._notebook_menu
expect(not value.started and not host.busy_message and not host._notebook_owner.context,
    'an automatic cloud refresh blocked the saved notes')
expect(value.saved_note_checks==1 and value.writes==0,'cached notes did not take precedence during notebook startup')
host.settings.book_lookup=function()
    return function(id) if id=='900099' then return {book_id=id,title='Local book',author='Local author'} end end
end
Notes.open_saved_book=function(self,id,variant,source,valid,done)
    expect(source==menu._shelf_popup and valid(),'saved notebook lost its source menu')
    value.opened={id,variant};self._my_marks_owner={};done(true);return true
end
row(menu,'Browse saved notes by book').callback()
expect(value.started==1 and host.busy_message,'saved notebooks did not load in the worker')
value.complete(value.task())
local saved_menu=assert(menu._shelf_popup)
expect(saved_menu.title=='Books with saved notes' and row(saved_menu,'Local book').mandatory=='Local author'
    and row(saved_menu,'Book 900100'),'saved books depended on the cloud catalog')
local function sort_saved(group,direction)
    saved_menu:onMenuSelect(row(saved_menu,'Sort notebooks'));assert(saved_menu._shelf_popup).buttons[group][direction].callback()
end
local stale_saved=row(saved_menu,'Local book')
sort_saved(2,1)
expect(listed(saved_menu)=='Book 900100,Local book','offline notebook books did not sort by title')
saved_menu:onMenuSelect(stale_saved);expect(not saved_menu._shelf_popup,'old offline result opened after sorting')
sort_saved(3,2)
expect(listed(saved_menu)=='Local book,Book 900100' and row(saved_menu,'Sort notebooks').mandatory=='Author Z-A',
    'offline notebook books put an unknown author first when descending')
saved_menu:onLeftButtonTap()
popup=assert(saved_menu._shelf_popup);popup.input='local author';popup.buttons[1][2].callback()
expect(row(saved_menu,'Local book') and not pcall(row,saved_menu,'Book 900100'),'saved book filter did not match local author')
sort_saved(2,2)
expect(listed(saved_menu)=='Local book' and row(saved_menu,'Sort notebooks').mandatory=='Title Z-A',
    'offline notebook sorting removed the active search')
saved_menu:onMenuSelect(row(saved_menu,'Local book'))
popup=assert(saved_menu._shelf_popup)
expect(#popup.buttons==2 and popup.buttons[2][1].text=='My cloud bookmarks','saved mark types or scope were lost')
popup.buttons[2][1].callback()
expect(value.opened[1]=='900099' and value.opened[2]=='bookmarks','saved bookmarks did not open')
Catalog.cancel(host)
expect(value.child_closed and saved_menu.closed,'saved notebook widgets survived closing their parent')
host,value=fixture();value.online=true;value.has_saved_notes=nil
open_catalog(host,value);menu=host._notebook_menu
expect(not value.started and not host.busy_message,'an unreadable saved-note index was treated as an empty cache')
row(menu,'Refresh my notebooks').callback()
expect(value.started==1 and host.busy_message,'manual refresh was lost without a catalog')
value.complete({error='failed'})
expect(not host.busy_message and value.writes==0 and #value.notices==1 and row(menu,'Browse saved notes by book'),
    'a failed manual refresh removed the saved-note entry')
Catalog.cancel(host)
host,value=fixture();open_catalog(host,value);menu=host._notebook_menu
row(menu,'Browse saved notes by book').callback()
local complete=value.complete
value.account='different'
complete(value.task())
expect(not menu._shelf_popup and not host.busy_message,'stale saved notebook lookup escaped account scope')
Catalog.cancel(host)
do
    local ids={}
    for index=1,140 do ids[index]=tostring(940000+index) end
    Saved.with_read_snapshot=function(_library,_client,task)
        return task({list_ids=function() return ids end},{list_ids=function() return {} end})
    end
    host,value=fixture(snapshot());open_catalog(host,value);menu=host._notebook_menu
    row(menu,'Browse saved notes by book').callback();value.complete(value.task())
    saved_menu=assert(menu._shelf_popup)
    local unfiltered=saved_menu.item_table
    local first_book=row(saved_menu,'Book 940001')
    saved_menu:onLeftButtonTap()
    popup=assert(saved_menu._shelf_popup);popup.input='940140';popup.buttons[1][2].callback()
    local late=value.complete
    expect(host._notebook_owner.context and saved_menu.item_table==unfiltered and row(saved_menu,'Book 940001')==first_book,
        'saved-book filter cleared the old list while pending')
    UI:close(saved_menu);late({flags=string.rep('0',139)..'1'})
    expect(not host._notebook_owner.context and not menu._shelf_popup and not next(UI.pending)
        and saved_menu.item_table==unfiltered and not value.link_checks,'closed saved-book view accepted a stale search')
    Catalog.cancel(host)
end
Notes.open_saved_book=old_open;Saved.with_read_snapshot=old_snapshot
for _,change in ipairs({'close','account','replace'}) do
    host,value=fixture(snapshot());value.online=true;Catalog.show(host)
    local done,result=value.cache_complete,saved_result(value)
    if change=='close' then Catalog.cancel(host)
    elseif change=='account' then value.account='different'
    else Catalog.show(host) end
    done(result)
    local owner=host._notebook_owner
    expect(not value.link_checks and not value.started and not (owner and owner.value)
        and ((owner~=nil)==(change=='replace')),'stale local notebook load changed the menu: '..change)
    Catalog.cancel(host)
end
host,value=fixture(snapshot());value.online=true;value.fail_cache_start=true
expect(Catalog.show(host) and row(host._notebook_menu,'Browse saved notes by book')
    and not value.link_checks and not host._notebook_owner.context and #value.notices==1,
    'a failed local worker lost the notebook actions or fetched without checking cache')
print('PASS: notebook native UI lifecycle ('..checks..' checks)')
