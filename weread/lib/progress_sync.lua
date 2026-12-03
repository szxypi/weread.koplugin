local PositionMapper = require("weread.lib.position_mapper")
local Crypto = require("weread.lib.crypto")
local ReaderPosition = require("weread.lib.reader_position")
local Source = require("weread.lib.position_source")
local SourceDom = require("weread.lib.source_dom")
local FileIdentity = require("weread.lib.book_file_identity")
local ProgressReadback = require("weread.lib.progress_readback")
local CloudState = require('weread.lib.native_cloud_state')
local SourceRemote = require("weread.lib.source_remote_position")
local SourceCandidate = require("weread.lib.source_upload_candidate")
local ReadAccess = require("weread.lib.read_access")
local SourceWait = require("weread.lib.progress_source_wait")
local OfflineIntent = require("weread.lib.offline_position_intent")

local logger = require("weread.lib.logger").scoped("ProgressSync")

local ProgressSync = {}
ProgressSync.__index = ProgressSync

local OPEN_DELAY_SECONDS = 0.6
local RESUME_RECHECK_SECONDS = 5 * 60
local RESUME_CHECKPOINT_RETRY_SECONDS = 15
local RESUME_CHECKPOINT_RETRIES = 2
local PULL_RETRY_DELAY_SECONDS = 15
local PULL_MAX_RETRIES = 3
local BUSY_RETRY_SECONDS = 2
local BUSY_RETRY_LIMIT = 10
local SAME_THRESHOLD_PERCENT = 2
local SOURCE_CONFLICT_THRESHOLD_PERCENT = 2

local function log(level, ...)
    if type(logger[level]) == "function" then
        logger[level](...)
    end
end

local function copy(value)
    if type(value) ~= "table" then return value end
    local result = {}
    for key, item in pairs(value) do result[key] = copy(item) end
    return result
end

local intent_fields = {
    "pending_upload_position", "pending_upload_reason", "pending_upload_account", "source_dispatch",
    "unsent_local_position", "cancelled_local_position",
}

local function same_saved_value(a,b,field)
    if a==b then return true end
    if type(a)~=type(b) then return false end
    if type(a)=='number' and (field=='fraction' or field=='chapter_fraction') then
        return require('weread.lib.book_store').same_reading_fraction(a,b)
    end
    if type(a)~='table' then return false end
    for key,value in pairs(a) do if not same_saved_value(value,b[key],key) then return false end end
    for key in pairs(b) do if a[key]==nil then return false end end
    return true
end

local function advance_intent(baseline,patch)
    if patch.pending_upload_position~=nil and patch.unsent_local_position==nil then baseline.unsent_local_position=nil end
    for _,key in ipairs(intent_fields) do
        if patch[key]~=nil then baseline[key]=patch[key]~=false and copy(patch[key]) or nil end
    end
end

function ProgressSync:capture_cloud_choice(book_id, saved)
    book_id=tostring(book_id or self.detect_book() or '')
    if book_id=='' then return end
    saved=saved or self.get_book(book_id) or {}
    local baseline={book_id=book_id,account=self:_account_key(),epoch=self.settings:get('auth_epoch',0)}
    for _,key in ipairs(intent_fields) do baseline[key]=copy(saved[key]) end
    return baseline
end

-- Also used inside BookStore's write lock, with the committed scoped state.
function ProgressSync:cloud_choice_current(baseline, saved)
    if not baseline or baseline.account~=self:_account_key() or baseline.epoch~=self.settings:get('auth_epoch',0) then return false end
    saved=saved or self.get_book(baseline.book_id) or {}
    for _,key in ipairs(intent_fields) do
        if not same_saved_value(baseline[key],saved[key]) then return false end
    end
    return true
end

function ProgressSync:_cloud_choice_guard(baseline)
    return function(state) return self:cloud_choice_current(baseline,state) end
end

local function is_mp_book(book_id)
    return tostring(book_id or ""):sub(1, 7) == "MP_WXS_"
end

local function document_path(document)
    if not document then return nil end
    return document.file
        or (type(document.getFilePath) == "function" and document:getFilePath())
end

local function cancel_offline_open(self)
    local opening=self.offline_open
    self.offline_open=nil
    if opening and opening.cancel then opening.cancel() end
end

local function cancel_resume_checkpoint(self)
    local task = self.resume_checkpoint_task
    self.resume_checkpoint_task = nil
    if task and self.scheduler.unschedule then self.scheduler:unschedule(task) end
end

function ProgressSync:new(options)
    options = options or {}
    assert(options.settings, "progress sync settings are required")
    assert(options.client, "progress sync client is required")
    assert(options.scheduler, "progress sync scheduler is required")
    assert(type(options.get_document) == "function", "get_document callback is required")
    assert(type(options.detect_book) == "function", "detect_book callback is required")
    assert(type(options.get_book) == "function", "get_book callback is required")
    assert(type(options.get_chapters) == "function", "get_chapters callback is required")
    assert(type(options.get_file_context) == "function", "get_file_context callback is required")
    assert(type(options.run_online) == "function", "run_online callback is required")
    assert(type(options.upload_position) == "function", "upload_position callback is required")
    assert(type(options.goto_fraction) == "function", "goto_fraction callback is required")
    assert(type(options.open_chapter) == "function", "open_chapter callback is required")

    local object = {
        settings = options.settings,
        client = options.client,
        scheduler = options.scheduler,
        get_document = options.get_document,
        get_footer = options.get_footer,
        get_source_position = options.get_source_position,
        get_view_mode = options.get_view_mode,
        get_viewport_height = options.get_viewport_height,
        get_navigation_xpointer = options.get_navigation_xpointer,
        on_before_navigate = options.on_before_navigate,
        detect_book = options.detect_book,
        get_book = options.get_book,
        get_chapters = options.get_chapters,
        get_offline_position_context = options.get_offline_position_context,
        prepare_offline_position = options.prepare_offline_position,
        refresh_catalog = options.refresh_catalog,
        get_file_context = options.get_file_context,
        is_retained_chapter = options.is_retained_chapter,
        is_local_resume = options.is_local_resume,
        run_online = options.run_online,
        upload_position = options.upload_position,
        dispatch_web_position = options.dispatch_web_position,
        prepare_upload = options.prepare_upload,
        freeze_close = options.freeze_close,
        prepare_closed = options.prepare_closed,
        source_dispatch = options.source_dispatch,
        recovery = options.recovery,
        make_remote_worker = options.make_remote_worker,
        apply_source_remote = options.apply_source_remote,
        confirm_position = options.confirm_position,
        goto_fraction = options.goto_fraction,
        open_chapter = options.open_chapter,
        is_online = options.is_online or function() return true end,
        on_choice = options.on_choice or function(context)
            context.keep_local()
        end,
        notify = options.notify or function() end,
        now = options.now or os.time,
        state = "idle",
        generation = 0,
        navigation_generation = 0,
        chapter_navigation_generation = 0,
        pull_retry_token = 0,
        account_generation = 0,
        dirty = false,
        verified = false,
    }
    setmetatable(object,self)
    object.interval=require('weread.lib.progress_interval'):new{sync=object,scheduler=options.scheduler,
        now=object.now,is_report_busy=options.is_report_busy,cancel_preparation=options.cancel_upload_preparation}
    return object
end

function ProgressSync:_config()
    return self.settings:get("sync", {})
end

function ProgressSync:_account_key()
    local account = self.settings:get("account", {})
    local vid = type(account) == "table" and account.user_vid
    if vid == nil or tostring(vid) == "" then return nil end
    return string.sub(Crypto.sha256_hex("weread-library:" .. tostring(vid)), 1, 20)
end

function ProgressSync:_scope()
    return {
        generation = self.generation, account_generation = self.account_generation,
        account = self:_account_key(), book_id = tostring(self.detect_book() or ""),
        path = document_path(self.get_document()),
        navigation_generation = self.navigation_generation,
    }
end

function ProgressSync:_account_current(scope)
    return scope.account_generation == self.account_generation and scope.account == self:_account_key()
end

function ProgressSync:_session_current(scope)
    return self:_account_current(scope) and scope.generation == self.generation
        and scope.book_id == tostring(self.detect_book() or "")
        and scope.path == document_path(self.get_document())
end

function ProgressSync:_cancel_pull_retry()
    local task=self.pull_retry_task
    self.pull_retry_task=nil
    if task and self.scheduler.unschedule then self.scheduler:unschedule(task) end
end

function ProgressSync:_clear_choice(close_widget)
    local choice=self.active_choice
    if not choice then return end
    self.active_choice=nil
    if self.state=='awaiting_choice' then self.state='unverified' end
    if close_widget and type(choice.close)=='function' then choice.close() end
end

function ProgressSync:_invalidate_pull()
    local job=self.pull_job
    self.pull_retry_token = self.pull_retry_token + 1
    self.reconnect_source_scope = nil
    self:_cancel_pull_retry()
    self:_clear_choice(true)
    self.pull_job, self.pulling = nil, false
    if job then
        SourceWait.cancel(self,job)
        self:cancel_remote_fetch(job)
        if job.cancel_catalog then job.cancel_catalog() end
    end
end

function ProgressSync:_abandon_upload()
    local job=self.upload_job
    self.upload_job,self.uploading=nil,false
    if job and job.cancel then
        job.cancel()
        if job.plan and job.plan.release then job.plan.release() end
    end
end

function ProgressSync:_advance_navigation()
    self.navigation_generation = self.navigation_generation + 1
    self.chapter_navigation_generation = self.chapter_navigation_generation + 1
end

-- A local source request supersedes older cloud comparisons and decisions,
-- without changing the reading session or granting upload verification.
function ProgressSync:begin_local_navigation()
    self.interval:halt()
    self:_advance_navigation()
    self:_invalidate_pull()
    self.pending_jump = nil
    if self.state == "pulling" or self.state == "awaiting_choice" or self.state == "switching_chapter" then
        self.state = self.verified and "verified" or "unverified"
    end
end

-- A different EPUB can have the same original chapter with a new spine/path.
-- Preserve the previous local intent until that source-bound jump succeeds.
function ProgressSync:begin_file_resume(options)
    local was_offline=self.offline_open and self.offline_open.was_offline or self.network_disconnected==true or not self.is_online()
    cancel_offline_open(self)
    self:_begin_source_transition('file_resume')
    local id=tostring(self.detect_book() or '')
    local baseline,reason=self:capture_local(true)
    options=type(options)=='table' and options or {}
    local preserve_only=options.partial_combined==true
        or options.allow_partial_combined==true and reason=='partial_combined_book'
    if preserve_only and not baseline and reason~='catalog_unavailable' and reason~='partial_combined_book' then return nil end
    local missing_catalog=not baseline and reason=='catalog_unavailable'
    -- A verified text anchor is usable even when this edition has no usable chapter weights.
    local missing_weights=not baseline and (reason=='catalog_empty' or reason=='current_chapter_not_found')
    -- A full-book percentage can produce a position in a neighboring chapter
    -- even when the chapter the reader actually selected has no word count.
    local combined_counts_unavailable=options.unweighted_combined==true
        or options.combined_target_uid and not PositionMapper.has_weighted_chapter(
            self.document_context and self.document_context.chapters,options.combined_target_uid)
    local local_page_usable=baseline~=nil or missing_catalog or missing_weights or reason=='partial_combined_book'
    local unweighted_combined=combined_counts_unavailable and local_page_usable
    local reuse_local_page=options.reuse_local_page==true and local_page_usable
    local retained_chapter=reason=='retained_chapter' and options.allow_retained_chapter==true
    local preserve_pending=options.preserve_pending==true
    local anchor_only=preserve_pending or retained_chapter or missing_catalog and options.preserve_missing_catalog==true
        or (missing_catalog or missing_weights) and options.preserve_unmapped_source==true
    local local_only=preserve_only or anchor_only or missing_catalog and options.allow_missing_catalog==true
        or missing_weights and options.allow_missing_weights==true or unweighted_combined or reuse_local_page
    if not baseline and not local_only then return nil end
    local saved=self.get_book(id) or {}
    local owner=saved.pending_upload_account or saved.recent_read_account
    local frame={scope=self:_scope(),baseline=copy(baseline),marker=self:_navigation_marker(),was_offline=was_offline,
        had_pending=type(saved.pending_upload_position)=='table' and owner==self:_account_key(),local_only=local_only or nil,
        auth_epoch=self.settings:get('auth_epoch',0),preserve_only=preserve_only or nil,anchor_only=anchor_only or nil,
        missing_weights=(missing_weights or unweighted_combined) or nil,unweighted_combined=unweighted_combined or nil,
        remember_partial_page=preserve_only and options.remember_partial_page==true or nil,
        reuse_local_page=reuse_local_page or nil,retained_chapter=retained_chapter or nil,
        preserve_pending=preserve_pending or nil}
    self.current_book_id,self.checkpoint_account=id,self:_account_key()
    self.local_position,self.dirty=copy(baseline),false
    self.file_resume=frame
    return frame
end

function ProgressSync:_file_resume_unchanged(frame)
    if not self:_session_current(frame.scope) then return false end
    local position=self:capture_local(true)
    return not position or (PositionMapper.same_position(position,frame.baseline)
        and self:_navigation_marker()==frame.marker)
end

function ProgressSync:_file_resume_current(frame)
    return not frame or frame==self.file_resume and frame.reuse_local_page
        and frame.auth_epoch==self.settings:get('auth_epoch',0) and self:_session_current(frame.scope)
end

function ProgressSync:finish_file_resume(frame, applied, source_position)
    if self.file_resume~=frame or not self:_session_current(frame.scope) then return false end
    if frame.preserve_pending then
        -- Opening a pending point is not a new reading decision. Keep its
        -- durable record until a subsequent page turn or explicit sync.
        frame.baseline=copy(self:capture_local(true))
        frame.marker=self:_navigation_marker()
        frame.failed=true
        self.local_position,self.dirty=copy(frame.baseline),false
        self.state='unverified'
        return true
    end
    -- Without usable chapter weights there is no safe whole-book position to checkpoint.
    -- Keep the previous local/pending records and stop automatic sync for the
    -- rest of this reader session. KOReader still owns this file's page state.
    if frame.local_only then
        self.state='unverified'
        if frame.preserve_only and not (frame.remember_partial_page and source_position)
            or frame.anchor_only or frame.unweighted_combined and source_position==nil then return true end
        if applied then
            if frame.auth_epoch~=self.settings:get('auth_epoch',0) then return false end
            local hint=require('weread.lib.unindexed_resume').make(source_position,frame.scope.book_id,
                frame.scope.account,frame.auth_epoch)
            if not hint then return false end
            self:_persist(frame.scope.book_id,{unindexed_resume=hint})
        end
        return true
    end
    if not applied then
        frame.failed=true
        if not self:_file_resume_unchanged(frame) then self.file_resume=nil end
        self.state='unverified'
        return true
    end
    self.file_resume=nil
    self.local_position=self:capture_local(true) or frame.baseline
    self.dirty=frame.had_pending
    self:checkpoint_local('file_resume')
    self.state='unverified'
    if self:_config().pull_on_open==true then
        local scope,nav=self:_scope(),self.navigation_generation
        self.scheduler:scheduleIn(0.1,function()
            if not self.file_resume and self:_session_current(scope) and self.navigation_generation==nav then
                self:_pull({manual=false,reconnect=frame.was_offline==true})
            end
        end)
    end
    return true
