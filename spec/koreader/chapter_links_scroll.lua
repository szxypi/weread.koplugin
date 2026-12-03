-- Synthetic media notes in the actual plugin/CREngine/ReaderLink runtime.
local repo, evidence = assert(arg[1]), assert(arg[2])
local home = assert(os.getenv('KO_HOME'))
local return_mode=os.getenv('WEREAD_TEST_CHAPTER_LINK_RETURN')
local imported_return=os.getenv('WEREAD_TEST_CHAPTER_LINK_IMPORTED_RETURN')=='1'
require('setupkoenv')
io.stdout:setvbuf('no')
package.path = repo .. '/?.lua;' .. package.path
G_defaults = require('luadefaults'):open()
G_defaults:saveSetting('DCREREADER_VIEW_MODE','scroll')
G_reader_settings = require('luasettings'):open(home .. '/settings.reader.lua')
for key, value in pairs({ language='zh_CN', color_rendering=false, footnote_link_in_popup=true,
    tap_to_follow_links=true, copt_font_size=24, copt_view_mode=1, extra_plugin_paths={home .. '/plugins'} }) do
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
local chapters={{chapterUid=1,chapterIdx=1,title='滚动正文',files={'Text/body.xhtml'},wordCount=2000},
    {chapterUid=2,chapterIdx=2,title='滚动图注',files={'Text/notes.xhtml'},wordCount=2000}}
local book={bookId=imported_return and 'CB_linkReturn' or '900001',title='独立章节滚动验证',
    bookVersion=not imported_return and 7 or nil,wordCount=4000,cache_dir=evidence .. '/cache'}
local body=string.rep('<p>自写正文，滚动到图注链接附近。</p>',20)
    .. '<p id="ref">原文<a href="notes.xhtml#note">查看图注</a></p>'
    .. string.rep('<p>链接之后的合成正文，保留足够滚动空间。</p>',80)
local notes=string.rep('<p>自写注释，图注前的合成文字。</p>',20)
    .. '<p id="note">合成图注 <a href="body.xhtml#ref">原文返回</a></p>'
    .. '<svg xmlns="http://www.w3.org/2000/svg" width="100" height="60"><rect width="90" height="50" fill="black"/></svg>'
    .. string.rep('<p>图注后的合成文字。</p>',80)
local settings=require('weread.lib.settings'):new()
local path,target_path
if return_mode=='reopen' then
    local copies=assert(settings:get_book(book.bookId)).cached_chapters
    path,target_path=assert(copies['1']),assert(copies['2'])
else
    path=Content.save_chapter_epub({},book,chapters[1],body,{},'',Identity.capture(book))
    target_path=Content.save_chapter_epub({},book,chapters[2],notes,{},'',Identity.capture(book))
    book.cached_chapters={['1']=path,['2']=target_path};book.chapters=chapters
    if imported_return then book._library_account_key=settings:account_state_scope() end
    settings:set('books',{[book.bookId]=book})
    assert(Content.save_catalog_cache({json_encode=function(_self,value) return json.encode(value) end},settings,book,chapters))
    settings:set('sync',{pull_on_open=false,upload_on_close=false})
    local cache=settings:get('cache');cache.auto_prefetch_next_chapter=false;cache.show_annotations=false;settings:set('cache',cache)
    settings:flush()
end
if return_mode then
    require('ui/network/manager').isConnected=function() return false end
    require('weread.lib.client').request=function() error('unexpected network access during offline return') end
end
local reader,source_point,target_point
local closed_host,closed_worker
local receipts={}
local function snapshot()
    return {pos=reader.document:getCurrentPos(),xpointer=reader.rolling.xpointer,mode=reader.view.view_mode,
        rendering_hash=reader.document:getDocumentRenderingHash(true)}
end
local function write(name,value)
    local file=assert(io.open(evidence .. '/' .. name,'wb'));assert(file:write(json.encode(value)));file:close()
end
local function arrived(file)
    reader=ReaderUI.instance
    if reader and reader.weread then reader.weread.isNetworkLinkAvailable=function() return false end end
    return reader and reader.document and reader.document.file==file and reader.weread
        and reader.weread._chapter_links and not reader.weread._chapter_link_job
end
local function scroll(pos)
    assert(reader.view.view_mode=='scroll','fixture is not in native scroll mode')
    reader.rolling:_gotoPos(pos);reader.rolling.xpointer=reader.document:getXPointer()
