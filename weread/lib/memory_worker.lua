-- Bounded subprocess results travel only through a pipe. No credential files,
-- log output, blocking EOF reads, or network requests on the UI event loop.
local Worker = {}
Worker.__index = Worker
local LIMIT = 65536
local ACTIVE_POLL, IDLE_POLL, READS_PER_TICK = 0.02, 0.2, 4
local STREAM_ACTIVE_POLL = 0.004

local function runner()
    local util = require("ffi/util")
    local ffi = require("ffi")
    return {
        run = function(callback)
            return util.runInSubProcess(function(_pid, fd) callback(fd) end, true)
        end,
        write = function(fd, bytes, keep_open)
            local offset = 0
            -- Keep the string live while advancing a pointer into it. A short
            -- write must not copy the entire remaining payload on each retry.
            local pinned = { bytes }
            local data = ffi.cast('const char *', pinned[1])
            while offset < #bytes do
                local n = tonumber(ffi.C.write(fd, data + offset, #bytes - offset))
                if n > 0 then offset = offset + n
                elseif n >= 0 or ffi.errno() ~= ffi.C.EINTR then break end
            end
            if not keep_open then ffi.C.close(fd) end
            return offset == #pinned[1]
        end,
        read = function(fd)
            local size = util.getNonBlockingReadSize(fd)
            if size == nil then return nil end
            size = math.min(size, LIMIT + 1)
            if size == 0 then return "" end
            local buffer = ffi.new("char[?]", size)
            local n = tonumber(ffi.C.read(fd, buffer, size))
            if n < 0 then return nil end
            return ffi.string(buffer, n)
        end,
        close = function(fd) ffi.C.close(fd) end,
        done = util.isSubProcessDone,
        terminate = function(pid)
            util.terminateSubProcess(pid)
            -- Immediate cancellation may precede the child's setpgid().
            if not util.isSubProcessDone(pid) then ffi.C.kill(pid, 9) end
        end,
    }
end

function Worker:new(options)
    local limit = options.max_bytes or LIMIT
    local timeout = options.timeout or 75
    assert(type(limit) == "number" and limit >= LIMIT and limit <= 8 * 1024 * 1024 and limit % 1 == 0,
        "invalid memory worker capacity")
    assert(type(timeout) == "number" and timeout >= 1 and timeout <= 3600 and timeout % 1 == 0,
        "invalid memory worker timeout")
    return setmetatable({ scheduler = assert(options.scheduler), codec = options.codec,
        runner = options.runner or runner(), now = options.now or os.time, limit = limit, timeout = timeout,
        first_poll = options.fast_start and ACTIVE_POLL or IDLE_POLL }, self)
end

function Worker:_collect(job, collected)
    if self.runner.done(job.pid) then
        if collected then collected() end
        return
    end
    self.scheduler:scheduleIn(0.2, function() self:_collect(job, collected) end)
end

-- A caller that needs to inspect the child's writes can wait for its exit.
function Worker:cancel(collected)
    local job = self.job
    if not job then
        if collected then collected() end
        return
    end
    self.job = nil
    self.scheduler:unschedule(job.poll)
    job.poll = nil
    self.runner.terminate(job.pid)
    self.runner.close(job.fd)
    self:_collect(job, collected)
end

function Worker:_start(produce, receive, complete, active_poll)
    self:cancel()
    active_poll = active_poll or ACTIVE_POLL
    local ok, pid, fd = pcall(self.runner.run, produce)
    if not ok or type(pid) ~= "number" or type(fd) ~= "number" then return false end
    local job = { pid = pid, fd = fd, started = self.now() }
    self.job = job
    local pending
    local function consume(callback, chunk)
        local accepted, result = pcall(callback, chunk)
        if not accepted or not result then return false end
        pending = type(result) == 'function' and result or nil
        return true
    end
    job.poll = function()
        if self.job ~= job then return end
        local received = false
        for _ = 1, READS_PER_TICK do
            local chunk, valid
            if pending then
                received = true
                valid = consume(pending)
            else
                chunk = self.runner.read(job.fd)
                valid = chunk ~= nil
                if valid and #chunk > 0 then
                    received = true
                    valid = consume(receive, chunk)
                end
            end
            if self.job ~= job then return end
            local done = self.runner.done(job.pid)
            local timed_out = self.now() - job.started > self.timeout
            if not valid or timed_out then
                self:cancel()
                complete(false, valid and 'worker_timeout' or nil)
                return
            elseif chunk == '' then
                if done then
                    self.runner.close(job.fd)
                    self.job = nil
                    complete(true)
                    return
                end
                break
            end
        end
        -- Drain active pipes promptly, but allow input and paint between bursts.
        self.scheduler:scheduleIn(received and active_poll or IDLE_POLL, job.poll)
    end
    self.scheduler:scheduleIn(self.first_poll, job.poll)
    return true
end

-- A streaming caller validates its own records and completion marker. The
-- worker closes the pipe even if the producer fails between records.
-- A receiver can return a continuation for buffered work. Each continuation
-- uses one read slot and the worker still honors cancellation and timeouts.
function Worker:start_stream(produce, receive, complete)
    return self:_start(function(output)
        pcall(produce, function(bytes) return self.runner.write(output, bytes, true) end)
        self.runner.close(output)
    end, receive, complete, STREAM_ACTIVE_POLL)
end

-- Optional progress carries exact integer steps on the same anonymous pipe.
-- Quantize the frequency, not the reported value, to at most 101 frames.
-- On timeout the callback receives nil and a separate worker_timeout reason.
function Worker:start(task, callback, on_progress, progress_max)
    local codec = assert(self.codec)
    local streaming = type(on_progress) == 'function'
    if progress_max == nil then progress_max = 100 end
    assert(type(progress_max) == 'number' and progress_max >= 1 and progress_max <= 20000
        and progress_max % 1 == 0, 'invalid memory worker progress limit')
    local progress_digits = #tostring(progress_max)
    local function bucket(value)
        if value < 1 then return value end
        return math.max(1, math.floor(value * 100 / progress_max))
    end
    local chunks, size, prefix, last_progress = {}, 0, '', -1
    local result_started = not streaming
    return self:_start(function(output)
        local last = -1
        local function report(value)
            if not streaming or type(value) ~= 'number' or value % 1 ~= 0
                or value < 0 or value > progress_max or bucket(value) <= last then return end
            last = bucket(value)
            self.runner.write(output, 'p' .. tostring(value) .. '\n', true)
        end
        local success, value
        if streaming then success, value = pcall(task, report)
        else success, value = pcall(task) end
        local encoded, bytes = pcall(codec.json_encode, codec,
            success and value or { error = "worker_failed" })
        if not encoded or type(bytes) ~= "string" or #bytes > self.limit then bytes = '{"error":"worker_failed"}' end
        -- The marker can travel separately: the parent already accepts
        -- fragmented frames. Avoid copying an entire large result to prepend it.
        if streaming and not self.runner.write(output, 'r', true) then
            self.runner.close(output)
            return
        end
        self.runner.write(output, bytes)
    end, function(chunk)
        if not result_started then
            local job = self.job
            prefix = prefix .. chunk
            while #prefix > 0 do
                local marker = prefix:sub(1,1)
                if marker == 'r' then
                    result_started = true
                    chunk, prefix = prefix:sub(2), ''
                    break
                end
                if marker ~= 'p' then return false end
                local at = prefix:find('\n', 1, true)
                if not at then return #prefix <= progress_digits + 1 end
                local raw = prefix:sub(2,at-1)
                local value = #raw <= progress_digits and raw:match('^%d+$') and tonumber(raw)
                if not value or tostring(value) ~= raw or value > progress_max or bucket(value) <= last_progress then return false end
                last_progress = bucket(value)
                prefix = prefix:sub(at+1)
                pcall(on_progress,value)
                if self.job ~= job then return false end
            end
            if not result_started then return true end
        end
        size = size + #chunk
        if size > self.limit then return false end
        if #chunk > 0 then chunks[#chunks + 1] = chunk end
        return true
    end, function(success, reason)
        local parsed, value
        if success and result_started then
            parsed, value = pcall(codec.json_decode, codec, table.concat(chunks))
        end
        chunks = nil
        callback(parsed and type(value) == "table" and value or nil, reason)
    end)
end

return Worker
