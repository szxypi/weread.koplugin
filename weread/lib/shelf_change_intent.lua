-- Bounded identity of a persisted change for handoff between menus and services.
local M={}

function M.project(record,kind)
    if type(record)~='table' or type(record.id)~='string' or type(record.revision)~='number'
        or (record.phase~='prepared' and record.phase~='pending') then return nil end
    local metadata=record.metadata
    local book_id,desired,before
    if kind=='membership' then
        book_id,desired=record.book_id,record.operation=='add'
        before=not desired
    elseif type(metadata)=='table' then
        book_id,desired,before=metadata.book_id,metadata.desired,metadata.before
        if kind=='flag' then kind=metadata.kind end
    end
    if type(book_id)~='string' or type(desired)~='boolean'
        or (type(before)~='boolean' and not (kind=='pinned' and before=='missing')) then return nil end
    return {kind=kind,book_id=book_id,desired=desired,before=before,id=record.id,
        phase=record.phase,revision=string.format('%.0f',record.revision),queue_token=record.queue_token}
end

function M.matches(record,expected)
    local kind=expected.kind
    local actual=M.project(record,(kind=='pinned' or kind=='private') and 'flag' or kind)
    return actual and actual.kind==kind and actual.book_id==expected.book_id
        and actual.id==expected.id and actual.phase==expected.phase and actual.revision==expected.revision
        and actual.before==expected.before and actual.desired==expected.desired and actual.queue_token==expected.queue_token
end

return M
