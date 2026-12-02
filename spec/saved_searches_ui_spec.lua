package.path='./?.lua;./?/init.lua;'..package.path
local checks=0
local function expect(value,message) checks=checks+1;assert(value,message) end
local confirmation,scheduled
package.preload['ui/uimanager']=function() return {
    close=function(_self,widget) if widget.onCloseWidget then widget:onCloseWidget() end end,
    show=function(_self,widget) confirmation=widget end,
    nextTick=function(_self,callback) callback() end,
    scheduleIn=function(_self,_delay,callback) scheduled=callback end,
    unschedule=function(_self,callback) if scheduled==callback then scheduled=nil end end,
} end
package.preload['ui/widget/confirmbox']=function() return {new=function(_self,opts) return opts end} end
package.preload['ui/widget/inputdialog']=function() return {new=function(_self,opts)
    function opts:getInputText() return self.input end
    return opts
end} end
package.preload['weread.lib.plugin_util']=function() return {tr=function(value) return value end,
    T=function(pattern,value) return (pattern:gsub('%%1',function() return value end)) end} end
local opened,shown={},{};local open_ok=true
local reopen_list
local account='account-a'
package.preload['weread.ui.discovery_cache']=function() return {read=function(_host,query,cursor)
    opened[#opened+1]={query=query,cursor=cursor}
    if open_ok then return {kind=query.kind,keyword=query.keyword,source_kind=query.source_kind,cursor=cursor,
        account=account,cached=true,books={},history={}} end
end} end
package.preload['weread.ui.bookstore_navigation']=function() return {show=function(_host,value,_origin,_continuation,_direction,reopen)
    shown[#shown+1]=value;reopen_list=reopen
end} end
local Saved=require('weread.ui.saved_searches')
local function entry(keyword,source) return {keyword=keyword,generation=string.rep('a',32),source_kind=source or 'native'} end
local owner={};local info,menu,cancelled=nil,nil,0
local worker={start=function(self,task,callback) self.task=task;self.callback=callback;return true end,
    cancel=function() cancelled=cancelled+1 end}
local host={shelf_view=owner,discovery_epoch=0,library_db={accountKey=function() return account end},
    settings={get=function() return {source='auto'} end},client={},saved_searches_worker=worker,
    showBusy=function(self,_label,stop) self.busy_message={stop=stop} end,closeBusy=function(self) self.busy_message=nil end,
    showInfo=function(_self,text) info=text end,
    showInputDialog=function(_self,dialog) confirmation=dialog end,
    showList=function(_self,title,rows,_empty,opts)
        menu={title=title,item_table=rows,options=opts,first=1}
        function menu:getFirstVisibleItemIndex() return self.first end
        function menu:getFocusItem() return self.focus and {idx=self.focus} end
        function menu:switchItemTable(_title,items,index,_match,subtitle)
            self.item_table=items or self.item_table
            self.selected,self.options.subtitle=index,subtitle or self.options.subtitle
        end
        return menu
    end}
expect(Saved.open(host) and host.saved_searches_job and not host.busy_message,'loading did not start without a busy repaint')
worker.callback({ok=true,items={entry('First'),entry('Second')}})
expect(menu and menu.title=='Saved searches' and owner._shelf_popup==menu and #menu.item_table==2 and not scheduled,
    'saved menu missing or a fast read left a notice')
menu.item_table[2].callback()
expect(#opened==0 and host.saved_searches_job and owner._shelf_popup==menu,'saved result opened on the interface')
scheduled();local cancelled_result=worker.callback;assert(host.busy_message.stop)()
cancelled_result({value={}})
expect(#shown==0 and owner._shelf_popup==menu and not host.saved_searches_job and not scheduled,
    'cancelled result did not retain the menu')
menu.item_table[2].callback();worker.callback(worker.task())
expect(#opened==1 and #shown==1 and opened[1].query.keyword=='Second' and opened[1].cursor==0 and not owner._shelf_popup,
    'selection did not open cached search')

expect(Saved.open(host));local late=worker.callback;account='account-b';late({ok=true,items={entry('Private')}})
expect(not host.saved_searches_job and #opened==1 and not host._discovery_menu,'account change exposed saved search')
account='account-a';expect(Saved.open(host));late=worker.callback;Saved.cancel(host);late({ok=true,items={entry('Late')}})
expect(not host._discovery_menu and cancelled>0,'cancelled worker reopened menu')
expect(Saved.open(host));worker.callback({ok=true,items={}})
expect(info=='No saved searches yet. Search online to save results.','empty cache did not explain next step')
for _,bad in ipairs({{ok=true,items={entry('x'),entry('x')}},{ok=true,items={[1]=entry('x'),[3]=entry('z')}},
    {ok=true,items={entry('bad\ntext')}},{ok=true,items={entry(string.char(255))}},
    {ok=true,items={{keyword='x',generation='bad'}}},{ok=false}}) do
    info=nil;expect(Saved.open(host));worker.callback(bad)
    expect(info=='Could not load saved searches.' and not host._discovery_menu,'invalid worker result was shown')
end
expect(Saved.open(host));worker.callback({ok=true,items={entry('Gone')}});open_ok=false;menu.item_table[1].callback()
worker.callback(worker.task())
expect(info=='This saved search is no longer available. Search again to refresh it.' and owner._shelf_popup==menu,
    'removed cache did not retain the menu')
open_ok=true
expect(Saved.open(host));worker.callback({ok=true,items={entry('First')}})
local other_account=menu.item_table[1].callback;account='account-b';other_account()
expect(#opened==2,'menu selection crossed an account change')
account='account-a';require('weread.ui.shelf_popup').close(owner)
local input={};owner._shelf_popup=input
expect(Saved.open(host,input));late=worker.callback;owner._shelf_popup=nil;late({ok=true,items={entry('Late')}})
expect(not host.saved_searches_job and not host._discovery_menu,'closed input accepted a late worker')
expect(Saved.open(host));worker.callback({ok=true,items={entry('First')}})
local stale=menu.item_table[1].callback;owner._shelf_closed=true;stale()
expect(#opened==2,'closed owner selected cached search')
owner._shelf_closed=nil;require('weread.ui.shelf_popup').close(owner)
expect(Saved.open(host));worker.callback({ok=true,items={entry('Scoped')}})
menu.item_table[1].callback();local old_batch=worker.task()
account='account-b';worker.callback(old_batch)
expect(#shown==1 and not host.saved_searches_job,'account change during the result fetch accepted the old batch')
account='account-a';require('weread.ui.shelf_popup').close(owner)
expect(Saved.open(host));worker.callback({ok=true,items={entry('Retired')}})
menu.item_table[1].callback();old_batch=worker.task();late=worker.callback
require('weread.ui.shelf_popup').close(owner);late(old_batch)
expect(#shown==1 and not host.saved_searches_job and not host._discovery_menu,'closing the menu accepted a late result')
expect(Saved.open(host));worker.callback({ok=true,items={entry('First')}})
menu:onMenuHold(menu.item_table[1]);expect(confirmation and confirmation.ok_callback,'hold did not open confirmation')
confirmation.cancel_callback();expect(not host.saved_searches_job,'cancel started deletion')
menu:onMenuHold(menu.item_table[1]);local dismissed=confirmation
require('ui/uimanager'):close(dismissed);menu:onMenuHold(menu.item_table[1])
expect(confirmation~=dismissed,'dismissing confirmation prevented reopening it')
confirmation.cancel_callback()
menu:onMenuHold(menu.item_table[1]);confirmation.ok_callback()
expect(host.saved_searches_job and worker.task and worker.callback,'confirmed deletion did not start worker')
worker.callback({status='deleted'});expect(host.saved_searches_job and host._discovery_menu==menu,'successful removal did not reload in place')
worker.callback({ok=true,items={entry('Second')}});expect(menu.item_table[1].text=='Second','reloaded searches were not shown')
menu:onMenuHold(menu.item_table[1]);confirmation.ok_callback();worker.callback({status='changed'})
expect(info=='This saved search changed. The updated results were kept.' and host.saved_searches_job,
    'changed entry did not preserve refreshed data')
worker.callback({ok=true,items={entry('Second')}})
menu:onMenuHold(menu.item_table[1]);confirmation.ok_callback();worker.callback({status='unavailable'})
expect(info=='Could not remove this saved search.' and not host.saved_searches_job and host._discovery_menu,
    'storage error lost the list or reported success')
menu:onMenuHold(menu.item_table[1]);local stale_confirm=confirmation;account='account-b';stale_confirm.ok_callback()
expect(not host.saved_searches_job,'confirmation crossed an account change')
account='account-a';menu:onMenuHold(menu.item_table[1]);stale_confirm=confirmation
require('weread.ui.shelf_popup').close(owner);stale_confirm.ok_callback()
expect(not host.saved_searches_job and not host._discovery_menu,'closed menu accepted stale confirmation')
expect(Saved.open(host));worker.callback({ok=true,items={entry('Second')}})
menu:onMenuHold(menu.item_table[1]);confirmation.ok_callback();local deletion=worker.callback
require('weread.ui.shelf_popup').close(owner);deletion({status='deleted'})
expect(not host.saved_searches_job and not host._discovery_menu,'closed menu accepted a late deletion result')
expect(Saved.open(host));worker.callback({ok=true,items={entry('First')}})
local old_menu=menu;require('weread.ui.shelf_popup').close(owner)
expect(Saved.open(host));local replacement=host.saved_searches_job
old_menu:onCloseWidget()
expect(host.saved_searches_job==replacement,'late old-menu close cancelled a newer search')
Saved.cancel(host)
expect(Saved.open(host));worker.callback({ok=true,items={entry('Same'),entry('Same','public')}})
expect(menu.item_table[1].text=='Same' and menu.item_table[2].text=='Public search: Same',
    'different saved sources with the same term were collapsed or mislabeled')
menu.item_table[2].callback()
worker.callback(worker.task())
expect(opened[#opened].query.source_kind=='public' and opened[#opened].query.keyword=='Same',
    'public saved row opened the ordinary source')

local entries={entry('Alpha'),entry('Spring Beta'),entry('spring-note'),entry('Beta Spring','public'),entry('Other')}
expect(Saved.open(host));worker.callback({ok=true,items=entries})
expect(menu.options.left_icon=='appbar.search','saved searches omitted the filter icon')
menu.first,menu.focus=3,4
local unfiltered_item=menu.item_table[2]
menu:onLeftButtonTap()
local prompt=owner._shelf_popup._shelf_popup
expect(prompt and prompt.input=='','hardware menu did not open a blank filter')
prompt.input='　BETA　sPRIng　';prompt.buttons[1][2].callback()
expect(#menu.item_table==2 and menu.item_table[1].text=='Spring Beta' and menu.item_table[2].text=='Public search: Beta Spring'
    and menu.options.subtitle=='Filter: BETA　sPRIng' and not host.saved_searches_job,'filter did not match only saved keywords locally')
local filtered_rows=menu.item_table
unfiltered_item.callback();menu:onMenuHold(unfiltered_item)
expect(menu.item_table==filtered_rows and not host.saved_searches_job and not confirmation.ok_callback,
    'a row replaced by filtering still opened or started removal')
menu:onLeftButtonTap();prompt=menu._shelf_popup
expect(prompt.input=='BETA　sPRIng','editing did not restore the current filter')
prompt.input='absent';prompt.buttons[1][3].callback()
expect(menu.item_table==filtered_rows,'cancel changed the filter')
menu:onLeftButtonTap();prompt=menu._shelf_popup;prompt.input='absent';prompt.buttons[1][2].callback()
expect(#menu.item_table==1 and menu.item_table[1].text=='No search results.' and menu.item_table[1].select_enabled==false,
    'empty filter lacked a nonselectable status')
menu:onLeftButtonTap();menu._shelf_popup.buttons[1][1].callback()
expect(#menu.item_table==#entries and menu.selected==4 and menu.options.subtitle=='Hold a search to remove its saved results',
    'clearing the filter lost the focused unfiltered entry')
menu:onLeftButtonTap();prompt=menu._shelf_popup
prompt.input=string.rep('a',4097);prompt.buttons[1][2].callback()
expect(info=='Search text is too long or invalid.' and menu._shelf_popup==prompt,'oversized text applied the filter')
prompt.input='beta spring';prompt.buttons[1][2].callback()
menu.item_table[2].callback();worker.callback(worker.task())
expect(shown[#shown].source_kind=='public' and not menu._shelf_popup and not host._discovery_menu,'filtered public result opened incorrectly')
expect(reopen_list());worker.callback({ok=true,items=entries})
expect(#menu.item_table==2 and menu.selected==2 and menu.item_table[2].saved_entry.source_kind=='public',
    'return from cached results lost the filter or the chosen entry')
menu:onMenuHold(menu.item_table[1]);confirmation.ok_callback();worker.callback({status='deleted'})
worker.callback({ok=true,items={entries[1],entries[3],entries[4],entries[5]}})
expect(#menu.item_table==1 and menu.item_table[1].saved_entry.source_kind=='public' and menu.selected==1,
    'removal lost the filter or failed to clamp the selected row')
menu:onLeftButtonTap();prompt=menu._shelf_popup;prompt.input='absent';account='account-b';prompt.buttons[1][2].callback()
expect(menu._shelf_popup==prompt and menu.item_table[1].saved_entry.source_kind=='public',
    'changing accounts accepted the older filter prompt')
account='account-a';require('weread.ui.shelf_popup').close(owner);prompt.buttons[1][2].callback()
expect(not menu._shelf_popup and not host._discovery_menu and not host.saved_searches_job,
    'closing the owner accepted a stale filter prompt')
print('saved_searches_ui_spec: '..checks..' checks')
