-- Verify the local-by-book view without depending on the cloud list.
local function large_book_search(host,catalog,counters,wait,tick)
    local Catalog=require('weread.ui.notebook_catalog')
    local Stored=require('weread.lib.notebook_catalog_store')
    local Notes=require('weread.lib.my_cloud_marks_store')
    local Search=require('weread.lib.shelf_search')
    local UI=require('ui/uimanager')
    local tr=require('weread.lib.plugin_util').tr
    local ffi=require('ffi')
    local parent=tonumber(ffi.C.getpid())
    local library,codec=host.library_db,host.client
    local store=Stored:new(library,codec,library:accountKey())
    local many={schema=1,fetched_at=1000,books=codec:json_decode('[]')}
    local snapshot={schema=1,fetched_at=1000,updated=codec:json_decode('[]')}
    local notes=Notes:new(library,codec)
    for index=1,5000 do
        local id=tostring(950000+index)
        many.books[index]={bookId=id,title='Large searchable catalogue '..index,
            author=index==157 and 'Exact Local Author' or 'Synthetic Author',noteCount=index,bookmarkCount=0,reviewCount=0}
        if index<=160 then snapshot.book_id=id;assert(notes:write(snapshot)) end
    end
    assert(store:write(many) and Catalog.show(host))
    local owner=assert(host._notebook_owner)
    wait(function() return not owner.context end)
    local menu=owner.menu
    local function control(label)
        for _,item in ipairs(menu.item_table) do if item.text==tr(label) then return item end end
        error('missing notebook action '..label)
    end
    local function submit(source)
        local search=assert(source._shelf_popup)
        search:setInputText('950157 Exact Local Author');search.buttons[1][2].callback()
    end
    local baseline=tonumber(counters[0]);counters[85]=0
    local original_matches=Search.matches
    local slow=true
    Search.matches=function(book,...)
        assert(tonumber(ffi.C.getpid())~=parent,'large notebook matching ran on the interface')
        if slow then slow=false;require('socket').sleep(.8) end
        counters[85]=counters[85]+1
        return original_matches(book,...)
    end
    local unfiltered=menu.item_table
    menu:onMenuSelect(control('Search notebooks'));submit(menu)
    local job=assert(owner.context);assert(job.worker.job and not host.busy_message and menu.item_table==unfiltered)
    local heartbeat=false;UI:scheduleIn(.1,function() heartbeat=true end)
    wait(function() return heartbeat end)
    assert(owner.context==job and counters[85]==0 and menu.item_table==unfiltered)
    wait(function() return host.busy_message~=nil end)
    host.busy_message:onTapClose()
    assert(not owner.context and menu.item_table==unfiltered and not owner.search and counters[85]==0)

    slow=false
    menu:onMenuSelect(control('Search notebooks'));submit(menu)
    wait(function() return not owner.context end)
    local function selected(source)
        local count,wanted=0
        for _,item in ipairs(source.item_table) do
            if item.notebook_id then count=count+1;wanted=item end
        end
        assert(count==1 and wanted.notebook_id=='950157')
        source:onMenuSelect(wanted)
        assert(source._shelf_popup.title=='Large searchable catalogue 157')
        UI:close(source._shelf_popup);tick()
    end
    selected(menu)
    menu:onMenuSelect(control('Sort notebooks'));assert(menu._shelf_popup).buttons[2][1].callback();tick()
    assert(counters[85]==5000 and not host.busy_message)
    menu:onMenuSelect(control('Browse saved notes by book'))
    wait(function() return not owner.context end)
    local saved=assert(menu._shelf_popup)
    local count=0
    for _,item in ipairs(saved.item_table) do if item.notebook_id then count=count+1 end end
    assert(count>=160)
    saved:onLeftButtonTap();submit(saved)
    assert(owner.context and owner.context.worker.job and not host.busy_message)
    wait(function() return not owner.context end)
    selected(saved)
    Search.matches=original_matches
    assert(counters[85]==5000+count and tonumber(counters[0])==baseline)
    Catalog.cancel(host)
    assert(store:write(catalog))
    local db=assert(library:open())
    db:exec("DELETE FROM my_cloud_marks WHERE book_id BETWEEN '950001' AND '950160'")
    db:close()
end

