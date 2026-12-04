package.path='./?.lua;'..package.path
local state
local sha256=string.rep('a',64)
package.preload['ui/uimanager']=function() return {show=function() end,close=function() end,nextTick=function(_self,fn) fn() end} end
package.preload['ui/widget/confirmbox']=function() return {new=function(_self,value) return value end} end
package.preload['ui/widget/pathchooser']=function() return {new=function(_self,value) return value end} end
package.preload['ffi/util']=function() return {template=function(text,value) return (text:gsub('%%1',value)) end} end
package.preload['weread.lib.plugin_util']=function() return {tr=function(text) return text end} end
package.preload['weread.lib.personal_upload']=function() return {
    accepts_name=function(name) return type(name)=='string' and (name:lower():match('%.pdf$') or name:lower():match('%.epub$'))~=nil end,
    capture_original=function(path) if not state.invalid then return {path=path,name=path:match('[^/]+$')} end end,
    fingerprint=function(_,current) assert(current());state.scans=state.scans+1;return not state.read_failed and sha256 or nil end,
} end
package.preload['weread.ui.cached_chapter_open']=function() return {
    start=function(_,owner,current,task,complete)
        state.worker={owner=owner,task=task,complete=complete,current=current}
    end,
    cancel=function(_,owner)
        if state.worker and state.worker.owner==owner then state.worker=nil end
    end,
} end
package.preload['weread.lib.personal_original']=function() return {snapshot=function() return state.expected end,
    remember=function(_host,id,input,hash,expected)
    assert(hash==sha256 and expected==(state.expected or false))
    state.writes=state.writes+1;state.link={id=id,path=input.path};return not state.fail_save end,
    forget=function(_host,id,expected)
        if state.changed_link or id~='CB_old' or expected~=state.expected then return false end
        state.removed=true;return true
    end} end
local M=require('weread.ui.personal_original')
local checks=0
local function expect(value,label) checks=checks+1;assert(value,label) end
local function fixture()
    state={account='one',writes=0,scans=0};local view={};local book={book_id='CB_old'}
    local host={_reader_session_gen=1,discovery_epoch=1,_book_detail_view=view,ui={file_chooser={path='/books'},document={file='first.epub'}},
        library_db={accountKey=function() return state.account end},showInfo=function(_self,text) state.notice=text end,
        showBookMenu=function(self,selected) state.refreshed=selected;self._book_detail_view={} end}
    return host,book,view
end
local function finish(work,proof)
    if state.worker==work then state.worker=nil end
    if work.current() then work.complete(proof) end
end
local host,book,view=fixture();expect(M.start(host,book,view),'chooser did not open')
local chooser=host._personal_original_attach.chooser
expect(chooser.file_filter('book.PDF') and chooser.file_filter('book.epub') and not chooser.file_filter('book.exe'),'format filter incorrect')
chooser.onConfirm('/books/selected.epub');local dialog=host._personal_original_attach.dialog
expect(dialog.text:find('cannot verify',1,true) and dialog.text:find('does not sync',1,true),'manual association lacks matching and sync guidance')
dialog.ok_callback()
expect(state.worker and state.scans==0 and state.writes==0,'confirmation synchronously read or linked the file')
local work=state.worker;finish(work,work.task())
expect(state.writes==1 and state.link.id=='CB_old' and state.refreshed==book and state.notice:find('will not sync',1,true),'confirmed local association failed')
host,book,view=fixture();M.start(host,book,view);host._personal_original_attach.chooser.onConfirm('/books/a.pdf')
host._personal_original_attach.dialog.cancel_callback();expect(state.writes==0 and not host._personal_original_attach,'cancel wrote association')
for _,change in ipairs({'account','session','epoch','document','file','view','cancel'}) do
    host,book,view=fixture();M.start(host,book,view);host._personal_original_attach.chooser.onConfirm('/books/a.pdf')
    local stale=host._personal_original_attach.dialog
    if change=='account' then state.account='two' elseif change=='session' then host._reader_session_gen=2
    elseif change=='epoch' then host.discovery_epoch=2 elseif change=='document' then host.ui.document={}
    elseif change=='file' then host.ui.document.file='other.epub'
    elseif change=='view' then host._book_detail_view={} else M.cancel(host) end
    stale.ok_callback();expect(state.writes==0 and not state.refreshed,'stale association saved: '..change)
end
for _,change in ipairs({'account','suspend','view','cancel'}) do
    host,book,view=fixture();M.start(host,book,view);host._personal_original_attach.chooser.onConfirm('/books/a.pdf')
    host._personal_original_attach.dialog.ok_callback()
    work=assert(state.worker)
    local proof=work.task()
    if change=='account' then state.account='two'
    elseif change=='suspend' then host._weread_suspended=true
    elseif change=='view' then host._book_detail_view={}
    else M.cancel(host);expect(not state.worker,'cancellation left the fingerprint worker running') end
    finish(work,proof)
    expect(state.writes==0,'a stale completed fingerprint wrote the association: '..change)
end
host,book,view=fixture();state.invalid=true;M.start(host,book,view);host._personal_original_attach.chooser.onConfirm('/books/a.pdf')
expect(state.writes==0 and not host._personal_original_attach and state.notice:find('Could not use',1,true),'invalid file accepted')
host,book,view=fixture();state.fail_save=true;M.start(host,book,view);host._personal_original_attach.chooser.onConfirm('/books/a.pdf')
host._personal_original_attach.dialog.ok_callback();work=state.worker;finish(work,work.task())
expect(not state.refreshed and state.notice:find('Could not link',1,true),'failed save claimed success')
host,book,view=fixture();state.read_failed=true;state.expected={path='/books/previous.pdf'}
M.start(host,book,view);host._personal_original_attach.chooser.onConfirm('/books/a.pdf')
host._personal_original_attach.dialog.ok_callback();work=state.worker;finish(work,work.task())
expect(state.writes==0 and not state.refreshed and state.notice:find('Could not link',1,true),
    'an unreadable digest replaced an existing association')
host,book,view=fixture();state.expected={path='/books/a.pdf'}
expect(M.forget(host,book,view,state.expected),'unlink confirmation did not open')
local unlink=host._personal_original_attach.dialog
expect(unlink.text:find('original file and cloud book are kept',1,true),'unlink did not describe preserved files')
unlink.cancel_callback();expect(not state.removed and not host._personal_original_attach,'cancel unlinked')
host,book,view=fixture();state.expected={path='/books/a.pdf'};M.forget(host,book,view,state.expected)
state.changed_link=true;host._personal_original_attach.dialog.ok_callback()
expect(not state.removed and state.notice:find('changed',1,true),'changed association was unlinked')
host,book,view=fixture();state.expected={path='/books/a.pdf'};M.forget(host,book,view,state.expected)
state.account='two';host._personal_original_attach.dialog.ok_callback();expect(not state.removed,'stale account unlinked association')
host,book,view=fixture();state.expected={path='/books/a.pdf'};M.forget(host,book,view,state.expected)
host._personal_original_attach.dialog.ok_callback();expect(state.removed and state.refreshed==book,'confirmed unlink did not refresh')
print('PASS: manual local original association UI ('..checks..' checks)')
