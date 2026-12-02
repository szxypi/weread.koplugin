local Reader=require('apps/reader/readerui')
local FileManager=require('apps/filemanager/filemanager')
local UI=require('ui/uimanager')
local Dom=require('weread.lib.source_dom')
local Content=require('weread.lib.content')
local Source=require('weread.lib.position_source')
local json=require('json')
local M={}

local function preserved(host,id,uid)
    local saved=assert(host.settings:get_book(id))
    local pending=assert(saved.pending_upload_position)
    assert(pending.chapter_uid=='2' and pending.chapter_offset==11 and pending.percent==13
        and saved.pending_upload_account==host.library_db:accountKey(),'prior pending sync changed')
    assert(saved.unindexed_resume and saved.unindexed_resume.chapter_uid==uid,'combined chapter was not remembered')
    local sync=host.progress_sync
    assert(sync.file_resume and sync.file_resume.unweighted_combined and not sync:sync_now(),
        'unweighted combined page could be synced as a neighboring chapter')
end

local function verify_location(reader,id,uid,needle,pump)
    local index=assert(Dom.open(reader.document,id,uid))
    local point=assert(index.map:locate(needle))
    local destination=assert(index:locate(point.co))
    local sync=reader.weread.progress_sync
    local deadline=require('socket').gettime()+15
    local function located()
        local target=sync:current_source_target()
        return target and target.chapter_uid==uid and target.chapter_offset==point.co and
            reader.document:isXPointerInCurrentPage(destination.xpointer)
    end
    pump(function() return located() or require('socket').gettime()>=deadline end)
    assert(Reader.instance==reader and located(),'selection did not reach the verified combined-book text')
    preserved(reader.weread,id,uid)
end

local function snippet(format,uid,paragraph)
    return ('这是第%s章的第%d段。'):format(uid,paragraph)
        .. (format=='web_txt' and '窗外的风穿过树梢' or '我们沿着小路慢慢前行')
end

