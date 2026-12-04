-- Actual ReaderUI export, local round trip and fresh file-manager entry.
local function run()
    require('setupkoenv')
    assert(dofile(assert(arg[0]:match('^(.*)/'))..'/offline_network_guard.lua')())
    local home=assert(os.getenv('KO_HOME'))
    package.path=home..'/plugins/weread.koplugin/?.lua;'..package.path
    G_defaults=require('luadefaults'):open()
    G_reader_settings=require('luasettings'):open(home..'/settings.reader.lua')
    if os.getenv('WEREAD_NOTE_HASH_METADATA')=='1' then
        G_reader_settings:saveSetting('document_metadata_folder','hash')
    end
    if arg[1]=='managed' or arg[1]=='managed_reopen' then
        G_defaults:saveSetting('DCREREADER_VIEW_MODE','scroll')
        G_reader_settings:saveSetting('copt_view_mode',1)
    end
    G_reader_settings:saveSetting('language','zh_CN')
    require('gettext').changeLang('zh_CN')
    G_reader_settings:saveSetting('extra_plugin_paths',{home..'/plugins'})
    local Device=require('device');require('document/canvascontext'):init(Device)
    local Common=require('weread.ui.common')
    local UI=require('ui/uimanager')
    local Reader=require('apps/reader/readerui')
    local lfs=require('libs/libkoreader-lfs')
    local socket=require('socket')
    local json=require('json')
    local tr=require('weread.lib.plugin_util').tr
    local function offline() return false end
    Common.isNetworkOnline,Common.isNetworkConnected=offline,offline
    local network=require('ui/network/manager')
    network.isConnected,network.isOnline=offline,offline
    local Client=require('weread.lib.client')
    function Client:request()
        local f=assert(io.open(home..'/unexpected-request','a'));f:close()
        error('the export return flow requested the network')
    end
    local Loader=require('pluginloader');Loader.enabled_plugins,Loader.disabled_plugins,Loader.loaded_plugins={},{},{}
    for _,entry in ipairs(Loader:_discover()) do if entry.name=='weread' then Loader:_load{entry} end end
    assert(#Loader.enabled_plugins==1)

    local function pause(ready)
        local deadline=socket.gettime()+15
        while not ready() do
            assert(socket.gettime()<deadline,'native UI wait expired')
            UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
        end
    end
    local function reader_at(path)
        pause(function()
            local reader=Reader.instance
            return reader and reader.document.file==path and reader.weread and not reader.postReaderReadyCallback
        end)
        return Reader.instance
    end
    local function write(path,data)
        local file=assert(io.open(path,'wb'));assert(file:write(data));assert(file:close())
    end
    local function read(path)
        local file=assert(io.open(path,'rb'));local data=assert(file:read('*a'));assert(file:close());return data
    end
    local function action(plugin,name)
        for _,item in ipairs(plugin:getMainMenuItems()) do
            if item.text==tr(name) then return item.callback end
        end
    end
    local function unavailable(callback)
        local reader=Reader.instance
        callback()
        local popup=UI:getTopmostVisibleWidget()
        assert(reader==Reader.instance and popup.text==tr('The original reading position is unavailable or has changed.'))
        UI:close(popup)
    end
    local function open_from_inventory(plugin,path,query)
        local name=path:match('([^/]+)$')
        assert(action(plugin,'Exported notes'))()
        pause(function() return plugin._discovery_menu end)
        local menu=plugin._discovery_menu
        if query then
            menu:onLeftButtonTap()
            local input=assert(menu._shelf_popup)
            input:setInputText(query)
            input.buttons[2][1].callback()
            pause(function() return not plugin._cached_chapter_open end)
        end
        for _,item in ipairs(menu.item_table) do
            if item.text==name then
                menu:onMenuSelect(item)
                local opened=reader_at(path)
                if query then
                    local hit=assert(opened.document:findAllText(query,false,0,1,false,0))[1]
                    pause(function() return opened.rolling.xpointer==hit.start end)
                end
                return opened
            end
        end
        error('expected export is missing from the inventory')
    end
    local function export_and_open(reader)
        local host=reader.weread
        local pointer=assert(reader.rolling.xpointer)
        local old_annotations=reader.annotation.annotations
        reader.annotation.annotations={{drawer='lighten',text='离线导出笔记原句',note='合成附注',
            page=pointer,pos0=pointer,pos1=pointer}}
        assert(require('weread.ui.notes_export').start(host,'txt'))
        reader.annotation.annotations=old_annotations
        local path=assert(host.notes_export_job).output.path
        pause(function() return host._notes_export_completion end)
        local popup=host._notes_export_completion
        assert(popup.ok_callback)()
        return reader_at(path),path
    end

    local supplied=lfs.attributes(home..'/reading.epub','mode')=='file'
    local source=home..(supplied and '/reading.epub' or '/reading.txt')
    local marker=home..'/export-path'
    local return_name='Return to original reading page'
    if arg[1]=='reopen' then
        local receipt=json.decode(read(marker))
        local other=receipt.path:gsub('%-%d+%.txt$','-9999.txt')
        assert(other~=receipt.path)
        write(other,read(receipt.path))
        Reader:showReader(other)
        local reader=reader_at(other)
        assert(not action(reader.weread,return_name),'an unrelated export inherited the return action')
        reader:onClose()
        Reader:showReader(receipt.path)
        reader=reader_at(receipt.path)
        assert(action(reader.weread,return_name),'restarting lost the export’s original reading page')()
        local popup=UI:getTopmostVisibleWidget()
        assert(not popup or popup.text~=tr('The original reading position is unavailable or has changed.'),
            'normal KOReader history update invalidated the saved origin')
        reader=reader_at(source)
        assert(reader:getCurrentPage()==receipt.page and reader.rolling.xpointer==receipt.pointer
            and reader.bookmark:isPageBookmarked(),'restart returned to the wrong original page or lost its bookmark')
        reader:onClose()
        local metadata=assert(lfs.attributes(receipt.path))
        assert(os.rename(receipt.path,receipt.path..'.original'))
        write(receipt.path,read(receipt.path..'.original'))
        assert(lfs.touch(receipt.path,metadata.access,metadata.modification))
        Reader:showReader(receipt.path)
        reader=reader_at(receipt.path)
        assert(not action(reader.weread,return_name),'a replacement export inherited the original return action')
        reader:onClose()
        assert(os.remove(receipt.path) and os.rename(receipt.path..'.original',receipt.path))
        print('PASS: a new process returned from the exact note export to its original page and bookmark; unrelated and replaced exports were refused')
    elseif arg[1]=='managed' then
        local settings=require('weread.lib.settings'):new()
        settings:set('account',{user_vid='900015',name='Synthetic',login_method='qr'})
        settings:set('sync',{pull_on_open=true,upload_on_close=true})
        local book={bookId='900033',title='Cached book for local return',bookVersion=4,cache_dir=settings.cache_dir..'/900033'}
        local chapter={chapterUid=1,chapterIdx=1,title='First chapter',wordCount=1500}
        local body=string.rep('<p>Beginning text in the local chapter.</p>',60)
            .. '<p id="section">The precise viewport survives the export.</p>'
            .. string.rep('<p>The case leaves ample scrolling space after the anchor.</p>',95)
        local path=assert(require('weread.lib.content').save_chapter_epub(settings,book,chapter,body,{},'',
            require('weread.lib.book_file_identity').capture(book)))
        book.cached_chapters={['1']=path};book.chapters={chapter}
        settings:set('books',{[book.bookId]=book})
        settings:flush()
        Reader:showReader(path)
        local reader=reader_at(path)
        assert(tostring(reader.weread:detectWeReadBook())==book.bookId,'managed source was not detected')
        assert(reader.view.view_mode=='scroll')
        local expected=reader.document:getPosFromXPointer('#_doc_fragment_0_ section')-73
        assert(expected>0)
        reader.rolling:_gotoPos(expected)
        reader.rolling.xpointer=reader.document:getXPointer()
        local pointer=reader.rolling.xpointer
        local noted,export_path=export_and_open(reader)
        local back=assert(action(noted.weread,return_name))
        back()
        reader=reader_at(path)
        assert(reader.view.view_mode=='scroll' and reader.document:getCurrentPos()==expected
            and reader.rolling.xpointer==pointer,'export return lost the managed chapter scroll offset')
        assert(require('weread.lib.local_export').in_local_resume(reader.weread))
        noted=open_from_inventory(reader.weread,export_path,'离线导出笔记原句')
        write(home..'/managed-return',json.encode{path=path,export_path=export_path,pos=expected,pointer=pointer})
        noted:onClose()
        print('PASS: managed EPUB restored exact scroll geometry')
    elseif arg[1]=='managed_reopen' then
        local saved=json.decode(read(home..'/managed-return'))
        Reader:showReader(saved.export_path)
        local noted=reader_at(saved.export_path)
        local back=assert(action(noted.weread,return_name),'the managed reading position did not survive restart')
        back()
        local reader=reader_at(saved.path)
        assert(reader.view.view_mode=='scroll' and reader.document:getCurrentPos()==saved.pos
            and reader.rolling.xpointer==saved.pointer,'restarting lost the managed chapter scroll position')
        noted=open_from_inventory(reader.weread,saved.export_path)
        back=assert(action(noted.weread,return_name))
        noted.weread.settings:set('auth_epoch',1);noted.weread.settings:flush()
        assert(not action(noted.weread,return_name),'a stale account kept a return menu entry')
        back()
        assert(Reader.instance==noted,'a stale account could still return')
        noted:onClose()
        print('PASS: restarted managed EPUB restored exact scroll geometry and rejected an obsolete account scope')
    else
        local content
        if not supplied then
            local lines={}
            for i=1,2400 do lines[i]=('Page marker %04d from the original book.\n\n'):format(i) end
            content=table.concat(lines)
            write(source,content)
        end
        Reader:showReader(source)
        local reader=reader_at(source)
        local host=reader.weread
        assert(not action(host,return_name),'the original reader has an export return action')
        reader.rolling:onGotoPage(5)
        assert(reader:getCurrentPage()>1)
        local saved_page=reader:getCurrentPage()
        local pointer=assert(reader.rolling.xpointer)
        reader.bookmark:onToggleBookmark()
        local export_reader,path=export_and_open(reader)
        host=export_reader.weread
        local back=assert(action(host,return_name),'the exported reader has no original reading action')
        local first_open_stamp
        if supplied then
            first_open_stamp=assert(lfs.attributes(source,'change'))
            pause(function() return os.time()>first_open_stamp end)
        end
        back()
        reader=reader_at(source)
        assert(reader:getCurrentPage()==saved_page and reader.rolling.xpointer==pointer,
            'the original page and text anchor did not survive the handoff')
        assert(reader.bookmark:isPageBookmarked(),'the original reader bookmark was lost')
        assert(require('weread.lib.local_export').in_local_resume(reader.weread),'the original is not in a local reading session')
        back()
        assert(Reader.instance==reader,'an old return callback affected the new reader')

        if supplied then
            assert(lfs.attributes(source,'change')>first_open_stamp,
                'opening the original did not exercise the later native history timestamp')
            reader:onClose()
            write(marker,json.encode{path=path,page=saved_page,pointer=pointer})
            assert(not lfs.attributes(home..'/unexpected-request'),'the supplied EPUB return flow used the network')
            print('PASS: supplied EPUB reopened at its original page and text anchor with bookmark and no requests')
            return
        end

        host=reader.weread
        export_reader=open_from_inventory(host,path)
        host=export_reader.weread
        back=assert(action(host,return_name),'the reader inventory has no original reading action')

        local notes=read(path)
        local modified=assert(lfs.attributes(path,'modification'))
        assert(os.rename(path,path..'.backup'))
        write(path,notes);assert(lfs.touch(path,modified,modified))
        unavailable(back)
        assert(os.remove(path) and os.rename(path..'.backup',path))
        export_reader:onClose()
        Reader:showReader(source)
        reader=reader_at(source)
        host=reader.weread
        export_reader=open_from_inventory(host,path)
        host=export_reader.weread
        back=assert(action(host,return_name))
        modified=assert(lfs.attributes(source,'modification'))
        assert(os.rename(source,source..'.backup'))
        write(source,content);assert(lfs.touch(source,modified,modified))
        unavailable(back)
        assert(os.remove(source) and os.rename(source..'.backup',source))
        export_reader:onClose()
        Reader:showReader(source)
        reader=reader_at(source)
        assert(reader:getCurrentPage()==saved_page and reader.rolling.xpointer==pointer)
        if os.getenv('WEREAD_NOTE_HASH_METADATA')=='1' then
            for index=1,3 do
                local alias=path:gsub('%-%d+%.txt$','-'..(1000+index)..'.txt')
                write(alias,notes)
                local noted=open_from_inventory(reader.weread,alias)
                assert(action(noted.weread,return_name))()
                reader=reader_at(source)
            end
            local noted=open_from_inventory(reader.weread,path)
            assert(action(noted.weread,return_name))()
            reader=reader_at(source)
            noted=open_from_inventory(reader.weread,path)
            assert(#noted.doc_settings:readSetting('weread_note_origins')==4,
                'refreshing the same export evicted another origin in the shared sidecar')
            assert(action(noted.weread,return_name))()
            reader=reader_at(source)
        end
        open_from_inventory(reader.weread,path):onClose()
        write(marker,json.encode{path=path,page=saved_page,pointer=pointer})
        print('PASS: export completion returned exactly; replaced files and stale actions were refused, with zero network requests')
    end
    assert(not lfs.attributes(home..'/unexpected-request'),'the export return flow used the network')
end

local ok,reason=xpcall(run,debug.traceback)
if not ok then print(reason);os.exit(1) end
