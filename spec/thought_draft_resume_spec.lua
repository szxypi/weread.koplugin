package.path='./?.lua;'..package.path
local UI={}
function UI:show(widget) self.top=widget end
function UI:close(widget) if widget.onCloseWidget then widget:onCloseWidget() end end
function UI:scheduleIn(_,callback) self.notice=callback end
function UI:unschedule(callback) if self.notice==callback then self.notice=nil end end
package.preload['ui/uimanager']=function() return UI end
package.preload['ui/widget/menu']=function() return {new=function(_self,v) return v end} end
package.preload['ui/widget/confirmbox']=function() return {new=function(_self,v) return v end} end
package.preload['weread.lib.plugin_util']=function() return {tr=function(v) return v end} end
package.preload['ffi/util']=function() return {template=function(text,value) return (text:gsub('%%1',function() return value end)) end} end
package.preload['weread.lib.thought_edit_contract']=function() return {
    MAX_CONTENT=131072,
    reference_hash=function(_op,row) return row.hash end,valid_content=function(v) return type(v)=='string' and v~='' end,
    key=function(v) return type(v)=='string' and v~='' end,hash=function(v) return type(v)=='string' and #v==64 end} end
local state
local function copy(value) local out={};for k,v in pairs(value) do out[k]=v end;return out end
package.preload['weread.lib.thought_edit_store']=function() return {MAX_DRAFTS=16,new=function() return {
    read=function() return copy(state.record) end,
    finish=function(_self,record,phase)
        assert(record.revision==state.record.revision and phase=='prepared')
        if state.claim_on_finish then state.record.phase='pending' end
        if state.record.phase~=phase then return false end
        state.record.phase='idle';return true
    end,
    draft=function(_self,key)
        state.draft_reads=(state.draft_reads or 0)+1
        if state.error then return nil,'storage' end
        if state.draft and state.draft.draft_key==key then return copy(state.draft) end
    end,
    draft_previews=function(_self,matches)
        local values={}
        for _,draft in ipairs(state.drafts or state.draft and {state.draft} or {}) do
            if not matches or matches(draft) then
                values[#values+1]={draft_key=draft.draft_key,book_id=draft.book_id,token=draft.token,operation=draft.operation,
                    preview=require('weread.lib.protocol').utf8_substr(draft.content,60):gsub('[%z%c]',' ')}
            end
        end
        return values
    end,
    save_draft=function(_self,book,operation,reference,base,content,expected)
        if state.require_lease then assert(state.lease_held,'chapter lease missing while saving draft') end
        state.saves=(state.saves or 0)+1
        state.saved_binding={book,operation,reference,base}
        state.save_expected=expected;if state.save_failed then return nil end
        state.saved_body=content;return {token='new'} end,
    delete_draft=function() return false end,
} end,draft_key=function() return 'draft' end} end
package.preload['weread.lib.my_cloud_marks_store']=function() return {new=function(_self,_library,_codec,variant) return {
    read=function(_store,id) return not variant and id=='42' and state.search_marks or nil end,
} end} end
package.preload['weread.lib.thought_recovery_store']=function() return {new=function() return {
    exists=function() return false end,put=function() return nil end,
} end} end
package.preload['weread.lib.thought_edit_service']=function() return {new=function() return {
    cancel=function() end,prepare=function(...)
        if state.prepare then return state.prepare(...) end
        error('local action started cloud work')
    end,
} end} end
package.preload['weread.ui.mark_editor']=function() return {cancel=function() end} end
package.preload['weread.lib.my_cloud_marks']=function() return {id=function(id) return id end} end
package.preload['weread.lib.my_mark_target']=function() return {can_locate=function(row) return row and row.bookmarkId~=nil end} end
package.preload['weread.lib.selection_reference']=function() return {
    parse=function(v) return v=='selection' and {chapter_uid='7',raw_sha256=string.rep('a',64)} or nil end,
    valid=function(row,id) return row and row.source and row.source.book_id==id end,
    restore=function() return state.restored end} end
package.preload['weread.ui.thought_text']=function() return {
    viewer=function(v) return v end,menu=function(v) return v end,input=function(v) function v:getInputText() return self.input end;return v end} end
package.preload['weread.lib.memory_worker']=function() return {new=function() return {
    start=function(_self,task,callback) state.task=task;state.complete=callback
        if state.worker_throws then error('synthetic worker failure') end;return not state.worker_failed end,
    cancel=function() state.cancelled=true end} end} end
package.preload['weread.ui.my_cloud_marks']=function() return {open=function(host,id,variant,options)
    assert(options.current())
    state.opened={id=id,variant=variant,options=options}
    state.apply=function()
        if not options.current() then return end
        host._my_marks_owner={id=id};options.on_open(host._my_marks_owner)
    end
    return true
end} end
local Editor=require('weread.ui.thought_editor')
local checks=0;local function expect(v,label) checks=checks+1;assert(v,label) end
local function fixture()
    state={draft={draft_key='draft',token='v1',book_id='42',operation='create',reference_id='mark',base_hash='original',content='Saved draft'}}
    local host={client={},settings={},library_db={},ui={document={file='/unrelated'}}}
    host.settings.data_dir='/isolated-weread-profile'
    function host.library_db:accountKey() return 'account' end
    function host.library_db:getChapters() return {} end
    function host.settings:auth_scope_matches() return true end
    function host.settings:get_book() return {book_id='42'} end
    function host:showInfo(message) state.message=message end
    function host:showTransientInfo(message) state.message=message end
    function host:showOffline(label) state.offline_label=label end
    function host:isNetworkLinkAvailable() return false end
    function host:isNetworkOnline() error('local action probed Internet reachability') end
    function host:showInputDialog(widget) UI:show(widget) end
    local owner={id='42',account='account',scope={},thoughts=false,menu={},value={updated={{bookmarkId='mark',markText='quote',hash='original'}}}}
    host.owner=owner
    local function current(h,o) return h.owner==o and not o.menu._shelf_closed end
    return host,owner,current
end
local function open_list(host,owner,current)
    if not Editor.drafts(host,owner,current) then return false end
    expect(owner.editor.draft_job and not owner.editor.dialog,'preview read immediately redrew the UI')
    state.complete(state.task())
    return true
end
local function select_draft(owner)
    owner.editor.dialog.item_table[1].callback()
    state.complete(state.task())
end
local function resume_loaded(host,owner,current)
    if not Editor.resume(host,owner,'draft','v1',current) then return false end
    expect(owner.editor.draft_job and not owner.editor.input,'draft resume read inline')
    state.complete(state.task())
    return owner.editor~=nil
end
local function start_loaded(host,owner,operation,reference,current)
    if not Editor.start(host,owner,operation,reference,current) then return false end
    expect(owner.editor.draft_job and not owner.editor.input,'editor draft lookup ran inline')
    state.complete(state.task())
    return owner.editor~=nil
end
local host,owner,current=fixture()
expect(resume_loaded(host,owner,current),'matching draft did not resume')
expect(owner.editor and owner.editor.input.input=='Saved draft' and state.draft_reads==1,
    'cached reference did not restore the text with one draft read')
owner.editor.input.buttons[1][1].callback()
expect(state.save_expected=='v1' and not owner.editor,'resumed draft did not save against the observed version')
host,owner,current=fixture()
expect(Editor.resume(host,owner,'draft','v1',current) and not state.draft_reads,'resume began reading inline')
local cancelled_resume,resume_result=state.complete,state.task()
Editor.cancel(host,owner);cancelled_resume(resume_result)
expect(not owner.editor and state.cancelled,'cancelled draft resume reopened the editor')
host,owner,current=fixture()
expect(Editor.resume(host,owner,'draft','v1',current))
local account_result=state.task()
host.settings.auth_scope_matches=function() return false end
state.complete(account_result)
expect(not owner.editor,'draft resumed after the account changed')
for _,path in ipairs({'cancel','widget','button'}) do
    host,owner,current=fixture();assert(resume_loaded(host,owner,current))
    if path=='cancel' then Editor.cancel(host,owner)
    elseif path=='widget' then UI:close(owner.editor.input)
    else owner.editor.input.buttons[1][3].callback() end
    expect(not owner.editor and not state.saves and state.draft.token=='v1','unchanged draft was rewritten on '..path)
end
host,owner,current=fixture();state.draft=nil;owner.thoughts=true
expect(start_loaded(host,owner,'edit',{reviewId='thought',isPrivate=1,content='Original thought',hash='original'},current),
    'existing thought did not open for editing')
UI:close(owner.editor.input)
expect(not owner.editor and not state.saves,'closing an unedited thought created a draft')
host,owner,current=fixture();resume_loaded(host,owner,current)
owner.editor.input.input='Changed while offline';owner.editor.input.buttons[1][2].callback()
expect(owner.editor and owner.editor.input.input=='Changed while offline' and state.saved_body=='Changed while offline'
    and state.save_expected=='v1' and state.message:find('saved on this device',1,true),'offline Continue did not save the current draft')
Editor.cancel(host,owner)
expect(not owner.editor and state.saves==1,'closing a draft just saved offline rewrote it')
host,owner,current=fixture();state.record={phase='idle',revision=1}
expect(not Editor.check(host,owner,current) and not owner.editor and state.message=='No thought change needs checking.',
    'idle recovery required a connection')
host,owner,current=fixture();state.record={phase='prepared',revision=2}
expect(Editor.check(host,owner,current) and state.record.phase=='idle' and state.draft.token=='v1'
    and state.message:find('unsent change was cancelled',1,true),'offline check failed to clear the unsent intent without touching the draft')
host,owner,current=fixture();state.record={phase='prepared',revision=3};state.claim_on_finish=true
expect(not Editor.check(host,owner,current) and state.record.phase=='pending' and state.draft.token=='v1'
    and state.message:find('needs checking',1,true),'cancelling a prepared intent cleared a concurrently claimed dispatch')
expect(not Editor.check(host,owner,current) and state.record.phase=='pending' and state.offline_label=='Thought',
    'offline check of a pending dispatch attempted cloud work or lost the pending operation')
host,owner,current=fixture();state.draft=nil
expect(start_loaded(host,owner,'create',owner.value.updated[1],current),'new draft editor did not open')
owner.editor.input.input='New draft';owner.editor.input.buttons[1][1].callback()
expect(state.save_expected==false and not owner.editor,'new draft save did not require an empty slot')
host,owner,current=fixture();resume_loaded(host,owner,current);state.save_failed=true
owner.editor.input.buttons[1][1].callback()
expect(owner.editor and state.message:find('changed elsewhere',1,true),'conflicting save closed the editor or hid the conflict')
local current_input=owner.editor.input
current_input.input='Keep this offline edit'
current_input.buttons[1][3].callback()
local retry_prompt=UI.top
expect(owner.editor.input==current_input and current_input.input=='Keep this offline edit'
    and retry_prompt.cancel_text=='Keep editing','failed close discarded the active edit')
current_input.buttons[1][3].callback()
expect(UI.top==retry_prompt and owner.editor.close_prompt==retry_prompt,'repeated close replaced the error prompt')
UI:close(retry_prompt)
state.save_failed=false
current_input.buttons[1][3].callback()
expect(not owner.editor and state.saved_body=='Keep this offline edit' and state.save_expected=='v1',
    'closing after storage recovered failed to save the retained text')
host,owner,current=fixture();resume_loaded(host,owner,current);state.save_failed=true
current_input=owner.editor.input
current_input.input='Discard only this change'
current_input.buttons[1][3].callback()
local discard_prompt=UI.top
discard_prompt.ok_callback();UI:close(discard_prompt)
expect(not owner.editor and not state.saved_body and state.saves==1 and state.draft.content=='Saved draft',
    'confirmed close discarded the original draft or retried the rejected write')
resume_loaded(host,owner,current)
discard_prompt.ok_callback()
expect(owner.editor.input.input=='Saved draft','the previous discard prompt closed a newer editor')
current_input=owner.editor.input
current_input.input=''
current_input.buttons[1][3].callback()
expect(owner.editor.input==current_input and UI.top.text=='Thought draft text is empty or invalid.',
    'invalid content closed the editor without giving a choice')
Editor.cancel(host,owner)
expect(not owner.editor,'closing the owner kept the draft confirmation active')
host,owner,current=fixture();resume_loaded(host,owner,current);state.save_failed=true
current_input=owner.editor.input
current_input.input='Added before suspend'
expect(Editor.suspend(host,owner) and owner.editor.input==current_input and state.saves==1,
    'suspend closed the input after the local save failed')
current_input.buttons[1][3].callback()
expect(state.saves==1 and not owner.editor.close_prompt,'input acted while suspended')
Editor.wake(host,owner)
expect(owner.editor.input.input=='Added before suspend' and state.saves==2 and not state.saved_body,
    'a failed wake retry lost the unsaved text')
Editor.suspend(host,owner)
state.save_failed=false
Editor.wake(host,owner)
expect(owner.editor.input==current_input and state.saved_body=='Added before suspend' and state.save_expected=='v1',
    'wake retry failed to checkpoint the exact edit against the original version')
Editor.wake(host,owner)
expect(not Editor.suspend(host,owner) and not owner.editor and state.saves==4,
    'another wake or suspend rewrote the unchanged input')
host,owner,current=fixture();host.settings.data_dir='/suspend-switch-profile'
resume_loaded(host,owner,current);state.save_failed=true
owner.editor.input.input='Private unsaved edit'
expect(Editor.suspend(host,owner),'unsaved edit was not retained during suspend')
state.save_failed=false
function host.library_db:accountKey() return 'other account' end
Editor.wake(host,owner)
expect(not owner.editor and state.saves==1 and not state.saved_body,'wake kept or wrote a draft after the account changed')
local copied
package.preload.device=function() return {hasClipboard=function() return true end,
    input={setClipboardText=function(text) copied=text end}} end
host,owner,current=fixture();resume_loaded(host,owner,current);state.save_failed=true
owner.editor.input.input='Edited before closing the reader'
Editor.cancel(host,owner)
expect(not owner.editor and not state.saved_body and state.draft.token=='v1'
    and state.message:find('recover the text',1,true),'forced close did not preserve recovery after a rejected write')
local next_host,next_owner,next_current=fixture()
next_owner.account='another account'
function next_host.library_db:accountKey() return 'another account' end
expect(open_list(next_host,next_owner,next_current) and #next_owner.editor.dialog.item_table==1
    and next_owner.editor.dialog.item_table[1].text=='Saved draft','recovery appeared in the wrong account')
Editor.cancel(next_host,next_owner)
next_host,next_owner,next_current=fixture();next_host.settings.data_dir='/another-profile'
expect(open_list(next_host,next_owner,next_current) and #next_owner.editor.dialog.item_table==1,
    'recovery appeared in a different profile')
Editor.cancel(next_host,next_owner)
next_host,next_owner,next_current=fixture();next_owner.id=nil;state.error=true;state.save_failed=true
expect(Editor.drafts(next_host,next_owner,next_current) and not next_owner.editor.draft_job
    and next_owner.editor.dialog.item_table[2].text=='Saved local thought drafts','recovery needed a database read')
next_owner.editor.dialog.item_table[1].callback()
current_input=next_owner.editor.input
expect(current_input.input=='Edited before closing the reader' and #current_input.buttons[1]==2,
    'recovery changed the input or allowed submission without its source')
current_input.buttons[2][1].callback()
expect(copied==current_input.input and not state.saves,'copy did not preserve exact text without saving')
current_input.buttons[1][1].callback()
expect(next_owner.editor.input==current_input and state.save_expected=='v1','retry closed the editor or ignored its original token')
current_input.input='Edited recovered draft'
UI:close(current_input)
expect(not next_owner.editor and Editor.drafts(next_host,next_owner,next_current),'widget teardown lost the recovery record')
next_owner.editor.dialog.item_table[1].callback()
expect(next_owner.editor.input.input=='Edited recovered draft','a second teardown did not replace the retained text')
state.save_failed=false;state.error=false
next_owner.editor.input.buttons[1][1].callback()
expect(not next_owner.editor and state.saved_body=='Edited recovered draft' and state.save_expected=='v1'
    and state.saved_binding[1]=='42' and open_list(next_host,next_owner,next_current),'successful retry did not retire the recovery')
Editor.cancel(next_host,next_owner)
host,owner,current=fixture();state.draft=nil
start_loaded(host,owner,'create',owner.value.updated[1],current)
owner.editor.input.input='Discarded unsaved recovery';state.save_failed=true
UI:close(owner.editor.input)
expect(Editor.drafts(host,owner,current),'new draft failure had no recovery')
owner.editor.dialog.item_table[1].callback()
owner.editor.input.buttons[1][2].callback();local discard_recovery=UI.top
discard_recovery.ok_callback();UI:close(discard_recovery)
expect(not owner.editor and state.save_expected==false and open_list(host,owner,current),
    'discarding recovery wrote a new draft or left a duplicate in the list')
Editor.cancel(host,owner)
host,owner,current=fixture();state.draft.token='v2'
expect(not resume_loaded(host,owner,current) and not owner.editor and state.message:find('changed',1,true),'stale token opened editor')
host,owner,current=fixture();state.draft.book_id='43'
expect(not resume_loaded(host,owner,current) and not owner.editor,'other-book record opened under wrong owner')
host,owner,current=fixture();owner.value.updated[1].hash='different'
expect(not resume_loaded(host,owner,current) and not owner.editor and state.message:find('unavailable',1,true),'changed reference accepted')
host,owner,current=fixture();state.error=true
expect(not resume_loaded(host,owner,current) and not owner.editor,'unreadable draft was opened')
expect(not start_loaded(host,owner,'create',owner.value.updated[1],current) and not owner.editor
    and state.message=='Could not load local thought drafts.','unreadable draft opened an empty editor')
host,owner,current=fixture();state.draft=nil
owner.menu._shelf_popup={title='Saved highlight'}
expect(Editor.start(host,owner,'create',owner.value.updated[1],current) and not state.draft_reads,
    'creating a thought read storage on the interface thread')
expect(not owner.menu._shelf_popup,'the previous note viewer continued to own the editor')
state.complete({error='worker_failed'})
expect(not owner.editor and state.message=='Could not load local thought drafts.',
    'failed worker opened an empty draft as if no saved state existed')
host,owner,current=fixture()
expect(Editor.start(host,owner,'create',owner.value.updated[1],current))
local draft_done,draft_result=state.complete,state.task()
host.settings.auth_scope_matches=function() return false end
draft_done(draft_result)
expect(not owner.editor,'draft from the earlier account opened in a newer editor')
host,owner,current=fixture();state.draft.reference_id='selection';state.draft.base_hash='source';owner.value=nil
expect(resume_loaded(host,owner,current) and state.complete,'selection did not start source validation')
state.complete({});expect(not owner.editor and state.message:find('unavailable',1,true),'missing source opened editor')
host,owner,current=fixture();state.draft.reference_id='selection';state.draft.base_hash='source';owner.value=nil
resume_loaded(host,owner,current);host.owner={};state.complete({reference={selection=true,source={book_id='42'},bookmarkId='selection',hash='source'}})
expect(not owner.editor or not owner.editor.input,'stale owner opened selection editor')
host,owner,current=fixture();state.draft.reference_id='selection';state.draft.base_hash='source';owner.value=nil
resume_loaded(host,owner,current);state.complete({reference={selection=true,source={book_id='42'},bookmarkId='selection',hash='source'}})
expect(owner.editor.draft_job and not owner.editor.input,'source verification skipped the final draft check')
state.complete(state.task())
expect(owner.editor and owner.editor.input and owner.editor.input.input=='Saved draft','verified selection did not restore')
host,owner,current=fixture();state.draft.reference_id='selection';state.draft.base_hash='source';owner.value=nil
resume_loaded(host,owner,current);state.draft.token='v2'
state.complete({reference={selection=true,source={book_id='42'},bookmarkId='selection',hash='source'}})
state.complete(state.task())
expect(not owner.editor and state.message:find('changed',1,true),'replacement during source validation opened stale draft')
host,owner,current=fixture();owner.id='41';host._notebook_owner={child=owner}
local full_draft=string.rep('字',65)..'完整草稿结尾'
state.draft.content=full_draft
expect(open_list(host,owner,current),'cross-book draft list did not open')
expect(owner.editor.dialog.item_table[1].mandatory=='Book ID 42','cross-book draft did not identify its book')
local selected_row=owner.editor.dialog.item_table[1]
expect(not state.draft_reads,'opening the draft list read the full selected draft')
selected_row.callback()
expect(owner.editor.draft_job and not state.draft_reads,'selection read the draft body inline')
state.complete(state.task())
local viewer=owner.editor.dialog
expect(selected_row.text==string.rep('字',60) and viewer.text==full_draft and state.draft_reads==1,
    'opening a preview did not read its full text')
selected_row.callback()
expect(owner.editor.dialog==viewer and state.draft_reads==1,'obsolete draft list reopened a preview')
local button=viewer.buttons_table[1][2]
expect(button.id=='resume_other_book_draft','cross-book resume not offered')
button.callback()
expect(state.opened.options.source==owner.menu and host._notebook_owner.child==owner,'pending handoff replaced its source')
state.apply()
expect(state.opened and state.opened.id=='42' and state.opened.variant==nil and state.opened.options.resume_draft.token=='v1'
    and host._notebook_owner.child==host._my_marks_owner,'cross-book handoff lost target or parent ownership')
for _,case in ipairs({{operation='create',reference='selection'},{operation='edit',reference='review'}}) do
    host,owner,current=fixture()
    owner.id,owner.value=nil,nil
    state.draft.operation,state.draft.reference_id=case.operation,case.reference
    assert(open_list(host,owner,current))
    select_draft(owner)
    local action=owner.editor.dialog.buttons_table[2][1]
    expect(action.id=='edit_local_thought_text','local text action missing')
    action.callback()
    local editor=owner.editor.input
    expect(editor.input=='Saved draft' and #editor.buttons[1]==2 and editor.buttons[1][2].id=='close' and not state.opened,
        'local editor lost the text or opened a source')
    editor.input='Offline changes 😀'
    state.save_failed=true
    editor.buttons[1][1].callback()
    expect(owner.editor.input==editor and editor.input=='Offline changes 😀','failed local save discarded the current text')
    state.save_failed=false
    editor.buttons[1][1].callback()
    expect(not owner.editor and state.saved_body=='Offline changes 😀' and state.save_expected=='v1'
        and table.concat(state.saved_binding,':')=='42:'..case.operation..':'..case.reference..':original',
        'local edit did not keep the exact draft reference or version')
    editor.buttons[1][1].callback()
    expect(state.saves==2,'closed text editor saved again')
end
host,owner,current=fixture()
assert(open_list(host,owner,current))
select_draft(owner);owner.editor.dialog.buttons_table[2][1].callback()
owner.editor.input.input='Old account text'
host.settings.auth_scope_matches=function() return false end
UI:close(owner.editor.input)
expect(not state.saves and not owner.editor,'text from an old account was saved on close')
expect(not Editor.drafts(host,owner,current) and not owner.editor,'an invalid scope opened recovered text')
function host.settings:auth_scope_matches() return true end
expect(Editor.drafts(host,owner,current),'the original account could not recover text after authorization returned')
owner.editor.dialog.item_table[1].callback()
expect(owner.editor.input.input=='Old account text' and not state.saves,'temporary scope failure lost text or wrote it automatically')
Editor.cancel(host,owner)
host,owner,current=fixture();owner.id='41'
state.drafts={copy(state.draft),copy(state.draft)}
local prefix=string.rep('字',57)..'\n😀🙂'
state.drafts[1].content=prefix..string.rep('x',4096)
local titles=0
function host.library_db:getBook(id)
    expect(id=='42')
    titles=titles+1;return {title='Saved book'}
end
expect(open_list(host,owner,current),'same-book drafts did not list')
local rows=owner.editor.dialog.item_table
expect(rows[1].text==prefix:gsub('\n',' ') and rows[1].mandatory=='Saved book'
    and rows[2].mandatory=='Saved book' and titles==1,'draft preview split UTF-8, changed text, or repeated a title lookup')
host,owner,current=fixture();owner.id='41';host._notebook_owner={child=owner}
open_list(host,owner,current);select_draft(owner)
owner.editor.dialog.buttons_table[1][2].callback();owner.menu._shelf_popup={}
state.apply()
expect(not host._my_marks_owner and host._notebook_owner.child==owner,'delayed handoff displaced a newer popup')
host,owner,current=fixture();state.draft.operation='edit';state.draft.reference_id='review';owner.thoughts=true
owner.value={reviews={{reviewId='review',isPrivate=1,content='Original',hash='original'}}}
expect(resume_loaded(host,owner,current) and owner.editor.input.input=='Saved draft',
    'matching edited-thought draft did not restore')
host,owner,current=fixture();state.draft.operation='edit';state.draft.reference_id='review';owner.id='41'
open_list(host,owner,current);select_draft(owner);viewer=owner.editor.dialog
viewer.buttons_table[1][2].callback()
expect(state.opened and state.opened.variant=='thoughts' and state.opened.options.resume_draft.operation=='edit',
    'cross-book edit draft opened the wrong notes list')
host,owner,current=fixture();owner.thoughts=true;owner.value={reviews={}}
open_list(host,owner,current);select_draft(owner);viewer=owner.editor.dialog
viewer.buttons_table[1][2].callback()
expect(state.opened and state.opened.id=='42' and state.opened.variant==nil,
    'same-book mark draft could not switch from the thoughts list')
host,owner,current=fixture();expect(open_list(host,owner,current))
local stale_row=owner.editor.dialog.item_table[1];state.draft.token='v2'
stale_row.callback();state.complete(state.task())
expect(not owner.editor and state.draft_reads==1 and state.message:find('draft changed',1,true),
    'changing a draft after listing opened the newer body using stale controls')
host,owner,current=fixture();expect(open_list(host,owner,current))
local body_menu=owner.editor.dialog
body_menu.item_table[1].callback()
local old_body,body_result=state.complete,state.task()
body_menu.item_table[1].callback()
old_body(body_result)
expect(owner.editor.dialog==body_menu and owner.editor.draft_job,'superseded body load replaced the active list')
state.complete(state.task())
expect(owner.editor.dialog.text=='Saved draft','latest body request did not open the draft')
host,owner,current=fixture();expect(open_list(host,owner,current))
owner.editor.dialog.item_table[1].callback()
local read_body=state.complete
local loaded_body=state.task()
host.settings.auth_scope_matches=function() return false end
read_body(loaded_body)
expect(not owner.editor and not owner.menu._shelf_popup,'body loaded under an earlier account')
host,owner,current=fixture();expect(Editor.drafts(host,owner,current))
local old_complete,old_result=state.complete,state.task()
UI.notice()
local loading=owner.editor.dialog
expect(loading.title=='Loading local thought drafts…','slow list did not offer a cancellable notice')
UI:close(loading)
expect(not owner.editor and state.cancelled and not UI.notice,'closing the notice did not cancel the draft list')
expect(open_list(host,owner,current));local reopened=owner.editor.dialog
old_complete(old_result)
expect(owner.editor.dialog==reopened,'old list result replaced a newer list')
host,owner,current=fixture();state.worker_failed=true
expect(not Editor.drafts(host,owner,current) and not owner.editor and not UI.notice
    and state.message=='Could not load local thought drafts.','failed list worker left a stale notice or context')
host,owner,current=fixture();expect(Editor.drafts(host,owner,current))
local replacement_popup={};owner.menu._shelf_popup=replacement_popup
state.complete(state.task())
expect(not owner.editor and owner.menu._shelf_popup==replacement_popup and not UI.notice,'draft list replaced a newer popup')
do
    host,owner,current=fixture();owner.id=nil
    state.draft.content=string.rep('正文',64)..'FINALE'
    state.drafts={state.draft,{draft_key='other',token='other',book_id='43',operation='edit',content='Other book',base_hash='old'}}
    function host.library_db:getBook(id) return {title=id=='42' and string.rep('书',23)..'Book-Tail' or 'Another Book'} end
    state.search_marks={updated={{bookmarkId='mark',markText='摘录词',hash='original'}}}
    expect(open_list(host,owner,current))
    local list=owner.editor.dialog
    function list:getFocusItem() return {idx=2} end
    function list:getFirstVisibleItemIndex() return 2 end
    function list:switchItemTable(_title,entries,focus) self.item_table=entries;self.restored=focus end
    local stale=list.item_table[1]
    local function search(value,clear)
        list:onLeftButtonTap()
        local input=assert(list._shelf_popup)
        input.input=value
        input.buttons[1][clear and 2 or 3].callback()
        expect(owner.editor.draft_job and owner.editor.dialog==list,'draft filter ran on the interface thread')
    end
    search('  BOOK-TAIL　 finale 摘录词  ')
    local found=state.task()
    expect(#found.drafts==1 and found.drafts[1].draft_key=='draft'
        and not found.drafts[1].preview:find('FINALE',1,true),'full title/body/quote search missed the draft or returned its full text')
    state.complete(found)
    expect(list.item_table[1].draft_key=='draft')
    stale.callback()
    expect(not owner.editor.draft_job and not state.draft_reads,'obsolete item started another draft read')
    state.search_marks.updated[1].hash='replaced'
    search('摘录词')
    state.complete(state.task())
    expect(list.item_table[1].text=='No matching thought drafts.' and list.item_table[1].select_enabled==false,
        'changed source still matched or no-match state allowed selection')
    search('',true)
    state.complete(state.task())
    expect(#list.item_table==2 and list.item_table[1].draft_key=='draft' and list.item_table[2].draft_key=='other'
        and list.restored==2,'clearing search did not restore the order and focus')
    search('finale')
    local late,result=state.complete,state.task()
    host.settings.auth_scope_matches=function() return false end
    late(result)
    expect(not owner.editor and not owner.menu._shelf_popup,'search published under an earlier login')
end
host,owner,current=fixture();state.draft=nil;state.require_lease=true
host.settings.data_dir='/synthetic';owner.source_file='/synthetic/native-reader-v1/chapter.epub';owner.scope.vid='123'
local source={book_id='42',chapter_uid='7',raw_sha256=string.rep('a',64)}
local row={selection=true,source=source,bookmarkId='selection',hash='source'}
local entry={book_id='42',chapter_uid='7',source_sha256=source.raw_sha256,file_id=string.rep('b',64)}
package.loaded['weread.lib.native_direct_cache']={acquire=function()
    if state.lease_held or state.busy then return nil end
    state.lease_held=true
    return {owns=function() return state.lease_held end,release=function() state.lease_held=false end}
end,identify=function(_,vid,file,live)
    assert(vid=='123' and file==(state.pin_path or owner.source_file) and live());if state.bad_entry then return nil end
    return state.identified_entry or entry
end,same_edition=function(first,second) return first.book_version==second.book_version end,
    open_current=function(_,vid,candidate,proof)
        assert(vid=='123' and candidate==state.identified_entry and proof==state.downloaded_source.file)
        return not state.changed_copy
    end}
state.busy=true
expect(not Editor.start(host,owner,'create',row,current) and not owner.editor and not state.lease_held,
    'busy chapter opened a draft editor')
state.busy=false;state.bad_entry=true
expect(Editor.start(host,owner,'create',row,current) and owner.editor and not owner.editor.input,
    'chapter check blocked or skipped the pending state')
state.complete(state.task())
expect(not owner.editor and not state.lease_held,'missing chapter opened editor or leaked its lease')
state.bad_entry=false
expect(Editor.start(host,owner,'create',row,current) and state.lease_held and not owner.editor.input,
    'chapter was not protected while checked in background')
state.complete(state.task());expect(owner.editor and owner.editor.input,'verified chapter did not open editor')
local protected_input=owner.editor.input
protected_input.input='Protected draft'
state.save_failed=true;protected_input.buttons[1][3].callback()
expect(owner.editor.input==protected_input and state.lease_held,
    'failed close released the chapter while its draft was open')
UI:close(UI.top)
state.save_failed=false;protected_input.buttons[1][3].callback()
expect(not owner.editor and not state.lease_held and state.save_expected==false,
    'draft did not commit before releasing its chapter lease')
state.draft=nil
expect(Editor.start(host,owner,'create',row,current) and state.lease_held,'second draft editor did not acquire lease')
state.complete(state.task());expect(owner.editor and owner.editor.input,'second verified chapter did not open editor')
owner.editor.input.input='Cancelled draft';Editor.cancel(host,owner)
expect(not owner.editor and not state.lease_held and state.save_expected==false,
    'cancel did not save before releasing its chapter lease')
state.draft=nil;owner.direct_entry={file_id='different'}
expect(Editor.start(host,owner,'create',row,current),'changed chapter check did not start')
state.complete(state.task())
expect(not owner.editor and not state.lease_held,'changed chapter identity opened editor or leaked its lease')
owner.direct_entry=nil
expect(Editor.start(host,owner,'create',row,current) and state.lease_held,'cancellable chapter check did not start')
local late=state.complete;Editor.cancel(host,owner)
expect(not owner.editor and not state.lease_held and state.cancelled,'cancel did not stop check and release lease')
late({entry=entry});expect(not owner.editor and not state.lease_held,'late chapter result reopened editor')
state.worker_failed=true
expect(not Editor.start(host,owner,'create',row,current) and not owner.editor and not state.lease_held,
    'failed source worker leaked its chapter lease')
state.worker_failed=false
state.worker_throws=true
expect(not Editor.start(host,owner,'create',row,current) and not owner.editor and not state.lease_held,
    'throwing source worker leaked its chapter lease')
state.worker_throws=false
expect(Editor.start(host,owner,'create',row,current) and state.lease_held,'stale account check did not start')
late=state.complete;host.owner={};late({entry=entry})
expect(not owner.editor and not state.lease_held,'stale account left source check or lease active')
host.owner=owner;state.draft={draft_key='draft',token='v1',book_id='42',operation='create',
    reference_id='selection',base_hash='source',content='Earlier draft'}
local saved_draft=copy(state.draft)
expect(Editor.start(host,owner,'create',row,current,nil,saved_draft),'draft recheck did not start')
state.draft.token='v2';state.complete(state.task())
expect(not owner.editor and not state.lease_held and state.message:find('draft changed',1,true),
    'replacement during chapter check opened an older draft')
do
    package.loaded['weread.lib.native_read_access']={
        capture=function() return state.grant end,matches=function(_settings,value) return value==state.grant end,
    }
    package.loaded['weread.lib.source_currentness']={capture=function() return {web={}} end,matches=function() return true end}
    package.loaded['weread.lib.native_direct_reference']={
        restore_cached=function(_,_,_,_,_,scope)
            assert(scope==owner.scope)
            if state.missing then return nil,state.missing end
            return row
        end,
        restore=function()
            assert(state.background and state.network_checks==1)
            state.remote_checked=true;return row
        end,
        restore_downloaded=function(_,_,account_scope,id,ref,origin)
            assert(account_scope==owner.scope and id=='42' and ref=='selection')
            state.downloaded_checked=true
            state.origin=origin
            return state.downloaded_reference,state.downloaded_source
        end,
    }
    local Requests=require('weread.ui.cloud_note_request')
    local function finish_local()
        local result=state.task()
        expect(state.network_checks==0 and not host._cloud_note_requests,'local source check acquired network work')
        state.complete(result)
    end
    for _,case in ipairs({{'cached'}, {'offline_source_unavailable',true,true},
        {'offline_source_unavailable',false,true}, {'source_changed',true,true}, {'offline_source_unavailable',true,false}}) do
        host,owner,current=fixture();owner.direct=true;owner.direct_entry=entry;owner.value=nil
        state.draft.reference_id='selection';state.draft.base_hash='source';state.network_checks=0
        state.grant=case[3] and {}
        function host:isNetworkLinkAvailable() return true end
        if case[1]~='cached' then state.missing=case[1] end
        function host:isNetworkOnline()
            assert(state.background,'draft restore probed the network on the interface thread')
            state.network_checks=state.network_checks+1;return case[2]
        end
        expect(resume_loaded(host,owner,current) and state.network_checks==0,'resume blocked on network state')
        finish_local()
        if host._cloud_note_requests then
            state.background=true;local result=state.task();state.background=false
            state.complete(result)
        end
        if owner.editor and owner.editor.draft_job then state.complete(state.task()) end
        local fallback=case[1]=='offline_source_unavailable' and case[3]==true
        local opened=owner.editor and owner.editor.input
        expect(state.network_checks==(fallback and 1 or 0) and (state.remote_checked==true)==(fallback and case[2] or false),
            'incorrect fallback for '..case[1])
        expect((opened~=nil)==(case[1]=='cached' or fallback and case[2]),
            'incorrect restore result for '..case[1])
        if opened then Editor.cancel(host,owner) end
    end
    local function direct_draft(missing)
        host,owner,current=fixture();owner.direct=true;owner.direct_entry=entry;owner.value=nil
        state.draft.reference_id='selection';state.draft.base_hash='source';state.network_checks=0
        state.missing=missing;state.online=true
        function host:isNetworkLinkAvailable() return state.online end
        assert(resume_loaded(host,owner,current))
    end
    direct_draft('offline_source_unavailable')
    finish_local()
    local late_source=state.complete
    expect(host._cloud_note_requests[owner.editor] and not owner.editor.input,'online fallback was not registered')
    state.online=false;Requests.network_disconnected(host)
    expect(not owner.editor and not owner.menu._shelf_popup and state.cancelled and not host._cloud_note_requests
        and state.message:find('draft is kept',1,true) and not state.saves and state.draft.token=='v1',
        'disconnect did not stop the online source check and preserve the draft')
    assert(open_list(host,owner,current));select_draft(owner)
    local preview=owner.editor.dialog
    late_source({reference=row})
    expect(owner.editor.dialog==preview and preview.text==state.draft.content,'late online response displaced the saved draft')
    Editor.cancel(host,owner)
    direct_draft()
    local local_worker=owner.editor.restore_worker
    state.online=false;Requests.network_disconnected(host)
    expect(owner.editor.restore_worker==local_worker,'disconnect cancelled a local source check')
    finish_local()
    state.complete(state.task())
    expect(owner.editor.input.input==state.draft.content,'local check lost the draft after disconnect')
    Editor.cancel(host,owner)
    direct_draft('offline_source_unavailable')
    state.online=false;Requests.network_disconnected(host)
    finish_local()
    expect(not host._cloud_note_requests and not owner.editor and state.network_checks==0 and state.draft.token=='v1',
        'a local cache miss launched online work after disconnect')
    host,owner,current=fixture();state.draft.reference_id='selection';state.draft.base_hash='source'
    expect(Editor.resume(host,owner,'draft','v1',current))
    state.worker_throws=true
    state.complete(state.task())
    expect(not owner.editor and state.cancelled
        and state.message:find('draft is kept',1,true),'worker failure did not leave the draft available')
    for _,file_id in ipairs({entry.file_id,string.rep('c',64)}) do
        host,owner,current=fixture();owner.value=nil;owner.scope.vid='123'
        host.settings.data_dir='/synthetic'
        host.settings.get_book=function() end
        state.draft.reference_id='selection';state.draft.base_hash='source'
        state.downloaded_reference=row
        state.downloaded_source={path='/synthetic/native-reader-v1/chapter.epub',file_id=file_id}
        state.pin_path=state.downloaded_source.path
        owner.source_file='/unrelated'
        expect(resume_loaded(host,owner,current),'downloaded draft did not start a source check')
        state.complete(state.task())
        expect(state.downloaded_checked and state.lease_held and not owner.editor.input,'downloaded draft did not pin its chapter')
        state.complete(state.task())
        if file_id==entry.file_id then
            expect(owner.editor.input.input=='Saved draft' and owner.editor.source_file==state.downloaded_source.path,
                'resumed draft did not use its verified download')
            Editor.cancel(host,owner)
        else expect(not owner.editor and not state.lease_held,'replaced download opened an editor') end
    end
    for _,changed in ipairs({false,true}) do
        host,owner,current=fixture();owner.value=nil;owner.scope.vid='123'
        host.settings.data_dir='/synthetic'
        host.ui={document={file='/synthetic/native-reader-v1/chapter.epub'}}
        state.draft.reference_id='selection';state.draft.base_hash='source'
        state.missing='source_changed'
        local alternative=copy(entry);alternative.copy=2
        state.identified_entry=alternative
        state.downloaded_reference=row
        state.downloaded_source={path='/synthetic/native-reader-v1/alternate.epub',file_id=entry.file_id,entry=alternative,file={}}
        state.pin_path=state.downloaded_source.path
        local inline={file=host.ui.document.file,entry=entry}
        expect(Editor.resume(host,owner,'draft','v1',current,nil,inline),'inline draft did not start')
        state.complete(state.task());state.complete(state.task())
        expect(state.origin==entry and state.lease_held and not owner.editor.input,
            'inline recovery lost the original edition or skipped the substitute file check')
        state.changed_copy=changed
        state.complete(state.task())
        if changed then
            expect(not owner.editor and not state.lease_held and state.draft.token=='v1',
                'a changed substitute opened the inline draft')
        else
            expect(owner.editor.input.input=='Saved draft' and owner.editor.source_file==state.pin_path
                and host.ui.document.file==inline.file,'inline draft recovery replaced the open reader or lost its text')
            Editor.cancel(host,owner)
        end
    end
end
-- Isolate the recovery queue so earlier fixtures with open widgets cannot
-- affect the capacity check.
package.loaded['weread.ui.thought_editor']=nil
local journal_module=require('weread.lib.thought_edit_store')
journal_module.MAX_DRAFTS=2
Editor=require('weread.ui.thought_editor')
host,owner,current=fixture();assert(resume_loaded(host,owner,current))
host.isNetworkLinkAvailable=function() return true end
function state.prepare(_,_,guard,callback)
    assert(guard());state.finish_preview=callback;return true
end
for _=1,3 do
    owner.editor.input.buttons[1][2].callback()
    state.finish_preview(nil,'temporary')
    expect(owner.editor.input.input=='Saved draft' and not host._cloud_note_requests,
        'returning to the saved editor lost text or consumed a second recovery slot')
end
Editor.cancel(host,owner)
for _,body in ipairs({'First interrupted edit','Second interrupted edit'}) do
    host,owner,current=fixture();assert(resume_loaded(host,owner,current))
    owner.editor.input.input=body;state.save_failed=true
    Editor.cancel(host,owner)
end
host,owner,current=fixture()
expect(not resume_loaded(host,owner,current) and not owner.editor and state.message:find('before opening',1,true),
    'opening another editor at capacity could discard an earlier recovery')
expect(Editor.drafts(host,owner,current) and #owner.editor.dialog.item_table==3,
    'recovery capacity hid an interrupted edit or the saved drafts')
local recoveries=owner.editor.dialog.item_table
expect(recoveries[1].text=='First interrupted edit' and recoveries[2].text=='Second interrupted edit',
    'a later forced close overwrote earlier text')
recoveries[1].callback();owner.editor.input.buttons[1][1].callback()
expect(resume_loaded(host,owner,current),'saving a recovery did not free an editor slot')
Editor.cancel(host,owner)
print('thought_draft_resume_spec: '..checks..' checks')
