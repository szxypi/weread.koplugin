package.path = "./?.lua;" .. package.path
local queue, stack, entries, saved, flushes, samples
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
package.preload["util"] = function() return {partialMD5=function(path)
    samples=samples+1
    return entries[path] and (entries[path].checksum or "sample")
end} end
package.preload["ui/widget/pathchooser"] = function() return {new=function(_,options)
    options.onMenuSelect=function(widget,item) widget.path=item.path;return true end
    return options
end} end
G_reader_settings = {
    readSetting=function(_,key) return key=="home_dir" and "/saved" or saved[key] end,
    saveSetting=function(_,key,value) saved[key]=value end,
    delSetting=function(_,key) saved[key]=nil end,
    flush=function() flushes=flushes+1 end,
}
local Picker = require("weread.ui.device_epub")
local Local = require("weread.lib.local_export")
local Recent = require("weread.lib.device_epub_recent")
local path = "/books/个人.EPUB"
local function fixture(reader)
    queue, stack = {}, {}
    saved,flushes,samples={},0,0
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
        assert(entries[target] and not book and not origin and options.dispatch_guard(false))
        assert(self._local_export_departing_document==ui.document)
        self:closeWeReadUI()
        assert(options.dispatch_guard(true))
        self.opens=self.opens+1
        local landed={document={file=target,provider="crengine"},after_open_callback=after,doc_props=self.doc_props}
        landed.weread={ui=landed,settings=self.settings}
        local claimed,unlinked=Local.claim_resume(landed.weread)
        assert(claimed and unlinked and not Local.claim_resume(landed.weread))
        landed.weread._device_epub_document=landed.document
        Local.remember_opened(landed.document)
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
    if already_local then
        host._device_epub_document=host.ui.document
        host.ui.document.provider="crengine"
        Local.remember_opened(host.ui.document)
    end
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
local function select_file(host, file)
    local widget=picker(host)
    widget:onMenuSelect{path=file,is_file=true}
    flush()
end

