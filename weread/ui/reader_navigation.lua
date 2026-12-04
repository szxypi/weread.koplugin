-- End-of-book navigation dialog integration.
local EndOfBookDialog = require("weread.ui.end_of_book_dialog")
local PluginUtil = require("weread.lib.plugin_util")
local ReadAccess = require("weread.lib.read_access")
local WeRead = require("weread.lib.protocol")

local _ = PluginUtil.tr

local M = {}
local function cancel_pending_note(host)
    local navigation=package.loaded['weread.ui.my_mark_navigation']
    if navigation and navigation.cancel_incoming then navigation.cancel_incoming(host) end
end

-- Dispatcher entry point used by KOReader gesture/profile actions. The quick
-- menu is a global WeRead entry point; actions that need a current WeRead book
-- explain why they are unavailable when invoked from another document.
function M:onShowWeReadQuickMenu()
    cancel_pending_note(self)
    local cached=package.loaded['weread.ui.cached_chapter_open']
    if cached then cached.cancel(self) end
    local document=self.ui and self.ui.document
    if document and self._device_epub_document~=document and require('weread.lib.native_direct_path').contains(self.settings,document.file) then
        return require('weread.ui.native_direct_navigation').start(self)
    end
    return self:showEndOfBookDialog(self:detectWeReadBook())
end

-- General gesture action works from the file manager and reader.
function M:onShowWeReadDelayedScreenshot()
    cancel_pending_note(self)
    require('weread.ui.delayed_screenshot').show(self)
    return true
end

-- Dispatcher entry point for a gesture that opens the WeRead bookshelf from
-- any document currently open in KOReader.
function M:onShowWeReadBookshelf()
    cancel_pending_note(self)
    self:openBookshelf()
    return true
end

function M:onShowWeReadDeviceLibrary()
    cancel_pending_note(self)
    require('weread.ui.device_library').show(self)
    return true
end

function M:onShowWeReadFavoriteThoughts()
    cancel_pending_note(self)
    require('weread.ui.favorite_thoughts').show(self)
    return true
end

function M:onShowWeReadReadLater()
    cancel_pending_note(self)
    require('weread.ui.read_later').show(self)
    return true
end

function M:onShowWeReadUnfinishedDownloads()
    cancel_pending_note(self)
    require('weread.ui.download_library').show_unfinished(self)
    return true
end

function M:onShowWeReadLocalBookshelf()
    cancel_pending_note(self)
    self:showWereadCollection()
    return true
end

function M:onShowWeReadReadingStatistics()
    cancel_pending_note(self)
    self:showReadStats()
    return true
end

function M:onShowWeReadSearch()
    cancel_pending_note(self)
    self:showSearch()
    return true
end

function M:openReaderChapter(book, chapter, options)
    options=options or {}
    local offline_guard=options.cached_only_current or require('weread.ui.reader_adjacent').offline_guard(self)
    local cached_only=options.cached_only or offline_guard()
    local Scope=require('weread.lib.reader_progress_context')
    local viewport=Scope.capture(self)
    local function picker_current()
        return not self._weread_suspended and (not viewport or Scope.current(self,viewport))
            and (not options.is_current or options.is_current())
    end
    local function chapter_current()
        return picker_current() and (not options.catalog_current or options.catalog_current())
    end
    local chapter_uid=chapter.chapterUid or chapter.chapterId
    local function show_downloads(reason)
        if not picker_current() then return false end
        return self:showEndOfBookDialog(book.book_id or book.bookId, nil, {
            subtitle = _(reason=='rate_limited' and 'WeRead is limiting requests. Please try again later.'
                or 'Chapter unavailable offline'),
            unavailable_chapter = tostring(chapter_uid),
            current_chapter = options.get_current_chapter and options.get_current_chapter(),
            adjacent = options.get_saved_direction and options.get_saved_direction(),
            is_current = picker_current,
        })
    end
    local tested_eink
    local function try_saved_eink(on_unavailable)
        if not chapter_current() then return false end
        if tested_eink then return false end
        tested_eink=true
        local id=ReadAccess.book_id(book.book_id or book.bookId)
        local uid=ReadAccess.book_id(chapter_uid)
        if self.client and id and uid and tostring(self:detectWeReadBook() or '')==id then
            return require('weread.ui.native_direct_reading').start(self,book,self.ui,{
                cached=true,from_reader=true,saved_chapter_uid=uid,reader_current=chapter_current,
                on_saved_unavailable=on_unavailable,
            })
        end
        return false
    end
    local function show_available(reason)
        return try_saved_eink(function() return show_downloads(reason) end) or show_downloads(reason)
    end
    return self:openChapter(book, chapter, nil, {
        cached_only = cached_only,
        cached_only_current = offline_guard,
        preserve_catalog = options.preserve_catalog,
        background = true,
        is_current = chapter_current,
        on_cache_miss = show_available,
        on_cache_invalid = show_available,
        on_network_unavailable = show_available,
        try_cached_alternative = try_saved_eink,
    })