end
local function tap()
    local visible={}
    for _i,link in ipairs(reader.document:getPageLinks()) do
        if link.segments and #link.segments>0 then visible[#visible+1]=link end
    end
    local rect=assert(visible[1],'missing visible scroll link').segments[1]
    local gesture={pos=Geom:new{x=math.floor((rect.x0+rect.x1)/2),y=math.floor((rect.y0+rect.y1)/2)}}
    local actual=assert(reader.link:getLinkFromGes(gesture),'native scroll gesture missed link')
    reader.link:onTap(nil,gesture);return actual
end
local function update_book(update)
    local store=reader.weread.settings
    local books=store:get('books',{})
    update(assert(books[book.bookId]))
    store:set('books',books);store:flush()
end
local steps={function()
    reader=ReaderUI:new{dimen=Screen:getSize(),document=Registry:openDocument(path)}
    UIManager:show(reader)
end,function()
    assert(arrived(path));assert(reader.view.view_mode=='scroll')
    local at=reader.document:getPosFromXPointer('#_doc_fragment_0_ ref')
    scroll(at-73);source_point=snapshot();tap()
end,function()
    if not arrived(target_path) then return false end
    assert(reader.rolling.xpointer=='#_doc_fragment_0_ note')
    scroll(reader.document:getCurrentPos()+37);target_point=snapshot()
    assert(reader.link:onGoBackLink(true))
end,function()
    if not arrived(path) then return false end
    local actual=snapshot();write('scroll-back-observation.json',{expected=source_point,actual=actual})
    assert(actual.mode=='scroll' and actual.pos==source_point.pos,'scroll Back lost exact pixel viewport')
    assert(actual.xpointer==source_point.xpointer,'scroll Back lost native pointer')
    receipts.scroll_back_exact=true
    assert(reader.link:onGoForwardLink())
end,function()
    if not arrived(target_path) then return false end
    local actual=snapshot();write('scroll-forward-observation.json',{expected=target_point,actual=actual})
    assert(actual.mode=='scroll' and actual.pos==target_point.pos and actual.xpointer==target_point.xpointer,'scroll Forward lost exact viewport')
    receipts.scroll_forward_exact=true
    reader.link:onGoBackLink()
end,function()
    if not arrived(path) then return false end
    assert(reader.document:getCurrentPos()==source_point.pos)
    UIManager:forceRePaint();Screen:shot(evidence .. '/chapter-scroll-return.png')
    tap()
    local host=reader.weread
    assert(host._chapter_link_job and host._chapter_link_job.worker.job,'suspend fixture did not start actual worker')
    local worker=host._chapter_link_job.worker
    host:onSuspend()
    assert(not host._chapter_link_job and not worker.job,'suspend did not cancel actual worker')
    host:onResume()
end,function()
    assert(arrived(path) and reader.document:getCurrentPos()==source_point.pos,'resume applied an old result')
    receipts.suspend_worker_cancelled=true;receipts.resume_does_not_replay=true
    tap()
    reader.view:onSetViewMode('page')
    assert(not reader.weread._chapter_link_job,'mode change did not cancel old link')
    reader.view:onSetViewMode('scroll')
end,function()
    assert(arrived(path),'mode change opened a stale file')
    receipts.mode_change_cancellation=true
    scroll(source_point.pos);tap()
    closed_host=reader.weread;closed_worker=closed_host._chapter_link_job.worker
    reader:onClose(false);reader:showFileManager(path);reader=nil
    assert(not closed_host._chapter_link_job and not closed_worker.job,'close did not cancel worker')
end,function()
    assert(not ReaderUI.instance,'late closed result reopened reader')
    receipts.close_worker_cancelled=true;receipts.closed_result_does_not_reopen=true
    reader=ReaderUI:new{dimen=Screen:getSize(),document=Registry:openDocument(path)}
    UIManager:show(reader)
end,function()
    assert(arrived(path),'fresh reader hooks missing')
    -- An inline legacy catalog can survive opening a new ReaderUI, which
    -- rewrites the settings file even when its chapter routing is unchanged.
    local host=reader.weread
    local indexes=host.settings:get_book_indexes()
    indexes[book.bookId].chapters=chapters
    host.settings.store:saveSetting('books',indexes)
    host.settings:flush()
    assert(#host.settings:get_book(book.bookId).chapters==2)
    local client,decode=host.client,host.client.json_decode
    function client:json_decode(payload)
        local value=decode(self,payload)
        if type(value)=='table' and value.kind=='ready' and value.snapshot then
            assert(value.snapshot.kind=='inline')
            receipts.legacy_inline_catalog_checked=true
            self.json_decode=decode
        end
        return value
    end
    scroll(source_point.pos);source_point=snapshot();tap()
end,function()
    if not arrived(target_path) then return false end
    receipts.fresh_reader_navigation=true
    assert(receipts.legacy_inline_catalog_checked and reader.rolling.xpointer=='#_doc_fragment_0_ note')
    assert(not reader.weread.settings:get_book(book.bookId).chapters,'handoff did not exercise the legacy catalog migration')
    -- Persist a real per-book font change while the other chapter is open.
    local doc_settings=require('docsettings'):open(path)
    doc_settings:saveSetting('copt_font_size',40);doc_settings:flush()
    assert(reader.link:onGoBackLink(true))
end,function()
    if not arrived(path) then return false end
    local actual=snapshot()
    assert(actual.rendering_hash~=source_point.rendering_hash,'native reflow fixture did not change layout')
    assert(actual.xpointer==source_point.xpointer,'reflow lost verified native text point')
    assert(actual.pos==reader.document:getPosFromXPointer(source_point.xpointer),'reflow reused incompatible pixel position')
    assert(actual.pos~=source_point.pos,'reflow fixture did not distinguish old pixel position')
    write('scroll-reflow-observation.json',{expected_text=source_point,actual=actual})
    receipts.changed_layout_uses_text_anchor=true
    assert(not reader.weread.progress_sync.verified,'local scroll restoration granted cloud verification')
    receipts.no_cloud_verification_grant=true
    UIManager:forceRePaint();Screen:shot(evidence .. '/chapter-scroll-reflow.png')
    reader:onClose();reader=nil
end}
if return_mode=='save' then
    local tap_from_origin=steps[2]
    steps={steps[1],steps[2],function()
        if not arrived(target_path) then return false end
        assert(reader.rolling.xpointer=='#_doc_fragment_0_ note')
        if imported_return then
            local saved=assert(require('weread.lib.chapter_link_return').read(reader.weread))
            assert(saved.version==0 and saved.origin.archive_sha256 and saved.arrival.archive_sha256)
            source_point.mixed_version_refused=receipts.mixed_version_refused
        end
        write('chapter-link-return-origin.json',source_point)
        reader:onClose(false)
    end}
    if imported_return then
        local known={bookId=book.bookId,title=book.title,bookVersion=7,cache_dir=evidence..'/known-edition'}
        local known_path=assert(Content.save_chapter_epub({},known,chapters[2],notes,{},'',Identity.capture(known)))
        table.insert(steps,2,function()
            assert(arrived(path))
            update_book(function(saved) saved.cached_chapters['2']=known_path end)
            tap_from_origin()
        end)
        table.insert(steps,3,function()
            if not arrived(known_path) then return false end
            assert(not require('weread.lib.chapter_link_return').read(reader.weread),'mixed version created a saved return')
            receipts.mixed_version_refused=true
            assert(reader.link:onGoBackLink(true),'mixed versions lost ordinary in-session Back')
        end)
        table.insert(steps,4,function()
            if not arrived(path) then return false end
            update_book(function(saved) saved.cached_chapters['2']=target_path end)
        end)
    end
elseif return_mode=='reopen' then
    local saved_return=require('weread.lib.chapter_link_return')
    steps={function()
        local saved=assert(io.open(evidence .. '/chapter-link-return-origin.json','rb'))
        source_point=json.decode(saved:read('*a'));assert(saved:close())
        ReaderUI:showReader(target_path)
    end,function()
        if not arrived(target_path) then return false end
        assert(#reader.link.location_stack==0,'fresh reader unexpectedly retained native history')
        local near=reader.document:getPosFromXPointer('#_doc_fragment_0_ note')
        scroll(near-40);reader.link:addCurrentLocationToStack()
        local local_xpointer=reader.rolling.xpointer
        scroll(near+120);assert(reader.link:onGoBackLink(true))
        assert(arrived(target_path) and reader.rolling.xpointer==local_xpointer,'native Back lost priority')
        local reader_settings=reader.weread.settings
        local epoch=reader_settings:get('auth_epoch',0)
        reader_settings:set('auth_epoch',epoch+1);reader_settings:flush()
        reader.link:onGoBackLink(true)
        assert(arrived(target_path),'the old account authorization opened the saved return')
        reader_settings:set('auth_epoch',epoch);reader_settings:flush()
    end}
    local function reject_import(name,modify)
        local undo,before
        steps[#steps+1]=function()
            if not arrived(target_path) then return false end
            before=snapshot()
            undo=modify(assert(saved_return.read(reader.weread)))
            assert(reader.link:onGoBackLink(true),'offline Back guard was not exercised')
        end
        steps[#steps+1]=function()
            if not arrived(target_path) then return false end
            local after=snapshot()
            assert(after.xpointer==before.xpointer and after.pos==before.pos and saved_return.read(reader.weread),name)
            undo();receipts[name]=true
        end
    end
    if imported_return then
        reject_import('new_edition_refused',function()
            update_book(function(saved) saved.bookVersion=7 end)
            return function() update_book(function(saved) saved.bookVersion=nil end) end
        end)
        reject_import('foreign_cache_refused',function()
            local owner=reader.weread.settings:account_state_scope()
            update_book(function(saved) saved._library_account_key='test-other-account' end)
            return function() update_book(function(saved) saved._library_account_key=owner end) end
        end)
        reject_import('ambiguous_mapping_refused',function()
            update_book(function(saved) saved.cached_chapters['3']=path end)
            return function() update_book(function(saved) saved.cached_chapters['3']=nil end) end
        end)
        reject_import('changed_catalog_refused',function()
            local host=reader.weread
            local changed={chapters[1],{chapterUid=2,chapterIdx=2,title='滚动图注',files={'Text/different.xhtml'},wordCount=2000}}
            assert(Content.save_catalog_cache(host.client,host.settings,book,changed))
            return function() assert(Content.save_catalog_cache(host.client,host.settings,book,chapters)) end
        end)
        reject_import('changed_archive_refused',function(saved)
            local lfs=require('libs/libkoreader-lfs')
            local info=assert(lfs.attributes(path))
            local file=assert(io.open(path,'rb'))
            local bytes=assert(file:read('*a'));assert(file:close())
            -- Change only a ZIP directory attribute. The original XPath,
            -- rendered bytes, text digest, inode, size and mtime all match.
            local offset=assert(bytes:find('PK\1\2',1,true))+38
            local value=bytes:sub(offset,offset)
            local function write_byte(byte)
                local output=assert(io.open(path,'r+b'))
                assert(output:seek('set',offset-1));assert(output:write(byte));assert(output:close())
                assert(lfs.touch(path,info.access,info.modification))
                assert(require('weread.ui.cached_chapter_open').matches_opened_file(path,saved.origin.stamp))
            end
            write_byte(string.char((value:byte()+1)%256))
            local source=assert(require('weread.lib.chapter_link_worker').read(path,book.bookId,'1',saved.origin.file_id,nil,0))
            assert(source.sha256==saved.origin.sha256)
            return function() write_byte(value) end
        end)
    end
    local finish={function()
        assert(os.rename(path,path..'.unavailable'))
        assert(reader.link:onGoBackLink(true),'missing origin was not checked')
    end,function()
        if not arrived(target_path) then return false end
        local source=assert(io.open(path..'.unavailable','rb'))
        local copy=assert(io.open(path,'wb'));assert(copy:write(source:read('*a')))
        assert(source:close());assert(copy:close())
        assert(reader.link:onGoBackLink(true),'replacement origin was not checked')
    end,function()
        if not arrived(target_path) then return false end
        assert(os.rename(path..'.unavailable',path))
        assert(reader.link:onGoBackLink(true),'fresh process lost the verified cross-file return')
    end,function()
        if not arrived(path) then return false end
        local actual=snapshot();assert(actual.mode=='scroll' and actual.pos==source_point.pos
            and actual.xpointer==source_point.xpointer,'fresh process lost the original text or pixel')
        assert(not reader.weread.progress_sync.verified,'restoring offline Back granted cloud verification')
        assert(not saved_return.read(reader.weread),'successful Back left an old return behind')
        receipts.result,receipts.fresh_process,receipts.exact_pixels='PASS',true,true
        receipts.native_history_priority,receipts.invalidated_auth_refused=true,true
        receipts.missing_and_replaced_origin_refused,receipts.consumed,receipts.offline_requests=true,true,0
        receipts.mixed_version_refused=source_point.mixed_version_refused
        write('chapter-link-return-result.json',receipts)
        reader:onClose(false)
    end}
    for _,step in ipairs(finish) do steps[#steps+1]=step end
end
local failure,index,started=nil,1,os.time()
local function advance()
    if not steps[index] then UIManager:quit();return end
    if os.time()-started>75 then failure='step timeout ' .. index;UIManager:quit();return end
    local ok,value=xpcall(steps[index],debug.traceback)
    if not ok then failure='step ' .. index .. ': ' .. value;UIManager:quit();return end
    if value~=false then index=index+1;started=os.time() end
    UIManager:scheduleIn(index==2 and 2 or 0.3,advance)
end
advance();UIManager:run();assert(not failure,failure)
assert(index>#steps,'scroll fixture stopped early')
if return_mode then return end
receipts.result='PASS';receipts.synthetic_only=true;receipts.real_account_requests=0
write('chapter-scroll-result.json',receipts)
print('PASS: standalone scroll exact Back/Forward')