local function search_full(reader,id,rows,pump)
    local plugin=reader.weread
    local format=assert(Source.document_metadata(reader.document,id,'5')).record.format
    local needle=snippet(format,'5',12)
    assert(require('weread.ui.cached_book_search').open(plugin,id,rows,needle))
    local owner=assert(plugin._cached_book_search_owner)
    owner.input.buttons[1][2].callback()
    pump(function() return owner.finished and not owner.job end)
    assert(#owner.value==1 and owner.value[1].chapter_uid=='5','search did not identify the target combined chapter')
    local hit
    for _,row in ipairs(owner.menu.item_table) do
        if row.callback and row.text:find(needle,1,true) then hit=row;break end
    end
    owner.menu:onMenuSelect(assert(hit))
    verify_location(reader,id,'5',needle,pump)
end

local function open_saved_note(reader,id,pump)
    local plugin=reader.weread
    local uid='6'
    local source=assert(Source.read_document(reader.document,id,uid))
    local needle=snippet(source.format,uid,14)
    local raw=source.raw:gsub('^\239\187\191','')
    local first,last=assert(raw:find(needle,1,true))
    local function count(value)
        local _,length=value:gsub('[^\128-\191]','')
        return length
    end
    local note={bookmarkId='synthetic-combined-note',type=1,chapterUid=6,chapterIdx=6,markText=needle,
        range=('%d-%d'):format(count(raw:sub(1,first-1)),count(raw:sub(1,last)))}
    local scope=assert(plugin.settings:get_auth_scope())
    local model=require('weread.lib.my_cloud_marks').project(plugin.client,
        {bookId=id,updated={note},chapters={{chapterUid=6,title='Synthetic chapter'}}},id,scope.vid,os.time())
    assert(require('weread.lib.my_cloud_marks_store'):new(plugin.library_db,plugin.client):write(model))
    plugin:showBookMenu(assert(plugin.settings:get_book(id)))
    assert(require('weread.ui.my_cloud_marks').show(plugin,id))
    pump(function() return plugin._my_marks_owner and plugin._my_marks_owner.menu and not plugin._my_marks_loading_source end)
    local owner=assert(plugin._my_marks_owner)
    local item
    for _,row in ipairs(owner.menu.item_table) do if row.my_note_id==note.bookmarkId then item=row;break end end
    owner.menu:onMenuSelect(assert(item))
    UI:forceRePaint()
    assert(owner.menu._shelf_popup.button_table:getButtonById('open_highlight')):onTapSelectButton()
    verify_location(reader,id,uid,needle,pump)
end

function M.select(reader,id,single,evidence,scenario,pump,clean,close_reader,disconnect)
    local full=reader.document.file
    local rows=assert(reader.weread.library_db:getChapters(id))
    assert(#rows==6)
    for index,row in ipairs(rows) do
        if scenario=='all' or index==2 or index>=5 then row.wordCount=0 end
    end
    close_reader()
    local host=assert(FileManager.instance.weread)
    local book=assert(host.settings:get_book(id))
    assert(host.library_db:putChapters(id,rows))
    assert(Content.save_catalog_cache(host.client,host.settings,book,rows))
    assert(host.settings:patch_reading_state(id,{pending_upload_position={book_id=id,chapter_uid='2',
        chapter_idx=2,chapter_offset=11,percent=13},pending_upload_account=host.library_db:accountKey()}))
    disconnect()
    host:openFile(single)
    pump(function() return Reader.instance and Reader.instance.document.file==single end)
    local function select_chapter(index)
        local before=assert(Reader.instance)
        clean(before)
        local plugin=assert(before.weread)
        plugin:showChapterList(assert(plugin.settings:get_book(id)))
        pump(function() return plugin._chapter_list_view end)
        local catalog=assert(plugin._chapter_list_view)
        assert(tostring(catalog.chapters[index].source.chapterUid)==tostring(index))
        catalog.on_select(catalog.chapters[index].source)
        local deadline=require('socket').gettime()+15
        local function arrived()
            local target=Reader.instance
            if not target or target.document.file~=full then return false end
            local point=assert(Dom.chapter_start(target.document,id,tostring(index)))
            return target.document:isXPointerInCurrentPage(point)
        end
        pump(function() return arrived() or require('socket').gettime()>=deadline end)
        assert(arrived(),'combined EPUB did not go to the selected chapter without word counts')
        preserved(Reader.instance.weread,id,tostring(index))
        return Reader.instance,before
    end
    local opened,previous=select_chapter(5)
    assert(opened~=previous,'single chapter did not switch to the combined book')
    reader=select_chapter(6)
    assert(reader==opened,'same-file offline chapter selection reopened the EPUB')
    clean(reader);search_full(reader,id,rows,pump)
    clean(reader);open_saved_note(reader,id,pump)
    clean(reader)
    reader.rolling:onGotoPage(reader:getCurrentPage()+1)
    local file=assert(io.open(evidence..'/combined-unweighted-page.json','wb'))
    assert(file:write(json.encode{path=full,page=reader:getCurrentPage(),point=reader.document:getXPointer()}))
    assert(file:close())
    close_reader()
    print('PASS: combined chapter selection, offline search and saved notes preserved pending progress')
end

function M.reopen(host,id,evidence,read_from_shelf,pump,close_reader)
    local file=assert(io.open(evidence..'/combined-unweighted-page.json','rb'))
    local expected=assert(json.decode(file:read('*a')));assert(file:close())
    local reader=read_from_shelf(expected.path)
    pump(function() return reader.weread.progress_sync.file_resume end)
    assert(reader:getCurrentPage()==expected.page and reader.document:isXPointerInCurrentPage(expected.point),
        'the reopened combined book went to the pending position instead of the local page')
    preserved(reader.weread,id,'6')
    assert(host~=reader.weread)
    close_reader()
    print('PASS: a fresh offline process restored the combined book page and pending progress')
end

return M
