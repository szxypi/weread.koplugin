-- Verify the local-by-book view without depending on the cloud list.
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
    if mode=='live' then
        local books=host.settings:get('books',{})
        books[id]={book_id=id,title='Synthetic saved book',author='Local author',_library_account_key=account}
        host.settings:set('books',books);host.settings:flush()
        assert(host.library_db:putChapters(id,{{chapterUid='1',title='Synthetic cached chapter'}}))
        local reviews=host.client:json_decode('[]')
        reviews[1]={reviewId='saved-extra-review',content='Separate local thought',isPrivate=1}
        assert(Notes:new(host.library_db,host.client,'thoughts'):write{
            schema=1,book_id=id,fetched_at=1000,reviews=reviews})
    else
        local db=assert(host.library_db:open())
        db:exec("DELETE FROM profile_state WHERE name='notebook_catalog'")
        db:close()
    end
    assert(Catalog.show(host))
    local owner=assert(host._notebook_owner)
    wait(function() return not owner.context end)
    assert((owner.value~=nil)==(mode=='live'))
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
    saved:onLeftButtonTap()
    local search=assert(saved._shelf_popup)
    search:setInputText('Local author');search.buttons[1][2].callback()
    assert(#saved.item_table==1 and saved.item_table[1].notebook_id==id)
    saved:onMenuSelect(saved.item_table[1])
    local choices=assert(saved._shelf_popup)
    assert(#choices.buttons==3)
    choices.buttons[2][1].callback()
    wait(function() return not saved.saved_note_open end)
    local opened=assert(host._my_marks_owner)
    assert(opened.id==id and opened.thoughts and not opened.context)
    local thought=assert(find(opened.menu,'my_note_id','saved-extra-review'))
    opened.menu:onMenuSelect(thought)
    assert(opened.menu._shelf_popup.text:find('Separate local thought',1,true))
    host:cancelMyCloudMarks()
    saved:onMenuSelect(saved.item_table[1])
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
    for index=1,5000 do
        many[index]={bookmarkId='synthetic-filter-'..index,type=index%2,
            markText='合成示例 😀 filterword '..index,createTime=index}
    end
    assert(marks:write{schema=1,book_id=id,fetched_at=1000,chapters=previous.chapters,updated=many})
    local Protocol=require('weread.lib.protocol')
    local substr,previews=Protocol.utf8_substr,0
    Protocol.utf8_substr=function(value,limit)
        if limit==80 and value:find('filterword',1,true) then previews=previews+1 end
        return substr(value,limit)
    end
    local read,interface_reads=Notes.read,0
    counters[82]=0
    Notes.read=function(self,book_id)
        if book_id==id then
            if tonumber(ffi.C.getpid())==parent then interface_reads=interface_reads+1
            else require('socket').sleep(.8);counters[82]=counters[82]+1 end
        end
        return read(self,book_id)
    end
    local function open_marks()
        saved:onMenuSelect(saved.item_table[1])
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
    wait(function() return not saved.saved_note_open end)
    Notes.read=read
    assert(interface_reads==0 and counters[82]==1,'the successful open did not read exactly once in the worker')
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
    assert(tonumber(counters[0])==before,'saved book browsing issued a request')
    Catalog.cancel(host)
    if mode=='reopen' then
        assert(Stored:new(host.library_db,host.client,account):write(catalog))
    end
end
