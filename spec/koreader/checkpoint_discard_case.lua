-- Delete one of two scopes for the same book through the real queue dialog.
return function(host,book,pump,tick,close_reader,actions,job,plan,store,saved_only)
    local Reader=require('apps/reader/readerui')
    local Content=require('weread.lib.content')
    local FS=require('libs/libkoreader-lfs')
    local Crypto=require('weread.lib.crypto')
    local tr=require('weread.lib.i18n').tr
    local id,uid=plan.book_id,tostring(job.chapters[1].chapterUid)
    local function read(path)
        local file=assert(io.open(path,'rb'))
        local bytes=assert(file:read('*a'));assert(file:close());return bytes
    end
    local function current() return true end
    local catalog=assert(Content.catalog_cache_path(host.settings,book(host)))
    local catalog_bytes=read(catalog)
    local stage=job.workspace.path
    local chapter=Content.full_download_chapter_path(job.workspace,job.chapters[1],1)
    local source=read(chapter)
    local function action(label)
        local dialog,menu=actions(saved_only,saved_only and 2 or 1,plan.chapter_label,host)
        for _,row in ipairs(dialog.buttons) do
            if row[1].text==tr(label) then
                row[1].callback()
                pump(function() return menu._shelf_popup and menu._shelf_popup~=dialog end)
                return menu._shelf_popup
            end
        end
        error('missing download task action')
    end
    local picker=action('Read saved chapters')
    assert(#picker.item_table==1 and picker.item_table[1].uid==uid)
    picker:onMenuSelect(picker.item_table[1])
    pump(function() return Reader.instance and Reader.instance.weread.progress_sync.current_book_id==id end)
    local reader=Reader.instance
    local document=reader.document
    assert(require('weread.lib.position_source').read_document(document,id,uid))
    reader.rolling:onGotoPage(2)
    tick()
    local point=assert(document:getXPointer())
    local note='Local note from the deleted task’s finished EPUB'
    reader.annotation:addItem{page=point,pos0=point,pos1=assert(document:getNextVisibleChar(point)),
        drawer='underscore',text='Temporary task EPUB selection',note=note,datetime='2026-11-29 12:00:00'}
    reader.annotation:onSaveSettings()
    local retained={path=document.file,uid=uid,point=point,note=note,
        sha256=Crypto.sha256_hex(read(document.file)),discarded_slot=plan.slot}
    close_reader()
    host=assert(require('apps/filemanager/filemanager').instance.weread)
    local before=book(host)
    local function confirm()
        local dialog=action('Delete unfinished download')
        assert(dialog.ok_text==tr('Delete unfinished download') and dialog.text:find('EPUB',1,true))
        return dialog
    end
    local function still_present()
        assert(assert(store:read(id,current,plan.slot)).revision==plan.revision and read(chapter)==source)
    end
    confirm():onClose()
    tick();still_present()
    local function failure(label)
        local original=host.showInfo
        local notice
        host.showInfo=function(_,value) notice=value end
        confirm().ok_callback()
        pump(function() return notice~=nil end)
        host.showInfo=original
        assert(notice==tr(label),'wrong cleanup failure feedback')
        still_present()
    end
    local lease=assert(require('weread.lib.book_operation').open(Content.book_resolved_dir(host.settings,id,before),false))
    failure('This download is in use. Try again after the other task finishes.')
    lease:release()
    local extra=stage..'/synthetic-discard-check.tmp'
    local file=assert(io.open(extra,'wb'));assert(file:write('temporary discard fixture'));assert(file:close())
    local original_cleanup=Content.cleanup_download_workspace
    Content.cleanup_download_workspace=function(path)
        assert(path==stage)
        assert(os.remove(extra))
        return false
    end
    failure('Some temporary files could not be removed. The task is kept so you can retry.')
    Content.cleanup_download_workspace=original_cleanup
    assert(not FS.symlinkattributes(extra))
    local confirmation=confirm()
    local old_view=host.shelf_view
    confirmation.ok_callback()
    pump(function() return host.shelf_view~=old_view and host.shelf_view._discovery_tab=='downloads' end)
    assert(not FS.symlinkattributes(stage) and not store:read(id,current,plan.slot),'discard did not remove exactly this task')
    local after=book(host)
    assert(after.cached_chapters[uid]==retained.path and Crypto.sha256_hex(read(retained.path))==retained.sha256)
    assert(read(catalog)==catalog_bytes and after.home_recent_at==before.home_recent_at)
    local pos=before.last_local_position
    assert(pos and after.last_local_position.chapter_uid==pos.chapter_uid
        and after.last_local_position.chapter_offset==pos.chapter_offset)
    return host,retained
end