end

function M:showSavedChapterOrder(book_id,is_current,current_uid)
    local offline=self.isNetworkLinkAvailable and not self:isNetworkLinkAvailable()
    return self:showEndOfBookDialog(book_id,nil,{
        subtitle=_(offline and 'Chapter order is unavailable offline' or 'Could not verify the saved chapter order'),
        is_current=is_current,
        current_chapter=current_uid,
    })
end

function M:startReaderAdjacent(book_id,expected,direction,current,on_unavailable)
    if not self.client or not self.getChapterFileEvidence then return false end
    return require('weread.ui.reader_adjacent').start(self,book_id,expected,direction,current,on_unavailable)
end

function M:showEndOfBookDialog(book_id, at_end, downloads, prepared)
    local reader_ui = self.ui
    local document = reader_ui and reader_ui.document
    local search = reader_ui and reader_ui.search
    local file_path = document and document.file
    if not file_path then return false end
    local local_epub = not book_id and type(file_path) == "string" and file_path:lower():match("%.epub$") ~= nil
    local device_epub = local_epub and self._device_epub_document == document
    local toc = local_epub and reader_ui.toc
    local show_local_toc = type(toc) == "table" and toc.onShowToc
    local has_local_toc = type(show_local_toc) == "function"
    local reader_session = self._reader_session_gen or 0
    -- A suspend and resume can leave the viewport unchanged.
    local progress_sync = self.progress_sync
    local sync_generation = progress_sync and progress_sync.generation
    local chapter_navigation = progress_sync and progress_sync.chapter_navigation_generation
    local search_scope = self.settings.get_auth_scope and self.settings:get_auth_scope()
    local search_epoch = self.settings:get('auth_epoch', 0)

    local book = prepared and prepared.book or book_id and ReadAccess.load_cached_book(self.settings, book_id) or nil
    local is_mp_article = WeRead.is_mp_book(book_id)
    local mp_account = is_mp_article and self.library_db and self.library_db:accountKey()
    local is_regular_weread_book = book ~= nil and not is_mp_article
    local menu_epoch = self.discovery_epoch
    local has_saved_chapters = is_regular_weread_book and (
        type(book.cached_chapters) == 'table' and next(book.cached_chapters) ~= nil
        or type(book.cached_full_book) == 'string' or type(book.cached_file) == 'string')

    local Chapters=require('weread.lib.reader_progress_chapter')
    local identity=Chapters.book_identity(book)
    local earlier_version,earlier_chapter
    if is_regular_weread_book then
        earlier_version,earlier_chapter=require('weread.lib.chapter_cache_claim').document_earlier_single(book,document,book_id)
    end
    local function reader_current()
        local scope=self.settings.get_auth_scope and self.settings:get_auth_scope()
        local same=search_scope and self.settings:auth_scope_matches(search_scope) or not search_scope and not scope
        return self.ui==reader_ui and reader_ui.document==document and document.file==file_path
            and (self._reader_session_gen or 0)==reader_session and same
            and self.settings:get('auth_epoch',0)==search_epoch
    end
    local function valid_reader()
        local ok,current=pcall(reader_current)
        return ok and current==true
    end
    local function matching_book(fresh)
        return Chapters.same_book_identity(fresh,identity)
            and tostring(fresh.book_id or fresh.bookId or '')==tostring(book_id)
    end
    local function show_book_changed()
        self:showTransientInfo(_('Chapter information changed. Open the quick menu again.'), 3)
    end
    local function read_current_book()
        if not valid_reader() then return end
        local ok, fresh = pcall(ReadAccess.load_cached_book, self.settings, book_id)
        if not valid_reader() then return end
        if ok and matching_book(fresh) then return fresh end
    end
    local function load_current_book()
        local fresh=read_current_book()
        if not fresh and valid_reader() then show_book_changed() end
        return fresh
    end
    local function show_downloaded_chapters(current_chapter, is_current)
        local function picker_current()
            return not self._weread_suspended and valid_reader() and (not is_current or is_current())
                and (not downloads or not downloads.is_current or downloads.is_current())
        end
        if not picker_current() then return end
        self:showSavedChapters(book_id, nil, {
            is_current = picker_current, load_book = read_current_book,
            on_book_changed = show_book_changed,
            is_load_current = function()
                return self.progress_sync==progress_sync and (not progress_sync
                    or progress_sync.generation==sync_generation
                        and progress_sync.chapter_navigation_generation==chapter_navigation)
            end,
            subtitle = downloads and downloads.subtitle,
            unavailable_chapter = downloads and downloads.unavailable_chapter,
            current_chapter = earlier_chapter or current_chapter or downloads and downloads.current_chapter,
            adjacent = downloads and downloads.adjacent,
            earlier_version = earlier_version,
            file = file_path,
        })
    end
    if downloads and (earlier_version or has_saved_chapters or downloads.subtitle and is_regular_weread_book) then
        show_downloaded_chapters()
        return true
    end
    local ProgressContext=require('weread.lib.reader_progress_context')
    if not prepared and not downloads and is_regular_weread_book and self.client and self.getChapterFileEvidence then
        local start_viewport=ProgressContext.capture(self)
        if start_viewport and not self._weread_suspended then
            return require('weread.ui.reader_quick_catalog').start(self,book,start_viewport,at_end,function()
                return not self._weread_suspended and valid_reader() and ProgressContext.current(self,start_viewport)
                    and self.progress_sync==progress_sync and (not progress_sync
                        or progress_sync.generation==sync_generation and progress_sync.chapter_navigation_generation==chapter_navigation)
            end,function(result)
                return self:showEndOfBookDialog(book_id,at_end,downloads,{book=book,result=result})
            end,earlier_version)
        end
    end
    local projection=prepared and prepared.result
    local chapters,current_idx,current_chapter,is_full_book,partial,proof,viewport,next_chapter,previous_chapter,tail_preview
    local saved_current_id
    if projection then
        local nearby=projection.nearby
        is_full_book,proof=projection.combined,projection.proof
        local Claims=require('weread.lib.chapter_cache_claim')
        if is_full_book then
            local matches=proof and Claims.document_matches(proof,document,book_id)
            partial=not (projection.complete and matches)
            if matches and Chapters.combined_main_flow(document) then
                tail_preview,saved_current_id=projection.tail,projection.file_uid
            else nearby=nil end
        elseif projection.file_uid and (has_saved_chapters or projection.retained) then
            if Claims.document_single(document,book_id,projection.file_uid) then saved_current_id=projection.file_uid
            elseif projection.retained then nearby=nil end
        end
        if nearby then
            local function chapter(uid) return uid and {chapterUid=uid} end
            current_idx,current_chapter=nearby.index,chapter(nearby.current)
            previous_chapter,next_chapter=chapter(nearby.previous),chapter(nearby.next)
        end
        viewport=(current_idx or is_full_book or has_saved_chapters) and ProgressContext.capture(self)
    elseif not earlier_version then
        chapters=is_regular_weread_book and self:ensureChaptersLoaded(book,true) or nil
        if chapters then
            book.chapters=chapters
            current_idx,current_chapter,is_full_book,partial,proof=self:getChapterInfoFromFile(book,file_path)
        end
        viewport=(current_idx or is_full_book or has_saved_chapters or device_epub) and ProgressContext.capture(self)
        if partial then
            current_idx=Chapters.combined_current(book,viewport,proof)
            current_chapter=current_idx and chapters[current_idx]
        end
        next_chapter=current_idx and chapters[current_idx+1]
        previous_chapter=current_idx and chapters[current_idx-1]
    end
    local has_catalog=chapters~=nil or projection and projection.has_catalog
    local downloaded_only=earlier_version~=nil or not has_catalog and has_saved_chapters
    local function search_catalog(book_record)
        local fresh=book_record or ReadAccess.load_cached_book(self.settings,book_id)
        if matching_book(fresh) then return self:ensureChaptersLoaded(fresh,true) end
    end
    local function chapter_id(ch) return ch and tostring(ch.chapterUid or ch.chapterId or '') or nil end
    local current_id,previous_id,next_id=chapter_id(current_chapter),chapter_id(previous_chapter),chapter_id(next_chapter)
    if not projection then saved_current_id=current_id end
    local expected_chapter={book=identity,book_id=tostring(book_id),file=file_path,index=current_idx,
        current=current_id,previous=previous_id,next=next_id,from_download=projection and projection.from_download,
        earlier_version=earlier_version}
    if is_full_book and current_idx then
        expected_chapter.combined_file,expected_chapter.combined_opf=proof.file_id,proof.opf_hash
        expected_chapter.from_viewport=true
    end
    local native_previous,native_next
    local native_chapters=not partial and (not is_regular_weread_book or is_full_book and not self.getChapterFileEvidence)
    if viewport and (device_epub or is_full_book and native_chapters) then
        native_previous=Chapters.native_target(viewport,-1,device_epub)
        native_next=Chapters.native_target(viewport,1,device_epub)
    end
    local expected_forward
    local forward=projection and not partial and projection.forward
    if current_idx and forward then
        expected_forward={book=identity,book_id=tostring(book_id),file=file_path,index=forward.index,
            current=forward.current,previous=forward.previous,next=forward.next,combined_file=proof.file_id,
            combined_opf=proof.opf_hash,from_download=projection.from_download,from_viewport=true,from_trailing_view=true}
    end
    local has_next=next_chapter~=nil
    if expected_forward then has_next=expected_forward.next~=nil end
    local expected_next,still_at_end=expected_forward or expected_chapter,nil
    if at_end and is_full_book and partial then
        if not projection then
            local tail=Chapters.combined_end(book,document,proof)
            if tail then
                tail_preview={index=tail,current=chapter_id(chapters[tail]),previous=chapter_id(chapters[tail-1]),
                    next=chapter_id(chapters[tail+1])}
            end
        end
        if tail_preview and tail_preview.next then
            local Context=require('weread.lib.source_context')
            local function location() return Context.location(document,reader_ui.view and reader_ui.view.view_mode) end
            local ending=location()
            if ending then
                still_at_end=function() return Context.same_location(ending,location()) end
                expected_next={book=identity,book_id=tostring(book_id),file=file_path,index=tail_preview.index,
                    current=tail_preview.current,previous=tail_preview.previous,next=tail_preview.next,
                    combined_file=proof.file_id,combined_opf=proof.opf_hash,from_download=projection and projection.from_download}
            end
        end
    end

    local function show_context_required()
        self:showTransientInfo(
            _("This action requires an open WeRead book."), 1)
    end

    local function chapter_action_current()
        return not self._weread_suspended and valid_reader()
            and self.progress_sync==progress_sync
            and (not progress_sync or progress_sync.generation==sync_generation
                and progress_sync.chapter_navigation_generation==chapter_navigation)
            and (not viewport or ProgressContext.current(self,viewport))
            and (not projection or require('weread.ui.cached_chapter_open').stamp(file_path)==projection.file_stamp)
    end
    local function show_menu_saved_chapters()
        return show_downloaded_chapters(saved_current_id,chapter_action_current)
    end
    local function move_adjacent(expected,direction,current,changed)
        if not current() then return end
        if self:startReaderAdjacent(book_id,expected,direction,current,function(status,picker_current,current_uid)
            if status=='order_unavailable' then return self:showSavedChapterOrder(book_id,picker_current,current_uid) end
            return changed()
        end) then return end
        local ok,fresh,target=pcall(Chapters.resolve,self,expected,direction)
        if current() then
            if ok and fresh and target then
                return self:openReaderChapter(fresh,target,{is_current=current,
                    get_current_chapter=function() return expected.current end})
            end
            return changed()
        end
    end
    local function open_adjacent(direction)
        if not chapter_action_current() then return end
        if device_epub and (self._device_epub_document~=document or reader_ui.toc~=toc) then return end
        local local_target=direction<0 and native_previous or direction>0 and native_next
        if local_target then
            if Chapters.native_target(viewport,direction,device_epub)==local_target then Chapters.move_native(viewport,direction) end
            return
        end
        if device_epub then return end
        local available=direction<0 and previous_chapter or direction>0 and (has_next or still_at_end)
        if available then
            local expected=direction>0 and expected_next or expected_chapter
            local function action_current()
                return chapter_action_current() and (direction<0 or not still_at_end or still_at_end())
            end
            return move_adjacent(expected,direction,action_current,show_book_changed)
        elseif has_catalog then
            self:showTransientInfo(_(direction<0 and 'You have reached the first chapter.' or 'You have reached the last chapter.'),1)
        elseif not is_regular_weread_book then
            show_context_required()
        end
    end

    -- Keep the reader quick menu in sync with the global display preference.
    -- Document-level matching may be incomplete while chapters are being
    -- prepared, but the user's show/hide choice is still authoritative here.
    local cache = self.settings:get("cache", {})
    local annotations_visible = cache.show_annotations ~= false
    local location=self._native_account_location and require('weread.lib.native_account_location')
    local account=book and self.library_db and self.library_db:accountKey()
    local Original,original,original_id
    if not book_id and self._personal_original_local_only==file_path and search_scope and valid_reader() then
        Original=require('weread.lib.personal_original')
        original,original_id,account=Original.current_reader_original(self,file_path)
    end
    local device_entry = device_epub and require('weread.lib.device_epub_recent').current_entry(self)
    local device_home = self._device_epub_document == document and {
        document = document, account = self.library_db:accountKey(), epoch = search_epoch,
    } or nil
    local close_scope = (account or device_home) and search_scope or nil
    local close_current = device_home and chapter_action_current or valid_reader
    local shelf_id=close_scope and is_regular_weread_book and ReadAccess.display_book_id(book_id)
    EndOfBookDialog.show({
        show_chapter_nav = true,
        show_previous_chapter = is_regular_weread_book or device_epub,
        show_next_chapter = not is_mp_article,
        is_mp_article = is_mp_article,
        chapter_list_downloaded = downloaded_only,
        enable_chapter_list = is_mp_article or downloaded_only or has_catalog or has_local_toc,
        enable_previous_chapter = previous_chapter ~= nil or native_previous ~= nil,
        enable_next_chapter = has_next or still_at_end ~= nil or native_next ~= nil,
        enable_book_details = book ~= nil,
        enable_sync_progress = is_regular_weread_book,
        enable_search_current = type(search) == "table" and type(search.onShowFulltextSearchInput) == "function",
        enable_search_book = is_regular_weread_book and require('weread.lib.read_access').display_book_id(tostring(book_id)) ~= nil,
        enable_search_cached = is_regular_weread_book and require('weread.lib.read_access').display_book_id(tostring(book_id)) ~= nil,
        show_claim_location = location and location.can_claim(self) or false,
        annotations_visible = annotations_visible,
        close_to_home = close_scope~=nil or device_home~=nil,
    }, {
        device_read_later = device_entry and require('weread.ui.device_epub').read_later_action(
            self,device_entry,function()
                return not self._weread_suspended and valid_reader() and self._device_epub_document==document
                    and require('ui/uimanager'):getTopmostVisibleWidget()==reader_ui
            end) or nil,
        on_local_marks = reader_ui.bookmark and require('weread.ui.reader_local_marks').action(self,reader_ui,valid_reader),
        on_saved_chapters = has_saved_chapters and not downloaded_only and show_menu_saved_chapters or nil,
        on_bookshelf = function()
            self:openBookshelf()
        end,
        on_search = function()
            self:showSearch()
        end,
        on_search_current = function()
            if self.ui == reader_ui and reader_ui.document == document and document.file == file_path and reader_ui.search == search
                and type(search) == "table" and type(search.onShowFulltextSearchInput) == "function" then
                search:onShowFulltextSearchInput()
            end
        end,
        on_search_book = function()
            local current_scope = self.settings.get_auth_scope and self.settings:get_auth_scope()
            local same_scope = search_scope and self.settings:auth_scope_matches(search_scope)
                or not search_scope and not current_scope
            if self.ui == reader_ui and reader_ui.document == document and document.file == file_path
                and (self._reader_session_gen or 0)==reader_session and same_scope
                and self.settings:get('auth_epoch',0)==search_epoch then
                local uid
                if tostring(book_id):sub(1,3)=='CB_' then
                    uid=current_chapter and tostring(current_chapter.chapterUid or current_chapter.chapterId or '') or nil
                    if not uid and not is_full_book and book.cached_full_book~=file_path
                        and type(book.cached_chapters)=='table' then
                        local mapped,count=nil,0
                        for chapter,path in pairs(book.cached_chapters) do
                            if path==file_path then mapped,count=tostring(chapter),count+1 end
                        end
                        if count==1 then uid=mapped end
                    end
                    if self.source_position and type(self.source_position.current)=='function' then
                        local ok,point=pcall(self.source_position.current,self.source_position)
                        if ok and type(point)=='table' and point.book_id==tostring(book_id) and point.chapter_uid then
                            uid=tostring(point.chapter_uid)
                        end
                    end
                end
                require('weread.ui.book_search').open(self,tostring(book_id),search_catalog,uid)
            end
        end,
        on_search_cached = function()
            local current_scope = self.settings.get_auth_scope and self.settings:get_auth_scope()
            local same_scope = search_scope and self.settings:auth_scope_matches(search_scope)
                or not search_scope and not current_scope
            if self.ui == reader_ui and reader_ui.document == document and document.file == file_path
                and (self._reader_session_gen or 0)==reader_session and same_scope
                and self.settings:get('auth_epoch',0)==search_epoch then
                require('weread.ui.cached_book_search').open(self,tostring(book_id),search_catalog,nil,nil,nil,earlier_version)
            end
        end,
        on_chapter_list = function()
            if not valid_reader() then return end
            if is_mp_article then
                if self.discovery_epoch == menu_epoch and chapter_action_current() then
                    require('weread.ui.mp_reader_saved').open(self,book_id)
                end
            elseif downloaded_only then
                show_menu_saved_chapters()
            elseif has_catalog then
                local fresh = load_current_book()
                if fresh then self:showChapterList(fresh) end
            elseif has_local_toc then
                if chapter_action_current() and reader_ui.toc == toc and toc.onShowToc == show_local_toc then
                    show_local_toc(toc)
                end
            else
                show_context_required()
            end
        end,
        on_adjacent_article = is_mp_article and function(direction)
            if self.discovery_epoch==menu_epoch and chapter_action_current()
                and mp_account==(self.library_db and self.library_db:accountKey())
                and require('ui/uimanager'):getTopmostVisibleWidget()==reader_ui then
                require('weread.ui.mp_reader_saved').move(self,book_id,direction)
            end
        end or nil,
        on_previous = function() open_adjacent(-1) end,
        on_next = function() open_adjacent(1) end,
        on_book_details = function()
            if not valid_reader() then return end
            if book then
                self:showCurrentBookDetails()
            else
                show_context_required()
            end
        end,
        on_shelf_status = shelf_id and function()
            if not self._weread_suspended and load_current_book() and self.library_db:accountKey()==account
                and ReadAccess.display_book_id(self:detectWeReadBook())==shelf_id then
                self:showShelfState(shelf_id)
            end
        end or nil,
        on_reader_progress = function()
            local function still_current()
                local current_scope = self.settings.get_auth_scope and self.settings:get_auth_scope()
                local same_scope = search_scope and self.settings:auth_scope_matches(search_scope)
                    or not search_scope and not current_scope
                if self.ui ~= reader_ui or reader_ui.document ~= document or document.file ~= file_path
                    or (self._reader_session_gen or 0) ~= reader_session or not same_scope
                    or self.settings:get('auth_epoch',0) ~= search_epoch then return false end
                if partial or projection then return chapter_action_current() end
                if current_idx then
                    if book.chapters~=chapters or chapters[current_idx]~=current_chapter
                        or chapters[current_idx-1]~=previous_chapter or chapters[current_idx+1]~=next_chapter
                        or chapter_id(current_chapter)~=current_id or chapter_id(previous_chapter)~=previous_id
                        or chapter_id(next_chapter)~=next_id then return false end
                    local index,chapter,combined=self:getChapterInfoFromFile(book,file_path)
                    if index~=current_idx or chapter~=current_chapter or combined~=is_full_book then return false end
                end
                return true
            end
            local ok,valid=pcall(still_current)
            if not ok or not valid then return end
            local function show_progress(estimate)
                local function progress_chapter(direction)
                    return function()
                        local expected=direction>0 and expected_forward or expected_chapter
                        return move_adjacent(expected,direction,still_current,function()
                            self:showInfo(_('Chapter information changed. Open the progress panel again.'))
                        end)
                    end
                end
                return require('weread.ui.reader_progress').show(self,{
                    previous_action=previous_chapter and progress_chapter(-1),next_action=has_next and progress_chapter(1),
                    saved_chapters_action=(earlier_version or has_saved_chapters and not current_idx) and show_menu_saved_chapters or nil,
                    single_chapter=earlier_version~=nil or current_idx~=nil and not is_full_book,
                    book=book,chapters=chapters,chapter_index=current_idx,chapter_uid=current_id,estimate=estimate,
                    native_chapters=native_chapters,is_current=still_current})
            end
            if projection and current_idx and not is_full_book and not earlier_version then
                local Estimate=require('weread.lib.reader_whole_estimate')
                local Open=require('weread.ui.cached_chapter_open')
                return Open.start(self,reader_ui,still_current,function()
                    local fresh=ReadAccess.load_cached_book(self.settings,book_id)
                    local catalog=matching_book(fresh) and require('weread.lib.cached_catalog_snapshot').navigation(
                        self,fresh,Open.stamp)
                    if not catalog or chapter_id(catalog[current_idx])~=current_id
                        or chapter_id(catalog[current_idx-1])~=previous_id
                        or chapter_id(catalog[current_idx+1])~=next_id then return {changed=true} end
                    return {weights=Estimate.weights(catalog,current_idx,current_id)}
                end,function(result)
                    if type(result)=='table' and result.changed then return show_book_changed() end
                    local weights=type(result)=='table' and result.weights
                    return show_progress(function(percent)
                        return Estimate.for_document_weights(document,book,current_id,weights,percent)
                    end)
                end,{max_bytes=65536,message=_('Preparing reading progress…\nTap or press a key to cancel.')})
            end
            return show_progress()
        end,
        on_reader_typography = function()
            local current_scope=self.settings.get_auth_scope and self.settings:get_auth_scope()
            local same_scope=search_scope and self.settings:auth_scope_matches(search_scope)
                or not search_scope and not current_scope
            if self.ui==reader_ui and reader_ui.document==document and document.file==file_path
                and (self._reader_session_gen or 0)==reader_session and same_scope
                and self.settings:get('auth_epoch',0)==search_epoch then
                require('weread.ui.reader_typography').show(self)
            end
        end,
        on_delayed_screenshot = function()
            self:onShowWeReadDelayedScreenshot()
        end,
        on_reader_display = function()
            local function current()
                local scope=self.settings.get_auth_scope and self.settings:get_auth_scope()
                local same=search_scope and self.settings:auth_scope_matches(search_scope) or not search_scope and not scope
                return self.ui==reader_ui and reader_ui.document==document and document.file==file_path
                    and (self._reader_session_gen or 0)==reader_session and same
                    and self.settings:get('auth_epoch',0)==search_epoch
            end
            local ok,valid=pcall(current)
            if ok and valid then require('weread.ui.reader_display').show(self,{is_current=current}) end
        end,
        on_read_stats = function()
            self:showReadStats()
        end,
        on_sync_progress = function()
            if not valid_reader() then return end
            if is_regular_weread_book then
                self:onWeReadSyncProgress()
            else
                show_context_required()
            end
        end,
        on_claim_location = function()
            if not valid_reader() then return end
            local saved=location and location.claim(self)
            self:showTransientInfo(saved and _('Local reading position saved for this account.')
                or _('Could not save this reading position.'),3)
        end,
        on_toggle_annotations = function()
            self:toggleAnnotationVisibility()
        end,
        on_close_book = function()
            if not close_current() then return end
            if original and not Original.current_reader_original(self,file_path,original_id,original) then
                self:showTransientInfo(_('The local original file is unavailable or has changed.'),3)
                return
            end
            require('weread.ui.reader_exit').close(self,reader_ui,close_scope,device_home)
        end,
    })
    return true
end

return M
