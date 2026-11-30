package.path = "./?.lua;./?/init.lua;" .. package.path

local checks = 0
local function expect(condition, message)
    checks = checks + 1
    if not condition then error(message or ("check " .. checks .. " failed")) end
end

local prevented = 0
local allowed = 0
local scheduled = {}
local dialog
package.preload["ui/widget/confirmbox"] = function()
    return { new = function(_self, options) return options end }
end
package.preload["device"] = function()
    return {
        isKindle = function() return false end,
        isCervantes = function() return false end,
        isKobo = function() return false end,
    }
end
package.preload["pluginshare"] = function() return {} end
package.preload["ui/uimanager"] = function()
    return {
        preventStandby = function() prevented = prevented + 1 end,
        allowStandby = function() allowed = allowed + 1 end,
        scheduleIn = function(_self, _delay, callback)
            scheduled[#scheduled + 1] = callback
        end,
        show = function() end,
    }
end
package.preload["logger"] = function()
    return {
        info = function() end,
        warn = function() end,
        err = function() end,
    }
end
package.preload["ui/time"] = function()
    return { now = function() return 1000 end }
end
package.preload["ffi/util"] = function()
    return {
        template = function(text, ...)
            local values = { ... }
            return (text:gsub("%%(%d+)", function(index)
                return tostring(values[tonumber(index)] or "")
            end))
        end,
    }
end
package.preload["weread.lib.content"] = function()
    return {
        ensure_reader_state = function() end,
        fetch_single_chapter_source = function()
            error("injected transient timeout")
        end,
    }
end
package.preload["weread.ui.download_dialog"] = function()
    return {
        new = function(_self, options)
            dialog = {
                options = options,
                title = options.title,
                show = function(self) self.visible = true end,
                close = function(self) self.visible = false end,
                setTitle = function(self, title) self.title = title end,
                reportProgress = function() end,
            }
            return dialog
        end,
    }
end
package.preload["weread.lib.i18n"] = function()
    return { tr = function(text) return text end }
end
package.preload["weread.lib.thoughts"] = function()
    return { is_download_enabled = function() return false end }
end
package.preload["weread.lib.protocol"] = function()
    return {
        normalize_cover_url = function(value) return value end,
        reader_url = function(book_id) return "https://reader/" .. tostring(book_id) end,
    }
end

local Downloader = require("weread.lib.downloader")

local completions = {}
local messages = {}
local downloader = Downloader:new{
    client = {},
    settings = {},
    require_login = function() return false end,
    run_online_task = function() error("must not run while logged out") end,
    show_info = function(text) messages[#messages + 1] = text end,
    show_transient = function(text) messages[#messages + 1] = text end,
    refresh_ui = function() end,
}
local started = downloader:start({}, {}, "book", {
    on_complete = function(ok, value)
        completions[#completions + 1] = { ok, value }
    end,
})
expect(started == false, "logged-out download should not start")
expect(#completions == 1 and completions[1][1] == false
    and completions[1][2] == "authentication_required",
    "logged-out completion result was wrong")

downloader.require_login = function() return true end
downloader.run_online_task = function() return false end
started = downloader:start({}, {}, "book", {
    on_complete = function(ok, value)
        completions[#completions + 1] = { ok, value }
    end,
})
expect(started == false, "offline download should not start")
expect(#completions == 2 and completions[2][2] == "offline",
    "offline completion result was wrong")

local cancellation_count = 0
local cancelled = {
    cancelled = true,
    standby_guard = true,
    on_complete = function(ok, value)
        cancellation_count = cancellation_count + 1
        expect(ok == false and value == "cancelled",
            "cancel completion result was wrong")
    end,
}
downloader:_beginStandby()
downloader:_step(cancelled)
downloader:_step(cancelled)
expect(cancellation_count == 1, "cancel completion callback was not idempotent")
expect(downloader._standby_ref == 0 and allowed == 1,
    "cancel did not release standby exactly once")

local guarded_completion_count = 0
local closed = 0
local guarded = {
    standby_guard = true,
    progress_dialog = { close = function() closed = closed + 1 end },
    on_complete = function(ok, value)
        guarded_completion_count = guarded_completion_count + 1
        expect(ok == false and tostring(value):find("guarded boom", 1, true),
            "guarded error completion result was wrong")
    end,
}
downloader:_beginStandby()
downloader:_scheduleGuarded(guarded, function()
    error("guarded boom")
end, 0)
expect(#scheduled == 1, "guarded step was not scheduled")
scheduled[1]()
expect(guarded_completion_count == 1 and closed == 1,
    "guarded failure did not close and notify exactly once")
expect(downloader._standby_ref == 0 and allowed == 2,
    "guarded failure leaked the standby guard")
expect(#messages >= 2, "lifecycle failures were not surfaced to the user")
expect(prevented == 2, "standby guard was not acquired exactly once per job")

local retry_download = {
    book = { book_id = "book" },
    chapters = { { chapterUid = 30, title = "Chapter 30" } },
    index = 1,
    total = 1,
    failed = {},
}
local scheduled_before_retry = #scheduled
downloader:_step(retry_download)
expect(retry_download.index == 1 and #retry_download.failed == 0,
    "first transient chapter failure was not retained for retry")
expect(#scheduled == scheduled_before_retry + 1,
    "first chapter retry was not scheduled")
scheduled[#scheduled]()
expect(retry_download.index == 1 and #retry_download.failed == 0,
    "second transient chapter failure was not retained for retry")
scheduled[#scheduled]()
expect(retry_download.index == 2 and retry_download.failed[1] == "30",
    "chapter was not skipped after exhausting two retries")

-- A service rate limit stops the whole batch at once. Completed full-book
-- checkpoints survive and a single-chapter job is cleaned instead.
local Content = require("weread.lib.content")
local original_fetch = Content.fetch_single_chapter_source
Content.fetch_single_chapter_source = function() error("download_read/rate_limited", 0) end
for _, resumable in ipairs({true, false}) do
    local count, notified, released, cleaned = #scheduled, 0, 0, 0
    local old_cleanup = downloader._cleanupWorkspace
    downloader._cleanupWorkspace = function(self, job)
        cleaned = cleaned + 1;job.workspace = nil
    end
    local limited = {
        book = {book_id="book"}, chapters={{chapterUid=30},{chapterUid=31}}, index=1, total=2,
        failed={}, selected={}, completed={}, resumable=resumable, workspace={sentinel=true}, state={}, standby_guard=true,
        operation_lease={release=function() released=released+1 end},
        progress_dialog={setTitle=function() end,reportProgress=function() end,close=function() end},
        on_complete=function(ok,reason) notified=notified+1;expect(not ok and reason=="rate_limited", "wrong rate-limit result") end,
    }
    downloader._active_job=limited;downloader:_beginStandby();downloader:_step(limited)
    expect(#scheduled==count and limited.index==1 and #limited.failed==0, "rate-limited batch retried or skipped ahead")
    expect(notified==1 and released==1 and downloader._active_job==nil and downloader._standby_ref==0,
        "rate-limit cleanup or completion failed")
    expect(resumable and limited.workspace and cleaned==0 or not resumable and not limited.workspace and cleaned==1,
        "rate-limit cleanup discarded or retained the wrong workspace")
    expect(messages[#messages]:find("limiting requests",1,true), "rate-limit message missing")
    downloader._cleanupWorkspace=old_cleanup
end
Content.fetch_single_chapter_source=original_fetch

Content.fetch_single_chapter_source=function() error('book_reading/web_expired',0) end
for _, resumable in ipairs({true,false}) do
    local count, notified, released, cleaned = #scheduled, 0, 0, 0
    local old_cleanup = downloader._cleanupWorkspace
    downloader._cleanupWorkspace = function(_, job) cleaned=cleaned+1;job.workspace=nil end
    local expired={book={book_id='book'},chapters={{chapterUid=30},{chapterUid=31}},index=1,total=2,
        failed={},selected={},completed={},resumable=resumable,workspace={sentinel=true},state={},
        detect_expired_login=true,standby_guard=true,operation_lease={release=function() released=released+1 end},
        progress_dialog={setTitle=function() end,reportProgress=function() end,close=function() end},
        on_complete=function(ok,reason) notified=notified+1;expect(not ok and reason=='web_expired','wrong expiry result') end}
    downloader._active_job=expired;downloader:_beginStandby();downloader:_step(expired)
    expect(#scheduled==count and expired.index==1 and #expired.failed==0,'expired batch retried or skipped ahead')
    expect(notified==1 and released==1 and not downloader._active_job and downloader._standby_ref==0,
        'expired download failed to release resources')
    expect(resumable and expired.workspace and cleaned==0 or not resumable and not expired.workspace and cleaned==1,
        'expired download retained the wrong workspace')
    expect(messages[#messages]:find('login expired',1,true),'expiry notice missing')
    downloader._cleanupWorkspace=old_cleanup
end
local auth_count,auth_notice=#scheduled,0
local auth_limited={book={book_id='book'},chapters={{chapterUid=30}},index=1,total=1,
    failed={},selected={},state={},reading_auth_recovery=true,standby_guard=true,
    on_complete=function(ok,reason) auth_notice=auth_notice+1;expect(not ok and reason=='web_expired','wrong download auth result') end}
downloader._active_job=auth_limited;downloader:_beginStandby();downloader:_step(auth_limited)
expect(auth_notice==1 and #scheduled==auth_count and downloader._active_job==nil and downloader._standby_ref==0,
    'expired single-chapter download retried or leaked its job')
Content.fetch_single_chapter_source=original_fetch

-- Preparation must already be painted while DNS/session/cache work blocks.
local pending_init, painted, reader_calls = nil, false, 0
downloader.refresh_ui = function()
    expect(dialog.visible, "preparation dialog was not shown before repaint")
    painted = true
end
downloader.run_online_task = function(_label, callback)
    expect(painted and dialog.visible and dialog.title == "Checking network...",
        "network check ran before the preparation dialog was painted")
    pending_init = callback
    return true
end
Content.ensure_reader_state = function()
    reader_calls = reader_calls + 1
    expect(dialog.visible and dialog.title == "Connecting to WeRead...",
        "reader session request ran without a visible stage")
end
Content.create_download_workspace = function()
    expect(dialog.visible and dialog.title == "Preparing download...",
        "workspace preparation ran without a visible stage")
    return {}
end
Content.cleanup_download_workspace = function() end
downloader.settings.get = function(_self, key, default)
    if key == "cache" then return { download_book_images = true } end
    return default
end
local chapters = { { chapterUid = 1 }, { chapterUid = 2 } }
local function start_selected()
    painted = false
    return downloader:start({ book_id = "900001", title = "Book" }, chapters, "chapters", {
        separate_chapters = true,
    })
end
expect(start_selected(), "selected chapter download did not start")
local preparing_dialog = dialog
expect(not start_selected(), "duplicate preparation was accepted")
pending_init()
expect(reader_calls == 1 and dialog == preparing_dialog and dialog.visible,
    "initialization replaced or closed the preparation dialog")
expect(downloader._active_job.standby_guard, "download did not acquire standby guard")
dialog.options.buttons[1][1].callback()
downloader:_step(downloader._active_job)
expect(not dialog.visible and downloader._active_job == nil,
    "cancelled download left the preparation dialog or job active")

expect(start_selected(), "cancel preparation setup failed")
dialog.options.buttons[1][1].callback()
pending_init()
expect(reader_calls == 1 and not dialog.visible and downloader._active_job == nil,
    "cancel before initialization still fetched or reopened the dialog")

local prepared_reader = {
    url = "https://reader/900001",
    fingerprint = require("weread.lib.worker_settings").fingerprint(downloader.settings),
    title = "Remote title",
    author = "Remote author",
    current_chapter = { chapterUid = 2, chapterOffset = 19 },
    progress = { progress = 42 },
}
for _, case in ipairs({
    { id = "900001", recovery = true, reuse = true },
    { id = "900002", recovery = true },
    { id = "900001", recovery = true, rotate = true },
    { id = "900001", recovery = false },
}) do
    painted = false
    local saved_get = downloader.settings.get
    local book = { book_id = case.id, title = "Local title", chapter_idx = 7, bookVersion = 3 }
    local before = reader_calls
    expect(downloader:start(book, { chapters[2] }, "chapter", {
        single_chapter = true, reading_auth_recovery = case.recovery, prepared_reader = prepared_reader,
    }), "prepared chapter did not start")
    if case.rotate then
        downloader.settings.get = function(self, key, fallback)
            if key == "wr_ticket" then return "changed" end
            return saved_get(self, key, fallback)
        end
    end
    pending_init()
    downloader.settings.get = saved_get
    expect(reader_calls - before == (case.reuse and 0 or 1), "reader preparation crossed its book or authorization")
    if case.reuse then
        expect(book.title == "Local title" and book.author == "Remote author" and book.chapter_offset == 19
            and book.chapter_uid == 2 and book.chapter_idx == 7 and book.progress == 42
            and downloader._active_job.source_identity.book_version == 3,
            "prepared reader lost local fields or source identity")
    end
    dialog.options.buttons[1][1].callback()
    downloader:_step(downloader._active_job)
end

Content.ensure_reader_state = function() error("injected reader failure") end
expect(start_selected(), "reader failure setup failed")
pending_init()
expect(not dialog.visible and downloader._active_job == nil,
    "failed initialization left the preparation dialog or job active")
expect(downloader._standby_ref == 0, "preparation failure leaked standby guard")

Content.ensure_reader_state = function() error("download_read/rate_limited",0) end
local init_reason
painted=false
expect(downloader:start({book_id="900001",title="Book"},chapters,"full",{on_complete=function(ok,reason)
    expect(not ok, "rate-limited initialization was reported as successful");init_reason=reason
end}), "rate-limit initialization did not start")
pending_init()
expect(init_reason=="rate_limited" and not dialog.visible and downloader._active_job==nil
    and downloader._standby_ref==0 and messages[#messages]:find("limiting requests",1,true),
    "rate-limited initialization leaked its job or exposed an internal error")

local before_messages=#messages
init_reason=nil;painted=false
expect(downloader:start({book_id='900001',title='Book'},{chapters[1]},'chapter',{
    single_chapter=true,reading_cached_fallback=true,on_complete=function(ok,reason)
        expect(not ok and not downloader._active_job and not dialog.visible,
            'reading fallback ran before releasing the download')
        init_reason=reason
    end,
}),'rate-limited reader initialization did not start')
pending_init()
expect(init_reason=='rate_limited' and #messages==before_messages and downloader._standby_ref==0,
    'rate limiting did not leave the saved-chapter UI to the reader')

Content.ensure_reader_state = function() error('book_reading/web_expired',0) end
init_reason=nil;painted=false
expect(downloader:start({book_id='900001',title='Book'},chapters,'full',{on_complete=function(ok,reason)
    expect(not ok,'expired initialization was reported as successful');init_reason=reason
end}),'expired initialization did not start')
pending_init()
expect(init_reason=='web_expired' and not dialog.visible and not downloader._active_job
    and downloader._standby_ref==0 and messages[#messages]:find('login expired',1,true),
    'expired initialization leaked its job or exposed an internal error')

downloader.run_online_task = function()
    expect(painted and dialog.visible, "offline check ran before repaint")
    return false
end
expect(not start_selected() and not dialog.visible and downloader._active_job == nil,
    "offline start left the preparation dialog or job active")

-- Model Trapper yielding to the UI while a child is blocked on network I/O.
local child_pending, resumed, killed = nil, nil, 0
local trapper = {
    wrap = function(_self, callback)
        local co = coroutine.create(callback)
        local ok, err = coroutine.resume(co)
        assert(ok, err)
    end,
    dismissableRunInSubprocess = function(_self, task, widget)
        local co = coroutine.running()
        child_pending = task
        widget.dismiss_callback = function()
            killed = killed + 1
            child_pending = nil
            local ok, err = coroutine.resume(co, false)
            assert(ok, err)
        end
        resumed = function(value)
            child_pending = nil
            local ok, err = coroutine.resume(co, true, { ok = true, value = value })
            assert(ok, err)
        end
        return coroutine.yield()
    end,
}
require("ffi/util").runInSubProcess = function() end
package.preload["ui/trapper"] = function() return trapper end
downloader.run_online_task = function(_label, callback) callback(); return true end
local cleanup_calls, completion_calls = 0, 0
Content.cleanup_download_workspace = function() cleanup_calls = cleanup_calls + 1 end
local function cancel_job(dl, expected_cleanup, use_api)
    local before_killed = killed
    expect(child_pending and dialog.visible, "network request did not yield to the UI")
    expect(not downloader:cancelJob({}) and not downloader:cancelJob({prefetch=true}),
        "foreign cancellation affected foreground job")
    if use_api then expect(downloader:cancelJob(dl), "owned cancel API rejected foreground job")
    else dialog.options.buttons[1][1].callback() end
    expect(not downloader:cancelJob(dl), "completed cancellation was reusable")
    expect(killed == before_killed + 1 and child_pending == nil,
        "cancel did not interrupt the in-flight child")
    expect(dl.cancelled and dl.completion_notified and downloader._active_job == nil,
        "cancel did not finish the job exactly once")
    expect(not dialog.visible and downloader._standby_ref == 0,
        "cancel left a dialog or standby guard active")
    expect(cleanup_calls == expected_cleanup, "cancel removed the wrong workspace")
end

expect(start_selected(), "interruptible preparation did not start")
cancel_job(downloader._active_job, 0, true)

for _, stage in ipairs({ "source", "images", "cover" }) do
    local dl = {
        book = { title = "Book", cover = "https://example.com/cover.jpg" },
        chapters = chapters, total = 2, index = stage == "cover" and 3 or 1,
        selected = {}, bodies = {}, state = {}, assets = {}, failed = {},
        standby_guard = true, trapper = trapper, workspace = {},
        resumable = true, completed = {}, completed_count = 0,
        workspace_verified = true, footnotes_done = true,
        on_complete = function(ok, reason)
            expect(not ok and reason == "cancelled", "cancel was reported as a failure")
            completion_calls = completion_calls + 1
        end,
    }
    if stage == "images" then dl.current = { chapter = chapters[1], xhtml = "body" } end
    if stage == "cover" then dl.selected = chapters end
    downloader._active_job = dl
    downloader:_beginStandby()
    downloader:_ensureProgressDialog(dl)
    expect(dialog.options.description and dialog.options.description:find("resume", 1, true),
        "full-book progress did not explain cancellation and resume")
    trapper:wrap(function()
        if stage == "images" then downloader:_finishChapter(dl) else downloader:_step(dl) end
    end)
    cancel_job(dl, 0)
end
expect(completion_calls == 3, "network-stage cancellation duplicated completion")

local transferred = {
    book = { book_id = "book", token = "stale" }, chapters = chapters, total = 2, index = 1,
    selected = {}, bodies = {}, state = {}, assets = {}, failed = {},
    standby_guard = true, trapper = trapper,
}
downloader._active_job = transferred
downloader:_beginStandby()
downloader:_ensureProgressDialog(transferred)
trapper:wrap(function() downloader:_step(transferred) end)
resumed({ xhtml = "<p>source</p>", state = { css = "body{}" },
    book = { book_id = "book", psvts = "fresh" } })
expect(child_pending and transferred.state.css == "body{}"
    and transferred.book.psvts == "fresh" and transferred.book.token == nil,
    "source result lost CSS/session changes or retained stale credentials")
resumed({ xhtml = "<p>final</p>", assets = {}, state = { css = "body{}" } })
expect(transferred.bodies["1"] == "<p>final</p>" and transferred.index == 2
    and #transferred.selected == 1, "finalized child result was not saved in the parent")
dialog.options.buttons[1][1].callback()
downloader:_step(transferred)

-- A successful child must clear its dismiss callback before local work begins.
local dl = { book = {}, total = 1, trapper = trapper }
downloader:_ensureProgressDialog(dl)
local child_value
trapper:wrap(function()
    child_value = downloader:_runInterruptible(dl, function() return "unused" end)
end)
resumed("result")
expect(child_value == "result" and dialog.dismiss_callback == nil,
    "finished child left a stale coroutine cancellation callback")

dl.trapper = { dismissableRunInSubprocess = function() return false end }
local worker_ok, worker_err = pcall(downloader._runInterruptible, downloader, dl, function() end)
expect(not worker_ok and tostring(worker_err):find("could not start download worker", 1, true)
    and not dl.cancelled, "worker launch failure was mistaken for user cancellation")

local owned, other = function() end, function() end
downloader._active_job = { on_complete = other }
downloader._pending_start = { options = { on_complete = owned } }
expect(downloader:cancelRequest(owned) and not downloader._pending_start
    and not downloader._active_job.cancelled, "queued reading cancellation touched another job")
downloader._scheduled_start = { pending = { options = { on_complete = owned } } }
expect(downloader:cancelRequest(owned) and not downloader._scheduled_start, "scheduled reading survived cancellation")
local owned_job = { on_complete = owned }
downloader._active_job = owned_job
expect(downloader:cancelRequest(owned) and owned_job.cancelled, "active reading survived cancellation")
expect(not downloader:cancelRequest(other), "unknown request cancelled another job")
local ReadClient = require('weread.lib.download_read_client')
local original_wrap, wrapped, wraps = ReadClient.wrap, {}, 0
ReadClient.wrap = function(client)
    expect(client == downloader.client, 'batch worker received an unrelated transport')
    wraps = wraps + 1
    return wrapped
end
local worker = { dismissableRunInSubprocess = function(_self, callback) return true, callback() end }
local before_client = downloader.client
local value = downloader:_runInterruptible({ trapper = worker, total = 2 }, function(client)
    expect(client == wrapped, 'batch source task bypassed pacing')
    return 'batch result'
end)
expect(value == 'batch result' and wraps == 1 and downloader.client == before_client, 'batch worker changed the shared UI client')
downloader:_runInterruptible({ trapper = worker, total = 1 }, function(client)
    expect(client == before_client and wraps == 1, 'single-chapter task was unnecessarily paced')
end)
downloader:_runInterruptible({ total = 2 }, function(client)
    expect(client == before_client and wraps == 1, 'legacy foreground fallback acquired a sleeping client')
end)
expect(not pcall(downloader._runInterruptible, downloader, { trapper = worker, total = 2 }, function(client)
    expect(client == wrapped, 'failed batch task bypassed pacing')
    error('synthetic batch failure', 0)
end), 'batch worker failure was hidden')
expect(downloader.client == before_client, 'failed worker changed the UI transport')
ReadClient.wrap = original_wrap
local lease_releases,lock_completions=0,0
local cache_guarded=Downloader:new{
    settings={},client={},require_login=function() return true end,
    run_online_task=function() return false end,show_info=function() end,show_transient=function() end,refresh_ui=function() end,
    operation_lock=function() return {release=function() lease_releases=lease_releases+1 end} end,
}
expect(not cache_guarded:start({book_id='900001'}, {},'book'), 'offline cache_guarded download started')
expect(lease_releases==1 and not cache_guarded._active_job,'offline exit leaked book gate')
cache_guarded.operation_lock=function() return nil,'busy' end
cache_guarded:start({book_id='900001'},{},'book',{on_complete=function(ok,reason)
    expect(not ok and reason=='cache_busy','gate rejection changed completion result');lock_completions=lock_completions+1
end})
expect(lock_completions==1 and not cache_guarded._active_job and lease_releases==1,'busy cache started or released someone else’s gate')
cache_guarded.operation_lock=function() return {release=function() lease_releases=lease_releases+1 end} end
scheduled={}
expect(cache_guarded:start({book_id='900001'},{{chapterUid=1}},'chapter',{prefetch=true}),'cache_guarded prefetch did not start')
expect(lease_releases==1 and cache_guarded._active_job.operation_lease,'scheduled prefetch did not retain gate')
cache_guarded:cancelPrefetch('synthetic_cancel')
expect(lease_releases==1,'prefetch cancellation released the gate before completion')
table.remove(scheduled,1)()
expect(lease_releases==2 and not cache_guarded._active_job,'cancelled scheduled prefetch leaked its gate')
-- Failed scoped reads cannot persist child cookie rotations; successful reads
-- report the accepted change to the owner for subsequent recovery checks.
local auth_values={cookies={wr_vid='900000',wr_skey='original'}}
local auth_settings={get=function(_,key,default) return auth_values[key] or default end,
    update_auth=function(_,fields) auth_values.cookies=fields.cookies end}
local auth_downloader=Downloader:new{settings=auth_settings,client={}}
local child_result,changed
local auth_job={reading_auth_recovery=true,book={book_id='900001'},chapters={{chapterUid=1}},
    trapper={dismissableRunInSubprocess=function() return true,child_result end},
    on_reading_auth_updated=function(before,after) changed={before,after} end}
child_result={ok=false,value='book_reading/web_expired',auth={cookies={wr_vid='900000',wr_skey='untrusted'}}}
local ok_auth,reason_auth=pcall(auth_downloader._runInterruptible,auth_downloader,auth_job,function() end)
expect(not ok_auth and reason_auth=='book_reading/web_expired' and auth_values.cookies.wr_skey=='original' and not changed,
    'failed worker overwrote login credentials')
child_result={ok=true,value='done',auth={cookies={wr_vid='900000',wr_skey='verified-read'}}}
local auth_value=auth_downloader:_runInterruptible(auth_job,function() end)
expect(auth_value=='done' and auth_values.cookies.wr_skey=='verified-read' and changed and changed[1]~=changed[2],
    'successful worker cookie rotation did not update the owner')
local native_failures=0
local native_downloader=Downloader:new{}
native_downloader._failChapter=function(_,job,err)
    native_failures=native_failures+1
    expect(job.native_failure=='auth_expired' and err:find('native_candidate/auth_expired',1,true),
        'native failure classification was lost')
end
local native_job={chapters={{chapterUid=1}},index=1}
expect(native_downloader:_retryChapterSource(native_job,'native_candidate/auth_expired\ntrace')==false
    and native_failures==1 and not native_job.chapter_source_retries,
    'expired native authorization was retried')

local same_account, selected_lease_releases, pause_notifications = true,0,0
local gated=Downloader:new{settings={auth_scope_matches=function() return same_account end},
    refresh_ui=function() end,show_transient=function() end}
local function paused_selection(failed)
    local chosen={{chapterUid=1},{chapterUid=2},{chapterUid=3}}
    local job={book={book_id='900001',bookVersion=7},source_identity={book_id='900001',book_version=7},
        state={},workspace={},separate_chapters=true,detect_expired_login=true,auth_scope={vid='900000'},
        index=3,total=3,chapters=chosen,selected={chosen[2]},selected_indices={2},completed={[2]=true},
        completed_count=1,failed=failed,operation_lease={
            release=function() selected_lease_releases=selected_lease_releases+1 end},
        on_complete=function(ok,reason)
            expect(not ok and reason=='download_cancelled','paused selection returned the wrong outcome')
            pause_notifications=pause_notifications+1
        end,
        on_selected_expired=function(candidate) return candidate==gated._active_job end}
    gated._active_job=job
    gated:_beginStandby();job.standby_guard=true
    gated:_ensureProgressDialog(job)
    gated:_retryChapterSource(job,'book_reading/web_expired')
    expect(job.awaiting_renewal and not dialog.visible and not job.standby_guard
        and gated._active_job==job and job.workspace and job.operation_lease,
        'paused selection did not preserve its private workspace or release standby')
    return job
end
local paused=paused_selection({1})
same_account=false
expect(not gated:resumePausedSelection(paused,7),'foreign account adopted the workspace')
same_account=true
expect(not gated:resumePausedSelection(paused,8),'changed version adopted the workspace')
expect(gated:resumePausedSelection(paused,7) and paused.index==1 and #paused.failed==0
    and #paused.selected==0 and paused.standby_guard and paused.completed[2],
    'resume did not reopen the earlier failed chapter while preserving completed text')
paused.index,paused.selected,paused.selected_indices=2,{paused.chapters[1]},{1}
expect(gated:_skipCompletedChapterBatch(paused) and paused.index==3
    and paused.selected[2]==paused.chapters[2] and paused.selected_indices[2]==2,
    'resumed order did not combine the retried and staged chapters')
gated:cancelJob(paused,'download_cancelled')
gated:_step(paused)
local cancelled_pause=paused_selection({})
expect(gated:cancelRequest(cancelled_pause.on_complete,'download_cancelled') and not gated._active_job
    and not cancelled_pause.workspace and not cancelled_pause.operation_lease
    and selected_lease_releases==2 and pause_notifications==2,
    'cancelling a paused selection left resources or missed its only completion')
expect(not gated:resumePausedSelection(cancelled_pause,7),
    'a stale verified version resumed an already cancelled selection')
for _,simulation in ipairs({'response','event','link','complete'}) do
    local notified,released,shown,dismissed=0,0,0,0
    local fixture=Downloader:new{settings={},is_connected=function() return false end,
        show_info=function(message)
            shown=shown+1;expect(message:find('Unfinished downloads',1,true),'paused download lost its resume entry')
        end}
    local saved={book={},pause_on_network_unavailable=true,resumable=true,workspace={sentinel=true},checkpoint_scope='local plan',
        index=2,total=3,completed_count=simulation=='complete' and 3 or 1,completed={[1]=true},standby_guard=true,
        operation_lease={release=function() released=released+1 end},
        progress_dialog={close=function() end,dismiss_callback=function() dismissed=dismissed+1 end},
        on_complete=function(ok,reason)
            notified=notified+1;expect(not ok and reason=='network_unavailable','download reported the wrong pause')
        end}
    fixture._active_job=saved;fixture:_beginStandby()
    local before=#scheduled
    if simulation=='event' then
        expect(fixture:networkDisconnected() and dismissed==1,'disconnect did not cancel an in-flight request')
        fixture:_step(saved)
        fixture:_step(saved)
    elseif simulation=='response' then
        expect(fixture:_retryChapterSource(saved,'book_reading/unavailable\ntrace')==false,'unavailable source did not stop the batch')
    elseif simulation=='link' then
        fixture:_step(saved)
    else
        expect(not fixture:networkDisconnected() and not saved.cancelled,'disconnect cancelled a completely cached batch')
        fixture:_finishJob(saved);fixture:_releaseStandby(saved)
    end
    local expected=simulation=='complete' and 0 or 1
    expect(notified==expected and shown==expected and released==1 and saved.workspace.sentinel
        and saved.completed[1] and #scheduled==before and not fixture._active_job and fixture._standby_ref==0,
        'network pause retried, skipped, or discarded a verified checkpoint')
end
do
    local notified,released,dismissed=0,0,0
    local fixture=Downloader:new{settings={},show_info=function() error('reading fallback showed a downloader error') end}
    local job={book={},reading_cached_fallback=true,index=1,total=1,completed_count=0,standby_guard=true,
        operation_lease={release=function() released=released+1 end},
        progress_dialog={close=function() end,dismiss_callback=function() dismissed=dismissed+1 end},
        on_complete=function(ok,reason)
            notified=notified+1
            expect(not ok and reason=='reading_unavailable' and not fixture._active_job,
                'disconnect did not release the reader download before offering local chapters')
        end}
    fixture._active_job=job;fixture:_beginStandby()
    expect(fixture:networkDisconnected() and dismissed==1,'foreground chapter download survived disconnect')
    fixture:_step(job);fixture:_step(job)
    expect(notified==1 and released==1 and not fixture._active_job and fixture._standby_ref==0,
        'foreground disconnect retried or leaked the download')
end
for _,field in ipairs({'_pending_start','_scheduled_start'}) do
    local notified=0
    local fixture=Downloader:new{settings={}}
    local pending={options={single_chapter=true,reading_cached_fallback=true,on_complete=function(ok,reason)
        expect(not ok and reason=='reading_unavailable','queued foreground request did not offer local fallback')
        notified=notified+1
    end}}
    fixture[field]=field=='_pending_start' and pending or {pending=pending}
    fixture:networkDisconnected()
    fixture:networkDisconnected()
    expect(notified==1 and not fixture[field],'disconnect left or repeated a queued foreground request')
end
for _,field in ipairs({'_pending_start','_scheduled_start'}) do
    for _,local_only in ipairs({false,true}) do
        local notified,notices=0,0
        local fixture=Downloader:new{settings={},show_info=function() notices=notices+1 end}
        local pending={suffix='full',options={local_only=local_only,on_complete=function(ok,reason)
            expect(not ok and reason=='network_unavailable' and not fixture[field],
                'queued full book completed before being cleared')
            notified=notified+1
        end}}
        fixture[field]=field=='_pending_start' and pending or {pending=pending}
        expect((fixture:networkDisconnected()==true)~=local_only,'wrong download was revoked during disconnect')
        expect(not fixture:networkDisconnected(),'disconnect revoked the same download twice')
        local expected=local_only and 0 or 1
        expect(notified==expected and notices==expected and (fixture[field]~=nil)==local_only,
            'disconnect started an online download or stopped a local build')
    end
end
for _,mode in ipairs({'scheduled','live','stale','background'}) do
    local worker_cancels,released,notified,shown=0,0,0,0
    local live=true
    local handle={}
    local fixture=Downloader:new{settings={},show_info=function() error('network loss showed a download error') end}
    fixture.background_worker={cancel=function(_,request,reason,immediate)
        expect(request==handle and reason=='network_unavailable' and immediate,'prefetch worker was not stopped immediately')
        worker_cancels=worker_cancels+1
    end}
    local job={prefetch=true,worker_handle=mode~='scheduled' and handle or nil,standby_guard=true,
        progress_dialog={close=function() end},operation_lease={release=function() released=released+1 end},
        promotion_current=function() return live end,
        promotion_unavailable=mode~='background' and function(reason)
            expect(reason=='reading_unavailable' and released==1 and not fixture._active_job,
                'fallback started before the old prefetch released its lease')
            shown=shown+1
        end or nil,
        on_complete=function(ok,reason)
            expect(not ok and reason=='network_unavailable','the stopped prefetch delivered a success')
            notified=notified+1
        end}
    fixture._active_job=job;fixture:_beginStandby()
    expect(fixture:networkDisconnected() and job.cancelled and not job.progress_dialog
        and not fixture:networkDisconnected(),'prefetch remained active or was stopped twice')
    if mode~='scheduled' then
        expect(released==0 and shown==0 and worker_cancels==1,'the prefetch lease was released before collection')
        if mode=='stale' then live=false end
        fixture:_applyPrefetchResult(job,{ok=true,value={path='late.epub'}})
    end
    fixture:_applyPrefetchResult(job,{ok=true,value={path='duplicate.epub'}})
    expect(released==1 and notified==1 and not fixture._active_job and fixture._standby_ref==0
        and shown==((mode=='scheduled' or mode=='live') and 1 or 0),
        'selected prefetch restored the wrong page, or leaked or repeated work')
end
print(("downloader_lifecycle_spec: %d checks"):format(checks))