end

-- A read-only cloud choice must not be undone by an older queued local write.
-- Keep its durable intent until navigation succeeds, but close the report gate
-- and cancel this book's unsent task before starting the read/locate pipeline.
function ProgressSync:begin_cloud_source_navigation(baseline)
    if baseline and not self:cloud_choice_current(baseline) then return end
    baseline=baseline or self:capture_cloud_choice()
    self:_begin_source_transition('cloud_source_navigation')
    return baseline
end

function ProgressSync:begin_file_resume_departure()
    self:_begin_source_transition('file_resume_open')
end

function ProgressSync:_begin_source_transition(reason)
    self:begin_local_navigation()
    self.cb_cloud_view_target=nil
    local id=tostring(self.detect_book() or '')
    if self.upload_job and self.upload_job.book_id==id then self:_abandon_upload() end
    self:_clear_verified(reason)
    self.dirty,self.state=false,'unverified'
end

function ProgressSync:accept_cloud_source_target(position,sync_choice,checked_remote,baseline)
    if type(position)~='table' or not Source.is_coordinate_basis(position.basis) or position.upload_verified~=false
        or position.book_id~=tostring(self.detect_book() or '') then return false end
    local held=self:current_source_target()
    if not held or held.basis~=position.basis then return false end
    for _,key in ipairs({'book_id','chapter_uid','chapter_offset','file_id','book_version','raw_sha256','render_path'}) do
        if held[key]~=position[key] then return false end
    end
    if position.book_id:sub(1,3)=='CB_' then
        -- Viewing a provisional cloud target never grants upload authority or
        -- discards the user's previously captured local intent.
        local hint=require('weread.lib.unindexed_resume').make(position,position.book_id,
            self:_account_key(),self.settings:get('auth_epoch',0))
        if not hint then return false end
        self:_persist(position.book_id,{cb_cloud_view_resume=hint})
        self:_clear_verified('cloud_source_selected')
        -- The engine has moved to a provisional cloud point. Use its current
        -- local page as the movement baseline without rewriting the pending
        -- local intent; later flush/close must not treat this jump as a turn.
        local current=self:capture_local()
        if current then self.local_position=copy(current) end
        self.cb_cloud_view_target=copy(held)
        self.dirty,self.state=false,'unverified'
        return true
    end
    local selected
    if position.basis=='raw_txt_utf16' then
        local remote=require('weread.lib.source_cloud').remote(checked_remote)
        if not remote or remote.basis~=position.basis or remote.book_id~=position.book_id or remote.chapter_uid~=position.chapter_uid
            or remote.chapter_offset~=position.chapter_offset or remote.raw_sha256~=position.raw_sha256 then return false end
        local book=self.get_book(position.book_id)
        local index=type(book)=='table' and SourceCandidate.chapter_index(self.get_chapters(book),position.chapter_uid)
        if not index then return false end
        selected={book_id=remote.book_id,chapter_uid=remote.chapter_uid,chapter_idx=index,chapter_offset=remote.chapter_offset,
            percent=remote.percent,raw_percent=remote.percent,has_chapter_index=true,has_chapter_offset=true,source='web'}
    end
    self:_clear_verified('cloud_source_selected', true)
    self.dirty,self.state=false,'unverified'
    local local_position=self:capture_local()
    if not local_position then return true end
    local_position.source_position=copy(held)
    local reason=self.prepare_upload and sync_choice==true and 'cloud_source_selected' or nil
    return self:_commit_cloud_page(position.book_id,local_position,selected or self.remote_position,reason,baseline)
end

function ProgressSync:chapter_request_current(pending, scope)
    return pending ~= nil and self.pending_jump == pending and self:_account_current(pending)
        and self:_session_current(scope) and scope.navigation_generation == self.navigation_generation
end

-- ReaderUI:switchDocument destroys this plugin and creates a new one. Carry a
-- bounded, one-use intent in its after-open callback, never in settings.
function ProgressSync:chapter_handoff(path,verified_open)
    local pending = self.pending_jump
    local scope = self:_scope()
    if type(path) ~= "string" or path == "" or #path > 4096 or path:find("%z")
        or not self:chapter_request_current(pending, scope) then return nil end
    local offset, fraction = pending.chapter_offset, pending.overall_fraction
    if type(offset) ~= "number" or offset < 0 or offset ~= offset or offset >= math.huge
        or type(fraction) ~= "number" or fraction < 0 or fraction > 1 or fraction ~= fraction then return nil end
    local remote = { book_id = pending.book_id, chapter_uid = pending.chapter_uid,
        chapter_idx = tonumber(pending.remote and pending.remote.chapter_idx) or 0,
        chapter_offset = offset, has_chapter_offset = true, percent = fraction * 100 }
    local token, used = {}, false
    pending.handoff = token
    return function(reader)
        if used then return false end
        used = true
        if self.pending_jump ~= pending or pending.handoff ~= token or not self:_account_current(pending)
            or self.generation ~= scope.generation + 1 or self.navigation_generation ~= scope.navigation_generation then return false end
        pending.handoff, self.pending_jump = nil, nil
        local next_sync = reader and reader.weread and reader.weread.progress_sync
        local document = next_sync and next_sync.get_document()
        if not next_sync or next_sync == self or document ~= reader.document or document_path(document) ~= path
            or tostring(next_sync.detect_book() or "") ~= tostring(pending.book_id)
            or next_sync:_account_key() ~= pending.account or next_sync.navigation_generation ~= 0 or next_sync.pending_jump then return false end
        if verified_open and not verified_open(reader.weread) then return false end
        if FileIdentity.read_document(document, pending.book_id).version_source == "book_mismatch" then return false end
        next_sync.pending_jump = { account = pending.account, account_generation = next_sync.account_generation,
            book_id = pending.book_id, chapter_uid = pending.chapter_uid, chapter_offset = offset,
            fraction = pending.fraction, overall_fraction = fraction, chapter_fraction = pending.chapter_fraction,
            remote = remote, notify = pending.notify == true, expected_path = path, baseline = pending.baseline }
        return true
    end
end

-- Authentication changes do not change the open EPUB. Invalidate its verified
-- session explicitly, so old dialogs, tasks and chapter downloads cannot act
-- with the newly installed credentials.
function ProgressSync:on_account_changed()
    cancel_offline_open(self)
    cancel_resume_checkpoint(self)
    if self.suspended_at ~= nil then self._suspend_session_invalid = true end
    self.interval:halt()
    self.file_resume=nil
    self.cb_cloud_view_target=nil
    self.account_generation = self.account_generation + 1
    self.generation = self.generation + 1
    self:_invalidate_pull()
    self:_abandon_upload()
    self.pending_jump, self.document_context = nil, nil
    self.remote_anchor, self.source_anchor = nil, nil
    self._suspend_pending_upload = nil
    self._suspend_was_offline, self._reconnect_while_suspended = nil, nil
    self.checkpoint_account, self.network_disconnected = nil, nil
    self.lifecycle_checkpoint_pending = nil
    self.current_book_id, self.local_position, self.remote_position = nil, nil, nil
    self.verified, self.dirty, self.state = false, false, "unverified"
end

function ProgressSync:_persist(book_id, patch, expected)
    book_id = tostring(book_id or "")
    if book_id == "" or type(patch) ~= "table" then return false end
    -- A home visit and a reading checkpoint have different owners. Never let
    -- an older, shared recent-reading field claim a newly captured position.
    if type(patch.last_local_position)=='table' then
        patch=copy(patch);patch.last_local_account=self:_account_key() or ''
    end
    if type(patch.last_local_position)=='table' and patch.unindexed_resume==nil then
        local saved=self.get_book(book_id)
        if type(saved)=='table' and require('weread.lib.unindexed_resume').valid(saved.unindexed_resume,
            book_id,self:_account_key(),self.settings:get('auth_epoch',0)) then
            patch=copy(patch);patch.unindexed_resume=false
        end
    end
    if type(patch.last_local_position)=='table' and patch.cb_cloud_view_resume==nil then
        local saved=self.get_book(book_id)
        local hint=type(saved)=='table' and saved.cb_cloud_view_resume
        if require('weread.lib.unindexed_resume').valid(hint,book_id,self:_account_key(),self.settings:get('auth_epoch',0))
            and tostring(patch.last_local_position.chapter_uid or '')~=hint.chapter_uid then
            patch=copy(patch);patch.cb_cloud_view_resume=false
        end
    end
    if self.settings.patch_reading_state then
        local ok,err=self.settings:patch_reading_state(book_id,copy(patch),nil,expected)
        if not ok then error(err or 'Could not save reading state',0) end
        return true
    end
    local books = self.settings:get("books", {})
    local book = books[book_id] or { book_id = book_id }
    if expected and not expected(book) then error('reading state changed',0) end
    for key, value in pairs(patch) do
        if value == false then
            book[key] = nil
        else
            book[key] = copy(value)
        end
    end
    books[book_id] = book
    self.settings:set("books", books)
    self.settings:flush()
    return true
end

function ProgressSync:_local_fraction()
    local document = self.get_document()
    if not document then return nil end
    local footer = self.get_footer and self.get_footer()
    return ReaderPosition.fraction(document, footer, self.get_view_mode and self.get_view_mode())
end

function ProgressSync:_viewport(document)
    return ReaderPosition.snapshot(document, self.get_view_mode and self.get_view_mode(),
        self.get_viewport_height and self.get_viewport_height())
end

function ProgressSync:_navigation_marker()
    if not self.get_navigation_xpointer then return nil end
    local ok, marker = pcall(self.get_navigation_xpointer)
    if ok and type(marker) == "string" and marker ~= "" and #marker <= 4096 then return marker end
end

function ProgressSync:_retain_target(context, target)
    local document = self.get_document()
    local frame = self:_viewport(document)
    if not frame then return end
    local position = PositionMapper.local_to_remote(context.chapters, target.fraction, {
        catalog = self.document_context and self.document_context.position_catalog,
        is_full_book = context.is_full_book,
        current_chapter_uid = context.current_chapter
            and (context.current_chapter.chapterUid or context.current_chapter.chapterId),
        summary = context.book.summary or context.book.title or "",
    })
    if not position then return end
    -- Do not round-trip a known chapter offset through a floating percentage:
    -- that can lose one word, or select the next chapter at an exact boundary.
    if target.chapter and target.chapter_offset ~= nil then
        position.chapter_uid = target.chapter.chapterUid or target.chapter.chapterId or target.chapter.chapter_uid
        position.chapter_idx = tonumber(target.chapter.chapterIdx or target.chapter.chapterIndex or target.chapter.chapter_idx) or 0
        position.chapter_offset, position.chapter_fraction = target.chapter_offset, target.chapter_fraction
    end
    self.remote_anchor = { document = document, scope = self:_scope(), frame = frame,
        xpointer = frame.xpointer, navigation_marker = self:_navigation_marker(), position = position }
end

function ProgressSync:_settle_reflow(anchor, slot)
    slot = slot or "remote_anchor"
    if anchor.reflow_pending then return end
    anchor.reflow_pending = true
    local previous, samples, tick = nil, 0
    tick = function()
        if self[slot] ~= anchor then return end
        if self.suspended_at then anchor.reflow_pending = nil; return end
        local document = self.get_document()
        local frame = self:_viewport(document)
        samples = samples + 1
        if document ~= anchor.document or not self:_session_current(anchor.scope)
            or self:_navigation_marker() ~= anchor.navigation_marker then
            self[slot] = nil
        elseif not ReaderPosition.contains_anchor(document, frame, anchor.xpointer) then
            self:_unverify_target_layout(slot)
        elseif previous and ReaderPosition.same_view(previous, frame)
            and not ReaderPosition.layout_changed(previous, frame) then
            anchor.frame, anchor.reflow_pending = frame, nil
        elseif samples >= 4 then
            self:_unverify_target_layout(slot)
        else
            previous = frame
            self.scheduler:scheduleIn(0.1, tick)
            return
        end
        -- Native layout can emit several intermediate PageUpdate/PosUpdate
        -- events and restore the native position during the subsequent draw.
        -- Two stable observations become the next movement baseline.
        self:on_page_update()
    end
    self.scheduler:scheduleIn(0.1, tick)
end

function ProgressSync:_unverify_target_layout(slot)
    slot = slot or "remote_anchor"
    self[slot] = nil
    self:_clear_verified("target_layout_unverified")
    self.state = "unverified"
end

function ProgressSync:_retained_target(document, slot)
    slot = slot or "remote_anchor"
    local anchor = self[slot]
    if not anchor then return nil end
    local frame = self:_viewport(document)
    if anchor.document ~= document or not self:_session_current(anchor.scope) or not frame then
        self[slot] = nil
        return nil
    end
    if anchor.navigation_marker and self:_navigation_marker() ~= anchor.navigation_marker then
        self[slot] = nil
        return nil
    end
    if not ReaderPosition.same_view(anchor.frame, frame) then
        if not (ReaderPosition.layout_changed(anchor.frame, frame) or anchor.reflow_pending) then
            self[slot] = nil
            return nil
        end
        if not ReaderPosition.contains_anchor(document, frame, anchor.xpointer) then
            self:_unverify_target_layout(slot)
            return nil
        end
    end
    if anchor.navigation_marker and ReaderPosition.layout_changed(anchor.frame, frame) then
        self:_settle_reflow(anchor, slot)
    elseif not anchor.reflow_pending then anchor.frame = frame end
    return anchor.position
end

-- Only a target already tied to this exact EPUB may be pinned. This does not
-- interpret cloud payloads, change outer progress units, or grant upload rights.
function ProgressSync:retain_source_target(position, xpointer, metadata)
    if type(position) ~= "table" or not Source.is_coordinate_basis(position.basis) or position.upload_verified ~= false
        or type(position.chapter_offset) ~= "number" or position.chapter_offset < 0
        or position.chapter_offset % 1 ~= 0 or position.chapter_offset > Source.MAX_BYTES * 8 then return false end
    local document = self.get_document()
    local book_id = tostring(self.detect_book() or "")
    local snapshot = Source.document_metadata(document, book_id, position.chapter_uid, position.render_path)
    if not snapshot or snapshot.metadata ~= metadata then return false end
    if position.basis ~= Source.coordinate_basis(snapshot.record.format) then return false end
    for _, key in ipairs({"book_id", "chapter_uid", "file_id", "book_version", "raw_sha256", "render_path"}) do
        if position[key] ~= snapshot.record[key] then return false end
    end
    local member = SourceDom.member(document, xpointer)
    local frame = self:_viewport(document)
    if not member or member.render_path ~= position.render_path
        or not ReaderPosition.contains_anchor(document, frame, member.xpointer) then return false end
    local accepted = { retained_source_target = true, basis = position.basis, upload_verified = false }
    for _, key in ipairs({"book_id", "chapter_uid", "chapter_offset", "file_id", "book_version", "raw_sha256", "render_path"}) do
        accepted[key] = position[key]
    end
    if type(position.chapter_title) == "string" and #position.chapter_title <= 512 and not position.chapter_title:find("[%z%c]") then
        accepted.chapter_title = position.chapter_title
    end
    self.source_anchor = { document = document, scope = self:_scope(), frame = frame, xpointer = member.xpointer,
        navigation_marker = self:_navigation_marker(), position = accepted, metadata = metadata }
    self.remote_anchor = nil
    return true
