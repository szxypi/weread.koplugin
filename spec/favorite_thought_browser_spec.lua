package.path='./?.lua;'..package.path
local widgets = {}
local UI = {}
function UI:show(widget) widgets[#widgets+1]=widget end
function UI:close(widget)
    for i=#widgets,1,-1 do
        if widgets[i]==widget then table.remove(widgets,i);break end
    end
    if widget.onCloseWidget then widget:onCloseWidget() end
end
function UI:getTopmostVisibleWidget() return widgets[#widgets] end
package.loaded['ui/uimanager']=UI
package.loaded['weread.lib.plugin_util']={tr=function(s) return s end}
package.loaded['ffi/util']={template=function(s,x) return s:gsub('%%1',x) end}
package.loaded['weread.lib.protocol']={utf8_substr=function(s,n) return s:sub(1,n) end}
package.loaded['weread.ui.page_scope']={capture=function() return function() return true end end}
local Open={}
function Open.cancel(host,owner)
    local job=host._cached_chapter_open
    if job and job.owner==owner then host._cached_chapter_open=nil end
end
function Open.start(host,owner,current,run,done)
    assert(current())
    host._cached_chapter_open={owner=owner,run=run,current=current,done=done}
end
package.loaded['weread.ui.cached_chapter_open']=Open
local identity='a'
local row={account='a',token='1',preview='preface',book_title='A title',author='A reader'}
local full={account='a',token='1',book_title='A title',author='A reader',content='preface and complete text'}
local removed=0
local list_calls=0
local result
package.loaded['weread.lib.favorite_thoughts']={
    account=function() return identity end,
    list=function(_,account,opts)
        assert(account=='a' and opts.limit==32)
        list_calls=list_calls+1
        return result
    end,
    get=function(_,snapshot) assert(snapshot==row);return full end,
    remove=function() removed=removed+1 end,
}
local widgetMaker={new=function(_,args) return args end}
package.loaded['ui/widget/confirmbox']=widgetMaker
package.loaded['weread.ui.thought_text']={viewer=function(args) return args end,input=function(args) return args end}
package.loaded['weread.ui.favorite_thought_source']={action=function() end}
package.loaded['weread.ui.favorite_thought_card']={action=function() end}
local host={}
function host.showList(_host,_title,rows,_empty,opts)
    local menu={page=1,item_table=rows,choose=opts.on_choice}
    function menu:switchItemTable(_new_title,next_rows,_focus,_parent,subtitle)
        self.item_table,self.subtitle=next_rows,subtitle
    end
    function menu:getPageNumber(index) assert(index);return 1 end
    UI:show(menu)
    return menu
end
function host:showInfo(s) self.info=s end
function host:showInputDialog(dialog) UI:show(dialog) end
local Browser=require('weread.ui.favorite_thoughts')
local function deliver(job)
    if host._cached_chapter_open==job then host._cached_chapter_open=nil end
    if job.current() then job.done(job.run()) end
end
Browser.show(host)
local old=assert(host._cached_chapter_open)
local menu=Browser.show(host)
deliver(old)
assert(list_calls==0 and not old.current())
deliver(assert(host._cached_chapter_open))
assert(menu.item_table[1].retry and menu.subtitle=='Could not load favorite thoughts.')
menu.choose(menu.item_table[1])
result={rows={row}}
deliver(assert(host._cached_chapter_open))
assert(menu.item_table[1].match==row and list_calls==2)
menu.choose(menu.item_table[1])
local viewer=assert(menu._shelf_popup)
assert(viewer.text:find(full.content,1,true))
local remove=viewer.buttons_table[1][1].callback
remove()
local confirm=assert(viewer._shelf_popup)
confirm.cancel_callback()
assert(UI:getTopmostVisibleWidget()==viewer and removed==0)
confirm.ok_callback()
assert(removed==0)
remove()
confirm=assert(viewer._shelf_popup)
identity='b'
confirm.ok_callback()
assert(removed==0)
Browser.cancel(host)
assert(#widgets==0 and host._favorite_thoughts==nil)
identity='a'
menu=Browser.show(host)
local pending=assert(host._cached_chapter_open)
identity='b'
deliver(pending)
assert(list_calls==2 and not menu.item_table[1].match)
Browser.cancel(host)
identity=nil
assert(not Browser.show(host) and #widgets==0 and host.info=='Open a local WeRead account library to view favorite thoughts.')
print('PASS: offline favorite thought browser, retries, stale account and stale callbacks')
