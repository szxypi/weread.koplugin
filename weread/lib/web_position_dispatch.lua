-- The reader owns the source guard and journal. The worker handles the Web
-- exchange and all confirmation reads for one already authorized position.
local Gate=require('weread.lib.native_position_guard')
local Web=require('weread.lib.web_authorization')
local Worker=require('weread.lib.memory_worker')
local M={}

local function unavailable(kind,error)
    return {error=error,error_kind=kind,enter_attempted=false,report_attempted=false}
end

function M.start(report,book_id,position,plan,current,owns,done)
    if report.job or report.preparation or report.position_job or report.offline_time_transfer then
        done(true,false,unavailable('busy','read_report_busy'));return
    end
    local settings=report.settings
    local captured,auth=pcall(Web.capture,settings)
    if not captured then done(true,false,unavailable('position','source_authentication_unavailable'));return end
    local mapped,gate=pcall(Gate.new,Gate)
    if not mapped or not gate then done(true,false,unavailable('position','source_position_unavailable'));return end
    local made,worker=pcall(Worker.new,Worker,{scheduler=report.scheduler,codec=report.client,fast_start=true})
    if not made or not worker then
        gate:close();done(true,false,unavailable('position','source_position_unavailable'));return
    end
    local fingerprint=report:_auth_fingerprint()
    local context=report:_context_fingerprint(book_id)
    local function live()
        -- Once the position POST has started, the old viewport is allowed to
        -- leave. Acknowledging it must not discard the page the reader turns to.
        return current() and report:_auth_fingerprint()==fingerprint
            and (gate:position_started() or plan.is_current())
    end
    if not live() or not plan.before_send() then
        gate:close();done(true,false,unavailable('position','source_position_changed'));return
    end
    local job={};report.position_job=job
    local function cancel()
        if report.position_job~=job then return false end
        report.position_job=nil
        gate:close();worker:cancel();report.scheduler:unschedule(job.poll)
        return true
    end
    local function uncertain()
        done(true,false,{error='upload_readback_unconfirmed',error_kind='unconfirmed'})
    end
    local function check()
        if report.position_job~=job then return end
        if not live() or not owns() then if cancel() then uncertain() end;return end
        return true
    end
    job.poll=function()
        if check() then report.scheduler:scheduleIn(.25,job.poll) end
    end
    local called,started=pcall(worker.start,worker,function()
        local function authorized()
            if not gate:valid() then return false end
            local ok,disk=pcall(Web.primary,settings)
            return ok and disk.revision==auth.revision and owns()
        end
        -- These are separate from the parent's functions that touch CRE.
        local frozen={transport=plan.transport,position=position,source_position=plan.source_position,
            basis=plan.basis,initial_remote=plan.initial_remote,is_current=authorized,before_send=function(phase)
                if not authorized() then return false end
                if phase=='position' then return gate:begin_position() end
                return true
            end}
        report._position_worker,report._no_persist=true,true
        report.library_db=nil
        local request=report.client.request
        report.client.request=function(client,options)
            options.persist_response_cookies=false
            return request(client,options)
        end
        local accepted,outcome=report:upload_position(book_id,position,0,frozen)
        local remaining=2
        while not accepted and outcome.confirmation and remaining>0 and authorized() do
            remaining=remaining-1
            require('socket').sleep(1)
            if not authorized() then break end
            local confirmed,result=report:confirm_position(outcome.confirmation)
            outcome.confirmation=nil
            for key,value in pairs(result) do outcome[key]=value end
            outcome.error,outcome.error_kind=result.error,result.error_kind
            accepted=confirmed
        end
        outcome.confirmation=nil
        return {accepted=accepted,outcome=outcome}
    end,function(result)
        if report.position_job~=job then return end
        local valid=live() and owns() and Web.current(settings,auth)
        cancel()
        if not valid or type(result)~='table' or type(result.accepted)~='boolean'
            or type(result.outcome)~='table' then uncertain();return end
        local outcome=result.outcome
        if type(outcome.book)=='table' and outcome.book.book_id==book_id
            and report:_context_fingerprint(book_id)==context then
            pcall(report._persist_context,report,book_id,outcome.book)
        end
        done(true,result.accepted,outcome)
    end)
    if not called or not started then
        if cancel() then done(true,false,unavailable('position','source_position_unavailable')) end
        return
    end
    if report.position_job==job then report.scheduler:scheduleIn(.25,job.poll) end
    return cancel,check
end

return M