end

function ProgressSync:current_source_target()
    if self.suspended_at then return nil end
    local anchor = self.source_anchor
    if anchor then
        local snapshot = Source.document_metadata(self.get_document(), anchor.position.book_id,
            anchor.position.chapter_uid, anchor.position.render_path)
        if not snapshot or snapshot.metadata ~= anchor.metadata then self.source_anchor = nil; return nil end
    end
    return copy(self:_retained_target(self.get_document(), "source_anchor"))
end

function ProgressSync:capture_local(use_offline_context)
    if self.is_retained_chapter and self.is_retained_chapter() then return nil,'retained_chapter' end
    local book_id = self.detect_book()
    if not book_id or is_mp_book(book_id) then
        return nil, "document_not_weread"
    end
    book_id = tostring(book_id)
    local document = self.get_document()
    local path = document_path(document)
    if not document or not path then return nil, "document_unavailable" end
    local cached = self.document_context
    local book
    local chapters
    local current_chapter
    local is_full_book
    if cached and cached.book_id == book_id and cached.path == path
        and (not cached.compact or use_offline_context and cached.document==document) then
        book = cached.book
        chapters = cached.chapters
        current_chapter = cached.current_chapter
        is_full_book = cached.is_full_book
    else
        book = self.get_book(book_id)
        if type(book) ~= "table" then return nil, "book_not_found" end
        local position_catalog,partial_combined
        if use_offline_context and self.get_offline_position_context then
            position_catalog,current_chapter,chapters=self.get_offline_position_context(book,document,path)
        end
        local compact=position_catalog~=nil
        if not compact then
            if chapters then book.chapters=chapters else chapters=self.get_chapters(book,true) end
            if type(chapters) ~= "table" or #chapters == 0 then return nil, "catalog_unavailable" end
            local _index
            _index, current_chapter, is_full_book,partial_combined = self.get_file_context(book, path)
            position_catalog = PositionMapper.catalog(chapters)
        end
        self.document_context = {
            book_id = book_id,
            book = compact and {title=book.title,summary=book.summary} or book,
            chapters = chapters,
            position_catalog = position_catalog,
            compact = compact,
            document = compact and document or nil,
            current_chapter = current_chapter,
            is_full_book = is_full_book == true,
            partial_combined = partial_combined == true,
            path = path,
        }
        cached = self.document_context
    end
    if cached.partial_combined then return nil,'partial_combined_book' end
    local fraction = self:_local_fraction()
    if fraction == nil then return nil, "position_unavailable" end
    local position, reason = PositionMapper.local_to_remote(
        chapters,
        fraction,
        {
            catalog = cached.position_catalog,
            is_full_book = is_full_book == true,
            current_chapter_uid = current_chapter
                and (current_chapter.chapterUid or current_chapter.chapterId),
            summary = book.summary or book.title or "",
        }
    )
    if not position then return nil, reason end
    local retained = self:_retained_target(document)
    if retained then
        local viewport_fraction = position.fraction
        for key, value in pairs(retained) do position[key] = copy(value) end
        position.viewport_fraction, position.retained_remote_target = viewport_fraction, true
    end
    -- Keep source units separate from the existing word/percent contract.
    -- The local source snapshot is read-only until wire write/readback validation.
    if self.get_source_position then position.source_position = copy(self.get_source_position()) end
    -- The source service returns only a point bound to the current native
    -- location, including ordinary page captures. Preserve its exact local
    -- point across an unchanged viewport, not only explicit source jumps.
    if position.source_position then
        position.source_view=require('weread.lib.source_view').capture(self:_viewport(document),self:_account_key(),position.source_position)
    end
    if self.prepare_upload then position.summary=nil end
    position.book_id = book_id
    position.captured_at = self.now()
    position.current_chapter_uid = current_chapter
        and (current_chapter.chapterUid or current_chapter.chapterId)
    position.is_full_book = is_full_book == true
    return position, nil, {
        book_id = book_id,
        book = book,
        chapters = chapters,
        current_chapter = current_chapter,
        is_full_book = is_full_book == true,
        path = path,
    }
end

-- Imported books use Web-only, source-bound positions and a separate timer
-- qualification. TXT, missing source and uncertain writes stay local.
local function cb_book(book_id) return type(book_id)=='string' and book_id:sub(1,3)=='CB_' end
function ProgressSync:_unsupported_book(book_id,position,manual)
    book_id=tostring(book_id)
    local active=tostring(self.detect_book() or '')==book_id
    if active then
        self.current_book_id=book_id;self.checkpoint_account=self:_account_key()
        self.interval:halt();self.verified,self.verified_at,self.verified_reason=false,nil,'progress_book_sync_unsupported'
        self.state='unverified'
    end
    local patch={verified_at=false,verified_source='progress_book_sync_unsupported',last_sync_error='progress_book_sync_unsupported'}
    if type(position)=='table' and tostring(position.book_id)==book_id then
        if active then self.local_position=copy(position) end
        if not active or not (self.file_resume and self.file_resume.reuse_local_page) then
            patch.last_local_position=position
        end
    end
    self:_persist(book_id,patch)
    if manual and active then self.notify('pull_failed',{error='progress_book_sync_unsupported'}) end
    return false
end

function ProgressSync:_mark_verified(book_id, reason, local_position, remote, resume_position, baseline)
    if cb_book(tostring(book_id)) then
        local allowed=reason=='cb_positions_match' or reason=='cb_upload_confirmed' or reason=='cb_interval_positions_match'
        local chapters=self.get_chapters(self.get_book(book_id) or {})
        if not allowed or not require('weread.lib.cb_sync_guard').expected(remote,tostring(book_id))
            or self:_compare_source(local_position,remote,chapters)~='same' then
            return self:_unsupported_book(book_id,local_position,false)
        end
    end
    local verified_at = self.now()
    local patch=baseline and self:_pending_upload_discard_patch(baseline) or {}
    patch.verified_at,patch.verified_source=verified_at,reason
    patch.last_local_position,patch.last_remote_position=resume_position or local_position,remote
    patch.last_sync_error=false
    self:_persist(book_id,patch,baseline and self:_cloud_choice_guard(baseline))
    if baseline then advance_intent(baseline,patch) end
    local frame=self.file_resume
    if frame and frame.scope.book_id==tostring(book_id) and self:_file_resume_current(frame) then
        self.file_resume=nil
    end
    self.current_book_id = tostring(book_id)
    self.checkpoint_account = self:_account_key()
    self.verified = true
    self.verified_at = verified_at
    self.verified_reason = reason
    self.local_position = copy(resume_position or local_position)
    if self.prepare_upload and local_position and local_position.source_position then self.source_local_anchor=copy(local_position.source_position) end
    self.remote_position = copy(remote)
    self.state = "verified"
    log("info", "verified:",
        "book=", tostring(book_id),
        "reason=", tostring(reason),
        "local=", tostring(local_position and local_position.percent or "-"),
        "remote=", tostring(remote and remote.percent or "-"))
    self.interval:refresh()
    return true
end

function ProgressSync:_clear_verified(reason, memory_only)
    self.interval:halt()
    self.verified = false
    self.verified_at = nil
    self.verified_reason = reason
    if self.current_book_id and not memory_only then
        local ok = pcall(self._persist, self, self.current_book_id, {
            verified_at = false,
            verified_source = reason or "cleared",
        })
        if not ok then log("warn", "could not persist progress verification reset") end
        return ok
    end
    return true
end

function ProgressSync:_sync_save_failed(scope, notice, data)
    if not self:_session_current(scope) then return end
    self:_clear_verified('local_save_failed', true)
    self.dirty, self.state = true, 'error'
    -- A protected offline resume still owns its saved page. It can retry the
    -- explicit comparison without replacing that checkpoint first.
    if not self.file_resume then self.lifecycle_checkpoint_pending = true end
    if notice then pcall(self.notify, notice, data) end
end

function ProgressSync:_fetch_remote(book_id, chapters, is_current, captured)
    local gateway_configured, web_configured, access
    if captured then
        access=captured
        gateway_configured,web_configured=access.gateway~=nil,access.web~=nil
    else
        gateway_configured,web_configured=self.settings:is_api_configured(),self.settings:is_cookie_configured()
        if self.recovery and web_configured then
            access=ReadAccess.capture(self.settings)
            if not access or not access.web then return nil,'progress_access_unavailable' end
        end
    end
    local function access_current()
        return captured~=nil or (not is_current or is_current()) and (not access or ReadAccess.matches(self.settings,access))
    end
    local gateway
    local web
    local gateway_error
    local web_error
    local web_none
    local web_conflict
    local flags={classify_auth=true,classify_temporary=true,fresh=true}
    local function normalize(value,kind)
        if not self.prepare_upload then return PositionMapper.normalize_remote(value,book_id,kind,chapters) end
        local position,reason,conflict=SourceRemote.resolve(value,book_id,chapters,kind)
        if position then position.summary=nil end
        return position,reason,conflict
    end
    if gateway_configured and not cb_book(tostring(book_id)) then
        local ok,result,kind
        if access then ok,result,kind=pcall(self.client.get_progress_snapshot,self.client,book_id,access.gateway,flags)
        else ok,result=pcall(self.client.get_progress,self.client,book_id) end
        if not access_current() then return nil,'session_changed' end
        if access and ok and not result and kind=='temporary' then
            gateway_error='progress_temporary'
        elseif ok then
            gateway, gateway_error = normalize(result,"gateway")
        else
            gateway_error = access and 'progress_unavailable' or tostring(result)
        end
    end
    if not access_current() then return nil, "session_changed" end
    if web_configured then
        local ok,result,kind
        if access then
            local fetch=cb_book(tostring(book_id)) and self.client.get_shelf_display_progress or self.client.get_progress_snapshot
            ok,result,kind=pcall(fetch,self.client,book_id,access.web,flags)
        else ok,result=pcall(self.client.get_web_progress,self.client,book_id) end
        if not access_current() then return nil,'session_changed' end
        if access and ok and not result and kind=='web_expired' then return nil,'progress_web_expired',access end
        if access and ok and not result and kind=='temporary' then
            web_error='progress_temporary'
        elseif ok then
            web, web_error, web_conflict = normalize(result,"web")
            if web_error=='progress_no_chapter' then
                web_none=cb_book(tostring(book_id)) and require('weread.lib.cb_initial_state').from(result,book_id)
                    or CloudState.from(result,book_id)
            end
        else
            web_error = access and 'progress_unavailable' or tostring(result)
        end
    end
    -- A contradictory Web zero-chapter response is not evidence that an
    -- older gateway point is current. Preserve local progress and stop.
    if web_conflict then return nil,web_error end
    -- An explicit Web no-chapter marker is an observed cloud state, not an
    -- unavailable transport. An older gateway point must not replace it.
    if web_error=='progress_no_chapter' then
        if web_none then return {book_id=book_id,source='web',no_chapter=web_none} end
        return nil,web_error
    end
    local selected = PositionMapper.choose_remote(
        web,
        gateway,
        SOURCE_CONFLICT_THRESHOLD_PERCENT
    )
    if not selected then
        if gateway_error=='progress_temporary' and web_error then return nil,web_error end
        return nil, gateway_error or web_error or "remote_unavailable"
    end
    return selected
end

function ProgressSync:cancel_remote_fetch(owner)
    if not owner then return end
    owner.remote_fetch_token,owner.recovery_marker,owner.recovery_deadline,owner.recovery_access=nil,nil,nil,nil
    local worker=owner.remote_worker
    owner.remote_worker,owner.remote_revision=nil,nil
    if worker then worker:cancel() end
    if owner.recovery_timeout and self.scheduler.unschedule then self.scheduler:unschedule(owner.recovery_timeout) end
    owner.recovery_timeout=nil
    if owner.recovery and self.recovery then self.recovery:cancel(owner.recovery) end
    owner.recovery=nil
end

function ProgressSync:_read_remote(book_id,chapters,owner,current,done)
    if not self.make_remote_worker then return done(self:_fetch_remote(book_id,chapters,current)) end
    local access=ReadAccess.capture(self.settings)
    if not access or self.settings:is_cookie_configured() and not access.web then
        return done(nil,'progress_access_unavailable')
    end
    local made,worker=pcall(self.make_remote_worker)
    if not made or not worker then return done(nil,'progress_unavailable') end
    owner.remote_worker,owner.remote_revision=worker,{revision=access.revision}
    local function receive(result)
        if owner.remote_worker~=worker or not current() then return end
        owner.remote_worker,owner.remote_revision=nil,nil
        if type(result)~='table' or result.book_id~=book_id then return done(nil,'progress_unavailable') end
        if type(result.remote)=='table' and result.remote.book_id==book_id then return done(result.remote,nil,access) end
        done(nil,type(result.reason)=='string' and result.reason or 'progress_unavailable',access)
    end
    local ok,started=pcall(worker.start,worker,function()
        -- The worker uses captured, non-persisting access and returns no credentials.
        local remote,reason=self:_fetch_remote(book_id,chapters,nil,access)
        return {book_id=book_id,remote=remote,reason=reason}
    end,receive)
    if not ok or not started then receive() end
end

function ProgressSync:_recovery_marker()
    -- PageUpdate reaches listeners before ReaderRolling refreshes its cached
    -- xpointer. Read the live engine so that a page turn cancels immediately.
    local document=self.get_document()
    if document and type(document.getXPointer)=='function' then
        local ok,marker=pcall(document.getXPointer,document)
        if ok and type(marker)=='string' and marker~='' and #marker<=4096 then return marker end
        return nil
    end
    return self:_navigation_marker()
end

function ProgressSync:_remote_result_failed(owner)
    if self.pull_job==owner then
        SourceWait.cancel(self,owner)
        self.pull_job,self.pulling=nil,false
    end
    if not self:_session_current(owner.scope) then return end
    self:_clear_verified('progress_result_failed',true)
    self.state='error'
    self.notify('local_checkpoint_failed')
end

