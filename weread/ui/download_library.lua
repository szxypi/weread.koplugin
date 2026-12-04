local Data = require('weread.lib.discovery_data')
local DownloadBook = require('weread.lib.download_book_record')
local Browse = require('weread.lib.download_browse')
local PlanBrowse = require('weread.lib.download_plan_browse')
local NetworkLink = require('weread.lib.network_link')
local ReadAccess = require('weread.lib.read_access')
local Search = require('weread.lib.shelf_search')
local Query = require('weread.lib.search_query')
local Plan = require('weread.lib.native_direct_batch_plan')
local ShelfSnapshot = require('weread.lib.shelf_snapshot')
local Popup = require('weread.ui.shelf_popup')
local Retained = require('weread.ui.retained_chapters')
local Scope = require('weread.ui.page_scope')
local Text = require('weread.lib.utf8_text')
local Util = require('weread.lib.plugin_util')
local UI = require('ui/uimanager')
local _, T = Util.tr, Util.T
local M = {}
local run
local remembered
local copy_labels = {all='All',standard='Standard downloads',eink='Saved E-Ink chapters',
    both='Both download types',saved_text='Partial saved text'}
local sort_labels = {title='Title A-Z',author_asc='Author A-Z',author_desc='Author Z-A',recent='Last read time (newest first)',
    oldest='Last read time (oldest first)',
    progress_desc='Cached progress (highest first)',progress_asc='Cached progress (lowest first)'}

M.load_book = DownloadBook.load

