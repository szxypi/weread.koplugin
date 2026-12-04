package.path='./?.lua;'..package.path
local existing,dialogs,queue={},{},{}
local function empty() return {} end
for _,name in ipairs({'ui/widget/inputdialog','ui/widget/progressbardialog','ui/widget/textviewer',
    'weread.ui.book_reviews_view','weread.lib.content','weread.lib.protocol'}) do package.preload[name]=empty end
package.preload['weread.lib.book_reviews']=function() return {format_date=function() return '' end} end
package.preload['weread.lib.logger']=function() return {info=function() end,warn=function() end,err=function() end} end
package.preload['ui/widget/confirmbox']=function() return {new=function(_self,value) return value end} end
package.preload['ui/uimanager']=function() return {
    show=function(_self,dialog) dialogs[#dialogs+1]=dialog end,close=function() end,
    scheduleIn=function(_self,delay,fn) assert(delay>=0.1);queue[#queue+1]=fn end,
} end
package.preload['weread.lib.plugin_util']=function() return {tr=function(text) return text end,T=function(text) return text end,
    log_error=tostring,display_error=tostring,file_exists=function(path) return existing[path]==true end} end
local Library=require('weread.ui.library')
package.loaded['weread.ui.download_recovery']={start=function(host,...) return host.downloader:start(...) end}
package.loaded['weread.ui.cached_chapter_open']={start=function(_host,_owner,current,task,done,options)
    assert(current())
    done(task())
    assert(options.on_cancel and options.on_stale)
    return true
end}
package.loaded['weread.lib.source_context']={location=function() return {} end,same_location=function() return true end}
package.loaded['weread.lib.chapter_cache_path']={file_stamp=function(path)
    local value=existing[path]
    return value and (value==true and 'file-stamp' or value)
end}
package.loaded['weread.lib.source_archive']={epub_container_readable=function() return true end,
    epub_chapter_readable=function() return true end}
package.loaded['weread.lib.chapter_cache_claim']={inspect=function()
    return {kind='single',uid='22',rendered_paths={chapter='OEBPS/text/chapter.xhtml'}}
end}
local checks=0
local function expect(value,label) checks=checks+1;assert(value,label or ('check '..checks)) end
local book,chapter={book_id='101',cached_chapters={}},{chapterUid=22,title='Chapter two'}
local function fixture()
    existing,dialogs,queue={},{},{}
    local epoch,pending=0,{book_id='101',chapter_uid=22}
    local auth={vid='101',epoch=1}
    local opens,downloads,cancels={},{},0
    local active=false
    local sync={pending_jump=pending}
    function sync:_scope() return {epoch=epoch} end
    function sync:chapter_request_current(value,scope) return self.pending_jump==value and scope.epoch==epoch end
    function sync:cloud_choice_current() return true end
    function sync:chapter_handoff(path) return function() return path end end
    function sync:cancel_pending_jump() self.pending_jump=nil;cancels=cancels+1 end
    local host={progress_sync=sync,ui={document={file='/source.epub'}},
        settings={get_auth_scope=function() return auth end,auth_scope_matches=function(_,scope) return scope==auth end,
            get_book=function() return book end},library_db={accountKey=function() return 'owner' end},
        downloader={start=function(_self,_book,_chapters,_suffix,options)
        downloads[#downloads+1]=options;active=true
    end},safeCallback=function(_self,_label,fn) return fn end,
        showInfo=function(self,message) self.info=message end,
        openFile=function(self,path,handoff,_book,_resume,options)
            assert(not active,'chapter opened before downloader cleanup')
            local guard=options.dispatch_guard
            if not guard(false) then return false end
            self.discovery_epoch=(self.discovery_epoch or 0)+1
            if self.while_closing then self:while_closing() end
            if not guard(true) then return false end
            opens[#opens+1]={path=path,handoff=handoff}
        end}
    setmetatable(host,{__index=Library})
    local function drain() while #queue>0 do table.remove(queue,1)() end end
    return {host=host,sync=sync,opens=opens,downloads=downloads,drain=drain,
        invalidate=function() epoch=epoch+1;sync.pending_jump={} end,
        complete=function(ok,path)
            local receipt
            if ok then
                book.cached_chapters['22']=path;existing[path]=true
                receipt={path=path,book_id='101',chapter_uid='22',stamp='file-stamp'}
            end
            downloads[#downloads].on_complete(ok,path,receipt);active=false
        end,
        counters=function() return cancels end}
end
local cached=fixture();book.cached_chapters['22']='/cached.epub';existing['/cached.epub']=true
expect(cached.host:openProgressTargetChapter(book,chapter),'cached target rejected')
expect(#cached.opens==1 and type(cached.opens[1].handoff)=='function' and #dialogs==0,'cached target lost after-open handoff')
local claims=require('weread.lib.chapter_cache_claim')
local inspect=claims.inspect;claims.inspect=function() return {kind='unknown'} end
book.cached_chapters['23']='/cached.epub'
local ambiguous=fixture();existing['/cached.epub']=true;assert(ambiguous.host:openProgressTargetChapter(book,chapter))
expect(#ambiguous.opens==0 and dialogs[#dialogs].text:find('cannot be confirmed',1,true),
    'unverified shared cache was opened as the cloud target')
claims.inspect=inspect
local changed=fixture();existing['/cached.epub']=true
function changed.host:while_closing() existing['/cached.epub']='replacement' end
assert(changed.host:openProgressTargetChapter(book,chapter))
expect(#changed.opens==0 and changed.host.info and changed.counters()==1,
    'a late archive replacement was handed off or left the pending request live')
book.cached_chapters={}
local stale=fixture();assert(stale.host:openProgressTargetChapter(book,chapter))
local old=dialogs[#dialogs];stale.invalidate();old.ok_callback();old.cancel_callback()
expect(#stale.downloads==0 and stale.counters()==0,'stale prompt downloaded or cancelled a new target')
local current=fixture();assert(current.host:openProgressTargetChapter(book,chapter));dialogs[#dialogs].ok_callback()
expect(#current.downloads==1 and current.downloads[1].open_on_complete~=true,'downloader retained unscoped automatic open')
expect(current.downloads[1].silent_completion and current.downloads[1].offer_read==false,'download could show an unscoped read prompt')
expect(type(current.downloads[1].recovery_current)=='function' and current.downloads[1].recovery_current(),
    'target download lost its navigation guard')
current.complete(true,'/new.epub')
expect(#current.opens==0 and #queue==1,'download callback opened before cleanup')
current.drain()
expect(#current.opens==1 and current.opens[1].path=='/new.epub' and current.opens[1].handoff,
    'current successful download did not hand off once')
local replaced=fixture();assert(replaced.host:openProgressTargetChapter(book,chapter));dialogs[#dialogs].ok_callback()
replaced.complete(true,'/old.epub');replaced.invalidate();replaced.drain()
expect(#replaced.opens==0,'late successful download overrode a new navigation request')
book.cached_chapters={}
local failed=fixture();assert(failed.host:openProgressTargetChapter(book,chapter));dialogs[#dialogs].ok_callback()
failed.invalidate();failed.complete(false,'failed')
expect(failed.counters()==0,'old failed download cancelled a new target')
local owned_failure=fixture();assert(owned_failure.host:openProgressTargetChapter(book,chapter));dialogs[#dialogs].ok_callback()
owned_failure.complete(false,'failed');expect(owned_failure.counters()==1,'current failure did not release its pending target')
local switch_args,file_args
local forwarded={closeWeReadUI=function() end,ui={document={},switchDocument=function(_self,...) switch_args={...} end}}
local callback=function() end
Library.openFile(forwarded,'/book.epub',callback)
expect(switch_args[1]=='/book.epub' and switch_args[3]==callback,'ReaderUI switch lost native after-open callback')
forwarded.ui={openFile=function(_self,...) file_args={...} end}
Library.openFile(forwarded,'/book.epub',callback)
expect(file_args[1]=='/book.epub' and file_args[5]==callback,'FileManager open lost native after-open callback')
print(('progress_target_navigation_spec: %d checks'):format(checks))