-- A preflight may recover its Web read once, then reread both progress sources.
-- This path never renews or repeats an already-dispatched position write.
function ProgressSync:fetch_remote_checked(book_id,chapters,owner,is_current,callback)
    local token={};owner.remote_fetch_token=token
    local function current()
        if owner.remote_fetch_token~=token then return false end
        local valid=is_current() and self.is_online()
            and (not owner.recovery_deadline or self.now()<=owner.recovery_deadline)
            and (not owner.remote_revision or ReadAccess.matches(self.settings,owner.remote_revision))
            and (not owner.recovery_access or ReadAccess.matches(self.settings,owner.recovery_access))
            and (not owner.recovery_marker or owner.recovery_marker==self:_recovery_marker())
        if not valid then
            self:cancel_remote_fetch(owner)
            if self.pull_job==owner then self.pull_job,self.pulling,self.state=nil,false,'unverified' end
            if self.interval.cycle==owner then self.interval:halt();self:_clear_verified('progress_recovery_cancelled') end
        end
        return valid
    end
    local function finish(remote,reason,access)
        if not current() then return end
        self:cancel_remote_fetch(owner)
        if pcall(callback,remote,reason,access and access.revision) then return end
        self:_remote_result_failed(owner)
    end
    local read
    local function read_completed(recovered,remote,reason,access)
        if not current() then return end
        if reason~='progress_web_expired' then finish(remote,reason,access);return end
        if recovered or not self.recovery then finish(nil,'progress_authentication_unavailable');return end
        owner.recovery_marker=self:_recovery_marker()
        if not owner.recovery_marker then finish(nil,'progress_authentication_unavailable');return end
        self:checkpoint_for_lifecycle('progress_recovery')
        if not current() then return end
        local deadline=self.now()+35
        owner.recovery_deadline=deadline
        owner.recovery_timeout=function()
            if not current() then return end
            if self.now()<deadline then self.scheduler:scheduleIn(deadline-self.now(),owner.recovery_timeout);return end
            finish(nil,'progress_authentication_unavailable')
        end
        self.scheduler:scheduleIn(35,owner.recovery_timeout)
        local started,handle=self.recovery:start(book_id,access,current,function(fresh)
            if not current() then return end
            if not fresh then finish(nil,'progress_authentication_unavailable');return end
            owner.recovery=nil
            owner.recovery_access=fresh
            if owner.recovery_timeout and self.scheduler.unschedule then self.scheduler:unschedule(owner.recovery_timeout) end
            owner.recovery_timeout=nil
            local resumed=self.run_online('progress_pull_recovered',function() if current() then read(true) end end,
                {silent_offline=true,link_only=self.make_remote_worker~=nil})
            if not resumed and current() then finish(nil,'progress_unavailable') end
        end)
        if owner.remote_fetch_token==token then
            if started then owner.recovery=handle else finish(nil,'progress_authentication_unavailable') end
        end
    end
    read=function(recovered)
        if not current() then return end
        self:_read_remote(book_id,chapters,owner,current,function(remote,reason,access)
            read_completed(recovered,remote,reason,access)
        end)
    end
    read(false)
end

function ProgressSync:_pending_upload_discard_patch(baseline)
    local patch={}
    local dispatch=baseline.source_dispatch
    if self.source_dispatch and dispatch and (type(dispatch)~='table'
        or dispatch.account==nil or dispatch.account==baseline.account) then patch.source_dispatch=false end
    -- A shared recent-read marker cannot authorize deleting an unowned legacy position.
    local owner=baseline.pending_upload_account
    if baseline.pending_upload_position and owner and owner==baseline.account then
        patch.pending_upload_position,patch.pending_upload_reason,patch.pending_upload_account=false,false,false
    end
    return patch
end

function ProgressSync:_discard_pending_upload(baseline)
    local patch=self:_pending_upload_discard_patch(baseline)
    if next(patch) then return pcall(self._persist,self,baseline.book_id,patch,self:_cloud_choice_guard(baseline)) end
    return true
end

function ProgressSync:reject_cloud_page(position)
    self:begin_local_navigation()
    self:_clear_verified('cloud_intent_changed',true)
    self.dirty,self.state=false,'unverified'
    position=position or self:capture_local(true)
    if position then
        self.local_position=copy(position)
        self.rejected_cloud_page={scope=self:_scope(),position=copy(position)}
    end
end

-- Retiring the old intent and saving the selected page must publish together.
function ProgressSync:_commit_cloud_page(book_id, position, remote, reason, baseline)
    if not position or position.book_id~=book_id then return false,'jump_failed' end
    local saved,err
    self.dirty=false
    if not baseline or baseline.book_id~=book_id then
        err='reading state changed'
    elseif reason then
        saved,err=pcall(self._mark_verified,self,book_id,reason,position,remote,nil,baseline)
    else
        local patch=self:_pending_upload_discard_patch(baseline)
        patch.last_local_position=position
        patch.verified_at,patch.verified_source=false,'cloud_source_selected'
        saved,err=pcall(self._persist,self,book_id,patch,self:_cloud_choice_guard(baseline))
        if saved and err then advance_intent(baseline,patch) end
    end
    self.local_position=copy(position)
    if saved and err then
        self.rejected_cloud_page=nil
        return true
    end
    -- The engine already jumped. A flush of the same page must not be treated
    -- as a new local upload intent and overwrite the previous pending one.
    self:reject_cloud_page(position)
    if err=='reading state changed' then
        return false,'cloud_intent_changed'
    end
    self:_sync_save_failed(self:_scope())
    self.dirty=false
    return false,'cloud_position_save_failed'
end

function ProgressSync:_finish_remote_jump(context, target, remote, reason, notify, baseline)
    self:_retain_target(context,target)
    local committed=self:capture_local()
    local ok,error_reason=self:_commit_cloud_page(context.book_id,committed,remote,reason,baseline)
    if not ok then return false,error_reason end
    if notify then self.notify('remote_applied',{position=remote}) end
    local scope=self:_scope()
    self.scheduler:scheduleIn(0.15,function()
        if not self:_session_current(scope) or scope.navigation_generation~=self.navigation_generation or self.dirty then return end
        local position=self:capture_local()
        if position then
            local function expected(state)
                return self:cloud_choice_current(baseline,state) and same_saved_value(committed,state.last_local_position)
            end
            local saved,err=pcall(self._persist,self,context.book_id,{last_local_position=position},expected)
            if saved then self.local_position=position
            elseif err=='reading state changed' then self:reject_cloud_page(position)
            else
                self:_sync_save_failed(scope,notify and 'local_checkpoint_failed')
            end
        end
    end)
    return true
end

function ProgressSync:_apply_remote(remote, context, options)
    options = options or {}
    if cb_book(context.book_id) then
        if options.cb_explicit_sync~=true or tostring(self.detect_book() or '')~=context.book_id then
            local point=self:capture_local()
            if point and point.book_id==context.book_id then point=self:checkpoint_local('unsupported_cloud_jump') end
            self:_unsupported_book(context.book_id,point,false)
            return false,'source_book_sync_unsupported'
        end
    end
    local baseline=options.baseline or self:capture_cloud_choice(context.book_id)
    if not baseline or baseline.book_id~=context.book_id or not self:cloud_choice_current(baseline) then
        self:_clear_verified('cloud_intent_changed',true)
        return false,'local_intent_changed'
    end
    -- Park the latest movement before revoking writes. A rejected target or
    -- failed engine navigation or chapter download must not lose this checkpoint.
    local scope=self:_scope()
    local checked,checkpoint_err=pcall(self.checkpoint_local,self,'cloud_navigation',nil,baseline)
    if not checked then
        if checkpoint_err=='reading state changed' then
            self:_clear_verified('cloud_intent_changed',true)
            return false,'local_intent_changed'
        end
        self:_sync_save_failed(scope)
        return false,'local_checkpoint_failed'
    end
    if self.upload_job and self.upload_job.book_id == context.book_id then
        self:_abandon_upload()
    end
    if not self:_clear_verified('cloud_navigation') then
        self:_sync_save_failed(scope)
        return false,'local_checkpoint_failed'
    end
    self.dirty = false
    if self.apply_source_remote then
        options.baseline=baseline
        return self.apply_source_remote(copy(remote),options)
    end
    if cb_book(context.book_id) then return false,'source_position_unavailable' end
    local target, reason = PositionMapper.remote_to_local(
        context.chapters,
        remote,
        {
            is_full_book = context.is_full_book,
            current_chapter_uid = context.current_chapter
                and (context.current_chapter.chapterUid
                    or context.current_chapter.chapterId),
        }
    )
    if not target then return false, reason end
    if self.on_before_navigate then
        local ready = pcall(self.on_before_navigate)
        if not ready then return false, "jump_failed" end
    end

    self.remote_anchor, self.source_anchor = nil, nil

    if target.requires_chapter_open then
        self:_clear_verified("switching_chapter")
        self.dirty = false
        self.pending_jump = {
            account = self:_account_key(), account_generation = self.account_generation,
            book_id = context.book_id,
            chapter_uid = target.chapter
                and (target.chapter.chapterUid or target.chapter.chapterId),
            fraction = target.fraction,
            overall_fraction = target.overall_fraction,
            chapter_offset = target.chapter_offset,
            chapter_fraction = target.chapter_fraction,
            remote = copy(remote),
            notify = options.manual == true,
            baseline = baseline,
        }
        self.state = "switching_chapter"
        local open_ok, opened, open_error = pcall(
            self.open_chapter, context.book, target.chapter)
        if not open_ok or opened == false then
            self.pending_jump = nil
            self.state = "error"
            return false, (open_ok and open_error or opened)
                or "target_chapter_unavailable"
        end
        return true
    end
    local ok, err = self.goto_fraction(target.fraction)
    if not ok then return false, err or "jump_failed" end
    return self:_finish_remote_jump(context,target,remote,'remote_selected',options.manual,baseline)
end

