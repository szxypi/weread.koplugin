package.path='./?.lua;'..package.path
local state
package.preload['ui/uimanager']=function() return {show=function() end,close=function() end,nextTick=function(_self,fn) fn() end} end
package.preload['ui/widget/confirmbox']=function() return {new=function(_self,value) return value end} end
package.preload['ui/widget/buttondialog']=function() return {new=function(_self,value) return value end} end
package.preload['ui/widget/pathchooser']=function() return {new=function(_self,value) return value end} end
package.preload['ffi/util']=function() return {template=function(text,value) return (text:gsub('%%1',value)) end} end
package.preload['weread.lib.plugin_util']=function() return {tr=function(value) return value end} end
local receipt={book_id='CB_synthetic',before_members_digest=string.rep('a',64),protected_digest=string.rep('b',64)}
package.preload['weread.lib.native_read_access']=function() return {capture=function() return not state.no_access and {scope={vid='900000',epoch=1}} end,
    matches=function() return not state.stale end} end
package.preload['weread.lib.personal_upload']=function() return {MAX_RESULT=8*1024*1024,
    capture=function(path) local name=path:match('^/synthetic/(book%.[Tt][Xx][Tt])$') or path:match('^/synthetic/(book%.[Pp][Dd][Ff])$');if name then return {path=path,name=name,size=8} end end,
    run=function()
        if state.result.kind=='confirmed' then
            state.previous=state.record;state.record={phase='pending',receipt=receipt}
        end
        return state.result
    end,
    review=function(_client,_settings,_selected,_journal,record,guard)
        assert(record.receipt==receipt and guard())
        state.reviewed=(state.reviewed or 0)+1
        return state.result
    end,
    observation=function(snapshot,proof) return snapshot and snapshot.present==proof.book_id and 'confirmed' or 'changed' end} end
package.preload['weread.lib.personal_original']=function() return {remember=function(_host,_id,input) state.linked=input.path;return not state.fail_link end} end
package.preload['weread.lib.personal_upload_journal']=function() return {new=function() return {
    read=function() return state.record end,
    begin=function(_self,_scope,path,size)
        if state.record.phase=='pending' or state.fail_begin then return nil end
        state.record={phase='pending',path=path,size=size};return state.record
    end,
    current_intent=function(_self,_scope,record) if state.record==record or state.previous==record then return state.record end end,
    owns=function(_self,_scope,record) return state.record==record and record.phase=='pending' end,
    finish=function(_self,_scope,record)
        if state.fail_finish or state.record~=record then return false end
        state.record={phase='idle'};return true
    end} end} end
