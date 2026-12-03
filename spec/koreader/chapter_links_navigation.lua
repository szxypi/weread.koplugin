-- Synthetic media notes in the actual plugin/CREngine/ReaderLink runtime.
local repo, evidence = assert(arg[1]), assert(arg[2])
local home = assert(os.getenv('KO_HOME'))
require('setupkoenv')
io.stdout:setvbuf('no')
package.path = repo .. '/?.lua;' .. package.path
G_defaults = require('luadefaults'):open()
G_reader_settings = require('luasettings'):open(home .. '/settings.reader.lua')
for key, value in pairs({ language='zh_CN', color_rendering=false, footnote_link_in_popup=true,
    tap_to_follow_links=true, copt_font_size=24, extra_plugin_paths={home .. '/plugins'} }) do
    G_reader_settings:saveSetting(key, value)
end
require('gettext').changeLang('zh_CN')
require('ui/bidi').setup('zh_CN')
local Device = require('device')
require('document/canvascontext'):init(Device)
assert(require('weread.lib.mock_environment').save{
    enabled=true, host='127.0.0.1', port=assert(tonumber(os.getenv('WEREAD_MOCK_PORT'))),
})
local Loader = require('pluginloader')
Loader.enabled_plugins, Loader.disabled_plugins, Loader.loaded_plugins = {}, {}, {}
for _i, entry in ipairs(Loader:_discover()) do if entry.name=='weread' then Loader:_load{entry} end end
assert(#Loader.enabled_plugins==1)
package.path = repo .. '/?.lua;' .. package.path
local UIManager = require('ui/uimanager')
local Screen = Device.screen
local Geom=require('ui/geometry')
local ReaderUI = require('apps/reader/readerui')
local Registry = require('document/documentregistry')
local Content = require('weread.lib.content')
local Identity=require('weread.lib.book_file_identity')
local json=require('json')
local chapters={{chapterUid=1,chapterIdx=1,title='独立正文',files={'Text/body.xhtml'},wordCount=2000},
    {chapterUid=2,chapterIdx=2,title='独立注释',files={'Text/notes.xhtml'},wordCount=2000},
    {chapterUid=3,chapterIdx=3,title='独立资料',files={'Text/资料 100%.xhtml'},wordCount=2000},
    {chapterUid=4,chapterIdx=4,title='按需下载章',files={'Text/chapter-four.xhtml'},wordCount=2000}}
local book={bookId='900001',title='独立章节原生导航',bookVersion=7,wordCount=12000,cache_dir=evidence .. '/cache'}
local body='<p>正文<a id="ref" epub:type="noteref" href="notes.xhtml#%E4%B8%AD">[1]</a> '
    .. '<a href="notes.xhtml#literal%252A">百分号</a> '
    .. '<a href="%E8%B5%84%E6%96%99%20100%25.xhtml#资料">中文文件</a> '
    .. '<a href="chapter-four.xhtml#note1">下载缺失章</a></p>'
    .. string.rep('<p>独立正文保持阅读位置，核对跨文件返回。</p>',100)
local target='<aside id="&#x4E2D;" epub:type="footnote"><p>图注正文</p>'
    .. '<svg xmlns="http://www.w3.org/2000/svg" width="100" height="60"><rect width="90" height="50" fill="black"/></svg>'
    .. '<a href="body.xhtml#ref">返回正文链接</a> <a href="#local">本章引用</a></aside>'
    .. string.rep('<p>注释原文。</p>',40) .. '<p id="literal%2A">百分号锚点</p><p id="local">本章目标</p>'
local path=Content.save_chapter_epub({},book,chapters[1],body,{},'',Identity.capture(book))
local target_path=Content.save_chapter_epub({},book,chapters[2],target,{},'',Identity.capture(book))
local reference_path=Content.save_chapter_epub({},book,chapters[3],'<p id="资料">引用资料</p>',{},'',Identity.capture(book))
local settings=require('weread.lib.settings'):new()
book.cached_chapters={['1']=path,['2']=target_path,['3']=reference_path};book.chapters=chapters
settings:set('books',{['900001']=book})
assert(Content.save_catalog_cache({json_encode=function(_self,value) return json.encode(value) end},settings,book,chapters))
local sync=settings:get('sync');sync.pull_on_open=false;sync.enabled=false;settings:set('sync',sync)
local cache=settings:get('cache');cache.auto_prefetch_next_chapter=false;cache.show_annotations=false;settings:set('cache',cache)
settings:flush()
local function bytes(file)
    local stream=assert(io.open(file,'rb'));local data=stream:read('*a');stream:close();return data
end
local function restore(file,data)
    local stream=assert(io.open(file,'wb'));assert(stream:write(data));stream:close()
end
local saved_source,saved_target=bytes(path),bytes(target_path)
local reader,origin,first_target,downloaded_path
local history_count
local receipts={}
local delayed_prefetch,orphaned_link,queued_requests,queued_forward,queued_result
local checkpoint_kind=os.getenv('WEREAD_TEST_CHAPTER_LINK_CHECKPOINT') or 'standard'
local checkpoint_catalog_only=os.getenv('WEREAD_TEST_CHAPTER_LINK_CATALOG_ONLY')=='1'
local illustrated=os.getenv('WEREAD_TEST_CHAPTER_LINK_ILLUSTRATIONS')=='1'
local missing_weights=illustrated and checkpoint_kind=='selected'
local legacy_catalog=os.getenv('WEREAD_TEST_CHAPTER_LINK_LEGACY_CATALOG')
local use_paused_catalog=checkpoint_catalog_only or legacy_catalog~=nil
local checkpoint,receipt_path,checkpoint_bytes,checkpoint_copy
local checkpoint_body,checkpoint_image
local pending_before,account_before,pending_without_weights
local unweighted_reader_ready
local paused_catalog_path,paused_catalog_bytes
local legacy_proof
local previous_target_path,previous_target_bytes
local native_path,native_bytes,native_reference
local native_origin
local pure_source,pure_target,pure_collision,pure_origin,pure_other
local check_linked_copy_recovery
local pure_index,pure_index_bytes,pure_archive,pure_recovery,pure_recovery_bytes,pure_failure
local wrong_catalog_index,wrong_version_index
local partial_path,full_path,partial_position,partial_bytes
local previous_cached_file,linked_position,restore_book_lookup
local link_test_pending={book_id=book.bookId,chapter_uid='4',chapter_idx=4,chapter_offset=27,percent=60}
local outbound_path,outbound_position,singleton_path,singleton_position
local offline=true
local network=require('ui/network/manager')
local connected=network.isConnected
function network:isConnected() return not offline end
local Client=require('weread.lib.client')
local request=Client.request
local service_available=true
local failed_requests=evidence .. '/unavailable-link-requests'
function Client:request(...)
    if service_available then return request(self,...) end
    local file=assert(io.open(failed_requests,'ab'));assert(file:write('attempt\n'));file:close()
    return nil,503,{}
end
local function assert_local_link()
    assert(network:isConnected() and not service_available and not require('libs/libkoreader-lfs').attributes(failed_requests),
        'the reader contacted an unavailable service while following a saved link')
end
local shard='/web/book/chapter/e_0'
local function mock(path_,data)
    local endpoint=assert(reader.weread.settings.mock_endpoint)
    local http,ltn12=require('socket.http'),require('ltn12')
    local chunks,raw={},data and json.encode(data)
    local _,code=http.request{url=endpoint..path_,proxy=endpoint,method=raw and 'POST' or 'GET',
        source=raw and ltn12.source.string(raw),sink=ltn12.sink.table(chunks),
        headers=raw and {['Content-Type']='application/json',['Content-Length']=tostring(#raw)} or {}}
    assert(code==200)
    return json.decode(table.concat(chunks))
end
local function chapter_request_active()
    for url in pairs(mock('/__state').active_requests) do
        if url:find(shard,1,true) then return true end
    end
    return false
end
local function chapter_request_count()
    local count=0
    for _,row in ipairs(mock('/__state').totals) do
        if row.path:find('/web/book/chapter/',1,true)==1 then count=count+row.count end
    end
    return count
end
local function current()
    reader=ReaderUI.instance
    return reader and reader.document and reader.weread and reader.weread._chapter_links
end
local function arrived(file)
    if not current() or reader.document.file~=file then return false end
    if reader.weread._chapter_link_job or not reader.rolling.xpointer then return false end
    return true
end
local function tap(index)
    local links={}
    for _i,link in ipairs(reader.document:getPageLinks()) do
        if link.segments and #link.segments>0 then links[#links+1]=link end
    end
    local rect=assert(links[index],'missing visible link ' .. index).segments[1]
    local gesture={pos=Geom:new{x=math.floor((rect.x0+rect.x1)/2),y=math.floor((rect.y0+rect.y1)/2)}}
    assert(reader.link:getLinkFromGes(gesture));reader.link:onTap(nil,gesture)
end
local function backward() assert(reader.link:onGoBackLink(true)) end
local function link_offer(host,native)
    local offer=assert(host._chapter_link_fallback,'an offline chapter link offered no saved chapters')
    local dialog=assert(offer.dialog)
    assert(dialog.text==require('weread.lib.plugin_util').tr('The linked chapter is unavailable offline. Connect to download it.')
        and dialog.ok_text==require('weread.lib.plugin_util').tr(native and 'Saved E-Ink chapters' or 'Downloaded chapters'))
    return dialog
end
local function checkpoint_store(host)
    return require('weread.lib.native_direct_batch_plan'):new(host.library_db,host.settings:get_auth_scope(),checkpoint_kind)
end
local function live() return true end
local function save_native_link_target(host,index,version,html)
    local digest=require('weread.lib.crypto').sha256_hex
    local catalog=digest('synthetic native link catalog')
    local uid=tostring(chapters[index].chapterUid)
    local native_book={book_id=book.bookId,title=book.title,author='Fixture'}
    local chapter={chapterUid=uid,chapterIdx=index,title=chapters[index].title}
    local prepared={book_id=book.bookId,chapter_uid=uid,book_version=version,catalog_sha256=catalog,
        reading_catalog_sha256=catalog,source_sha256=digest(html),source_channel='eink',
        coordinate_source_authoritative=false,missing_images=0,xhtml=html,css='',assets={}}
    return assert(require('weread.lib.native_direct_cache').publish(host.settings,host.settings:get_auth_scope().vid,
        native_book,chapter,prepared,live)).path
end
local function save_native_manifest_copy(host,uid,file,html,generation,version,account)
    local digest=require('weread.lib.crypto').sha256_hex
    local catalog=digest(generation or 'native-only links')
    local native_book={book_id='900003',title='纯墨水屏跨章链接',author='Fixture'}
    local chapter={chapterUid=uid,title='墨水屏单章 '..uid}
    local prepared={book_id=native_book.book_id,chapter_uid=uid,book_version=version or 5,catalog_sha256=catalog,
        reading_catalog_sha256=catalog,source_sha256=digest(html),source_channel='eink',source_files={file},
        coordinate_source_authoritative=false,missing_images=0,xhtml=html,css='',assets={}}
    return assert(require('weread.lib.native_direct_cache').publish(host.settings,account or host.settings:get_auth_scope().vid,
        native_book,chapter,prepared,live)).path
end
local function native_sidecar(file,name)
    return assert(file:match('^(.*)/'))..'/'..name
end
local function save_link_checkpoint(host,html)
    local Plan=require('weread.lib.native_direct_batch_plan')
    local store=checkpoint_store(host)
    local catalog=assert(require('weread.ui.book_reading').catalog(chapters))
    local selected=checkpoint_kind=='selected'
    local selected_chapters=selected and {catalog[4]} or catalog
    local candidate=assert(Plan.standard_catalog(book.bookId,book.bookVersion,selected_chapters))
    local lease=assert(require('weread.lib.book_operation').prepare(book.cache_dir))
    local slot=assert(store:catalogSlot(candidate))
    checkpoint=checkpoint or assert(store:begin(candidate,nil,nil,live,slot))
    local selection=selected and require('weread.lib.crypto').sha256_hex(store.account..':'..candidate.reading_digest)
    local workspace=assert(Content.open_full_download_workspace(host.settings,book,selection,nil,nil,slot))
    workspace.checkpoint_scope=assert(store:checkpointScope(checkpoint))
    assert(Content.save_download_catalog(workspace,chapters,true))
    paused_catalog_path=Content.download_catalog_path(workspace)
    paused_catalog_bytes=bytes(paused_catalog_path)
    assert(Content.save_full_download_css(workspace,''))
    local index=selected and 1 or 4
    local images
    if illustrated then
        local href,image_path='images/link.png',workspace.asset_dir..'/link.png'
        checkpoint_image=assert(require('mime').unb64('iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAAAAABX3VL4AAAADklEQVR4nGNwcGBwcAAAAwYBAesR74MAAAAASUVORK5CYII='))
        restore(image_path,checkpoint_image)
        images=assert(require('weread.lib.web_image_receipt').stage(workspace,
            {{href=href,path=image_path,media_type='image/png'}}))
        html=html..'<img src="../'..href..'"/>'
    end
    checkpoint_body=assert(Content.save_full_download_chapter(workspace,catalog[4],index,html,book.bookVersion,nil,nil,nil,images))
    receipt_path=assert(Content.full_download_checkpoint_path(workspace,catalog[4],index))
    checkpoint_bytes=bytes(receipt_path)
    lease:release()
end
local function install_legacy_catalog(host,catalog,layout)
    layout=layout or legacy_catalog
    if layout=='file' then
        assert(Content.save_catalog_cache(host.client,host.settings,book,catalog))
    elseif layout=='sqlite' then
        assert(host.library_db:putChapters(book.bookId,catalog))
    else
        local metadata_path=book.cache_dir..'/metadata.json'
        local metadata=json.decode(bytes(metadata_path))
        metadata.chapters=catalog
        restore(metadata_path,json.encode(metadata))
    end
end
local Library=require('weread.lib.library_db')
local ffi,socket=require('ffi'),require('socket')
local pid=tonumber(ffi.C.getpid())
local tr=require('weread.lib.plugin_util').tr
local read_chapters=Library.getChapters
local Catalog=require('weread.lib.cached_catalog_snapshot')
local read_catalog=Catalog.read
local long={}
for i=1,10000 do
    long[i]=chapters[i] or {chapterUid=10000+i,chapterIdx=i,files={('Text/chapter%05d.xhtml'):format(i)},wordCount=2000}
end
local cache_file=assert(Content.catalog_cache_path(settings,book))
assert(Library:new(settings):putChapters(book.bookId,long))
assert(os.rename(cache_file,cache_file..'.short'))
local heartbeat,replaced,forbid_catalog,replaced_file
local check_late_archive
local cold_open=true
local progress_reads,shared_index,packed_index=0
function Catalog.read(...)
    assert(not forbid_catalog,'offline history reread an unchanged catalog')
    local source=debug.getinfo(2,'S').source
    if source:find('weread/lib/offline_position_catalog.lua',1,true) then
        if tonumber(ffi.C.getpid())==pid then progress_reads=progress_reads+1
        elseif cold_open then socket.sleep(1.65) end
    end
    return read_catalog(...)
end
function Library:getChapters(id,with_revision)
    local source=debug.getinfo(2,'S').source
    if source:find('weread/lib/cached_catalog_snapshot.lua',1,true) then
        local caller=debug.getinfo(3,'S').source
        local on_interface=tonumber(ffi.C.getpid())==pid
        assert(long and with_revision and (not on_interface
            or caller:find('weread/lib/offline_position_catalog.lua',1,true)),'offline link read the full catalog on the interface')
        local rows,revision=read_chapters(self,id,with_revision)
        assert(#rows==10000)
        if not on_interface and not replaced then socket.sleep(.72) end
        return rows,revision
    elseif offline and source:find('weread/lib/reader_lifecycle.lua',1,true) then
        local caller=debug.getinfo(3,'S').source
        assert(not caller:find('weread/ui/chapter_links.lua',1,true),'link launched a synchronous catalog read')
    end
    return read_chapters(self,id,with_revision)
end
local function check_position()
    local progress=reader.weread.progress_sync
    local position,_,context=progress:capture_local(true)
    assert(position and not context.chapters and progress.document_context.compact)
    local expected=assert(require('weread.lib.position_mapper').local_to_remote(long,progress:_local_fraction(),{
        current_chapter_uid=position.current_chapter_uid,
    }))
    for _,key in ipairs({'chapter_uid','chapter_idx','chapter_offset','percent','fraction'}) do
        assert(position[key]==expected[key],'compact position disagreed with the full catalog for '..key)
    end
    return progress.document_context.position_catalog,position
end
local steps={function()
    reader=ReaderUI:new{dimen=Screen:getSize(),document=Registry:openDocument(path)}
    UIManager:show(reader);reader.rolling:onGotoPage(1)
    local client,decode=reader.weread.client,reader.weread.client.json_decode
    function client:json_decode(payload)
        local value=decode(self,payload)
        if type(value)=='table' and value.index and value.snapshot then
            assert(type(value.index.records)=='string' and not value.index.by_uid and #payload<320*1024,
                'cold open returned a whole table of chapter records')
            receipts.offline_cold_index_has_compact_receipt=true
            self.json_decode=decode
        end
        return value
    end
end,function()
    assert(current(),'chapter hooks not attached')
    local progress=reader.weread.progress_sync
    assert(progress.offline_open and progress.offline_open.cancel and not progress.local_position and progress_reads==0,
        'cold offline reader did not leave its directory lookup in the worker')
    reader.rolling:onGotoPage(2)
    assert(progress.offline_open and progress.offline_open.cancel and progress_reads==0,
        'turning a page forced a synchronous cold-catalog read')
end,function()
    local progress=reader.weread.progress_sync
    if progress.offline_open then return false end
    assert(progress_reads==0,'ordinary opening decoded the cold directory on the interface')
    local _,position=check_position()
    local saved=assert(reader.weread.settings:get_book(book.bookId))
    assert(saved.last_local_position.chapter_offset==position.chapter_offset
        and saved.pending_upload_position.chapter_offset==position.chapter_offset
        and reader:getCurrentPage()==2,'first offline checkpoint omitted the page turned during preparation')
    receipts.offline_cold_lookup_allows_page_turn=true
    assert(receipts.offline_cold_index_has_compact_receipt)
    packed_index=assert(reader.weread._offline_position_catalog.index)
    cold_open=false
    reader.rolling:onGotoPage(1)
    origin=reader.rolling.xpointer
    tap(1)
end,function()
    if not arrived(target_path) then return false end
    local map,position=check_position()
    assert(reader.rolling.xpointer=='#_doc_fragment_0_ 中' and position.chapter_uid==2
        and progress_reads==0 and reader.weread._offline_position_catalog.index==packed_index
        and map.by_uid['2'] and not map.by_uid['1'],'packed index did not select only the target chapter')
    forbid_catalog=true
    backward()
end,function()
    if not arrived(path) then return false end
    local map,position=check_position()
    assert(reader.rolling.xpointer==origin and position.chapter_uid==1
        and progress_reads==0 and reader.weread._offline_position_catalog.index==packed_index
        and map.by_uid['1'] and not map.by_uid['2'],'packed index was not reused by the returning reader')
    receipts.offline_packed_index_reused_across_readers=true
    packed_index=nil
    forbid_catalog=false
    local host=reader.weread
    assert(not host.settings:get_book(book.bookId).chapters)
    local client,decode=host.client,host.client.json_decode
    function client:json_decode(payload)
        local value=decode(self,payload)
        if type(value)=='table' and value.kind=='ready' and value.snapshot then
            assert(heartbeat and #payload<4096 and not value.chapters and value.snapshot.kind=='sqlite')
            long[2]={chapterUid=2,chapterIdx=2,files={'Text/new-notes.xhtml'},wordCount=2000}
            assert(host.library_db:putChapters(book.bookId,long))
            replaced=true
            self.json_decode=decode
        end
        return value
    end
    tap(1)
    assert(host._chapter_link_job and host._chapter_link_job.worker.job,'offline link did not start in the background')
    UIManager:nextTick(function() heartbeat=true end)
end,function()
    if reader.weread._chapter_link_job then return false end
    assert(replaced and reader.document.file==path and reader.rolling.xpointer==origin,
        'offline link used a stale SQLite catalog')
    receipts.offline_catalog_replacement_cancelled=true
    long[2]=chapters[2];assert(reader.weread.library_db:putChapters(book.bookId,long))
    local client,decode=reader.weread.client,reader.weread.client.json_decode
    function client:json_decode(payload)
        local value=decode(self,payload)
        if type(value)=='table' and value.kind=='ready' and value.snapshot then
            assert(os.rename(target_path,target_path..'.verified'))
            restore(target_path,saved_target)
            replaced_file=true
            self.json_decode=decode
        end
        return value
    end
    tap(1)
end,function()
    if reader.weread._chapter_link_job then return false end
    assert(replaced_file and reader.document.file==path and reader.rolling.xpointer==origin,
        'offline handoff opened a target after the file was replaced')
    assert(os.rename(target_path..'.verified',target_path))
    while UIManager:getTopmostVisibleWidget() and UIManager:getTopmostVisibleWidget()~=reader do UIManager:close(UIManager:getTopmostVisibleWidget()) end
    receipts.offline_archive_replacement_cancelled=true
    local host=reader.weread
    local close=host.closeWeReadUI
    local navigation=host.progress_sync.navigation_generation
    local history=#reader.link.location_stack
    function host:closeWeReadUI()
        self.closeWeReadUI=close
        close(self)
        assert(os.rename(target_path,target_path..'.verified'))
        restore(target_path,saved_target)
        receipts.offline_late_archive_replaced=true
    end
    tap(1)
    check_late_archive=function()
        assert(receipts.offline_late_archive_replaced and ReaderUI.instance==reader and reader.document.file==path
            and reader.rolling.xpointer==origin and #reader.link.location_stack==history
            and host.progress_sync.navigation_generation==navigation,
            'chapter link dispatched an unverified target or touched history or sync during refusal')
        assert(os.rename(target_path..'.verified',target_path))
    end
end,function()
    if reader.weread._chapter_link_job then return false end
    check_late_archive()
    check_late_archive=nil
    receipts.offline_late_archive_replacement_cancelled=true
    while UIManager:getTopmostVisibleWidget() and UIManager:getTopmostVisibleWidget()~=reader do UIManager:close(UIManager:getTopmostVisibleWidget()) end
    tap(1)
end,function()
    if not arrived(target_path) then return false end
    assert(reader.rolling.xpointer=='#_doc_fragment_0_ 中','cached target anchor mismatch')
    shared_index=check_position()
    assert(shared_index.total_words==20000000 and progress_reads==1,
        'the catalog replacement should cause one position-index rebuild')
    first_target=reader.rolling.xpointer;receipts.cached_native_tap=true
    UIManager:forceRePaint();Screen:shot(evidence .. '/chapter-link-target.png')
    forbid_catalog=true
    backward()
end,function()
    if not arrived(path) then return false end
    assert(reader.rolling.xpointer==origin,'cross-file Back did not restore exact native point')
    assert(check_position()==shared_index and progress_reads==1,'new source reader rebuilt the position index')
    receipts.cross_file_back_exact=true
    assert(reader.link:onGoForwardLink())
end,function()
    if not arrived(target_path) then return false end
    assert(reader.rolling.xpointer==first_target,'Forward did not restore target')
    assert(check_position()==shared_index and progress_reads==1,'new target reader rebuilt the position index')
    receipts.offline_position_index_reused=true
    receipts.cross_file_forward_exact=true
    receipts.offline_unchanged_history_without_full_catalog=true
    forbid_catalog=false
    -- A refreshed version with the same routing must still keep history and
    -- calculate local positions using the new word counts.
    long[10000].title='更新展示标题'
    long[10000].wordCount=4000
    assert(reader.weread.library_db:putChapters(book.bookId,long))
    tap(2)
end,function()
    assert(reader.document.file==target_path and reader.rolling.xpointer=='#_doc_fragment_0_ local','local link interrupted')
    backward()
end,function()
    assert(reader.document.file==target_path,'local history crossed file too soon')
    backward()
end,function()
    if not arrived(path) then return false end
    assert(reader.rolling.xpointer==origin);receipts.local_history_above_boundary=true
    local refreshed,position=check_position()
    assert(refreshed~=shared_index and refreshed.total_words==20002000 and progress_reads==2)
    local host=reader.weread
    host:onFlushSettings()
    local saved=assert(host.settings:get_book(book.bookId)).last_local_position
    assert(saved and saved.chapter_uid==position.chapter_uid and saved.chapter_offset==position.chapter_offset
        and saved.fraction==position.fraction,'compact position was not durably saved')
    receipts.offline_position_refreshed_and_saved=true
    receipts.offline_history_allows_equivalent_catalog_refresh=true
    tap(2)
end,function()
    if not arrived(target_path) then return false end
    assert(reader.rolling.xpointer=='#_doc_fragment_0_ literal%2A','literal percent decoded twice')
    receipts.percent_anchor_literal=true;backward()
end,function()
    if not arrived(path) then return false end
    assert(reader.rolling.xpointer==origin);tap(3)
end,function()
    if not arrived(reference_path) then return false end
    assert(reader.rolling.xpointer=='#_doc_fragment_0_ 资料','Unicode filename/anchor failed')
    receipts.unicode_filename_and_anchor=true;backward()
end,function()
    if not arrived(path) then return false end
    assert(reader.rolling.xpointer==origin)
    local host=reader.weread
    local start=host.downloader.start
    function host.downloader:start(...)
        assert(not offline,'an uncached offline link started a download')
        return start(self,...)
    end
    history_count=#reader.link.location_stack
    tap(4)
end,function()
    local host=reader.weread
    if host._chapter_link_job then return false end
    local offer=link_offer(host)
    assert(reader.document.file==path and reader.rolling.xpointer==origin and #reader.link.location_stack==history_count,
        'an uncached link left the offline reading page')
    offer:onClose()
    offer.ok_callback()
    assert(not host._chapter_link_fallback and not host._saved_chapter_load and not host._saved_chapter_menu
        and reader.rolling.xpointer==origin and #reader.link.location_stack==history_count,
        'closing the offer navigated or an old button opened the downloaded list')
    receipts.missing_offline_keeps_page=true
    Library.getChapters=read_chapters
    Catalog.read=read_catalog
    assert(not require('libs/libkoreader-lfs').attributes(cache_file),'offline position capture rewrote the catalog')
    receipts.offline_checkpoint_did_not_rewrite_catalog=true
    assert(reader.weread.library_db:putChapters(book.bookId,chapters))
    assert(os.rename(cache_file..'.short',cache_file))
    service_available=false
    tap(4)
end,function()
    local host=reader.weread
    if host._chapter_link_job then return false end
    link_offer(host).ok_callback()
end,function()
    local host=reader.weread
    local menu=host._saved_chapter_menu
    if not menu then return false end
    assert(menu.title==tr('Downloaded chapters') and menu.subtitle==tr('Chapter unavailable offline')
        and reader.document.file==path and reader.rolling.xpointer==origin and #reader.link.location_stack==history_count)
    local selected
    for _,row in ipairs(menu.item_table) do
        assert(row.chapter_id~='4','the unavailable target was offered as a saved alternative')
        if row.chapter_id=='2' then selected=row end
    end
    menu:onMenuSelect(assert(selected,'verified offline alternative was absent'))
end,function()
    if not arrived(target_path) then return false end
    assert(not require('libs/libkoreader-lfs').attributes(failed_requests),'the offline chooser attempted a network request')
    receipts.missing_offline_offers_saved_alternative=true
    reader.weread:openFile(path)
end,function()
    if not arrived(path) then return false end
    reader.rolling:onGotoXPointer(origin)
    service_available=true
    while UIManager:getTopmostVisibleWidget() and UIManager:getTopmostVisibleWidget()~=reader do UIManager:close(UIManager:getTopmostVisibleWidget()) end
    save_link_checkpoint(reader.weread,'<aside id="different">锚点不存在</aside>')
    tap(4)
end,function()
    local host=reader.weread
    if host._chapter_link_job then return false end
    local saved=assert(host.settings:get_book(book.bookId))
    link_offer(host):onClose()
    assert(reader.document.file==path and reader.rolling.xpointer==origin and not saved.cached_chapters['4'],
        'a paused chapter without the requested anchor was opened or published')
    assert(bytes(receipt_path)==checkpoint_bytes
        and assert(checkpoint_store(host):read(book.bookId,live,checkpoint.slot)).revision==checkpoint.revision)
    receipts.invalid_checkpoint_anchor_keeps_source=true
    save_link_checkpoint(host,'<aside id="note1">中断下载保存的注释原文</aside>')
    local client,decode=host.client,host.client.json_decode
    function client:json_decode(payload)
        local value=decode(self,payload)
        if type(value)=='table' and value.copy and value.bound and value.bound.anchor_verified then
            local changed={unpack(chapters)}
            changed[4]={chapterUid=4,chapterIdx=4,title='变更的目标',files={'Text/renamed.xhtml'},wordCount=2000}
            assert(host.library_db:putChapters(book.bookId,changed))
            assert(Content.save_catalog_cache(host.client,host.settings,book,changed))
            receipts.checkpoint_catalog_changed=true
            self.json_decode=decode
        end
        return value
    end
    tap(4)
end,function()
    if not current() then return false end
    local host=reader.weread
    if host._chapter_link_job then return false end
    assert(receipts.checkpoint_catalog_changed and not host._cached_chapter_open and reader.document.file==path
        and reader.rolling.xpointer==origin and not host.settings:get_book(book.bookId).cached_chapters['4'])
    assert(host.library_db:putChapters(book.bookId,chapters))
    assert(Content.save_catalog_cache(host.client,host.settings,book,chapters))
    receipts.stale_checkpoint_not_published=true
    function host.downloader:start() error('the saved link tried to download again') end
    offline=checkpoint_kind=='standard' or use_paused_catalog or illustrated
    local books=host.settings:get('books',{})
    if use_paused_catalog then
        service_available=false
        books[book.bookId].chapters=nil
        assert(host.library_db:putChapters(book.bookId,{}))
        assert(os.remove(cache_file))
    elseif illustrated then
        service_available=false
        local Cache=require('weread.lib.chapter_cache_path')
        local stage=Cache.plan({book_id=book.bookId},chapters[4],book.cache_dir,true,true)
        local stale,copy=Content.save_chapter_epub(host.settings,book,chapters[4],bytes(checkpoint_body),
            {},'',Identity.capture(book),nil,nil,live,stage)
        assert(Cache.publish_copy(copy))
        previous_target_path,previous_target_bytes=stale,bytes(stale)
        books[book.bookId].cached_chapters['4']=stale
        Content.register_annotation_document(books[book.bookId],stale,{chapters[4]})
        if missing_weights then
            for _,chapter in ipairs(chapters) do chapter.wordCount=0 end
            books[book.bookId].chapters=chapters
            assert(host.library_db:putChapters(book.bookId,chapters))
            assert(Content.save_catalog_cache(host.client,host.settings,book,chapters))
        end
    else
        previous_target_path=assert(Content.save_chapter_epub(host.settings,book,chapters[4],
            '<aside id="wrong">独立缓存缺少请求的锚点</aside>',{},'',Identity.capture(book)))
        previous_target_bytes=bytes(previous_target_path)
        books[book.bookId].cached_chapters['4']=previous_target_path
    end
    host.settings:set('books',books);assert(host.settings:flush())
    if missing_weights then
        host:openFile(path,function(reopened)
            reopened.rolling:onGotoXPointer(origin)
            unweighted_reader_ready=true
        end)
    end
    if legacy_catalog then
        local reordered=assert(require('weread.ui.book_reading').catalog(chapters))
        reordered[2],reordered[3]=reordered[3],reordered[2]
        install_legacy_catalog(host,reordered)
        tap(4)
    end
end,function()
    if missing_weights and (not unweighted_reader_ready or not arrived(path)) then return false end
    local host=reader.weread
    if missing_weights then
        local position,reason=host.progress_sync:capture_local(true)
        assert(not position and reason=='catalog_empty','the new reader used a weighted catalog')
        local saved=assert(host.settings:get_book(book.bookId))
        pending_before,account_before=saved.pending_upload_position,saved.pending_upload_account
        pending_without_weights={book_id=book.bookId,chapter_uid='1',chapter_idx=1,chapter_offset=41,percent=5}
        assert(host.settings:patch_reading_state(book.bookId,{
            pending_upload_position=pending_without_weights,pending_upload_account=host.library_db:accountKey(),
        }))
    end
    if legacy_catalog then
        if host._chapter_link_job then return false end
        assert(reader.document.file==path and reader.rolling.xpointer==origin and not host._cached_chapter_open
            and not host.settings:get_book(book.bookId,true).cached_chapters['4'],
            'a legacy catalog with a different chapter order opened the target')
        receipts.legacy_link_order_conflict_rejected=true
        local ordered=assert(require('weread.ui.book_reading').catalog(chapters))
        install_legacy_catalog(host,ordered)
        if legacy_catalog=='file' then legacy_proof=bytes(cache_file)
        elseif legacy_catalog=='sqlite' then legacy_proof=assert(host.library_db:getChapterCatalogRevision(book.bookId))
        else legacy_proof=ordered end
    end
    if use_paused_catalog then
        local client,decode=host.client,host.client.json_decode
        function client:json_decode(payload)
            local value=decode(self,payload)
            if type(value)=='table' and value.copy and value.bound and value.bound.anchor_verified then
                restore(paused_catalog_path,paused_catalog_bytes..' ')
                receipts.paused_link_catalog_replaced=true
                self.json_decode=decode
            end
            return value
        end
    end
    tap(4)
end,function()
    if not use_paused_catalog then return true end
    local host=reader.weread
    if host._chapter_link_job then return false end
    assert(receipts.paused_link_catalog_replaced and not host._cached_chapter_open
        and reader.document.file==path and reader.rolling.xpointer==origin
        and not host.settings:get_book(book.bookId).cached_chapters['4'],
        'the paused catalog was not used, or its replacement published a target or moved the reader')
    restore(paused_catalog_path,paused_catalog_bytes)
    tap(4)
end,function()
    if not current() then return false end
    local host=reader.weread
    local file=host.settings:get_book(book.bookId).cached_chapters['4']
    assert(host._chapter_link_job or reader.document.file~=path,
        'the linked target was not opened from the paused download')
    if not file or not arrived(file) then return false end
    checkpoint_copy=file
    assert(reader.rolling.xpointer=='#_doc_fragment_0_ note1','staged target did not open at the exact anchor')
    if illustrated then
        assert(file~=previous_target_path,'the offline link reused an EPUB with a missing illustration')
        local member='OEBPS/images/link.png'
        local assets=assert(require('weread.lib.source_archive').read(file,{[member]=#checkpoint_image}))
        assert(assets[member]==checkpoint_image,'the repaired target did not contain the original illustration')
        assert(host.settings:get_book(book.bookId).annotation_documents[previous_target_path], 'the original note document was removed')
        assert(not require('libs/libkoreader-lfs').attributes(failed_requests),'the repaired link made a network request')
        receipts.checkpoint_repaired_illustrations=true
    end
    assert(bytes(receipt_path)==checkpoint_bytes
        and assert(checkpoint_store(host):read(book.bookId,live,checkpoint.slot)).revision==checkpoint.revision,
        'the link changed the paused download')
    assert(not host.progress_sync.verified,'the local link granted sync authorization')
    receipts.checkpoint_link=checkpoint_kind
    receipts.checkpoint_connected=not offline
    offline=true
    backward()
end,function()
    if not arrived(path) then return false end
    assert(reader.rolling.xpointer==origin)
    assert(reader.link:onGoForwardLink())
end,function()
    if not arrived(checkpoint_copy) then return false end
    assert(reader.rolling.xpointer=='#_doc_fragment_0_ note1')
    backward()
end,function()
    if not arrived(path) then return false end
    assert(reader.rolling.xpointer==origin)
    receipts.checkpoint_history_exact=true
    local host=reader.weread
    if missing_weights then
        local saved=assert(host.settings:get_book(book.bookId))
        local frame=host.progress_sync.file_resume
        assert(frame and frame.local_only and not host.progress_sync:sync_now(), 'an unweighted link allowed progress sync')
        assert(saved.unindexed_resume and saved.unindexed_resume.schema==2 and saved.unindexed_resume.chapter_uid=='1',
            'returning to the source did not select the exact offline EPUB')
        assert(saved.pending_upload_account==host.library_db:accountKey())
        for key,value in pairs(pending_without_weights) do
            assert(saved.pending_upload_position[key]==value, 'an unweighted link changed the pending position')
        end
        receipts.checkpoint_anchor_without_weights=true
    end
    if illustrated then
        assert(not require('libs/libkoreader-lfs').attributes(failed_requests),'the repaired link history made a network request')
        service_available=true
    end
    if use_paused_catalog then
        if legacy_catalog=='file' then
            assert(bytes(cache_file)==legacy_proof,'the link replaced the legacy file')
        elseif legacy_catalog~='inline' then
            assert(not require('libs/libkoreader-lfs').attributes(cache_file))
        end
        if legacy_catalog=='sqlite' then
            assert(host.library_db:getChapterCatalogRevision(book.bookId)==legacy_proof,'the link rewrote the legacy catalog')
        elseif legacy_catalog~='inline' then
            assert(not host.library_db:getChapters(book.bookId))
        end
        if legacy_catalog=='inline' then
            local saved=assert(host.settings:get_book(book.bookId,true))
            local order=assert(Catalog.read(host,saved))
            assert(#order==#legacy_proof)
            for index,chapter in ipairs(order) do
                assert(chapter.chapterUid==legacy_proof[index].chapterUid and not chapter.files)
            end
        end
        assert(not require('libs/libkoreader-lfs').attributes(failed_requests),'the catalog-free link made a request')
        service_available=true
        assert(host.library_db:putChapters(book.bookId,chapters))
        assert(Content.save_catalog_cache(host.client,host.settings,book,chapters))
        receipts.checkpoint_catalog_only=checkpoint_catalog_only or nil
        receipts.checkpoint_legacy_catalog=legacy_catalog
    else
        assert(checkpoint_copy~=previous_target_path and bytes(previous_target_path)==previous_target_bytes)
        assert(os.remove(previous_target_path))
        receipts.checkpoint_replaced_bad_anchor_mapping=not illustrated or nil
    end
    -- Remove the synthetic result so the original online download test still
    -- exercises a genuinely missing chapter.
    local books=host.settings:get('books',{})
    books[book.bookId].cached_chapters['4']=nil
    if missing_weights then
        local saved=books[book.bookId]
        saved.pending_upload_position,saved.pending_upload_account=pending_before,account_before
        for _,chapter in ipairs(chapters) do chapter.wordCount=2000 end
        saved.chapters=chapters
        assert(host.library_db:putChapters(book.bookId,chapters))
        assert(Content.save_catalog_cache(host.client,host.settings,book,chapters))
    end
    host.settings:set('books',books)
    host.settings:flush()
    assert(checkpoint_store(host):remove(book.bookId,checkpoint,live))
    assert(os.remove(checkpoint_copy))
    save_native_link_target(host,4,book.bookVersion+1,'<p id="note1">不同版本的锚点</p>')
    save_native_link_target(host,4,book.bookVersion,'<p id="note1">重复一</p><p id="note1">重复二</p>')
    save_native_link_target(host,4,book.bookVersion,'<p id="different">另一版本的排版</p>')
    tap(4)
end,function()
    local host=reader.weread
    if host._chapter_link_job then return false end
    link_offer(host):onClose()
    assert(reader.document.file==path and reader.rolling.xpointer==origin)
    receipts.native_link_requires_matching_version_and_unique_anchor=true
    while UIManager:getTopmostVisibleWidget() and UIManager:getTopmostVisibleWidget()~=reader do UIManager:close(UIManager:getTopmostVisibleWidget()) end
    native_path=save_native_link_target(host,4,book.bookVersion,string.rep('<p>离线缓存原文。</p>',100)
        ..'<p id="note1">墨水屏缓存中的注释原文</p><p><a href="body.xhtml#ref">返回原文</a> '
        ..'<a href="%E8%B5%84%E6%96%99%20100%25.xhtml#资料">墨水屏资料</a></p>')
    native_bytes=bytes(native_path)
    local client,decode=host.client,host.client.json_decode
    function client:json_decode(payload)
        local value=decode(self,payload)
        if type(value)=='table' and value.native and value.target_path==native_path then
            restore(native_path,native_bytes..'replaced')
            receipts.native_target_changed=true
            self.json_decode=decode
        end
        return value
    end
    tap(4)
end,function()
    if reader.weread._chapter_link_job then return false end
    assert(receipts.native_target_changed and reader.document.file==path and reader.rolling.xpointer==origin,
        'replaced native copy opened or moved the source')
    receipts.replaced_native_link_target_keeps_source=true
    restore(native_path,native_bytes)
    while UIManager:getTopmostVisibleWidget() and UIManager:getTopmostVisibleWidget()~=reader do UIManager:close(UIManager:getTopmostVisibleWidget()) end
    tap(4)
end,function()
    if not arrived(native_path) then return false end
    local host=reader.weread
    assert(reader.rolling.xpointer=='#_doc_fragment_0_ note1' and reader:getCurrentPage()>1
        and not host._current_weread_book_id and not host.progress_sync.verified
        and not host.settings:get_book(book.bookId).cached_chapters['4'])
    receipts.native_link_reaches_exact_anchor_offline=true
    backward()
end,function()
    if not arrived(path) then return false end
    assert(reader.rolling.xpointer==origin)
    restore(native_path,native_bytes..'replaced before forward')
    history_count=#reader.link.forward_location_stack
    assert(reader.link:onGoForwardLink())
end,function()
    if reader.weread._chapter_link_job then return false end
    assert(reader.document.file==path and reader.rolling.xpointer==origin and #reader.link.forward_location_stack==history_count,
        'replaced native copy consumed the Forward history or opened a file')
    receipts.changed_native_forward_keeps_history=true
    restore(native_path,native_bytes)
    while UIManager:getTopmostVisibleWidget() and UIManager:getTopmostVisibleWidget()~=reader do UIManager:close(UIManager:getTopmostVisibleWidget()) end
    local host=reader.weread
    local close=host.closeWeReadUI
    function host:closeWeReadUI()
        self.closeWeReadUI=close
        close(self)
        assert(os.rename(native_path,native_path..'.verified'))
        restore(native_path,native_bytes)
        receipts.native_late_archive_replaced=true
    end
    assert(reader.link:onGoForwardLink())
end,function()
    if reader.weread._chapter_link_job then return false end
    assert(receipts.native_late_archive_replaced and ReaderUI.instance==reader and reader.document.file==path
        and reader.rolling.xpointer==origin and #reader.link.forward_location_stack==history_count,
        'same-byte replacement at reader dispatch consumed native Forward history or opened a file')
    assert(os.rename(native_path..'.verified',native_path))
    receipts.native_late_archive_replacement_cancelled=true
    while UIManager:getTopmostVisibleWidget() and UIManager:getTopmostVisibleWidget()~=reader do UIManager:close(UIManager:getTopmostVisibleWidget()) end
    assert(reader.link:onGoForwardLink())
end,function()
    if not arrived(native_path) then return false end
    assert(reader.rolling.xpointer=='#_doc_fragment_0_ note1')
    backward()
end,function()
    if not arrived(path) then return false end
    assert(reader.rolling.xpointer==origin)
    receipts.native_link_history_exact=true
    local host=reader.weread
    local stale_book={bookId=book.bookId,title=book.title,bookVersion=8,cache_dir=evidence .. '/stale-link'}
    local stale=assert(Content.save_chapter_epub(host.settings,stale_book,chapters[4],'<p id="note1">版本不同</p>',
        {},'',Identity.capture(stale_book)))
    local books=host.settings:get('books',{})
    books[book.bookId].cached_chapters['4']=stale
    host.settings:set('books',books);host.settings:flush()
    offline,service_available=false,false
    tap(4)
end,function()
    if not arrived(native_path) then return false end
    assert(reader.rolling.xpointer=='#_doc_fragment_0_ note1')
    assert_local_link()
    receipts.connected_service_failure_uses_eink_cache=true
    backward()
end,function()
    if not arrived(path) then return false end
    assert(reader.rolling.xpointer==origin)
    assert_local_link()
    offline,service_available=true,true
    local host=reader.weread
    native_reference=save_native_link_target(host,3,book.bookVersion,'<p id="资料">墨水屏资料独立副本</p>')
    local books=host.settings:get('books',{})
    books[book.bookId].cached_chapters['3']=nil
    books[book.bookId].cached_chapters['4']=nil
    host.settings:set('books',books);host.settings:flush()
    -- Open the saved chapter independently, without a chapter-link handoff.
    host:openFile(native_path)
end,function()
    if not arrived(native_path) then return false end
    assert(reader.weread._chapter_links.native and not reader.weread._current_weread_book_id)
    native_origin='#_doc_fragment_0_ note1'
    reader.rolling:onGotoXPointer(native_origin)
    tap(1)
end,function()
    if not arrived(path) then return false end
    assert(reader.rolling.xpointer=='#_doc_fragment_0_ ref')
    receipts.native_source_links_to_standard_offline=true
    backward()
end,function()
    if not arrived(native_path) then return false end
    assert(reader.rolling.xpointer==native_origin)
    tap(2)
end,function()
    if not arrived(native_reference) then return false end
    assert(reader.rolling.xpointer=='#_doc_fragment_0_ 资料' and not reader.weread._current_weread_book_id)
    receipts.native_source_links_to_native_offline=true
    backward()
end,function()
    if not arrived(native_path) then return false end
    assert(reader.rolling.xpointer==native_origin)
    receipts.native_source_return_exact=true
    local host=reader.weread
    local books=host.settings:get('books',{})
    books[book.bookId].cached_chapters['3']=reference_path
    host.settings:set('books',books);host.settings:flush()
    pure_source=save_native_manifest_copy(host,'1','vol/text/source.xhtml',
        '<p><a href="../notes/%E8%84%9A%E6%B3%A8%20100%25.xhtml#exact">查看脚注</a></p>')
    pure_target=save_native_manifest_copy(host,'2','vol/notes/脚注 100%.xhtml',
        string.rep('<p>原文。</p>',100)..'<p id="exact">独立墨水屏目标</p>')
    pure_collision=save_native_manifest_copy(host,'3','vol/notes/脚注 100%.xhtml','<p id="exact">路径冲突</p>')
    local old_catalog=save_native_manifest_copy(host,'4','vol/notes/脚注 100%.xhtml',
        '<p id="exact">其他目录版本</p>','old catalog')
    local old_book=save_native_manifest_copy(host,'6','vol/notes/脚注 100%.xhtml',
        '<p id="exact">其他书籍版本</p>',nil,4)
    save_native_manifest_copy(host,'7','vol/notes/脚注 100%.xhtml','<p id="exact">其他账号副本</p>',nil,nil,'900009')
    wrong_catalog_index,wrong_version_index=native_sidecar(old_catalog,'entry.txt'),native_sidecar(old_book,'entry.txt')
    assert(os.remove(wrong_catalog_index) and os.remove(wrong_version_index))
    assert(not require('weread.lib.read_access').load_cached_book(host.settings,'900003'))
    host:openFile(pure_source)
end,function()
    if not arrived(pure_source) then return false end
    local host=reader.weread
    local native=host._chapter_links.native
    assert(native and native.source_files[1]=='vol/text/source.xhtml' and not host._current_weread_book_id)
    assert(not host.library_db:getChapters('900003',true))
    reader.rolling:onGotoPage(1);pure_origin=reader.rolling.xpointer
    tap(1)
    assert(host._chapter_link_job,'native-only link did not start verification')
end,function()
    if not current() or reader.weread._chapter_link_job then return false end
    assert(reader.document.file==pure_source and reader.rolling.xpointer==pure_origin,'ambiguous path opened a chapter')
    receipts.native_manifest_does_not_guess_between_chapters=true
    assert(os.remove(pure_collision))
    local fs=require('libs/libkoreader-lfs')
    assert(not fs.symlinkattributes(wrong_catalog_index) and not fs.symlinkattributes(wrong_version_index),
        'link repaired an index from another catalog or edition')
    pure_index=native_sidecar(pure_target,'entry.txt')
    pure_recovery=native_sidecar(pure_target,'entry-recovery.txt')
    pure_index_bytes,pure_recovery_bytes,pure_archive=bytes(pure_index),bytes(pure_recovery),bytes(pure_target)
    assert(os.remove(pure_index))
    restore(pure_recovery,pure_recovery_bytes..'invalid')
    service_available=false
    while UIManager:getTopmostVisibleWidget() and UIManager:getTopmostVisibleWidget()~=reader do UIManager:close(UIManager:getTopmostVisibleWidget()) end
    tap(1)
end,function()
    if not current() or reader.weread._chapter_link_job then return false end
    local fs=require('libs/libkoreader-lfs')
    assert(reader.document.file==pure_source and reader.rolling.xpointer==pure_origin
        and not fs.symlinkattributes(pure_index),'damaged recovery record opened or indexed a chapter')
    assert(bytes(pure_recovery)==pure_recovery_bytes..'invalid')
    restore(pure_recovery,pure_recovery_bytes)
    local corrupt=pure_archive:sub(1,-2)..string.char((pure_archive:byte(-1)+1)%256)
    restore(pure_target,corrupt)
    while UIManager:getTopmostVisibleWidget() and UIManager:getTopmostVisibleWidget()~=reader do UIManager:close(UIManager:getTopmostVisibleWidget()) end
    tap(1)
end,function()
    if not current() or reader.weread._chapter_link_job then return false end
    local fs=require('libs/libkoreader-lfs')
    assert(reader.document.file==pure_source and reader.rolling.xpointer==pure_origin
        and not fs.symlinkattributes(pure_index),'archive with changed bytes opened or indexed a chapter')
    restore(pure_target,pure_archive)
    local host=reader.weread
    local notify=host.showTransientInfo
    function host:showTransientInfo(message,...)
        pure_failure=message
        return notify(self,message,...)
    end
    while UIManager:getTopmostVisibleWidget() and UIManager:getTopmostVisibleWidget()~=reader do UIManager:close(UIManager:getTopmostVisibleWidget()) end
    tap(1)
end,function()
    assert(not pure_failure and (not current() or not reader.weread._chapter_link_fallback),
        'valid offline native target was unavailable with its index missing')
    if not arrived(pure_target) then return false end
    assert(reader.rolling.xpointer=='#_doc_fragment_0_ exact' and reader:getCurrentPage()>1
        and not reader.weread.progress_sync.verified and not reader.weread._current_weread_book_id)
    local fs=require('libs/libkoreader-lfs')
    assert(bytes(pure_index)==pure_index_bytes and bytes(pure_target)==pure_archive
        and not fs.symlinkattributes(wrong_catalog_index) and not fs.symlinkattributes(wrong_version_index)
        and not fs.symlinkattributes(failed_requests))
    service_available=true
    receipts.native_manifest_link_recovers_missing_target_index=true
    receipts.native_manifest_link_rejects_damaged_proof=true
    receipts.native_manifest_link_without_standard_catalog=true
    backward()
end,function()
    if not arrived(pure_source) then return false end
    assert(reader.rolling.xpointer==pure_origin)
    assert(reader.link:onGoForwardLink())
end,function()
    if not arrived(pure_target) then return false end
    assert(reader.rolling.xpointer=='#_doc_fragment_0_ exact')
    receipts.native_manifest_history_exact=true
    local host=reader.weread
    local books=host.settings:get('books',{})
    local native_book=books['900003'] or {book_id='900003',title='纯墨水屏跨章链接'}
    local outline={{chapterUid=1,chapterIdx=1},{chapterUid=2,chapterIdx=2}}
    assert(Content.save_catalog_cache(host.client,host.settings,native_book,outline))
    books['900003']=native_book
    host.settings:set('books',books);host.settings:flush()
    local record=assert(require('weread.lib.read_access').load_cached_book(host.settings,'900003'))
    local saved_outline=assert(Content.load_catalog_cache(host.client,host.settings,record))
    assert(#saved_outline==2 and not saved_outline[2].files)
    backward()
end,function()
    if not arrived(pure_source) then return false end
    assert(reader.rolling.xpointer==pure_origin)
    tap(1)
end,function()
    if not arrived(pure_target) then return false end
    assert(reader.rolling.xpointer=='#_doc_fragment_0_ exact')
    receipts.native_manifest_link_with_pathless_outline=true
    local host=reader.weread
    assert(os.rename(pure_target,pure_target..'.held'))
    save_native_manifest_copy(host,'2','vol/notes/脚注 100%.xhtml','<p id="wrong">没有目标锚点</p>')
    pure_other=save_native_manifest_copy(host,'5','vol/text/other.xhtml','<p>同一版的离线替代章节</p>')
    host:openFile(pure_source)
end,function()
    if not arrived(pure_source) then return false end
    assert(reader.rolling.xpointer==pure_origin)
    service_available=false;tap(1)
end,function()
    local host=reader.weread
    if host._chapter_link_job then return false end
    local offer=link_offer(host,true)
    local fs=require('libs/libkoreader-lfs')
    local target_dir=assert(pure_other:match('^(.+)/[^/]+$'))
    local book_dir=assert(target_dir:match('^(.+)/[^/]+$'))
    local excluded,ordered={},{}
    for index=1,32 do
        local copy=save_native_manifest_copy(host,index>22 and '2' or '6','vol/text/excluded.xhtml',
            '<p>Excluded link alternative '..index..'</p>',index<=11 and 'old catalog' or nil,
            index>11 and index<=22 and 4 or nil)
        local name=assert(copy:match('/([^/]+)/[^/]+$'))
        assert(not excluded[name] and os.remove(book_dir..'/'..name..'/entry.txt'))
        excluded[name]=true;ordered[#ordered+1]=name
    end
    assert(os.remove(target_dir..'/entry.txt'))
    local list_directory=fs.dir
    fs.dir=function(dir)
        if dir~=book_dir then return list_directory(dir) end
        local names={}
        for _,name in ipairs(ordered) do names[#names+1]=name end
        for name in list_directory(dir) do if not excluded[name] then names[#names+1]=name end end
        local index=0
        return function() index=index+1;return names[index] end
    end
    check_linked_copy_recovery=function()
        fs.dir=list_directory
        assert(fs.symlinkattributes(target_dir..'/entry.txt','mode')=='file',
            'unrelated copies exhausted recovery before the same-edition link alternative')
        for _,name in ipairs(ordered) do
            local dir=book_dir..'/'..name
            assert(not fs.symlinkattributes(dir..'/entry.txt'),'linked fallback repaired an excluded copy')
            require('ffi/util').purgeDir(dir)
        end
    end
    offer.ok_callback()
end,function()
    local host=reader.weread
    local state=host._native_direct_reading
    local menu=state and state.menu
    if not menu then return false end
    check_linked_copy_recovery()
    assert(menu.title==tr('Saved E-Ink chapters') and #menu.item_table==2 and reader.rolling.xpointer==pure_origin)
    local selected
    for _,row in ipairs(menu.item_table) do
        assert(not row.text:find('墨水屏单章 2',1,true) and not row.text:find('墨水屏单章 4',1,true),
            'the native chooser exposed the missing target or another catalog edition')
        if row.text:find('墨水屏单章 5',1,true) then selected=row end
    end
    menu:onMenuSelect(assert(selected,'the same native edition alternative was absent'))
end,function()
    if not arrived(pure_other) then return false end
    assert(not require('libs/libkoreader-lfs').attributes(failed_requests),'the offline E-Ink chooser attempted a request')
    receipts.missing_native_offline_offers_same_edition=true
    assert(os.rename(pure_target..'.held',pure_target))
    service_available=true
    reader.weread:openFile(path)
end,function()
    if not arrived(path) then return false end
    reader.rolling:onGotoXPointer(origin)
    offline=false
    local position,_,context=reader.weread.progress_sync:capture_local()
    assert(position and #context.chapters==4 and not reader.weread.progress_sync.document_context.compact,
        'online sync did not restore the full catalog context')
    receipts.full_context_restored_online=true
    assert(os.rename(native_path,native_path..'.held'))
    local downloader=reader.weread.downloader
    history_count,queued_forward=#reader.link.location_stack,#reader.link.forward_location_stack
    queued_requests=chapter_request_count()
    assert(downloader:start(book,{chapters[3]},'chapter',{single_chapter=true,prefetch=true,start_delay=60}))
    delayed_prefetch=assert(downloader:getActivePrefetch())
    tap(4)
end,function()
    local host=reader.weread
    local downloader=host.downloader
    local link=host._chapter_link_job
    if not link or not link.download_callback then return false end
    orphaned_link=link.download_callback
    assert(delayed_prefetch.cancelled and downloader:hasRequest(orphaned_link),'the link never queued behind the prefetch')
    assert(not downloader:start(book,{chapters[3]},'chapter',{prefetch=true,single_chapter=true})
        and downloader:hasRequest(orphaned_link),'speculative prefetch replaced a requested chapter')
    assert(downloader:start(book,{chapters[3]},'chapter',{single_chapter=true,reading_cached_fallback=true,
        on_complete=function(ok,reason) queued_result=not ok and reason end}))
    assert(not downloader:hasRequest(orphaned_link) and not link.download_callback,
        'replacement did not deliver the queued link completion')
    offline=true;host:onNetworkDisconnected()
    -- Release the deliberately delayed prefetch without waiting for its timer.
    downloader:_applyPrefetchResult(delayed_prefetch)
    offline=false
    orphaned_link(true)
end,function()
    if not arrived(path) then return false end
    local host=reader.weread
    link_offer(host):onClose()
    assert(queued_result=='reading_unavailable' and not host.downloader._active_job
        and not host.downloader._pending_start and not host.downloader._scheduled_start)
    assert(reader.rolling.xpointer==origin and #reader.link.location_stack==history_count
        and #reader.link.forward_location_stack==queued_forward and chapter_request_count()==queued_requests,
        'the replaced link changed its source, history or requests after reconnecting')
    receipts.displaced_link_offers_saved_chapters=true
    mock('/__control',{match=shard,times=1,status=503,delay=6})
    history_count=#reader.link.location_stack
    tap(4)
end,function()
    if not chapter_request_active() then return false end
    offline=true;reader.weread:onNetworkDisconnected()
end,function()
    if not arrived(path) then return false end
    local host=reader.weread
    link_offer(host):onClose()
    assert(not host.downloader._active_job and reader.rolling.xpointer==origin
        and #reader.link.location_stack==history_count and not host.settings:get_book(book.bookId).cached_chapters['4'])
    assert(chapter_request_active(),'the reader waited for the abandoned HTTP response')
    receipts.disconnected_link_kept_page_and_history=true
    while UIManager:getTopmostVisibleWidget() and UIManager:getTopmostVisibleWidget()~=reader do UIManager:close(UIManager:getTopmostVisibleWidget()) end
end,function()
    if chapter_request_active() then return false end
    offline=false
    mock('/__control',{match=shard,times=1,status=503,delay=6})
    tap(4)
end,function()
    if not chapter_request_active() then return false end
    assert(os.rename(native_path..'.held',native_path))
    offline=true;reader.weread:onNetworkDisconnected()
end,function()
    if not arrived(native_path) then return false end
    assert(chapter_request_active() and reader.rolling.xpointer=='#_doc_fragment_0_ note1')
    receipts.disconnected_link_opened_verified_cache=true
    backward()
end,function()
    if not arrived(path) or chapter_request_active() then return false end
    assert(reader.rolling.xpointer==origin and os.rename(native_path,native_path..'.held'))
    offline=false
    mock('/__control',{match='',times=0,delay=0})
    local host=reader.weread
    local schedule=host.downloader._scheduleGuarded
    function host.downloader:_scheduleGuarded(dl,step,...)
        if dl.reading_cached_fallback and dl.index>dl.total then
            self._scheduleGuarded=schedule
            offline=true;host:onNetworkDisconnected()
            assert(not dl.cancelled and host._chapter_link_job,'disconnect stopped local publication')
            receipts.disconnected_link_finished_epub=true
        end
        return schedule(self,dl,step,...)
    end
    tap(4)
end,function()
    if not current() then return false end
    local saved=reader.weread.settings:get_book(book.bookId)
    downloaded_path=saved and saved.cached_chapters and saved.cached_chapters['4']
    if not downloaded_path or not arrived(downloaded_path) then return false end
    assert(receipts.disconnected_link_finished_epub and reader.rolling.xpointer=='#_doc_fragment_0_ note1',
        'offline EPUB publication did not open the downloaded anchor')
    assert(os.rename(native_path..'.held',native_path))
    receipts.missing_chapter_real_downloader=true
    receipts.download_reverified_before_open=true;backward()
end,function()
    if not arrived(path) then return false end
    assert(reader.rolling.xpointer==origin);receipts.download_back_exact=true
    -- Native source href in the notes returns through the same verified path.
    offline=true;tap(1)
end,function()
    if not arrived(target_path) then return false end
    tap(1)
end,function()
    if not arrived(path) then return false end
    assert(reader.rolling.xpointer=='#_doc_fragment_0_ ref');receipts.original_return_link=true
    -- A moving source cancels its own worker; a late result cannot open a file.
    reader.rolling:onGotoPage(1);tap(1);reader.rolling:onGotoPage(2)
end,function()
    assert(reader.document.file==path and not reader.weread._chapter_link_job,'movement failed to cancel link')
    receipts.movement_cancellation=true
    reader.rolling:onGotoPage(1);tap(1)
    require('weread.ui.chapter_links').cancel(reader.weread)
end,function()
    assert(reader.document.file==path and not reader.weread._chapter_link_job,'cancel opened target')
    receipts.explicit_cancellation=true
    local changed={bookId=book.bookId,title=book.title,bookVersion=8,cache_dir=book.cache_dir}
    Content.save_chapter_epub({},changed,chapters[2],target,{},'',Identity.capture(changed))
    tap(1)
end,function()
    if reader.weread._chapter_link_job then return false end
    assert(reader.document.file==path and reader.rolling.xpointer==origin,'conflicting target moved source')
    receipts.version_conflict_keeps_source=true
    restore(target_path,saved_target)
    while UIManager:getTopmostVisibleWidget() and UIManager:getTopmostVisibleWidget()~=reader do UIManager:close(UIManager:getTopmostVisibleWidget()) end
    tap(1)
end,function()
    if not arrived(target_path) then return false end
    history_count=#reader.link.location_stack
    Content.save_chapter_epub({},book,chapters[1],body .. '<p>更换的正文。</p>',{},'',Identity.capture(book))
    backward()
end,function()
    if reader.weread._chapter_link_job then return false end
    assert(reader.document.file==target_path and reader.rolling.xpointer=='#_doc_fragment_0_ 中','changed return source accepted old point')
    assert(#reader.link.location_stack==history_count,'failed Back consumed history boundary')
    receipts.changed_return_archive_rejected=true
    restore(path,saved_source)
    while UIManager:getTopmostVisibleWidget() and UIManager:getTopmostVisibleWidget()~=reader do UIManager:close(UIManager:getTopmostVisibleWidget()) end
    backward()
end,function()
    if not arrived(path) then return false end
    assert(reader.rolling.xpointer==origin);receipts.failed_back_preserves_retry=true
    assert(not reader.weread.progress_sync.verified,'link granted cloud verification')
    receipts.no_cloud_verification_grant=true
    UIManager:forceRePaint();Screen:shot(evidence .. '/chapter-link-return.png')
    local host=reader.weread
    local bodies={['1']=body,['2']=target,['3']='<p id="资料">多章归档里的独立资料</p>',
        ['4']='<p id="note1">本地整书的一章</p>'}
    local cover=require('weread.lib.native_missing_image')
    partial_path=assert(Content.save_book_epub(host.settings,book,{chapters[1],chapters[2],chapters[3]},
        bodies,'link-partial',{},'',nil,Identity.capture(book)))
    full_path=assert(Content.save_book_epub(host.settings,book,chapters,bodies,'link-full',{},'',cover,Identity.capture(book)))
    local books=host.settings:get('books',{})
    books[book.bookId].cached_chapters['2']=partial_path
    host.settings:set('books',books);host.settings:flush()
    partial_bytes=bytes(partial_path)
    local client,decode=host.client,host.client.json_decode
    function client:json_decode(payload)
        local value=decode(self,payload)
        if type(value)=='table' and value.combined and value.target_path==partial_path then
            restore(partial_path,partial_bytes..'replaced after verification')
            receipts.combined_target_changed=true
            self.json_decode=decode
        end
        return value
    end
    tap(2)
end,function()
    if not current() or reader.weread._chapter_link_job then return false end
    assert(receipts.combined_target_changed and reader.document.file==path and reader.rolling.xpointer==origin,
        'changed combined file was opened')
    receipts.replaced_combined_target_keeps_source=true
    restore(partial_path,partial_bytes)
    while UIManager:getTopmostVisibleWidget() and UIManager:getTopmostVisibleWidget()~=reader do UIManager:close(UIManager:getTopmostVisibleWidget()) end
    tap(2)
end,function()
    if not arrived(partial_path) then return false end
    local host=reader.weread
    assert(reader.rolling.xpointer=='#_doc_fragment_1_ literal%2A' and host._chapter_links.combined)
    assert(reader.document:isXPointerInCurrentPage(reader.rolling.xpointer),'linked note is outside the current page')
    assert(host.progress_sync.file_resume and host.progress_sync.file_resume.preserve_only and not host.progress_sync.verified)
    receipts.partial_combined_link_anchors_offline=true
    local Dom=require('weread.lib.source_dom')
    partial_position=assert(Dom.chapter_start(reader.document,book.bookId,'3'))
    reader.rolling:onGotoXPointer(partial_position)
    backward()
end,function()
    if not arrived(path) then return false end
    assert(reader.rolling.xpointer==origin)
    assert(reader.link:onGoForwardLink())
end,function()
    if not arrived(partial_path) then return false end
    assert(reader.rolling.xpointer==partial_position and reader.document:isXPointerInCurrentPage(partial_position),
        'forward lost the later combined chapter')
    receipts.combined_link_forward_exact_after_turn=true
    backward()
end,function()
    if not arrived(path) then return false end
    assert(reader.rolling.xpointer==origin)
    local host=reader.weread
    local books=host.settings:get('books',{})
    books[book.bookId].cached_chapters['2']=nil
    books[book.bookId].cached_full_book=full_path
    host.settings:set('books',books);host.settings:flush()
    tap(1)
end,function()
    if not arrived(full_path) then return false end
    local host=reader.weread
    assert(reader.rolling.xpointer=='#_doc_fragment_2_ 中' and host._chapter_links.combined)
    assert(reader.document:isXPointerInCurrentPage(reader.rolling.xpointer),'combined cover offset led to the wrong page')
    assert(not host._chapter_links.combined.partial and not host.progress_sync.verified and not host.progress_sync.file_resume)
    receipts.full_combined_link_respects_cover_and_anchor=true
    backward()
end,function()
    if not arrived(path) then return false end
    assert(reader.rolling.xpointer==origin)
    offline,service_available=false,false
    tap(1)
end,function()
    if not arrived(full_path) then return false end
    assert(reader.rolling.xpointer=='#_doc_fragment_2_ 中')
    assert_local_link()
    receipts.connected_service_failure_uses_combined_cache=true
    backward()
end,function()
    if not arrived(path) then return false end
    assert(reader.rolling.xpointer==origin)
    assert_local_link()
    offline,service_available=true,false
    receipts.combined_link_return_exact=true
    local host=reader.weread
    local books=host.settings:get('books',{})
    local saved=books[book.bookId]
    previous_cached_file=saved.cached_file
    saved.cached_full_book=assert(Content.save_book_epub(host.settings,book,{chapters[1],chapters[3]},
        {['1']=body,['3']='<p id="资料">首选副本不含所引用的章节。</p>'},'link-without-target',
        {},'',nil,Identity.capture(book)))
    saved.cached_file=partial_path
    saved.cached_chapters['2']=nil
    host.settings:set('books',books);host.settings:flush()
    tap(1)
end,function()
    if not arrived(partial_path) then return false end
    local host=reader.weread
    local hint=assert(host.settings:get_book(book.bookId).unindexed_resume,'partial-linked page was not saved for Home')
    linked_position=assert(reader.rolling.xpointer)
    assert(linked_position=='#_doc_fragment_1_ 中' and reader.document:isXPointerInCurrentPage(linked_position))
    assert(hint.schema==2 and hint.combined and hint.chapter_uid=='2'
        and hint.file_id==Identity.read_document(reader.document,book.bookId).file_id)
    assert(host.progress_sync.file_resume.preserve_only and not host.progress_sync.verified)
    local owner=host.library_db:accountKey()
    assert(host.settings:patch_reading_state(book.bookId,{pending_upload_position=link_test_pending,
        pending_upload_account=owner,home_recent_at=os.time(),home_recent_account=owner}))
    receipts.alternate_combined_link_anchors_offline=true
    reader:onClose(false)
    local FileManager=require('apps/filemanager/filemanager')
    if not FileManager.instance then FileManager:showFiles(home) end
    local plugin=assert(FileManager.instance.weread)
    plugin:showHome()
    local view=assert(plugin.shelf_view)
    local row
    for _,item in ipairs(view.books) do if item.bookId==book.bookId then row=item;break end end
    UIManager:forceRePaint()
    view.on_select(assert(row,'the last linked book is missing from Home'))
end,function()
    if not arrived(partial_path) or not reader.weread.progress_sync.file_resume then return false end
    assert(reader.document:isXPointerInCurrentPage(linked_position),'Home lost the linked page in the alternate EPUB')
    local host=reader.weread
    local saved=assert(host.settings:get_book(book.bookId)).pending_upload_position
    assert(saved.chapter_uid==link_test_pending.chapter_uid and saved.chapter_offset==link_test_pending.chapter_offset)
    assert(not require('libs/libkoreader-lfs').attributes(failed_requests),'offline link or resume used the service')
    receipts.home_reopens_linked_alternate_and_keeps_pending=true
    local books=host.settings:get('books',{})
    books[book.bookId].cached_file=previous_cached_file
    host.settings:set('books',books);host.settings:flush()
    assert(host.settings:patch_reading_state(book.bookId,{unindexed_resume=false}))
    host:openFile(path,function(next_reader) next_reader.rolling:onGotoXPointer(origin) end)
end,function()
    if not arrived(path) then return false end
    assert(reader.rolling.xpointer==origin)
    local Settings=require('weread.lib.settings')
    local get_book=Settings.get_book
    restore_book_lookup=function() Settings.get_book=get_book end
    function Settings:get_book(id,...)
        local saved,reason=get_book(self,id,...)
        if tostring(id)~=book.bookId or not saved then return saved,reason end
        local record,mappings={},{}
        for key,value in pairs(saved) do record[key]=value end
        for uid,file in pairs(saved.cached_chapters or {}) do mappings[uid]=file end
        mappings['1'],mappings[1]=path..'.missing',path
        mappings['2'],mappings[2]=target_path..'.missing',target_path
        record.cached_chapters=mappings
        return record,reason
    end
    tap(2)
end,function()
    if not arrived(target_path) then return false end
    assert(reader.rolling.xpointer=='#_doc_fragment_0_ literal%2A')
    backward()
end,function()
    if not arrived(path) then return false end
    assert(reader.rolling.xpointer==origin)
    restore_book_lookup()
    assert(not require('libs/libkoreader-lfs').attributes(failed_requests),'legacy-copy link used the service')
    receipts.link_and_history_use_legacy_aliases=true
    service_available=true
    local host=reader.weread
    local books=host.settings:get('books',{})
    books[book.bookId].cached_full_book=nil
    books[book.bookId].cached_chapters['2']=target_path
    host.settings:set('books',books);host.settings:flush()
    local selected={chapters[1],chapters[3]}
    local text='<p><a href="notes.xhtml#literal%252A">打开标准副本</a> '
        ..'<a href="chapter-four.xhtml#note1">打开墨水屏副本</a> <a href="#local">本章链接</a></p>'
        ..string.rep('<p>独立组合章节的原文。</p>',50)..'<p id="local">本章位置</p>'
    local Footnotes=require('weread.lib.footnotes')
    local scan=Footnotes.scan_chapter(text,chapters[3])
    local index=Footnotes.build_book_index({['3']=scan},selected,{['1']='chapter-001.xhtml',['3']='chapter-002.xhtml'})
    local cover=require('weread.lib.native_missing_image')
    local combined_text=Footnotes.transform_chapter(text,scan,index)
    outbound_path=assert(Content.save_book_epub(host.settings,book,selected,{['1']=body,
        ['3']=combined_text},'outbound-links',{},'',cover,Identity.capture(book)))
    singleton_path=assert(Content.save_book_epub(host.settings,book,{chapters[3]},{['3']=combined_text},
        'outbound-selected-one',{},'',nil,Identity.capture(book)))
    books[book.bookId].cached_full_book=outbound_path
    books[book.bookId].cached_chapters['4']=nil
    host.settings:set('books',books);host.settings:flush()
    host:openFile(outbound_path)
end,function()
    if not arrived(outbound_path) then return false end
    assert(reader.weread._chapter_links.combined and not reader.weread._chapter_links.combined.opf_hash,
        'opening from the library did not install combined link handling')
    outbound_position=assert(require('weread.lib.source_dom').chapter_start(reader.document,book.bookId,'3'))
    reader.rolling:onGotoXPointer(outbound_position)
    tap(3)
    local local_anchor='#_doc_fragment_2_ local'
    assert(reader.document.file==outbound_path and reader.document:isXPointerInCurrentPage(local_anchor)
        and not reader.weread._chapter_link_job,'an in-file link was intercepted')
    receipts.combined_source_keeps_native_internal_links=true
    reader.rolling:onGotoXPointer(outbound_position)
    tap(1)
    assert(reader.weread._chapter_link_job,'tap did not resolve the combined source member')
end,function()
    if not arrived(target_path) then return false end
    assert(reader.rolling.xpointer=='#_doc_fragment_0_ literal%2A' and reader.document:isXPointerInCurrentPage(reader.rolling.xpointer))
    receipts.combined_source_links_to_standard_offline=true
    backward()
end,function()
    if not arrived(outbound_path) then return false end
    assert(reader.rolling.xpointer==outbound_position and reader.weread.progress_sync.file_resume.preserve_only)
    offline,service_available=false,false
    tap(2)
end,function()
    if not arrived(native_path) then return false end
    assert(reader.rolling.xpointer=='#_doc_fragment_0_ note1' and reader.document:isXPointerInCurrentPage(reader.rolling.xpointer)
        and not reader.weread._current_weread_book_id and not reader.weread.progress_sync.verified)
    assert_local_link()
    receipts.connected_service_failure_works_from_combined=true
    receipts.combined_source_links_to_eink_offline=true
    backward()
end,function()
    if not arrived(outbound_path) then return false end
    assert(reader.rolling.xpointer==outbound_position and reader.document:isXPointerInCurrentPage(outbound_position))
    assert_local_link()
    offline,service_available=true,true
    receipts.combined_source_return_exact=true
    local host=reader.weread
    local books=host.settings:get('books',{})
    books[book.bookId].cached_full_book=singleton_path
    host.settings:set('books',books);host.settings:flush()
    host:openFile(singleton_path)
end,function()
    if not arrived(singleton_path) then return false end
    assert(not reader.weread._chapter_links.combined and Identity.read_document(reader.document,book.bookId).chapter_count==1)
    singleton_position=assert(require('weread.lib.source_dom').chapter_start(reader.document,book.bookId,'3'))
    reader.rolling:onGotoXPointer(singleton_position)
    tap(1)
end,function()
    if not arrived(target_path) then return false end
    assert(reader.rolling.xpointer=='#_doc_fragment_0_ literal%2A' and reader.document:isXPointerInCurrentPage(reader.rolling.xpointer))
    backward()
end,function()
    if not arrived(singleton_path) then return false end
    assert(reader.rolling.xpointer==singleton_position and reader.document:isXPointerInCurrentPage(singleton_position))
    receipts.selected_one_chapter_combined_source=true
    local host=reader.weread
    local books=host.settings:get('books',{})
    books[book.bookId].cached_full_book=nil
    books[book.bookId].cached_chapters['4']=downloaded_path
    host.settings:set('books',books);host.settings:flush()
    host:openFile(path)
end,function()
    if not arrived(path) then return false end
    reader.rolling:onGotoXPointer(origin)
    local host=reader.weread
    reader:onClose()
    assert(Content.save_catalog_cache(host.client,host.settings,book,long))
    function Catalog.read(...)
        if tonumber(ffi.C.getpid())~=pid then socket.sleep(1.2) end
        return read_catalog(...)
    end
    reader=ReaderUI:new{dimen=Screen:getSize(),document=Registry:openDocument(path)}
    UIManager:show(reader)
    local progress=reader.weread.progress_sync
    assert(progress.offline_open and progress.offline_open.cancel,'quick close did not begin a cold preparation')
    reader.rolling:onGotoPage(2)
    local expected=math.floor(progress:_local_fraction()*chapters[1].wordCount)
    assert(expected>0 and progress.offline_open.cancel)
    reader:onClose();reader=nil
    Catalog.read=read_catalog
    local saved=assert(require('weread.lib.settings'):new():get_book(book.bookId))
    assert(not progress.offline_open and saved.last_local_position.chapter_offset==expected
        and saved.pending_upload_position.chapter_offset==expected,'quick close lost the exact offline position')
    receipts.offline_quick_close_keeps_pending_position=true
end}
if os.getenv('WEREAD_TEST_CHAPTER_LINK_UNWEIGHTED_COMBINED')=='1' then
    UIManager:setRunForeverMode()
    local FileManager=require('apps/filemanager/filemanager')
    local pending={book_id=book.bookId,chapter_uid='4',chapter_idx=4,chapter_offset=13,percent=63}
    local linked_anchor='#_doc_fragment_2_ 中'
    local reopening_page,catalog_recovered,choice_shown
    local refresh_started=evidence..'/progress-catalog-started'
    local refresh_finished=evidence..'/progress-catalog-finished'
    local fetch_catalog=Content.fetch_catalog
    local cancelled_at
    local function show_conflicting_progress(progress)
        choice_shown=false
        local fetch=progress.fetch_remote_checked
        progress.fetch_remote_checked=function(self,_id,_rows,_job,_current,on_complete)
            self.fetch_remote_checked=fetch
            on_complete({book_id=book.bookId,chapter_uid=4,chapter_idx=4,chapter_offset=13,percent=63})
            choice_shown=true
        end
        assert(progress:sync_now(),'comparison after recovery did not start')
    end
    local function check_selection(uid,combined,anchor)
        local plugin=reader.weread
        local saved=assert(plugin.settings:get_book(book.bookId))
        for key,value in pairs(pending) do
            assert(saved.pending_upload_position[key]==value,'chapter link replaced the prior pending position')
        end
        assert(saved.pending_upload_account==plugin.library_db:accountKey())
        local hint=assert(saved.unindexed_resume)
        local identity=Identity.read_document(reader.document,book.bookId)
        assert(hint.schema==2 and hint.chapter_uid==uid and hint.file_id==identity.file_id and not hint.raw_sha256,
            'the verified link was not selected for offline reopening')
        local frame=assert(plugin.progress_sync.file_resume)
        assert(frame.local_only and (frame.unweighted_combined==true)==combined and not plugin.progress_sync.verified)
        assert(reader.document:isXPointerInCurrentPage(anchor),'the linked text is missing from the current page')
    end
    local function save_counts(plugin,count)
        local books=plugin.settings:get('books',{})
        local saved=assert(books[book.bookId])
        chapters[1].wordCount,chapters[2].wordCount=count,count
        saved.chapters=chapters
        plugin.settings:set('books',books);assert(plugin.settings:flush())
        assert(Content.save_catalog_cache(plugin.client,plugin.settings,saved,chapters))
        assert(plugin.library_db:putChapters(book.bookId,chapters))
    end
    local function open_from_home(count)
        if not FileManager.instance then FileManager:showFiles(home) end
        local plugin=assert(FileManager.instance.weread)
        if count then save_counts(plugin,count) end
        plugin:showHome()
        local view=assert(plugin.shelf_view)
        local row
        for _,item in ipairs(view.books) do if item.bookId==book.bookId then row=item;break end end
        UIManager:forceRePaint()
        view.on_select(assert(row,'the last linked book is missing from Home'))
    end
    local function reopen_from_home(count)
        reopening_page=reader:getCurrentPage()
        reader:onClose(false)
        open_from_home(count)
    end
    local unweighted_steps={function()
        Library.getChapters=read_chapters
        cold_open=false
        local fresh=require('weread.lib.settings'):new()
        local books=fresh:get('books',{})
        local saved=assert(books[book.bookId])
        chapters[1].wordCount,chapters[2].wordCount=0,0
        saved.chapters=chapters
        saved.cached_full_book=full_path
        saved.cached_chapters['1'],saved.cached_chapters['2']=path,nil
        fresh:set('books',books);assert(fresh:flush())
        assert(Content.save_catalog_cache({json_encode=function(_,value) return json.encode(value) end},fresh,saved,chapters))
        assert(Library:new(fresh):putChapters(book.bookId,chapters))
        reader=ReaderUI:new{dimen=Screen:getSize(),document=Registry:openDocument(path)}
        UIManager:show(reader)
    end,function()
        if not arrived(path) then return false end
        local plugin=reader.weread
        assert(plugin.settings:patch_reading_state(book.bookId,{pending_upload_position=pending,
            pending_upload_account=plugin.library_db:accountKey()}))
        reader.rolling:onGotoXPointer(origin)
        tap(1)
    end,function()
        if not arrived(full_path) then return false end
        check_selection('2',true,linked_anchor)
        backward()
    end,function()
        if not arrived(path) then return false end
        check_selection('1',false,origin)
        assert(reader.link:onGoForwardLink())
    end,function()
        if not arrived(full_path) then return false end
        check_selection('2',true,linked_anchor)
        assert(not reader.weread.progress_sync:sync_now(),'mixed chapter counts let a link sync the wrong chapter')
        while UIManager:getTopmostVisibleWidget()~=reader do UIManager:close(UIManager:getTopmostVisibleWidget()) end
        backward()
    end,function()
        if not arrived(path) then return false end
        check_selection('1',false,origin)
        reopen_from_home(2000)
    end,function()
        if not arrived(path) or not reader.weread.progress_sync.file_resume then return false end
        check_selection('1',false,origin)
        assert(reader:getCurrentPage()==reopening_page)
        assert(reader.weread.progress_sync.file_resume.reuse_local_page)
        assert(not reader.weread.progress_sync:sync_now(),'manual sync started with Wi-Fi off')
        while UIManager:getTopmostVisibleWidget() and UIManager:getTopmostVisibleWidget()~=reader do
            UIManager:close(UIManager:getTopmostVisibleWidget())
        end
        check_selection('1',false,origin)
        save_counts(reader.weread,0)
        install_legacy_catalog(reader.weread,chapters,'inline')
        assert(reader.weread.settings:get_book(book.bookId).chapters[1].wordCount==0)
        offline=false
        Content.fetch_catalog=function(...)
            restore(refresh_started,tostring(tonumber(ffi.C.getpid())))
            socket.sleep(.9)
            restore(refresh_finished,'finished')
            return fetch_catalog(...)
        end
        assert(reader.weread.progress_sync:sync_now())
    end,function()
        local lfs=require('libs/libkoreader-lfs')
        if not lfs.attributes(refresh_started) then return false end
        assert(tonumber(bytes(refresh_started))~=pid,'manual sync requested the catalog on the interface')
        assert(not lfs.attributes(refresh_finished),'the interface did not respond during the slow catalog request')
        local plugin=reader.weread
        assert(plugin._catalog_request and plugin.progress_sync:status().pulling)
        Content.fetch_catalog=fetch_catalog
        offline=true
        cancelled_at=socket.gettime()
        reopening_page=reader:getCurrentPage()
        reader:onClose(false)
        assert(not plugin._catalog_request and not plugin.progress_sync:status().pulling,'closing did not cancel catalog refresh')
    end,function()
        if socket.gettime()-cancelled_at<1 then return false end
        assert(not require('libs/libkoreader-lfs').attributes(refresh_finished),'closed reader left the catalog worker running')
        open_from_home()
    end,function()
        if not arrived(path) or not reader.weread.progress_sync.file_resume then return false end
        local plugin=reader.weread
        local saved=assert(plugin.settings:get_book(book.bookId))
        local loaded=assert(plugin:ensureChaptersLoaded(saved,true))
        assert(loaded[1].wordCount==0,'cancelled worker rewrote the catalog')
        check_selection('1',false,origin)
        assert(reader:getCurrentPage()==reopening_page)
        install_legacy_catalog(plugin,loaded,'inline')
        receipts.background_progress_catalog_cancelled_on_close=true
        offline=false
    end,function()
        local progress=reader.weread.progress_sync
        if progress.source_state=='waiting' or progress.source_state=='preparing' or progress.source_state=='deferred' then
            return false
        end
        local fetch=progress.fetch_remote_checked
        progress.fetch_remote_checked=function(self,id,rows,_job,_current,on_complete)
            progress.fetch_remote_checked=fetch
            assert(id==book.bookId and rows[1].wordCount>0,'comparison retained an unweighted catalog')
            assert(self.file_resume and self.file_resume.reuse_local_page,'catalog refresh released the page guard')
            on_complete(nil,'fixture_progress_unavailable')
            catalog_recovered=true
        end
        assert(progress:sync_now(),'manual sync did not try to fill missing counts')
    end,function()
        if not catalog_recovered then return false end
        assert(not reader.weread.settings:get_book(book.bookId).chapters,'legacy inline catalog hid the refreshed list')
        check_selection('1',false,origin)
        assert(reader:getCurrentPage()==reopening_page)
        receipts.manual_sync_refreshed_legacy_catalog=true
        while UIManager:getTopmostVisibleWidget() and UIManager:getTopmostVisibleWidget()~=reader do
            UIManager:close(UIManager:getTopmostVisibleWidget())
        end
        show_conflicting_progress(reader.weread.progress_sync)
    end,function()
        if not choice_shown then return false end
        local dialog=assert(UIManager:getTopmostVisibleWidget())
        assert(dialog.title==tr('Reading progress sync'),'the cloud comparison did not show the native choice')
        local progress=reader.weread.progress_sync
        local attempted=false
        local apply=progress.apply_source_remote
        progress.apply_source_remote=function(...)
            attempted=true
            return apply(...)
        end
        offline=true
        dialog.ok_callback()
        progress.apply_source_remote=apply
        assert(attempted and progress.state=='error','the selected cloud jump did not report its offline failure')
        check_selection('1',false,origin)
        assert(reader:getCurrentPage()==reopening_page)
        receipts.failed_sync_jump_kept_offline_page=true
        while UIManager:getTopmostVisibleWidget() and UIManager:getTopmostVisibleWidget()~=reader do
            UIManager:close(UIManager:getTopmostVisibleWidget())
        end
        offline=false
        show_conflicting_progress(progress)
    end,function()
        if not choice_shown then return false end
        local dialog=assert(UIManager:getTopmostVisibleWidget())
        assert(dialog.title==tr('Reading progress sync'),'the cloud comparison did not show the native choice')
        check_selection('1',false,origin)
        UIManager:close(dialog)
        offline=true
        reopen_from_home()
    end,function()
        if not arrived(path) or not reader.weread.progress_sync.file_resume then return false end
        check_selection('1',false,origin)
        assert(reader:getCurrentPage()==reopening_page)
        receipts.dismissed_sync_choice_kept_offline_page=true
        offline=true
        save_counts(reader.weread,0)
        while UIManager:getTopmostVisibleWidget() and UIManager:getTopmostVisibleWidget()~=reader do
            UIManager:close(UIManager:getTopmostVisibleWidget())
        end
        reader.rolling:onGotoXPointer(origin)
        tap(1)
    end,function()
        if not arrived(full_path) then return false end
        check_selection('2',true,linked_anchor)
        reopen_from_home(2000)
    end,function()
        if not arrived(full_path) or not reader.weread.progress_sync.file_resume then return false end
        check_selection('2',true,linked_anchor)
        assert(reader:getCurrentPage()==reopening_page)
        receipts.unweighted_combined_link_history_and_reopen=true
        receipts.refreshed_catalog_kept_both_link_pages=true
    end}
    for _,step in ipairs(unweighted_steps) do steps[#steps+1]=step end
end
local failure,index,started=nil,1,os.time()
local function stop()
    UIManager:unsetRunForeverMode()
    UIManager:quit()
end
local function advance()
    if not steps[index] then stop();return end
    if os.time()-started>105 then failure='step timeout ' .. index;stop();return end
    local ok,value=xpcall(steps[index],debug.traceback)
    if not ok then failure='step ' .. index .. ': ' .. value;stop();return end
    if value~=false then index=index+1;started=os.time() end
    UIManager:scheduleIn(index==2 and .76 or 0.3,advance)
end
advance();UIManager:run();assert(not failure,failure)
assert(index>#steps,'standalone navigation stopped early')
network.isConnected=connected
Client.request=request
receipts.result='PASS';receipts.synthetic_only=true;receipts.account_data_posts=0
local file=assert(io.open(evidence .. '/chapter-links-navigation-result.json','wb'))
assert(file:write(json.encode(receipts)));file:close()
print('PASS: standalone cached, paused and downloaded chapter links, literal anchors and native history')
