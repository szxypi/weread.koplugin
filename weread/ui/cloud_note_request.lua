-- The same editors can belong to a reader selection, a note list, or Offline
-- changes. Track only their cloud actions, leaving local editors alone.
local M={}
M.interrupted='Connection interrupted. Saved drafts are kept. Check unfinished submissions in Offline changes.'

function M.track(ctx,cancel)
    local host=ctx.host
    local requests=host._cloud_note_requests or {}
    host._cloud_note_requests=requests
    requests[ctx]=cancel
end

function M.clear(ctx)
    local host=ctx.host
    local requests=host._cloud_note_requests
    if not requests then return end
    requests[ctx]=nil
    if not next(requests) then host._cloud_note_requests=nil end
end

function M.network_disconnected(host)
    local requests=host._cloud_note_requests
    if not requests then return end
    host._cloud_note_requests=nil
    for ctx,cancel in pairs(requests) do cancel(ctx) end
end

return M