-- Only the successfully opened ReaderUI may update the device shortcut.
do
    local host=fixture()
    assert(not Picker.recent(host) and samples==0)
    host.doc_props={display_title="  本机\n自定义书名 ", title="原书名"}
    local chooser=picker(host)
    chooser:onMenuSelect{path=path,is_file=true}
    assert(not Recent.recent(host) and flushes==0)
    flush()
    local row=assert(Picker.recent(host))
    assert(row.title=="本机 自定义书名" and row.path==path and flushes==1)
    local reads=samples
    for _=1,10 do assert(Recent.recent(host).title==row.title) end
    assert(samples==reads)

    -- Authenticated and signed-out readers use the same device entry. A test
    -- environment and its FileManager never inherit that entry.
    host.library_db={accountKey=function() return "other-account" end}
    assert(Picker.resume(host,row) and host.opens==2 and flushes==1)
    host.settings.mock_endpoint="http://127.0.0.1"
    assert(not Picker.recent(host) and not Picker.resume(host,row) and not Recent.forget(host,row))
    host.settings.mock_endpoint=nil
    local other="/books/第二本.epub"
    entries[other]={mode="file",size=220,ino=9,dev=1,modification=5,change=6}
    host.doc_props={title=""}
    select_file(host,other)
    local next_row=assert(Recent.recent(host))
    assert(next_row.title=="第二本" and next_row.path==other and flushes==2)
    assert(not Recent.forget(host,row) and not Picker.resume(host,row))
    assert(host.opens==3 and flushes==2)
    local deferred
    host.openFile=function(_,_,callback) deferred=callback;return false end
    select_file(host,path)
    assert(not Local.claim_resume{ui={document={file=path},after_open_callback=deferred}})
    assert(Recent.recent(host).path==other and flushes==2)
    assert(Recent.forget(host,next_row) and not Recent.recent(host))
    assert(not Recent.forget(host,next_row) and not Picker.resume(host,next_row) and entries[other])
    local list=Recent.list(host)
    assert(#list==2 and list[1].path==other and list[2].path==path)
end
do
    local host=fixture()
    select_file(host,path)
    local row=assert(Recent.recent(host))
    entries[path].change=8 -- the ordinary KOReader history updated the EPUB access time
    assert(Recent.recent(host) and Picker.resume(host,row) and flushes==1)
    local reads=samples
    assert(Recent.recent(host) and Recent.recent(host) and reads==samples)
    entries[path].checksum="different content with identical size and modification time"
    assert(not Picker.resume(host,row) and host.notice=="This EPUB is no longer available.")
    entries[path].change=9
    assert(not Recent.recent(host))
    reads=samples
    assert(not Recent.recent(host) and reads==samples)
    entries[path].ino=11
    assert(not Recent.recent(host) and not Picker.resume(host,row))
    entries[path]=nil
    assert(not Recent.recent(host) and not Picker.resume(host,row))
    assert(flushes==1 and host.opens==2)
end
do
    local host=fixture()
    select_file(host,path)
    local row=assert(Recent.recent(host))
    host.openFile=function(_,_,_,_,_,options)
        assert(options.dispatch_guard(false))
        assert(Recent.forget(host,row))
        assert(not options.dispatch_guard(true))
        return false
    end
    assert(not Picker.resume(host,row) and not Recent.recent(host))
end
-- Legacy records stay reachable on disk until an explicit user operation. Menu
-- snapshots do not touch files, and identical display names do not conflate books.
do
    local host=fixture()
    local normal="weread_device_epub_recent"
    local legacy={path=path,title="Shared",stamp="1:3:200:5:6",checksum="sample"}
    saved[normal]=legacy
    local old_home=assert(Recent.recent(host))
    local old_row=assert(Recent.list(host)[1])
    assert(Recent.matches(host,old_home) and Recent.matches_entry(host,old_row))
    local other="/books/second.epub"
    entries[other]={mode="file",size=202,ino=4,dev=1,modification=5,change=6}
    host.doc_props={title="Shared"}
    select_file(host,other)
    assert(not Recent.matches(host,old_home) and Recent.matches_entry(host,old_row))
    local copied=Recent.list(host)
    assert(#copied==2 and copied[1].title==copied[2].title)
    copied[1].title="Changed by a caller"
    assert(not Recent.forget_entry(host,copied[1]) and Recent.list(host)[1].title=="Shared")
    local checkpoint=samples
    local live=entries
    entries=nil -- This fails if listing consults any path on disk.
    assert(#Recent.list(host)==2 and Recent.matches_entry(host,old_row))
    entries=live
    assert(samples==checkpoint and saved[normal].entries[2]==legacy)

    local current=assert(Recent.recent(host))
    assert(Recent.forget(host,current) and not Recent.recent(host) and #Recent.list(host)==2)
    assert(not Picker.resume(host,current) and Picker.resume_entry(host,old_row))
    assert(Recent.recent(host).path==path and #Recent.list(host)==2)
    assert(Recent.forget_entry(host,old_row) and Recent.recent(host).path==other and entries[path])
    select_file(host,path)
    assert(not Recent.matches_entry(host,old_row) and not Picker.resume_entry(host,old_row))
    host.settings.mock_endpoint="http://127.0.0.1"
    select_file(host,path)
    local mock=Recent.list(host)
    host.settings.mock_endpoint=nil
    assert(not Recent.forget_entry(host,mock[1]) and not Picker.resume_entry(host,mock[1]))
    assert(#Recent.list(host)==2 and Recent.recent(host).path==path)
end
do
    local host=fixture()
    local files={}
    for i=1,15 do
        files[i]="/books/test-"..i..".epub"
        entries[files[i]]={mode="file",size=200,ino=i+10,dev=1,modification=5,change=6}
        select_file(host,files[i])
    end
    local list=Recent.list(host)
    assert(#list==12 and list[1].path==files[15] and list[12].path==files[4])
    local removed=entries[files[15]]
    entries[files[15]]=nil
    local fallback=assert(Recent.recent(host))
    assert(fallback.path==files[14] and #Recent.list(host)==12 and not Picker.resume_entry(host,list[1]))
    entries[files[15]]=removed
    assert(not Picker.resume(host,fallback))
    assert(Picker.resume_entry(host,list[12]) and Recent.recent(host).path==files[4])
    assert(Recent.list(host)[12].path==files[5] and #Recent.list(host)==12)
    -- Changing an older file after opening the menu may never open a different
    -- recent book, or promote the replaced file.
    entries[files[14]].checksum="replacement"
    assert(not Picker.resume_entry(host,list[2]) and Recent.recent(host).path==files[4])
    assert(Recent.forget_entry(host,list[2]) and entries[files[14]])
end
do
    local host=fixture()
    select_file(host,path)
    local row=Recent.list(host)[1]
    host.openFile=function(_,_,_,_,_,options)
        assert(options.dispatch_guard(false) and Recent.forget_entry(host,row))
        assert(not options.dispatch_guard(true))
        return false
    end
    assert(not Picker.resume_entry(host,row) and #Recent.list(host)==0)
end
do
    local host=fixture()
    select_file(host,path)
    local old=Recent.list(host)[1]
    entries[path].checksum="new book at same coarse timestamp"
    select_file(host,path)
    local row=assert(Recent.recent(host))
    assert(#Recent.list(host)==1 and row.checksum==entries[path].checksum)
    assert(not Picker.resume_entry(host,old) and Picker.resume_entry(host,row))
end
do
    local host=fixture()
    local open=require("weread.ui.cached_chapter_open")
    local row={kind="file",path=path,name="个人.EPUB",stamp=open.stamp(path)}
    package.loaded["weread.lib.device_library_catalog"]={current=function(root,item)
        return root=="/books" and item==row and item.stamp==open.stamp(item.path)
    end}
    local member
    package.loaded["weread.lib.read_later"]={
        find_device=function() return member end,
        add_device=function(plugin,record)
            if not Recent.entry_stamp(plugin,record) then return nil,"unavailable" end
            member=record
            return record
        end,
        remove=function(_,saved_row)
            assert(member==saved_row);member=nil;return true
        end,
    }
    function host:showTransientInfo(text) self.notice=text end
    local function yes() return true end
    local function no() return false end
    local function button(current)
        return Picker.library_read_later_action(host,"/books",row,current)
    end
    assert(not Picker.open_library_entry(host,"/books",row,no) and host.opens==0)
    local add=assert(button(yes))
    assert(add.text=="Add to Read later" and #Recent.list(host)==0)
    entries[path].checksum="other at same timestamp"
    add.callback()
    assert(not member and host.notice=="This EPUB is no longer available.")
    button(yes).callback()
    assert(member and member.title=="个人" and #Recent.list(host)==0 and host.opens==0 and flushes==0)
    local remove=assert(button(yes))
    assert(remove.text=="Remove from Read later")
    entries[path].checksum="replaced"
    remove.callback()
    assert(member and host.notice=="This EPUB is no longer available.")
    button(yes).callback()
    assert(member and host.notice=="Another copy at this path is in Read later. Remove the old entry from the list first.")
    entries[path].checksum=member.checksum
    button(no).callback()
    assert(member)
    button(yes).callback()
    assert(not member and #Recent.list(host)==0 and flushes==0)
    local old_inode=entries[path].ino
    entries[path].ino=old_inode+1
    assert(not Picker.open_library_entry(host,"/books",row,yes) and not button(yes) and host.opens==0)
    entries[path].ino=old_inode
    assert(Picker.open_library_entry(host,"/books",row,yes) and host.opens==1 and #Recent.list(host)==1)
end
print("device_epub_spec: guarded chooser, native reader handoff and persistent device resume passed")
