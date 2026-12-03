package.path='./?.lua;./?/init.lua;'..package.path
local checks=0;local function expect(v,label) checks=checks+1;assert(v,label) end
local top
package.preload['ui/uimanager']=function() return {
    close=function(_,widget) if widget.onCloseWidget then widget:onCloseWidget() end end,
    show=function(_,widget) top=widget end,
    nextTick=function(_,callback) callback() end,
} end
package.preload['ui/widget/confirmbox']=function() return {new=function(_,v) return v end} end
package.preload['ui/widget/buttondialog']=function() return {new=function(_,v) return v end} end
package.preload['ui/widget/inputdialog']=function() return {new=function(_,v)
    function v:getInputText() return self.input end
    return v
end} end
package.preload['weread.lib.plugin_util']=function() return {
    tr=function(v) return v end,T=function(value,substitution) return (value:gsub('%%1',function() return substitution end)) end,
} end
local History=require('weread.lib.recent_searches')
local Recent=require('weread.ui.recent_searches')
local account=nil;local owner={};local menu,info,opened
local host={shelf_view=owner,settings={get=function() return {source='auto'} end},library_db={accountKey=function() return account end},
    showList=function(_,title,items,_,options)
        menu={title=title,item_table=items,page=1,options=options,subtitle=options.subtitle}
        function menu:onMenuSelect(item) item.callback();if self.close_callback then self.close_callback() end end
        function menu:getPageNumber(index) return math.ceil(index/4) end
        function menu:getFirstVisibleItemIndex() return (self.page-1)*4+1 end
        function menu:getFocusItem()
            local index=self.focus or self:getFirstVisibleItemIndex()
            return {idx=index,entry=self.item_table[index]}
        end
        function menu:onGotoPage(page) self.page=page end
        function menu:switchItemTable(_,rows,focus,_,subtitle)
            self.item_table=rows or self.item_table;self.page=self:getPageNumber(focus);self.focus=focus
            self.subtitle=subtitle or self.subtitle
        end
        return menu
    end,
    showInputDialog=function(_,dialog) top=dialog end,
    showInfo=function(_,text) info=text end,
    loadDiscoveryBatch=function(_,kind,keyword,cursor,_previous,_refresh,context) opened={kind,keyword,cursor,context} end}
local function choose_remove(row)
    menu:onMenuHold(row)
    expect(top and top.buttons and top.buttons[2][1].text=='Remove','remove action absent')
    top.buttons[2][1].callback()
    return top
