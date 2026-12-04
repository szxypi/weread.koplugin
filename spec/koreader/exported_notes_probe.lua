-- Use real plugin menus and ReaderUI in two isolated, disconnected processes.
local function run()
    require('setupkoenv')
    assert(dofile(assert(arg[0]:match('^(.*)/'))..'/offline_network_guard.lua')())
    local home=assert(os.getenv('KO_HOME'))
    package.path=home..'/plugins/weread.koplugin/?.lua;'..package.path
    G_defaults=require('luadefaults'):open()
    G_reader_settings=require('luasettings'):open(home..'/settings.reader.lua')
    G_reader_settings:saveSetting('language','zh_CN')
    require('gettext').changeLang('zh_CN')
    G_reader_settings:saveSetting('extra_plugin_paths',{home..'/plugins'})
    local Device=require('device');require('document/canvascontext'):init(Device)
    local Common=require('weread.ui.common')
    local Client=require('weread.lib.client')
    local UI=require('ui/uimanager')
    local lfs=require('libs/libkoreader-lfs')
    local socket=require('socket')
    local tr=require('weread.lib.plugin_util').tr
    local function offline() return false end
    Common.isNetworkOnline,Common.isNetworkConnected=offline,offline
    local network=require('ui/network/manager')
    network.isConnected,network.isOnline=offline,offline
    function Client:request()
        local f=assert(io.open(home..'/unexpected-request','a'));f:close()
        error('the exported notes flow requested the network')
    end
    local Loader=require('pluginloader');Loader.enabled_plugins,Loader.disabled_plugins,Loader.loaded_plugins={},{},{}
    for _,entry in ipairs(Loader:_discover()) do if entry.name=='weread' then Loader:_load{entry} end end
    assert(#Loader.enabled_plugins==1)
    local Reader=require('apps/reader/readerui')
    local function wait(ready)
        local deadline=socket.gettime()+15
        while not ready() do
            assert(socket.gettime()<deadline,'native UI wait expired')
            UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
        end
    end
    local function write(path,data)
        local f=assert(io.open(path,'wb'));assert(f:write(data));assert(f:close())
    end
    local function menu_entry(host)
        for _,entry in ipairs(host:getMainMenuItems()) do
            if entry.text==tr('Exported notes') then return entry end
        end
        error('plugin has no Exported notes entry')
    end
    local Notes=require('weread.lib.notes_export')
    local source=home..'/ordinary.txt'
    if arg[1]=='export' then
        write(source,string.rep('Synthetic local book paragraph.\n\n',80))
        Reader:showReader(source)
        wait(function() return Reader.instance and Reader.instance.weread and not Reader.instance.postReaderReadyCallback end)
        local reader=Reader.instance
        local host=reader.weread
        local Export=require('weread.ui.notes_export')
        local originals,props=reader.annotation.annotations,reader.doc_props
        local function export(format)
            local pointer=assert(reader.document:getXPointer())
            reader.annotation.annotations={{drawer='lighten',text='合成笔记重启查找原句',note='合成附注文字',
                page=pointer,pos0=pointer,pos1=pointer}}
            reader.doc_props={title='合成本机导出',authors='合成作者'}
            assert(Export.start(host,format))
            reader.annotation.annotations,reader.doc_props=originals,props
            local path=assert(host.notes_export_job).output.path
            wait(function() return not host.notes_export_job end)
            assert(lfs.attributes(path,'size')>0)
            UI:close(assert(UI:getTopmostVisibleWidget()))
            return path
        end
        export('markdown');export('json')
        local txt=export('txt')
        assert(not host._notes_export_completion,'the export dialog is still open')
        local dir=Notes.directory(host.settings)
        local Cloud=require('weread.lib.cloud_notes_export')
        local Output=require('weread.lib.notes_export_file')
        local exported=assert(Output.create(dir,'合成云端导出','txt'))
        local marks=host.client:json_decode([[{"schema":1,"book_id":"41","fetched_at":1000,"updated":[{"bookmarkId":"fixture","type":1,"markText":"云端笔记离线导出原句"}]}]])
        local values={book_id='41',book={title='合成云端导出'},marks=marks}
        local result=Cloud.write(values,'txt',host.client,function(value) return exported:write(value) end)
        assert(exported:sync() and exported:accept(result.bytes))
        local foreign=home..'/outside-notes.txt'
        write(foreign,'External text')
        assert(lfs.link(foreign,dir..'/Link-20261201-010203-1.txt',true))
        assert(lfs.link(foreign,dir..'/Hardlink-20261201-010203-1.txt'))
        assert(lfs.mkdir(dir..'/Directory-20261201-010203-1.txt'))
        write(dir..'/Random.txt','unrelated text')
        write(dir..'/Partial-20261201-010203-1.txt.part','not published')
        assert(lfs.touch(txt,100,200))
        menu_entry(host)
        reader:onClose()
        print('PASS: exported three formats, closed completion dialogs, and saved a cloud TXT')
    else
        local FM=require('apps/filemanager/filemanager');FM:showFiles(home)
        local host=assert(FM.instance.weread)
        local dir=Notes.directory(host.settings)
        assert(not host.settings:get_auth_scope(),'the profile unexpectedly has authorization')
        local function list(plugin)
            menu_entry(plugin).callback()
            wait(function() return plugin._discovery_menu end)
            return plugin._discovery_menu
        end
        local menu=list(host)
        assert(#menu.item_table==4 and menu.title==tr('Exported notes'),'export inventory differs from safe eligible files')
        local txt,md,json,cloud
        for _,item in ipairs(menu.item_table) do
            if item.text:match('^合成云端导出') then cloud=item
            elseif item.format=='txt' then txt=item
            elseif item.format=='md' then md=item
            elseif item.format=='json' then json=item end
        end
        assert(txt and md and json and cloud and txt.index==4,'file names, formats, or newest-first order were lost')
        menu:onMenuSelect(json)
        local info=UI:getTopmostVisibleWidget()
        assert(info.text:find(dir..'/'..json.text,1,true),'the existing JSON export path was not shown')
        UI:close(info)

        local function unavailable(item)
            menu:onMenuSelect(item)
            local notice=UI:getTopmostVisibleWidget()
            assert(not Reader.instance and notice.text==tr('The exported notes file is unavailable or has changed.'))
            UI:close(notice)
        end
        assert(os.rename(dir,dir..'-other'))
        assert(lfs.link(dir..'-other',dir,true))
        unavailable(txt)
        assert(os.remove(dir) and os.rename(dir..'-other',dir))
        local path=dir..'/'..txt.text
        local file=assert(io.open(path,'rb'));local raw=assert(file:read('*a'));file:close()
        local modified=assert(lfs.attributes(path,'modification'))
        assert(os.rename(path,path..'.bak'))
        write(path,raw);assert(lfs.touch(path,modified,modified))
        unavailable(txt)
        assert(os.remove(path) and os.rename(path..'.bak',path))
        UI:close(menu);menu:onMenuSelect(txt)
        assert(not Reader.instance,'a closed inventory opened a file')

        menu=list(host)
        menu:onLeftButtonTap()
        local manager_input=assert(menu._shelf_popup)
        manager_input:setInputText('合成笔记重启查找原句')
        manager_input.buttons[2][1].callback()
        wait(function() return not host._cached_chapter_open end)
        for _,row in ipairs(menu.item_table) do
            if row.text==txt.text then menu:onMenuSelect(row);break end
        end
        wait(function() return Reader.instance and Reader.instance.document.file==path end)
        local reader=Reader.instance
        wait(function() return reader.weread and not reader.postReaderReadyCallback end)
        local matches=reader.document:findAllText('合成笔记重启查找原句',false,3,20,false,0)
        assert(type(matches)=='table' and #matches==1,'KOReader did not render and search the exported text')
        wait(function() return reader.rolling.xpointer==matches[1].start end)
        assert(require('weread.lib.local_export').kind(reader.weread.settings,path)=='notes')
        menu=list(reader.weread)
        menu:onMenuSelect(menu.item_table[md.index])
        local md_path=dir..'/'..md.text
        wait(function() return Reader.instance and Reader.instance.document.file==md_path end)
        reader=Reader.instance
        wait(function() return reader.weread and not reader.postReaderReadyCallback end)
        matches=reader.document:findAllText('合成附注文字',false,3,20,false,0)
        assert(type(matches)=='table' and #matches==1,'Markdown did not render')
        menu=list(reader.weread)
        menu:onMenuSelect(menu.item_table[cloud.index])
        local cloud_path=dir..'/'..cloud.text
        wait(function() return Reader.instance and Reader.instance.document.file==cloud_path end)
        reader=Reader.instance
        wait(function() return reader.weread and not reader.postReaderReadyCallback end)
        matches=reader.document:findAllText('云端笔记离线导出原句',false,3,20,false,0)
        assert(type(matches)=='table' and #matches==1,'saved cloud TXT export did not reopen')
        local older='旧归档 Ｃｈａｐｔｅｒ-20200101-010203-1.txt'
        local older_path=dir..'/'..older
        local padding=string.rep('Printable text long before the matching passage.\n\n',180)
        local older_text=padding..'Private body search marker.\n\n'..padding
        write(older_path,older_text)
        assert(lfs.touch(older_path,50,50))
        for i=1,129 do write(dir..'/Many-20261201-010203-'..i..'.txt','Bounded inventory export.\n') end
        menu=list(reader.weread)
        assert(#menu.item_table==128 and menu.subtitle==tr('Showing a limited number of exports.'))
        assert(menu.title_bar_left_icon=='appbar.search','exported notes inventory has no search entry')
        for _,item in ipairs(menu.item_table) do assert(item.text~=older) end
        local plugin=reader.weread
        local function input()
            menu:onLeftButtonTap()
            local dialog=assert(menu._shelf_popup)
            assert(dialog.title==tr('Find exported notes'))
            return dialog
        end
        local function submit(value)
            local dialog=input()
            dialog:setInputText(value)
            dialog.buttons[1][2].callback()
        end
        local focus=menu.perpage+2
        menu.itemnumber=focus;menu:switchItemTable(nil,nil,focus);menu.itemnumber=nil
        local page=menu.page
        local rows=menu.item_table
        local cancel=input()
        cancel.buttons[1][3].callback()
        assert(not menu._shelf_popup and menu.item_table==rows and menu.page==page and menu:getFocusItem().idx==focus)

        local Worker=require('weread.lib.memory_worker')
        local start=Worker.start
        Worker.start=function(self,task,...)
            return start(self,function(...) socket.sleep(1);return task(...) end,...)
        end
        submit('CHAPTER　旧归档')
        Worker.start=start
        wait(function() return plugin.busy_message~=nil end)
        plugin.busy_message:onTapClose()
        assert(not plugin._cached_chapter_open and menu.item_table==rows
            and menu.page==page and menu:getFocusItem().idx==focus)

        submit('CHAPTER　旧归档')
        assert(plugin._cached_chapter_open)
        local account=plugin.library_db.accountKey
        plugin.library_db.accountKey=function() return 'different-profile' end
        wait(function() return not plugin._cached_chapter_open end)
        plugin.library_db.accountKey=account
        assert(menu.item_table==rows and menu.page==page and menu:getFocusItem().idx==focus,
            'results from a stale account replaced the inventory')

        submit('Private body search marker')
        wait(function() return not plugin._cached_chapter_open end)
        assert(#menu.item_table==1 and menu.item_table[1].text==tr('No matching exported notes.')
            and menu.item_table[1].select_enabled==false)
        submit('CHAPTER　旧归档')
        wait(function() return not plugin._cached_chapter_open end)
        local found=assert(menu.item_table[1])
        assert(#menu.item_table==1 and found.text==older and found.format=='txt','older export was missed by filename search')

        assert(os.rename(older_path,older_path..'.bak'))
        write(older_path,older_text);assert(lfs.touch(older_path,50,50))
        menu:onMenuSelect(found)
        local notice=UI:getTopmostVisibleWidget()
        assert(Reader.instance==reader and notice.text==tr('The exported notes file is unavailable or has changed.'))
        UI:close(notice)
        assert(os.remove(older_path) and os.rename(older_path..'.bak',older_path))
        input().buttons[1][1].callback()
        wait(function() return not plugin._cached_chapter_open end)
        assert(#menu.item_table==128 and menu.page==page and menu:getFocusItem().idx==focus
            and menu.subtitle==tr('Showing a limited number of exports.'))
        menu:onMenuSelect(found)
        assert(Reader.instance==reader,'a stale search row opened a file after clearing the query')

        local markdown='A-20261201-010203-1.md'
        write(dir..'/'..markdown,'# Synthetic note\n\n'..padding
            ..'> 宽字 ＯＦＦＬＩＮＥ\n> 字面\\(括号\\) &amp; text\n\n'
            ..'[Visible link](https://example.invalid/target-hidden-by-renderer)\n\n'..padding)
        write(dir..'/Big-20261201-010203-1.txt',string.rep('X',2*1024*1024+1)..'Private body search marker')
        write(dir..'/Invalid-20261201-010203-1.txt','Private body search marker \255')
        write(dir..'/Not-a-text-export-20261201-010203-1.json','Private body search marker')
        local function body(value)
            local dialog=input()
            dialog:setInputText(value)
            local button=assert(dialog.buttons[2] and dialog.buttons[2][1],'the native inventory has no note text search')
            assert(button.text==tr('Search note text'))
            button.callback()
        end
        local function wait_search()
            wait(function() return not plugin._cached_chapter_open end)
        end
        local function get_row(value)
            for _,item in ipairs(menu.item_table) do if item.text==value then return item end end
        end
        local function choose(item)
            menu.itemnumber=item.index;menu:switchItemTable(nil,nil,item.index);menu.itemnumber=nil
            menu:onMenuSelect(item)
        end
        local function verify_skipped()
            local template=require('weread.lib.plugin_util').T
            assert(get_row(template(tr('Notes searched: %1. Files skipped: %2.'),19,5)),
                'large, invalid or non-regular exports were not counted as skipped')
        end
        local before_body=menu.item_table
        local before_body_name=before_body[focus].text
        Worker.start=function(self,task,...)
            return start(self,function(...) socket.sleep(1);return task(...) end,...)
        end
        body('Private body search marker')
        Worker.start=start
        wait(function() return plugin.busy_message~=nil end)
        plugin.busy_message:onTapClose()
        assert(not plugin._cached_chapter_open and menu.item_table==before_body and menu.page==page
            and menu:getFocusItem().idx==focus)

        body('Private body search marker')
        plugin.library_db.accountKey=function() return 'different-profile' end
        wait_search()
        plugin.library_db.accountKey=account
        assert(menu.item_table==before_body and menu.page==page and menu:getFocusItem().idx==focus,
            'a stale account returned note text search results')

        body('宽字　offline　字面(括号)　&')
        wait_search()
        assert(get_row(markdown),'Markdown literal punctuation or full-width case folding did not match')
        verify_skipped()
        assert(not get_row(older))
        local markdown_results=menu.item_table
        local back=input()
        back.buttons[1][3].callback()
        assert(menu.item_table==markdown_results,'cancel discarded active text results')

        body('Private body search marker')
        wait_search()
        verify_skipped()
        assert(get_row(tr('No matching note text in this batch.')) and not get_row(older))
        local continuation=assert(get_row(tr('Continue searching note text')))
        local added=dir..'/B-20261201-010203-1.txt'
        write(added,'A new export invalidates the continuation.')
        choose(continuation)
        wait_search()
        notice=UI:getTopmostVisibleWidget()
        assert(notice.text==tr('The exported notes list changed. Start the text search again.'))
        UI:close(notice)
        assert(os.remove(added))

        local batches=1
        while not get_row(older) do
            local next_batch=assert(get_row(tr('Continue searching note text')),'text search stopped before the old export')
            choose(next_batch)
            wait_search()
            batches=batches+1
            assert(batches<=8,'text search did not advance')
        end
        assert(batches>2 and not get_row('Not-a-text-export-20261201-010203-1.json'))
        local match=assert(get_row(older))
        assert(os.rename(older_path,older_path..'.bak'))
        write(older_path,older_text);assert(lfs.touch(older_path,50,50))
        choose(match)
        notice=UI:getTopmostVisibleWidget()
        assert(Reader.instance==reader and notice.text==tr('The exported notes file is unavailable or has changed.'))
        UI:close(notice)
        assert(os.remove(older_path) and os.rename(older_path..'.bak',older_path))
        choose(assert(get_row(tr('Previous results'))))
        wait_search()
        assert(not get_row(older))
        choose(assert(get_row(tr('Continue searching note text'))))
        wait_search()
        assert(get_row(older) and match~=get_row(older))
        input().buttons[1][1].callback()
        wait_search()
        assert(#menu.item_table==128 and menu:getFocusItem().entry.text==before_body_name,
            'clearing text search lost the original export after files were added')
        menu:onMenuSelect(match)
        assert(Reader.instance==reader,'a stale text match opened a file after clearing the query')

        local first_budget='Budget-20261201-010203-1.txt'
        local second_budget='Budget-20261201-010203-2.txt'
        local marker='Only in the second large readable export.'
        write(dir..'/'..first_budget,string.rep('A',2*1024*1024))
        write(dir..'/'..second_budget,string.rep('B',2*1024*1024-#marker)..marker)
        body(marker)
        wait_search()
        assert(get_row(tr('No matching note text in this batch.')) and not get_row(second_budget),
            'the text scan exceeded its per-batch byte limit')
        choose(assert(get_row(tr('Continue searching note text'))))
        wait_search()
        assert(get_row(second_budget),'the text scan lost a file deferred by the byte limit')
        assert(os.remove(dir..'/'..first_budget) and os.remove(dir..'/'..second_budget))

        submit('CHAPTER　旧归档')
        wait(function() return not plugin._cached_chapter_open end)
        menu:onMenuSelect(menu.item_table[1])
        wait(function() return Reader.instance and Reader.instance.document.file==older_path end)
        reader=Reader.instance
        wait(function() return reader.weread and not reader.postReaderReadyCallback end)
        local function match_page(passage)
            local hit=assert(reader.document:findAllText(passage,false,0,1,false,0))[1]
            local number=assert(reader.document:getPageFromXPointer(hit.start))
            assert(number>3,'the synthetic marker must be beyond the opening pages')
            return number
        end
        assert(match_page('Private body search marker')~=reader:getCurrentPage(),'filename search moved to a body match')
        plugin=reader.weread
        menu=list(plugin)
        body('private BODY search MARKER')
        wait_search()
        while not get_row(older) do
            choose(assert(get_row(tr('Continue searching note text'))));wait_search()
        end
        local previous=reader
        choose(assert(get_row(older)))
        wait(function() return Reader.instance and Reader.instance~=previous and Reader.instance.weread end)
        reader=Reader.instance
        local expected=match_page('Private body search marker')
        wait(function() return reader:getCurrentPage()==expected end)
        plugin=reader.weread
        menu=list(plugin)
        body('offline　字面(括号)　&')
        wait_search()
        choose(assert(get_row(markdown)))
        wait(function() return Reader.instance and Reader.instance.document.file==dir..'/'..markdown end)
        reader=Reader.instance
        wait(function() return reader.weread and not reader.postReaderReadyCallback end)
        expected=match_page('ＯＦＦＬＩＮＥ')
        wait(function() return reader:getCurrentPage()==expected end)
        plugin=reader.weread
        menu=list(plugin)
        body('target-hidden-by-renderer')
        wait_search()
        choose(assert(get_row(markdown)))
        wait(function()
            local top=UI:getTopmostVisibleWidget()
            return top and top.text==tr('The matching text could not be located in the rendered document.')
        end)
        UI:close(UI:getTopmostVisibleWidget())
        reader=Reader.instance
        assert(reader.document.file==dir..'/'..markdown and reader:getCurrentPage()==expected)
        reader.rolling:onGotoPage(1)
        plugin=reader.weread
        menu=list(plugin)
        body('字面(括号)')
        wait_search()
        Worker.start=function(self,task,...)
            return start(self,function(...) socket.sleep(.4);return task(...) end,...)
        end
        previous=reader
        choose(assert(get_row(markdown)))
        wait(function() return Reader.instance and Reader.instance~=previous and Reader.instance.weread._cached_chapter_open end)
        Worker.start=start
        reader=Reader.instance
        reader.rolling:onGotoPage(2)
        wait(function() return not reader.weread._cached_chapter_open end)
        assert(reader:getCurrentPage()==2,'a late text search overrode a page turn')
        menu=list(reader.weread)
        UI:close(menu)
        assert(os.rename(dir,dir..'-other'))
        menu_entry(reader.weread).callback()
        wait(function() return not reader.weread._cached_chapter_open end)
        info=UI:getTopmostVisibleWidget()
        assert(info.text==tr('No exported notes found.') and reader==Reader.instance)
        UI:close(info)
        assert(os.rename(dir..'-other',dir))
        reader:onClose()
        print('PASS: disconnected filename searches kept the page; body matches opened the rendered passage in TXT and Markdown')
    end
    assert(not lfs.attributes(home..'/unexpected-request'),'the exported notes flow accessed the network')
end

local ok,reason=xpcall(run,debug.traceback)
if not ok then print(reason);os.exit(1) end
