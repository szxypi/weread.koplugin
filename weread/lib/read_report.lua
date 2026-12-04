local Content = require("weread.lib.content")
local WeRead = require("weread.lib.protocol")
local RemoteProgress = require("weread.lib.remote_progress")
local ProgressReadback = require("weread.lib.progress_readback")
local _ = require("weread.lib.i18n").tr

local logger = require("weread.lib.logger").scoped("ReadReport")

local ok_ffiutil, ffiutil = pcall(require, "ffi/util")
if not ok_ffiutil then
    ffiutil = nil
end

local DEFAULT_INTERVAL_SECONDS = 30
local MIN_INTERVAL_SECONDS = 10
local CONTEXT_TTL_SECONDS = 15 * 60
local RENEWAL_COOLDOWN_SECONDS = 10 * 60
local JOB_POLL_INITIAL_SECONDS = 0.25
local JOB_POLL_MAX_SECONDS = 2
local JOB_TIMEOUT_SECONDS = 180
local JOB_COLLECT_INTERVAL_SECONDS = 2

-- Context fields that the subprocess sends back for the parent to persist.
-- Mirrors the scalar reading-state fields stored by BookStore; the chapter
-- catalog itself stays in the on-disk catalog cache written by the child.
local CONTEXT_FIELDS = {
    "title", "reader_url", "app_id", "psvts", "pclts", "token",
    "chapter_uid", "chapter_idx", "chapter_offset", "progress", "summary",
    "read_context_updated_at", "read_session_entered_at", "read_session_id",
}

local TIME_DEFERRED={}
local function deferred(outcome,ok,value)
    if ok and getmetatable(value)==TIME_DEFERRED then
        outcome.deferred_until=value.resume_at
        return true
    end
    return false
end
local ReadReport = {}
ReadReport.__index = ReadReport

local function log(level, ...)
    if type(logger[level]) == "function" then
        logger[level](...)
    end
end

local function make_subprocess_runner()
    if not ffiutil or type(ffiutil.runInSubProcess) ~= "function" then
        return nil
    end
    return {
        -- Returns pid, parent_read_fd on success; false, error message on failure.
        run = function(child_func)
            return ffiutil.runInSubProcess(child_func, true)
        end,
        -- Blocking write from inside the child; closes the fd when done.
        write_all = function(fd, data)
            return ffiutil.writeToFD(fd, data, true)
        end,
        -- Non-blocking waitpid; also reaps the child once it has exited.
        is_done = function(pid)
            return ffiutil.isSubProcessDone(pid)
        end,
        terminate = function(pid)
            ffiutil.terminateSubProcess(pid)
        end,
        -- Non-blocking readable-size probe (0 when nothing is buffered).
        read_size = function(fd)
            return ffiutil.getNonBlockingReadSize(fd)
        end,
        -- Reads until EOF and closes the fd.
        read_all = function(fd)
            return ffiutil.readAllFromFD(fd)
        end,
    }
end

local function book_record(books, book_id)
    if type(books) ~= "table" then
        return nil
    end
    return books[tostring(book_id)] or books[book_id]
end

local function response_body(result)
    if type(result) ~= "table" then
        return result
    end
    if result.succ ~= nil or result.synckey ~= nil then
        return result
    end
    if type(result.data) == "table" then
        return result.data
    end
    if type(result.result) == "table" then
        return result.result
    end
    return result
end

