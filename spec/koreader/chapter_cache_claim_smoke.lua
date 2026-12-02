-- Reproduce an old title collision using isolated, synthetic cached files.
return function(reader,host,book,id,path,dir,pump)
    local Content=require('weread.lib.content')
    local Identity=require('weread.lib.book_file_identity')
    local Claims=require('weread.lib.chapter_cache_claim')
    local chapters=assert(host:ensureChaptersLoaded(book))
    do
        local UI,socket=require('ui/uimanager'),require('socket')
        local ffi=require('ffi')
        local pid=tonumber(ffi.C.getpid())
        local library=host.library_db
        local original=assert(library:getChapters(id))
        local catalog={}
        for i=1,20000 do
            catalog[i]={chapterUid=tostring(40000+i),title=('合成长目录章节 %05d'):format(i),wordCount=8000}
        end
        for i=1,3 do
            catalog[9998+i]={chapterUid=chapters[i].chapterUid,title=chapters[i].title,wordCount=8000}
        end
        assert(library:putChapters(id,catalog))
        local catalog_path=assert(Content.catalog_cache_path(host.settings,book))
        local hidden=catalog_path..'.quick-test'
        assert(os.rename(catalog_path,hidden))
        local ensure,link=host.ensureChaptersLoaded,host.isNetworkLinkAvailable
        local read_chapters=library.getChapters
        local encode=host.client.json_encode
        host.isNetworkLinkAvailable=function() return true end
        local slow=true
        function host:ensureChaptersLoaded(target,read_only)
            if tonumber(ffi.C.getpid())~=pid then return ensure(self,target,read_only) end
            local caller=debug.getinfo(2,'S').source
            assert(not caller:find('weread/ui/reader_navigation.lua',1,true),'reader controls read the catalog on the interface')
            -- Other reader events still see the fixture's ordinary catalog.
            return original
        end
        function library:getChapters(book_id,with_revision)
            if not with_revision then return read_chapters(self,book_id) end
            assert(tonumber(ffi.C.getpid())~=pid,'chapter order was read on the interface')
            if slow then socket.sleep(.85) end
            local rows,revision=read_chapters(self,book_id,true)
            assert(rows and #rows==20000,'reader controls did not read the long catalog')
            return rows,revision
        end
        function host.client:json_encode(value)
            local encoded=encode(self,value)
            if type(value)=='table' and value.has_catalog then
                assert(#encoded<4096 and value.nearby.index==10000 and value.nearby.previous=='1'
                    and value.nearby.current=='2' and value.nearby.next=='3',
                    'quick menu transferred the whole catalog or lost the chapter ordinals')
            end
            if type(value)=='table' and value.weights then
                assert(#encoded<256 and value.weights.chapter==8000,'progress transferred the catalog')
            end
            if type(value)=='table' and value.status=='target' then
                assert(#encoded<4096 and value.chapter.chapterUid=='3' and value.chapter.title==chapters[3].title
                    and not value.chapters,
                    'adjacent navigation transferred the catalog or selected the wrong chapter')
            end
            return encoded
        end
        assert(host:onShowWeReadQuickMenu())
        local pending=assert(host._cached_chapter_open)
        local page=reader:getCurrentPage()
        local heartbeat=false;UI:nextTick(function() heartbeat=true end)
        pump(function() return heartbeat and host.busy_message~=nil end)
        assert(host._cached_chapter_open==pending and reader:getCurrentPage()==page)
        host.busy_message:onTapClose()
        assert(not host._cached_chapter_open and not pending.worker.job)
        assert(host:onShowWeReadQuickMenu())
        pending=assert(host._cached_chapter_open)
        reader.rolling:onGotoPage(page==1 and 2 or 1)
        pump(function() return not host._cached_chapter_open end)
        assert(not pending.worker.job and UI:getTopmostVisibleWidget()==reader,
            'a delayed menu interrupted the new reading page')
        reader.rolling:onGotoPage(page)
        slow=false
        assert(host:onShowWeReadQuickMenu())
        pump(function() return not host._cached_chapter_open end)
        local quick=assert(UI:getTopmostVisibleWidget())
        assert(quick:getButtonById('previous_chapter').enabled~=false
            and quick:getButtonById('next_chapter').enabled~=false and quick:getButtonById('chapter_list').enabled~=false)
        local function select_progress(menu)
            UI:forceRePaint();assert(menu:getButtonById('reader_progress')):onTapSelectButton()
        end
        local function open_quick()
            assert(host:onShowWeReadQuickMenu())
            pump(function() return not host._cached_chapter_open end)
            return assert(UI:getTopmostVisibleWidget())
        end
        slow=true
        select_progress(quick)
        pump(function() return host._cached_chapter_open~=nil end)
        pending=host._cached_chapter_open
        reader.rolling:onGotoPage(page==1 and 2 or 1)
        pump(function() return not host._cached_chapter_open end)
        assert(not pending.worker.job and not host._weread_reader_progress and UI:getTopmostVisibleWidget()==reader,
            'a delayed estimate interrupted the new reading page')
        reader.rolling:onGotoPage(page)
        slow=false
        quick=open_quick()
        catalog[1].wordCount=16000
        assert(library:putChapters(id,catalog))
        select_progress(quick)
        pump(function() return host._weread_reader_progress~=nil end)
        local progress=assert(host._weread_reader_progress)
        local expected=(10000+progress.snapshot.percent/100)/20001*100
        assert(progress.whole_estimate and math.abs(progress.whole_estimate-expected)<1e-7,
            'whole-book estimate did not use the refreshed 20,000-chapter weights')
        UI:close(progress.dialog)
        quick=open_quick()
        catalog[1].wordCount=nil
        assert(library:putChapters(id,catalog))
        select_progress(quick)
        pump(function() return host._weread_reader_progress~=nil end)
        progress=assert(host._weread_reader_progress)
        assert(not progress.whole_estimate and progress.bar and progress.dialog:getButtonById('progress_input').enabled~=false,
            'an incomplete catalog disabled the current-chapter progress controls')
        UI:close(progress.dialog)
        local open_chapter=host.openReaderChapter
        local decode,notify=host.client.json_decode,host.showTransientInfo
        local opened
        function host:openReaderChapter(target,chapter,options)
            assert(not opened and tostring(target.book_id or target.bookId)==id and not options.cached_only
                and options.is_current() and options.catalog_current(),
                'stale chapter navigation reached the EPUB opener')
            opened=chapter.chapterUid
        end
        local function next_from_quick()
            local menu=open_quick()
            UI:forceRePaint();assert(menu:getButtonById('next_chapter')):onTapSelectButton()
        end
        slow=true
        next_from_quick()
        pump(function() return host._cached_chapter_open~=nil end)
        pending=host._cached_chapter_open
        heartbeat=false;UI:nextTick(function() heartbeat=true end)
        pump(function() return heartbeat and host.busy_message~=nil end)
        reader.rolling:onGotoPage(page==1 and 2 or 1)
        pump(function() return not host._cached_chapter_open end)
        assert(not pending.worker.job and not opened and UI:getTopmostVisibleWidget()==reader,
            'a delayed next-chapter request overrode the new reading page')
        reader.rolling:onGotoPage(page)
        slow=false
        local replaced,changed
        local target_uid=catalog[10001].chapterUid
        function host.client:json_decode(bytes)
            local value=decode(self,bytes)
            if tonumber(ffi.C.getpid())==pid and type(value)=='table' and value.status=='target' then
                assert(not replaced)
                catalog[10001].chapterUid='39999'
                assert(library:putChapters(id,catalog))
                replaced=true
            end
            return value
        end
        local tr=require('weread.lib.plugin_util').tr
        function host:showTransientInfo(message,...)
            if message==tr('Chapter information changed. Open the quick menu again.') then changed=true
            else return notify(self,message,...) end
        end
        next_from_quick()
        pump(function() return changed end)
        assert(replaced and not opened,'a superseded SQLite snapshot opened its old neighbor')
        host.client.json_decode,host.showTransientInfo=decode,notify
        catalog[10001].chapterUid=target_uid
        assert(library:putChapters(id,catalog))
        select_progress(open_quick())
        pump(function() return host._weread_reader_progress~=nil end)
        progress=assert(host._weread_reader_progress)
        UI:forceRePaint();assert(progress.dialog:getButtonById('progress_next_chapter')):onTapSelectButton()
        pump(function() return opened end)
        assert(opened=='3','the progress panel did not dispatch the verified next chapter')
        library.getChapters,host.openReaderChapter=read_chapters,open_chapter
        host.ensureChaptersLoaded,host.isNetworkLinkAvailable=ensure,link
        host.client.json_encode=encode
        assert(os.rename(hidden,catalog_path))
        assert(library:putChapters(id,original))
        print('PASS: connected quick menu uses a compact 20,000-chapter catalog preview and cancels on page changes')
        print('PASS: connected progress reads fresh 20,000-chapter weights in the background and preserves local controls')
        print('PASS: connected adjacent navigation cancels on page changes, rejects a replaced catalog and opens the correct neighbor')
    end
    local shadow={};for key,value in pairs(book) do shadow[key]=value end
    shadow.cached_chapters={['2']=path,['4']=path};shadow.cached_file=path;shadow.cached_full_book=nil
    shadow.chapters=chapters;shadow.chapter_uid=4;shadow.chapter_idx=4
    shadow.pending_upload_position=nil;shadow.last_local_position=nil;shadow.unindexed_resume=nil;shadow.cb_cloud_view_resume=nil
    local status=Claims.inspect(shadow,path)
    assert(status.kind=='single' and status.uid=='2','wrong underlying chapter identity')
    assert(not host:getFullBookCachePath(shadow),'shared single chapter mistaken for a full book')
    local index,chapter,full=host:getChapterInfoFromFile(shadow,path)
    assert(index==2 and tostring(chapter.chapterUid)=='2' and not full,'single chapter could not be identified')
    shadow.cached_full_book=path;assert(not host:getFullBookCachePath(shadow),'overwritten full book was trusted')
    shadow.cached_full_book=nil
    local old_open,old_confirm,old_intent=host.openFile,host.confirmAndDownloadChapters,host._chapter_open_intent
    local opened,confirmation
    host.openFile=function(_,target)
        opened=target
        if host._saved_chapter_menu then require('ui/uimanager'):close(host._saved_chapter_menu) end
    end
    host.confirmAndDownloadChapters=function(_,_,selected,_,options) confirmation={selected=selected,options=options} end
    host:openChapter(shadow,chapters[4])
    assert(not opened and confirmation and tostring(confirmation.selected[1].chapterUid)=='4'
        and confirmation.options.confirmation_text,'wrong chapter opened without a download warning')
    confirmation=nil;host:openChapter(shadow,chapters[2]);assert(opened==path and not confirmation)
    opened=nil
    local available,reason,uid=host:openBookForReading(shadow,true,{prefer_exact=true})
    assert(not available and reason=='resume_not_cached' and uid=='4' and not opened,
        'collision silently replaced the last reading chapter')
    assert(host:openBookForReading(shadow,true) and opened==path,'verified alternate chapter was lost')
    local unknown=dir..'/synthetic-unverified.epub'
    local file=assert(io.open(unknown,'wb'));assert(file:write('not an EPUB'));file:close()
    shadow.cached_file=unknown;shadow.cached_chapters={['2']=unknown,['4']=unknown};opened=nil
    available,reason=host:openBookForReading(shadow,true,{prefer_exact=true})
    assert(not available and reason=='ambiguous_cache' and not opened,'unverified cache was opened')
    shadow.chapter_uid=nil;shadow.chapter_idx=nil
    available,reason=host:openBookForReading(shadow,true)
    assert(not available and reason=='ambiguous_cache' and not opened,'unverified cache without a position lost its warning')
    shadow.chapter_uid=4;shadow.chapter_idx=4
    confirmation=nil;host:openChapter(shadow,chapters[4]);assert(not opened and confirmation)
    local combined_book={};for key,value in pairs(book) do combined_book[key]=value end
    combined_book.cache_dir=dir
    local combined=Content.save_book_epub(host.settings,combined_book,{chapters[2],chapters[4]},
        {['2']='<p>synthetic second</p>',['4']='<p>synthetic fourth</p>'},'synthetic-combined',{},'',
        '\137PNG\r\n\026\nsynthetic',Identity.capture(combined_book))
    shadow.cached_file=combined;shadow.cached_chapters={['2']=combined,['4']=combined};shadow.cached_full_book=nil
    assert(Claims.inspect(shadow,combined).kind=='combined' and host:getFullBookCachePath(shadow)==combined,
        'verified legacy combined book was rejected')
    shadow.cached_full_book=combined
    assert(host:getFullBookCachePath(shadow)==combined,'verified full-book cache was rejected')
    local archive=require('weread.lib.source_archive')
    local read_archive=archive.read
    local proof_reads=0
    function archive.read(candidate,wanted,...)
        if candidate==combined and wanted['OEBPS/content.opf'] then proof_reads=proof_reads+1 end
        return read_archive(candidate,wanted,...)
    end
    local combined_index,combined_chapter,is_combined,partial=host:getChapterInfoFromFile(shadow,combined)
    assert(not combined_index and not combined_chapter and is_combined and partial and proof_reads==1,
        'the reader reread the combined archive or skipped checking the opened document')
    proof_reads=0
    local navigation=require('weread.ui.combined_chapter_navigation')
    local open_combined=navigation.open
    local selected_combined
    navigation.open=function(_,_,target,candidate,_current,proof)
        selected_combined=candidate==combined and target==chapters[2] and proof.items.chapter_2
        return selected_combined
    end
    assert(host:openChapter(shadow,chapters[2]) and selected_combined and proof_reads==1,
        'opening a combined chapter reread the archive or lost the verified target')
    navigation.open=open_combined
    proof_reads=0
    local ffi=require('ffi')
    local parent=tonumber(ffi.C.getpid())
    pcall(ffi.cdef,'void *mmap(void *, unsigned long, int, int, int, long); int munmap(void *, unsigned long);')
    local memory=ffi.C.mmap(nil,4096,3,0x21,-1,0)
    assert(memory~=ffi.cast('void *',-1))
    local worker_proofs=ffi.cast('int *',memory)
    function archive.read(candidate,wanted,...)
        if candidate==combined and wanted['OEBPS/content.opf'] then
            assert(tonumber(ffi.C.getpid())~=parent,'saved list inspected the archive on the interface')
            worker_proofs[0]=worker_proofs[0]+1
        end
        return read_archive(candidate,wanted,...)
    end
    local library=host.library_db
    local original_catalog=assert(library:getChapters(id))
    local large={}
    for i=1,20000 do large[i]={chapterUid=tostring(30000+i),title='合成目录书目 '..i,chapterIdx=i} end
    large[873],large[19999]=chapters[4],chapters[2]
    assert(library:putChapters(id,large))
    local full_catalog=library.getChapters
    function library:getChapters() error('sparse picker read the entire catalog') end
    host:showSavedChapters(id,nil,{is_current=function() return true end,load_book=function() return shadow end})
    pump(function() return not host._saved_chapter_load end)
    local downloaded=assert(host._saved_chapter_menu)
    assert(#downloaded.item_table==2 and worker_proofs[0]==1,
        'the downloaded chapter list reread the archive or showed an absent chapter')
    local earlier,later=downloaded.item_table[1],downloaded.item_table[2]
    assert(earlier.chapter_id=='4' and earlier.text:find('873',1,true)
        and later.chapter_id=='2' and later.text:find('19999',1,true),
        'the sparse picker lost the catalog order or original ordinals for duplicate titles')
    library.getChapters=full_catalog
    require('ui/uimanager'):close(downloaded)
    assert(library:putChapters(id,{}))
    host:showSavedChapters(id,nil,{is_current=function() return true end,load_book=function() return shadow end})
    pump(function() return not host._saved_chapter_load end)
    local legacy=assert(host._saved_chapter_menu)
    earlier,later=legacy.item_table[1],legacy.item_table[2]
    assert(#legacy.item_table==2 and earlier.chapter_id=='2' and earlier.text:find('2.',1,true)
        and later.chapter_id=='4' and later.text:find('4.',1,true),
        'older file-only catalogs lost the saved chapter titles or original ordinals')
    require('ui/uimanager'):close(legacy)
    assert(library:putChapters(id,original_catalog))
    assert(ffi.C.munmap(memory,4096)==0)
    function archive.read(candidate,wanted,...)
        if candidate==combined and wanted['OEBPS/content.opf'] then proof_reads=proof_reads+1 end
        return read_archive(candidate,wanted,...)
    end
    shadow.chapter_uid=5;shadow.chapter_idx=5;opened=nil
    available,reason,uid=host:openBookForReading(shadow,true,{prefer_exact=true})
    assert(not available and reason=='resume_not_cached' and uid=='5' and not opened,
        'combined cache silently replaced a missing resume chapter')
    shadow.chapters={};shadow.chapter_uid=nil;shadow.chapter_idx=5
    available,reason,uid=host:openBookForReading(shadow,true,{prefer_exact=true})
    assert(not available and reason=='resume_not_cached' and uid=='5' and not opened,
        'missing in-memory catalog lost the resume chapter index')
    shadow.chapters=chapters;shadow.cached_chapters={};shadow.cached_file=nil
    proof_reads=0
    available,reason,uid=host:openBookForReading(shadow,true,{prefer_exact=true})
    assert(not available and reason=='resume_not_cached' and uid=='5' and not opened and proof_reads==1,
        'unshared combined cache was not checked or silently replaced the original chapter')
    shadow.chapter_uid=4;shadow.chapter_idx=4
    assert(host:openBookForReading(shadow,true,{prefer_exact=true}) and opened==combined,
        'unshared combined cache lost an available resume chapter')
    opened=nil;shadow.chapter_uid=nil;shadow.chapter_idx=nil;proof_reads=0
    assert(host:openBookForReading(shadow,true,{prefer_exact=true}) and opened==combined and proof_reads==0,
        'opening a combined book without a saved position unnecessarily inspected the archive')
    archive.read=read_archive
    local exact=Content.save_chapter_epub(host.settings,combined_book,chapters[5],
        '<p>synthetic fifth</p>',{},'',Identity.capture(combined_book))
    opened=nil;shadow.chapter_uid=5;shadow.chapter_idx=5;shadow.cached_chapters={['5']=exact}
    assert(host:openBookForReading(shadow,true,{prefer_exact=true}) and opened==exact,
        'a downloaded copy of the target chapter was ignored')
    opened=nil;shadow.cached_full_book=nil;shadow.chapters={chapters[2]};shadow.cached_chapters['2']=path
    assert(host:openBookForReading(shadow,true,{prefer_exact=true}) and opened==exact,
        'stale catalog replaced an available exact chapter')
    local damaged=dir..'/synthetic-truncated.epub'
    local input=assert(io.open(combined,'rb'))
    local incomplete=assert(input:read('*a')):sub(1,-23)
    assert(input:close())
    file=assert(io.open(damaged,'wb'));assert(file:write(incomplete));assert(file:close())
    shadow.cached_full_book=damaged
    shadow.chapters=chapters
    opened=nil
    assert(host:openBookForReading(shadow,true,{prefer_exact=true}) and opened==exact,
        'a truncated full EPUB prevented opening the exact saved chapter')
    opened=nil;shadow.cached_full_book=nil;shadow.cached_chapters['5']=damaged
    available,reason,uid=host:openBookForReading(shadow,true,{prefer_exact=true})
    assert(not available and reason=='resume_not_cached' and uid=='5' and not opened,
        'a truncated target EPUB bypassed the fallback confirmation')
    assert(host:openBookForReading(shadow,true,{prefer_exact=true,confirmed_missing_uid='5'}) and opened==path,
        'the confirmed fallback did not open the remaining chapter')
    opened=nil;shadow.cached_chapters['2']=nil
    available,reason=host:openBookForReading(shadow,true,{prefer_exact=true})
    assert(not available and reason=='damaged_cache' and not opened,'unreadable EPUB was dispatched to the reader')
    local kept=assert(io.open(damaged,'rb'));assert(kept:read('*a')==incomplete);assert(kept:close())
    print('PASS: truncated standard EPUB resume, guarded fallback and file preservation')

    local fixtures=assert(debug.getinfo(1,'S').source:match('^@(.*/)'))
    local damage_member=dofile(fixtures..'epub_member_damage.lua')
    local damaged_body=dir..'/synthetic-bad-body.epub'
    damage_member(exact,damaged_body,'OEBPS/text/chapter.xhtml',false)
    shadow.cached_chapters={['2']=path,['5']=damaged_body}
    opened=nil
    available,reason,uid=host:openBookForReading(shadow,true,{prefer_exact=true})
    assert(not available and reason=='resume_not_cached' and uid=='5' and not opened,
        'a failed chapter CRC bypassed the fallback confirmation')
    assert(host:openBookForReading(shadow,true,{prefer_exact=true,confirmed_missing_uid='5'}) and opened==path)
    local missing_body=dir..'/synthetic-missing-body.epub'
    damage_member(combined,missing_body,'OEBPS/text/chapter-002.xhtml',true)
    shadow.cached_full_book=missing_body;shadow.cached_chapters={['2']=path}
    shadow.chapter_uid=4;shadow.chapter_idx=4;opened=nil
    available,reason,uid=host:openBookForReading(shadow,true,{prefer_exact=true})
    assert(not available and reason=='resume_not_cached' and uid=='4' and not opened,
        'the combined EPUB claimed a chapter whose rendered body was missing')
    assert(host:openBookForReading(shadow,true,{prefer_exact=true,confirmed_missing_uid='4'}) and opened==path)
    confirmation=nil;opened=nil
    local UI=require('ui/uimanager')
    local picker_scope={is_current=function() return true end,load_book=function() return shadow end}
    host:showSavedChapters(id,nil,picker_scope)
    pump(function() return not host._saved_chapter_load end)
    local picker=assert(host._saved_chapter_menu)
    assert(#picker.item_table==1 and picker.item_table[1].chapter_id=='2',
        'the downloaded list kept a chapter which was already missing')
    UI:close(picker)
    shadow.cached_full_book=combined
    host:showSavedChapters(id,nil,picker_scope)
    pump(function() return not host._saved_chapter_load end)
    picker=assert(host._saved_chapter_menu)
    picker:onLeftButtonTap()
    local search=assert(picker._shelf_popup)
    search:setInputText('合成重复章节');search.buttons[1][2].callback()
    local second=assert(picker.item_table[2])
    assert(second.chapter_id=='4' and second.select_enabled~=false)
    for y,row in ipairs(picker.layout) do
        if row[1] and row[1].entry==second then
            picker:moveFocusTo(1,y,require('ui/widget/focusmanager').FORCED_FOCUS)
            break
        end
    end
    local subtitle=picker.subtitle
    shadow.cached_full_book=missing_body
    picker:onMenuSelect(second)
    pump(function() return not host._cached_chapter_open end)
    local unavailable=picker.item_table[2]
    assert(host._saved_chapter_menu==picker and not opened and not confirmation
        and unavailable.chapter_id=='4' and unavailable.select_enabled==false
        and unavailable.mandatory==require('weread.lib.i18n').tr('Unavailable offline'),
        'failed offline selection left the damaged chapter enabled')
    assert(picker.subtitle==subtitle and picker:getFocusItem().entry.chapter_id=='4',
        'failed offline selection lost the chapter filter or focus')
    local message=UI:getTopmostVisibleWidget()
    assert(message~=picker)
    UI:close(message)
    picker:onMenuSelect(unavailable)
    assert(UI:getTopmostVisibleWidget()==picker,'disabled chapter retried opening the damaged file')
    picker:onLeftButtonTap()
    assert(picker._shelf_popup).buttons[1][1].callback()
    assert(picker.item_table[2].select_enabled==false,'clearing the filter revived the damaged chapter')

    local socket=require('socket')
    function archive.read(candidate,wanted,...)
        if candidate==path and wanted['OEBPS/content.opf'] then
            assert(tonumber(ffi.C.getpid())~=parent,'selected chapter verification ran on the interface')
            socket.sleep(.85)
        end
        return read_archive(candidate,wanted,...)
    end
    local first_item=picker.item_table[1]
    picker:onMenuSelect(first_item)
    local pending=assert(host._cached_chapter_open)
    assert(pending.worker.job.pid~=parent and not opened and not host.busy_message)
    local heartbeat=false
    UI:nextTick(function() heartbeat=true end)
    pump(function() return heartbeat and host.busy_message~=nil end)
    assert(host._cached_chapter_open==pending and host._saved_chapter_menu==picker and not opened)
    host.busy_message:onTapClose()
    assert(not host._cached_chapter_open and not pending.worker.job and host._saved_chapter_menu==picker)

    picker:onMenuSelect(first_item)
    pending=assert(host._cached_chapter_open)
    local page=reader:getCurrentPage()
    reader.rolling:onGotoPage(page==1 and 2 or 1)
    pump(function() return not host._cached_chapter_open end)
    assert(not pending.worker.job and not opened and reader.document.file==path
        and reader:getCurrentPage()~=page,'a superseded selection interrupted local page navigation')
    reader.rolling:onGotoPage(page)

    picker:onMenuSelect(first_item)
    pending=assert(host._cached_chapter_open)
    host:onSuspend()
    assert(not host._cached_chapter_open and not pending.worker.job and not opened,
        'suspend left a chapter verification active')
    host:onResume()
    archive.read=read_archive

    -- Replace a spare copy only after the worker has checked its EPUB.
    local replaceable=dir..'/synthetic-verified-then-replaced.epub'
    local source_file=assert(io.open(path,'rb'))
    local copy=assert(io.open(replaceable,'wb'))
    assert(copy:write(source_file:read('*a')));assert(copy:close());assert(source_file:close())
    shadow.cached_chapters['2']=replaceable
    local Open=require('weread.ui.cached_chapter_open')
    local stat=Open.stamp
    local replaced=false
    function Open.stamp(candidate)
        if candidate==replaceable and tonumber(ffi.C.getpid())==parent and not replaced then
            local substitute=replaceable..'.new'
            local output=assert(io.open(substitute,'wb'));assert(output:write('invalid EPUB'));assert(output:close())
            assert(os.rename(substitute,replaceable));replaced=true
        end
        return stat(candidate)
    end
    picker:onMenuSelect(first_item)
    pump(function() return not host._cached_chapter_open end)
    Open.stamp=stat
    assert(replaced,'the EPUB was not replaced after background verification')
    assert(not opened and not confirmation and host._saved_chapter_menu==picker,
        'a stale verification opened an EPUB or dismissed the saved chapter list')
    assert(picker.item_table[1]==first_item and first_item.select_enabled~=false,
        'an in-flight file replacement disabled the retry option')
    local changed_notice=assert(UI:getTopmostVisibleWidget())
    assert(changed_notice.text==require('weread.lib.i18n').tr('The downloaded chapter is unavailable or could not be verified.'))
    UI:close(changed_notice)
    local replacement=assert(io.open(replaceable,'rb'))
    assert(replacement:read('*a')=='invalid EPUB');assert(replacement:close())
    assert(os.remove(replaceable))
    shadow.cached_chapters['2']=path
    picker:onMenuSelect(first_item)
    pump(function() return not host._cached_chapter_open end)
    assert(opened==path and not host._saved_chapter_menu,'a retry could not open the newly available chapter')
    print('PASS: downloaded chapter verification is cancellable, scoped to the reader page and rejects replacement files')
    opened=nil
    shadow.cached_full_book=combined
    host:showSavedChapters(id,nil,picker_scope)
    pump(function() return not host._saved_chapter_load end)
    picker=assert(host._saved_chapter_menu)
    assert(picker.item_table[2].select_enabled~=false,'reopening the picker marked a replacement file unavailable')
    UI:close(picker)
    shadow.cached_full_book=missing_body
    shadow.cached_chapters['2']=missing_body
    available,reason,uid=host:openBookForReading(shadow,true,{prefer_exact=true})
    assert(not available and reason=='resume_not_cached' and uid=='4' and not opened,
        'automatic fallback did not ask before leaving the damaged chapter')
    local opened_intact=false
    navigation.open=function(_,_,target,candidate)
        opened_intact=target==chapters[2] and candidate==missing_body
        return opened_intact
    end
    assert(host:openChapter(shadow,chapters[2],nil,{cached_only=true}) and opened_intact,
        'manual selection could not open the intact chapter of the combined file')
    navigation.open=open_combined
    print('PASS: intact ZIP with a corrupt or missing rendered chapter body')
    shadow.chapters=chapters;shadow.chapter_uid=4;shadow.chapter_idx=4
    host.openFile,host.confirmAndDownloadChapters,host._chapter_open_intent=old_open,old_confirm,old_intent
    -- Confirm the real recovery download without opening another reader, then
    -- remove only its synthetic cache mapping for the rest of this fixture.
    shadow.cached_file=path;shadow.cached_full_book=nil;shadow.cached_chapters={['2']=path,['4']=path}
    local old_start=host.downloader.start
    local completed
    host.downloader.start=function(self,download_book,selected,suffix,options)
        local done=options.on_complete
        options.offer_read=false
        options.on_complete=function(ok,new_path)
            if done then done(ok,new_path) end
            completed=ok and new_path or false
        end
        return old_start(self,download_book,selected,suffix,options)
    end
    host:openChapter(shadow,chapters[4])
    pump(function() return completed~=nil and not host.downloader._active_job end)
    host.downloader.start=old_start
    assert(completed and completed~=path,'collision recovery did not save a distinct chapter')
    local Source=require('weread.lib.position_source')
    local member=Source.meta_path('4')
    local headers=assert(require('weread.lib.source_archive').read(completed,
        {[Identity.PATH]=Identity.MAX_BYTES,[member]=Source.MAX_META_BYTES}))
    local recovered_identity=assert(Identity.decode(headers[Identity.PATH]))
    local recovered=assert(Source.decode_metadata(headers[member]))
    assert(recovered_identity.book_id==id and recovered.book_id==id and recovered.chapter_uid=='4'
        and recovered.file_id==recovered_identity.file_id,'recovery saved the wrong chapter')
    local updated=assert(host.settings:get_book(id))
    assert(updated.cached_chapters['4']==completed and updated.cached_chapters['2']==path)
    local saved=host.settings:get('books',{});updated.cached_chapters['4']=nil;saved[id]=updated
    host.settings:set('books',saved);host.settings:flush()
    host._chapter_open_intent=old_intent
    assert(reader.document.file==path)
end
