package.path='./?.lua;'..package.path
local pending,workers,tasks={},{},{};local scope={vid='123',epoch=1};local native={};local web={web={cookies={wr_vid='123'}}}
local entry={book_id='42',chapter_idx=1}
local reference={markText='Synthetic selection'}
local cloud_actions,local_actions=0,0
package.preload['ui/uimanager']=function() return {scheduleIn=function(_,_,task) tasks[#tasks+1]=task end,
    nextTick=function(_,task) tasks[#tasks+1]=task end,unschedule=function() end,close=function() end} end
package.preload['weread.lib.plugin_util']=function() return {tr=function(v) return v end} end
package.preload['weread.lib.source_context']=function() return {location=function() return {page=1} end,
    capture=function() return {} end,same_location=function(a,b) return a and b and a.page==b.page end} end
package.preload['weread.lib.book_file_identity']=function() return {PATH='identity',decode=function() return {book_id='42'} end} end
package.preload['weread.lib.native_read_access']=function() return {capture=function() return native end,matches=function() return true end} end
package.preload['weread.lib.source_currentness']=function() return {capture=function() return web end,matches=function() return true end} end
package.preload['weread.lib.my_cloud_marks']=function() return {id=function(id) return id end,display_id=function(id) return id end} end
package.preload['weread.lib.selection_reference']=function() return {valid=function(value) return value.markText==reference.markText end} end
package.preload['weread.lib.native_direct_cache']=function() return {valid_entry=function(value) return value==entry end} end
package.preload['weread.lib.native_direct_reference']=function() return {capture_selection=function(_,_,_,e,_,input,_,_,online)
    assert(e==entry and input.text==reference.markText)
    assert(not online,'offline retry requested a network-capable source check')
    return reference
end} end
package.preload['weread.ui.thought_editor']=function() return {cancel=function() end} end
package.preload['weread.ui.mark_editor']=function() return {cancel=function() end,
    start=function() cloud_actions=cloud_actions+1 end,
    save_draft=function(_,owner) assert(owner.reference==reference);local_actions=local_actions+1 end} end
package.preload['weread.lib.memory_worker']=function() return {new=function()
    return {start=function(self,task,callback)
        self.task=task;workers[#workers+1]=self;pending[#pending+1]=callback;return true
    end,cancel=function(self) self.cancelled=true end}
end} end
local Selection=require('weread.ui.selection_thought')
local document={file='/synthetic/native-reader-v1/chapter.epub',getDocumentFileContent=function() return 'identity' end,
    getNormalizedXPointer=function(_,value) return value..'/text()' end}
local host={ui={document=document,view={view_mode='page'}},_reader_session_gen=1,discovery_epoch=1,client={},
    settings={data_dir='/synthetic',get=function() end,get_auth_scope=function() return scope end,
        auth_scope_matches=function(_,value) return value==scope end},
    library_db={accountKey=function() return 'account' end},detectWeReadBook=function() return nil end,
    isNetworkOnline=function() return true end,showList=function() return {switchItemTable=function(self,_,items) self.items=items end} end,
    showInfo=function() error('unexpected information dialog') end}
local chosen={text='Synthetic selection',pos0='/a',pos1='/b'}
assert(Selection.open(host,chosen));local first=assert(host._selection_thought_owner)
assert(Selection.open(host,chosen));local second=assert(host._selection_thought_owner)
assert(first~=second and #pending==2,'new selection did not replace the old owner')
pending[1]({entry={book_id='42'}})
assert(host._selection_thought_owner==second and not second.menu._shelf_closed,
    'late identity result cancelled the newer native selection')
Selection.cancel(host);pending[2]({entry={book_id='42'}})
assert(not host._selection_thought_owner,'late cancelled selection reopened a menu')

local function action(owner,label)
    for _,item in ipairs(owner.menu.items) do if item.text==label then return item.callback end end
end
assert(Selection.open(host,chosen));local owner=host._selection_thought_owner
pending[3]({entry=entry});table.remove(tasks,1)()
assert(#workers==4 and owner.verify_offline)
Selection.network_disconnected(host)
Selection.network_disconnected(host)
assert(workers[4].cancelled and #workers==5 and owner.offline_source)
pending[4]({reference={markText='late online reply'}})
assert(not owner.reference and host._selection_thought_owner==owner)
pending[5](workers[5].task())
assert(not action(owner,'Save highlight'));assert(action(owner,'Save highlight locally'))()
Selection.network_connected(host)
local stale_action=assert(action(owner,'Save highlight'))
local Popup=require('weread.ui.shelf_popup')
local dialog={};Popup.show(owner.menu,dialog,function() end)
Selection.network_disconnected(host);stale_action()
assert(Popup.current(owner.menu,dialog) and cloud_actions==0)
Popup.close(owner.menu);table.remove(tasks,1)()
assert(not action(owner,'Save highlight'))
assert(action(owner,'Save highlight locally'))()
Selection.network_connected(host);assert(action(owner,'Save highlight'))()
assert(local_actions==2 and cloud_actions==1)

Selection.cancel(host)
assert(Selection.open(host,chosen));owner=host._selection_thought_owner
Selection.network_disconnected(host)
assert(not workers[6].cancelled,'offline event cancelled local chapter identification')
pending[6]({entry=entry});table.remove(tasks,1)()
assert(#workers==7 and not owner.verify_offline)
Selection.cancel(host);pending[7](workers[7].task())
assert(not host._selection_thought_owner and not owner.reference)
print('PASS: native selection survives link loss using its original source input, with scoped menu actions')