local function table_keys(value)
    if type(value) ~= "table" then
        return ""
    end
    local keys = {}
    for key in pairs(value) do
        keys[#keys + 1] = tostring(key)
    end
    table.sort(keys)
    return table.concat(keys, "|")
end

local function response_accepted(result, http_code)
    local body = response_body(result)
    if WeRead.is_success_response(body) then
        return true, body
    end
    if type(body) ~= "table" then
        return false, body
    end
    if body.synckey ~= nil then
        return true, body
    end
    local error_code = body.errCode or body.errcode or body.errorCode
        or result.errCode or result.errcode or result.errorCode
    if error_code ~= nil then
        return false, body
    end
    return false, body
end

local function position_acknowledged(result, code)
    if tonumber(code) ~= 200 or type(result) ~= "table" then return false end
    local body = response_body(result)
    if type(body) ~= "table" then return false end
    for _i, node in ipairs({ result, body }) do
        for _j, key in ipairs({ "errcode", "errCode", "errorCode" }) do
            if node[key] ~= nil and node[key] ~= 0 and node[key] ~= "0" then return false end
        end
        if node.succ ~= nil and node.succ ~= true and node.succ ~= 1 and node.succ ~= "1" then return false end
    end
    return body.succ == true or body.succ == 1 or body.succ == "1"
end

local function full_response_body(client, result)
    if type(result) == "table" and client and type(client.json_encode) == "function" then
        local ok, encoded = pcall(function()
            return client:json_encode(result)
        end)
        if ok then
            return encoded
        end
    end
    return tostring(result)
end

local function response_summary(client, result, http_code)
    if type(result) ~= "table" then
        return "non_table_response, http=" .. tostring(http_code)
            .. ", response_body=" .. full_response_body(client, result)
    end
    local body = response_body(result)
    local parts = {
        "http=" .. tostring(http_code),
        "keys=" .. table_keys(result),
        "body_keys=" .. table_keys(body),
        "succ=" .. tostring(type(body) == "table" and body.succ or nil),
        "has_synckey=" .. tostring(type(body) == "table" and body.synckey ~= nil or false),
    }
    local code = type(body) == "table" and (body.errCode or body.errcode or body.code)
        or result.errCode or result.errcode or result.code
    local message = type(body) == "table" and (body.errMsg or body.errmsg or body.message or body.msg)
        or result.errMsg or result.errmsg or result.message or result.msg
    if code ~= nil then
        parts[#parts + 1] = "error_code=" .. tostring(code)
    end
    if message ~= nil then
        parts[#parts + 1] = "error_message="
            .. tostring(message):gsub("[%c]+", " "):sub(1, 160)
    end
    -- Only rejected reading reports call this function. Keep the complete
    -- decoded response in the failure log so unexpected server replies can be
    -- diagnosed without enabling verbose logging for successful reports.
    parts[#parts + 1] = "response_body=" .. full_response_body(client, result)
    return table.concat(parts, ", ")
end

function ReadReport:new(options)
    options = options or {}
    assert(options.settings, "read report settings are required")
    assert(options.client, "read report client is required")
    assert(options.scheduler, "read report scheduler is required")
    assert(type(options.get_document) == "function", "get_document callback is required")
    assert(type(options.detect_book) == "function", "detect_book callback is required")

    local object = {
        settings = options.settings,
        client = options.client,
        library_db = options.library_db,
        coverage = options.coverage,
        scheduler = options.scheduler,
        get_document = options.get_document,
        is_local_original = options.is_local_original,
        is_local_resume = options.is_local_resume,
        detect_book = options.detect_book,
        position_provider = options.position_provider,
        position_preparer = options.position_preparer,
        cancel_position_preparation = options.cancel_position_preparation,
        source_dispatch = options.source_dispatch,
        on_source_unconfirmed = options.on_source_unconfirmed,
        on_source_changed = options.on_source_changed,
        on_source_confirmed = options.on_source_confirmed,
        is_online = options.is_online or function() return true end,
        can_report = options.can_report,
        now = options.now or os.time,
        session_id = tostring({}) .. ":" .. tostring((options.now or os.time)()),
        subprocess = options.subprocess or make_subprocess_runner(),
        state = "stopped",
        generation = 0,
        count = 0,
        failure_count = 0,
        consecutive_failures = 0,
    }
    return setmetatable(object, self)
end

function ReadReport:_config()
    return self.settings:get("read_report")
end

function ReadReport:_interval()
    local interval = tonumber(self:_config().interval_seconds) or DEFAULT_INTERVAL_SECONDS
    return math.max(MIN_INTERVAL_SECONDS, interval)
end

function ReadReport:status()
    return {
        running = self.task ~= nil or self.resume_after_network == true,
        state = self.state,
        count = self.count or 0,
        failure_count = self.failure_count or 0,
        consecutive_failures = self.consecutive_failures or 0,
        last_time = self.last_time,
        last_error = self.last_error,
        last_error_kind = self.last_error_kind,
        stop_reason = self.stop_reason,
        target_book_id = self.current_book_id,
        target_book_title = self.current_book_title,
        target_source = self.current_book_source,
    }
end

function ReadReport:resolve_target()
    local config = self:_config()
    local document = self.get_document()
    if document and self.is_local_original and self.is_local_original(document) then
        return nil,nil,'original_file_local_only'
    end
    if document and self.is_local_resume and self.is_local_resume() then
        return nil,nil,'saved_position_local_only'
    end
    local export_kind = document and require('weread.lib.local_export').kind(self.settings,document.file)
    if export_kind then
        return nil,nil,export_kind=='notes' and 'notes_export_local_only' or 'article_export_local_only'
    end
    if document and require('weread.lib.native_direct_path').contains(self.settings,document.file) then
        return nil,nil,'native_direct_local_only'
    end
    local has_document = document ~= nil
    if config.mode == "manual"
        and tostring(config.book_id or "") ~= ""
        and (has_document or config.report_on_open == false) then
        return tostring(config.book_id),
            tostring(config.book_title or "") ~= "" and config.book_title or tostring(config.book_id),
            "manual"
    end

    if not has_document then
        return nil, nil, "no_document"
    end

    local detected_id = self.detect_book()
    if detected_id then
        detected_id = tostring(detected_id)
        -- Avoid reloading every book record from disk on each tick just for
        -- the title; reuse the cached one while the target stays the same.
        if detected_id == self.current_book_id
            and tostring(self.current_book_title or "") ~= "" then
            return detected_id, self.current_book_title, "current_document"
        end
        local book = book_record(self.settings:get("books", {}), detected_id)
        return detected_id,
            type(book) == "table" and book.title or detected_id,
            "current_document"
    end
    return nil, nil, "document_not_weread"
end

function ReadReport:_set_error(err, kind, prefix)
    local message = tostring(err)
    self.last_error = message
    self.last_error_kind = kind or "error"
    self.failure_count = (self.failure_count or 0) + 1
    self.consecutive_failures = (self.consecutive_failures or 0) + 1
    self.state = "error"
    if self.logged_error ~= message then
        log("warn", prefix or "read report error:", message)
        self.logged_error = message
    end
end

function ReadReport:_record_success(result)
    local recovered = self.last_error ~= nil
    self.count = (self.count or 0) + 1
    self.last_time = self.now()
    self.last_error = nil
    self.last_error_kind = nil
    self.logged_error = nil
    self.last_skip = nil
    self.consecutive_failures = 0
    self.state = "active"
    if recovered or self.count == 1 or self.count % 20 == 0 then
        log("info", "read report success:",
            "count=", self.count,
            "has_synckey=", type(result) == "table" and result.synckey ~= nil or false)
    end
end

function ReadReport:_log_skip(reason)
    if self.last_skip ~= reason then
        log("info", "read report skipped:", reason)
        self.last_skip = reason
    end
end

function ReadReport:maybe_start(reason)
    if self.can_report and not self.can_report() then return false, nil, "official_access_only" end
    if self.offline_time_transfer then return false,nil,"offline_transfer" end
    local config = self:_config()
    if not config.enabled then
        self:_log_skip("disabled")
        return false, nil, "disabled"
    end
    if self.suspended then
        self.state = "suspended"
        self:_log_skip("suspended")
        return false, nil, "suspended"
    end
    local book_id, title, source = self:resolve_target()
    if not book_id then
        self:stop(source)
        self:_log_skip(source)
        return false, nil, source
    end
    self.current_book_id = book_id
    self.current_book_title = title
    self.current_book_source = source
    if self.task then
        return true, title, source
    end
    return self:start(reason), title, source
end

function ReadReport:start(reason)
    if self.can_report and not self.can_report() then return false end
    if self.offline_time_transfer then return false end
    if self.task or self.resume_after_network then
        return true
    end
    local book_id, title, source = self:resolve_target()
    if not self:_config().enabled or self.suspended or not book_id then
        return false
    end

    self.generation = self.generation + 1
    local generation = self.generation
    self.current_book_id = book_id
    self.current_book_title = title
    self.current_book_source = source
    self.state = "waiting"
    self.stop_reason = nil
    self.last_skip = nil
    if self.network_disconnected then
        self.resume_after_network = true
        self.state = "offline"
        return true
    end

    local task
    task = function()
        if self.generation ~= generation or self.task ~= task then
            return
        end
        self:_tick(generation, task)
    end
    self.task = task
    self.scheduler:scheduleIn(self:_interval(), task)
    log("info", "reading time report started:",
        "reason=", reason or "unknown",
        "book_id=", book_id,
        "source=", source)
    return true
end

function ReadReport:stop(reason)
    reason = reason or "unspecified"
    local had_task = self.task ~= nil
    self.generation = self.generation + 1
    local preparation = self.preparation
    self.preparation = nil
    self.resume_after_network = nil
    if self.task then
        self.scheduler:unschedule(self.task)
        self.task = nil
    end
    if self.job then
        self:_abandon_job(self.job)
    end
    if preparation and self.cancel_position_preparation then
        self.cancel_position_preparation(preparation.callback)
    end
    self.state = reason == "suspend" and "suspended"
        or "stopped"
    self.stop_reason = reason
    self.deferred_until=nil
    if had_task then
        log("info", "reading time report stopped:",
            "reason=", reason,
            "success_count=", self.count or 0,
            "failure_count=", self.failure_count or 0)
    end
end

-- Apply an interval change to a running session without interrupting it.
-- An in-flight job is left alone: the poller reschedules once it finishes, so
-- its result (including any renewed credentials) is still written back.
-- Otherwise only the pending tick is re-armed, right away, with the new
-- interval.
function ReadReport:reschedule(reason)
    if not self.task or self.job then
        return false
    end
    self.scheduler:unschedule(self.task)
    self.scheduler:scheduleIn(self:_interval(), self.task)
    log("info", "reading time report rescheduled:",
        "reason=", reason or "unspecified",
        "interval=", self:_interval())
    return true
end

function ReadReport:on_reader_ready()
    self.suspended = false
    return self:maybe_start("reader_ready")
end

function ReadReport:on_suspend()
    self.suspended = true
    self:stop("suspend")
end

function ReadReport:on_resume()
    self.suspended = false
    return self:maybe_start("resume")
end

function ReadReport:on_network_disconnected()
    if self.network_disconnected then return end
    self.network_disconnected = true
    if not self.task then return end
    -- The child may have sent a report. Keep its durable dispatch record for
    -- the usual readback flow, and skip periodic wakeups while disconnected.
    self:stop("network_disconnected")
    self.resume_after_network = true
    self.state = "offline"
end

function ReadReport:on_network_connected()
    if not self.network_disconnected then return end
    self.network_disconnected = nil
    local resume = self.resume_after_network
    self.resume_after_network = nil
    if resume then self:maybe_start("network_connected") end
end

function ReadReport:on_close_document(local_only)
    local config = self:_config()
    if local_only or config.report_on_open ~= false or config.mode == "auto" then
        self:stop("document_closed")
        self.current_book_id = nil
        self.current_book_title = nil
        self.current_book_source = nil
        return
    end
    self:maybe_start("document_closed_background")
end

-- ------------------------------------------------------------------
-- Scheduled tick: cheap parent-side checks, then hand the network
-- pipeline to a subprocess (or run it inline as a fallback).
-- ------------------------------------------------------------------

function ReadReport:_schedule_next(generation, task)
    if self.generation == generation and self.task == task then
        local delay=self.deferred_until and math.max(.1,self.deferred_until-self.now()) or self:_interval()
        self.deferred_until=nil
        self.scheduler:scheduleIn(delay,task)
    end
end

function ReadReport:cancel_active_report(book_id)
    local job = self.job
    if not job or job.book_id ~= book_id then return false end
    -- A request may already have reached the server. Leave its dispatch
    -- receipt available for readback and keep the next periodic tick.
    self:_abandon_job(job)
    if self.task then self:_schedule_next(self.generation, self.task) end
    return true
end

function ReadReport:_tick(generation, task)
    local ok, err = pcall(function()
        local proceed, book_id, position = self:_precheck()
        if not proceed then
            self:_schedule_next(generation, task)
            return
        end
        if self.job or self.position_job then
            -- Previous report is still in flight; keep the cadence and let
            -- the poller reschedule once it completes.
            self:_schedule_next(generation, task)
            return
        end
        if self.position_preparer and position then
            if self.preparation then return end
            local preparation={};self.preparation=preparation
            preparation.callback=function(plan,reason)
                if self.preparation~=preparation or self.generation~=generation or self.task~=task then return end
                self.preparation=nil
                local prepared,prepare_error=pcall(function()
                    if reason=='source_remote_changed' and self.on_source_changed then self.on_source_changed(book_id) end
                    local checked,checked_book,latest=self:_precheck()
                    if not checked or self.job or not plan or not plan.is_current() then
                        if checked and not self.job then self.state='waiting_for_progress';self:_log_skip('source_position_unavailable') end
                        self:_schedule_next(generation,task);return
                    end
                    if tostring(book_id):sub(1,3)=='CB_' and (tostring(checked_book)~=tostring(book_id)
                        or not latest or not require('weread.lib.cb_sync_guard').same(position.expected_remote,latest.expected_remote,tostring(book_id))) then
                        self:_schedule_next(generation,task);return
                    end
                    self:_dispatch_tick(generation,task,book_id,plan.position,plan.deadline,plan)
                end)
                if not prepared then
                    self:_set_error(prepare_error,'task','read report task failed:')
                    self:_schedule_next(generation,task)
                end
            end
            self.position_preparer(position,preparation.callback)
            return
        end
        self:_dispatch_tick(generation,task,book_id,position)
    end)
    if not ok then
        self.preparation=nil
        self:_set_error(err, "task", "read report task failed:")
        self:_schedule_next(generation, task)
    end
end

function ReadReport:_dispatch_tick(generation,task,book_id,position,source_deadline,plan)
    local dispatch
    local cb_source=tostring(book_id):sub(1,3)=='CB_'
    if cb_source and (not source_deadline or not self.source_dispatch or not plan or plan.transport~='cb_web_position') then
        self.state='waiting_for_progress';self:_schedule_next(generation,task);return
    end
    if source_deadline and self.source_dispatch then
        if not plan or not plan.is_current() then self:_schedule_next(generation,task); return end
        dispatch=self.source_dispatch:begin(book_id,position,plan.source_position,'time')
        if not dispatch then self.state='waiting_for_progress'; self:_schedule_next(generation,task); return end
        if not plan.is_current() then
            self.source_dispatch:finish(dispatch,{enter_attempted=false,report_attempted=false})
            self:_schedule_next(generation,task); return
        end
    end
    local allow_renewal = self:_renewal_allowed()
    local spawned, spawn_err = self:_start_job(
        book_id, allow_renewal, generation, task, position,source_deadline,dispatch,cb_source)
    if spawned then return end
    if not self.logged_inline_fallback then
        log("warn", "read report subprocess unavailable, reporting inline:",tostring(spawn_err))
        self.logged_inline_fallback = true
    end
    local outcome = self:_run_pipeline(book_id, {
        allow_renewal = allow_renewal, position = position, source_deadline=source_deadline,cb_source=cb_source,
    })
    if not dispatch or self.source_dispatch:finish(dispatch,outcome) then self:_apply_outcome(outcome) end
    self:_schedule_next(generation, task)
end

-- Parent-side gate before any network work. Returns true, book_id when a
-- report should be attempted. Must stay cheap: it runs on the UI loop.
function ReadReport:_precheck()
    if self.offline_time_transfer then return false end
    local config = self:_config()
    if not config.enabled then
        self:stop("disabled")
        return false
    end
    if self.suspended then
        self:stop("suspend")
        return false
    end

    local book_id, title, source = self:resolve_target()
    if not book_id then
        self:stop(source)
        return false
    end
    if self.current_book_id and self.current_book_id ~= book_id then
        self:stop("document_changed")
        self:maybe_start("document_changed")
        return false
    end
    self.current_book_id = book_id
    self.current_book_title = title
    self.current_book_source = source

    if not self.settings:is_cookie_configured() then
        self:_set_error("cookie not configured", "authentication", "read report skipped:")
        return false
    end
    if self.network_disconnected or not self.is_online() then
        self.state = "offline"
        self:_log_skip("offline")
        return false
    end
    local position
    if type(self.position_provider) == "function" then
        local provided, reason, applies = self.position_provider(book_id)
        if applies and not provided then
            self.state = "waiting_for_progress"
            self:_log_skip(reason or "progress_unverified")
            return false
        end
        position = provided
    end
    return true, book_id, position
end

function ReadReport:_renewal_allowed()
    return self.now() - (self.last_renew_attempt or 0) >= RENEWAL_COOLDOWN_SECONDS
end

function ReadReport:_auth_fingerprint()
    local cookies = self.settings:get("cookies", {}) or {}
    local keys = {}
    for key in pairs(cookies) do
        keys[#keys + 1] = tostring(key)
    end
    table.sort(keys)
    local parts = {}
    for _i, key in ipairs(keys) do
        parts[#parts + 1] = key .. "=" .. tostring(cookies[key])
    end
    parts[#parts + 1] = "ticket=" .. tostring(self.settings:get("wr_ticket", ""))
    parts[#parts + 1] = "wrpa=" .. tostring(self.settings:get("wr_wrpa", ""))
    return table.concat(parts, ";")
end

function ReadReport:_context_fingerprint(book_id)
    local book
    if self.settings.get_book then book=self.settings:get_book(book_id,true) end
    if not book then book=book_record(self.settings:get("books", {}), book_id) end
    book=book or {}
    local parts = {}
    for _i, field in ipairs(CONTEXT_FIELDS) do
        parts[#parts + 1] = field .. "=" .. tostring(book[field])
    end
    return table.concat(parts, ";")
end

-- ------------------------------------------------------------------
-- Subprocess job management (parent side)
-- ------------------------------------------------------------------

function ReadReport:_start_job(book_id, allow_renewal, generation, task, position,source_deadline,dispatch,cb_source)
    local runner = self.subprocess
    if not runner then
        return false, "no subprocess support"
    end
    local pid, read_fd = runner.run(function(_pid, child_write_fd)
        local outcome = self:_child_report(book_id, allow_renewal, position,source_deadline,cb_source)
        local ok, encoded = pcall(function()
            return self.client:json_encode(outcome)
        end)
        if not ok or type(encoded) ~= "string" then
            encoded = '{"accepted":false,"error":"failed to serialize report outcome",'
                .. '"error_kind":"job"}'
        end
        runner.write_all(child_write_fd, encoded)
    end)
    if not pid then
        return false, tostring(read_fd)
    end

    local job = {
        pid = pid,
        read_fd = read_fd,
        book_id = book_id,
        started_at = self.now(),
        poll_interval = JOB_POLL_INITIAL_SECONDS,
        auth_fingerprint = self:_auth_fingerprint(),
        context_fingerprint = self:_context_fingerprint(book_id),
        source_dispatch = dispatch,
    }
    job.poll = function()
        self:_poll_job(job, generation, task)
    end
    self.job = job
    self.scheduler:scheduleIn(job.poll_interval, job.poll)
    return true
end

function ReadReport:_poll_job(job, generation, task)
    if self.job ~= job then
        return
    end
    local runner = self.subprocess
    local done = runner.is_done(job.pid)
    local readable = job.read_fd and runner.read_size(job.read_fd)
    if done or (readable and readable > 0) then
        local payload
        if job.read_fd then
            payload = runner.read_all(job.read_fd)
            job.read_fd = nil
        end
        self.job = nil
        if not done then
            -- Output was read while the child was still exiting; reap it in
            -- the background so it does not linger as a zombie.
            self:_collect_pid(job.pid)
        end
        self:_apply_job_outcome(job, self:_decode_outcome(payload))
        self:_schedule_next(generation, task)
        return
    end
    if self.now() - job.started_at > JOB_TIMEOUT_SECONDS then
        log("warn", "read report job timed out, terminating:", "pid=", job.pid)
        self:_abandon_job(job)
        self:_set_error("report job timed out", "transport", "read report job failed:")
        self:_schedule_next(generation, task)
        return
    end
    job.poll_interval = math.min(job.poll_interval * 2, JOB_POLL_MAX_SECONDS)
    self.scheduler:scheduleIn(job.poll_interval, job.poll)
end

-- Kill a running job and keep reaping until the child is collected, so a
-- stopped or timed-out report can never leave a zombie behind.
function ReadReport:_abandon_job(job)
    job = job or self.job
    if not job then
        return
    end
    if self.job == job then
        self.job = nil
    end
    local runner = self.subprocess
    if job.poll then
        self.scheduler:unschedule(job.poll)
    end
    runner.terminate(job.pid)
    local collect
    collect = function()
        if runner.is_done(job.pid) then
            if job.read_fd then
                runner.read_all(job.read_fd)
                job.read_fd = nil
            end
            return
        end
        if job.read_fd and (runner.read_size(job.read_fd) or 0) ~= 0 then
            -- Drain the pipe so a child blocked on write() can exit.
            runner.read_all(job.read_fd)
            job.read_fd = nil
        end
        self.scheduler:scheduleIn(JOB_COLLECT_INTERVAL_SECONDS, collect)
    end
    collect()
end

function ReadReport:_collect_pid(pid)
    local runner = self.subprocess
    local collect
    collect = function()
        if not runner.is_done(pid) then
            self.scheduler:scheduleIn(JOB_COLLECT_INTERVAL_SECONDS, collect)
        end
    end
    self.scheduler:scheduleIn(1, collect)
end

function ReadReport:_decode_outcome(payload)
    if type(payload) ~= "string" or payload == "" then
        return nil
    end
    local ok, decoded = pcall(function()
        return self.client:json_decode(payload)
    end)
    if ok and type(decoded) == "table" then
        return decoded
    end
    return nil
end

-- ------------------------------------------------------------------
-- Outcome application (parent side)
-- ------------------------------------------------------------------

function ReadReport:_apply_job_outcome(job, outcome)
    local book_id = job.book_id
    if job.source_dispatch and not self.source_dispatch:finish(job.source_dispatch,outcome) then return false end
    if type(outcome) == "table" then
        if type(outcome.auth) == "table" then
            if self:_auth_fingerprint() ~= job.auth_fingerprint then
                log("info", "skip renewed auth write-back: parent auth changed during job")
            else
                local ok, err = pcall(function()
                    self.settings:update_auth({
                        cookies = outcome.auth.cookies,
                        wr_ticket = outcome.auth.wr_ticket,
                        wr_wrpa = outcome.auth.wr_wrpa,
                    }, { replace_cookies = true })
                end)
                if not ok then
                    log("warn", "persist renewed auth failed:", tostring(err))
                end
            end
        end
        if type(outcome.book) == "table" then
            if self:_context_fingerprint(book_id) ~= job.context_fingerprint then
                log("info", "skip report context write-back: parent record changed during job")
            else
                local ok, err = pcall(function()
                    self:_persist_context(book_id, outcome.book)
                end)
                if not ok then
                    log("warn", "persist report context failed:", tostring(err))
                end
            end
        end
    end
    return self:_apply_outcome(outcome)
end

function ReadReport:_apply_outcome(outcome)
    if type(outcome) ~= "table" then
        self:_set_error("report job returned no result", "job", "read report job failed:")
        return false
    end
    if type(outcome.deferred_until)=='number' and outcome.deferred_until==outcome.deferred_until
        and outcome.deferred_until%1==0 and outcome.deferred_until>=self.now()-JOB_TIMEOUT_SECONDS
        and outcome.deferred_until<=self.now()+86400 then
        self.deferred_until=outcome.deferred_until
        self.state='waiting_for_offline_time'
        return false
    end
    if outcome.renew_attempted then
        self.last_renew_attempt = self.now()
    end
    if outcome.source_unconfirmed and self.on_source_unconfirmed then self.on_source_unconfirmed() end
    if outcome.source_confirmed and outcome.position_confirmed and outcome.acknowledged and self.on_source_confirmed then
        self.on_source_confirmed(outcome.remote)
    end
    if outcome.accepted then
        self:_record_success({ synckey = outcome.has_synckey and true or nil })
        return true
    end
    self:_set_error(outcome.error or "unknown report failure",
        outcome.error_kind or "error",
        outcome.error_prefix)
    return false
end

function ReadReport:_context_snapshot(book)
    local snapshot = { book_id = book.book_id }
    for _i, field in ipairs(CONTEXT_FIELDS) do
        snapshot[field] = book[field]
    end
    return snapshot
end

function ReadReport:_persist_context(book_id, snapshot)
    if self._position_worker then return end
    if self.settings.patch_reading_state and self.settings:get_book(book_id) then
        local patch={}
        for _i,field in ipairs(CONTEXT_FIELDS) do
            if field~='title' then
                if snapshot[field]==nil then patch[field]=false else patch[field]=snapshot[field] end
            end
        end
        local ok,err=self.settings:patch_reading_state(book_id,patch)
        if not ok then error(err or 'Could not save report context',0) end
        return
    end
    local books = self.settings:get("books", {})
    local book = book_record(books, book_id) or { book_id = book_id }
    local changed = false
    -- Replace semantics, not merge: a refreshed context may legitimately
    -- clear session fields (notably pclts), and the old wholesale record
    -- overwrite dropped them too. JSON strips nils from the outcome, so a
    -- missing snapshot field means "cleared".
    for _i, field in ipairs(CONTEXT_FIELDS) do
        local value = snapshot[field]
        if book[field] ~= value then
            book[field] = value
            changed = true
        end
    end
    if not changed then
        return
    end
    book.book_id = book.book_id or book_id
    books[book_id] = book
    self.settings:set("books", books)
    self.settings:flush()
end

-- ------------------------------------------------------------------
-- Report pipeline (runs in the subprocess, or inline as fallback)
-- ------------------------------------------------------------------

-- Child entry point. Neuters settings persistence inside the fork and
-- captures auth changes (Set-Cookie merges, cookie renewal) so the parent
-- can persist them from the outcome.
function ReadReport:_child_report(book_id, allow_renewal, position,source_deadline,cb_source)
    self._no_persist = true
    self.settings.flush = function() end
    local auth_changed = false
    local original_update_auth = self.settings.update_auth
    self.settings.update_auth = function(settings_obj, credentials, options)
        auth_changed = true
        options = options or {}
        options.flush = false
        return original_update_auth(settings_obj, credentials, options)
    end

    local ok, outcome = pcall(function()
        return self:_run_pipeline(book_id, {
            allow_renewal = allow_renewal,
            position = position,
            source_deadline=source_deadline,
            cb_source=cb_source,
        })
    end)
    if not ok then
        outcome = {
            accepted = false,
            error = tostring(outcome),
            error_kind = "task",
            error_prefix = "read report task failed:",
        }
    end
    if auth_changed then
        outcome.auth = {
            cookies = self.settings:get("cookies", {}),
            wr_ticket = self.settings:get("wr_ticket", ""),
            wr_wrpa = self.settings:get("wr_wrpa", ""),
        }
    end
    return outcome
end

-- Full report attempt: context, send, refresh-retry, renewal, final retry.
-- Pure with respect to the parent state machine: everything the caller needs
-- is described by the returned outcome table.
function ReadReport:_run_pipeline(book_id, opts)
    opts = opts or {}
    local outcome = { accepted = false, renew_attempted = false }
    -- An ordinary EPUB report with a reader position must use the journaled
    -- route when it is available. The legacy inline/fork fallback cannot
    -- consume or bypass a locally cancellable position.
    local id=tostring(book_id)
    if not opts.source_deadline and require('weread.lib.offline_position_intent').ordinary(id) then
        local saved=self.settings.get_book and self.settings:get_book(id,true)
        if type(opts.position)=='table' and self.position_preparer and self.source_dispatch
            or type(saved)=='table' and (saved.unsent_local_position or saved.cancelled_local_position) then
            outcome.error,outcome.error_kind='progress_unverified','position';return outcome
        end
    end
    if opts.source_deadline then outcome.enter_attempted,outcome.report_attempted=false,false end
    local imported=tostring(book_id):sub(1,3)=='CB_'
    if imported and (opts.cb_source~=true or not opts.source_deadline or type(opts.position)~='table'
        or not self.coverage or type(self.coverage.reserve)~='function') then
        outcome.error,outcome.error_kind='progress_unverified','position';return outcome
    end
    local source_auth=opts.source_deadline and self:_auth_fingerprint()

    local context_ok, book = pcall(function()
        return self:ensure_context(book_id, false)
    end)
    if not context_ok then
        outcome.error = tostring(book)
        outcome.error_kind = "context"
        outcome.error_prefix = "read report context initialization failed:"
        return outcome
    end
    if opts.source_deadline then
        -- The parent verified the native frame before forking. The child uses
        -- only scalar expiry/auth checks; no inherited native document calls.
        local attempt={before_dispatch=function()
            local now=self.now()
            return now>=opts.source_deadline-30 and now<=opts.source_deadline and self:_auth_fingerprint()==source_auth
        end}
        local original_summary=book.summary
        local snapshot={};for key,value in pairs(book) do snapshot[key]=value end;book=snapshot
        local sent,result,code=pcall(self._send,self,book_id,book,opts.position,opts.elapsed_seconds,attempt,false,imported)
        book.summary=original_summary
        outcome.book=self:_context_snapshot(book)
        outcome.enter_attempted,outcome.report_attempted=attempt.enter_attempted==true,attempt.report_attempted==true
        if deferred(outcome,sent,result) then return outcome end
        outcome.accepted=sent and position_acknowledged(result,code) or false
        outcome.acknowledged=outcome.accepted
        if outcome.accepted then
            local target=ProgressReadback.expected(book_id,opts.position)
            local receipt={}
            self._position_confirmation={receipt=receipt,reads=0,target=target,auth=self:_auth_fingerprint(),
                cb_summary=imported and opts.position.summary or nil}
            local confirmed
            for _i=1,3 do
                confirmed=select(2,self:confirm_position(receipt))
                if confirmed.position_confirmed or not confirmed.confirmation then break end
            end
            outcome.accepted=confirmed.position_confirmed==true
            outcome.position_confirmed,outcome.confirmation_reads=confirmed.position_confirmed,confirmed.confirmation_reads
            if outcome.position_confirmed then outcome.source_confirmed,outcome.remote=true,confirmed.remote end
        end
        if not outcome.accepted then
            outcome.source_unconfirmed=attempt.enter_attempted==true or attempt.report_attempted==true
            outcome.error_kind=outcome.source_unconfirmed and 'unconfirmed' or 'position'
            outcome.error=outcome.source_unconfirmed and 'upload_write_unconfirmed' or 'source_position_changed'
        end
        return outcome
    end
    local ok, result, http_code = pcall(function()
        return self:_send(
            book_id, book, opts.position, opts.elapsed_seconds)
    end)
    outcome.book = self:_context_snapshot(book)
    if deferred(outcome,ok,result) then return outcome end
    local accepted, accepted_body = response_accepted(result, http_code)
    if ok and accepted then
        outcome.accepted = true
        outcome.has_synckey = type(accepted_body) == "table"
            and accepted_body.synckey ~= nil or false
        return outcome
    end
    if not ok then
        outcome.error = tostring(result)
        outcome.error_kind = "transport"
        outcome.error_prefix = "read report request failed:"
        return outcome
    end

    local failure = response_summary(self.client, result, http_code)
    local refresh_ok, refreshed = pcall(function()
        return self:ensure_context(book_id, true)
    end)
    if refresh_ok then
        outcome.book = self:_context_snapshot(refreshed)
        local retry_ok, retry_result, retry_code = pcall(function()
            return self:_send(
                book_id, refreshed, opts.position, opts.elapsed_seconds)
        end)
        outcome.book = self:_context_snapshot(refreshed)
        if deferred(outcome,retry_ok,retry_result) then return outcome end
        local retry_accepted, retry_body = response_accepted(retry_result, retry_code)
        if retry_ok and retry_accepted then
            outcome.accepted = true
            outcome.has_synckey = type(retry_body) == "table"
                and retry_body.synckey ~= nil or false
            return outcome
        end
        failure = "initial=" .. failure .. "; refreshed="
            .. (retry_ok and response_summary(self.client, retry_result, retry_code)
                or tostring(retry_result))
    else
        failure = failure .. "; context_refresh=" .. tostring(refreshed)
    end

    if not opts.allow_renewal then
        outcome.error = failure
        outcome.error_kind = "server"
        outcome.error_prefix = "read report server rejected:"
        return outcome
    end
    outcome.renew_attempted = true

    local renew_ok, renew_result = pcall(function()
        return self.client:renew_cookie()
    end)
    if not renew_ok or not WeRead.is_success_response(renew_result) then
        outcome.error = failure .. "; renewal=" .. (renew_ok
            and response_summary(self.client, renew_result)
            or tostring(renew_result))
        outcome.error_kind = "authentication"
        outcome.error_prefix = "read report cookie renewal failed:"
        return outcome
    end

    local final_context_ok, final_book = pcall(function()
        return self:ensure_context(book_id, true)
    end)
    if not final_context_ok then
        outcome.error = failure .. "; final_context=" .. tostring(final_book)
        outcome.error_kind = "context"
        outcome.error_prefix = "read report final context refresh failed:"
        return outcome
    end
    outcome.book = self:_context_snapshot(final_book)
    local final_ok, final_result, final_code = pcall(function()
        return self:_send(
            book_id, final_book, opts.position, opts.elapsed_seconds)
    end)
    outcome.book = self:_context_snapshot(final_book)
    if deferred(outcome,final_ok,final_result) then return outcome end
    local final_accepted, final_body = response_accepted(final_result, final_code)
    if final_ok and final_accepted then
        outcome.accepted = true
        outcome.has_synckey = type(final_body) == "table"
            and final_body.synckey ~= nil or false
        return outcome
    end
    outcome.error = failure .. "; final=" .. (final_ok
        and response_summary(self.client, final_result, final_code)
        or tostring(final_result))
    outcome.error_kind = final_ok and "server" or "transport"
    outcome.error_prefix = "read report final retry failed:"
    return outcome
end

-- Inline (blocking) report used when subprocess support is unavailable.
function ReadReport:report_once(callback)
    local proceed, book_id, position = self:_precheck()
    if not proceed then
        return false
    end
    if self.position_preparer and position then
        if type(callback)~='function' then return false,'source_preparation_required' end
        return self.position_preparer(position,function(plan,reason)
            if reason=='source_remote_changed' and self.on_source_changed then self.on_source_changed(book_id) end
            local checked,checked_book,latest=self:_precheck()
            local imported=tostring(book_id):sub(1,3)=='CB_'
            if not plan or not plan.is_current() or not checked or imported and (tostring(checked_book)~=tostring(book_id)
                or not latest or not require('weread.lib.cb_sync_guard').same(position.expected_remote,latest.expected_remote,tostring(book_id))
                or not self.source_dispatch or plan.transport~='cb_web_position') then callback(false);return end
            local dispatch
            if self.source_dispatch then
                dispatch=self.source_dispatch:begin(book_id,plan.position,plan.source_position,'time')
                if not dispatch then callback(false); return end
            end
            if not plan.is_current() then
                if dispatch then self.source_dispatch:finish(dispatch,{enter_attempted=false,report_attempted=false}) end
                callback(false); return
            end
            local outcome=self:_run_pipeline(book_id,{position=plan.position,source_deadline=plan.deadline,cb_source=imported})
            callback((not dispatch or self.source_dispatch:finish(dispatch,outcome)) and self:_apply_outcome(outcome) or false)
        end)
    end
    local outcome = self:_run_pipeline(book_id, {
        allow_renewal = self:_renewal_allowed(),
        position = position,
    })
    return self:_apply_outcome(outcome)
end

-- ------------------------------------------------------------------
-- Report context
-- ------------------------------------------------------------------

function ReadReport:_merge_remote_progress(book_id, book)
    local ok, result = pcall(function()
        return self.client:get_progress(book_id)
    end)
    if not ok or type(result) ~= "table" then return false end
    local remote, reason, provided = RemoteProgress.project(result, book_id, "gateway")
    if not remote then
        log("warn", "Ignored unverified remote progress:", reason)
        return false
    end
    -- Keep fresh same-book Reader fields when an optional Gateway field is
    -- absent; a validated, explicit zero/empty value still replaces it.
    book.progress = remote.raw_percent
    for _i, key in ipairs({ "chapter_uid", "chapter_idx", "chapter_offset", "summary" }) do
        if provided[key] then book[key] = remote[key] end
    end
    return true
end

-- Build (and refresh when stale) the reader context on the given book
-- record. Performs network I/O; never persists settings.
function ReadReport:_build_context(book_id, force, book)
    book.book_id = book.book_id or book.bookId or book_id
    book.reader_url = WeRead.reader_url(book_id)

    -- BookStore never persists the chapter list, so a freshly loaded record
    -- has no chapters. Restore them from the on-disk catalog cache first;
    -- otherwise the TTL check below can never pass and every report would
    -- refetch the whole reader page.
    if type(book.chapters) ~= "table" or #book.chapters == 0 then
        local chapters = Content.load_catalog_cache(
            self.client, self.settings, book)
        if type(chapters) == "table" and #chapters > 0 then
            if self.library_db then
                self.library_db:putChapters(book_id, chapters)
            end
        else
            chapters = self.library_db
                and self.library_db:getChapters(book_id) or nil
            if type(chapters) == "table" and #chapters > 0 then
                book.chapters = chapters
                local cache_ok, cache_err = Content.save_catalog_cache(
                    self.client, self.settings, book, chapters)
                if not cache_ok then
                    log("warn", "save chapter catalog cache failed:",
                        tostring(cache_err))
                end
            end
        end
    end

    local age = self.now() - (tonumber(book.read_context_updated_at) or 0)
    local ready = tostring(book.psvts or "") ~= ""
        and book.chapter_uid ~= nil
        and type(book.chapters) == "table" and #book.chapters > 0
        and book.read_session_id == self.session_id
    if not force and ready and age < CONTEXT_TTL_SECONDS then
        return book
    end

    Content.ensure_reader_state(self.client, book)
    if book.pclts == nil or book.pclts == "" or tonumber(book.pclts) == 0 then
        book.pclts = WeRead.e(self.now())
    end
    book.read_session_entered_at = nil
    book.read_session_id = self.session_id
    if force or type(book.chapters) ~= "table" or #book.chapters == 0 then
        local chapters = Content.fetch_catalog(self.client, book)
        if not self._position_worker then
            local cache_ok, cache_err = Content.save_catalog_cache(self.client, self.settings, book, chapters)
            if not cache_ok then log("warn", "save chapter catalog cache failed:", tostring(cache_err)) end
            if self.library_db then self.library_db:putChapters(book_id, chapters) end
        end
    end
    if type(book_id)~='string' or book_id:sub(1,3)~='CB_' then self:_merge_remote_progress(book_id, book) end

    local selected
    for _i, chapter in ipairs(book.chapters or {}) do
        if tostring(chapter.chapterUid or "") == tostring(book.chapter_uid or "") then
            selected = chapter
            break
        end
    end
    selected = selected or Content.first_readable_chapter(book.chapters)
    if not selected then
        error("no readable chapter found for report context")
    end
    book.chapter_uid = selected.chapterUid or book.chapter_uid
    book.chapter_idx = tonumber(selected.chapterIdx) or tonumber(book.chapter_idx) or 0
    book.app_id = book.app_id or WeRead.web_app_id()
    book.read_context_updated_at = self.now()
    if tostring(book.psvts or "") == "" or book.chapter_uid == nil then
        error("reader context is incomplete")
    end
    return book
end

function ReadReport:ensure_context(book_id, force)
    book_id = tostring(book_id or "")
    if book_id == "" then
        error("missing book id")
    end
    if not self.settings:is_cookie_configured() then
        error("cookie not configured")
    end

    local books,book
    if self._position_worker then book=self.settings:get_book(book_id)
    else books=self.settings:get('books',{});book=book_record(books,book_id) end
    book = book or {
        book_id = book_id,
        title = self.current_book_title or book_id,
    }
    self:_build_context(book_id, force, book)
    if self._no_persist then
        -- Forked child: the parent persists the context from the outcome.
        return book
    end
    if self.settings.patch_reading_state and self.settings:get_book(book_id) then
        self:_persist_context(book_id,self:_context_snapshot(book))
        return book
    end
    books[book_id] = book
    self.settings:set("books", books)
    self.settings:flush()
    return book
end

local function apply_position(book, position)
    if type(position) ~= "table" then return book end
    book.chapter_uid = position.chapter_uid or book.chapter_uid
    book.chapter_idx = tonumber(position.chapter_idx) or tonumber(book.chapter_idx) or 0
    book.chapter_offset = tonumber(position.chapter_offset)
        or tonumber(book.chapter_offset) or 0
    book.progress = tonumber(position.percent or position.progress)
        or tonumber(book.progress) or 0
    book.summary = position.summary or book.summary or ""
    return book
end

function ReadReport:build_payload(book_id, elapsed_seconds, book, position)
    book = book or self:ensure_context(book_id, false)
    apply_position(book, position)
    return WeRead.make_read_payload{
        book_id = book_id,
        chapter_uid = book.chapter_uid,
        chapter_idx = tonumber(book.chapter_idx) or 0,
        chapter_offset = tonumber(book.chapter_offset) or 0,
        progress = tonumber(book.progress) or 0,
        summary = book.summary or "",
        elapsed_seconds = elapsed_seconds,
        app_id = book.app_id or WeRead.web_app_id(),
        psvts = book.psvts,
        pclts = book.pclts,
        token = book.token,
    }
end

function ReadReport:_send(book_id, book, position, elapsed_seconds, attempt, cb_position, cb_time)
    local function dispatch_current(phase)
        if attempt and attempt.before_dispatch and attempt.before_dispatch(phase)~=true then error('upload_source_changed',0) end
    end
    apply_position(book, position)
    if book.pclts == nil or book.pclts == "" or tonumber(book.pclts) == 0 then
        book.pclts = WeRead.e(self.now())
    end
    if book.read_session_id ~= self.session_id then
        book.read_session_id = self.session_id
        book.read_session_entered_at = nil
    end
    local enter_payload, payload
    if cb_position or cb_time then
        if not attempt or cb_position and (cb_time or elapsed_seconds~=0) then error('cb_position_invalid',0) end
        local build=require('weread.lib.cb_position_payload').build
        local options={book_id=book_id,chapter_uid=book.chapter_uid,chapter_idx=tonumber(book.chapter_idx),
            chapter_offset=tonumber(book.chapter_offset),progress=tonumber(book.progress),summary=book.summary,
            psvts=book.psvts,pclts=book.pclts,token=book.token}
        if not book.read_session_entered_at then enter_payload=build('enter',options) end
        if cb_time then
            local seconds=elapsed_seconds==nil and self:_interval() or elapsed_seconds
            payload=require('weread.lib.cb_readtime_payload').build(options,seconds)
        else payload=build('position',options) end
    else
        if not book.read_session_entered_at then
            enter_payload = WeRead.make_enter_read_payload{
                book_id = book_id,
                chapter_uid = book.chapter_uid,
                chapter_idx = tonumber(book.chapter_idx) or 0,
                chapter_offset = tonumber(book.chapter_offset) or 0,
                progress = tonumber(book.progress) or 0,
                summary = book.summary or "",
                app_id = book.app_id or WeRead.web_app_id(),
                psvts = book.psvts,
                pclts = book.pclts,
            }
        end
        payload = self:build_payload(
            book_id,
            elapsed_seconds == nil and self:_interval() or elapsed_seconds,
            book,
            position
        )
    end
    if self.coverage and (tonumber(payload.rt) or 0) > 0 then
        -- Web requests authenticate with Cookie, which may differ from the
        -- gateway/UI account. Missing VID conservatively covers every account.
        local cookies = self.settings:get("cookies", {})
        local vid = type(cookies) == "table" and cookies.wr_vid or nil
        vid = tostring(vid or "")
        local account = #vid <= 32 and vid:match("^[1-9]%d*$") and require("weread.lib.crypto").sha256_hex(
            "weread-library:" .. vid):sub(1, 20) or nil
        dispatch_current()
        local saved,reason,resume_at=self.coverage:reserve(account,payload.ct,payload.rt)
        if not saved and reason=='offline_overlap' then return setmetatable({resume_at=resume_at},TIME_DEFERRED) end
        if not saved then error(_("Could not save reading-time coverage; report was not sent."), 0) end
    end
    if enter_payload then
        dispatch_current('enter')
        if attempt then attempt.enter_attempted = true end
        local entered, enter_code = self.client:report_read(
            enter_payload,
            book.reader_url or WeRead.reader_url(book_id),
            attempt and { sensitive = true } or nil
        )
        if attempt and not position_acknowledged(entered, enter_code) then
            error("upload_enter_unconfirmed", 0)
        end
        book.read_session_entered_at = self.now()
        book.read_session_id = self.session_id
    end
    dispatch_current('position')
    if attempt then attempt.report_attempted = true end
    return self.client:report_read(payload, book.reader_url or WeRead.reader_url(book_id), attempt and { sensitive = true } or nil)
end

-- This is a separate path from periodic time reports. An uncertain position
-- write is never refreshed/reposted or followed by an authorization renewal.
-- The opaque receipt grants only two additional GETs for this exact attempt.
function ReadReport:confirm_position(receipt)
    local state = self._position_confirmation
    local outcome = { accepted = false, acknowledged = true, position_confirmed = false,
        error_kind = "confirmation_pending", error = "upload_readback_unconfirmed", confirmation = receipt }
    if state and state.cb_initial then outcome.enter_attempted,outcome.report_attempted=true,false end
    if not state or state.receipt ~= receipt or state.reads >= 3 or state.auth ~= self:_auth_fingerprint() then
        outcome.error_kind, outcome.error = "unconfirmed", "upload_readback_unavailable"
        return false, outcome
    end
    state.reads = state.reads + 1
    if state.cb_initial then
        local Initial=require('weread.lib.cb_initial_progress')
        if not Initial.current(self.settings,state.cb_initial.access,state.cb_initial.current) then
            self._position_confirmation=nil
            outcome.error_kind,outcome.error,outcome.confirmation='unconfirmed','upload_readback_unavailable',nil
            return false,outcome
        end
        local remote=Initial.target(self.client,self.settings,state.cb_initial.access,state.target,
            state.cb_summary,state.cb_initial.current,state.cb_initial.counts)
        outcome.confirmation_reads=state.reads
        if remote then
            self._position_confirmation=nil
            outcome.accepted,outcome.position_confirmed,outcome.remote=true,true,remote
            outcome.error,outcome.error_kind,outcome.confirmation=nil,nil,nil
            return true,outcome
        end
        if state.reads==3 then
            self._position_confirmation=nil
            outcome.error_kind,outcome.confirmation='unconfirmed',nil
        end
        return false,outcome
    end
    local ok, data = pcall(self.client.get_web_progress, self.client, state.target.book_id, { sensitive = true })
    local checked, remote
    if ok and state.auth == self:_auth_fingerprint() then checked, remote = ProgressReadback.check(data, state.target) end
    outcome.confirmation_reads = state.reads
    if checked and checked.matches and state.cb_summary ~= nil then
        local node = RemoteProgress.node(data,state.target.book_id)
        if not node or node.summary ~= state.cb_summary or not remote or remote.raw_percent ~= state.target.percent then
            checked = nil
        end
    end
    if checked and checked.matches then
        self._position_confirmation = nil
        outcome.accepted, outcome.position_confirmed, outcome.remote = true, true, remote
        outcome.error, outcome.error_kind, outcome.confirmation = nil, nil, nil
        return true, outcome
    end
    if state.reads == 3 or state.auth ~= self:_auth_fingerprint() then
        self._position_confirmation = nil
        outcome.error_kind, outcome.confirmation = "unconfirmed", nil
    end
    return false, outcome
end

function ReadReport:_upload_position(book_id, position, elapsed_seconds, plan, cb_position)
    if self.offline_time_transfer then return false,{error="read_report_busy",error_kind="busy"} end
    if self.job then
        return false, { error = "read_report_busy", error_kind = "busy" }
    end
    local imported = type(book_id)=='string' and book_id:sub(1,3)=='CB_'
    if imported ~= (cb_position == true) then
        return false, { error = "upload_position_invalid", error_kind = "position" }
    end
    if cb_position then
        local Access=require('weread.lib.read_access')
        local Native=require('weread.lib.native_position_protocol')
        local source=type(plan)=='table' and plan.source_position
        if Access.display_book_id(book_id)~=book_id or type(position)~='table' or not Native.summary(position.summary)
            or type(plan)~='table' or plan.transport~='cb_web_position' or type(plan.before_send)~='function'
            or type(source)~='table' or source.book_id~=book_id or source.chapter_uid~=position.chapter_uid
            or source.chapter_offset~=position.chapter_offset or not require('weread.lib.position_source').is_coordinate_basis(source.basis)
            or plan.basis~=source.basis
            or source.upload_verified~=false then
            return false, { error = "upload_position_invalid", error_kind = "position" }
        end
    end
    local target, reason = ProgressReadback.expected(book_id, position)
    if not target or elapsed_seconds ~= nil and elapsed_seconds ~= 0 then
        return false, { error = reason or "upload_position_invalid", error_kind = "position" }
    end
    local function current()
        if not plan then return true end
        local same=require('weread.lib.source_upload_candidate').same
        return type(plan)=='table' and (plan.basis=='filtered_xhtml_utf16' or cb_position and plan.basis=='raw_txt_utf16')
            and type(plan.is_current)=='function'
            and same(plan.position,position) and plan.is_current()==true
    end
    if not current() then return false,{error='source_position_changed',error_kind='position'} end
    self._position_confirmation = nil
    local context_ok, book = pcall(self.ensure_context, self, tostring(book_id), false)
    if not context_ok then return false, { error = "upload_context_unavailable", error_kind = "context" } end
    local original_summary=book.summary
    if plan then local snapshot={};for key,value in pairs(book) do snapshot[key]=value end;book=snapshot end
    local attempt = {before_dispatch=function(phase)
        return current() and (not plan or not plan.before_send or plan.before_send(phase)==true) and current()
    end}
    local ok, result, code = pcall(self._send, self, tostring(book_id), book, position, 0, attempt, cb_position)
    if plan then book.summary=original_summary end
    local outcome = { accepted = false, acknowledged = false, position_confirmed = false,
        error = "upload_write_unconfirmed", error_kind = "unconfirmed", enter_attempted = attempt.enter_attempted == true,
        report_attempted = attempt.report_attempted == true, book = self:_context_snapshot(book) }
    if plan and not attempt.enter_attempted and not attempt.report_attempted then
        outcome.error,outcome.error_kind='source_position_changed','position'
    end
    if ok and position_acknowledged(result, code) then
        outcome.acknowledged = true
        if not (cb_position or self._position_worker) or current() then
            local receipt = {}
            self._position_confirmation = { receipt = receipt, reads = 0, target = target, auth = self:_auth_fingerprint(),
                cb_summary = cb_position and position.summary or nil }
            local confirmed = select(2, self:confirm_position(receipt))
            for key, value in pairs(confirmed) do outcome[key] = value end
            if confirmed.accepted then outcome.error, outcome.error_kind = nil, nil end
        end
    end
    if type(outcome.book) == "table" then
        local persist_ok, err = pcall(function()
            self:_persist_context(tostring(book_id), outcome.book)
        end)
        if not persist_ok then
            log("warn", "persist progress upload context failed:", tostring(err))
        end
    end
    return outcome.accepted == true, outcome
end

-- First imported-book position is deliberately a single enter request. A
-- missing acknowledgement or inconclusive two-channel readback is retained
-- as an uncertain dispatch and never followed by an automatic second POST.
function ReadReport:_upload_cb_initial(book_id,position,plan)
    if self.offline_time_transfer or self.job then return false,{error='read_report_busy',error_kind='busy'} end
    local Access=require('weread.lib.read_access')
    local State=require('weread.lib.cb_initial_state')
    local Initial=require('weread.lib.cb_initial_progress')
    local Candidate=require('weread.lib.source_upload_candidate')
    local Native=require('weread.lib.native_position_protocol')
    local source=type(plan)=='table' and plan.source_position
    local target=ProgressReadback.expected(book_id,position)
    if type(book_id)~='string' or book_id:sub(1,3)~='CB_' or Access.display_book_id(book_id)~=book_id
        or not target or not Access.book_id(target.chapter_uid) or type(position.percent)~='number' or position.percent%1~=0
        or not Native.summary(position.summary) or type(plan)~='table' or plan.transport~='cb_web_initial'
        or not State.none(plan.initial_remote) or plan.initial_remote.book_id~=book_id
        or type(plan.before_send)~='function' or type(plan.is_current)~='function'
        or type(source)~='table' or source.book_id~=book_id or source.chapter_uid~=position.chapter_uid
        or source.chapter_offset~=position.chapter_offset or not require('weread.lib.position_source').is_coordinate_basis(source.basis)
        or plan.basis~=source.basis
        or source.upload_verified~=false then return false,{error='upload_position_invalid',error_kind='position'} end
    local function current()
        return plan.transport=='cb_web_initial' and Candidate.same(plan.position,position)
            and State.none(plan.initial_remote) and plan.initial_remote.book_id==book_id and plan.is_current()==true
    end
    if not current() then return false,{error='source_position_changed',error_kind='position'} end
    self._position_confirmation=nil
    local context_ok,book=pcall(self.ensure_context,self,book_id,false)
    if not context_ok then return false,{error='upload_context_unavailable',error_kind='context'} end
    local original_summary=book.summary
    local snapshot={};for key,value in pairs(book) do snapshot[key]=value end;book=snapshot
    apply_position(book,position)
    if book.pclts==nil or book.pclts=='' or tonumber(book.pclts)==0 then book.pclts=WeRead.e(self.now()) end
    local access=Initial.capture(self.settings)
    if not access or not Initial.current(self.settings,access,current) then
        return false,{error='source_native_authentication_unavailable',error_kind='position'}
    end
    local attempt={enter_attempted=false,report_attempted=false}
    local initial_counts
    local ok,result,code=pcall(function()
        local allow_reading_time=plan.basis=='raw_txt_utf16' or plan.basis=='filtered_xhtml_utf16'
        local before,counts=Initial.before(self.client,self.settings,access,plan.initial_remote,current,allow_reading_time)
        local again,checked_counts=Initial.before(self.client,self.settings,access,plan.initial_remote,current,allow_reading_time)
        assert(before and again and State.equal(before,again) and Native.same_counts(counts,checked_counts),'cb_initial/baseline')
        initial_counts=counts
        local payload=require('weread.lib.cb_position_payload').build('enter',{
            book_id=book_id,chapter_uid=book.chapter_uid,chapter_idx=tonumber(book.chapter_idx),
            chapter_offset=tonumber(book.chapter_offset),progress=tonumber(book.progress),summary=book.summary,
            psvts=book.psvts,pclts=book.pclts,token=book.token})
        assert(Initial.current(self.settings,access,current) and plan.before_send('position')==true
            and Initial.current(self.settings,access,current),'cb_initial/stale')
        attempt.enter_attempted=true
        return self.client:report_read(payload,book.reader_url or WeRead.reader_url(book_id),{sensitive=true})
    end)
    local outcome={accepted=false,acknowledged=false,position_confirmed=false,error='upload_write_unconfirmed',
        error_kind='unconfirmed',enter_attempted=attempt.enter_attempted,report_attempted=false}
    if not attempt.enter_attempted then outcome.error,outcome.error_kind='source_position_changed','position' end
    if ok and position_acknowledged(result,code) then
        outcome.acknowledged=true
        book.read_session_entered_at=self.now();book.read_session_id=self.session_id
        local receipt={}
        self._position_confirmation={receipt=receipt,reads=0,target=target,auth=self:_auth_fingerprint(),
            cb_summary=position.summary,cb_initial={access=access,current=current,counts=initial_counts}}
        local confirmed=select(2,self:confirm_position(receipt))
        for key,value in pairs(confirmed) do outcome[key]=value end
    end
    book.summary=original_summary
    outcome.book=self:_context_snapshot(book)
    if type(outcome.book)=='table' then pcall(self._persist_context,self,book_id,outcome.book) end
    return outcome.accepted==true,outcome
end

-- Imported progress has its own explicitly authorized, zero-time path. The
-- regular timer and numeric upload paths cannot opt in by changing a field.
function ReadReport:upload_position(book_id,position,elapsed_seconds,plan)
    if type(plan)=='table' and plan.transport=='cb_web_initial' and elapsed_seconds==0 then
        return self:_upload_cb_initial(book_id,position,plan)
    end
    if type(plan)=='table' and plan.transport=='cb_web_position' and elapsed_seconds==0 then
        return self:upload_cb_position(book_id,position,plan)
    end
    return self:_upload_position(book_id,position,elapsed_seconds,plan,false)
end
function ReadReport:upload_cb_position(book_id,position,plan)
    return self:_upload_position(book_id,position,0,plan,true)
end

return ReadReport