local function export_saved_notes(host,owner,mode,find,wait)
    local Export=require('weread.lib.cloud_notes_export')
    local Output=require('weread.lib.notes_export_file')
    local Notes=require('weread.lib.my_cloud_marks_store')
    local UI=require('ui/uimanager')
    local tr=require('weread.lib.plugin_util').tr
    local lfs=require('libs/libkoreader-lfs')
    local ffi=require('ffi')
    local parent=tonumber(ffi.C.getpid())
    local imported='CB_SavedExport'
    local marks=Notes:new(host.library_db,host.client)
    if mode=='live' then
        local rows=host.client:json_decode('[]')
        rows[1]={bookmarkId='private-export-identifier',type=1,markText='批量导出导入书摘录',createTime=1000}
        assert(marks:write{schema=1,book_id=imported,fetched_at=1000,updated=rows})
        local alternate=require('weread.lib.library_db'):new{
            data_dir=host.settings.data_dir,get=function(_,key,default)
                return key=='account' and {user_vid='900199'} or default
            end,
        }
        assert(alternate:accountKey()~=host.library_db:accountKey())
        rows[1].markText='另一个账号的已保存笔记'
        assert(Notes:new(alternate,host.client):write{schema=1,book_id=imported,fetched_at=1000,updated=rows})
    end
    assert(marks:read(imported),'imported notes did not survive restart')
    local directory=assert(require('weread.lib.notes_export').directory(host.settings))
    local previous=assert(Output.create(directory,tr('My notebooks'),'txt'))
    assert(previous:write('already exported') and previous:sync() and previous:accept(16))
    local function read(path)
        local file=assert(io.open(path,'rb'));local bytes=file:read('*a');file:close();return bytes
    end
    local function launch()
        local action=assert(find(owner.menu,'text',tr('Export all saved notebook notes')))
        owner.menu:onMenuSelect(action)
        local prompt=assert(owner.menu._shelf_popup)
        assert(prompt.ok_text==tr('Plain text (TXT)'))
        prompt.ok_callback()
        local job=assert(owner.export_job)
        assert(owner.export_worker.job.pid~=parent and job.output.path:match('%.txt%.part$'))
        return job.output.path
    end
    local write=Export.write_collection
    Export.write_collection=function(...)
        assert(tonumber(ffi.C.getpid())~=parent,'bulk export ran in the reader process')
        require('socket').sleep(.3)
        return write(...)
    end
    local partial=launch()
    local unpublished=partial:sub(1,-6)
    assert(lfs.attributes(partial) and (unpublished==previous.path or not lfs.attributes(unpublished)))
    assert(host.busy_message):onTapClose()
    assert(not owner.export_job and not lfs.attributes(partial))
    partial=launch()
    local open_file,opened=host.openFile
    host.openFile=function(_,path) assert(not opened);opened=path end
    wait(function() return not owner.export_job end)
    local completion=assert(host._notes_export_completion)
    assert(not opened and completion.ok_text==tr('Open exported notes'))
    local exported=assert(completion.text:match('\n([^\n]+%.txt)$'))
    completion.ok_callback()
    host.openFile=open_file
    assert(opened==exported and not host._notes_export_completion)
    assert(exported~=previous.path and not lfs.attributes(partial) and read(previous.path)=='already exported')
    local bytes=read(exported)
    assert(bytes:find('Synthetic saved book',1,true) and bytes:find('Separate local thought',1,true)
        and bytes:find('批量导出导入书摘录',1,true) and bytes:find(tr('Not saved on this device'),1,true)
        and not bytes:find('另一个账号的已保存笔记',1,true) and not bytes:find('private-export-identifier',1,true))
    local document=assert(require('document/documentregistry'):openDocument(exported))
    assert(document:loadDocument());document:render()
    local results=document:findAllText('批量导出导入书摘录',false,3,20,false,0)
    document:close()
    assert(type(results)=='table' and #results==1,'KOReader could not search for the merged note')
    Export.write_collection=write

    local db=assert(host.library_db:open())
    local stmt=assert(db:prepare('SELECT payload FROM my_cloud_marks WHERE book_id=?'))
    local payload=assert(stmt:bind(imported):step()[1]);stmt:close()
    local function replace(value)
        local update=assert(db:prepare('UPDATE my_cloud_marks SET payload=? WHERE book_id=?'))
        update:bind(value,imported):step();update:close()
    end
    replace('unreadable synthetic cache')
    partial=launch();wait(function() return not owner.export_job end)
    local partial_completion=assert(host._notes_export_completion,'a malformed row prevented all readable notes from being exported')
    local partial_export=assert(partial_completion.text:match('\n([^\n]+%.txt)$'))
    local notice=require('weread.lib.plugin_util').T(tr('Partial export. Skipped %1 unreadable snapshots across %2 books.'),1,1)
    assert(partial_completion.text:find(notice,1,true) and partial_completion.ok_text==tr('Open exported notes'))
    UI:close(partial_completion)
    local partial_bytes=read(partial_export)
    assert(partial_bytes:find(notice,1,true) and partial_bytes:find('Separate local thought',1,true)
        and not partial_bytes:find('批量导出导入书摘录',1,true) and not partial_bytes:find('unreadable synthetic cache',1,true))
    assert(partial_export~=exported and partial_export~=previous.path and not lfs.attributes(partial)
        and read(exported)==bytes and read(previous.path)=='already exported')
    replace(payload);db:close()
    assert(os.remove(previous.path) and os.remove(exported) and os.remove(partial_export))
end

local function search_drafts(host,owner,id,counters,wait,tick)
    local Draft=require('weread.lib.mark_draft')
    local Service=require('weread.lib.mark_edit_service')
    local Popup=require('weread.ui.shelf_popup')
    local Find=require('weread.lib.shelf_search')
    local tr=require('weread.lib.plugin_util').tr
    local before=tonumber(counters[0])
    local marks=Service.new_journal(host.library_db,host.client,{highlights=true})
    local bookmarks=Service.new_journal(host.library_db,host.client)
    local function deletion(journal,operation,row)
        local reference=assert(Draft.deletion_reference(operation,row))
        assert(Draft.save(journal,host.client,id,operation,{reference=reference,direct=false}))
    end
    for index=1,15 do
        deletion(bookmarks,'bookmark_delete',{bookmarkId='book-draft-'..index,type=0,chapterUid=1,
            range=tostring(index),markText='Bookmark search fixture '..index})
        deletion(marks,'delete',{bookmarkId='mark-draft-'..index,type=1,chapterUid=1,range='1-4',
            markText=index==1 and string.rep('字',90)..' Café Tail' or 'Highlight search fixture '..index})
    end
    local appearance=assert(Draft.appearance_reference{bookmarkId='look-draft',type=1,chapterUid=1,range='1-4',
        markText='Changed appearance quote',style=1,colorStyle=0})
    assert(Draft.save(marks,host.client,id,'appearance',{reference=appearance,direct=false,style=2,color=0}))
    local function menu_row(menu,text)
        for n,item in ipairs(menu.item_table) do
            if item.text==tr(text) then menu:onGotoPage(menu:getPageNumber(n));return item end
        end
    end
    local function list(menu,ctx)
        wait(function()
            local widget=menu._shelf_popup
            return widget and widget.item_table
        end)
        assert(ctx.mark_editor)
        return assert(menu._shelf_popup)
    end
    local menu=owner.menu
    menu:onMenuSelect(assert(menu_row(menu,'Local bookmark and highlight drafts')))
    local drafts=list(menu,owner)
    assert(drafts.page_num>=2 and #drafts.item_table==31)
    drafts:onGotoPage(2)
    local focus=drafts:getFocusItem()
    local old_position=focus and focus.idx
    local old_item=drafts.item_table[drafts:getFirstVisibleItemIndex()]
    local misses=0
    for _,item in ipairs(drafts.item_table) do
        if item.text:find('Café Tail',1,true) then misses=misses+1 end
    end
    assert(misses==0,'full excerpt leaked into a draft preview')
    local function search(widget,query,clear)
        assert(widget:onLeftButtonTap())
        local input=assert(widget._shelf_popup)
        assert(input.title==tr('Search annotation drafts'))
        if query then input:setInputText(query) end
        input.buttons[1][clear and 1 or 2].callback()
        wait(function() return not host._cached_chapter_open end)
    end
    local old_find=Find.cached_fold
    local parent=tonumber(require('ffi').C.getpid())
    Find.cached_fold=function(...)
        assert(tonumber(require('ffi').C.getpid())~=parent,'draft search ran on the interface')
        return old_find(...)
    end
    search(drafts,'  ９０００９９ ＣＡＦÉ tail  ')
    Find.cached_fold=old_find
    assert(#drafts.item_table==1 and drafts.item_table[1].text:find(tr('Highlight deletion request'),1,true)
        and not drafts.item_table[1].text:find('Café Tail',1,true))
    old_item.callback()
    assert(menu._shelf_popup==drafts and not owner.child,'a pre-filter row acted on the new list')
    assert(drafts:onLeftButtonTap())
    local input=assert(drafts._shelf_popup)
    assert(input:getInputText()=='９０００９９ ＣＡＦÉ tail')
    input:setInputText('canceled query')
    input.buttons[1][3].callback()
    assert(#drafts.item_table==1)
    search(drafts,'not in any draft')
    assert(#drafts.item_table==1 and drafts.item_table[1].text==tr('No matching annotation drafts.')
        and drafts.item_table[1].select_enabled==false)
    search(drafts,nil,true)
    assert(#drafts.item_table==31 and drafts.page==2)
    if old_position then assert(drafts:getFocusItem().idx==old_position) end

    search(drafts,'synthetic saved BOOK appearance')
    assert(#drafts.item_table==1 and drafts.item_table[1].text:find(tr('Highlight appearance draft'),1,true))
    drafts.item_table[1].callback()
    wait(function() return owner.child and owner.child.mark_editor end)
    local child=owner.child
    local dialog=assert(child.mark_editor.dialog)
    assert(child.id==id and not child.bookmarks and dialog.title==tr('Highlight appearance draft')
        and dialog.text:find('Changed appearance quote',1,true))
    Popup.close(child.menu);tick()
    child.menu:onMenuSelect(assert(menu_row(child.menu,'Local highlight drafts')))
    local one_book=list(child.menu,child)
    assert(#one_book.item_table==16)
    search(one_book,'900099 appearance')
    assert(#one_book.item_table==1 and one_book.item_table[1].text:find(tr('Highlight appearance draft'),1,true))
    host:cancelMyCloudMarks()
    for _,journal in ipairs({marks,bookmarks}) do
        for _,draft in ipairs(assert(journal:drafts())) do assert(journal:delete_draft(draft)) end
    end
    assert(counters[0]==before and counters[1]==0,'draft search or opening a local draft used the network')
end

return function(host,mode,catalog,counters,wait,tick)
    local UI=require('ui/uimanager')
    local Catalog=require('weread.ui.notebook_catalog')
    local Stored=require('weread.lib.notebook_catalog_store')
    local Notes=require('weread.lib.my_cloud_marks_store')
    local ffi=require('ffi')
    local parent=tonumber(ffi.C.getpid())
    local tr=require('weread.lib.plugin_util').tr
    local account=host.library_db:accountKey()
    local id='900099'
    local before=tonumber(counters[0])
    local long_thought=string.rep('原文😀\n',10000)
    if mode=='live' then
        local books=host.settings:get('books',{})
        books[id]={book_id=id,title='Synthetic saved book',author='Local author',_library_account_key=account}
        host.settings:set('books',books);host.settings:flush()
        assert(host.library_db:putChapters(id,{{chapterUid='1',title='Synthetic cached chapter'}}))
        local reviews=host.client:json_decode('[]')
        reviews[1]={reviewId='saved-extra-review',content='Separate local thought',isPrivate=1}
        reviews[2]={reviewId='saved-long-review',content=long_thought,isPrivate=1}
        assert(Notes:new(host.library_db,host.client,'thoughts'):write{
            schema=1,book_id=id,fetched_at=1000,reviews=reviews})
    else
        local db=assert(host.library_db:open())
        db:exec("DELETE FROM profile_state WHERE name='notebook_catalog'")
        db:close()
    end
    local link_available=host.isNetworkLinkAvailable
    if mode=='reopen' then host.isNetworkLinkAvailable=function() return true end end
    assert(Catalog.show(host))
    local owner=assert(host._notebook_owner)
    wait(function() return not owner.context end)
    host.isNetworkLinkAvailable=link_available
    assert((owner.value~=nil)==(mode=='live'))
    assert(not host.busy_message and counters[0]==before and counters[1]==0,
        'starting with locally saved notes tried to load the cloud catalog')
    local function find(menu,key,value)
        for index,item in ipairs(menu.item_table) do
            if item[key]==value then menu:onGotoPage(menu:getPageNumber(index));return item end
        end
    end
    local menu=owner.menu
    menu:onMenuSelect(assert(find(menu,'text',tr('Browse saved notes by book'))))
    wait(function() return not owner.context end)
    local saved=assert(menu._shelf_popup)
    assert(saved.title==tr('Books with saved notes'))
    local count=0
    for _i,item in ipairs(saved.item_table) do if item.notebook_id==id then count=count+1 end end
    assert(count==1,'two saved categories did not merge into one book')
    local entry=assert(find(saved,'notebook_id',id))
    assert(entry.text=='Synthetic saved book' and entry.mandatory=='Local author')
    local function sort_books(group,direction)
        saved:onMenuSelect(assert(find(saved,'text',tr('Sort notebooks'))))
        local sort=assert(saved._shelf_popup)
        sort.buttons[group][direction].callback();tick()
        assert(not saved._shelf_popup)
    end
    sort_books(3,1)
    assert(saved.item_table[2].notebook_id==id and saved.item_table[1].mandatory==tr('Author A-Z'))
    saved:onMenuSelect(entry);assert(not saved._shelf_popup,'stale notebook result opened after sorting')
    saved:onLeftButtonTap()
    local search=assert(saved._shelf_popup)
    search:setInputText('Local author');search.buttons[1][2].callback()
    sort_books(2,2)
    assert(#saved.item_table==2 and saved.item_table[1].mandatory==tr('Title Z-A'))
    entry=assert(find(saved,'notebook_id',id),'sort cleared the offline search')
    saved:onMenuSelect(entry)
    local choices=assert(saved._shelf_popup)
    assert(#choices.buttons==3)
    choices.buttons[2][1].callback()
    wait(function() return not saved.saved_note_open end)
    local opened=assert(host._my_marks_owner)
    assert(opened.id==id and opened.thoughts and not opened.context)
    assert(opened.value.reviews[2].content==long_thought,'streaming changed a long thought')
    local thought=assert(find(opened.menu,'my_note_id','saved-extra-review'))
    opened.menu:onMenuSelect(thought)
    assert(opened.menu._shelf_popup.text:find('Separate local thought',1,true))
    host:cancelMyCloudMarks()
    saved:onMenuSelect(entry)
    choices=assert(saved._shelf_popup)
    local get_titles=host.library_db.getChapterTitles
    counters[83]=0
    host.library_db.getChapterTitles=function(self,book,ids)
        assert(tonumber(ffi.C.getpid())~=parent,'bookmark title lookup ran on the interface')
        counters[83]=counters[83]+1
        return get_titles(self,book,ids)
    end
    choices.buttons[3][1].callback()
    wait(function() return not saved.saved_note_open end)
    host.library_db.getChapterTitles=get_titles
    assert(counters[83]==1,'bookmark chapter name was not resolved alongside the saved snapshot')
    opened=assert(host._my_marks_owner)
    assert(opened.id==id and opened.bookmarks and not opened.context)
    local bookmark=assert(find(opened.menu,'my_note_id','saved-point-extra'),'bookmark without preview was lost')
    assert(bookmark.text=='Synthetic cached chapter','bookmark did not use the indexed chapter title')
    host:cancelMyCloudMarks()
    local marks=Notes:new(host.library_db,host.client)
    local previous=assert(marks:read(id))
    local many=host.client:json_decode('[]')
    local padding=string.rep('笔记正文',42)
    for index=1,5000 do
        many[index]={bookmarkId='synthetic-filter-'..index,type=index%2,
            markText='合成示例 😀 filterword '..index..' '..padding,createTime=index}
    end
    assert(marks:write{schema=1,book_id=id,fetched_at=1000,chapters=previous.chapters,updated=many})
    local Protocol=require('weread.lib.protocol')
    local substr,previews=Protocol.utf8_substr,0
    Protocol.utf8_substr=function(value,limit)
        if limit==80 and value:find('filterword',1,true) then previews=previews+1 end
        return substr(value,limit)
    end
    local read,interface_reads=Notes.read,0
    local decode=host.client.json_decode
    local note_frames,max_note_frame=0,0
    function host.client:json_decode(bytes,...)
        if host._my_marks_loading_source==saved and tonumber(ffi.C.getpid())==parent then
            note_frames=note_frames+1;max_note_frame=math.max(max_note_frame,#bytes)
        end
        return decode(self,bytes,...)
    end
    counters[82]=0
    Notes.read=function(self,book_id)
        if book_id==id then
            if tonumber(ffi.C.getpid())==parent then interface_reads=interface_reads+1
            else require('socket').sleep(.8);counters[82]=counters[82]+1 end
        end
        return read(self,book_id)
    end
    local function open_marks()
        saved:onMenuSelect(entry)
        assert(saved._shelf_popup).buttons[1][1].callback()
    end
    open_marks()
    assert(saved.saved_note_open.worker.job and not host.busy_message and not host._my_marks_owner)
    local read_heartbeat=false;UI:scheduleIn(.1,function() read_heartbeat=true end)
    wait(function() return read_heartbeat end)
    assert(saved.saved_note_open and counters[82]==0,'the interface did not process a timer during the local read')
    wait(function() return host.busy_message~=nil end)
    host.busy_message:onTapClose()
    assert(not saved.saved_note_open and not host._my_marks_owner and menu._shelf_popup==saved)
    open_marks()
    wait(function() return note_frames>=64 or not saved.saved_note_open end)
    assert(note_frames>=64 and note_frames<5000 and saved.saved_note_open and not host._my_marks_owner,
        'the entire notes snapshot was decoded before cancellation')
    assert(host.busy_message):onTapClose()
    assert(not saved.saved_note_open and not host._my_marks_owner and menu._shelf_popup==saved)
    note_frames,max_note_frame=0,0
    open_marks()
    wait(function() return not saved.saved_note_open end)
    host.client.json_decode=decode
    Notes.read=read
    assert(note_frames>=5000 and max_note_frame<2048,'an oversized frame was decoded on the interface')
    assert(interface_reads==0 and counters[82]==2,'opening or retrying unexpectedly reread the snapshot')
    local notes=assert(host._my_marks_menu)
    local note_items,entry_layout=0
    for _,item in ipairs(notes.item_table) do
        if item.my_note_id then
            note_items=note_items+1
            entry_layout=entry_layout or getmetatable(item)
            assert(getmetatable(item)==entry_layout and not rawget(item,'text')
                and not rawget(item,'text_func') and not rawget(item,'callback'),
                'opening the list allocated per-note display or action functions')
        end
    end
    assert(note_items==5000 and previews>0 and previews<40,'opening formatted notes outside the visible page')
    local function choose(label) notes:onMenuSelect(assert(find(notes,'text',tr(label)))) end
    local Search=require('weread.lib.shelf_search')
    local original_find,checked,delayed=Search.find,0,false
    counters[80]=0
    Search.find=function(value,...)
        if type(value)=='string' then
            if tonumber(ffi.C.getpid())==parent then checked=checked+1
            else
                if not delayed then delayed=true;require('socket').sleep(.5) end
                counters[80]=counters[80]+1
            end
        end
        return original_find(value,...)
    end
    local function submit()
        choose('Search saved notes')
        search=assert(notes._shelf_popup)
        search:setInputText('filterword');search.buttons[1][2].callback()
    end
    local note_owner=assert(host._my_marks_owner)
    submit()
    assert(note_owner.note_search_job and note_owner.note_search_job.worker.job and not note_owner.search and checked==0)
    local heartbeat=false;UI:scheduleIn(.1,function() heartbeat=true end)
    wait(function() return heartbeat end)
    assert(note_owner.note_search_job and host.busy_message and counters[80]==0)
    host.busy_message:onTapClose()
    assert(not note_owner.note_search_job and not note_owner.search,'cancelling replaced the previous list')
    submit()
    wait(function() return not note_owner.note_search_job end)
    assert(note_owner.search=='filterword' and checked==0 and counters[80]==5000)
    choose('Highlights only')
    choose('Sort saved notes')
    assert(notes._shelf_popup).buttons[2][1].callback()
    choose('All cloud marks')
    assert(checked==0 and counters[80]==5000,'changing type and sort rescanned the existing query')
    Search.find=original_find
    local last=assert(find(notes,'my_note_id','synthetic-filter-1'))
    assert(not rawget(last,'callback') and last.text:find('filterword 1',1,true))
    notes:onMenuSelect(last)
    assert(notes._shelf_popup.text:find('filterword 1',1,true))
    assert(type(rawget(last,'callback'))=='function' and previews<256,'opening one note formatted the rest of the list')
    Protocol.utf8_substr=substr
    assert(marks:write(previous))
    UI:close(saved);tick()
    assert(not host._my_marks_owner and not menu._shelf_popup)
    export_saved_notes(host,owner,mode,find,wait)
    search_drafts(host,owner,id,counters,wait,tick)
    assert(tonumber(counters[0])==before,'saved book browsing issued a request')
    Catalog.cancel(host)
    if mode=='reopen' then
        assert(Stored:new(host.library_db,host.client,account):write(catalog))
    end
    large_book_search(host,catalog,counters,wait,tick)
end
