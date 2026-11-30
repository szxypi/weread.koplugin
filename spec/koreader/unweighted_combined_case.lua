local Reader=require('apps/reader/readerui')
local FileManager=require('apps/filemanager/filemanager')
local Dom=require('weread.lib.source_dom')
local Content=require('weread.lib.content')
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
    clean(reader)
    reader.rolling:onGotoPage(reader:getCurrentPage()+1)
    local file=assert(io.open(evidence..'/combined-unweighted-page.json','wb'))
    assert(file:write(json.encode{path=full,page=reader:getCurrentPage(),point=reader.document:getXPointer()}))
    assert(file:close())
    close_reader()
    print('PASS: cross-file and same-file combined chapter selections preserved pending progress')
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