function ProgressSync:_upload_snapshot(position, reason, show_result, close_token, interval_cycle, initial_remote, local_resume,
    cancelled_choice)
    if not show_result and self.is_local_resume and self.is_local_resume() then return false end
    if self.file_resume and self.file_resume.local_only and not local_resume then return false end
    if self.offline_time_transfer then return false end
    if type(position) ~= "table" then return false end
    local book_id = tostring(position.book_id or self.current_book_id or "")
    if book_id == "" then return false end
    if local_resume and (not self:_file_resume_current(local_resume) or local_resume.scope.book_id~=book_id
        or not show_result or close_token or interval_cycle
        or reason~='explicit_local_choice' and reason~='explicit_first_sync') then return false end
    local pending_dispatch = self.source_dispatch and self.source_dispatch:pending(book_id)
    if pending_dispatch and (reason~='explicit_local_choice' or not show_result
        or close_token or interval_cycle or initial_remote) then return false end
    local cb_first=cb_book(book_id) and initial_remote
        and require('weread.lib.cb_initial_state').expected_remote(initial_remote,book_id)~=nil
    if initial_remote and (reason~='explicit_first_sync' or not show_result or close_token or interval_cycle or not self.prepare_upload
        or initial_remote.source~='web' or initial_remote.book_id~=book_id
        or not cb_first and not CloudState.none(initial_remote.no_chapter)
        or initial_remote.no_chapter.book_id~=book_id) then return false end
    initial_remote=copy(initial_remote)
    position = copy(position)
    local scope = self:_scope()
    scope.book_id = book_id
    if not scope.account then return false end
    local session_active = self:_session_current(scope)
    if pending_dispatch and not session_active then return false end
    local start_live = session_active and (self:capture_local() or self.local_position or position) or nil
    local start_view = start_live and self:_viewport(self.get_document()) or nil
    local intent_patch={
        last_local_position = position,
        pending_upload_position = position,
        pending_upload_reason = pending_dispatch and 'upload_readback_unconfirmed' or reason or "unspecified",
        pending_upload_account = scope.account,
    }
    local baseline
    if OfflineIntent.supports_book(book_id) and self.settings.patch_reading_state then
        local saved=self.get_book(book_id) or {}
        baseline=self:capture_cloud_choice(book_id,saved)
        local cancelled,awaiting_source=OfflineIntent.cancelled(saved,book_id,position)
        if awaiting_source then return false end
        if cancelled then
            if not show_result or cancelled.id~=cancelled_choice
                or reason~='explicit_local_choice' and not initial_remote then
                return false
            end
            intent_patch.cancelled_local_position=false
        end
    end
    -- This save precedes source preparation, the separated Web worker,
    -- legacy inline sends, and the native TXT dispatch. It retires the local
    -- unsent proof before any of them can put a request on the wire.
    local intent_saved,err=pcall(self._persist,self,book_id,intent_patch,baseline and self:_cloud_choice_guard(baseline))
    if not intent_saved then
        if err=='reading state changed' then
            self:_clear_verified('cloud_intent_changed',true)
            if show_result and self:_session_current(scope) then self.notify('jump_failed',{error='local_intent_changed'}) end
            return false
        end
        self:_sync_save_failed(scope, show_result and 'local_checkpoint_failed')
        return false
    end
    if local_resume then self.file_resume=nil end
    local cb_manual=cb_book(book_id) and reason=='explicit_local_choice' and show_result==true
        and not close_token and not interval_cycle and not initial_remote and self.source_dispatch
        and require('weread.lib.cb_sync_guard').expected(self.remote_position,book_id)
    local cb_auto=cb_book(book_id) and reason=='interval' and interval_cycle and not close_token and not initial_remote
        and self.verified and self.source_dispatch and self.interval:current(interval_cycle)
        and require('weread.lib.cb_sync_guard').same(self.remote_position,interval_cycle.baseline,book_id)
    local cb_close=cb_book(book_id) and reason=='document_close' and close_token and not interval_cycle and not initial_remote
        and self.verified and self.source_dispatch and self.prepare_closed
        and require('weread.lib.cb_sync_guard').expected(self.remote_position,book_id)
    cb_first=cb_first and self.source_dispatch~=nil
    local cb_authorized=cb_first or cb_manual or cb_auto or cb_close
    if cb_book(book_id) and not cb_authorized then
        self:_unsupported_book(book_id,position,false)
        if show_result and self:_session_current(scope) then self.notify('upload_failed',{error='source_book_sync_unsupported'}) end
        return false
    end
    -- Capture the latest location even while an older immutable snapshot is
    -- waiting on the time reporter. Its eventual acknowledgement may only
    -- remove that older snapshot, never this new one.
    if self.uploading then return false end
    if not self.is_online() then
        self.state = "offline"
        if show_result then self.notify("offline", {}) end
        return false
    end
    -- An explicit replacement can retire the older uncertain dispatch only
    -- once the new local intent is durable and the upload can proceed.
    if pending_dispatch and not self.source_dispatch:resolve(book_id) then
        self:_sync_save_failed(scope, 'local_checkpoint_failed')
        return false
    end
    self.uploading = true
    if self:_session_current(scope) then self.state = "uploading" end
    local job = { scope = scope, book_id = book_id, interval_cycle=interval_cycle }
    self.upload_job = job
    local function current()
        if self.upload_job ~= job then return false end
        if self:_account_current(scope) and (not interval_cycle or self.interval:current(interval_cycle)) then return true end
        if not job.cancel and job.plan and job.plan.release then job.plan.release() end
        self:_abandon_upload()
        return false
    end
    local function page_moved(live)
        if not live then return false end
        if start_live and not (job.plan and ProgressReadback.same_intent(live,start_live)
            or not job.plan and ProgressReadback.same_wire_position(live,start_live)) then return true end
        if not start_view then return false end
        local document=self.get_document()
        local view=self:_viewport(document)
        if not view or ReaderPosition.same_view(start_view,view) then return false end
        -- Pages can round to the same server position. Repagination alone is
        -- not movement when the original anchor remains visible.
        return not ReaderPosition.layout_changed(start_view,view)
            or start_view.xpointer and not ReaderPosition.contains_anchor(document,view,start_view.xpointer)
    end
    local attempts = 0
    local attempt, finish
    finish = function(ok, accepted, outcome)
        if not current() then return end
        if ok and not accepted and type(outcome) == "table"
            and outcome.error_kind == "busy"
            and attempts < BUSY_RETRY_LIMIT then
            self.scheduler:scheduleIn(BUSY_RETRY_SECONDS, attempt)
            return
        end
        if ok and not accepted and type(outcome) == "table" and outcome.acknowledged == true
            and outcome.error_kind == "confirmation_pending" and outcome.confirmation
            and type(self.confirm_position) == "function" and (job.confirmation_polls or 0) < 2 then
            local receipt = outcome.confirmation
            job.confirmation_polls = (job.confirmation_polls or 0) + 1
            self.scheduler:scheduleIn(1, function()
                if not current() then return end
                local started = self.run_online("progress_confirmation", function()
                    if not current() then return end
                    finish(pcall(self.confirm_position, receipt))
                end, { silent_offline = true })
                if not started and current() then finish(true, false, { error_kind = "unconfirmed" }) end
            end)
            return
        end
        self.upload_job, self.uploading = nil, false
        local defer_dispatch=(cb_first or job.background_web) and job.dispatch and not (type(outcome)=='table'
            and outcome.enter_attempted==false and outcome.report_attempted==false)
        local owned=not job.dispatch or defer_dispatch and self.source_dispatch:owns(job.dispatch)
            or not defer_dispatch and self.source_dispatch:finish(job.dispatch,type(outcome)=='table' and outcome or nil)
        if job.plan and job.plan.release then job.plan.release() end
        if not owned then
            if self:_session_current(scope) then self.verified,self.dirty,self.state=false,true,'unverified' end
            if interval_cycle then self.interval:finish(interval_cycle) else self.interval:refresh() end
            return
        end
        local confirmed = ok and accepted and type(outcome) == "table" and outcome.position_confirmed == true
            and (outcome.acknowledged == true or job.plan and job.plan.transport=='native_position'
                and outcome.read_only_confirmation==true and outcome.report_attempted==false)
            and (not initial_remote or outcome.acknowledged==true and job.plan
                and (outcome.report_attempted==true and job.plan.transport=='native_position'
                    or cb_first and outcome.enter_attempted==true and outcome.report_attempted==false
                        and job.plan.transport=='cb_web_initial'))
        if confirmed then
            local book = self.get_book(book_id) or {}
            local clear_pending = book.pending_upload_account == scope.account
                and ProgressReadback.same_intent(book.pending_upload_position, position)
            local active = self:_session_current(scope)
            local live = active and (self:capture_local() or self.local_position) or nil
            local unchanged = active and (job.plan and ProgressReadback.same_intent(live, position)
                or not job.plan and ProgressReadback.same_wire_position(live, position))
            local moved = page_moved(live)
            local uploaded=copy(job.plan and job.plan.position or position)
            if job.plan then
                uploaded.summary=nil
                uploaded.source_position=copy(position.source_position)
                uploaded.wire_basis=job.plan.basis
            end
            local patch = {
                last_uploaded_position = uploaded,
                last_upload_at = self.now(),
                last_sync_error = false,
                last_remote_position = outcome.remote,
            }
            if job.plan and type(patch.last_remote_position)=='table' then
                patch.last_remote_position=copy(patch.last_remote_position);patch.last_remote_position.summary=nil
            end
            if clear_pending then
                patch.pending_upload_position, patch.pending_upload_reason, patch.pending_upload_account = false, false, false
            end
            if moved then
                -- Commit the acknowledgement and the page reached during the
                -- request together, without deleting another pending intent.
                patch.last_local_position = live
                if clear_pending or not book.pending_upload_position and not book.pending_upload_reason
                    and not book.pending_upload_account then
                    patch.pending_upload_position = live
                    patch.pending_upload_reason = 'movement_during_upload'
                    patch.pending_upload_account = scope.account
                end
            end
            if initial_remote then
                patch.verified_at,patch.verified_source=self.now(),'first_sync_confirmed'
            end
            if job.plan and (job.plan.transport=='native_position' or cb_first or job.background_web) then
                local saved=pcall(self._persist,self,book_id,patch)
                if not saved then
                    -- Keep the native verified receipt: the sender accepts it
                    -- only when this callback returns normally. Do not write
                    -- another reading-state patch while storage is failing.
                    self:_sync_save_failed(scope, cb_first and 'upload_initial_save_failed' or 'upload_local_save_failed',
                        {acknowledged=outcome.acknowledged==true})
                    if cb_first or job.background_web then return end
                    error('native_position/local_save_failed',0)
                end
            else self:_persist(book_id, patch) end
            if active then
                if initial_remote then
                    self.verified,self.verified_at,self.verified_reason=true,patch.verified_at,'first_sync_confirmed'
                    self.source_local_anchor=copy(position.source_position)
                end
                self.dirty = moved or not unchanged or not clear_pending
                if moved then self.local_position = copy(live) end
                self.last_uploaded_position = copy(position)
                if type(patch.last_remote_position)=='table' then self.remote_position=copy(patch.last_remote_position) end
                if cb_authorized then
                    if cb_first or job.background_web then
                        local marked=pcall(self._mark_verified,self,book_id,'cb_upload_confirmed',position,self.remote_position,
                            (moved or not unchanged) and live or nil)
                        if not marked or not self.verified then
                            self:_sync_save_failed(scope, show_result
                                and (cb_first and 'upload_initial_save_failed' or 'upload_local_save_failed') or nil,
                                {acknowledged=true})
                            return
                        end
                    else self:_mark_verified(book_id,'cb_upload_confirmed',position,self.remote_position,
                        (moved or not unchanged) and live or nil) end
                    if (moved or not unchanged) and live then
                        -- A reader may turn the page while the request is in
                        -- flight. The confirmed anchor is old, but the local
                        -- resume point must remain the newer one.
                        self.local_position=copy(live)
                    end
                end
                if not self.pulling and self.state ~= "awaiting_choice" then
                    self.state = self.verified and "verified" or "unverified"
                end
            end
            if defer_dispatch and not self.source_dispatch:finish(job.dispatch,outcome) then
                self.verified,self.dirty,self.state=false,true,'unverified'
                self.interval:halt()
                if show_result and active then self.notify('upload_failed',{error='upload_readback_unconfirmed'}) end
                return
            end
            log("info", "upload accepted:",
                "book=", book_id,
                "percent=", tostring(position.percent),
                "reason=", tostring(reason))
            if show_result and active then
                self.notify("upload_success", { position = position })
            end
            if interval_cycle and self.interval.cycle==interval_cycle then self.interval:finish(interval_cycle)
            else self.interval:refresh() end
            return
        end
        local error_message = ok and type(outcome) == "table"
            and outcome.error or outcome
        local active = self:_session_current(scope)
        local unconfirmed = accepted or type(outcome) == "table"
            and (outcome.error_kind == "unconfirmed" or outcome.error_kind == "confirmation_pending")
        if unconfirmed then error_message = "upload_readback_unconfirmed" end
        if active then
            if unconfirmed then self:_clear_verified("upload_readback_unconfirmed")
            elseif error_message=='source_authentication_unavailable' or error_message=='source_native_authentication_unavailable'
                or error_message=='source_remote_changed' then self:_clear_verified(error_message) end
            self.state = "error"
        end
        local patch = { last_sync_error = tostring(error_message or "upload_failed") }
        local saved = self.get_book(book_id) or {}
        if unconfirmed and saved.pending_upload_account == scope.account and saved.pending_upload_position then
            patch.pending_upload_reason = "upload_readback_unconfirmed"
            if active and job.background_web then
                local live=self:capture_local(true)
                if page_moved(live) then
                    patch.last_local_position=live
                    if ProgressReadback.same_intent(saved.pending_upload_position,position) then
                        patch.pending_upload_position=live
                    end
                    self.local_position,self.dirty=copy(live),true
                end
            end
        end
        self:_persist(book_id, patch)
        log("warn", "upload failed:", tostring(error_message))
        if (show_result or interval_cycle and (unconfirmed or error_message=='source_authentication_unavailable'
            or error_message=='source_native_authentication_unavailable' or error_message=='source_remote_changed')) and active then
            self.notify(unconfirmed and "upload_unconfirmed" or "upload_failed", {
                error = tostring(error_message or "upload_failed"),
            })
        end
        if interval_cycle then self.interval:finish(interval_cycle) else self.interval:refresh() end
    end
    attempt = function()
        if not current() then return end
        if self.prepare_upload and not close_token and (not self:_session_current(scope) or scope.navigation_generation~=self.navigation_generation) then
            self.upload_job,self.uploading=nil,false;return
        end
        if self.prepare_upload and not job.plan then
            if job.preparing then return end
            job.preparing=true
            local function prepared(plan,error_reason)
                if not current() then
                    if plan and plan.release then plan.release() end
                    return
                end
                job.preparing=false
                if type(plan)~='table' or close_token and plan.detached~=true
                    or type(plan.is_current)~='function' or not plan.is_current() then
                    if plan and plan.release then plan.release() end
                    finish(true,false,{error=error_reason or 'source_position_changed',
                        error_kind=error_reason=='upload_readback_unconfirmed' and 'unconfirmed' or 'position'});return
                end
                if not position.source_position and plan.source_position then
                    local saved=self.get_book(book_id) or {}
                    local own=ProgressReadback.same_intent(saved.pending_upload_position,position)
                    position.source_position=copy(plan.source_position)
                    if own and not pcall(self._persist,self,book_id,{pending_upload_position=position,last_local_position=position}) then
                        self.upload_job,self.uploading=nil,false
                        if plan.release then plan.release() end
                        self:_sync_save_failed(scope, show_result and 'local_checkpoint_failed')
                        return
                    end
                    -- A source point can become available while this same
                    -- viewport is being prepared. Bind it to the starting
                    -- snapshot only when both the original intent and the
                    -- complete account-bound viewport are still unchanged.
                    if own and start_live and not start_live.source_position and self:_session_current(scope)
                        and scope.navigation_generation==self.navigation_generation
                        and ProgressReadback.same_wire_position(start_live,position) then
                        local view=require('weread.lib.source_view')
                        local proof=view.capture(start_view,scope.account,plan.source_position)
                        if proof and view.matches(proof,self:_viewport(self.get_document()),scope.account,plan.source_position) then
                            start_live.source_position=copy(plan.source_position)
                        end
                    end
                end
                if initial_remote and plan.transport~=(cb_first and 'cb_web_initial' or 'native_position') then
                    if plan.release then plan.release() end
                    finish(true,false,{error='source_position_changed',error_kind='position'});return
                end
                if plan.transport=='native_position' then
                    if plan.basis~='raw_txt_utf16' or type(plan.dispatch)~='function' then
                        if plan.release then plan.release() end
                        finish(true,false,{error='source_position_changed',error_kind='position'});return
                    end
                elseif self.source_dispatch then
                    plan.before_send=function()
                        if not current() or not plan.is_current() then return false end
                        if job.dispatch then return self.source_dispatch:owns(job.dispatch) end
                        job.dispatch=self.source_dispatch:begin(book_id,plan.position,plan.source_position,'position')
                        return job.dispatch~=nil
                    end
                end
                job.plan=plan;attempt()
            end
            if close_token and self.prepare_closed then self.prepare_closed(close_token,copy(position),prepared)
            else
                local intent=copy(position);intent.native_position_only=true
                if cb_authorized then intent.cb_guarded_sync=true end
                local saved=self.get_book(book_id) or {}
                intent.expected_remote=copy(initial_remote or self.remote_position or saved.last_remote_position)
                if initial_remote then intent.initialize_cloud=true end
                self.prepare_upload(intent,prepared)
            end
            return
        end
        if job.plan and not job.plan.is_current() then
            finish(true,false,{error='source_position_changed',error_kind='position'});return
        end
        attempts = attempts + 1
        if job.plan and job.plan.transport=='native_position' then
            local ok,started,reason_=pcall(job.plan.dispatch,finish)
            if not ok or not started then finish(true,false,{error=reason_ or 'source_position_changed',error_kind='position'}) end
            return
        end
        if self.dispatch_web_position and job.plan and job.plan.before_send
            and (cb_authorized or not cb_book(book_id) and job.plan.basis=='filtered_xhtml_utf16' and not job.plan.transport) then
            job.background_web=true
            local function live()
                return current() and self.is_online() and (close_token or self:_session_current(scope)
                    and scope.navigation_generation==self.navigation_generation)
            end
            local function finish_web(ok, accepted, outcome)
                job.cancel, job.check_view = nil, nil
                if not pcall(finish, ok, accepted, outcome) then
                    self:_sync_save_failed(scope, 'local_checkpoint_failed')
                end
            end
            local called,cancel,check_view=pcall(self.dispatch_web_position,book_id,copy(job.plan.position),job.plan,live,
                function() return self.source_dispatch:owns(job.dispatch) end, finish_web)
            if not called then finish_web(true,false,{error_kind='unconfirmed'})
            elseif self.upload_job==job then job.cancel,job.check_view=cancel,check_view end
            return
        end
        finish(pcall(self.upload_position, book_id, copy(job.plan and job.plan.position or position), 0, job.plan))
    end
    local started = self.run_online("progress_upload", attempt,
        {silent_offline=interval_cycle~=nil,link_only=self.dispatch_web_position~=nil})
    if not started and self.upload_job == job then
        self.upload_job, self.uploading = nil, false
        self.state = "offline"
    end
    return started == true
end

function ProgressSync:_keep_local(local_position, remote, options)
    options = options or {}
    if options.local_resume and self.prepare_upload and not local_position.source_position then
        self.state='unverified'
        if options.manual then self.notify('local_unavailable',{error='source_position_unavailable'}) end
        return
    end
    if self.prepare_upload then
        local chapters=self.get_chapters(self.get_book(local_position.book_id) or {})
        self.dirty=self:_compare_source(local_position,remote,chapters)~='same'
    else self.dirty = not PositionMapper.same_position(local_position, remote) end
    local scope=self:_scope()
    if not pcall(self._mark_verified, self,
        local_position.book_id,
        "local_selected",
        local_position,
        remote
    ) then
        self:_sync_save_failed(scope, (options.manual or options.reason=='explicit_local_choice') and 'local_checkpoint_failed')
        return
    end
    if options.upload_now then
        self:_upload_snapshot(local_position, options.reason, true,nil,nil,nil,nil,options.cancelled_choice)
    elseif options.manual then
        self.notify("local_kept", { position = local_position })
    end
end

function ProgressSync:_compare_source(local_position,remote,chapters)
    local source=type(local_position)=='table' and local_position.source_position
    if type(source)~='table' or not Source.is_coordinate_basis(source.basis) or source.upload_verified~=false
        or source.book_id~=local_position.book_id or type(source.chapter_offset)~='number'
        or source.chapter_offset%1~=0 or source.chapter_offset<0 or source.chapter_offset>2147483647
        or type(remote)~='table' or remote.book_id~=local_position.book_id or not remote.has_chapter_offset
        or not remote.has_chapter_index then return nil end
    if source.basis=='raw_txt_utf16' and remote.source~='web' and remote.source~='native' then return nil end
    local local_uid,remote_uid=tostring(source.chapter_uid),tostring(remote.chapter_uid)
    local local_index,local_chapter=SourceCandidate.chapter_index(chapters,local_uid)
    if local_index==nil then return nil end
    local remote_index,remote_chapter=local_index,local_chapter
    if local_uid~=remote_uid then remote_index,remote_chapter=SourceCandidate.chapter_index(chapters,remote_uid) end
    if remote_index==nil or remote_index~=remote.chapter_idx then return nil end
    local comparison
    if local_index~=remote_index then comparison=remote_index>local_index and 'remote_ahead' or 'local_ahead'
    elseif local_uid~=remote_uid then return nil
    elseif source.chapter_offset==remote.chapter_offset then comparison='same'
    else comparison=remote.chapter_offset>source.chapter_offset and 'remote_ahead' or 'local_ahead' end
    return comparison,local_chapter.title,remote_chapter.title
