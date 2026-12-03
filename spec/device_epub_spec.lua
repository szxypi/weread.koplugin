package.path = "./?.lua;" .. package.path
local queue, stack, entries
local UI = {}
function UI:nextTick(fn) queue[#queue+1] = fn end
function UI:show(widget) stack[widget] = true end
function UI:isWidgetShown(widget) return stack[widget] == true end
function UI:close(widget)
    if stack[widget] then
        stack[widget] = nil
        if widget.onCloseWidget then widget:onCloseWidget() end
    end
end
local function flush()
    while #queue > 0 do table.remove(queue, 1)() end
end
package.preload["ui/uimanager"] = function() return UI end
package.preload["device"] = function() return {home_dir="/device"} end
package.preload["ffi/util"] = function() return {realpath=function(path)
    return entries[path] and (entries[path].target or path)
end} end
package.preload["libs/libkoreader-lfs"] = function() return {attributes=function(path,key)
    local attr=entries[path]
    if not attr then return end
    if key then return attr[key] end
    return attr
end} end
package.preload["weread.lib.plugin_util"] = function() return {tr=function(text) return text end} end
package.preload["ui/widget/pathchooser"] = function() return {new=function(_,options)
    options.onMenuSelect=function(widget,item) widget.path=item.path;return true end
    return options
end} end
G_reader_settings = {readSetting=function() return "/saved" end}
local Picker = require("weread.ui.device_epub")
local Local = require("weread.lib.local_export")
local path = "/books/个人.EPUB"
local function fixture(reader)
    queue, stack = {}, {}
    entries = {["/saved"]={mode="directory"},["/books"]={mode="directory"},[path]={
        mode="file",size=200,ino=3,dev=1,modification=5,change=6}}
    local ui=reader and {document={file="/books/previous.epub"}} or {file_chooser={path="/books"}}
    local host={ui=ui,settings={get=function(_,key,default)
        if key=="shelf" then return {} end
        return default
    end}, opens=0}
    function host:showInfo(text) self.notice=text end
    function host:closeWeReadUI() self.closed=true end
    function host:openFile(target,after,book,origin,options)
        assert(target==path and not book and not origin and options.dispatch_guard(false))
        assert(self._local_export_departing_document==ui.document)
        self:closeWeReadUI()
        assert(options.dispatch_guard(true))
        self.opens=self.opens+1
        local landed={document={file=target},after_open_callback=after}
        landed.weread={ui=landed}
        local claimed,unlinked=Local.claim_resume(landed.weread)
        assert(claimed and unlinked and not Local.claim_resume(landed.weread))
        after(landed)
    end
    return host
end
local function picker(host)
    assert(Picker.open(host))
    local widget=host._device_epub_picker.chooser
    assert(stack[widget] and widget.select_file and not widget.select_directory)
    return widget
end
for _,reader in ipairs({false,true}) do
    local host=fixture(reader)
    local widget=picker(host)
    assert(widget.path=="/books" and widget.file_filter(path) and not widget.file_filter("notes.txt"))
    assert(widget:onMenuSelect{path="/nested.epub"} and widget.path=="/nested.epub" and not host.closed)
    widget:onMenuSelect{path=path,is_file=true}
    assert(host.opens==0 and not stack[widget])
    flush()
    assert(host.opens==1 and host.closed and not host._device_epub_picker and not host._local_export_departing_document)
end
for _,already_local in ipairs({true,false}) do
    local host=fixture(true)
    host.ui.document.file=path
    if already_local then host._device_epub_document=host.ui.document end
    local widget=picker(host)
    widget.onConfirm(path);UI:close(widget);flush()
    assert(host.closed and host.opens==(already_local and 0 or 1))
end
for _,event in ipairs({"cancel","replace","account","suspend","document","removed","replaced file"}) do
    local host=fixture()
    local account
    host.library_db={accountKey=function() return account end}
    local widget=picker(host)
    widget.onConfirm(path)
    UI:close(widget)
    if event=="cancel" then Picker.cancel(host)
    elseif event=="replace" then picker(host)
    elseif event=="account" then account="different"
    elseif event=="suspend" then host._weread_suspended=true;Picker.cancel(host);host._weread_suspended=nil
    elseif event=="document" then host.ui.document={file=path}
    elseif event=="removed" then entries[path]=nil
    else entries[path].ino=7 end
    flush()
    assert(host.opens==0 and not host.closed,event)
    if event=="removed" or event=="replaced file" then assert(host.notice=="This EPUB is no longer available.") end
end
do
    local host=fixture()
    host.ui.file_chooser.path="/missing"
    local widget=picker(host)
    assert(widget.path=="/saved")
    widget.button_dialog={};UI:show(widget.button_dialog)
    Picker.cancel(host)
    assert(not stack[widget] and not stack[widget.button_dialog])
    widget.onConfirm(path);flush()
    assert(not host._device_epub_picker and host.opens==0)
end
-- A rejected or failed open cannot mark another ReaderUI as a local session.
for _,failure in ipairs({"rejected","error"}) do
    local host,callback=fixture(true)
    host.openFile=function(_,_,opener)
        callback=opener
        if failure=="error" then error("reader unavailable") end
        return false
    end
    local ok,opened=pcall(Local.open_resume,host,path,nil,{unlinked=true})
    assert((failure=="error" and not ok) or (ok and opened==false))
    assert(not host._local_export_departing_document)
    assert(not Local.claim_resume{ui={document={file=path},after_open_callback=callback}})
end
do
    local host=fixture(true)
    local landed,called
    host.openFile=function(_,target,after)
        landed={ui={document={file=target},after_open_callback=after}}
        local claimed,unlinked=Local.claim_resume(landed)
        assert(claimed and not unlinked)
        after({weread=landed})
    end
    Local.open_resume(host,path,function() called=true end,nil,function(fn) return function(r) fn(r) end end)
    assert(called and Local.in_local_resume(landed))
end
print("device_epub_spec: native chooser, guarded file opening, cancellation and reader handoff passed")
