package.path='./?.lua;'..package.path
local UI={}
function UI:show(widget) self.top=widget end
function UI:close(widget) if widget.onCloseWidget then widget:onCloseWidget() end end
function UI:nextTick(fn) fn() end
package.preload['ui/uimanager']=function() return UI end
package.preload['ui/widget/confirmbox']=function() return {new=function(_,value) return value end} end
package.preload['weread.lib.plugin_util']=function() return {tr=function(v) return v end,
    T=function(text,...)
        local values={...};return (text:gsub('%%(%d+)',function(i) return tostring(values[tonumber(i)]) end))
    end} end
local Model=require('weread.lib.cloud_notes_export')
local Store=require('weread.lib.my_cloud_marks_store')
local Export=require('weread.ui.cloud_notes_export')
local checks=0
local function expect(value,label) checks=checks+1;assert(value,label) end
local marks={schema=1,book_id='41',updated={{bookmarkId='m',type=1}},chapters={},fetched_at=1000}
local thoughts={schema=1,book_id='41',reviews={{reviewId='t',content='synthetic'}},fetched_at=1001}
local function fixture(view_thoughts,missing)
    local state={account='owner',scope=true,notices={},outputs={},jobs={},opened={}}
    if not missing then state.other=view_thoughts and marks or thoughts end
    local host={client={},settings={data_dir='/synthetic'},library_db={accountKey=function() return state.account end}}
    function host.settings:get_book() return {title='Synthetic book',author='Synthetic author'} end
    function host:showInfo(value) state.notices[#state.notices+1]=value end
    function host:showBusy(_text,cancel) self.busy_message={cancel=cancel} end
    function host:closeBusy() self.busy_message=nil end
    function host:openFile(path) state.opened[#state.opened+1]=path end
    function host.create_notes_output(directory,_title,format)
        if state.create_fail then return nil end
        local output={path=directory..'/export.'..format,format=format,contents='',aborted=false}
        function output:write(value) self.contents=self.contents..value;return not state.write_fail end
        function output:sync() return not state.sync_fail end
        function output:accept(bytes)
            if not state.accept_fail and bytes==#self.contents then return true,{modification=1,change=1} end
        end
        function output:publish(path,_metadata_title,target_format,bytes)
            local ok,identity=self:accept(bytes)
            if ok then self.path=path..'/export.'..target_format end
            return ok,identity
        end
        function output:abort() self.aborted=true end
        state.outputs[#state.outputs+1]=output;return output
    end
    local owner={id='41',thoughts=view_thoughts,value=view_thoughts and thoughts or marks,menu={}}
    local function current(_host,value) return value==owner and state.scope and state.account=='owner' end
    Store.new=function(_self,_library,_client,variant)
        state.variant=variant
        return {read=function() return state.other end}
    end
    package.loaded['weread.lib.memory_worker']={new=function() return {start=function(_self,task,callback)
        if state.start_fail then return false end
        state.jobs[#state.jobs+1]={task=task,callback=callback};return true
    end,cancel=function() state.cancelled=true end} end}
    function state:deliver(index,result)
        local job=self.jobs[index or #self.jobs];job.callback(result or job.task())
    end
    return host,owner,state,current
end
local original=Model.write
local expected_marks,expected_thoughts=marks,thoughts
Model.write=function(input,format,_codec,sink)
    assert(input.book_id=='41' and (format=='json' or format=='markdown' or format=='txt'))
    assert(input.marks==expected_marks and input.thoughts==expected_thoughts)
    if not sink('synthetic export') then error('synthetic write') end
    return {ok=true,count=2,bytes=#'synthetic export'}
end
local host,owner,state,current=fixture(false)
expect(Export.show(host,owner,current) and state.variant=='thoughts','marks view did not load the saved thoughts snapshot')
expect(UI.top.text:find('Marks: 1',1,true) and UI.top.text:find('Thoughts: 1',1,true),'snapshot coverage was not shown')
UI.top.other_buttons[1][1].callback()
expect(owner.export_job and host.busy_message and #state.jobs==1,'Markdown export did not start in a worker')
state:deliver()
expect(not owner.export_job and not state.outputs[1].aborted and state.outputs[1].contents=='synthetic export'
    and state.notices[1]:find('2 saved cloud notes',1,true),'successful export did not retain its file')
host,owner,state,current=fixture(true)
expect(Export.show(host,owner,current) and state.variant==nil,'thought view did not read the saved marks snapshot')
UI.top.ok_callback();state:deliver()
expect(not state.outputs[1].aborted and state.outputs[1].format=='json','JSON export was removed')
host,owner,state,current=fixture(true)
expect(Export.show(host,owner,current),'thought view did not offer saved notes export')
local text_button=UI.top.other_buttons[1][2]
expect(text_button.text=='Plain text (TXT)','TXT option was missing')
text_button.callback()
expect(state.outputs[1].format=='txt' and owner.export_job and #state.jobs==1,'TXT export did not start in a worker')
state:deliver()
expect(not owner.export_job and not state.outputs[1].aborted,'TXT export was removed')
local result=UI.top
expect(result.ok_text=='Open exported notes' and result.text:find(state.outputs[1].path,1,true) and #state.opened==0,
    'cloud TXT completion did not keep the visible path and offer an explicit action')
result.ok_callback();result.ok_callback()
expect(#state.opened==1 and state.opened[1]==state.outputs[1].path and not host._notes_export_completion,
    'cloud TXT did not open the accepted file exactly once')
for _,change in ipairs({'scope','account','menu','file','cancel'}) do
    host,owner,state,current=fixture(true);assert(Export.show(host,owner,current))
    UI.top.other_buttons[1][2].callback();state:deliver()
    result=assert(host._notes_export_completion)
    if change=='scope' then state.scope=false
    elseif change=='account' then state.account='other'
    elseif change=='menu' then owner.value={}
    elseif change=='file' then state.accept_fail=true
    else Export.cancel(host,owner) end
    result.ok_callback()
    expect(#state.opened==0 and not host._notes_export_completion and not state.outputs[1].aborted,
        change..' opened or aborted a finished cloud export')
end
host,owner,state,current=fixture(false,true)
expect(state.other==nil and Export.show(host,owner,current) and UI.top.text:find('Thoughts: Not saved or unavailable',1,true),
    'missing saved thought data was presented as complete')
expected_thoughts=nil;UI.top.ok_callback();state:deliver();expected_thoughts=thoughts
expect(not state.outputs[1].aborted,'available saved marks could not be exported alone')
host,owner,state,current=fixture(false,true);owner.value={updated={}}
expect(not Export.show(host,owner,current) and #state.outputs==0 and #state.notices==1,
    'an empty partial snapshot started an export')
for _i,change in ipairs({'account','value','cancel','sync','accept','start'}) do
    host,owner,state,current=fixture(false);Export.show(host,owner,current)
    if change=='start' then state.start_fail=true end
    UI.top.ok_callback()
    if change=='account' then state.account='other' elseif change=='value' then owner.value={} elseif change=='cancel' then host.busy_message.cancel()
    elseif change=='sync' then state.sync_fail=true elseif change=='accept' then state.accept_fail=true end
    if change~='start' then state:deliver() end
    expect(state.outputs[1].aborted and not owner.export_job,change..' retained an incomplete output')
end
host,owner,state,current=fixture(false);Export.show(host,owner,current)
local stale=UI.top;state.account='other';stale.ok_callback()
expect(#state.jobs==0 and #state.outputs==0,'stale popup exported another account')
Export.cancel(host,owner)
host,owner,state,current=fixture(false);host.settings.get_book=function() error('synthetic private error') end
expect(not Export.show(host,owner,current) and #state.outputs==0 and #state.notices==1
    and not state.notices[1]:find('private error',1,true),'book read failure leaked or started an export')
host,owner,state,current=fixture(false);Export.show(host,owner,current);UI.top.ok_callback()
state:deliver(nil,{ok=true,count=2,bytes=1.5})
expect(state.outputs[1].aborted and not owner.export_job,'invalid worker result kept a partial output')
host,owner,state,current=fixture(false);Export.show(host,owner,current);UI.top.ok_callback()
host.busy_message.cancel();Export.show(host,owner,current);UI.top.ok_callback();local newer=owner.export_job
state:deliver(1)
expect(owner.export_job==newer and state.outputs[1].aborted,'old completion interfered with a newer export')
state:deliver(2);expect(not owner.export_job and not state.outputs[2].aborted,'newer export did not complete')
Model.write=original

local array={}
local function rows(value) return setmetatable(value or {},array) end
local original_reader=Store.with_read_snapshot
local function bulk_fixture(mark_status,thought_status)
    local bulk_host,bulk_owner,bulk_state,bulk_current=fixture(false)
    bulk_owner.account=bulk_state.account
    bulk_owner.value={books={{bookId='41',title='Synthetic book'},{bookId='42',title='Damaged book'}}}
    bulk_host.client.json_decode=function(_,value) return value=='[]' and rows() or {} end
    local readable={schema=1,book_id='41',fetched_at=1000,reviews=rows{{reviewId='t',content='Readable private thought',isPrivate=1}}}
    Store.with_read_snapshot=function(_library,_codec,task)
        return task({
            list_ids=function() return {'41','42'} end,
            read=function(_,id) return nil,nil,id=='41' and mark_status or 'invalid' end,
        },{
            list_ids=function() return {'41','42'} end,
            read=function(_,id)
                if id=='41' and not thought_status then return readable end
                return nil,nil,thought_status or 'invalid'
            end,
        })
    end
    assert(Export.show_notebooks(bulk_host,bulk_owner,bulk_current))
    expect(UI.top.text:find('Unreadable snapshots are skipped and reported.',1,true),'confirmation hid the partial export policy')
    UI.top.ok_callback()
    return bulk_host,bulk_state
end
host,state=bulk_fixture('invalid')
state:deliver()
local notice='Partial export. Skipped 3 unreadable snapshots across 2 books.'
local output=state.outputs[1]
expect(host._notes_export_completion and host._notes_export_completion.text:find(notice,1,true)==1,
    'partial completion omitted counts or left out the readable sibling snapshot')
expect(output.path:match('%.txt$') and not output.aborted and output.contents:find('Readable private thought',1,true)
    and output.contents:find('Cloud marks\n\nSaved snapshot unreadable',1,true)
    and output.contents:find(notice,1,true) and not output.contents:find('Damaged book',1,true),
    'partial TXT did not retain the verified thought and report the skipped data')
host,state=bulk_fixture('invalid','invalid')
state:deliver()
expect(not host._notes_export_completion and state.outputs[1].aborted and state.outputs[1].contents==''
    and state.notices[1]=='No readable saved notes to export. Skipped 4 unreadable snapshots across 2 books.',
    'all invalid snapshots published an empty or mislabeled export')
for _,failure in ipairs({'storage','missing','write','sync','accept','footer','too_large'}) do
    host,state=bulk_fixture((failure=='storage' or failure=='missing') and failure or 'invalid')
    local prior_limit=Model.MAX_OUTPUT_BYTES
    if failure=='footer' then
        local write_bytes=state.outputs[1].write
        state.outputs[1].write=function(self,bytes)
            if bytes:find(notice,1,true) then return false end
            return write_bytes(self,bytes)
        end
    elseif failure=='too_large' then
        Model.MAX_OUTPUT_BYTES=#output.contents-1
    else state[failure..'_fail']=true end
    state:deliver()
    Model.MAX_OUTPUT_BYTES=prior_limit
    expect(not host._notes_export_completion and state.outputs[1].aborted
        and state.notices[1]=='Could not export all saved notes. Check storage and saved notes, then try again.',
        failure..' published a misleading partial export')
end
Store.with_read_snapshot=original_reader
print('cloud_notes_export_ui_spec: '..checks..' checks')
