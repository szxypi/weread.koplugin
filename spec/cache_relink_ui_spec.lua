package.path = "./?.lua;" .. package.path

local scheduled, shown, worker
package.preload["ui/uimanager"] = function()
    return {
        show = function(_self, widget) shown = widget end,
        close = function(_self, widget) if shown == widget then shown = nil end end,
        scheduleIn = function(_self, _, callback) scheduled[#scheduled + 1] = callback end,
        unschedule = function(_self, callback)
            for i = #scheduled, 1, -1 do
                if scheduled[i] == callback then table.remove(scheduled, i) end
            end
        end,
    }
end
package.preload["ui/widget/confirmbox"] = function()
    return { new = function(_self, widget) return widget end }
end
package.preload["weread.lib.plugin_util"] = function()
    return {
        tr = function(value) return value end,
        T = function(value, ...) local args = { ... }; return (value:gsub("%%(%d+)", function(n) return args[tonumber(n)] end)) end,
    }
end
package.preload["weread.lib.memory_worker"] = function()
    return { new = function()
        worker = {
            start = function(self, task, complete)
                self.deliver = function() complete(task()) end
                return true
            end,
            cancel = function(self) self.cancelled = true end,
        }
        return worker
    end }
end

local rows, reads, attempted
package.preload["weread.lib.cache_relink"] = function()
    return {
        plan = function(opts)
            reads = reads + 1
            assert(opts.root == opts.settings.cache_dir)
            return rows
        end,
        apply = function(opts, batch)
            assert(opts.root == opts.settings.cache_dir and #batch == 1)
            attempted[#attempted + 1] = batch[1].book_id
            if batch[1].book_id == "2" then return 0, 1 end
            return 1, 0
        end,
    }
end

local Relink = require("weread.ui.cache_relink")
local function host()
    scheduled, shown, attempted, reads = {}, nil, {}, 0
    rows = { { book_id = "1" }, { book_id = "2" } }
    local view = {
        settings = { cache_dir = "/new/downloads", account_state_scope = function(self) return self.owner end,
            owner = "fixture" },
        client = {},
        runOnlineTask = function() error("offline recovery entered an online task") end,
    }
    function view:showBusy(_, cancel) self.busy_message = { cancel = cancel } end
    function view:closeBusy() self.busy_message = nil end
    function view:showInfo(text) self.info = text end
    function view:refreshShelfCacheIndicators() self.refreshed = true end
    function view:refreshCacheManagement(text) self.summary = text end
    return view
end

local view = host()
assert(Relink.start(view, view.settings.cache_dir))
assert(reads == 0 and not shown and #attempted == 0, "archive inspection must start in the worker")
worker.deliver()
assert(reads == 1 and shown.ok_text == "Restore links" and #attempted == 0)
shown.ok_callback()
assert(#attempted == 0 and #scheduled == 1, "applying must yield to the UI between books")
table.remove(scheduled, 1)()
assert(#attempted == 1 and #scheduled == 1 and view.busy_message)
table.remove(scheduled, 1)()
assert(table.concat(attempted, ",") == "1,2" and view.refreshed and view.summary:find("1 book", 1, true))
assert(not view.busy_message and not view._cache_relink)

view = host()
Relink.start(view, view.settings.cache_dir)
worker.deliver()
local stale = shown.ok_callback
view.settings.owner = "other"
stale()
assert(#scheduled == 0 and #attempted == 0 and not view._cache_relink, "an old confirmation wrote to another account")

view = host()
Relink.start(view, view.settings.cache_dir, "Changed directory")
view.busy_message.cancel()
assert(worker.cancelled and not view._cache_relink)
worker.deliver()
assert(not shown and #attempted == 0, "a cancelled worker offered restoration")
view = host()
Relink.start(view, view.settings.cache_dir, "Changed directory")
rows = {}
worker.deliver()
assert(view.info == "Changed directory" and not shown and #attempted == 0)
print("PASS offline download relink confirmation, cancellation, and owner changes")