local function plan_records(host,scope,current,unfinished_only)
    local records={}
    if scope then
        for _,kind in ipairs({'eink','standard','selected'}) do
            local store=Plan:new(host.library_db,scope,kind)
            local pending,completed=store:list(current,nil,not unfinished_only and kind~='eink')
            if unfinished_only and not pending then return end
            for _,record in ipairs(pending or {}) do
                if not unfinished_only or not record.saved_only then
                    records[#records+1]={kind=kind,record=record}
                end
            end
            for _,record in ipairs(completed or {}) do
                if not current() then break end
                require('weread.ui.download_recovery').cleanupCompleted(host,kind,record,current)
            end
        end
    end
    return records
end

local function plan_book(host,books,id)
    local book=books[id]
    if not book and host.library_db.getBook then
        local metadata=host.library_db:getBook(id)
        if not metadata or metadata.title==nil or metadata.title=='' then
            local stored=DownloadBook.load(host,id)
            if stored then metadata=stored end
        end
        book=Data.book(metadata)
        if book and type(metadata.authors)=='string' and Query.trim(book.author)=='' then book.author=metadata.authors end
    end
    if not book or book.bookId~=id then book={bookId=id,title=''} end
    if book.title=='' then book.title=T(_('Book ID: %1'),id) end
    books[id]=book
    return book
end

local function collect(host, current, progress)
    local account = host.library_db and host.library_db:accountKey()
    if not account then return {}, {} end
    local saved = host.settings:download_books()
    local shelf = host.library_db:getShelf() or {}
    local scope=host.settings.get_auth_scope and host.settings:get_auth_scope()
    local cache, native_current, native_entries, native_complete, more_downloads
    local native_downloads={}
    if scope and host.settings.auth_scope_matches
        and require('weread.lib.native_position_contract').account_key(scope.vid)==account then
        native_current=function() return current() and host.settings:auth_scope_matches(scope) end
        cache=require('weread.lib.native_direct_cache')
        native_entries,native_complete,more_downloads=cache.list_books(host.settings,scope.vid,nil,native_current)
        for _,entry in ipairs(native_entries) do native_downloads[entry.book_id]=true end
    end
    local records=plan_records(host,scope,current)
    local rows, seen, books, listed = {}, {}, {}, {}
    for _,entry in ipairs(records) do books[entry.record.book_id]=false end
    local function append(id, source, saved_native, on_shelf)
        if not id or seen[id] then return end
        local row = Data.book(source)
        if not row then return end
        seen[id] = true
        local record, conflict = ReadAccess.cached_book(saved, id)
        if conflict then return end
        local owner = DownloadBook.owner(record)
        if owner ~= account and (owner ~= nil or not on_shelf) then record = nil end
        local downloaded = host:bookRecordHasDownload(record)
        local retained = Retained.present(record,id,account,current)
        local native_cached = saved_native or native_downloads[id]
            or cache and not native_complete and host:nativeChapterCachePresent(id, current)
        if not (downloaded or retained or native_cached or books[id]~=nil) then return end
        row.bookId = id
        if on_shelf then row.readUpdateTime=source.readUpdateTime end
        if row.title == '' then row.title = id end
        if type(source.authors)=='string' and Query.trim(row.author)=='' then row.author=source.authors end
        if books[id]~=nil then books[id]=row end
        if downloaded or retained or native_cached then
            row._cached = true
            row._download_standard = downloaded or nil
            row._download_eink = native_cached or nil
            row._retained_epub = retained or nil
            rows[#rows + 1] = row
            listed[id] = row
        end
    end
    for _, book in ipairs(shelf) do
        append(ReadAccess.display_book_id(ShelfSnapshot.persisted_id(book)), book, nil, true)
    end
    for key in pairs(saved) do
        local id = ReadAccess.display_book_id(key)
        local record = id and ReadAccess.cached_book(saved, id)
        if DownloadBook.owner(record) == account then append(id, record) end
    end
    if cache then
        if not native_complete then
            local complete
            native_entries,complete,more_downloads=cache.list_books(host.settings,scope.vid,seen,native_current)
            more_downloads=complete and more_downloads
        end
        for _entry_index,entry in ipairs(native_entries) do
            local id=entry.book_id
            if not seen[id] then
                local metadata=host.library_db.getBook and host.library_db:getBook(id)
                if not metadata or type(metadata.title)~='string' or metadata.title=='' then
                    metadata=cache.book_metadata(host.settings,scope.vid,entry,native_current) or metadata
                end
                append(id,metadata or {bookId=id,title=T(_('Book ID: %1'),id)},true)
            end
        end
    end
    local plans,earlier_plans={},{}
    local Checkpoint=require('weread.ui.checkpoint_reading')
    local function live()
        return current() and host.settings:auth_scope_matches(scope)
    end
    local function append_text(plan,previous_version)
        local id=plan.book.bookId
        local row=listed[id]
        if not row then
            row=Data.book(plan.book)
            row.readUpdateTime=plan.book.readUpdateTime
            rows[#rows+1]=row
            listed[id]=row
        end
        row._saved_text=true
        if previous_version then row._saved_text_plan=plan.record.revision end
    end
    for _entry_index,entry in ipairs(records) do
        local id=entry.record.book_id
        local book=plan_book(host,books,id)
        local plan={book=book,kind=entry.kind,record=entry.record}
        plans[#plans+1]=plan
        local row=listed[id]
        if entry.kind~='eink' and not (row and row._saved_text) and live() then
            local found,previous_version=Checkpoint.has_saved_text(host,plan,live,true)
            if found then
                if not previous_version then
                    append_text(plan)
                elseif not earlier_plans[id] or entry.record.version>earlier_plans[id].record.version then
                    earlier_plans[id]=plan
                end
            end
        end
    end
    for id,plan in pairs(earlier_plans) do
        local row=listed[id]
        if not (row and row._saved_text) then append_text(plan,true) end
    end
    local recent=next(listed) and host.settings:home_recent_books(account,nil,listed) or {}
    local titles = {}
    for _, row in ipairs(rows) do
        row.readUpdateTime=Data.recent_time(row,recent,account)
        titles[row] = Search.prepare(row.title) or row.bookId
    end
    table.sort(rows, function(a,b)
        if titles[a] == titles[b] then return a.bookId < b.bookId end
        return titles[a] < titles[b]
    end)
    if progress and #rows>0 and current() then host:prepareShelfProgress(rows) end
    return rows,plans,more_downloads==true or nil
end

local function downloaded_copies(host,book)
    local record, conflict = M.load_book(host, book.bookId)
    if conflict then return false,false end
    return host:bookRecordHasDownload(record),book._download_eink or host:nativeChapterCachePresent(book.bookId),record
end

local function show_detail(host, book, choose_native)
    local downloaded,native_cached,record=downloaded_copies(host,book)
    if not native_cached and (choose_native or not downloaded and not book._saved_text and not book._retained_epub) then
        host:showInfo(_('No cached file.'))
        return
    end
    local detail = {}
    if record then
        for key,value in pairs(record) do detail[key] = value end
    end
    for key,value in pairs(Data.book(book)) do detail[key] = value end
    if not record then
        local cached=host.library_db:getBook(book.bookId)
        if cached and cached.detail_updated_at then
            local valid,metadata=pcall(require('weread.lib.book_metadata').normalize,cached,book.bookId)
            if valid then
                for key,value in pairs(metadata) do detail[key]=value end
                detail.detail_updated_at=cached.detail_updated_at
            end
        end
    end
    return host:showBookMenu(detail,{read_saved_native=native_cached and (choose_native or not downloaded),
        retained_epub=book._retained_epub})
end

local function show_plan_chapters(host,entry,owner,current,previous_only)
    local reading=require('weread.ui.checkpoint_reading')
    local Open=require('weread.ui.cached_chapter_open')
    local function waiting() return current() and Popup.current(owner,nil) end
    if not waiting() then return end
    run(host,waiting,_('Checking saved chapters…'),function()
        return reading.list(host,entry,waiting,nil,true,true)
    end,function(result)
        if not result or not result.rows or previous_only and not result.previous_version then
            host:showInfo(_('The saved download needs verification. Connect to continue.'))
            return
        end
        local picker,page_generation=nil,0
        local rows=result.rows
        for i,row in ipairs(rows) do row.row=i end
        local title=result.previous_version and _('Read saved chapters · Earlier version') or _('Read saved chapters')
        picker=host:showList(title,rows,
            _('No verified chapters are available to read offline.'),{
            subtitle=result.previous_version and _('Reading position is saved for this copy.')
                or _('Chapter files are checked when opened.'),
            on_choice=function(item)
                if type(item)~='table' or rows[item.row]~=item or picker.item_table[item.row]~=item then return end
                local page,generation=picker.page,page_generation
                local function choice_current()
                    return current() and Popup.current(owner,picker) and page_generation==generation and picker.page==page
                        and picker:getPageNumber(item.row)==page
                end
                if not choice_current() then return end
                reading.open(host,entry.book,item.uid,
                    {{kind=entry.kind,revision=entry.record.revision,index=item.index,slot=entry.record.slot}},
                    choice_current,{owner=picker,previous_version=result.previous_version==true})
            end})
        if not picker then return end
        local goto_page=picker.onGotoPage
        picker.onGotoPage=function(widget,page,...)
            if widget.page~=page then
                page_generation=page_generation+1
                Open.cancel(host,widget)
            end
            return goto_page(widget,page,...)
        end
        local closing=picker.onCloseWidget
        picker.onCloseWidget=function(widget,...)
            Open.cancel(host,widget)
            if closing then return closing(widget,...) end
        end
        Popup.show(owner,picker,function() end)
    end,{cancellable=true,plan_action_menu=owner})
end

local function open_saved_text(host,book,previous,view,current)
    if book._saved_text_plan then
        if previous and previous.book.bookId==book.bookId then
            show_plan_chapters(host,previous,view,current,true)
        else host:showInfo(_('The saved download needs verification. Connect to continue.')) end
        return
    end
    local detail=show_detail(host,book)
    if detail then host:showSavedChapters(book.bookId,detail) end
end

local function only_saved_text(book)
    return book._saved_text and not book._download_standard and not book._download_eink
end

local function only_retained(book)
    return book._retained_epub and not book._download_standard and not book._download_eink and not book._saved_text
end

local function read_download(host, book, view, current, kind)
    if kind == 'standard' then
        local function load_book() return M.load_book(host,book.bookId) end
        local latest, conflict = load_book()
        if not conflict and host:bookRecordHasDownload(latest) then
            return host:readCachedCopy(latest,nil,{owner=view,current=current,load_book=load_book})
        end
        return host:showInfo(_('No cached file.'))
    elseif kind == 'eink' then
        local detail = show_detail(host,book,true)
        if detail then return require('weread.ui.native_direct_reading').start(host,book,detail,{cached=true}) end
        return
    end
    return host:readFromBookList(Data.book(book),view,current,true,book._download_eink)
end

local function show_actions(host, book, view, current, reload, previous)
    if view._shelf_popup then return end
    local dialog
    local function action(callback)
        return function()
            UI:nextTick(function()
                if not current() or not Popup.current(view, dialog) then return end
                Popup.close(view)
                if current() and callback then callback() end
            end)
        end
    end
    local standard,native=downloaded_copies(host,book)
    local both=standard and native
    local retained_only=book._retained_epub and not standard and not native and not book._saved_text
    local function open_retained() Retained.show(host,book.bookId,view,current) end
    local buttons
    if retained_only then
        buttons={{{text=_('Earlier EPUB copies'),callback=action(open_retained)}}}
    elseif only_saved_text(book) then
        buttons={{{text=_('Downloaded chapters'),callback=action(function()
            open_saved_text(host,book,previous,view,current)
        end)}}}
    else
        buttons={{{text=_(both and 'Continue reading' or 'Read downloaded copy'),callback=action(function()
            read_download(host,book,view,current)
        end)}}}
    end
    if both then
        buttons[#buttons+1]={{text=_('Read standard download'),callback=action(function()
            read_download(host,book,view,current,'standard')
        end)}}
        buttons[#buttons+1]={{text=_('Read saved E-Ink chapter'),callback=action(function()
            read_download(host,book,view,current,'eink')
        end)}}
    end
    if book._saved_text and not only_saved_text(book) then
        buttons[#buttons+1]={{text=_(book._saved_text_plan and 'Read saved chapters · Earlier version' or 'Downloaded chapters'),
            callback=action(function() open_saved_text(host,book,previous,view,current) end)}}
    end
    if book._retained_epub and not retained_only then
        buttons[#buttons+1]={{text=_('Earlier EPUB copies'),callback=action(open_retained)}}
    end
    buttons[#buttons+1]={{text=_('Book details'),callback=action(function() show_detail(host,book) end)}}
    if standard then
        buttons[#buttons+1]={{text=_('Clear standard download cache'),callback=action(function()
            local latest,conflict=M.load_book(host,book.bookId)
            if not conflict and host:bookRecordHasDownload(latest) then
                host:confirmClearBookCache(book.bookId,book.title,function()
                    if current() then reload(view:getBrowsePosition()) end
                end)
            else host:showInfo(_('No cached file.')) end
        end)}}
    end
    if native then
        buttons[#buttons+1]={{text=_('Clear unused E-Ink chapters'),callback=action(function()
            local detail=show_detail(host,book,true)
            if detail then require('weread.ui.native_direct_cleanup').start(host,book,detail) end
        end)}}
    end
    buttons[#buttons+1]={{text=_('Cancel'),callback=action()}}
    dialog = require('ui/widget/buttondialog'):new{title=book.title,buttons=buttons}
    Popup.show(view, dialog)
end

local function plan_action(entry)
    if entry.kind=='eink' then return 'Remove resume record' end
    return entry.record.saved_only and 'Return to the download queue' or 'Move out of the download queue'
end

local function scoped_epub(entry)
    return entry.kind~='eink' and entry.record.slot~=nil
end

local function confirm_plan_action(host, entry, view, menu, current, changed)
    local eink=entry.kind=='eink'
    local saved_only=entry.record.saved_only
    local title=_(plan_action(entry))
    local prompt=eink and 'Remove this resume record? Downloaded chapters will still be available.'
        or saved_only and 'Return this task to Unfinished downloads? You can resume it when connected.'
        or 'Move this task out of the queue? You can still read its available chapters under Saved partial downloads.'
    local dialog
    dialog=require('ui/widget/confirmbox'):new{
        text=_(prompt),
        ok_text=title,cancel_text=_('Cancel'),keep_dialog_open=true,
        ok_callback=function()
            if not current() or not Popup.current(view,menu) or not Popup.current(menu,dialog) then return end
            Popup.close(menu)
            run(host,current,title,function()
                local scope=host.settings:get_auth_scope()
                if not scope then return {ok=false} end
                local store=Plan:new(host.library_db,scope,entry.kind)
                local id=entry.book.bookId
                if eink then return {ok=store:remove(id,entry.record,current)} end
                local book,conflict=ReadAccess.load_cached_book(host.settings,id)
                if conflict then return {ok=false} end
                local root=require('weread.lib.content').book_resolved_dir(host.settings,id,book or entry.book)
                local lease,reason=require('weread.lib.book_operation').open(root,true)
                if not lease and reason~='absent' then return {ok=false} end
                local updated=store:setSavedOnly(id,entry.record,not saved_only,function()
                    return current() and host.settings:auth_scope_matches(scope) and (not lease or lease:owns())
                end)
                if lease then lease:release() end
                return {ok=updated}
            end,function(result)
                if not Popup.current(view,menu) then return end
                if result and result.ok==true then changed(entry,view,menu)
                else host:showInfo(_(eink and 'Could not remove this resume record. Refresh the list and try again.'
                    or 'Could not move this download. Refresh the list and try again.')) end
            end,{plan_action_menu=menu})
        end,
    }
    Popup.show(menu,dialog)
end

local function confirm_discard(host,entry,view,menu,current,changed,bytes)
    local dialog
    local title=_('Delete unfinished download')
    local function active()
        return current() and Popup.current(view,menu)
    end
    local text=_('Delete this task’s temporary chapters, images, catalog, and resume record? Finished EPUB files and their reading positions and notes are kept.')
    if type(bytes)=='number' then
        text=text..'\n\n'..T(_('Temporary files: about %1'),require('util').getFriendlySize(bytes))
    end
    dialog=require('ui/widget/confirmbox'):new{
        text=text,
        ok_text=title,cancel_text=_('Cancel'),keep_dialog_open=true,
        ok_callback=function()
            if not active() or not Popup.current(menu,dialog) then return end
            Popup.close(menu)
            run(host,active,_('Deleting unfinished download…'),function()
                local removed,reason=require('weread.ui.download_recovery').discard(host,entry,active)
                return {removed=removed,reason=reason}
            end,function(result)
                if result and result.removed then changed(entry,view,menu);return end
                local reason=result and result.reason
                host:showInfo(_(reason=='busy' and 'This download is in use. Try again after the other task finishes.'
                    or reason=='files' and 'Some temporary files could not be removed. The task is kept so you can retry.'
                    or reason=='saved_catalog' and 'Could not keep the chapter order and links for the saved EPUBs. The download task is kept so you can retry.'
                    or 'Could not delete this download. Refresh the list and try again.'))
            end,{plan_action_menu=menu})
        end,
    }
    Popup.show(menu,dialog)
end

local function show_plan_actions(host, entry, view, menu, current, changed, reload, discard, update_record, read_after_pause)
    if menu._shelf_popup then return end
    local dialog
    local reference=entry.record
    local function plan_current() return entry.record==reference and current() end
    local function ready() return plan_current() and Popup.current(menu,nil) end
    local function open(options)
        if not ready() then return end
        options.shelf_current=ready
        require('weread.ui.native_direct_reading').start(host,entry.book,view,options)
    end
    if read_after_pause then return open({cached=true,saved_plan=reference}) end
    local function reopen(read_saved)
        if not current() or not Popup.current(menu,nil) then return end
        show_plan_actions(host,entry,view,menu,current,changed,reload,discard,update_record,read_saved)
        if read_saved==nil then
            host:showTransientInfo(_('Connect to continue the download. You can still read saved chapters.'),3)
        end
    end
    local function interrupted(transferring,read_saved)
        if not ready() then return end
        if not transferring then reopen(read_saved);return end
        -- A transfer replaces the plan before saving any chapters. Re-read it
        -- after the old worker exits, keeping the current queue page and focus.
        local id=entry.record.book_id
        run(host,ready,_('Checking saved chapters…'),function()
            local scope=host.settings:get_auth_scope()
            return scope and Plan:new(host.library_db,scope,'eink'):read(id,ready)
        end,function(record)
            if record then
                update_record(record)
                reopen(read_saved)
            else
                -- It may have finished before the disconnect reached the UI.
                local position=view:getBrowsePosition()
                Popup.close(view)
                reload(position)
            end
        end,{cancellable=true,plan_action_menu=menu})
    end
    local function catalog_unavailable(_,disconnected)
        if disconnected then interrupted();return true end
    end
    local function finished(ok,value,plan)
        if not ready() then return end
        if not ok then
            -- A resumed EPUB transfer can replace a legacy plan before it
            -- stops. Keep the plan the transfer actually saved in this row.
            if entry.kind~='eink' and plan then update_record(plan,true) end
            if value=='offline' then interrupted() end
            return
        end
        local position=view:getBrowsePosition()
        Popup.close(view)
        reload(position)
    end
    local function action(callback, needs_network)
        return function()
            UI:nextTick(function()
                if not plan_current() or not Popup.current(menu,dialog) then return end
                if needs_network and not NetworkLink.available(host) then
                    host:showTransientInfo(_('Connect to continue the download. You can still read saved chapters.'),3)
                    return
                end
                Popup.close(menu)
                if callback and plan_current() then callback() end
            end)
        end
    end
    local function read_saved()
        show_plan_chapters(host,entry,menu,plan_current)
    end
    local buttons
    if entry.record.saved_only then
        buttons={{{text=_('Read saved chapters'),callback=action(read_saved)}}}
    elseif entry.kind~='eink' then
        local function build_offline()
            local recovery=require('weread.ui.download_recovery')
            if not ready() then return end
            run(host,ready,_('Checking saved chapters…'),function()
                return recovery.offlineBuildTargets(host,entry,ready)
            end,function(result)
                if result and result.incomplete then
                    host:showInfo(_('Some chapters are missing or unusable. Read saved chapters or reconnect to finish the download.'))
                    return
                end
                if not result or not result.plan then
                    host:showInfo(_('The saved download needs verification. Connect to continue.'))
                    return
                end
                local selected=entry.kind=='selected'
                local prompt=selected and _('Build separate EPUBs from the %1 saved chapters?')
                    or _('Build one EPUB from all %1 saved chapters?')
                host:confirmAndDownloadChapters(result.book,result.chapters,selected and 'chapters' or 'full',{
                    separate_chapters=selected,local_only=true,resume_plan=result.plan,on_complete=finished,
                    confirmation_text=T(prompt,result.plan.count), recovery_current=ready,
                })
            end,{cancellable=true,plan_action_menu=menu})
        end
        buttons={
            {{text=_('Continue download'),callback=action(function()
                local resume=entry.kind=='selected' and host.confirmResumeSelectedChapters or host.confirmDownloadAllChapters
                if ready() then resume(host,entry.book,reference,finished,ready,catalog_unavailable) end
            end,true)}},
            {{text=_('Read saved chapters'),callback=action(read_saved)}},
            {{text=_('Build EPUB offline'),callback=action(build_offline)}},
        }
    else
        buttons={
            {{text=_('Continue download'),callback=action(function()
                open({batch=true,resume_plan=reference,on_batch_complete=finished,on_resume_interrupted=interrupted})
            end,true)}},
            {{text=_('Saved E-Ink chapters'),callback=action(function() open({cached=true,saved_plan=reference}) end)}},
        }
        if entry.record.downloadable then
            buttons[#buttons+1]={{text=_('Finish offline'),callback=action(function()
                local total=select(2,entry.record.downloadable:gsub('1',''))
                local messages={
                    busy='This download is in use. Try again after the other task finishes.',
                    verification='The saved download needs verification. Connect to continue.',
                }
                run(host,ready,_('Checking saved chapters…'),function(progress)
                    local scope=host.settings:get_auth_scope()
                    if not scope then return {error='changed'} end
                    local store=Plan:new(host.library_db,scope,'eink')
                    local function live() return ready() and host.settings:auth_scope_matches(scope) end
                    local lookup=require('weread.lib.native_direct_catalog_store').plan_chapter_lookup(
                        host.library_db,host.settings,host.client,scope,entry.record,live)
                    return require('weread.lib.native_direct_batch').finish_offline(host.settings,scope.vid,store,entry.record,
                        live,progress,lookup)
                end,function(result)
                    if result and result.ok then
                        changed(entry,view,menu)
                        host:showInfo(_('Saved E-Ink chapters verified. Download completed.'))
                    elseif result and result.error=='missing' then
                        host:showInfo(T(_('At least %1 chapters need a usable saved copy. Read saved chapters or reconnect to continue.'),
                            result.missing))
                    elseif result and result.error=='incomplete' then
                        host:showInfo(T(_('Could not verify chapter %1. Read other saved chapters or reconnect to download it.'),
                            result.chapter))
                    else
                        host:showInfo(_(result and messages[result.error]
                            or 'Could not finish this download. Refresh the list and try again.'))
                    end
                end,{cancellable=true,timeout=3600,plan_action_menu=menu,progress_max=total,progress_title=function(checked)
                    return T(_('Saved chapters verified · %1/%2'),checked,total)
                end})
            end)}}
        end
    end
    buttons[#buttons+1]={{text=_(plan_action(entry)),
        callback=action(function() confirm_plan_action(host,entry,view,menu,plan_current,changed) end)}}
    if scoped_epub(entry) then
        buttons[#buttons+1]={{text=_('Delete unfinished download'),
            callback=action(function() discard(plan_current) end)}}
    end
    buttons[#buttons+1]={{text=_('Cancel'),callback=action()}}
    dialog=require('ui/widget/buttondialog'):new{title=entry.book.title,buttons=buttons}
    Popup.show(menu,dialog)
end

local function plan_label(entry,saved_only)
    local record=entry.record
    local text=saved_only and _(entry.kind=='standard' and 'Full EPUB' or 'Selected EPUBs')
        or entry.kind=='standard' and T(_('Full EPUB · %1 chapters'),record.count)
        or entry.kind=='selected' and T(_('Selected EPUBs · %1 chapters'),record.count)
        or T(_('Chapters %1–%2'),record.first,record.last)
    local label=record.chapter_label
    return text..' · '..entry.book.title..(label and ' · '..label or '')
end

local function render_plans(host,plans,changed,reload,saved_only,context,flags)
    local view,current,books=context.view,context.current,context.books
    local state=context.state
    local items,sizes={},{}
    local title=_(saved_only and 'Saved partial downloads' or 'Unfinished downloads')
    local query=state.query
    local menu,update_items
    local restoring,selection
    local page_generation=0
    local function active() return current() and Popup.current(view,menu) end
    local function visible_row(item)
        local index=type(item)=='table' and item.idx
        return index and menu.item_table[index]==item and menu:getPageNumber(index)==menu.page
    end
    local function focused_entry()
        local widget=menu:getFocusItem()
        return widget and widget.entry
    end
    local function remember(defer_save)
        if not current() or menu._shelf_closed then return end
        local function identity(item)
            return item and PlanBrowse.identity(plans[item.index])
        end
        local first=menu.item_table[menu:getFirstVisibleItemIndex()]
        local focus=focused_entry()
        if selection and selection.focus==focus and visible_row(selection.item) then focus=selection.item end
        if not visible_row(focus) then focus=nil end
        local position={page=menu.page,anchor=identity(first),focus=identity(focus)}
        state[query=='' and 'unfiltered' or 'matches']=position
        if not defer_save then context.save() end
    end
    local function restore_position()
        local position=state[query=='' and 'unfiltered' or 'matches']
        if not position then return end
        local anchor,focus
        for index,item in ipairs(menu.item_table) do
            local key=PlanBrowse.identity(plans[item.index])
            if key~=nil and key==position.anchor then anchor=index end
            if key~=nil and key==position.focus then focus=index end
        end
        local index=focus or anchor
        local page=index and menu:getPageNumber(index) or math.min(position.page,menu.page_num)
        if focus or page~=menu.page then
            menu.itemnumber=focus
            menu:onGotoPage(page)
        end
    end
    local function visible_matches(next_query,result)
        local matched=Browse.matching(items,next_query,result)
        if matched and #matched==0 then return {{text=_('No matching books.'),select_enabled=false}} end
        return matched
    end
    local function menu_title()
        return query=='' and title or T(_('%1 · %2'),title,query)
    end
    local function set_size(index,bytes)
        sizes[index]=type(bytes)=='number' and bytes or false
        items[index].mandatory=sizes[index] and require('util').getFriendlySize(sizes[index]) or _('Size unavailable')
    end
    local function redraw_items(recalculate)
        local focus=menu.getFocusItem and menu:getFocusItem()
        local position
        for index,widget in ipairs(menu.item_group or {}) do
            if widget==focus then position=index;break end
        end
        update_items(menu,position,not recalculate)
    end
    local function redraw_sizes()
        local visible_page,visible_query=menu.page,query
        Popup.redraw(menu,function()
            if not active() or menu.page~=visible_page or query~=visible_query
                or UI:getTopmostVisibleWidget()~=menu then return end
            if require('weread.ui.chapter_download_rows').update(menu,function(item) return items[item.index]==item end) then
                return
            end
            redraw_items(menu.items_max_lines)
        end)
    end
    local function cancel_work(include_actions)
        local job=host._download_library_job
        if job and (job.size_menu==menu or include_actions
            and (job.plan_search_menu==menu or job.plan_action_menu==menu)) then M.cancel(host) end
    end
    local function measure_visible()
        if not active() or menu._shelf_popup then return end
        local job=host._download_library_job
        local visible_page=menu.page
        if job and (job.size_menu~=menu or job.size_page==visible_page) then return end
        cancel_work()
        local indices={}
        for _,widget in ipairs(menu.item_group or {}) do
            local index=widget.entry and widget.entry.index
            if index and sizes[index]==nil and scoped_epub(plans[index]) then indices[#indices+1]=index end
        end
        if #indices==0 then return end
        local function visible() return active() and menu.page==visible_page end
        run(host,visible,nil,function()
            local recovery=require('weread.ui.download_recovery')
            local measured={}
            for offset,index in ipairs(indices) do
                if not visible() then return end
                measured[offset]=recovery.workspace_bytes(host,plans[index],visible) or false
            end
            return {sizes=measured}
        end,function(result)
            for offset,index in ipairs(indices) do set_size(index,result and result.sizes and result.sizes[offset]) end
            redraw_sizes()
            measure_visible()
        end,{size_menu=menu})
    end
    local function discard(index,selected)
        if not selected() then return end
        local entry=plans[index]
        if sizes[index]~=nil then
            confirm_discard(host,entry,view,menu,selected,changed,sizes[index])
            return
        end
        local function waiting() return selected() and Popup.current(menu,nil) end
        run(host,waiting,_('Checking temporary download sizes…'),function()
            return {bytes=require('weread.ui.download_recovery').workspace_bytes(host,entry,waiting)}
        end,function(result)
            set_size(index,result and result.bytes)
            confirm_discard(host,entry,view,menu,selected,changed,sizes[index])
            redraw_sizes()
        end,{cancellable=true,search=true,size_menu=menu})
    end
    for index,entry in ipairs(plans) do
        items[index]={text=plan_label(entry,saved_only),index=index}
    end
    local visible=visible_matches(query,flags)
    if not visible then host:showInfo(_('Could not search download tasks.'));return end
    menu=host:showList(menu_title(),visible,nil,{left_icon='appbar.search',on_choice=function(item)
        if not active() or not visible_row(item) or not item.index or items[item.index]~=item or menu._shelf_popup then return end
        local job=host._download_library_job
        if job and job.plan_search_menu==menu then M.cancel(host) end
        selection={item=item,focus=focused_entry()}
        local entry=plans[item.index]
        local generation=page_generation
        local function selected()
            return active() and page_generation==generation and visible_row(item)
        end
        local function update_record(record,workspace_changed)
            entry.record=record
            local measure=workspace_changed and scoped_epub(entry)
            local redraw=measure and item.mandatory~=nil
            if measure then
                cancel_work()
                sizes[item.index],item.mandatory=nil,nil
            end
            local text=plan_label(entry,saved_only)
            if text~=item.text or redraw then item.text=text;redraw_items(menu.items_max_lines) end
            if measure then UI:nextTick(measure_visible) end
        end
        show_plan_actions(host,entry,view,menu,selected,changed,reload,function(owns_task)
            discard(item.index,owns_task)
        end,update_record)
    end})
    if not menu then return end
    local closed=menu.onCloseWidget
    menu.onCloseWidget=function(widget,...)
        remember()
        if view._plan_browse_checkpoint==remember then view._plan_browse_checkpoint=nil end
        widget._shelf_closed=true
        cancel_work(true)
        Popup.close(widget)
        if view._standalone_download_queue then
            UI:nextTick(function()
                if host.shelf_view==view and not view._shelf_closed and not view._shelf_popup then view:onClose() end
            end)
        end
        if closed then return closed(widget,...) end
    end
    update_items=menu.updateItems
    local previous_page,previous_items=menu.page,menu.item_table
    menu.updateItems=function(widget,...)
        -- Rows can survive pagination and filtering. Scope actions to this
        -- visit so returning to the same page cannot revive their callbacks.
        if widget.page~=previous_page or widget.item_table~=previous_items then
            previous_page,previous_items=widget.page,widget.item_table
            page_generation=page_generation+1
            selection=nil
            cancel_work(true)
            Popup.close(widget)
        end
        update_items(widget,...)
        if not restoring then measure_visible() end
    end
    menu.onLeftButtonTap=function()
        if not active() or menu._shelf_popup then return end
        local dialog
        local function live() return active() and not menu._shelf_popup end
        local function submit(value)
            if not active() or not Popup.current(menu,dialog) then return end
            local next_query=Query.trim(value)
            if not Text.valid(next_query,1024,true) then host:showInfo(_('Search text is too long or invalid.'));return end
            Popup.close(menu)
            if next_query==query then return end
            cancel_work(true)
            local function show_matches(result)
                if not live() then return end
                local matched=visible_matches(next_query,result)
                if not matched then
                    measure_visible()
                    host:showInfo(_('Could not search download tasks.'))
                    return
                end
                remember(true)
                query=next_query
                state.query,state.matches=query,nil
                menu.title=menu_title()
                restoring=true
                menu:switchItemTable(menu.title,matched,1)
                restore_position()
                restoring=false
                remember()
                measure_visible()
            end
            if not Browse.needs_worker(books,next_query) then
                show_matches(Browse.match(books,next_query))
                return
            end
            run(host,live,_('Searching download tasks…\nTap or press a key to cancel.'),function()
                return {matches=Browse.match(books,next_query)}
            end,function(result) show_matches(result and result.matches) end,
                {cancellable=true,search=true,plan_search_menu=menu,on_cancel=measure_visible})
        end
        dialog=require('ui/widget/inputdialog'):new{
            title=_('Search download tasks'),input=query,input_type='text',buttons={{
                {text=_('Clear'),callback=function() submit('') end},
                {text=_('Search'),is_enter_default=true,callback=function() submit(dialog:getInputText()) end},
            }},
        }
        Popup.show(menu,dialog,function(widget) host:showInputDialog(widget) end)
    end
    Popup.show(view,menu,function() end)
    view._plan_browse_checkpoint=remember
    restoring=true
    restore_position()
    restoring=false
    measure_visible()
end

local function show_plans(host,plans,changed,reload,saved_only,direct)
    local view=host.shelf_view
    local standalone=direct and not view
    if not view and not standalone or view and view._shelf_popup then return end
    local page_current=Scope.capture(host,view)
    local db,settings=host.library_db,host.settings
    local account=db and db:accountKey()
    local auth=settings:get_auth_scope()
    if not account or not auth then return end
    local function current()
        return not host._weread_suspended and host.library_db==db and host.settings==settings and page_current()
            and (not standalone or view or UI:getTopmostVisibleWidget()==host.ui or UI:getTopmostVisibleWidget()==host.busy_message)
            and (not direct or require('weread.lib.official_gateway_profile').account(host)==account)
    end
    local key=PlanBrowse.key(saved_only,require('weread.lib.shelf_source').mode(settings))
    local ok,raw=pcall(db.getProfileState,db,key)
    local state=PlanBrowse.read(ok and raw,auth.epoch)
    local saved=PlanBrowse.read(ok and raw,auth.epoch)
    local function save()
        local snapshot=PlanBrowse.read(state,auth.epoch)
        if not ok or PlanBrowse.same(snapshot,saved) then return end
        local changed_state,written=pcall(db.compareProfileState,db,key,raw,snapshot)
        if changed_state and written then raw,saved=snapshot,snapshot end
    end
    local books={}
    for index,entry in ipairs(plans) do books[index]=entry.book end
    local context={view=view,state=state,current=current,save=save,books=books}
    local function live() return current() and not (view and view._shelf_popup) end
    local function ready(flags)
        if not live() then return end
        if not view then
            if type(flags)~='string' then return host:showInfo(_('Could not search download tasks.')) end
            -- Task actions, including opening a saved E-Ink chapter, use a real shelf
            -- owner. Create it only after the gesture has a queue ready to display.
            host:showDiscoveryPage('downloads',{},{
                title=_('Unfinished downloads'), cached_only=true, download_progress_prepared=true,
            })
            view=host.shelf_view
            view._standalone_download_queue=true
            context.view=view
            page_current=Scope.capture(host,view)
        end
        return render_plans(host,plans,changed,reload,saved_only,context,flags)
    end
    if not Browse.needs_worker(books,state.query) then return ready(Browse.match(books,state.query)) end
    run(host,live,_('Searching download tasks…\nTap or press a key to cancel.'),function()
        return {matches=Browse.match(books,state.query)}
    end,function(result) ready(result and result.matches) end,{cancellable=true,search=true})
end

local load
local function cancel_search(host)
    local job=host._download_library_job
    if job and job.search then M.cancel(host) end
end

local function read_progress(host,rows,current,done)
    return run(host,current,_('Loading saved reading progress…'),function()
        host:prepareShelfProgress(rows)
        local snapshots={}
        for _,row in ipairs(rows) do
            if row._shelf_progress~=nil or row._shelf_native_estimate~=nil then
                snapshots[row.bookId]={percent=row._shelf_progress,local_position=row._shelf_progress_local,
                    exact=row._shelf_progress_exact,estimate=row._shelf_native_estimate}
            end
        end
        return {snapshots=snapshots}
    end,function(result)
        if not result or type(result.snapshots)~='table' then
            host:showInfo(_('Could not open reading progress.'));return
        end
        for _,row in ipairs(rows) do
            local entry=result.snapshots[row.bookId]
            row._shelf_progress=entry and entry.percent
            row._shelf_progress_local=entry and entry.local_position
            row._shelf_progress_exact=entry and entry.exact
            row._shelf_native_estimate=entry and entry.estimate
        end
        done()
    end,{cancellable=true,delay_notice=true})
end

local function render(host, rows, plans, browse, matches, reopened_list, normalize, more_downloads, back)
    local query, key = browse.query, browse.copy_type
    local positions = Browse.positions(browse)
    local position = positions[key]
    local db = host.library_db
    local account = db and db:accountKey()
    normalize = normalize or Search.cached_fold()
    local books = Browse.order(Browse.filter(matches,key),browse.sort,normalize)
    local function redraw(next_plans,next_browse,next_matches,next_list)
        return render(host,rows,next_plans,next_browse,next_matches,next_list,normalize,more_downloads,back)
    end
    local function at(next_position)
        positions[key]=next_position
        return browse
    end
    local function reload(next_position,next_list) load(host, at(next_position), next_list, back) end
    local unfinished,saved_plans,by_revision={},{},{}
    for _,entry in ipairs(plans) do
        local list=entry.record.saved_only and saved_plans or unfinished
        list[#list+1]=entry
        if entry.kind~='eink' then by_revision[entry.record.revision]=entry end
    end
    local function plan_changed(entry,view)
        local browse_position=view:getBrowsePosition()
        local list=entry.record.saved_only and 'saved' or 'unfinished'
        if entry.kind~='eink' then
            Popup.close(view)
            reload(browse_position,list)
            return
        end
        local remaining={}
        for _,candidate in ipairs(plans) do
            if candidate~=entry then remaining[#remaining+1]=candidate end
        end
        Popup.close(view)
        redraw(remaining,at(browse_position),matches,list)
    end
    local function open_plans(saved_only)
        cancel_search(host)
        local list=saved_only and 'saved' or 'unfinished'
        show_plans(host,saved_only and saved_plans or unfinished,plan_changed,function(next_position)
            reload(next_position,list)
        end,saved_only)
    end
    local actions={}
    if #unfinished>0 then actions[#actions+1]={text=T(_('Unfinished downloads · %1'),#unfinished),callback=function()
        open_plans(false)
    end} end
    if #saved_plans>0 then actions[#actions+1]={text=T(_('Saved partial downloads · %1'),#saved_plans),callback=function()
        open_plans(true)
    end} end
    local anchor = position and position.anchor
    if position and position.book_id then
        anchor = require('weread.ui.library_view').bookIndex(books,position.book_id) or anchor
    end
    local title = key == 'all' and _('Downloaded books') or _(copy_labels[key])
    local download_view={}
    if more_downloads and (key=='all' or key=='eink' or key=='both') then
        actions[#actions+1]={text=_('Check more downloads'),callback=function()
            local view=host.shelf_view
            if not host._weread_suspended and view and view._download_view==download_view and not view._shelf_popup
                and not host._download_library_job and db==host.library_db and db:accountKey()==account then
                reload(view:getBrowsePosition())
            end
        end}
    end
    host:showDiscoveryPage('downloads', books, {
        title = query == '' and title or T(_('%1 · %2'), title, query),
        download_view = download_view,
        on_back = back and function() return back(download_view) end,
        on_tab_leave = back and function() host._download_origin_token = nil end,
        download_progress_prepared = Browse.progress_sort(browse.sort),
        rotation_anchor = anchor,
        focus_book_id = position and position.focus_book_id,
        capture_download_return = function(view)
            local snapshot = Browse.normalize(browse)
            if not account or not snapshot then return end
            local saved_positions = Browse.positions(snapshot)
            saved_positions[key] = view:getBrowsePosition()
            return function()
                if host.library_db:accountKey() == account then
                    -- Reuse the collected list for Back. Refresh still rescans local files.
                    redraw(plans,snapshot,matches)
                end
            end
        end,
        remember_position = function(next_position)
            if not account or db:accountKey()~=account then return end
            local view=host.shelf_view
            if view and view._download_view==download_view and view._plan_browse_checkpoint then
                view._plan_browse_checkpoint()
            end
            local snapshot=Browse.normalize(at(next_position))
            if not snapshot then return end
            local saved=remembered and remembered.account==account and remembered.saved
            remembered={account=account,browse=snapshot,saved=saved}
            if Browse.same(snapshot,saved) or not db.putProfileState then return end
            local ok,written=pcall(db.putProfileState,db,Browse.KEY,snapshot)
            if ok and written==true then remembered.saved=snapshot end
        end,
        actions = actions,
        empty_text = query ~= '' and _('No matching books.')
            or key ~= 'all' and _('No downloads match this filter.') or _('No downloaded books for this account.'),
        on_refresh = reload,
        on_return = function(next_position)
            local view = host.shelf_view
            local book_id = view._download_detail_book_id
            view._download_detail_book_id = nil
            if book_id and next_position.focus_book_id ~= book_id then
                next_position.book_id = book_id
                next_position.focus_book_id = nil
            end
            local current = Scope.capture(host, view)
            -- The detail close callback runs before KOReader removes its widget.
            UI:nextTick(function() if current() then reload(next_position) end end)
        end,
        on_settings = function(view, current)
            if view._shelf_popup then return end
            cancel_search(host)
            local dialog
            local buttons = {}
            for _index,choice in ipairs(Browse.copy_types) do
                buttons[#buttons+1] = {{ text = _(copy_labels[choice]),
                    checked_func = function() return choice == key end,
                    callback = function()
                        UI:nextTick(function()
                            if not current() or not Popup.current(view,dialog) then return end
                            Popup.close(view)
                            if choice ~= key then
                                at(view:getBrowsePosition())
                                browse.copy_type=choice
                                redraw(plans,browse,matches)
                            end
                        end)
                    end,
                }}
            end
            buttons[#buttons+1]={{text=T(_('Sort: %1'),_(sort_labels[browse.sort])),callback=function()
                if not current() or not Popup.current(view,dialog) then return end
                local sort_dialog,choices=nil,{}
                for _index,order in ipairs(Browse.sort_orders) do
                    choices[#choices+1]={{text=_(sort_labels[order]),
                        checked_func=function() return browse.sort==order end,
                        callback=function()
                            if not current() or not Popup.current(view,sort_dialog) then return end
                            Popup.close(view)
                            if browse.sort~=order then
                                if Browse.progress_sort(order) and not Browse.progress_sort(browse.sort) then
                                    local next_browse=Browse.normalize(browse)
                                    next_browse.sort=order
                                    Browse.positions(next_browse)[key]=nil
                                    local function ready() return current() and not view._shelf_popup end
                                    return read_progress(host,rows,ready,function() redraw(plans,next_browse,matches) end)
                                end
                                browse.sort=order
                                at(nil)
                                redraw(plans,browse,matches)
                            end
                        end}}
                end
                sort_dialog=require('ui/widget/buttondialog'):new{title=_('Sort by'),buttons=choices}
                Popup.show(view,sort_dialog)
            end}}
            buttons[#buttons+1]={{text=_('Downloaded articles'),callback=function()
                if not current() or not Popup.current(view,dialog) then return end
                Popup.close(view)
                require('weread.ui.downloaded_mp_articles').open(host,view,current)
            end}}
            buttons[#buttons+1]={{text=_('Downloaded translations'),callback=function()
                if not current() or not Popup.current(view,dialog) then return end
                Popup.close(view)
                require('weread.ui.downloaded_translations').open(host,view,current)
            end}}
            buttons[#buttons+1]={{text=_('Linked local originals'),callback=function()
                if not current() or not Popup.current(view,dialog) then return end
                Popup.close(view)
                require('weread.ui.downloaded_originals').open(host,view,current)
            end}}
            dialog = require('ui/widget/buttondialog'):new{title=_('Downloaded books'),buttons=buttons}
            Popup.show(view,dialog)
        end,
        on_search = function(view, current)
            if view._shelf_popup then return end
            cancel_search(host)
            local dialog
            local function submit(value)
                if not current() or not Popup.current(view, dialog) then return end
                local next_query = Query.trim(value)
                if #next_query > 1024 then host:showInfo(_('Search text is too long.')); return end
                Popup.close(view)
                if next_query==query then return end
                local in_scope=Scope.capture(host,view,nil,{allow_shelf_redraw=true})
                local function live()
                    local active=host.shelf_view
                    return not host._weread_suspended and in_scope()
                        and active and active._download_view==download_view and not active._shelf_popup
                end
                local function show_matches(flags)
                    if not live() then return end
                    local found=Browse.matching(rows,next_query,flags)
                    if not found then host:showInfo(_('Could not search downloaded books.'));return end
                    at(host.shelf_view:getBrowsePosition())
                    local next_browse={version=browse.version,copy_type=key,sort=browse.sort,query=next_query,
                        unfiltered=browse.unfiltered,matches={}}
                    redraw(plans,next_browse,found)
                end
                if not Browse.needs_worker(rows,next_query) then
                    show_matches(Browse.match(rows,next_query,normalize))
                    return
                end
                run(host,live,_('Searching downloaded books…\nTap or press a key to cancel.'),function()
                    return {matches=Browse.match(rows,next_query)}
                end,function(result) show_matches(result and result.matches) end,{cancellable=true,search=true})
            end
            dialog = require('ui/widget/inputdialog'):new{
                title = _('Search downloaded books'), input = query, input_type = 'text', buttons = {{
                    { text = _('Clear'), callback = function() submit('') end },
                    { text = _('Search'), is_enter_default = true, callback = function() submit(dialog:getInputText()) end },
                }},
            }
            Popup.show(view, dialog, function(widget) host:showInputDialog(widget) end)
        end,
        on_select = function(book, view, current)
            cancel_search(host)
            if only_retained(book) or key=='standard' and book._retained_epub and not book._download_standard then
                Retained.show(host,book.bookId,view,current)
            elseif book._saved_text and (key=='saved_text' or only_saved_text(book)) then
                open_saved_text(host,book,by_revision[book._saved_text_plan],view,current)
            elseif host.settings:get('shelf').tap_to_read == true then
                read_download(host,book,view,current,key)
            else show_detail(host,book) end
        end,
        on_hold = function(book, view, current)
            cancel_search(host)
            show_actions(host, book, view, current, reload, by_revision[book._saved_text_plan])
        end,
    })
    if reopened_list=='saved' and #saved_plans>0 then open_plans(true)
    elseif reopened_list=='unfinished' and #unfinished>0 then open_plans(false) end
