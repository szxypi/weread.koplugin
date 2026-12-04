local stack = {}
local UI = {}
function UI:show(widget) stack[#stack+1] = widget end
function UI:getTopmostVisibleWidget() return stack[#stack] end
function UI:close(widget)
    for i=#stack,1,-1 do
        if stack[i] == widget then table.remove(stack,i);break end
    end
    if widget.onCloseWidget then widget:onCloseWidget() end
end
function UI:nextTick(callback) callback() end
package.loaded['ui/uimanager'] = UI
package.loaded['weread.lib.plugin_util'] = {tr=function(s) return s end}
package.loaded['ffi/util'] = {template=function(s,a) return s:gsub('%%1',function() return a end) end}
local mk = {new=function(_,options) return options end}
package.loaded['ui/widget/inputdialog'] = mk
package.loaded['ui/widget/buttondialog'] = mk
local root, pending_choose
local saved_order='name'
package.loaded['weread.ui.device_library_root'] = {
    get=function() return root end,
    sort=function() return saved_order end,
    set_sort=function(_,order) saved_order=order end,
    choose=function(_,menu,current,done)
        assert(menu == UI:getTopmostVisibleWidget())
        pending_choose=function(path) if current() then root=path;done(path) end end
    end,
}
local host = {ui={},scope=1}
package.loaded['weread.ui.page_scope'] = {capture=function()
    local visit=host.scope
    return function() return host.scope==visit end
end}
local Open = {}
function Open.cancel(plugin,owner)
    local request=plugin._cached_chapter_open
    if request and request.owner==owner then plugin._cached_chapter_open=nil end
end
function Open.start(plugin,owner,current,task,done,opts)
    assert(current() and opts.max_bytes>0)
    plugin._cached_chapter_open={owner=owner,current=current,task=task,done=done}
    return true
end
package.loaded['weread.ui.cached_chapter_open']=Open
local function finish(request)
    assert(request)
    if host._cached_chapter_open==request then host._cached_chapter_open=nil end
    if request.current() then request.done(request.task()) end
end
local dir = {kind='directory',name='novels',path='/books/novels',stamp='dir'}
local file = {kind='file',name='sample.epub',path='/books/novels/sample.epub',stamp='stamp'}
local first = {kind='file',name='local.EPUB',path='/books/local.EPUB',stamp='file'}
local scans,miss,changed=0,false,false
local last
package.loaded['weread.lib.device_library_catalog'] = {
    current=function(_,item) return item==dir and not changed end,
    scan=function(folder,path,options)
        scans=scans+1
        assert(folder==root)
        last=options
        if miss then return nil,'unavailable' end
        if options.query=='none' then return {rows={},partial=true,stamp='dir'} end
        if options.query~='' then return {rows={file},stamp='dir'} end
        if options.after then assert(options.after==first);return {rows={file}} end
        if path==root then return {rows={dir,first},next_after=first,stamp='root'} end
        return {rows={file},stamp='dir'}
    end,
}
local opened,later,details
package.loaded['weread.ui.device_epub'] = {
    open_library_entry=function(_,folder,entry,current) assert(current() and folder==root);opened=entry end,
    library_read_later_action=function(_,_,entry,current,dismiss)
        return {text='Add',callback=function() if current() then later=entry;dismiss() end end}
    end,
}
package.loaded['weread.ui.device_library_details']={show=function(_,_,entry,menu,current)
    assert(current() and menu==UI:getTopmostVisibleWidget())
    details=entry
end}
function host.showList(plugin,_,rows,_,opts)
    local menu={item_table=rows,page=1,choose=opts.on_choice}
    function menu:getPageNumber(index) return math.ceil(index/3) end
    function menu:getFocusItem() return {idx=self.focus} end
    function menu:getFirstVisibleItemIndex() return 3*(self.page-1)+1 end
    function menu:switchItemTable(_,next_rows,focus)
        self.item_table,self.page,self.focus=next_rows,self:getPageNumber(focus),focus
    end
    function menu:onClose() UI:close(self);return true end
    plugin:showInputDialog(menu)
    return menu
end
function host.showInputDialog(_host,widget)
    function widget:getInputText() return self.value end
    UI:show(widget)
end
function host:showInfo(msg) self.info=msg end
local browser=require('weread.ui.device_library')
local menu=assert(browser.show(host))
local function row(key)
    for _,v in ipairs(menu.item_table) do
        if v.action==key or v.entry and v.entry.name==key or v.text==key then return v end
    end
end
local function select(key)
    local selected=assert(row(key),key)
    menu.page=menu:getPageNumber(selected.index)
    menu.choose(selected)
end
local function button(key)
    for _,group in ipairs(assert(UI:getTopmostVisibleWidget().buttons)) do
        for _,item in ipairs(group) do if item.id==key then return item end end
    end
    error('button missing '..key)
end
local function search(query)
    assert(menu:onShowMenu())
    local dialog=UI:getTopmostVisibleWidget()
    dialog.value=query
    button('search').callback()
end
local function complete() finish(assert(host._cached_chapter_open)) end
assert(not host._cached_chapter_open and #menu.item_table==1)
select('choose');pending_choose('/books')
assert(scans==0);complete()
assert(scans==1 and row('local.EPUB').entry==first and row('novels').text=='novels/')
local old=row('local.EPUB')
select('novels');complete()
assert(row('sample.epub') and row('Parent folder'))
menu.choose(old)
assert(not opened)
select('sample.epub')
assert(opened==file)
local current_file=row('sample.epub')
menu:onMenuHold(current_file)
button('book_details').callback()
assert(details==file and UI:getTopmostVisibleWidget()==menu)
menu:onMenuHold(current_file)
button('read_later').callback()
assert(later==file and UI:getTopmostVisibleWidget()==menu)
menu:onClose();complete()
assert(menu.focus==row('novels').index)
select('next');complete()
assert(last.after==first and row('previous'))
select('previous');complete()
search('sample');complete()
assert(row('novels/sample.epub').entry==file)
search('none');complete()
assert(row('Some folders or files could not be searched.') and not row('No matching EPUB files.'))
search('');complete()
assert(row('local.EPUB') and not row('back'))
select('next');complete()
search('sample');complete()
select('options');button('modified').callback();complete()
menu:onClose();complete()
assert(last.sort=='modified' and not last.after and row('novels') and not row('previous'))
assert(last.sort=='modified' and not last.after)
changed=true
select('novels');complete()
assert(row('This folder is unavailable.') and row('retry'))
changed=false
select('retry');complete()
assert(row('sample.epub'));menu:onClose();complete()
miss=true
select('options');button('refresh').callback();complete()
assert(row('This folder is unavailable.') and root=='/books')
miss=false
select('retry');complete()
select('novels')
local abandoned=host._cached_chapter_open
local before=scans
browser.cancel(host)
finish(abandoned)
assert(scans==before and #stack==0)
menu=browser.show(host)
local old_request=host._cached_chapter_open
host.scope=host.scope+1
finish(old_request)
assert(scans==before)
browser.cancel(host)
root=nil
menu=browser.show(host)
select('choose');browser.cancel(host);pending_choose('/other')
assert(root==nil and #stack==0)
print('PASS: native device library browser, search, batches, entry actions, retry and stale owners')
