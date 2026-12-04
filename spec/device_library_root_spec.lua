-- A directory becomes a saved library only after KOReader confirms the selection.
local UI = { pending={} }
function UI:getTopmostVisibleWidget() return self.top end
function UI:close(widget) self.top=widget.parent end
function UI:nextTick(fn) self.pending[#self.pending+1]=fn end
function UI:show(widget) self.top=widget end
function UI:isWidgetShown(widget) return self.top==widget end
package.loaded['ui/uimanager'] = UI
package.loaded['ui/widget/pathchooser'] = {new=function(_,args) return args end}
package.loaded['weread.lib.plugin_util'] = {tr=function(s) return s end}
local paths={['/books']='directory',['/home']='directory',['/new']='directory'}
package.loaded['libs/libkoreader-lfs'] = {attributes=function(path) return paths[path] end}
package.loaded['ffi/util'] = {realpath=function(path) return paths[path] and path end}
package.loaded.device={home_dir='/home'}
local settings={home_dir='/home'}
G_reader_settings={
    readSetting=function(_,k) return settings[k] end,
    saveSetting=function(_,k,v) settings[k]=v end,
    flush=function() end,
}
local Root=require('weread.ui.device_library_root')
local host={settings={},ui={file_chooser={path='/books'}},showInfo=function(self,msg) self.message=msg end}
local parent,selected,valid={},nil,true
local function choose()
    UI.top=parent
    assert(Root.choose(host,parent,function() return valid end,function(path) selected=path end))
    return assert(parent._shelf_popup)
end
local function close(chooser)
    chooser:onCloseWidget()
    UI.top=parent
    for _,fn in ipairs(UI.pending) do fn() end
    UI.pending={}
end
assert(Root.sort(host)=='name')
Root.set_sort(host,'modified')
assert(Root.sort(host)=='modified')
assert(not Root.get(host))
local chooser=choose()
assert(chooser.path=='/books' and chooser.select_directory and not chooser.select_file)
close(chooser)
assert(not selected and not Root.get(host))
chooser=choose();chooser.onConfirm('/new');close(chooser)
assert(selected=='/new' and Root.get(host)=='/new')
selected=nil
chooser=choose()
assert(chooser.path=='/new')
chooser.onConfirm('/books')
host.settings.mock_endpoint='isolated-test'
close(chooser)
assert(not selected and not Root.get(host) and Root.sort(host)=='name')
host.settings.mock_endpoint=nil
assert(Root.get(host)=='/new')
chooser=choose();chooser.onConfirm('/books');valid=false;close(chooser)
assert(not selected and Root.get(host)=='/new')
valid=true
chooser=choose();chooser.onConfirm('/books');paths['/books']=nil;close(chooser)
assert(host.message and not selected and Root.get(host)=='/new')
paths['/new']=nil
chooser=choose();assert(chooser.path=='/home');close(chooser)
assert(Root.get(host)=='/new','temporarily unavailable root should remain selected')
print('PASS: library folder selection and stale/suspended profile guards')