end

function M.cancel(host)
    if host._weread_suspended then host._download_origin_token = nil end
    local job = host._download_library_job
    if not job then return end
    host._download_library_job = nil
    if job.notice then UI:unschedule(job.notice) end
    job.worker:cancel()
    if job.busy and host.busy_message == job.busy then host:closeBusy() end
end

run = function(host,current,label,task,done,options)
    M.cancel(host)
    options=options or {}
    local progress_max=options.progress_max
    local delayed=options.delay_notice or options.search or options.receive~=nil or progress_max~=nil
    local ok, worker = pcall(function()
        return require('weread.lib.memory_worker'):new{
            scheduler=UI,codec=host.client,max_bytes=4*1024*1024,fast_start=delayed or options.size_menu~=nil,
            timeout=options.timeout,
        }
    end)
    if not ok or not worker then
        if current() then done() end
        return
    end
    local job = { worker=worker,search=options.search,size_menu=options.size_menu,plan_search_menu=options.plan_search_menu,
        plan_action_menu=options.plan_action_menu,
        size_page=options.size_menu and options.size_menu.page }
    host._download_library_job = job
    local cancel=options.cancellable and function()
        if host._download_library_job~=job then return end
        M.cancel(host)
        if options.on_cancel then options.on_cancel() end
    end or nil
    local progress
    local function show_busy()
        if progress_max then
            local dialog=require('weread.ui.download_dialog'):new{
                title=label,progress_max=progress_max,buttons={{{text=_('Cancel'),callback=cancel}}},
            }
            job.busy=dialog
            host.busy_message=dialog
            dialog:show()
            if progress then dialog:reportProgress(progress,options.progress_title(progress)) end
        else
            host:showBusy(label,cancel)
            job.busy=host.busy_message
        end
    end
    if delayed then
        job.notice=function()
            if host._download_library_job~=job then return end
            if host._weread_suspended or not current() then M.cancel(host);return end
            if not host.busy_message then show_busy() end
        end
        UI:scheduleIn(.35,job.notice)
    elseif not options.size_menu then show_busy() end
    local function complete(result)
        if host._download_library_job ~= job then return end
        local live = not host._weread_suspended and current() and (not progress_max or not job.busy or host.busy_message==job.busy)
        M.cancel(host)
        if live then done(result) end
    end
    local called,started
    if options.receive then
        called,started=pcall(worker.start_stream,worker,task,options.receive,function(success)
            complete(options.finish(success))
        end)
    else
        local function report(checked)
            if host._download_library_job~=job then return end
            if host._weread_suspended or not current() or job.busy and host.busy_message~=job.busy then M.cancel(host);return end
            progress=checked
            if job.busy then job.busy:reportProgress(checked,options.progress_title(checked)) end
        end
        called,started=pcall(worker.start,worker,task,complete,progress_max and report or nil,progress_max)
    end
    if not called or not started then complete() end
