-- Automatic retries are tied to the original account and unsent queue entry.
local UI = require('ui/uimanager')
local Retry = {}
Retry.__index = Retry

function Retry:new(options)
    return setmetatable(options, self)
end

function Retry:clear(host)
    local retry = host[self.key]
    host[self.key] = nil
    if retry and retry.timer then UI:unschedule(retry.timer) end
end

function Retry:scheduled(host)
    local retry = host[self.key]
    return retry and retry.timer ~= nil
end

function Retry:begin_pump(host, force)
    local retry = host[self.key]
    if not retry then return true end
    if retry.timer then
        if force ~= true then return false end
        UI:unschedule(retry.timer)
        retry.timer = nil
    end
    retry.waiting_ui = nil
    return true
end

function Retry:matches(host, retry)
    if not host.library_db or host.library_db:accountKey() ~= retry.account then return false, 'account' end
    local entry, err = self.get(host, retry.book_id)
    return entry and entry.id == retry.id and entry.phase == 'queued', err
end

function Retry:schedule(host, account, entry)
    if type(entry) ~= 'table' or entry.phase ~= 'queued' or type(entry.id) ~= 'string' then return end
    local retry = host[self.key]
    if not retry or retry.account ~= account or retry.id ~= entry.id or retry.book_id ~= entry.book_id then
        self:clear(host)
        retry = {account=account, id=entry.id, book_id=entry.book_id, attempts=0}
        host[self.key] = retry
    end
    if retry.timer then return end
    if retry.attempts >= 2 then
        if not retry.notified and host.showTransientInfo then
            retry.notified = true
            self.exhausted(host)
        end
        return
    end
    retry.attempts = retry.attempts + 1
    local function timer()
        if host[self.key] ~= retry or retry.timer ~= timer then return end
        retry.timer = nil
        local matches, err = self:matches(host, retry)
        if err or not matches then
            self:clear(host)
            if not err then self.pump(host) end
            return
        end
        if not self.pump(host) and self.blocked(host) and host[self.key] == retry then
            retry.waiting_ui = true
        end
    end
    retry.timer = timer
    UI:scheduleIn(retry.attempts == 1 and 30 or 60, timer)
end

function Retry:resume(host)
    local retry = host[self.key]
    if not retry or not retry.waiting_ui or retry.wake_scheduled then return end
    retry.wake_scheduled = true
    UI:nextTick(function()
        retry.wake_scheduled = nil
        if host[self.key] ~= retry or not retry.waiting_ui then return end
        local matches, err = self:matches(host, retry)
        if err or not matches then self:clear(host); return end
        self.pump(host)
    end)
end

return Retry
