-- Cross-file links between verified earlier chapter EPUBs in the native reader.
local repo,evidence=assert(arg[1]),assert(arg[2])
local home=assert(os.getenv('KO_HOME'))
require('setupkoenv')
local fixtures=assert(debug.getinfo(1,'S').source:match('^@(.*/)'))
dofile(fixtures..'offline_network_guard.lua')()
package.path=repo..'/?.lua;'..package.path
G_defaults=require('luadefaults'):open()
G_reader_settings=require('luasettings'):open(home..'/settings.reader.lua')
G_reader_settings:saveSetting('extra_plugin_paths',{home..'/plugins'})
G_reader_settings:saveSetting('tap_to_follow_links',true)
local Device=require('device')
require('document/canvascontext'):init(Device)
assert(require('weread.lib.mock_environment').save{
    enabled=true,host='127.0.0.1',port=assert(tonumber(os.getenv('WEREAD_MOCK_PORT'))),
})
local Loader=require('pluginloader')
Loader.enabled_plugins,Loader.disabled_plugins,Loader.loaded_plugins={},{},{}
for _,entry in ipairs(Loader:_discover()) do if entry.name=='weread' then Loader:_load{entry} end end
assert(#Loader.enabled_plugins==1)
package.path=repo..'/?.lua;'..package.path
local UI=require('ui/uimanager')
local Reader=require('apps/reader/readerui')
local FM=require('apps/filemanager/filemanager')
local Content=require('weread.lib.content')
local Identity=require('weread.lib.book_file_identity')
local Claims=require('weread.lib.chapter_cache_claim')
local Client=require('weread.lib.client')
local Crypto=require('weread.lib.crypto')
local Plan=require('weread.lib.native_direct_batch_plan')
local Retained=require('weread.lib.retained_link_catalog')
local fs=require('libs/libkoreader-lfs')
local socket=require('socket')
local Json=require('json')
local kind=assert(os.getenv('WEREAD_TEST_CHAPTER_LINK_CHECKPOINT'))
local network=require('ui/network/manager')
local online=false
function network:isConnected() return online end
local attempts=evidence..'/earlier-link-network-attempt'
function Client:request()
    local file=assert(io.open(attempts,'ab'));file:write('attempt\n');file:close()
    error('earlier link tried to access the service')
end
local function tick() UI:setInputTimeout(0);UI:handleInput() end
local function wait_for(ready,message)
    local deadline=socket.gettime()+15
    repeat
        tick()
        if ready() then return end
        socket.sleep(.01)
    until socket.gettime()>deadline
    error(message)
end
local function read(path)
    local file=assert(io.open(path,'rb'));local data=assert(file:read('*a'));file:close();return data
end
local function write(path,data)
    local file=assert(io.open(path,'wb'));assert(file:write(data));assert(file:close())
end
local function tap(reader,index)
    local links={}
    for _,link in ipairs(reader.document:getPageLinks()) do
        if link.segments and #link.segments>0 then links[#links+1]=link end
    end
    local rect=assert(links[index],'missing visible link').segments[1]
    local point=require('ui/geometry'):new{x=math.floor((rect.x0+rect.x1)/2),y=math.floor((rect.y0+rect.y1)/2)}
    local gesture={pos=point}
    assert(reader.link:getLinkFromGes(gesture));reader.link:onTap(nil,gesture)
end
UI:setRunForeverMode();UI:setInputTimeout(0)
FM:showFiles(home);tick()
local host=assert(FM.instance.weread)
local settings=host.settings
local sync=settings:get('sync');sync.pull_on_open=false;sync.enabled=false;settings:set('sync',sync)
local cache=settings:get('cache');cache.auto_prefetch_next_chapter=false;settings:set('cache',cache)
local id='900001'
local result_path=evidence..'/chapter-links-earlier-result.json'
local input_path=evidence..'/chapter-links-earlier-reopen.json'
local tr=require('weread.lib.plugin_util').tr
local function showed_target(previous,uid)
    local reader=Reader.instance
    return reader and reader~=previous and reader.weread:isRetainedChapter()
        and Identity.read_document(reader.document,id).book_version==7
        and Claims.document_single(reader.document,id,uid) and reader
end
local function notice(reader)
    local message
    reader.weread.showTransientInfo=function(_,text) message=text end
    return function() return message end
end
local function current() return true end
if os.getenv('WEREAD_TEST_EARLIER_LINK_REOPEN')=='1' then
    local expected=Json.decode(read(input_path))
    local store=Plan:new(host.library_db,assert(settings:get_auth_scope()),kind)
    assert(not store:read(id,current,expected.slot) and not fs.symlinkattributes(expected.workspace))
    local path=assert(Retained.path(host,assert(settings:get_book(id)),7))
    local saved=read(path)
    local source
    host:openFile(expected.source,function(reader) source=reader end)
    wait_for(function() return source and source.weread._chapter_links end,'retained source did not reopen')
    source.rolling:onGotoXPointer('#_doc_fragment_0_ ref')
    tick()
    local page=source:getCurrentPage()
    local edited=Json.decode(saved)
    edited.chapters[2].files[1]='Text/changed.xhtml'
    write(path,Json.encode(edited))
    local refused=notice(source)
    tap(source,1)
    wait_for(refused,'edited link paths did not report their invalid identity')
    assert(Reader.instance==source and source:getCurrentPage()==page)
    write(path,saved)
    tap(source,1)
    wait_for(function() return showed_target(source,'2') end,'discarding the download broke a link between retained EPUBs')
    local note=Reader.instance
    assert(note.document.file==expected.note and note.rolling.xpointer=='#_doc_fragment_0_ 中')
    assert(note.link:onGoBackLink(true))
    wait_for(function() return showed_target(note,'1') end,'link history after discarding did not return')
    local returned=Reader.instance
    assert(returned.document.file==expected.source and returned:getCurrentPage()==page)
    assert(returned.link:onGoForwardLink())
    wait_for(function() return showed_target(returned,'2') end,'forward history after discarding did not open')
    note=Reader.instance
    tap(note,1)
    wait_for(function() return showed_target(note,'1') end,'in-text return after discarding did not locate its source')
    returned=Reader.instance
    assert(returned.rolling.xpointer=='#_doc_fragment_0_ ref')
    online=true
    refused=notice(returned)
    tap(returned,2)
    wait_for(refused,'missing earlier link was not reported after discarding')
    assert(Reader.instance==returned and returned:getCurrentPage()==page and not fs.attributes(attempts))
    returned:onClose(false)
    local latest=assert(require('weread.lib.settings'):new():get_book(id))
    assert(latest.bookVersion==8 and latest.last_local_position.chapter_offset==4321
        and latest.pending_upload_position.chapter_offset==8765 and latest.home_recent_at==1730000000)
    for uid,file in pairs(expected.current_chapters) do assert(latest.cached_chapters[uid]==file) end
    assert(Crypto.sha256_hex(read(expected.current_catalog))==expected.catalog_hash and not fs.attributes(attempts))
    if not FM.instance then FM:showFiles(home) end
    wait_for(function() return FM.instance and FM.instance.weread and not Reader.instance end,'reader did not close')
    online=false
    local reopened_host=FM.instance.weread
    local function map_copies(owner,target,other)
        local books=owner.settings:get('books',{})
        local book=assert(books[id])
        book.cached_chapters['1'],book.cached_file=expected.source,expected.source
        book.cached_chapters['2'],book.cached_chapters['3']=target,other
        owner.settings:set('books',books);owner.settings:flush()
    end
    map_copies(reopened_host,expected.note,expected.note)
    local mapped
    reopened_host:openFile(expected.source,function(reader) mapped=reader end)
    wait_for(function() return mapped and mapped.weread._chapter_links end,'mapped earlier source did not open')
    assert(mapped.weread:isRetainedChapter())
    mapped.rolling:onGotoXPointer('#_doc_fragment_0_ ref')
    tick()
    local mapped_page=mapped:getCurrentPage()
    refused=notice(mapped)
    tap(mapped,1)
    wait_for(refused,'shared chapter mapping did not reject the link')
    assert(Reader.instance==mapped and mapped:getCurrentPage()==mapped_page)
    map_copies(mapped.weread,expected.note,expected.current_chapters['3'])
    refused=notice(mapped)
    tap(mapped,1)
    wait_for(function() return showed_target(mapped,'2') or refused() end,'mapped earlier link did not return')
    local mapped_note=assert(showed_target(mapped,'2'),'mapped earlier link did not open its saved version')
    assert(mapped_note.document.file==expected.note and mapped_note.rolling.xpointer=='#_doc_fragment_0_ 中')
    assert(mapped_note.link:onGoBackLink(true))
    wait_for(function() return showed_target(mapped_note,'1') end,'mapped earlier history could not return')
    local mapped_source=Reader.instance
    assert(mapped_source.document.file==expected.source and mapped_source:getCurrentPage()==mapped_page)
    assert(mapped_source.link:onGoForwardLink())
    wait_for(function() return showed_target(mapped_source,'2') end,'mapped earlier forward history could not open')
    mapped_note=Reader.instance
    tap(mapped_note,1)
    wait_for(function() return showed_target(mapped_note,'1') end,'mapped earlier note link could not return')
    mapped_source=Reader.instance
    assert(mapped_source.rolling.xpointer=='#_doc_fragment_0_ ref')
    online=true
    map_copies(mapped_source.weread,expected.note,expected.source)
    refused=notice(mapped_source)
    tap(mapped_source,1)
    wait_for(refused,'shared earlier source did not reject the link')
    assert(Reader.instance==mapped_source and mapped_source:getCurrentPage()==mapped_page)
    map_copies(mapped_source.weread,expected.note,expected.current_chapters['3'])
    refused=notice(mapped_source)
    tap(mapped_source,2)
    wait_for(refused,'current version of the missing chapter was not rejected')
    assert(Reader.instance==mapped_source and mapped_source:getCurrentPage()==mapped_page)
    mapped_source:onClose(false)
    local mapped_book=assert(require('weread.lib.settings'):new():get_book(id))
    assert(mapped_book.bookVersion==8 and mapped_book.last_local_position.chapter_offset==4321
        and mapped_book.pending_upload_position.chapter_offset==8765 and mapped_book.home_recent_at==1730000000
        and mapped_book.cached_chapters['1']==expected.source and mapped_book.cached_chapters['2']==expected.note
        and mapped_book.cached_chapters['3']==expected.current_chapters['3'])
    assert(Crypto.sha256_hex(read(expected.current_catalog))==expected.catalog_hash and not fs.attributes(attempts))
    local result=Json.decode(read(result_path))
    result.retained_after_discard,result.fresh_offline_process,result.edited_paths_kept_page=true,true,true
    result.mapped_earlier_links_and_history=true
    write(result_path,Json.encode(result))
    print('PASS: offline links after discarding and restarting')
    return
end
local earlier={book_id=id,title='Synthetic edition links',bookVersion=7,cache_dir=evidence..'/cache/'..id}
local latest={book_id=id,title=earlier.title,bookVersion=8,cache_dir=earlier.cache_dir,cached_chapters={}}
local chapters={
    {chapterUid='1',chapterIdx=1,title='Earlier source',files={'Text/body.xhtml'}},
    {chapterUid='2',chapterIdx=2,title='Earlier note',files={'Text/notes.xhtml'}},
    {chapterUid='3',chapterIdx=3,title='Unavailable note',files={'Text/missing.xhtml'}},
}
local older_body=string.rep('<p>离线阅读的合成正文。</p>',90)
    ..'<p id="ref"><a href="notes.xhtml#%E4%B8%AD">旧版说明</a> <a href="missing.xhtml#missing">未保存说明</a></p>'
    ..string.rep('<p>旧版正文的后续内容。</p>',90)
local older_note='<p id="中">此处为旧版说明。</p><p><a href="body.xhtml#ref">返回正文</a></p>'
    ..string.rep('<p>原注释内容。</p>',60)
local _,copy=Content.save_chapter_epub(settings,earlier,chapters[1],older_body,{},'',Identity.capture(earlier),
    nil,nil,nil,true)
assert(require('weread.lib.chapter_cache_path').publish_copy(copy))
local source_path=copy.target
Content.register_annotation_document(latest,source_path,{chapters[1]})
local unknown={book_id=id,title=earlier.title,cache_dir=earlier.cache_dir}
local _,unversioned=Content.save_chapter_epub(settings,unknown,chapters[3],
    '<p id="missing">A saved note with no edition record.</p>',{},'',Identity.capture(unknown),nil,nil,nil,true)
assert(require('weread.lib.chapter_cache_path').publish_copy(unversioned))
Content.register_annotation_document(latest,unversioned.target,{chapters[3]})
local current_chapters={
    {chapterUid='1',chapterIdx=1,title='Current source',files={'Text/body.xhtml'},wordCount=2000},
    {chapterUid='3',chapterIdx=2,title='Current note',files={'Text/notes.xhtml'},wordCount=2000},
    {chapterUid='2',chapterIdx=3,title='Current addendum',files={'Text/missing.xhtml'},wordCount=2000},
}
for _,chapter in ipairs(current_chapters) do
    local html='<p id="中">Current synthetic edition.</p><p id="missing">New addendum.</p>'
    latest.cached_chapters[chapter.chapterUid]=Content.save_chapter_epub(settings,latest,chapter,html,{},'',Identity.capture(latest))
end
latest.last_local_position={book_id=id,chapter_uid='1',chapter_offset=4321}
latest.pending_upload_position={book_id=id,chapter_uid='1',chapter_offset=8765}
latest.pending_upload_account=host.library_db:accountKey()
latest.home_recent_at=1730000000
latest.home_recent_account=latest.pending_upload_account
settings:set('books',{[id]=latest});settings:flush()
assert(Content.save_catalog_cache(host.client,settings,latest,current_chapters))
assert(host.library_db:putChapters(id,current_chapters))
local current_catalog=assert(Content.catalog_cache_path(settings,latest))
local catalog_bytes=read(current_catalog)
local store=Plan:new(host.library_db,assert(settings:get_auth_scope()),kind)
local selected=kind=='selected'
local available=selected and {chapters[2]} or chapters
local catalog=assert(Plan.standard_catalog(id,7,available))
local slot=assert(store:catalogSlot(catalog))
local lease=assert(require('weread.lib.book_operation').prepare(earlier.cache_dir))
local plan=assert(store:begin(catalog,nil,nil,current,slot))
local selection=selected and require('weread.lib.crypto').sha256_hex(store.account..':'..catalog.reading_digest)
local workspace=assert(Content.open_full_download_workspace(settings,earlier,selection,nil,nil,slot))
workspace.checkpoint_scope=assert(store:checkpointScope(plan))
assert(Content.save_download_catalog(workspace,chapters,true))
assert(Content.save_full_download_css(workspace,''))
local staged=assert(Content.save_full_download_chapter(workspace,chapters[2],selected and 1 or 2,older_note,7))
lease:release()

local origin
host:openFile(source_path,function(reader) origin=reader end)
wait_for(function() return origin and origin.weread._chapter_links end,'earlier source did not open')
assert(origin.weread:isRetainedChapter())
origin.rolling:onGotoXPointer('#_doc_fragment_0_ ref')
tick()
local original_page=origin:getCurrentPage()
local refused=notice(origin)
tap(origin,1)
wait_for(function() return showed_target(origin,'2') or refused() end,'earlier chapter link did not return a result')
local note=assert(showed_target(origin,'2'),'earlier chapter link did not open its saved version')
local note_path=note.document.file
assert(note_path~=latest.cached_chapters['2'] and note.rolling.xpointer=='#_doc_fragment_0_ 中')
assert(os.rename(source_path,source_path..'.hidden'))
refused=notice(note)
assert(note.link:onGoBackLink(true))
wait_for(refused,'missing earlier history file did not report its unavailable target')
assert(Reader.instance==note and note.rolling.xpointer=='#_doc_fragment_0_ 中')
assert(os.rename(source_path..'.hidden',source_path))
assert(note.link:onGoBackLink(true))
wait_for(function() return showed_target(note,'1') end,'earlier chapter history did not return')
local returned=Reader.instance
assert(returned.document.file==source_path and returned:getCurrentPage()==original_page)
assert(returned.link:onGoForwardLink())
wait_for(function() return showed_target(returned,'2') end,'earlier chapter forward history did not open')
note=Reader.instance
assert(note.document.file==note_path and note.rolling.xpointer=='#_doc_fragment_0_ 中')
tap(note,1)
wait_for(function() return showed_target(note,'1') end,'earlier note link did not return to its source')
returned=Reader.instance
assert(returned.document.file==source_path and returned.rolling.xpointer=='#_doc_fragment_0_ ref')

-- The earlier EPUB remains readable if the previously committed body is gone.
assert(os.rename(staged,staged..'.hidden'))
tap(returned,1)
wait_for(function() return showed_target(returned,'2') end,'earlier retained target was ignored')
note=Reader.instance
assert(note.document.file==note_path and note.rolling.xpointer=='#_doc_fragment_0_ 中')
assert(note.link:onGoBackLink(true))
wait_for(function() return showed_target(note,'1') end,'return from the retained target failed')
returned=Reader.instance
assert(returned:getCurrentPage()==original_page)
local history_count=#returned.link.location_stack
local link_host=returned.weread
local duplicate=source_path:match('^(.*)/')..'/0-synthetic-earlier-picker.epub'
write(duplicate,read(source_path))
local config=link_host.settings
local get_book=config.get_book
function config:get_book(book_id,...)
    local value=get_book(self,book_id,...)
    if value and tostring(book_id)==id then
        local documents={}
        for file,entry in pairs(value.annotation_documents or {}) do documents[file]=entry end
        value.annotation_documents=documents
        Content.register_annotation_document(value,duplicate,{{chapterUid='1',chapterIdx=1,title='Synthetic alternate copy'}})
    end
    return value
end
local list_size=G_reader_settings:readSetting('items_per_page')
G_reader_settings:saveSetting('items_per_page',1)
assert(link_host:onShowWeReadQuickMenu())
wait_for(function() return not link_host._cached_chapter_open end,'earlier quick menu did not finish')
local saved_button=assert(UI:getTopmostVisibleWidget():getButtonById('chapter_list'))
assert(saved_button.enabled and saved_button.text==tr('Downloaded chapters'))
saved_button.callback()
wait_for(function() return link_host._saved_chapter_menu end,'no saved earlier chapter picker from quick menu')
local chooser=link_host._saved_chapter_menu
local active,alternate
for _,entry in ipairs(chooser.item_table) do
    if entry.chapter.cached_path==source_path then active=entry end
    if entry.chapter.cached_path==duplicate then alternate=entry end
end
assert(active and alternate and active.chapter_id==alternate.chapter_id and active.idx>1
    and chooser:getFocusItem().entry==active and chooser.page==chooser:getPageNumber(active.idx)
    and active.text:find(tr('Current chapter'),1,true)==1
    and not alternate.text:find(tr('Current chapter'),1,true),
    'earlier quick menu did not focus the exact retained copy')
chooser:onMenuSelect(alternate)
assert(not link_host._cached_chapter_open and chooser==link_host._saved_chapter_menu)
chooser:onLeftButtonTap()
local search=assert(chooser._shelf_popup)
search:setInputText('Synthetic alternate copy')
search.buttons[1][2].callback()
assert(#chooser.item_table==1 and chooser.item_table[1].chapter.cached_path==duplicate
    and not chooser.item_table[1].text:find(tr('Current chapter'),1,true))
chooser:onLeftButtonTap()
assert(chooser._shelf_popup).buttons[1][1].callback()
active=chooser:getFocusItem().entry
assert(active.chapter.cached_path==source_path and chooser.page==chooser:getPageNumber(active.idx)
    and active.text:find(tr('Current chapter'),1,true)==1)
local before=returned.rolling.xpointer
chooser:onMenuSelect(active)
assert(not link_host._saved_chapter_menu and not link_host._cached_chapter_open and Reader.instance==returned
    and returned.rolling.xpointer==before and returned:getCurrentPage()==original_page
    and #returned.link.location_stack==history_count,'selecting the open earlier copy changed its reading position')
config.get_book=get_book
assert(os.remove(duplicate))
if list_size then G_reader_settings:saveSetting('items_per_page',list_size)
else G_reader_settings:delSetting('items_per_page') end
tap(returned,2)
wait_for(function() return link_host._chapter_link_fallback end,'missing earlier link offered no saved alternatives offline')
assert(link_host._chapter_link_fallback.dialog.ok_text==tr('Downloaded chapters'))
link_host._chapter_link_fallback.dialog.ok_callback()
wait_for(function() return link_host._saved_chapter_menu end,'no earlier edition chapter list opened')
local earlier_menu=link_host._saved_chapter_menu
local present={}
for _,entry in ipairs(earlier_menu.item_table) do present[entry.chapter_id]=true end
assert(earlier_menu.title==tr('Read saved chapters · Earlier version') and present['1'] and present['2'] and not present['3'])
UI:close(earlier_menu)
assert(Reader.instance==returned and returned:getCurrentPage()==original_page and #returned.link.location_stack==history_count)
online=true
refused=notice(returned)
tap(returned,2)
wait_for(refused,'missing earlier link did not report its unavailable target')
assert(Reader.instance==returned and returned:getCurrentPage()==original_page and not fs.attributes(attempts))
local function preserved(saved)
    assert(saved.bookVersion==8 and saved.last_local_position.chapter_offset==4321
        and saved.pending_upload_position.chapter_offset==8765 and saved.home_recent_at==1730000000)
    for uid,file in pairs(latest.cached_chapters) do assert(saved.cached_chapters[uid]==file) end
    assert(read(current_catalog)==catalog_bytes and store:read(id,current,slot).revision==plan.revision)
end
preserved(assert(returned.weread.settings:get_book(id)))
returned:onClose(false)
preserved(assert(require('weread.lib.settings'):new():get_book(id)))
assert(not Reader.instance)
if not FM.instance then FM:showFiles(home) end
wait_for(function() return FM.instance and FM.instance.weread and not Reader.instance end,'reader did not close')
host=FM.instance.weread
local Recovery=require('weread.ui.download_recovery')
local entry={kind=kind,book={bookId=id},record=plan}
local save=Content.save_retained_link_catalog
Content.save_retained_link_catalog=function() return false end
local discarded,reason=Recovery.discard(host,entry,current)
Content.save_retained_link_catalog=save
assert(not discarded and reason=='saved_catalog' and fs.symlinkattributes(workspace.path,'mode')=='directory'
    and store:read(id,current,slot).revision==plan.revision,'failed link preservation discarded the task')
assert(Recovery.discard(host,entry,current))
assert(not fs.symlinkattributes(workspace.path) and not store:read(id,current,slot))
write(input_path,Json.encode({source=source_path,note=note_path,workspace=workspace.path,slot=slot,
    current_chapters=latest.cached_chapters,current_catalog=current_catalog,catalog_hash=Crypto.sha256_hex(catalog_bytes)}))
assert(not fs.attributes(attempts))
write(result_path,Json.encode({
    result='PASS',checkpoint=kind,earlier_anchor=true,back_and_forward=true,explicit_return=true,
    retained_without_body=true,missing_kept_page=true,current_edition_preserved=true,network_requests=0,
    restored_history_after_missing_file=true,unversioned_copy_rejected=true,
    paths_write_error_kept_task=true,offline_picker_kept_earlier_edition=true,
}))
print('PASS: earlier chapter links, literal anchors and native history')
