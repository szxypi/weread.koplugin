-- Background-only preflight, single dispatch and independent readback. A
-- receipt never substitutes for observing the exact expected personal set.
local Access=require('weread.lib.native_read_access')
local Thoughts=require('weread.lib.my_cloud_thoughts')
local Contract=require('weread.lib.thought_edit_contract')
local Auth=require('weread.lib.native_authorization')
local M={}
local function current(settings,selected)
    return not selected.renewal_pending and Access.matches(settings,selected)
end
function M.observe(client,settings,selected,book)
    if not current(settings,selected) then error('thought_edit/login',0) end
    return Thoughts.fetch(client,book,{native=selected},{recover_auth=true,report_temporary=true})
end
function M.preview(client,settings,selected,input,library)
    local snapshot=M.observe(client,settings,selected,input.book_id)
    local marks,metadata,direct_version,source_format
    local reference=input.reference
    if input.operation=='create' then
        local auth=Auth:new(client,{expected_vid=selected.scope.vid,is_current=function() return current(settings,selected) end})
        local ok,result=pcall(function()
            if reference.selection then
                if require('weread.lib.native_direct_path').contains(settings,input.source_file) then
                    local checked,why,version,format=require('weread.lib.native_direct_reference').verify(client,settings,selected,reference,
                        input.source_file,function() return current(settings,selected) end,nil,input.draft~=nil,library)
                    if not checked then error(why=='auth_expired' and 'native_direct/auth_expired'
                        or why=='web_expired' and 'source_currentness/web_expired'
                        or why=='transport' and 'thought_edit/source_transport' or 'thought_edit/source',0) end
                    if not require('weread.lib.native_position_protocol').integer(version,0,2147483647) then error('thought_edit/source',0) end
                    reference=checked
                    direct_version,source_format=version,format
                else
                    local book=settings:get_book(input.book_id)
                    if not book then error('thought_edit/source',0) end
                    book.chapters=require('weread.lib.library_db'):new(settings):getChapters(input.book_id)
                    local checked,format=require('weread.lib.selection_reference').verify(reference,book,input.source_file)
                    if not checked or format~='web_xhtml' and format~='web_txt' then error('thought_edit/source',0) end
                    local source=require('weread.lib.source_currentness')
                    local access=source.capture(settings)
                    if not access or not access.web or access.web.cookies.wr_vid~=selected.scope.vid then error('thought_edit/source_access',0) end
                    if require('weread.lib.my_cloud_marks').id(input.book_id) then source.fetch(client,checked.source,access,format)
                    elseif format=='web_txt' then source.fetch_cb_txt(client,checked.source,access)
                    else source.fetch_cb(client,checked.source,access) end
                end
            else marks=auth:read_my_cloud_marks(selected.credentials,input.book_id) end
            metadata=auth:read_book_metadata(selected.credentials,input.book_id)
            if direct_version~=nil then
                for _,key in ipairs({'bookVersion','version'}) do
                    if metadata[key]~=nil and metadata[key]~=direct_version then error('thought_edit/source',0) end
                end
                if metadata.bookVersion==nil and metadata.version==nil then error('thought_edit/source',0) end
                if direct_version==0 and source_format=='web_txt' and metadata.format~='txt' then error('thought_edit/source',0) end
            elseif marks and metadata.format=='txt' then
                -- The source is an existing highlight read from this book.
                source_format='web_txt'
            end
        end)
        auth:cancel();if not ok then error(result,0) end
    end
    local plan=Contract.make(client,snapshot,input.operation,reference,input.content,marks,metadata,selected.scope.vid,source_format)
    plan.source_format=source_format
    return plan
end
function M.expired(reason)
    return reason==Thoughts.EXPIRED or reason=='native_auth/my_marks/http_401' or reason=='native_auth/metadata/http_401'
        or reason=='native_direct/auth_expired'
end
function M.source_login(reason)
    return reason=='thought_edit/source_access' or reason=='source_currentness/web_expired'
end
function M.temporary(reason)
    return reason==Thoughts.TEMPORARY or reason=='source_currentness/transport' or reason=='thought_edit/source_transport'
        or Auth.read_error(reason,'my_marks','metadata')=='temporary'
end
function M.same(a,b)
    if not Contract.validate_metadata(a) or not Contract.validate_metadata(b) then return false end
    for k,v in pairs(a) do if b[k]~=v then return false end end
    return true
end
function M.run(client,settings,selected,input,record,store,options)
    options=options or {};local attempted=false
    local now=options.now or os.time
    local function owns()
        local clock=now()
        return (not options.started or clock>=options.started) and (not options.deadline or clock<=options.deadline)
            and current(settings,selected) and store:owns(record)
    end
    local out={kind='unconfirmed',attempted=false}
    if not owns() then out.kind='login';return out end
    local ok,plan=pcall(M.preview,client,settings,selected,input,store.library)
    if not ok then out.kind=M.expired(plan) and 'login' or M.source_login(plan) and 'source_login' or 'changed';return out end
    if not M.same(plan.metadata,record.metadata) or not Contract.validate_body(input.operation,plan.body,plan.source_format)
        or Contract.body_hash(plan.body)~=record.metadata.request_hash then out.kind='changed';return out end
    if plan.metadata.before_hash==plan.metadata.after_hash then out.kind='noop';out.snapshot=plan.snapshot;return out end
    local auth=Auth:new(client,{expected_vid=selected.scope.vid,is_current=owns})
    -- Claim commits with SQLite synchronous=FULL before a possible network
    -- write. No caller, worker restart, cancellation or retry can claim twice.
    pcall(auth.write_my_thought,auth,selected.credentials,input.operation,plan.body,function()
        if not owns() or not store:claim(record) then error('thought_edit/replaced',0) end
        attempted=true
    end,plan.source_format)
    auth:cancel();out.attempted=attempted
    if not attempted then out.kind='unavailable';return out end
    local sleep=options.sleep or function(seconds) require('socket').sleep(seconds) end
    for attempt=1,3 do
        if not owns() then return out end
        if attempt>1 then sleep((attempt-1)*0.5) end
        local observed,snapshot=pcall(M.observe,client,settings,selected,input.book_id)
        if observed and owns() then
            out.snapshot=snapshot
            local checked,confirmed=pcall(Contract.check,snapshot,record.metadata)
            if checked and confirmed then out.kind='confirmed';return out end
        end
    end
    return out
end
return M