end

local function add_choice_chapters(context,chapters)
    local position,remote=context.local_position,context.remote_position
    local source=position.source_position
    -- In a combined EPUB, the chapter estimated from whole-book pagination
    -- may differ from the chapter containing the current text.
    local uid=position.current_chapter_uid
    if type(source)=='table' and source.book_id==position.book_id and Source.is_coordinate_basis(source.basis)
        and source.upload_verified==false then uid=source.chapter_uid end
    if uid then
        local _,chapter=SourceCandidate.chapter_index(chapters,tostring(uid))
        context.local_chapter_title=chapter and chapter.title
    end
    if remote.book_id==position.book_id and remote.chapter_uid then
        local index,chapter=SourceCandidate.chapter_index(chapters,tostring(remote.chapter_uid))
        if chapter and (not remote.has_chapter_index or remote.chapter_idx==index) then
            context.remote_chapter_title=chapter.title
        end
    end
end

function ProgressSync:_offer_choice(context,options,view_current,chapters)
    if chapters and not context.source_order then add_choice_chapters(context,chapters) end
    self:_clear_choice(true)
    local scope,choice=self:_scope(),{}
    self.active_choice=choice
    self.state='awaiting_choice'
    context.dismiss=function()
        if self.active_choice==choice then self:_clear_choice() end
    end
    local function guarded(action)
        return function()
            if self.active_choice~=choice then return end
            self:_clear_choice()
            if self:_session_current(scope) and scope.navigation_generation==self.navigation_generation
                and self:_file_resume_current(options.local_resume) and (not view_current or view_current()) then
                return action()
            end
        end
    end
    for _,key in ipairs({'initialize','keep_local','use_remote'}) do
        if context[key] then context[key]=guarded(context[key]) end
    end
    choice.close=self.on_choice(context)
end

-- An absent cloud chapter offers one explicit first write; cancel/open/timer
-- never select a chapter or grant automatic synchronization authority.
function ProgressSync:_resolve_initial(local_position,remote,context,options)
    self.local_position,self.remote_position=copy(local_position),copy(remote)
    self.state='unverified'
    if not options.manual then return end
    local source=local_position.source_position
    local cb_initial=cb_book(context.book_id) and require('weread.lib.cb_initial_state').expected_remote(remote,context.book_id)
    if cb_initial and self.source_dispatch and self.source_dispatch:pending(context.book_id) then
        self.notify('upload_unconfirmed',{error='upload_readback_unconfirmed'});return
    end
    if not self.prepare_upload or type(source)~='table'
        or cb_initial and (not Source.is_coordinate_basis(source.basis) or not self.source_dispatch)
        or not cb_initial and source.basis~='raw_txt_utf16' then
        self.notify('pull_failed',{error='progress_no_chapter'});return
    end
    local cancelled=OfflineIntent.cancelled(self.get_book(context.book_id) or {},context.book_id,local_position)
    local document,marker=self.get_document(),self:_recovery_marker()
    self:_offer_choice({book_title=context.book.title or context.book_id,local_position=copy(local_position),
        remote_position=copy(remote),initialize_cloud=true,
        initialize=function()
            local latest,reason=self:_capture_comparison_page(options.local_resume)
            if not latest or not ProgressReadback.same_intent(latest,local_position) then
                self.state='unverified';self.notify('local_unavailable',{error=reason or 'source_position_unavailable'});return
            end
            self:_upload_snapshot(latest,'explicit_first_sync',true,nil,nil,remote,options.local_resume,
                cancelled and cancelled.id)
        end,
        keep_local=function()
            self.state='unverified';self.notify('local_kept',{position=local_position})
        end},options,function() return document==self.get_document() and marker==self:_recovery_marker() end)
end

-- Imported books use a separate Web position comparison. It never grants
-- authority for the periodic reading-time reporter.
function ProgressSync:_resolve_cb(local_position,remote,context,options)
    if not self.prepare_upload or not self.source_dispatch
        or not require('weread.lib.cb_sync_guard').expected(remote,context.book_id) then
        return self:_unsupported_book(context.book_id,local_position,options.manual)
    end
    self.local_position,self.remote_position=copy(local_position),copy(remote)
    local saved=self.get_book(context.book_id) or {}
    local baseline=self:capture_cloud_choice(context.book_id,saved)
    local cancelled=OfflineIntent.cancelled(saved,context.book_id,local_position)
    local unconfirmed=self.source_dispatch:pending(context.book_id)
    local account=self:_account_key()
    local local_pending=account~=nil and saved.pending_upload_account==account and saved.pending_upload_position~=nil
    local pending=unconfirmed or local_pending
    local comparison,local_title,remote_title=self:_compare_source(local_position,remote,context.chapters)
    if comparison=='same' and not pending and not remote.conflict and not options.force_choice then
        self.dirty=false;self:_mark_verified(context.book_id,'cb_positions_match',local_position,remote)
        if options.manual then self.notify('already_synced',{position=local_position}) end
        return
    end
    -- A reconnect may offer a saved offline position, but it cannot turn an
    -- unconfirmed dispatch into a fresh send or act for a different account.
    local reconnect_choice=options.reconnect==true and local_pending and not unconfirmed and not cancelled
        and saved.pending_upload_reason~='upload_readback_unconfirmed'
    if not options.manual and not reconnect_choice then self.state='unverified';return end
    self:_offer_choice({book_title=context.book.title or context.book_id,local_position=copy(local_position),
        remote_position=copy(remote),source_conflict=remote.conflict==true,
        source_order=comparison,local_chapter_title=local_title,remote_chapter_title=remote_title,
        use_remote=function()
            local ok,reason=self:_apply_remote(remote,context,{manual=true,cb_explicit_sync=true,baseline=baseline})
            if not ok then self.state='error';self.notify('jump_failed',{error=reason}) end
        end,
        keep_local=function()
            local latest,reason=self:_capture_comparison_page(options.local_resume)
            if not latest or not ProgressReadback.same_intent(latest,local_position) then
                self.state='unverified';self.notify('local_unavailable',{error=reason or 'source_position_unavailable'});return
            end
            self:_upload_snapshot(latest,'explicit_local_choice',true,nil,nil,nil,options.local_resume,
                cancelled and cancelled.id)
        end},options,nil,context.chapters)
end

function ProgressSync:_resolve(local_position, remote, context, options)
    options = options or {}
    if cb_book(context.book_id) then return self:_resolve_cb(local_position,remote,context,options) end
    self.local_position = copy(local_position)
    self.remote_position = copy(remote)
    local comparison = PositionMapper.compare(
        local_position,
        remote,
        SAME_THRESHOLD_PERCENT
    )
    local saved = self.get_book(context.book_id) or {}
    local baseline=self:capture_cloud_choice(context.book_id,saved)
    local cancelled=OfflineIntent.cancelled(saved,context.book_id,local_position)
    local uncertain = saved.pending_upload_reason == "upload_readback_unconfirmed"
        and saved.pending_upload_account == self:_account_key() and saved.pending_upload_position ~= nil
    uncertain = uncertain or self.source_dispatch and self.source_dispatch:pending(context.book_id)
    local needs_choice = uncertain and not ProgressReadback.matches_normalized(local_position, remote)
    local source_comparison,local_title,remote_title
    if self.prepare_upload then
        source_comparison,local_title,remote_title=self:_compare_source(local_position,remote,context.chapters)
        comparison=source_comparison or 'different'
        needs_choice=not source_comparison or uncertain and source_comparison~='same'
    end

    if comparison == "same" and not remote.conflict and not needs_choice then
        self.dirty = false
        self:_mark_verified(
            context.book_id,
            "positions_match",
            local_position,
            remote, nil, baseline
        )
        if options.manual then
            self.notify("already_synced", { position = local_position })
        end
        return
    end

    local ask = self:_config().ask_on_conflict ~= false
    if remote.conflict or ask or needs_choice or options.force_choice or options.manual and cancelled then
        self:_offer_choice({
            book_title = context.book.title or context.book_id,
            local_position = copy(local_position),
            remote_position = copy(remote),
            source_conflict = remote.conflict == true,
            source_order = source_comparison,
            local_chapter_title = local_title,
            remote_chapter_title = remote_title,
            use_remote = function()
                local ok, reason = self:_apply_remote(
                    remote, context, { manual = options.manual, baseline = baseline })
                if not ok then
                    self.state = "error"
                    self.notify("jump_failed", { error = reason })
                end
            end,
            keep_local = function()
                local latest, reason = self:_capture_comparison_page(options.local_resume)
                if not latest then
                    self.notify("local_unavailable", { error = reason })
                    return
                end
                self:_keep_local(latest, remote, {
                    manual = options.manual,
                    upload_now = true,
                    reason = "explicit_local_choice",
                    local_resume = options.local_resume,
                    cancelled_choice = cancelled and cancelled.id,
                })
            end,
        },options,nil,context.chapters)
        return
    end

    if comparison == "remote_ahead" then
        local ok, reason = self:_apply_remote(
            remote, context, { manual = options.manual, baseline = baseline })
        if not ok then
            self.state = "error"
            self.notify("jump_failed", { error = reason })
        end
    else
        self:_keep_local(local_position, remote, {
            manual = options.manual,
            upload_now = options.manual == true,
            reason = "manual_sync",
            local_resume = options.local_resume,
        })
    end
end

function ProgressSync:_schedule_pull_retry(options, retry_token, service_retry)
    local attempt = (options.retry or 0) + 1
    if attempt > PULL_MAX_RETRIES then
        log("warn", "pull retries exhausted:",
            "book=", tostring(self.current_book_id))
        return false
    end
    local scope = self:_scope()
    local task
    task=function()
        if self.pull_retry_task~=task then return end
        self.pull_retry_task=nil
        if not self:_session_current(scope) then return end
        if retry_token ~= self.pull_retry_token then return end
        if self.verified or self.pulling then return end
        if self.state == "awaiting_choice" then return end
        if service_retry and (not self.is_online() or not self:_config().pull_on_open or not self:_has_pending_reconnect(scope)) then return end
        self:_pull({
            manual = false,
            reconnect = options.reconnect == true,
            resume = options.resume == true,
            force_choice = service_retry or options.force_choice == true,
            retry = attempt,
            retry_token = retry_token,
        })
    end
    self:_cancel_pull_retry()
    self.pull_retry_task=task
    self.scheduler:scheduleIn(PULL_RETRY_DELAY_SECONDS,task)
    log("info", "pull retry scheduled:",
        "book=", tostring(self.current_book_id),
        "attempt=", tostring(attempt),
        "delay=", tostring(PULL_RETRY_DELAY_SECONDS))
    return true
end

function ProgressSync:_capture_file_resume_position(frame)
    self.document_context=nil
    local position,reason,context=self:capture_local()
    local missing_catalog=reason=='catalog_unavailable' or reason=='catalog_empty' or reason=='current_chapter_not_found'
    if frame.unweighted_combined then
        local source=position and position.source_position
        if not position and missing_catalog and self.get_source_position then source=self.get_source_position() end
        local bound=source and source.book_id==frame.scope.book_id
        local weighted=bound and PositionMapper.has_weighted_chapter(context and context.chapters,source.chapter_uid)
        if not position or not weighted or tostring(position.chapter_uid)~=source.chapter_uid then
            return nil,'combined_chapter_unweighted',nil,bound and (missing_catalog or position~=nil and not weighted)
        end
    elseif not position then return nil,missing_catalog and 'catalog_unavailable' or reason,nil,missing_catalog end
    return position,nil,context
end

function ProgressSync:_capture_comparison_page(resume,offline)
    if resume then return self:_capture_file_resume_position(resume) end
    local position,reason,context=self:capture_local(offline)
    return position,reason,context,reason=='catalog_unavailable'
end

function ProgressSync:_has_pending_reconnect(scope)
    local saved=scope.account and self.get_book(scope.book_id)
    return saved and saved.pending_upload_account==scope.account and type(saved.pending_upload_position)=='table'
end

