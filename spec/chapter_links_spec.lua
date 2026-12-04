-- luacheck: ignore 311
package.path='./?.lua;' .. package.path
local queue,workers={},{}
local fixture
package.preload['ui/uimanager']=function() return {
    scheduleIn=function(_self,delay,fn) assert(delay>=0.1);queue[#queue+1]=fn end,
    unschedule=function(_self,fn) for index,task in ipairs(queue) do if task==fn then table.remove(queue,index);return end end end,
    show=function(_self,widget) fixture.state.dialog=widget end,
    close=function(_self,widget) widget:onCloseWidget() end,
} end
package.preload['ui/widget/confirmbox']=function() return {new=function(_,o) return o end} end
package.preload['weread.ui.cached_chapter_open']=function() return {
    stamp=function(path) return fixture.stamp(path) end,
    matches_opened_file=function(path,stamp) return fixture.stamp(path)==stamp end,
    cancel=function() end,
} end
package.preload['weread.lib.cached_catalog_snapshot']=function()
    local function read(_host,book)
        fixture.state.catalog_reads=fixture.state.catalog_reads+1
        return book.chapters,fixture.snapshot()
    end
    return {read=read,current=function(_host,_book,snapshot)
        return snapshot and snapshot.revision==fixture.snapshot().revision
    end}
end
package.preload['weread.lib.plugin_util']=function() return {tr=function(value) return value end} end
package.preload['weread.lib.book_file_identity']=function() return {read_document=function(doc) return doc.identity end} end
package.preload['weread.lib.source_context']=function() return {
    location=function(doc) return {page=doc.page} end,same_location=function(a,b) return a and b and a.page==b.page end} end
package.preload['weread.lib.memory_worker']=function() return {new=function()
    local worker={cancel=function(self) self.cancelled=true end,start=function(self,task,callback)
        local snapshot,uid=fixture.snapshot(),fixture.source_uid
        self.task=task
        fixture.state.worker_starts=(fixture.state.worker_starts or 0)+1
        self.deliver=callback
        self.callback=function(result)
            if result.kind then
                result.snapshot,result.uid,result.catalog=snapshot,uid,snapshot.revision
                if result.target_path then result.target_stamp=fixture.stamp(result.target_path) end
                if result.kind=='needs_download' then result.download_chapter={chapterUid=2,title='Note'} end
            end
            return callback(result)
        end
        return true
    end}
    workers[#workers+1]=worker;return worker
end} end
local M=require('weread.ui.chapter_links')
local History=require('weread.lib.chapter_link_history')
local Access=require('weread.lib.read_access')
local count=0
local function expect(value,message) count=count+1;assert(value,message) end
local function pump() local tasks=queue;queue={};for _i,fn in ipairs(tasks) do fn() end end
local function setup()
    queue,workers={},{}
    local state={owner='owner',epoch=1,opens=0,messages=0,cancels=0,downloads=0,native=0,
        book_reads=0,catalog_reads=0,auth_reads=0,hashes=0}
    local files={['/a.epub']={uid='1',id=string.rep('a',64)},['/b.epub']={uid='2',id=string.rep('b',64)}}
    local book={bookId='900001',chapters={{chapterUid=1,files={'body.xhtml'}},{chapterUid=2,files={'notes.xhtml'}}},
        cached_chapters={['1']='/a.epub',['2']='/b.epub'}}
    local function encode(item)
        if type(item)~='table' then return type(item)..':'..tostring(item) end
        local out={}
        for key,child in pairs(item) do out[#out+1]=encode(key)..'='..encode(child) end
        table.sort(out)
        return table.concat(out,'|')
    end
    fixture={state=state,stamp=function(path) return files[path] and files[path].id end,snapshot=function()
        local rows={}
        for index,chapter in pairs(book.chapters) do
            rows[index]={uid=chapter.chapterUid or chapter.uid,idx=chapter.chapterIdx,href=chapter.href,files=chapter.files or {}}
        end
        return {kind='file',revision=encode(rows)}
    end}
    local client={json_encode=function(_self,value)
        state.hashes=state.hashes+1
        return encode(value)
    end}
    local settings={get_book=function(_, id, legacy)
            assert(id=='900001' and legacy)
            state.book_reads=state.book_reads+1
            return book
        end,get_auth_scope=function() state.auth_reads=state.auth_reads+1;return {epoch=state.epoch} end,
        auth_scope_matches=function(_self,auth) return auth and auth.epoch==state.epoch end}
    local make
    make=function(path)
        local record=assert(files[path]);local doc={file=path,page=1,identity={chapter_count=1,file_id=record.id}}
        function doc:isXPointerInDocument(xp) return type(xp)=='string' and (xp:sub(1,1)=='/' or xp:match('^#_doc_fragment_0_ '))~=nil end
        local host={_current_weread_book_id='900001',_reader_session_gen=1,settings=settings,client=client,
            library_db={accountKey=function() return state.owner end},ui={document=doc,view={view_mode='page'}}}
        local rolling={xpointer='/body/start'};host.ui.rolling=rolling
        function rolling:onGotoXPointer(xp) self.xpointer=xp end
        function rolling:onGotoPage(page) doc.page=page;self.xpointer='/body/page' .. page end
        local link={location_stack={},forward_location_stack={}};host.ui.link=link
        function link:getCurrentLocation() return {xpointer=rolling.xpointer} end
        function link:compareLocationToCurrent(loc) return loc.xpointer==rolling.xpointer end
        function link:onGotoLink() state.native=state.native+1;return 'native' end
        function link:onGoBackLink() state.native=state.native+1;return 'native' end
        function link:onGoForwardLink() state.native=state.native+1;return 'native' end
        host.progress_sync={navigation_generation=0,checkpoint_local=function() state.checkpoints=(state.checkpoints or 0)+1 end,
            begin_file_resume_departure=function() end,begin_file_resume=function(self) self.navigation_generation=1;return {} end,
            finish_file_resume=function(_self,_frame,applied) state.applied=applied end}
        function host:getChapterFileEvidence(_book,file)
            for _,chapter in ipairs(book.chapters) do
                if Access.cached_chapter(book.cached_chapters,tostring(chapter.chapterUid))==file then return {uid=chapter.chapterUid} end
            end
            return {}
        end
        function host:isNetworkLinkAvailable() return not state.disconnected end
        function host:showBusy(_text,cancel) self.busy_message={};state.cancel=cancel end
        function host:closeBusy() self.busy_message=nil end
        function host:showTransientInfo(message) state.messages=state.messages+1;state.message=message end
        host.downloader={cancelRequest=function() state.cancels=state.cancels+1 end,
            hasRequest=function(_self,callback) return not state.displaced_download and callback==state.download_callback end,
            start=function(_self,_book,chapters,suffix,options)
                expect(chapters[1].chapterUid==2 and suffix=='chapter' and options.single_chapter and options.silent_completion and not options.offer_read,'existing single chapter producer not used')
                state.downloads=state.downloads+1;state.download_options=options
                if state.start_outage then options.on_complete(false,'reading_unavailable') end
                state.download_callback=options.on_complete
                return state.download_started~=false
            end}
        function host:openFile(target,callback)
            state.opens=state.opens+1;M.detach(self);self._reader_session_gen=self._reader_session_gen+1
            local child=make(target);state.child=child;M.attach(child)
            fixture.source_uid=files[target].uid
            if state.before_handoff then state.before_handoff(child) end
            callback({weread=child,document=child.ui.document,rolling=child.ui.rolling,link=child.ui.link})
        end
        return host
    end
    local host=make('/a.epub');fixture.source_uid='1';expect(M.attach(host),'standalone hooks missing')
    expect(state.book_reads==0 and state.catalog_reads==0 and state.auth_reads==0 and state.hashes==0,
        'installing chapter hooks prepared an unused catalog')
    local function click() return host.ui.link:onGotoLink({xpointer='OEBPS/text/notes.xhtml#note',from_xpointer='/body/link'}) end
    local function ready()
        return {kind='ready',source_sha256=string.rep('c',64),target_uid='2',target_path='/b.epub',
            target_file_id=files['/b.epub'].id,target_sha256=string.rep('d',64),anchor='literal%2A'}
    end
    return host,state,book,click,ready,files
end
local host,state,book,click,ready=setup()
expect(click()==true and state.opens==0,'link did not await worker')
for _=1,5 do M.view_changed(host) end
expect(state.book_reads==0 and state.catalog_reads==0 and state.hashes==0 and state.auth_reads==1,
    'launch or an unchanged viewport reloaded the selected book on the interface')
workers[1].callback(ready())
expect(state.opens==1 and state.child.ui.rolling.xpointer=='#_doc_fragment_0_ literal%2A','literal target not applied')
expect(state.book_reads==2 and state.catalog_reads==0 and state.hashes==0,
    'completion and handoff should check the snapshot without reloading the catalog')
expect(state.applied and state.child.progress_sync.verified~=true,'local link must not grant cloud verification')
local target,index=History.candidate(state.child.ui.link,'back')
expect(target and index==1 and target.location.xpointer=='/body/start','source return frame lost')
expect(target.sha256==string.rep('c',64) and target.location.marker_xpointer=='/body/link','source receipt/marker missing')
local child=state.child
book.chapters[2].href='replacement.xhtml'
expect(child.ui.link:onGoBackLink()==true and #workers==2 and #child.ui.link.location_stack==1,
    'Back changed history before checking a stale catalog')
workers[2].deliver(workers[2].task())
expect(state.opens==1 and not child._chapter_link_job,'Back used history after the catalog changed')
book.chapters[2].href=nil
child.ui.link:onGoBackLink()
expect(state.opens==1 and #child.ui.link.location_stack==1,'Back mutated stacks before validation')
workers[3].callback({kind='ready',source_sha256=string.rep('d',64),target_uid='1',target_path='/a.epub',target_file_id=string.rep('a',64)})
expect(state.opens==2 and state.child.ui.rolling.xpointer=='/body/start','Back exact native location failed')
expect(state.catalog_reads==1,'unchanged history reloaded the catalog')
expect(History.candidate(state.child.ui.link,'forward').path=='/b.epub','reverse boundary missing')
state.child.ui.link:onGoForwardLink()
workers[4].callback(ready())
expect(state.opens==3 and state.child.ui.rolling.xpointer=='#_doc_fragment_0_ literal%2A','Forward lost exact target')

host,state,book,click,ready=setup();click();local stale=workers[1];click();stale.callback(ready())
expect(host._chapter_link_job and not workers[2].cancelled and state.opens==0,'stale callback cancelled newer navigation')
workers[2].callback(ready());expect(state.opens==1,'newer valid navigation lost')
for _i,change in ipairs({'page','marker','account','auth','catalog','cache','identity','session','document','link'}) do
    host,state,book,click,ready=setup();click()
    if change=='page' then host.ui.document.page=2
    elseif change=='marker' then host.ui.rolling.xpointer='/body/moved'
    elseif change=='account' then state.owner='other'
    elseif change=='auth' then state.epoch=2
    elseif change=='catalog' then book.chapters[2].files={'changed.xhtml'}
    elseif change=='cache' then book.cached_chapters['1']='/changed.epub'
    elseif change=='identity' then host.ui.document.identity.file_id=string.rep('e',64)
    elseif change=='session' then host._reader_session_gen=2
    elseif change=='document' then host.ui.document={}
    elseif change=='link' then host.ui.link={} end
    workers[1].callback(ready())
    expect(state.opens==0 and not host._chapter_link_job,'stale ' .. change .. ' opened target')
end
for _,change in ipairs({
    function(chapters) chapters[2].chapterUid='2' end,
    function(chapters) chapters[2].chapterIdx=3 end,
    function(chapters) chapters[2].href='replacement.xhtml' end,
    function(chapters) chapters[1],chapters[2]=chapters[2],chapters[1] end,
    function(chapters) chapters[2].files={'appendix.xhtml','notes.xhtml'} end,
    function(chapters) chapters[2].files.extra='unexpected.xhtml' end,
    function(chapters) chapters[2].files[1]=nil end,
}) do
    host,state,book,click,ready=setup()
    book.chapters[2].files[2]='appendix.xhtml'
    click()
    change(book.chapters)
    workers[1].callback(ready())
    expect(state.opens==0 and not host._chapter_link_job and state.catalog_reads==0 and state.hashes==0,
        'changed routing metadata passed the worker boundary')
end
host,state,book,click,ready=setup()
book.chapters[1].files=nil
click()
book.chapters[1].files={}
book.chapters[2].title='Updated display title'
workers[1].callback(ready())
expect(state.opens==1 and state.applied and state.hashes==0,
    'equivalent cached routing snapshot invalidated the link')
host,state,book,click,ready=setup();click();host.ui.document.page=2;M.view_changed(host)
expect(workers[1].cancelled and not host._chapter_link_job,'movement did not cancel own worker')
host,state,book,click,ready=setup();click();pump();state.cancel();workers[1].callback(ready())
expect(state.opens==0 and not host._chapter_link_job,'explicit cancel opened target')
host,state,book,click,ready=setup();click();workers[1].callback({kind='unavailable'})
expect(state.opens==0 and state.messages==1,'unverified target opened')
host,state,book,click,ready=setup();book.cached_chapters['2']=nil;click()
workers[1].callback({kind='needs_download',target_uid='2'})
expect(state.downloads==1 and state.opens==0 and state.book_reads==1 and state.catalog_reads==0,
    'missing target reloaded the catalog to start a download')
book.cached_chapters['2']='/b.epub';state.download_callback(true);pump()
expect(#workers==1 and workers[1].task and state.opens==0 and state.catalog_reads==0,
    'download completion bypassed the worker')
workers[1].callback(ready())
expect(state.opens==1 and state.book_reads==4 and state.catalog_reads==0 and state.hashes==0,
    'downloaded chapter reloaded the catalog on the interface')
host,state,book,click,ready=setup();click();workers[1].callback({kind='needs_download',target_uid='2'})
book.chapters[2].files={'replacement.xhtml'};state.download_callback(true);pump()
expect(not host._chapter_link_job and workers[1].cancelled and state.opens==0,
    'a changed catalog was used after download completion')
for _,change in ipairs({'catalog','account','target'}) do
    host,state,book,click,ready=setup();click()
    state.before_handoff=function(next_reader)
        if change=='catalog' then book.chapters[2].files={'replacement.xhtml'}
        elseif change=='account' then state.epoch=state.epoch+1
        else next_reader.ui.document.identity.file_id=string.rep('e',64) end
    end
    workers[1].callback(ready())
    expect(state.opens==1 and not state.applied and state.child.ui.rolling.xpointer=='/body/start',
        'reader handoff applied the old anchor after changing '..change)
end
host,state,book,click,ready=setup();click();workers[1].callback({kind='needs_download',target_uid='2'});M.cancel(host)
state.download_callback(true);pump();expect(state.opens==0 and state.cancels==1,'owned downloader cancellation failed')
host,state,book,click,ready=setup();click();workers[1].callback({kind='needs_download',target_uid='2'});state.download_callback(false);pump()
expect(state.opens==0 and state.messages==1,'failed download opened target')
host,state,book,click,ready=setup();state.download_started=false;click();workers[1].callback({kind='needs_download',target_uid='2'})
expect(state.opens==0 and not host._chapter_link_job,'busy downloader left navigation pending')
host,state,book,click,ready=setup();click();workers[1].callback({kind='needs_download',target_uid='2'});state.download_callback(true);pump()
workers[1].callback({kind='needs_download',target_uid='2'})
expect(state.downloads==1 and state.messages==1,'unverified download was blindly retried')
host,state,book,click=setup();click();state.disconnected=true;workers[1].callback({kind='needs_download',target_uid='2'})
expect(state.downloads==0 and state.messages==1 and not host._chapter_link_job,'lost Wi-Fi started a download')
for _,outage in ipairs({'disconnect','service','during_start','network_completion','offline_completion'}) do
    host,state,book,click,ready=setup();book.cached_chapters['2']=nil
    click();state.start_outage=outage=='during_start';state.download_started=not state.start_outage
    workers[1].callback({kind='needs_download',target_uid='2'})
    local download=assert(state.download_callback)
    expect(state.download_options.reading_cached_fallback,'chapter link download did not opt into cached recovery')
    book.cached_chapters['2']='/b.epub'
    if outage=='disconnect' then
        state.disconnected=true;M.network_disconnected(host);state.disconnected=false
    end
    if outage~='during_start' then
        download(false,outage=='network_completion' and 'network_unavailable'
            or outage=='offline_completion' and 'offline' or 'reading_unavailable')
    end
    download(true);pump()
    expect(state.worker_starts==2 and state.opens==0 and state.cancels==0,
        outage..' did not reverify the saved chapter exactly once')
    workers[1].callback(ready())
    expect(state.opens==1 and state.applied and state.downloads==1 and not host._chapter_link_job,
        outage..' did not open the verified target')
end
for _,outcome in ipairs({'saved','unavailable','new_link'}) do
    host,state,book,click,ready=setup();book.cached_chapters['2']=nil
    click();workers[1].callback({kind='needs_download',target_uid='2'})
    local callback=assert(state.download_callback)
    state.displaced_download=true
    M.network_disconnected(host)
    expect(not state.download_options.read_current(),'a displaced request could still start after disconnect')
    M.network_disconnected(host);callback(true)
    if outcome=='saved' then book.cached_chapters['2']='/b.epub' end
    if outcome=='new_link' then
        host.ui.document.page=2;M.view_changed(host);click()
        local new_request=host._chapter_link_job
        pump()
        expect(host._chapter_link_job==new_request and state.worker_starts==2 and state.opens==0 and state.messages==0,
            'late completion displaced a new link after the page changed')
    else
        pump()
        expect(state.worker_starts==2 and state.downloads==1 and state.opens==0,
            'a displaced request did not run exactly one saved chapter lookup')
        workers[1].callback(outcome=='saved' and ready() or {kind='needs_download',target_uid='2'})
        expect(not host._chapter_link_job and state.downloads==1 and (outcome=='saved' and state.applied
            or outcome=='unavailable' and state.opens==0 and state.messages==1),
            'a displaced request failed to open the verified target or report a missing copy')
    end
end
host,state,book,click=setup();click();M.network_disconnected(host)
workers[1].callback({kind='needs_download',target_uid='2'})
expect(state.worker_starts==1 and state.downloads==0 and state.opens==0 and not host._chapter_link_job
    and state.message=='The linked chapter is unavailable offline. Connect to download it.',
    'disconnect replaced the local check or a quick reconnect started its download')
host,state,book,click=setup();click();workers[1].callback({kind='needs_download',target_uid='2'})
M.network_disconnected(host);state.download_callback(false,'reading_unavailable');pump()
workers[1].callback({kind='needs_download',target_uid='2'})
expect(state.downloads==1 and state.opens==0 and not host._chapter_link_job
    and state.message=='The linked chapter is unavailable offline. Connect to download it.',
    'an interrupted request with no target did not stay at the original reader')
local function offline_offer(change)
    local owner,current,record,tap,_,copies=setup()
    current.disconnected=true
    function owner:showSavedChapters(id,detail,opts)
        assert(id=='900001' and not detail)
        current.list=opts
    end
    tap();workers[1].callback({kind='needs_download',target_uid='2'})
    local dialog=current.dialog
    expect(dialog and dialog.ok_text=='Downloaded chapters' and not owner._chapter_link_job
        and owner.ui.rolling.xpointer=='/body/start' and #owner.ui.link.location_stack==0,
        'an unavailable link did not preserve the source and offer offline choices')
    if change=='cancel' then dialog:onCloseWidget()
    elseif change=='file' then copies['/a.epub'].id=string.rep('f',64)
    elseif change=='account' then current.owner='foreign'
    elseif change=='catalog' then record.chapters[2].files={'changed.xhtml'}
    elseif change=='sleep' then owner._weread_suspended=true;M.cancel(owner)
    elseif change=='page' then owner.ui.document.page=2;M.view_changed(owner) end
    dialog.ok_callback()
    expect(current.opens==0 and current.downloads==0,'opening the chooser navigated or downloaded')
    if change then
        expect(not current.list and not owner._chapter_link_fallback,'stale '..change..' offer opened the chooser')
    else
        local list=assert(current.list)
        expect(list.current_chapter=='1' and list.unavailable_chapter=='2' and list.is_current()
            and list.load_book()==record,'offline alternatives lost the source book or admitted the unavailable target')
        owner.ui.document.page=2;M.view_changed(owner)
        expect(not list.is_current(),'an old downloaded chapter list survived a page turn')
    end
end
offline_offer()
for _,change in ipairs({'cancel','file','account','catalog','sleep','page'}) do offline_offer(change) end
host,state,book,click,ready=setup();click();workers[1].callback({kind='needs_download',target_uid='2'})
M.network_disconnected(host);expect(state.cancels==0 and host._chapter_link_job,'disconnect cancelled local publication')
state.download_callback(true);pump();workers[1].callback(ready())
expect(state.applied and state.opens==1,'the chapter published offline did not open its anchor')
host,state,book,click,ready=setup()
expect(host.ui.link:onGotoLink({xpointer='https://example.org/book'})=='native','external URL claimed')
expect(host.ui.link:onGotoLink({xpointer='#_doc_fragment_0_ local'})=='native','local native link claimed')
expect(host.ui.link:onGoBackLink()=='native' and host.ui.link:onGoForwardLink()=='native'
    and state.book_reads==0 and state.catalog_reads==0 and state.auth_reads==0 and state.hashes==0,
    'native links or empty history prepared a catalog')
local wrapper=host.ui.link.onGotoLink;local later=function() end;host.ui.link.onGotoLink=later;M.detach(host)
expect(host.ui.link.onGotoLink==later,'detach removed later third party handler')
expect(wrapper(host.ui.link,{xpointer='OEBPS/text/notes.xhtml#note'})=='native','detached stale handler retained ownership')
host,state,book,click,ready=setup();book.chapters[4]={chapterUid=4,files={'notes.xhtml'}}
click();workers[1].deliver(workers[1].task())
expect(state.opens==0 and not host._chapter_link_job,'sparse source catalog was silently projected')
host,state,book,click,ready=setup();book.chapters[2].files={[2]='notes.xhtml'}
click();workers[1].deliver(workers[1].task())
expect(state.opens==0 and not host._chapter_link_job,'sparse source paths were silently projected')
host,state,book,click,ready=setup();state.owner=nil
expect(click()=='native' and not host._chapter_link_job and state.book_reads==0,
    'signed-out chapter link prepared a catalog or claimed native fallback')
state.owner='owner';book.cached_chapters={[1]='/a.epub',[2]='/b.epub'}
expect(click()==true and host._chapter_link_job,'current auth or legacy cache keys were rejected after open')
workers[1].callback(ready());expect(state.opens==1,'verified numeric chapter mapping did not open the target')
host,state,book,click=setup();book.bookId='990900'
click();workers[1].deliver(workers[1].task())
expect(state.opens==0 and not host._chapter_link_job and state.catalog_reads==0,
    'conflicting cached book was used for chapter navigation')
host,state,book,click,ready=setup();click();local detached=workers[1];M.detach(host);detached.callback(ready())
expect(state.opens==0 and detached.cancelled,'closed source accepted a late worker result')
host,state,book,click,ready=setup();click();workers[1].callback(ready());local target_host=state.child
local boundary_before=#target_host.ui.link.location_stack
target_host.ui.link:onGoBackLink();workers[2].callback({kind='unavailable'})
expect(state.opens==1 and #target_host.ui.link.location_stack==boundary_before,'failed return consumed native history')
expect(target_host.ui.link:onGoBackLink()==true,'failed return could not be retried')
local nested_limit={back={},forward={},location={xpointer='/old'}}
for n=1,100 do nested_limit={back={History.marker({xpointer='/old'},nested_limit)},forward={},location={xpointer='/old'}} end
local limited=select(1,History.stacks({location_stack={History.marker({xpointer='/now'},nested_limit)},forward_location_stack={}}))
local depth=0
while #limited>0 do
    local node=History.candidate({location_stack=limited,compareLocationToCurrent=function() return false end},'back')
    if not node then break end
    depth=depth+1;limited=node.back
end
expect(depth==History.MAX_FRAMES,'cross-file memory history is not bounded')
local saved={xpointer='/one'};local nested={back={},forward={},location=saved}
local link={location_stack={{xpointer='/old'},History.marker(saved,nested),{xpointer='/same'}},forward_location_stack={},
    compareLocationToCurrent=function(_self,value) return value.xpointer=='/same' end}
local boundary,index2=History.candidate(link,'back')
expect(boundary==nested and index2==2,'same-page top hid cross-file boundary')
local back,forward=History.stacks(link,'back',index2)
expect(#back==1 and #forward==0 and #link.location_stack==3,'history snapshot mutated live stack')
print('chapter_links_spec: ' .. count .. ' checks passed')
