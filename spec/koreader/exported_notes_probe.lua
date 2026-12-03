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
        menu:onMenuSelect(menu.item_table[txt.index])
        wait(function() return Reader.instance and Reader.instance.document.file==path end)
        local reader=Reader.instance
        wait(function() return reader.weread and not reader.postReaderReadyCallback end)
        local matches=reader.document:findAllText('合成笔记重启查找原句',false,3,20,false,0)
        assert(type(matches)=='table' and #matches==1,'KOReader did not render and search the exported text')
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
        for i=1,129 do write(dir..'/Many-20261201-010203-'..i..'.txt','Bounded inventory export.\n') end
        menu=list(reader.weread)
        assert(#menu.item_table==128 and menu.subtitle==tr('Showing a limited number of exports.'))
        UI:close(menu)
        assert(os.rename(dir,dir..'-other'))
        menu_entry(reader.weread).callback()
        wait(function() return not reader.weread._cached_chapter_open end)
        info=UI:getTopmostVisibleWidget()
        assert(info.text==tr('No exported notes found.') and reader==Reader.instance)
        UI:close(info)
        assert(os.rename(dir..'-other',dir))
        reader:onClose()
        print('PASS: new process browsed private exports, read local and cloud TXT and Markdown, and rejected stale selections')
    end
    assert(not lfs.attributes(home..'/unexpected-request'),'the exported notes flow accessed the network')
end

local ok,reason=xpcall(run,debug.traceback)
if not ok then print(reason);os.exit(1) end
