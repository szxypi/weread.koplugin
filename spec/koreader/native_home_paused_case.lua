-- Resume paused ordinary downloads from home or alongside the saved E-Ink format.
return function(input,id,host,pump)
    local UI=require('ui/uimanager')
    local Reader=require('apps/reader/readerui')
    local Content=require('weread.lib.content')
    local Plan=require('weread.lib.native_direct_batch_plan')
    local tr=require('weread.lib.plugin_util').tr
    require('ui/network/manager').isConnected=function() return false end
    local mixed=input.mode=='paused_downloads_mixed'
    local indexed=input.mode:match('^paused_home_index')~=nil
    local illustrated=input.large_image~=nil
    local from_menu=input.mode=='paused_home_index_images_menu'
    local from_reader=input.mode=='paused_home_index_images_reader_catalog'
    local from_search=input.mode:match('^paused_home_index_images_search')~=nil
    local from_note=input.mode:match('^paused_home_index_images_note')~=nil
    local incomplete=input.mode=='paused_home_index_incomplete'
    local ambiguous=input.mode=='paused_home_index_ambiguous'
    local no_weights=input.mode:match('no_weights$')~=nil
    local cached_selection=input.mode=='paused_home_index_chapter_selection_cached_no_weights'
    local chapter_selection=cached_selection or input.mode=='paused_home_index_images_chapter_selection_no_weights'
    local unweighted_navigation=no_weights and (from_search or from_note or chapter_selection)
    local competing=input.mode=='paused_home_index_competing' or no_weights or illustrated and indexed
    local changed=input.mode=='paused_home_index_changed'
    local selected=input.mode=='paused_home_selected' or incomplete or input.mode=='paused_home_index_selected' or mixed or from_note
    local damaged=input.mode=='paused_home_damaged'
    local scope=assert(host.settings:get_auth_scope())
    local record=assert(host.settings:get_book(id))
    local pointer=assert(record.native_home_resume)
    local uid='37'
    assert(pointer.entry.chapter_uid==uid)
    local chapter={chapterUid=uid,chapterIdx=1,title='Chapter from a paused download',wordCount=no_weights and 0 or 21000}
    local second={chapterUid='38',chapterIdx=ambiguous and 1 or 2,title='Second chapter',
        wordCount=unweighted_navigation and 0 or 300}
    local chapters={chapter,second}
    local version=pointer.entry.book_version
    local Source=require('weread.lib.position_source')
    local exact_text='Verified pending text after the first page'
    local paragraphs={}
    for p=1,45 do
        local sentences={}
        for s=1,8 do sentences[s]=('Paragraph %02d, sentence %02d has a unique marker for verifying the page. '):format(p,s) end
        paragraphs[p]='<p>'..table.concat(sentences)..'</p>'
    end
    local exact_body='<html><body>'..table.concat(paragraphs)..'<p>'..exact_text..'</p></body></html>'
    local exact_offset
    record.bookVersion=version
    record.cached_chapters={}
    record.cached_full_book,record.cached_file,record.chapters=nil,nil,nil
    if indexed then
        record.native_home_resume=nil
        record.chapter_uid,record.chapter_idx='38',2
        record.pending_upload_account=host.library_db:accountKey()
        record.pending_upload_position={book_id=id,chapter_idx=1,chapter_offset=7}
        record.last_local_position={book_id=id,chapter_uid='38',chapter_idx=2}
        os.remove(Content.catalog_cache_path(host.settings,record))
        assert(host.library_db:putChapters(id,{}))
        assert(not host.library_db:getChapters(id),'test still had a shared catalog')
        if competing then
            local identity=require('weread.lib.book_file_identity').capture(record)
            record.cached_chapters['38']=assert(Content.save_chapter_epub(host.settings,record,second,
                '<p>Old local chapter, not the pending resume target</p>',{},'',identity))
            local map=assert(require('weread.lib.source_coordinates').build(exact_body,{format='web_xhtml'}))
            exact_offset=assert(map:locate(exact_text)).co
            record.pending_upload_position.chapter_offset=exact_offset
            record.pending_upload_position.source_position={book_id=id,chapter_uid=uid,chapter_offset=exact_offset,
                raw_sha256=require('weread.lib.crypto').sha256_hex(exact_body),file_id=string.rep('a',64),
                render_path='OEBPS/text/legacy.xhtml',book_version=version,basis=Source.coordinate_basis('web_xhtml'),
                upload_verified=false}
        end
    end
    local books=host.settings:get('books',{})
    books[id]=record
    host.settings:set('books',books);assert(host.settings:flush())
    local function live() return host.settings:auth_scope_matches(scope) end
    local dir=Content.book_resolved_dir(host.settings,id,record)
    local lease=assert(require('weread.lib.book_operation').prepare(dir))
    local function bytes(path)
        local file=assert(io.open(path,'rb'));local value=assert(file:read('*a'));assert(file:close());return value
    end
    local image_name='chapter.png'
    local image,large_path,old_copy,old_bytes,note_range
    local function seed(kind,corrupt)
        local store=Plan:new(host.library_db,scope,kind)
        local catalog=assert(Plan.standard_catalog(id,version,kind=='selected' and {chapter} or chapters))
        local plan=assert(store:begin(catalog,nil,nil,live,store:catalogSlot(catalog)))
        local selection=kind=='selected' and require('weread.lib.crypto').sha256_hex(store.account..':'..plan.digest)
        local workspace=assert(Content.open_full_download_workspace(host.settings,record,selection,nil,nil,plan.slot))
        workspace.checkpoint_scope=assert(store:checkpointScope(plan))
        if incomplete then os.remove(Content.download_catalog_path(workspace)) end
        assert(Content.save_download_catalog(workspace,incomplete and {chapter} or chapters,not incomplete))
        assert(Content.save_full_download_css(workspace,''))
        local marker='Original saved text from a '..kind..' download'
        local rendered,source_receipt,web_images='<p>'..marker..'</p>'
        if competing then
            marker,rendered=exact_text,exact_body
            local source=assert(Source.capture(record,chapter,exact_body,'web_xhtml'))
            source_receipt=assert(Content.store_position_source(workspace,record,chapter,source))
        end
        local image_path
        if illustrated then
            local decode=require('mime').unb64
            image=decode('iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAAAAABX3VL4AAAADklEQVR4nGNwcGBwcAAAAwYBAesR74MAAAAASUVORK5CYII=')
            image_path=workspace.asset_dir..'/'..image_name
            local file=assert(io.open(image_path,'wb'));assert(file:write(image));assert(file:close())
            local images='<img src="../images/'..image_name..'" alt="Illustration"/>'
            large_path=workspace.asset_dir..'/large.png'
            assert(os.rename(assert(input.large_image),large_path))
            images=images..'<img src="../images/large.png" alt="Large illustration"/>'
            web_images=assert(require('weread.lib.web_image_receipt').stage(workspace,
                {{href='images/'..image_name,path=image_path,media_type='image/png'},
                 {href='images/large.png',path=large_path,media_type='image/png'}}))
            if indexed then
                rendered=exact_body:gsub('</body>',images..'</body>',1)
                local first,last=rendered:find(exact_text,1,true)
                note_range=('%d-%d'):format(first-1,last)
                record.pending_upload_position.source_position.raw_sha256=require('weread.lib.crypto').sha256_hex(rendered)
                host.settings:set('books',books);assert(host.settings:flush())
            else
                rendered='<html><body>'..rendered..images..'</body></html>'
            end
            local source=assert(Source.capture(record,chapter,rendered,'web_xhtml'))
            source_receipt=assert(Content.store_position_source(workspace,record,chapter,source))
        end
        local body=assert(Content.save_full_download_chapter(workspace,chapter,1,rendered,version,source_receipt,nil,nil,web_images))
        if illustrated or cached_selection then
            local images={}
            if illustrated then
                local stale=require('mime').unb64('iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAAAAABX3VL4AAAADklEQVR4nGP4/5/h/38AC/oD/eAlihAAAAAASUVORK5CYII=')
                images[1]={href='images/'..image_name,data=stale,media_type='image/png'}
            end
            local Cache=require('weread.lib.chapter_cache_path')
            local stage=Cache.plan({book_id=id},chapter,dir,true,true)
            local target,ready=Content.save_chapter_epub(host.settings,record,chapter,bytes(body),
                images,'',{book_id=id,book_version=version},
                {workspace=workspace,receipt=source_receipt},nil,live,stage)
            assert(Cache.publish_copy(ready))
            local download={cache_dir=dir,cached_chapters={[uid]=target}}
            Content.register_annotation_document(download,target,{chapter})
            assert(host.settings:record_download(id,record,download))
            old_copy,old_bytes=target,bytes(target)
            if from_menu or from_reader then
                local member=Source.meta_path(uid)
                local saved=assert(require('weread.lib.source_archive').read(target,{[member]=Source.MAX_META_BYTES}))
                local source=assert(Source.decode_metadata(saved[member]))
                local pending=record.pending_upload_position
                pending.source_position.file_id,pending.source_position.render_path=source.file_id,source.render_path
                assert(host.settings:patch_reading_state(id,{pending_upload_position=pending}))
            end
        end
        local receipt=assert(Content.full_download_checkpoint_path(workspace,chapter,1))
        if corrupt then
            local file=assert(io.open(body,'ab'));assert(file:write('damaged'));assert(file:close())
        end
        local before,proof=bytes(body),bytes(receipt)
        return marker,function()
            assert(bytes(body)==before and bytes(receipt)==proof)
            if image_path then assert(bytes(image_path)==image) end
            if old_copy then
                assert(bytes(old_copy)==old_bytes)
                assert(host.settings:get_book(id).annotation_documents[old_copy], 'old annotation document was unregistered')
            end
            local latest=assert(store:read(id,live,plan.slot))
            assert(latest.revision==plan.revision and latest.digest==plan.digest)
            assert(store:remove(id,plan,live))
        end,function()
            local replacement={chapterUid=chapter.chapterUid,chapterIdx=12,title=chapter.title}
            assert(Content.save_download_catalog(workspace,{replacement,second},true))
        end
    end
    local marker,verify,replace_catalog=seed(selected and 'selected' or 'standard',damaged)
    local verify_damaged
    if mixed then local _;_,verify_damaged=seed('standard',true) end
    lease:release()
    local pid=tonumber(require('ffi').C.getpid())
    local load=Content.load_completed_download_chapter
    Content.load_completed_download_chapter=function(...)
        assert(tonumber(require('ffi').C.getpid())~=pid,'resume inspected chapter text on the interface thread')
        return load(...)
    end
    local message
    host.showInfo=function(_,text) message=text end
    if changed then
        local checkpoints=require('weread.ui.checkpoint_reading')
        local open=checkpoints.open
        checkpoints.open=function(...)
            replace_catalog()
            return open(...)
        end
    end
    local function downloaded_chapters(popup)
        local button
        for _,buttons in ipairs(popup.buttons) do
            if buttons[1].text==tr('Downloaded chapters') then button=buttons[1] end
        end
        return button
    end
    local function book_row(view)
        for _,book in ipairs(view.books) do if book.bookId==id then return book end end
    end
    local function verify_images(path)
        assert(path~=old_copy,'offline resume reused an EPUB with stale illustrations')
        local Archive=require('weread.lib.source_archive')
        local image_entry='OEBPS/images/'..image_name
        local members=assert(Archive.read(path,{[image_entry]=#image}))
        assert(members[image_entry]==image,'repaired chapter did not include the verified illustration')
        assert(Archive.verify_members(path,{['OEBPS/images/large.png']={maximum=Archive.MAX_FILE_BYTES,file=large_path}},true),
            'repaired chapter did not include the verified large illustration')
    end
    if illustrated and not indexed then
        local Checkpoint=require('weread.ui.checkpoint_reading')
        local candidates=assert(Checkpoint.find(host,id,uid,scope,live))
        local repaired
        Checkpoint.open(host,record,uid,candidates,live,{on_ready=function(path) repaired=path end})
        pump(function() return repaired or message end)
        verify_images(assert(repaired,message))
        Checkpoint.open(host,record,uid,candidates,live)
        pump(function() return Reader.instance or message end)
        assert(Reader.instance and Reader.instance.document.file==repaired,message or 'verified EPUB was not reused')
        assert(require('weread.lib.source_dom').open(Reader.instance.document,id,uid))
    elseif from_search or from_note or chapter_selection then
        if unweighted_navigation then
            assert(host.library_db:putChapters(id,chapters))
            assert(host.settings:patch_reading_state(id,{pending_upload_position={book_id=id,chapter_uid='38',
                chapter_idx=2,chapter_offset=11,percent=12},pending_upload_account=host.library_db:accountKey()}))
        end
        local owner
        if chapter_selection then
            host:openFile(record.cached_chapters['38'])
            pump(function() return Reader.instance end)
            local previous=assert(Reader.instance)
            local plugin=assert(previous.weread)
            plugin:showChapterList(assert(plugin.settings:get_book(id)))
            pump(function() return plugin._chapter_list_view end)
            local catalog=assert(plugin._chapter_list_view)
            catalog.on_select(catalog.chapters[1].source)
            pump(function() return Reader.instance and Reader.instance~=previous or message end)
            local opened=assert(Reader.instance)
            assert(opened~=previous,'chapter selection left the previous document open')
            local target=assert(assert(require('weread.lib.source_dom').open(opened.document,id,uid)):locate(exact_offset))
            opened.rolling:onGotoXPointer(target.xpointer)
            UI:forceRePaint()
        elseif from_search then
            host:openFile(record.cached_chapters['38'])
            pump(function() return Reader.instance end)
            local current=assert(Reader.instance.weread)
            assert(require('weread.ui.cached_book_search').open(current,id,chapters,exact_text))
            owner=assert(current._cached_book_search_owner)
            owner.input.buttons[1][2].callback()
            pump(function() return owner.finished and not owner.job end)
            assert(#owner.value==1 and owner.value[1].chapter_uid==uid and not owner.value[1].checkpoint,
                'search did not match the original EPUB')
            local result
            for _,item in ipairs(owner.menu.item_table) do
                if item.callback and item.text:find(exact_text,1,true) then result=item;break end
            end
            owner.menu:onMenuSelect(assert(result,'the offline match is missing from the menu'))
        else
            local store=require('weread.lib.my_cloud_marks_store'):new(host.library_db,host.client)
            local note={bookmarkId='synthetic-illustrated-note',chapterUid=tonumber(uid),chapterIdx=1,
                type=1,markText=exact_text,range=note_range}
            local model=require('weread.lib.my_cloud_marks').project(host.client,
                {bookId=id,updated={note},chapters={{chapterUid=tonumber(uid),title=chapter.title}}},id,scope.vid,os.time())
            assert(store:write(model))
            host:showBookMenu(assert(host.settings:get_book(id)))
            assert(require('weread.ui.my_cloud_marks').show(host,id))
            pump(function() return host._my_marks_owner and host._my_marks_owner.menu and not host._my_marks_loading_source end)
            owner=host._my_marks_owner
            local item
            for _,entry in ipairs(owner.menu.item_table) do if entry.my_note_id==note.bookmarkId then item=entry;break end end
            owner.menu:onMenuSelect(assert(item,'the saved note is missing from the menu'))
            UI:forceRePaint()
            assert(owner.menu._shelf_popup.button_table:getButtonById('open_highlight')):onTapSelectButton()
        end
        if not chapter_selection then
            local deadline=require('socket').gettime()+25
            local function placed()
                local reader=Reader.instance
                local held=reader and reader.weread and reader.weread.progress_sync:current_source_target()
                return held and held.chapter_uid==uid and held.chapter_offset==exact_offset
            end
            pump(function() return placed() or message or require('socket').gettime()>=deadline end)
            assert(placed(),message or 'selection did not reach the exact original text')
        end
    elseif from_reader then
        host:openFile(old_copy)
        pump(function() return Reader.instance end)
        local previous=assert(Reader.instance)
        local current=assert(previous.weread)
        local reference=assert(require('weread.lib.source_dom').open(previous.document,id,uid))
        local point=assert(reference:locate(exact_offset))
        previous.rolling:onGotoXPointer(point.xpointer)
        current.source_position:on_view_changed(true)
        UI:forceRePaint()
        assert(previous:getCurrentPage()>1 and previous.document:isXPointerInCurrentPage(point.xpointer))
        assert(current.library_db:putChapters(id,chapters))
        current:showChapterList(assert(current.settings:get_book(id)))
        pump(function() return current._chapter_list_view end)
        local catalog=assert(current._chapter_list_view)
        assert(catalog.chapters[1].source.chapterUid==uid)
        catalog.on_select(catalog.chapters[1].source)
        pump(function() return Reader.instance and Reader.instance~=previous or message end)
    elseif indexed then
        local shelf=from_menu or input.mode=='paused_home_index_images_shelf'
        if shelf then
            host:applyShelfSnapshot({{bookId=id,title=record.title,author=record.author}},{})
            host:showShelfView('books',nil,nil,{skip_cover_fetch_once=true,skip_progress_fetch_once=true})
        else
            host:showHome()
        end
        local view=assert(host.shelf_view)
        local row=assert(book_row(view))
        if from_menu then
            view.on_select(row,'books')
            local detail=assert(host._book_detail_view)
            host:showSavedChapters(id,detail)
            pump(function() return host._saved_chapter_menu or message end)
            local menu=assert(host._saved_chapter_menu,message)
            local item
            for _,entry in ipairs(menu.item_table) do if entry.chapter_id==uid then item=entry end end
            menu:onMenuSelect(assert(item))
        elseif shelf then
            view.on_hold(row)
            local read=assert(view._shelf_popup).buttons[1][1]
            assert(read.text==tr('Read now'))
            read.callback()
        else
            view.on_select(row)
        end
        pump(function() return Reader.instance or not from_menu and host._book_detail_view or message end)
        if incomplete or ambiguous or changed then
            assert(not Reader.instance,'unverified chapter index was used as an exact match')
            if changed then
                assert(not host._book_detail_view and message==tr('Reading position or cache changed. Please try again.'))
            else assert(host._book_detail_view) end
            assert(host.settings:get_book(id).pending_upload_position.chapter_idx==1)
            host:closeWeReadUI();verify();return
        end
        assert(Reader.instance,'index-only position did not open the chapter from its saved plan')
    elseif mixed then
        require('weread.ui.download_library').show(host)
        pump(function() return host.shelf_view and host.shelf_view._discovery_tab=='downloads' end)
        local view=host.shelf_view
        local row=assert(book_row(view))
        assert(row._download_eink and row._saved_text and not row._download_standard,
            'a saved E-Ink copy hid the ordinary download checkpoint')
        view.on_hold(row)
        local popup=assert(view._shelf_popup)
        assert(popup.buttons[1][1].text==tr('Read downloaded copy'),'the checkpoint displaced the native reading action')
        assert(downloaded_chapters(popup),'Downloads did not offer the saved chapters').callback()
    else
        host:showHome()
        local view=assert(host.shelf_view)
        local row=assert(book_row(view),'recent book is missing from home')
        local function start()
            view.on_select(row)
            pump(function()
                local job=host._native_direct_reading
                return message or Reader.instance or job and (job.menu or job.confirm)
            end)
            assert(not Reader.instance,'resume bypassed the alternative confirmation')
            return host._native_direct_reading
        end
        local ctx=start()
        if damaged then
            assert(message and not ctx,'a damaged paused chapter was offered')
        elseif not selected then
            local dialog=assert(ctx and ctx.confirm,message or 'paused standard download was not offered')
            assert(dialog.ok_text==tr('Downloaded chapters'))
            UI:close(dialog);dialog.ok_callback()
            assert(not Reader.instance and host.shelf_view==view and not host._native_direct_reading)
            assert(host.settings:get_book(id).native_home_resume.entry.file_id==pointer.entry.file_id)
            ctx=start();assert(ctx and ctx.confirm).ok_callback()
        else
            local menu=assert(ctx and ctx.menu,message or 'missing remaining E-Ink chapter')
            assert(#menu.item_table==1)
            menu:onLeftButtonTap()
            assert(downloaded_chapters(assert(menu._shelf_popup)),'paused selection was missing from the E-Ink alternatives').callback()
        end
    end
    if not damaged then
        pump(function() return host._saved_chapter_menu or Reader.instance or message end)
        if not Reader.instance then
            local menu=assert(host._saved_chapter_menu,message)
            local item
            for _,candidate in ipairs(menu.item_table) do
                if candidate.text:find(chapter.title,1,true) then item=candidate end
            end
            menu:onMenuSelect(assert(item,'verified paused chapter is missing from list'))
            pump(function() return Reader.instance or message end)
        end
        local reader=assert(Reader.instance,message)
        assert(reader.document.file~=input.path and reader.document.file~=input.alternative)
        if illustrated and indexed then verify_images(reader.document.file) end
        if cached_selection then assert(reader.document.file==old_copy,'valid cached chapter was rebuilt') end
        assert(#assert(reader.document:findAllText(marker,false,0,4,false,0))==1)
        if exact_offset then
            local reference=assert(require('weread.lib.source_dom').open(reader.document,id,uid))
            local point=assert(reference:locate(exact_offset))
            local deadline=require('socket').gettime()+8
            local function placed() return reader:getCurrentPage()>1 and reader.document:isXPointerInCurrentPage(point.xpointer) end
            pump(function() return placed() or require('socket').gettime()>=deadline end)
            assert(placed(),'paused chapter opened without restoring the verified page')
            if unweighted_navigation then
                local function preserved(plugin)
                    local saved=assert(plugin.settings:get_book(id))
                    local pending=saved.pending_upload_position
                    assert(pending.chapter_uid=='38' and pending.chapter_offset==11 and pending.percent==12
                        and saved.pending_upload_account==plugin.library_db:accountKey(), 'pending sync changed')
                    assert(saved.unindexed_resume and saved.unindexed_resume.chapter_uid==uid,'local selection was not saved')
                end
                local path=reader.document.file
                preserved(reader.weread)
                local sync=reader.weread.progress_sync
                assert(sync.file_resume and sync.file_resume.local_only and sync.file_resume.missing_weights
                    and not sync.file_resume.anchor_only and not sync:sync_now(),'selection was treated as synchronized progress')
                while UI:getTopmostVisibleWidget() and UI:getTopmostVisibleWidget()~=reader do
                    UI:close(UI:getTopmostVisibleWidget())
                end
                reader:onClose(false)
                local FM=require('apps/filemanager/filemanager')
                if not FM.instance then FM:showFiles(assert(os.getenv('KO_HOME'))) end
                local peer=assert(FM.instance.weread)
                local notice
                peer.showInfo=function(_,text) notice=text end
                peer:showHome()
                local view=assert(peer.shelf_view)
                UI:forceRePaint()
                assert(UI:getTopmostVisibleWidget()==view,'home is covered by a previous reader dialog')
                view.on_select(assert(book_row(view)))
                local reopen_deadline=require('socket').gettime()+12
                pump(function() return Reader.instance or notice or require('socket').gettime()>=reopen_deadline end)
                local top=UI:getTopmostVisibleWidget()
                reader=assert(Reader.instance,notice or top and (top.text or top.name) or 'the shelf did not reopen a book')
                assert(reader.document.file==path,'the shelf opened the previous pending chapter')
                local reopened=assert(require('weread.lib.source_dom').open(reader.document,id,uid))
                local target=assert(reopened:locate(exact_offset))
                pump(function() return reader.weread.progress_sync.file_resume or require('socket').gettime()>=reopen_deadline end)
                assert(reader.weread.progress_sync.file_resume,'the reopened page did not retain the sync guard')
                assert(reader:getCurrentPage()>1 and reader.document:isXPointerInCurrentPage(target.xpointer),
                    'the shelf did not reopen the selected page')
                preserved(reader.weread)
            elseif not from_reader then
                local pending=assert(reader.weread.settings:get_book(id)).pending_upload_position
                assert(pending and (pending.chapter_offset==exact_offset
                    or pending.source_position and pending.source_position.chapter_offset==exact_offset),
                    'restoring paused text discarded the pending position')
            end
            if no_weights and not unweighted_navigation then
                local sync=reader.weread.progress_sync
                assert(sync.file_resume and sync.file_resume.anchor_only and not sync:sync_now(),
                    'verified text was treated as synchronized progress without chapter weights')
            end
        end
        reader:onClose(false)
    end
    verify()
    if verify_damaged then verify_damaged() end
end