end

load = function(host, browse, reopened_list, back, entering)
    local owner = host.shelf_view
    local scope = Scope.capture(host, owner, nil, {allow_shelf_redraw=entering})
    local page, books = owner and owner.page, owner and owner.books
    local shelf = entering and owner._shelf_return_position and owner._shelf_return_position()
    local shelf_scope = shelf and Scope.capture(host, host._download_origin_token, '_download_origin_token')
    local function current()
        if not entering then return scope() end
        local active = host.shelf_view
        if not active or active.page ~= page or active._shelf_closed or active._shelf_popup or host._profile_view
            or host._saved_shelf_open or host.book_metadata_context or host.book_reading_context then return false end
        if scope() and active.books == books then return true end
        -- The shelf recreates its rows when a cover arrives after the options menu closes.
        if shelf_scope and shelf_scope() and active._shelf_return_position then
            local now = active._shelf_return_position()
            return now and now.account == shelf.account and require('weread.lib.shelf_browse').same(shelf, now)
        end
        return false
    end
    local account=host.library_db and host.library_db:accountKey()
    local transfer=require('weread.lib.shelf_snapshot_transfer')
    local compression=transfer.compression()
    local receive,finish,native_decode=transfer.reader(host.client,account,compression,'downloads')
    run(host,current,_('Loading downloaded books…'),function(send)
        local rows,plans,more_downloads=collect(host,current,Browse.progress_sort(browse.sort))
        local snapshot={account=account,rows=rows,plans=plans,matches=Browse.match(rows,browse.query),more_downloads=more_downloads}
        transfer.write(host.client,snapshot,send,compression,native_decode,'downloads')
    end,function(result)
        local matches=result and type(result.rows)=='table' and type(result.plans)=='table'
            and Browse.matching(result.rows,browse.query,result.matches)
        if not matches then host:showInfo(_('Could not load downloaded books.'));return end
        if entering then host:closeWeReadUI() end
        render(host,result.rows,result.plans,browse,matches,reopened_list,nil,result.more_downloads==true,back)
    end,{cancellable=true,receive=receive,finish=finish})
