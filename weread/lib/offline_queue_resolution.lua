local M={}

-- Keep the exact queue token which was present when showing the readback.
-- Only a known result matching the original request can satisfy the intent.
function M.capture(queue,book_id,before,desired,observed,queue_token)
    if type(desired)~='boolean' or observed~=desired then return end
    local entry=queue:get(book_id)
    if entry and entry.phase=='dispatching' and entry.desired==desired
        and (queue_token and entry.id==queue_token or not queue_token and entry.before==before) then return entry end
end

return M