function ProgressSync:_pull(options)
    options = options or {}
    if not options.manual and self.is_local_resume and self.is_local_resume() then return false end
    local resume=options.local_resume
    if resume and (not options.manual or not self:_file_resume_current(resume)) then return false end
    if self.is_retained_chapter and self.is_retained_chapter() then
        if options.manual then self.notify('local_unavailable',{error='retained_chapter'}) end
        return false
    end
    if self.file_resume and self.file_resume.local_only and not resume then
        if options.manual then self.notify('local_unavailable',{error=self.file_resume.preserve_only and 'partial_combined_book' or 'catalog_unavailable'}) end
        return false
    end
    if self.pulling then return false end
    if self.lifecycle_checkpoint_pending and not self:checkpoint_for_lifecycle("local_save_retry") then
        if options.manual then self.notify("local_checkpoint_failed") end
        return false
    end
    local retry_token = options.retry_token
    if retry_token == nil then
        self.reconnect_source_scope=nil
        self:_cancel_pull_retry()
        self:_clear_choice(true)
        self:_advance_navigation()
        self.pull_retry_token = self.pull_retry_token + 1
        retry_token = self.pull_retry_token
        local book_id = tostring(self.detect_book() or "")
        if self.upload_job and self.upload_job.book_id == book_id then
            self:_abandon_upload()
        end
        -- A new comparison replaces the previous decision, including when the
        -- server returns malformed/foreign data. Keep the local checkpoint.
        if not self:_clear_verified("progress_recheck") then
            self.state = "unverified"
            if options.manual then self.notify("local_checkpoint_failed") end
            return false
        end
    elseif retry_token ~= self.pull_retry_token then
        return false
    end
    local online=self.is_online()
    local local_position,reason,context,catalog_missing=self:_capture_comparison_page(resume,not online)
    if not local_position then
        if not (options.manual == true and catalog_missing
            and type(self.refresh_catalog) == "function") then
            if options.manual then
                self.notify("local_unavailable", { error = reason })
            end
            return false
        end
    end
    if local_position and cb_book(local_position.book_id) and (not self.prepare_upload or not self.source_dispatch) then
        return self:_unsupported_book(local_position.book_id,local_position,options.manual)
    end
    if local_position and cb_book(local_position.book_id) and not self.settings:is_cookie_configured() then
        if options.manual then self.notify('authentication_required',{}) end;return false
    end
    if not self.settings:is_api_configured()
        and not self.settings:is_cookie_configured() then
        if options.manual then self.notify("authentication_required", {}) end
        return false
    end
    if not online then
        self.state = "offline"
        if options.manual then
            self.notify("offline", {})
        else
            self:_schedule_pull_retry(options, retry_token)
        end
        return false
    end

    local scope = self:_scope()
    local job = { scope = scope }
    self.pull_job = job
    local function current()
        if self.pull_job ~= job then return false end
        if self:_file_resume_current(resume) and self:_session_current(scope)
            and scope.navigation_generation == self.navigation_generation then return true end
        self:_invalidate_pull()
        return false
    end
    self.pulling = true
    self.state = "pulling"
    local function unavailable(why,quiet)
        if not current() then return end
        self.pull_job,self.pulling=nil,false
        if options.reconnect and not options.manual and why=='source_position_unavailable'
            and self:_has_pending_reconnect(scope) then
            self.reconnect_source_scope=scope
            self.state='unverified'
            self.notify('reconnect_source_unavailable')
            return
        end
        self.state=quiet and 'unverified' or 'error'
        if not quiet then
            self:_persist(context.book_id,{last_sync_error=why})
            if options.manual then self.notify('local_unavailable',{error=why}) end
        end
    end
    local function with_source(proceed,wait_paused)
        if options.reconnect and self.prepare_upload and self.get_source_position
            and self.source_state=='unavailable' and not self.get_source_position() and self:_has_pending_reconnect(scope) then
            unavailable('source_position_unavailable');return
        end
        if not SourceWait.start(self,job,current,proceed,unavailable,wait_paused) then proceed() end
    end
    local function compare_remote(remote,access_revision)
        if not current() then return end
        if not self.is_online() or access_revision and not ReadAccess.matches(self.settings,{revision=access_revision}) then
            unavailable(nil,true);return
        end
        self.pull_job,self.pulling=nil,false
        -- A reader can move or reflow while the remote read is in flight.
        -- Only compare against the newly prepared position of the live page.
        local_position,reason,context=self:_capture_comparison_page(resume)
        if not local_position then
            self.state = "unsafe"
            if options.manual then self.notify("local_unavailable", { error = reason }) end
            return
        end
        local patch={
            last_remote_position = remote,
            last_pull_at = self.now(),
            last_sync_error = false,
        }
        if options.reconnect and not resume and scope.account and self.checkpoint_account==scope.account
            and self.current_book_id==context.book_id then
            -- Save the page the comparison will show, including any movement
            -- during the remote read. Dismissing the choice keeps this intent.
            local ok,saved=pcall(self._checkpoint_position,self,local_position,'network_connected',nil,nil,patch)
            if not ok or not saved then self:_sync_save_failed(scope,'local_checkpoint_failed');return end
        else
            patch.last_local_position=not resume and local_position or nil
            self:_persist(context.book_id,patch)
        end
        if CloudState.none(remote.no_chapter) or require('weread.lib.cb_initial_state').none(remote.no_chapter) then
            self:_resolve_initial(local_position,remote,context,options)
        else self:_resolve(local_position, remote, context, options) end
    end
    local function compare()
        with_source(function()
            if not current() then return end
            self:fetch_remote_checked(context.book_id,context.chapters,job,current,function(remote,pull_error,access_revision)
                if not current() then return end
                if remote then
                    with_source(function()
                        if not pcall(compare_remote,remote,access_revision) then self:_remote_result_failed(job) end
                    end)
                    return
                end
                self.pull_job,self.pulling=nil,false
                local service_retry=options.reconnect and not options.manual and pull_error=='progress_temporary'
                    and self:_has_pending_reconnect(scope)
                if service_retry then
                    self.state='unverified'
                    if self:_schedule_pull_retry(options,retry_token,true) then return end
                end
                self.state = pull_error=='progress_no_chapter' and 'unverified' or 'error'
                self:_persist(context.book_id, {
                    last_pull_at = self.now(),
                    last_sync_error = tostring(pull_error),
                })
                if options.manual or service_retry or pull_error=='progress_authentication_unavailable' then
                    self.notify("pull_failed", { error = tostring(pull_error) })
                end
            end)
        end,options.resume==true)
    end
    local started = self.run_online("progress_pull", function()
        if not current() then return end
        if local_position then compare();return end
        local waiting=true
        local function catalog_done(refreshed,why,cancelled)
            if not waiting or not current() then return end
            waiting=false
            job.cancel_catalog=nil
            local connected=not cancelled and self.is_online()
            if refreshed and connected then
                self.document_context=nil
                local_position,reason,context=self:_capture_comparison_page(resume)
                if local_position then compare();return end
            end
            self.pull_job,self.pulling=nil,false
            if cancelled then
                self.state='unverified'
            elseif not connected then
                self.state='offline';self.notify('offline',{})
            else
                self.state='error';self.notify('local_unavailable',{error=why or reason})
            end
        end
        local ok,cancel=pcall(self.refresh_catalog,scope.book_id,current,catalog_done)
        if waiting and self.pull_job==job then
            if ok and type(cancel)=='function' then job.cancel_catalog=cancel
            else catalog_done(false,'catalog_unavailable') end
        end
    end, { silent_offline = true, link_only = local_position==nil or self.make_remote_worker~=nil })
    if not started and self.pull_job == job then
        SourceWait.cancel(self,job)
        self.pull_job, self.pulling = nil, false
        self.state = "offline"
        if options.manual then
            self.notify("offline", {})
        else
            self:_schedule_pull_retry(options, retry_token)
        end
    end
    return started == true
end

function ProgressSync:_apply_pending_jump(book_id)
    local pending = self.pending_jump
    if pending and not self:_account_current(pending) then self.pending_jump = nil return false end
    if not pending or tostring(pending.book_id) ~= tostring(book_id) then
        return false
    end
    if not self:cloud_choice_current(pending.baseline) then
        self:reject_cloud_page()
        self.state='error'
        self.notify('jump_failed',{error='local_intent_changed'})
        return true
    end
    local _, _reason, context = self:capture_local()
    if not context or (pending.expected_path and context.path ~= pending.expected_path) then
        return false
    end
    local target = PositionMapper.remote_to_local(context.chapters, pending.remote, {
        is_full_book = context.is_full_book, current_chapter_uid = context.current_chapter
            and (context.current_chapter.chapterUid or context.current_chapter.chapterId),
    })
    if not target or target.requires_chapter_open then return false end
    self.pending_jump = nil
    if self.on_before_navigate then
        local ready = pcall(self.on_before_navigate)
        if not ready then self.state = "error"; self.notify("jump_failed", {}); return true end
    end
    local ok, err = self.goto_fraction(target.fraction)
    if not ok then
        self.state = "error"
        self.notify("jump_failed", { error = err })
        return true
    end
    local saved,reason=self:_finish_remote_jump(context,target,pending.remote,'remote_chapter_applied',pending.notify,pending.baseline)
    if not saved then
        self.state='error'
        self.notify('jump_failed',{error=reason})
    end
    return true
end

function ProgressSync:cancel_pending_jump(reason,keep_local_movement)
    if not self.pending_jump then return false end
    self.pending_jump = nil
    if not keep_local_movement then self.dirty=false end
    if not keep_local_movement or self.state=='switching_chapter' then self.state="unverified" end
    self:_clear_verified(tostring(reason or "pending_jump_cancelled"),keep_local_movement)
    return true
end

function ProgressSync:on_reader_ready()
    cancel_offline_open(self)
    cancel_resume_checkpoint(self)
    self.interval:halt()
    self.source_local_anchor=nil
    self.file_resume=nil
    self.remote_anchor, self.source_anchor = nil, nil
    self.generation = self.generation + 1
    self:_invalidate_pull()
    if self.upload_job and self.upload_job.book_id == tostring(self.detect_book() or "") then
        -- A reopened copy/chapter of this book owns its next cloud comparison.
        -- Closing another book may still finish its independent final upload.
        self:_abandon_upload()
    end
    local generation = self.generation
    local navigation_generation = self.navigation_generation
    self.current_book_id = nil
    self.checkpoint_account = self:_account_key()
    self.lifecycle_checkpoint_pending = nil
    self.network_disconnected = nil
    self._suspend_was_offline, self._reconnect_while_suspended, self._suspend_session_invalid = nil, nil, nil
    self.local_position = nil
    self.remote_position = nil
    self.document_context = nil
    self.verified = false
    self.dirty = false
    self.state = "waiting"

    if self.is_local_resume and self.is_local_resume() then
        self.current_book_id = self.detect_book()
        self.state = "unverified"
        return
    end

    local function ready()
        if generation ~= self.generation then return end
        local opening=self.offline_open
        -- Keep the original reader-ready delay without polling or forcing a
        -- catalog read when the background preparation takes longer.
        if opening and opening.cancel then opening.ready=ready;return end
        self.offline_open=nil
        local book_id = self.detect_book()
        if not book_id or is_mp_book(book_id) then
            self.state = "unsupported"
            return
        end
        if self.is_retained_chapter and self.is_retained_chapter() then self.state='unverified';return end
        book_id = tostring(book_id)
        self.current_book_id = book_id
        if self.file_resume then self.state='unverified';return end
        if navigation_generation ~= self.navigation_generation then
            if not self.local_position then self.local_position = self:capture_local(true) end
            if not self.verified then self.state = "unverified" end
            return
        end
        if self:_apply_pending_jump(book_id) then return end

        local local_position, reason = self:capture_local(true)
        if not local_position then
            self.state = "unsafe"
            log("warn", "local position unavailable:", tostring(reason))
            if reason=='partial_combined_book' then self.notify('local_unavailable',{error=reason}) end
            return
        end
        if opening then
            self:_checkpoint_position(local_position,"offline_reader_start",nil,opening)
        else
            self.local_position = local_position
            self:_persist(book_id, { last_local_position = local_position })
        end
        if self:_config().pull_on_open ~= true then
            self.state = "unverified"
            return
        end
        self:_pull({ manual = false, reconnect = opening and opening.was_offline == true })
    end
    if self.checkpoint_account and not self.pending_jump then
        local scope,document=self:_scope(),self.get_document()
        if scope.book_id~='' and not is_mp_book(scope.book_id) and document
            and not (self.is_retained_chapter and self.is_retained_chapter()) then
            -- Keep the native starting point even when the catalog is already
            -- available. The first page turn can precede the delayed capture.
            local opening={scope=scope,document=document,frame=self:_viewport(document),was_offline=not self.is_online()}
            if self.prepare_offline_position then
                opening.cancel=self.prepare_offline_position(scope.book_id,document,function()
                    if generation~=self.generation or self.offline_open~=opening then return end
                    opening.cancel=nil
                    if opening.ready then opening.ready() end
                end)
            end
            if opening.cancel then
                opening.fraction=self:_local_fraction()
                self.current_book_id=scope.book_id
            end
            self.offline_open=opening
        end
    end
    self.scheduler:scheduleIn(OPEN_DELAY_SECONDS,ready)
end

function ProgressSync:on_page_update()
    if not self.current_book_id or self.offline_open and not self.local_position then return end
    local pending=self.pending_jump
    if pending and pending.view_current and not pending.view_current() then
        self:cancel_pending_jump('target_chapter_unavailable',true)
    end
    local upload=self.upload_job
    if upload and upload.check_view then upload.check_view() end
    -- Reading the live engine pointer is needed only while a recovery owns a
    -- location guard. Ordinary page turns still capture their local position.
    local pull,active_cycle=self.pull_job,self.interval.cycle
    if (pull and pull.recovery_marker) or (active_cycle and active_cycle.recovery_marker) then
        local marker=self:_recovery_marker()
        if self.pull_job and self.pull_job.recovery_marker and self.pull_job.recovery_marker~=marker then
            self:_invalidate_pull();self.state='unverified'
        end
        local cycle=self.interval.cycle
        if cycle and cycle.recovery_marker and cycle.recovery_marker~=marker then
            self.interval:halt();self:_clear_verified('progress_recovery_cancelled')
        end
    end
    if self.file_resume then
        if not self.file_resume.failed or self:_file_resume_unchanged(self.file_resume) then return end
        self.file_resume=nil
    end
    local position = self:capture_local(true)
    if not position then return end
    if self.local_position
        and not PositionMapper.same_position(position, self.local_position) then
        self.dirty = true
    end
    self.local_position = position
    self.interval:refresh()
end

-- Durable local movement is independent of cloud verification and automatic
-- upload settings. A checkpoint never starts a request or opens the report gate.
function ProgressSync:checkpoint_local(reason, source_position, baseline)
    if self.file_resume then
        if not self.file_resume.failed or self:_file_resume_unchanged(self.file_resume) then return end
        self.file_resume=nil
    end
    local opening=self.offline_open
    if opening and opening.cancel then
        -- Close and suspend need a durable point before leaving this call.
        opening.cancel()
        opening.cancel=nil
        if opening.ready then self.scheduler:scheduleIn(0,opening.ready) end
    end
    return self:_checkpoint_position(self:capture_local(true) or self.local_position,reason,source_position,opening,nil,baseline)
end

function ProgressSync:_moved_during_open(opening,position)
    if not opening or self.local_position or self.pending_jump or opening.scope.book_id~=position.book_id
        or opening.document~=self.get_document() or not self:_session_current(opening.scope)
        or opening.scope.navigation_generation~=self.navigation_generation then return false end
    local initial=opening.frame
    local frame=initial and self:_viewport(opening.document)
    if frame then
        if ReaderPosition.layout_changed(initial,frame) or initial.viewport_height~=frame.viewport_height then return false end
        local key=frame.view_mode=='scroll' and 'pos' or 'page'
        return initial[key]~=nil and frame[key]~=nil and initial[key]~=frame[key]
    end
    local context=self.document_context
    local chapter=opening.fraction and context and context.compact
        and context.position_catalog.by_uid[tostring(position.current_chapter_uid)]
    return chapter and math.floor(opening.fraction*chapter.words)~=position.chapter_offset or false
end

function ProgressSync:_checkpoint_position(position,reason,source_position,opening,patch,baseline)
    if not position then return end
    local account = self:_account_key()
    if not account or self.checkpoint_account and self.checkpoint_account ~= account then return end
    local rejected=self.rejected_cloud_page
    if rejected then
        if self:_session_current(rejected.scope) then
            if PositionMapper.same_position(position,rejected.position) then return end
            self.dirty=true
        end
        self.rejected_cloud_page=nil
    end
    local moved_during_open=self:_moved_during_open(opening,position)
    if self.current_book_id~=position.book_id and not self.verified then
        if not moved_during_open then return end
        self.current_book_id=position.book_id
    end
    if source_position and source_position.book_id == position.book_id then
        position.source_position = copy(source_position)
    end
    if moved_during_open or self.local_position and not PositionMapper.same_position(position,self.local_position) then
        self.dirty=true
    end
    if self.cb_cloud_view_target then
        local held=self:current_source_target()
        local same=type(held)=='table'
        for _,key in ipairs({'book_id','chapter_uid','chapter_offset','file_id','book_version','raw_sha256','render_path','basis'}) do
            if not held or held[key]~=self.cb_cloud_view_target[key] then same=false;break end
        end
        if same then self.dirty=false else self.cb_cloud_view_target=nil end
    end
    patch=patch or {}
    patch.last_local_position=position
    local suppress_pending
    if self.dirty then
        local saved = self.get_book(position.book_id) or {}
        local own_pending=saved.pending_upload_account==account and type(saved.pending_upload_position)=='table'
        local scoped=OfflineIntent.supports_book(position.book_id) and self.settings.patch_reading_state
            and self.settings.account_state_scope and self.settings:account_state_scope()==account
        local cancelled,awaiting_source=OfflineIntent.cancelled(saved,position.book_id,position)
        local queued=OfflineIntent.queued(saved,position.book_id,account)
        awaiting_source=awaiting_source or queued and queued.page.source.basis=='raw_txt_utf16' and not position.source_position
        suppress_pending=cancelled~=nil
        -- Reconnecting on the same page must not recreate a missing pending
        -- position or claim one belonging to another account.
        if not suppress_pending and not awaiting_source and (reason~='network_connected' or own_pending
            or not ProgressReadback.same_intent(saved.last_local_position,position)) then
            patch.pending_upload_position = position
            patch.pending_upload_reason = saved.pending_upload_account==account and saved.pending_upload_reason=="upload_readback_unconfirmed"
                and "upload_readback_unconfirmed" or reason or "local_checkpoint"
            patch.pending_upload_account = account
            if queued and OfflineIntent.same_page(queued,position.book_id,position,account) then
                patch.unsent_local_position=queued
                patch.pending_upload_reason=queued.reason
            elseif scoped and self.source_dispatch
                and not self.is_online() and not self.uploading and not saved.source_dispatch
                and (not saved.pending_upload_position or queued)
                and OfflineIntent.moved(position.book_id,saved,position,queued) then
                patch.unsent_local_position=OfflineIntent.create(position.book_id,position,OfflineIntent.REASON,account)
                if patch.unsent_local_position then patch.pending_upload_reason=patch.unsent_local_position.reason end
            end
        end
        if scoped and not baseline then baseline=self:capture_cloud_choice(position.book_id,saved) end
    end
    self:_persist(position.book_id,patch,baseline and self:_cloud_choice_guard(baseline))
    if baseline then advance_intent(baseline,patch) end
    cancel_resume_checkpoint(self)
    self.lifecycle_checkpoint_pending = nil
    self.local_position = copy(position)
    if suppress_pending then self.dirty=false;self.interval:halt() end
    return position