local Module=require('weread.ui.personal_upload')
local checks=0
local function expect(value,label) checks=checks+1;assert(value,label) end
local function fixture()
    state={account='one',record={phase='idle'},jobs={},saved=0,valid=true}
    local scope={vid='900000',epoch=1}
    local host={settings={get_auth_scope=function() return scope end,auth_scope_matches=function() return state.valid end},
        client={},library_db={accountKey=function() return state.account end,cacheShelf=function() state.saved=state.saved+1;return not state.fail_cache end},
        ui={file_chooser={path='/synthetic'}},discovery_epoch=0,_reader_session_gen=1,
        isNetworkConnected=function() return not state.offline end,showOffline=function() state.notice='offline' end,
        showInfo=function(_self,text) state.notice=text end,showBookshelf=function() state.opened=true end,
        showBusy=function(self,_text,cancel) self.busy_message={};state.dismiss=cancel end,
        closeBusy=function(self) self.busy_message=nil end,applyShelfSnapshot=function() state.applied=true end,
        personal_upload_worker={start=function(_self,task,callback) if state.fail_start then return false end;state.jobs[#state.jobs+1]={task=task,callback=callback};return true end,
            cancel=function() state.cancelled=true end}}
    local function choose()
        expect(Module.open(host),'chooser did not open')
        local chooser=assert(host._personal_upload_ui.chooser);chooser.onConfirm('/synthetic/book.txt')
        local dialog=assert(host._personal_upload_ui.dialog);dialog.ok_callback()
    end
    local function deliver(result) local job=state.jobs[#state.jobs];job.callback(result or job.task()) end
    state.result={kind='confirmed',put_attempted=true,notify_attempted=true,book_id='CB_synthetic',
        snapshot={members={'41','CB_synthetic'},present='CB_synthetic',books={},archive={}}}
    return host,choose,deliver
end
local host=fixture();expect(Module.open(host),'PDF chooser did not open')
host._personal_upload_ui.chooser.onConfirm('/synthetic/book.PDF')
local pdf_dialog=assert(host._personal_upload_ui.dialog)
expect(pdf_dialog.text:find('may change PDF layout or omit images',1,true),'PDF conversion warning missing')
pdf_dialog.cancel_callback();expect(state.record.phase=='idle' and #state.jobs==0,'cancelled PDF confirmation wrote upload intent')
host=fixture();expect(Module.open(host),'text chooser did not open')
host._personal_upload_ui.chooser.onConfirm('/synthetic/book.txt')
expect(not host._personal_upload_ui.dialog.text:find('may change PDF layout',1,true),'PDF warning affected another format')
host._personal_upload_ui.dialog.cancel_callback()
local test={fixture()};host=test[1];local deliver=test[3];expect(Module.open(host),'PDF success chooser did not open')
host._personal_upload_ui.chooser.onConfirm('/synthetic/book.PDF');host._personal_upload_ui.dialog.ok_callback();deliver()
expect(state.linked=='/synthetic/book.PDF' and state.notice:find('without cloud sync',1,true),'confirmed PDF did not link with local-only guidance')
test={fixture()};host=test[1];deliver=test[3];state.fail_link=true;expect(Module.open(host),'PDF failed-link chooser did not open')
host._personal_upload_ui.chooser.onConfirm('/synthetic/book.PDF');host._personal_upload_ui.dialog.ok_callback();deliver()
expect(state.record.phase=='idle' and state.notice:find('could not be linked',1,true),'link failure misreported the upload')
local choose;host,choose,deliver=fixture();choose();expect(state.record.phase=='pending' and #state.jobs==1,'intent was not reserved before worker')
deliver();expect(state.record.phase=='idle' and state.saved==1 and state.applied and not host._personal_upload_ui,'verified upload not settled')
for _,kind in ipairs({'unconfirmed','bad_result','cache_failure','finish_failure','start_failure','cancel','stale','account','epoch'}) do
    host,choose,deliver=fixture()
    if kind=='start_failure' then state.fail_start=true end
    choose()
    if kind=='unconfirmed' then deliver({kind='unconfirmed',put_attempted=true,notify_attempted=false})
    elseif kind=='bad_result' then deliver({kind='confirmed',put_attempted=true,notify_attempted=true})
    elseif kind=='cache_failure' then state.fail_cache=true;deliver()
    elseif kind=='finish_failure' then state.fail_finish=true;deliver()
    elseif kind=='cancel' then state.dismiss();deliver()
    elseif kind=='stale' then state.stale=true;deliver()
    elseif kind=='account' then state.account='two';deliver()
    elseif kind=='epoch' then host.discovery_epoch=2;deliver() end
    expect(state.record.phase=='pending' and not state.applied,'uncertain upload was cleared: '..kind)
end
host,choose,deliver=fixture();choose();deliver({kind='login',put_attempted=false,notify_attempted=false})
expect(not host._personal_upload_ui and state.record.phase=='idle' and state.notice:find('authorization',1,true),'proven-unsent login failure stayed pending')
host,choose,deliver=fixture();choose();deliver({kind='unconfirmed',put_attempted=true,notify_attempted=false})
expect(Module.open(host),'pending record did not open');local pending=host._personal_upload_ui.dialog
expect(#pending.buttons==2,'legacy pending record offered identity verification')
pending.buttons[2][1].callback();local confirm=host._personal_upload_ui.dialog;confirm.ok_callback()
expect(state.record.phase=='idle' and not host._personal_upload_ui,'explicit pending-record clearance failed')
local function review_dialog()
    state.record={phase='pending',receipt=receipt}
    assert(Module.open(host));return assert(host._personal_upload_ui.dialog)
end

local _
host,_,deliver=fixture();pending=review_dialog()
expect(#pending.buttons==3 and pending.buttons[1][1].text=='Verify upload in cloud bookshelf','saved receipt did not offer verification')
state.offline=true;pending.buttons[1][1].callback()
expect(state.notice=='offline' and #state.jobs==0 and host._personal_upload_ui.dialog==pending,'offline review left the existing dialog')
state.offline=false;pending.buttons[1][1].callback();pending.buttons[1][1].callback();deliver()
expect(state.record.phase=='idle' and state.applied and state.reviewed==1 and #state.jobs==1 and not state.linked,
    'readback did not settle the exact upload, dispatched twice, or guessed the local original')

for _,kind in ipairs({'changed','wrong_book','unavailable','cache_failure','finish_failure','start_failure','cancel','disconnect',
    'stale','account','replaced','reopen'}) do
    host,_,deliver=fixture();pending=review_dialog()
    if kind=='start_failure' then state.fail_start=true end
    pending.buttons[1][1].callback()
    if kind=='wrong_book' then state.result.book_id='CB_other'
    elseif kind=='changed' then state.result.snapshot.present='CB_other'
    elseif kind=='unavailable' then state.result={kind='unavailable'}
    elseif kind=='cache_failure' then state.fail_cache=true
    elseif kind=='finish_failure' then state.fail_finish=true
    elseif kind=='stale' then state.stale=true
    elseif kind=='account' then state.account='two'
    elseif kind=='replaced' then state.record={phase='pending',receipt=receipt}
    elseif kind=='cancel' then state.dismiss()
    elseif kind=='disconnect' then state.offline=true;Module.network_disconnected(host)
    elseif kind=='reopen' then Module.open(host);state.cancelled=false end
    if kind~='start_failure' then deliver(state.result) end
    expect(state.record.phase=='pending' and not state.applied and not state.linked,'uncertain readback cleared a pending intent: '..kind)
    if kind=='start_failure' or kind=='cancel' or kind=='disconnect' or kind=='unavailable'
        or kind=='changed' or kind=='wrong_book' then
        expect(host._personal_upload_ui and host._personal_upload_ui.dialog,'review options disappeared: '..kind)
    elseif kind=='reopen' then
        expect(not state.cancelled and host._personal_upload_ui.dialog,'old callback affected reopened owner')
    end
end
print('PASS: native personal upload UI ('..checks..' checks)')