end
expect(not Recent.open(host) and info=='No recent searches yet.','empty message absent')
expect(History.record(host,'auto',false) and History.record(host,'public',true),'test history missing')
expect(Recent.open(host) and menu.title=='Recent searches' and #menu.item_table==3,'history menu missing')
expect(menu.item_table[1].mandatory=='Public search' and menu.item_table[2].mandatory=='WeRead search','search modes missing')
menu.item_table[1].callback()
expect(opened and opened[1]=='search' and opened[2]=='public' and opened[4].public_search,'public search mode lost')
expect(Recent.open(host));menu.item_table[2].callback()
expect(opened[2]=='auto' and opened[4]==nil,'automatic search mode lost')
expect(Recent.open(host));choose_remove(menu.item_table[1]);expect(top and top.ok_callback,'remove confirmation absent')
top.cancel_callback();expect(#History.list(host).entries==2,'cancel removed history')
choose_remove(menu.item_table[1]).ok_callback()
expect(#History.list(host).entries==1 and menu.item_table[1].text=='auto','confirmed removal failed')
menu:onMenuSelect(menu.item_table[2]);expect(top and top.ok_callback,'clear confirmation absent')
top.ok_callback();expect(#History.list(host).entries==0 and info=='No recent searches yet.','clear failed')
expect(History.record(host,'one',false) and Recent.open(host));local old=choose_remove(menu.item_table[1])
expect(History.record(host,'new',false),'concurrent search failed');old.ok_callback()
expect(#History.list(host).entries==2 and info=='Recent searches changed or could not be saved. Please try again.',
    'stale confirmation removed concurrent search')
local callback=menu.item_table[1].callback;account='other';callback()
expect(opened[2]=='auto','stale menu crossed account boundary')
account=nil;require('weread.ui.shelf_popup').close(owner)
local input={};owner._shelf_popup=input;expect(Recent.open(host,input),'input-owned menu failed')
local previous=menu;require('weread.ui.shelf_popup').close(owner);previous.item_table[1].callback()
expect(opened[2]=='auto','closed menu still opened a search')
local saved,_,scope,original=History.list(host)
expect(History.clear(host,saved,scope,original),'test history could not be reset')
for index=12,1,-1 do assert(History.record(host,'synthetic term '..index,false)) end
expect(Recent.open(host),'multi-page menu did not open')
menu.page=2
local current_menu=menu
local hidden,selected,successor,clear=menu.item_table[1],menu.item_table[6],menu.item_table[7],menu.item_table[13]
local shown=top
menu:onMenuHold(hidden);menu:onMenuSelect(hidden);hidden.callback();menu:onMenuSelect(clear)
expect(top==shown and opened[2]=='auto','hidden rows accepted input')
selected.select_enabled=false
menu:onMenuHold(selected);menu:onMenuSelect(selected)
expect(top==shown and opened[2]=='auto','disabled row accepted input')
selected.select_enabled=nil
local remove=choose_remove(selected);remove.ok_callback()
expect(menu==current_menu and menu.page==2 and menu.focus==6 and menu.item_table[6].text==successor.text
    and #History.list(host).entries==11,'removing from page two lost the neighboring focus')
shown=top
menu:onMenuHold(selected);menu:onMenuSelect(selected);selected.callback();remove.ok_callback()
expect(top==shown and opened[2]=='auto' and #History.list(host).entries==11,'stale row or confirmation remained active')
local active=menu.item_table[6]
local concurrent=choose_remove(active)
expect(History.record(host,active.text,true),'alternate search mode could not be stored')
concurrent.ok_callback()
expect(#History.list(host).entries==12 and menu.item_table[1].text==active.text
    and menu.item_table[1].mandatory=='Public search' and menu.page==2 and menu.focus==7
    and menu.item_table[7].mandatory=='WeRead search','changed history lost the full identity of the selected term')
local closed=choose_remove(menu.item_table[7])
require('weread.ui.shelf_popup').close(owner);closed.ok_callback()
expect(#History.list(host).entries==12 and not host._discovery_menu and not menu._shelf_popup,
    'closing history left a usable confirmation')
local Discovery=require('weread.ui.discovery')
local request=package.loaded['weread.ui.discovery_request']
package.loaded['weread.ui.discovery_request']={load=function(_,kind,term) return kind..':'..term end}
local record=History.record;History.record=function() error('synthetic history storage failure') end
expect(Discovery.loadDiscoveryBatch(host,'search','still works',0)=='search:still works',
    'search failed when local history could not be saved')
History.record=record;package.loaded['weread.ui.discovery_request']=request
local result,current_read,returned
package.loaded['weread.ui.discovery_request']={
    read_saved_search=function(_,source,keyword,public,current,done)
        expect(source==menu and current(),'local read has wrong owner')
        current_read={keyword=keyword,public=public,current=current,done=done}
        return true
    end,
    cancel_search_source=function(_,source)
        if source==menu and current_read then current_read.cancelled=true end
    end,
}
package.loaded['weread.ui.bookstore_navigation']={show=function(_,value,source,_continuation,_direction,back)
    expect(source==owner,'saved result lost originating page')
    result,returned=value,back
end}
expect(Recent.open(host),'history could not reopen for local search')
local page_two=7
menu:onGotoPage(2)
menu:onMenuHold(menu.item_table[page_two]);local stale=top.buttons[1][1].callback
menu:onGotoPage(1);menu:onGotoPage(2);stale()
expect(not current_read and not menu._shelf_popup,'late action survived a page roundtrip')
menu:onMenuHold(menu.item_table[page_two]);top.buttons[1][1].callback()
expect(current_read and current_read.keyword==active.text and not current_read.public,'reading mode did not match row')
current_read.done(nil)
expect(host._discovery_menu==menu and menu.page==2 and info=='No saved results for this search. Search online to save them.',
    'cache miss lost the history menu')
menu:onMenuHold(menu.item_table[page_two]);top.buttons[1][1].callback()
local interrupted=current_read
menu:onGotoPage(1);menu:onGotoPage(2)
expect(interrupted.cancelled and not interrupted.current(),'paging did not retire a pending read')
menu:onMenuHold(menu.item_table[page_two]);top.buttons[1][1].callback()
host._weread_suspended=true;expect(not current_read.current(),'a paused view owned a late result');host._weread_suspended=nil
account='other';expect(not current_read.current(),'a different account owned the result');account=nil
current_read.done('exact batch');expect(result=='exact batch' and not host._discovery_menu,'saved batch did not open')
returned();expect(menu.page==2 and menu.focus==page_two,'cached result Back lost original search focus')
menu:onGotoPage(1)
menu:onMenuHold(menu.item_table[1]);top.buttons[1][1].callback()
expect(current_read.keyword==active.text and current_read.public,'public history row opened ordinary mode')
require('weread.ui.shelf_popup').close(owner)
saved,_,scope,original=History.list(host)
expect(History.clear(host,saved,scope,original),'could not clear history for filter tests')
for index=12,1,-1 do
    assert(History.record(host,index==10 and '合成 Alpha 中篇' or '其他查询 '..index,false))
end
expect(History.record(host,'合成 Alpha 中篇',true) and Recent.open(host),'filter fixture failed')
expect(menu.options.left_icon=='appbar.search' and menu.onLeftButtonTap,'recent history filter missing')
local function prompt_filter()
    menu:onLeftButtonTap()
    expect(menu._shelf_popup==top and type(top.getInputText)=='function','filter input missing')
    return top
end
menu:switchItemTable(nil,nil,7)
local focused=menu.item_table[7]
local original_page=menu.page
local search=prompt_filter();search.buttons[1][3].callback()
expect(menu.page==original_page and menu:getFocusItem().entry==focused,'cancel lost original page or focus')
search=prompt_filter();search.input='中篇\xe3\x80\x80ALPHA';search.buttons[1][2].callback()
expect(menu.page==1 and #menu.item_table==2 and menu.item_table[1].mandatory=='Public search'
    and menu.item_table[2].mandatory=='WeRead search','multiple terms or mode labels lost')
local filtered=menu.item_table[2]
search=prompt_filter();search.input=string.rep('x',4097);search.buttons[1][2].callback()
expect(menu._shelf_popup==search and menu.item_table[2]==filtered and info=='Search text is too long or invalid.',
    'invalid filter replaced the visible rows')
search.buttons[1][3].callback()
menu:onMenuHold(filtered);top.buttons[1][1].callback()
expect(current_read.keyword==filtered.text and not current_read.public,'filtered row opened the wrong source')
current_read.done('filtered batch');returned()
expect(result=='filtered batch' and #menu.item_table==2 and menu.focus==2 and menu.item_table[2].text==filtered.text,
    'Back lost the filter or the selected result')
choose_remove(menu.item_table[2]).ok_callback()
local after=History.list(host).entries
expect(#after==12 and after[1].keyword==filtered.text and after[1].public
    and #menu.item_table==1 and menu.item_table[1].mandatory=='Public search',
    'filtered removal touched a displayed index instead of the matching history entry')
search=prompt_filter();search.input='无法匹配';search.buttons[1][2].callback()
expect(#menu.item_table==1 and menu.item_table[1].select_enabled==false,'empty filter did not show an inert row')
search=prompt_filter();search.buttons[1][1].callback()
expect(menu.page==original_page and menu:getFocusItem().entry.text==focused.text,
    'clear did not restore the previous unfiltered page and focus')
package.loaded['weread.ui.discovery_request']=request
print('recent_searches_ui_spec: '..checks..' checks')
