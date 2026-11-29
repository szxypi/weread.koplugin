local M={}

-- Keep the exact queue token which was present when showing the readback.
-- Only a known result matching the original request can satisfy the intent.
function M.capture(queue,book_id,before,desired,observed)
    if type(desired)~='boolean' or observed~=desired then return end
    local entry=queue:get(book_id)
    if entry and entry.phase=='dispatching' and entry.before==before and entry.desired==desired then return entry end
end

return M
