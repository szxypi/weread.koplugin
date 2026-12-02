-- An interval change must not interrupt a report that is already in flight.

package.path = "./?.lua;./?/init.lua;" .. package.path

package.preload["weread.lib.content"] = function() return {} end
package.preload["weread.lib.protocol"] = function() return {} end
package.preload["weread.lib.logger"] = function()
    return {
        scoped = function()
            local noop = function() end
            return { dbg = noop, info = noop, warn = noop, err = noop }
        end,
    }
end

local ReadReport = require("weread.lib.read_report")

local checks = 0
local function expect(condition, message)
    checks = checks + 1
    if not condition then error(message or ("check " .. checks .. " failed")) end
end

local function make_report(opts)
    opts = opts or {}
    local report = setmetatable({}, ReadReport)
    report.settings = {
        get = function(_self, key)
            if key == "read_report" then
                return { enabled = true, interval_seconds = opts.interval or 30 }
            end
        end,
    }
    report.scheduled = {}
    report.unscheduled = {}
    report.scheduler = {
        scheduleIn = function(_self, delay, fn)
            table.insert(report.scheduled, { delay = delay, fn = fn })
        end,
        unschedule = function(_self, fn)
            table.insert(report.unscheduled, fn)
        end,
    }
    report.task = opts.task
    report.job = opts.job
    report.generation = 1
    return report
end

-- Not running: there is nothing to re-arm.
local idle = make_report()
expect(idle:reschedule("interval_changed") == false,
    "an idle report should not reschedule")
expect(#idle.scheduled == 0 and #idle.unscheduled == 0,
    "an idle report touched the scheduler")

-- A job is in flight: leave it alone so it can write its result (and any
-- renewed credentials) back; the poller picks the new interval afterwards.
local task = function() end
local busy = make_report({ task = task, job = { pid = 4242 }, interval = 60 })
expect(busy:reschedule("interval_changed") == false,
    "an in-flight job must not be rescheduled")
expect(#busy.unscheduled == 0, "an in-flight job was unscheduled (would abandon it)")
expect(#busy.scheduled == 0, "an in-flight job was re-armed too early")

local poll = function() end
local receipt = { id = 'pending' }
local navigating = make_report({ task = task, job = { pid = 43, book_id = 'book', poll = poll, source_dispatch = receipt }, interval = 60 })
local job, terminated_for_navigation = navigating.job, 0
navigating.subprocess = {
    terminate = function(pid) assert(pid == 43); terminated_for_navigation = terminated_for_navigation + 1 end,
    is_done = function() return true end,
}
navigating.source_dispatch = { finish = function() error('navigation settled an unconfirmed dispatch') end }
expect(not navigating:cancel_active_report('another') and navigating.job == job and #navigating.scheduled == 0,
    'navigation interrupted an unrelated report')
expect(navigating:cancel_active_report('book') and not navigating.job and terminated_for_navigation == 1,
    'navigation left the old report running')
expect(navigating.unscheduled[1] == poll and #navigating.unscheduled == 1
    and navigating.scheduled[1].fn == task and navigating.scheduled[1].delay == 60 and #navigating.scheduled == 1,
    'navigation did not restore exactly one periodic tick')
expect(not navigating:cancel_active_report('book') and navigating.generation == 1 and navigating.task == task,
    'a repeated handoff changed the periodic report')

-- Only waiting: re-arm the pending tick with the new interval.
local waiting = make_report({ task = task, interval = 60 })
expect(waiting:reschedule("interval_changed") == true,
    "a waiting report should be rescheduled")
expect(#waiting.unscheduled == 1 and waiting.unscheduled[1] == task,
    "the pending tick was not unscheduled")
expect(#waiting.scheduled == 1, "the pending tick was not re-armed")
expect(waiting.scheduled[1].delay == 60, "the tick was not re-armed with the new interval")
expect(waiting.scheduled[1].fn == task, "the tick was re-armed with a different task")

-- The lower bound still applies.
local clamped = make_report({ task = task, interval = 5 })
clamped:reschedule("interval_changed")
expect(clamped.scheduled[1].delay == 10, "the interval lower bound was not applied")

local disconnected = make_report({ task = task, interval = 60 })
disconnected.resolve_target = function() return 'book', 'A book', 'current_document' end
local old_poll = function() end
disconnected.job = { pid = 42, poll = old_poll, source_dispatch = { id = 'pending' } }
local terminated, cancelled = 0, nil
disconnected.subprocess = {
    terminate = function(pid) assert(pid==42);terminated=terminated+1 end,
    is_done = function() return true end,
}
local prepare = function() end
disconnected.preparation = { callback = prepare }
disconnected.cancel_position_preparation = function(callback)
    assert(not disconnected.preparation)
    cancelled = callback
end
disconnected.source_dispatch = { finish = function() error('network loss settled an unconfirmed dispatch') end }
disconnected:on_network_disconnected()
expect(disconnected:status().running and disconnected:status().state=='offline' and not disconnected.task
    and not disconnected.job and terminated==1 and cancelled==prepare, 'disconnect kept a periodic worker or preparation live')
expect(#disconnected.scheduled==0 and disconnected.unscheduled[1]==task and disconnected.unscheduled[2]==old_poll,
    'offline report kept waking the reader')
disconnected:on_network_disconnected()
expect(disconnected:maybe_start('resume') and not disconnected.task and terminated==1,
    'an offline resume or duplicate event re-armed reporting')
disconnected:on_network_connected();disconnected:on_network_connected()
expect(disconnected.task and disconnected.task~=task and #disconnected.scheduled==1 and disconnected.scheduled[1].delay==60,
    'reconnect did not start exactly one fresh interval')
disconnected:on_network_disconnected();disconnected:stop('explicit_stop');disconnected:on_network_connected()
expect(not disconnected.task and not disconnected:status().running and #disconnected.scheduled==1,
    'reconnect restarted a report stopped by the reader')
idle:on_network_disconnected();idle:on_network_connected()
expect(not idle:status().running and #idle.scheduled==0, 'network changes enabled an idle report')

print(("read_report_reschedule_spec: %d checks"):format(checks))