end

function M.show(host)
    if host._weread_suspended then return end
    local back = require('weread.ui.download_origin').capture(host)
    if back then
        -- Keep the source usable if the disk scan fails or is cancelled.
        if host.book_metadata_context then host:cancelBookMetadata() end
        if host.book_reading_context then host:cancelBookReading() end
        if host.shelf_refreshing then host:cancelShelfRefresh() end
        host:cancelDiscoveryRequest()
        local loader = package.loaded['weread.ui.saved_shelf_open']
        if loader then loader.cancel(host) end
    else
        host:closeWeReadUI()
    end
    local db=host.library_db
    local account=db and db:accountKey()
    if account and (not remembered or remembered.account~=account) then
        local ok,value=pcall(db.getProfileState,db,Browse.KEY)
        local saved=ok and Browse.normalize(value)
        remembered={account=account,browse=saved,saved=saved}
    end
    local browse=account and remembered and Browse.normalize(remembered.browse)
    load(host,browse or Browse.new(),nil,back,back ~= nil)
end

-- A home shortcut can open the queue over the current page. Read only the
-- saved plans and the books they name; cover and EPUB inventories are unrelated.
function M.show_unfinished(host)
    if host._weread_suspended then return end
    local owner, db = host.shelf_view, host.library_db
    local account = db and db:accountKey()
    local auth = host.settings:get_auth_scope()
    local profile = require('weread.lib.official_gateway_profile')
    if not account or not auth or profile.account(host) ~= account then
        return host:showInfo(_('No unfinished downloads for this account.'))
    end
    if host._book_detail_view or host._profile_view or owner and (owner._shelf_closed or owner._shelf_popup) then return end
    if not owner and UI:getTopmostVisibleWidget() ~= host.ui then return end
    local scope = Scope.capture(host,owner,nil,{allow_shelf_redraw=true})
    local page, books = owner and owner.page, owner and owner.books
    local function current()
        local view = host.shelf_view
        if not scope() or host._saved_shelf_open or host.book_metadata_context or host.book_reading_context
            or host._profile_view or profile.account(host) ~= account then return false end
        if view then return view.page == page and view.books == books and not view._shelf_popup end
        local top = UI:getTopmostVisibleWidget()
        return top == host.ui or top == host.busy_message
    end
    local transfer = require('weread.lib.shelf_snapshot_transfer')
    local compression = transfer.compression()
    local receive,finish,decode = transfer.reader(host.client,account,compression,'downloads')
    run(host,current,_('Loading unfinished downloads…'),function(send)
        local records = plan_records(host,auth,current,true)
        if not records then
            local _,_,errno = require('libs/libkoreader-lfs').attributes(db:databasePath())
            if errno ~= 2 then return end
            records = {}
        end
        local metadata = {}
        for _,entry in ipairs(records) do
            entry.book = plan_book(host,metadata,entry.record.book_id)
        end
        transfer.write(host.client,{account=account,plans=records},send,compression,decode,'downloads')
    end,function(result)
        if not result or not result.plans then return host:showInfo(_('Could not load unfinished downloads.')) end
        if #result.plans==0 then return host:showInfo(_('No unfinished downloads for this account.')) end
        local function reload()
            local view=host.shelf_view
            if view and view._standalone_download_queue then view:onClose() end
            M.show_unfinished(host)
        end
        local function changed(_,view)
            Popup.close(view)
            reload()
        end
        show_plans(host,result.plans,changed,reload,false,true)
    end,{cancellable=true,receive=receive,finish=finish})
end

function M.clearBrowsePosition() remembered=nil end

return M