end

-- A failed save must not interrupt sleep, close, or network invalidation.
-- Retry the live page in this session before using a cloud comparison.
function ProgressSync:checkpoint_for_lifecycle(reason, source_position)
    local ok, position = pcall(self.checkpoint_local, self, reason, source_position)
    if ok then return position end
    self.lifecycle_checkpoint_pending = true
    self.navigation_generation = self.navigation_generation + 1
    self:_invalidate_pull()
    self:_abandon_upload()
    self:_clear_verified("local_checkpoint_failed", true)
    self.state = "unverified"
    log("warn", "could not save local reading checkpoint:", reason)
end

function ProgressSync:prepare_close(source_position, local_only)
    self.interval:halt()
    local position = self:checkpoint_for_lifecycle("document_close", source_position)
    local saved=position and (self.get_book(position.book_id) or {})
    local imported=position and cb_book(position.book_id)
    local cb_ready=not imported or self.source_dispatch and self.prepare_closed
        and require('weread.lib.cb_sync_guard').expected(self.remote_position,position.book_id)
        and not (saved.pending_upload_account==self:_account_key() and saved.pending_upload_reason=='upload_readback_unconfirmed')
    if not local_only and position and cb_ready and self.verified and self.dirty and not self.uploading and self.freeze_close
        and not (self.source_dispatch and self.source_dispatch:pending(position.book_id))
        and self:_config().upload_on_close == true then
        local intent=copy(position);intent.native_position_only=true
        intent.expected_remote=copy(self.remote_position or saved.last_remote_position)
        if imported then intent.cb_guarded_sync=true end
        return self.freeze_close(intent),position
    end
    return nil,position
end

function ProgressSync:on_close_document(source_position, close_token, close_position, local_only)
    cancel_resume_checkpoint(self)
    self.interval:halt()
    local position = close_position or self:checkpoint_for_lifecycle("document_close", source_position)
    local unsaved = self.lifecycle_checkpoint_pending
    if not position and not unsaved then position = self:capture_local(true) or self.local_position end
    cancel_offline_open(self)
    if not local_only and position and self.verified
        and self:_config().upload_on_close == true then
        if not self.local_position
            or not PositionMapper.same_position(position, self.local_position) then
            self.dirty = true
        end
        if self.dirty and (not self.prepare_upload or not self.freeze_close or close_token) then
            self:_upload_snapshot(position, "document_close", false, close_token)
        end
    end
    self.generation = self.generation + 1
    self:_invalidate_pull()
    self.current_book_id = nil
    self.checkpoint_account, self.network_disconnected = nil, nil
    self.lifecycle_checkpoint_pending = nil
    self._suspend_was_offline, self._reconnect_while_suspended, self._suspend_session_invalid = nil, nil, nil
    self.verified = false
    self.local_position = nil
    self.remote_position = nil
    self.document_context = nil
    self.remote_anchor, self.source_anchor = nil, nil
    self.cb_cloud_view_target=nil
    self.file_resume=nil
    if unsaved then self.notify("local_checkpoint_failed") end
end

function ProgressSync:on_suspend(source_position)
    if self.suspended_at ~= nil then return end
    cancel_resume_checkpoint(self)
    if self.pending_jump and self.pending_jump.view_current then self:cancel_pending_jump('suspend',true) end
    self._suspend_was_offline = self._suspend_was_offline or self.network_disconnected == true or not self.is_online()
    self.interval:halt()
    local position = self:checkpoint_for_lifecycle("suspend", source_position)
    cancel_offline_open(self)
    self.generation = self.generation + 1
    if self.file_resume then self.file_resume.scope.generation=self.generation end
    for _, slot in ipairs({"remote_anchor", "source_anchor"}) do
        if self[slot] then self[slot].scope.generation = self.generation end
    end
    self:_invalidate_pull()
    self._suspend_pending_upload = self.uploading == true
    self:_abandon_upload()
    self.suspended_at = self.now()
    if position and self.dirty then self._suspend_pending_upload = true end
end

function ProgressSync:on_network_disconnected()
    local opening=not self.local_position and self.offline_open
    if opening then opening.was_offline=true end
    if self.file_resume then self.file_resume.was_offline=true end
    if (not self.current_book_id or opening) and not (self.pull_job or self.upload_job or self.active_choice) then return false end
    if self.pending_jump and self.pending_jump.view_current then self:cancel_pending_jump('network_disconnected',true) end
    -- Suspend already saved the live source point before pausing its collector.
    -- A later network event must not replace it with a source-less checkpoint.
    if self.suspended_at == nil and not opening then self:checkpoint_for_lifecycle("network_disconnected") end
    -- Invalidate cloud work without dropping the reader's cached chapter action.
    self.navigation_generation = self.navigation_generation + 1
    self:_invalidate_pull()
    self:_abandon_upload()
    self:_clear_verified("network_disconnected", self.lifecycle_checkpoint_pending)
    self.network_disconnected, self.state = true, "offline"
    return true
end

function ProgressSync:on_network_connected(force_choice)
    if self.suspended_at ~= nil then
        self._reconnect_while_suspended = true
        return false
    end
    if (self.offline_open and not self.local_position) or self.file_resume or self.reconnect_source_scope or not self.current_book_id
        or self.checkpoint_account ~= self:_account_key() then return false end
    if self.pull_retry_task and self.state=='unverified' then return false end
    local checkpoint_retry=self.lifecycle_checkpoint_pending
    if checkpoint_retry and not self:checkpoint_for_lifecycle("network_connected") then return false end
    if self.is_local_resume and self.is_local_resume() then return false end
    if self:_config().pull_on_open ~= true or self.pulling or self.state == "awaiting_choice"
        or self.pending_jump or self:current_source_target() then return false end
    if self.verified and not self.network_disconnected then return false end
    if self.dirty and not checkpoint_retry and not self:checkpoint_for_lifecycle("network_connected") then return false end
    self.network_disconnected = nil
    self:_clear_verified("network_recheck")
    return self:_pull({ manual = false, reconnect = true, force_choice = force_choice==true })
end

function ProgressSync:on_resume()
    if self.resume_checkpoint_task then return end
    local slept = self.suspended_at and self.now() - self.suspended_at or 0
    self.suspended_at = nil
    local reconnect = self._suspend_was_offline == true or self._reconnect_while_suspended == true
        or self.network_disconnected == true
    local invalid_session = self._suspend_session_invalid == true
    self._suspend_was_offline, self._reconnect_while_suspended, self._suspend_session_invalid = nil, nil, nil
    if self.file_resume then return end
    local pending = self._suspend_pending_upload
    self._suspend_pending_upload = nil
    -- A sleeping reader belongs to the account that opened it. Do not compare
    -- or persist its old position against credentials installed during sleep.
    if invalid_session or self.checkpoint_account and self.checkpoint_account ~= self:_account_key() then
        self.interval:halt()
        self.verified, self.state = false, "unverified"
        return
    end
    local deferred = self.lifecycle_checkpoint_pending
    local function finish_resume()
        local automatic = self:_config().pull_on_open == true
        if deferred or pending or (automatic and (slept >= RESUME_RECHECK_SECONDS or not self.verified)) then
            self:_clear_verified("resume_recheck")
            if automatic then
                if reconnect and (self.pending_jump or self:current_source_target()) then return end
                if reconnect then self.network_disconnected = nil end
                self:_pull({ manual = false, reconnect = reconnect, resume = true })
            end
        end
        self.interval:refresh()
    end
    if not deferred or self:checkpoint_for_lifecycle("resume") then return finish_resume() end

    local scope, document = self:_scope(), self.get_document()
    local remaining = RESUME_CHECKPOINT_RETRIES
    local function retry()
        if self.resume_checkpoint_task ~= retry then return end
        self.resume_checkpoint_task = nil
        if not self.lifecycle_checkpoint_pending or self.suspended_at ~= nil or self.file_resume
            or self.get_document() ~= document or not self:_session_current(scope) then return end
        remaining = remaining - 1
        if self:checkpoint_for_lifecycle("resume") then return finish_resume() end
        if remaining > 0 then
            self.resume_checkpoint_task = retry
            self.scheduler:scheduleIn(RESUME_CHECKPOINT_RETRY_SECONDS, retry)
        end
    end
    self.resume_checkpoint_task = retry
    self.scheduler:scheduleIn(RESUME_CHECKPOINT_RETRY_SECONDS, retry)
end

function ProgressSync:sync_now()
    local frame=self.file_resume
    if frame and frame.preserve_only then
        self.notify('local_unavailable',{error='partial_combined_book'})
        return false
    end
    if frame and frame.local_only and not frame.reuse_local_page then
        local position,reason=self:_capture_file_resume_position(frame)
        if not position then
            self.notify('local_unavailable',{error=reason})
            return false
        end
    end
    if frame and self.on_before_navigate then pcall(self.on_before_navigate) end
    if frame and frame.reuse_local_page then
        -- Keep the page choice until an explicit comparison has a usable response.
        return self:_pull({manual=true,local_resume=frame})
    end
    self.file_resume=nil
    return self:_pull({ manual = true })
end

function ProgressSync:begin_native_review()
    self:checkpoint_local('native_position_review')
    self:_invalidate_pull()
    self:_clear_verified('native_position_review')
    self.state='unverified'
end

function ProgressSync:compare_after_native_review()
    -- Retiring an old journal row does not discard newer local movement.
    -- A difference requires a new choice, even with conflict prompts disabled.
    return self:_pull({manual=true,force_choice=true})
end

function ProgressSync:position_for_report(book_id)
    local current = self.detect_book()
    if not current or tostring(current) ~= tostring(book_id)
        or is_mp_book(book_id) then
        return nil, nil, false
    end
    local imported=cb_book(tostring(book_id))
    if self.uploading then return nil, "progress_confirmation_pending", true end
    if self.interval.cycle then return nil,"progress_confirmation_pending",true end
    if self.source_dispatch and self.source_dispatch:pending(tostring(book_id)) then
        return nil,"progress_confirmation_pending",true
    end
    if not self.verified then
        return nil, "progress_unverified", true
    end
    if imported then
        local saved=self.get_book(tostring(book_id)) or {}
        if not self.source_dispatch or self.checkpoint_account~=self:_account_key()
            or not require('weread.lib.cb_sync_guard').expected(self.remote_position,tostring(book_id))
            or saved.pending_upload_account==self:_account_key() and saved.pending_upload_reason=='upload_readback_unconfirmed' then
            return nil, "progress_unverified", true
        end
    end
    local position, reason = self:capture_local()
    if not position then
        return nil, reason or "position_unavailable", true
    end
    if OfflineIntent.supports_book(tostring(book_id)) then
        local cancelled,awaiting_source=OfflineIntent.cancelled(self.get_book(tostring(book_id)) or {},tostring(book_id),position)
        if cancelled or awaiting_source then return nil,'progress_unverified',true end
    end
    if self.local_position
        and not PositionMapper.same_position(position, self.local_position) then
        self.dirty = true
    end
    self.local_position = position
    if imported then
        if not position.source_position or not Source.is_coordinate_basis(position.source_position.basis) then
            return nil,'progress_unverified',true
        end
        local intent=copy(position);intent.cb_guarded_sync=true;intent.expected_remote=copy(self.remote_position)
        return intent,nil,true
    end
    return position, nil, true
end

-- A confirmed report advances only the known cloud baseline. It must not
-- erase movement that happened while the report child was running.
function ProgressSync:accept_report_confirmation(remote)
    if not self.verified or type(remote)~='table' or remote.book_id~=self.current_book_id
        or remote.has_chapter_index~=true or remote.has_chapter_offset~=true
        or not ProgressReadback.expected(self.current_book_id,remote) then return false end
    local position=copy(remote);position.summary=nil
    self.remote_position=position
    self:_persist(self.current_book_id,{last_remote_position=position})
    if cb_book(self.current_book_id) then
        local book=self.get_book(self.current_book_id) or {}
        local local_position=self:capture_local()
        local pending=book.pending_upload_position
        if local_position and self:_compare_source(local_position,position,self.get_chapters(book))=='same'
            and (not pending or book.pending_upload_account==self:_account_key()
                and book.pending_upload_reason~='upload_readback_unconfirmed'
                and ProgressReadback.same_intent(pending,local_position)) then
            if pending and not self:_discard_pending_upload(self:capture_cloud_choice(self.current_book_id,book)) then return false end
            self.local_position=copy(local_position);self.dirty=false;self.interval:refresh()
        end
    end
    return true
end

function ProgressSync:on_source_position_changed(state, position)
    self.source_state = state
    if self.prepare_upload and position and position.book_id==self.current_book_id then
        if self.source_local_anchor and (self.source_local_anchor.chapter_uid~=position.chapter_uid
            or self.source_local_anchor.chapter_offset~=position.chapter_offset
            or self.source_local_anchor.raw_sha256~=position.raw_sha256) then self.dirty=true end
        self.source_local_anchor=copy(position)
    end
    if self.local_position then
        self.local_position.source_position = position and tostring(position.book_id) == tostring(self.current_book_id)
            and copy(position) or nil
    end
    SourceWait.changed(self)
    local scope=self.reconnect_source_scope
    if scope and state=='ready' and position and position.book_id==scope.book_id then
        self.reconnect_source_scope=nil
        if self:_session_current(scope) and self.navigation_generation==scope.navigation_generation
            and self:_has_pending_reconnect(scope) and self.is_online() then
            self:on_network_connected(true)
        end
    end
    self.interval:refresh()
end

function ProgressSync:status()
    return {
        state = self.state,
        source_state = self.source_state,
        source_position = self.get_source_position and copy(self.get_source_position()) or nil,
        book_id = self.current_book_id,
        verified = self.verified,
        dirty = self.dirty,
        pulling = self.pulling == true,
        uploading = self.uploading == true,
        local_position = copy(self.local_position),
        remote_position = copy(self.remote_position),
    }
end

return ProgressSync
