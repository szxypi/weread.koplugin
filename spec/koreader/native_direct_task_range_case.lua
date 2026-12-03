-- Open saved chapters from the actual Downloads queue after a batch crash.
return function(home,scope,settings,pump,finish)
    local UI=require('ui/uimanager')
    local Cache=require('weread.lib.native_direct_cache')
    local Plan=require('weread.lib.native_direct_batch_plan')
    local LFS=require('libs/libkoreader-lfs')
    local Downloads=require('weread.ui.download_library')
    local PluginUtil=require('weread.lib.plugin_util')
    local T,tr=PluginUtil.T,PluginUtil.tr
    local id='42'
    local function current() return true end
    function settings:get(key,default)
        if key=='account' then return {user_vid=scope.vid} end
        return default
    end
    local library=require('weread.lib.library_db'):new(settings)
    local store=Plan:new(library,scope)
    local record=assert(store:read(id,current))
    assert(record.first==1 and record.last==2 and record.count==3 and record.downloadable=='11')
    local seed=assert(Cache.list(settings,scope.vid,id,current))
    assert(#seed==(finish and 2 or 1) and seed[1].chapter_uid=='37')
    local expected=assert(Cache.open(settings,scope.vid,id,seed[1],current)).path
    local expected_title=seed[1].title~='' and seed[1].title or tr('Untitled chapter')

    local fixtures={}
    local function add_copy(uid,order,version,digest,number)
        local raw='<p>Synthetic book, extra edition or range. '..tostring(number or '')..'</p>'
        local sha256=require('weread.lib.crypto').sha256_hex
        local chapter={chapterUid=uid,title='Extra chapter '..uid,chapterIdx=order,
            catalog_order=order,catalog_count=record.count,catalog_prev=order==2 and '37' or '38',
            catalog_next=order==2 and '39' or nil}
        local prepared={book_id=id,chapter_uid=uid,book_version=version,missing_images=0,
            catalog_sha256=digest,reading_catalog_sha256=digest,source_sha256=sha256(raw),
            source_channel='eink',coordinate_source_authoritative=false,xhtml=raw,css='',assets={}}
        local copy=assert(Cache.publish(settings,scope.vid,{book_id=id,title='Synthetic',author='Fixture'},
            chapter,prepared,current))
        local dir=assert(copy.path:match('^(.*)/[^/]+$'))
        fixtures[#fixtures+1]=dir
        return dir
    end
    if not finish then
        add_copy('39',3,record.version,record.digest)
        add_copy('38',2,record.version+1,record.digest)
        add_copy('38',2,record.version,string.rep('f',64))
        local incomplete=add_copy('38',2,record.version,record.digest)
        assert(os.remove(incomplete..'/receipt.txt'))
        assert(#assert(Cache.list(settings,scope.vid,id,current))==5)
    end

    G_reader_settings:saveSetting('extra_plugin_paths',{home..'/plugins'})
    local Loader=require('pluginloader')
    Loader.enabled_plugins,Loader.disabled_plugins,Loader.loaded_plugins={},{},{}
    for _,entry in ipairs(Loader:_discover()) do if entry.name=='weread' then Loader:_load{entry} end end
    local FM=require('apps/filemanager/filemanager')
    FM:showFiles(home)
    local host=assert(FM.instance.weread)
    host.settings.data_dir=home
    host.settings.store:saveSetting('account',{user_vid=scope.vid})
    host.settings.get_auth_scope=settings.get_auth_scope
    host.settings.auth_scope_matches=settings.auth_scope_matches
    host.library_db=library
    local probes,message,opened=0
    host.isNetworkConnected=function() probes=probes+1;return false end
    host.client.request=function() error('the saved task made an HTTP request') end
    host.showInfo=function(_,text) message=text end
    host.openFile=function(_,path) opened=path end
    local Catalog=require('weread.lib.native_direct_catalog_store')
    local read_catalog=Catalog.read_saved_catalog
    Catalog.read_saved_catalog=function() return nil end

    local function task_action(title,before_select)
        Downloads.show(host)
        pump(function() return host.shelf_view and host.shelf_view._discovery_tab=='downloads' end)
        local view=host.shelf_view
        local queue
        local label=T(tr('Unfinished downloads · %1'),1)
        for _,button in ipairs(view._action_buttons) do if button.text==label then queue=button end end
        UI:forceRePaint();assert(queue):onTapSelectButton()
        pump(function() return view._shelf_popup end)
        local tasks=view._shelf_popup
        assert(#tasks.item_table==1)
        tasks:onMenuSelect(tasks.item_table[1])
        local actions=assert(tasks._shelf_popup)
        local before=probes
        for _,row in ipairs(actions.buttons) do
            if row[1].text==tr(title) then
                if before_select then before_select() end
                row[1].callback()
                return before
            end
        end
        error('missing task action '..title)
    end

    local function finish_task()
        local before=task_action('Finish offline')
        pump(function() return message~=nil end)
        assert(probes==before,'offline completion probed the network')
    end
    if finish then
        local second=assert(Cache.open(settings,scope.vid,id,seed[2],current)).path
        local function change_header(replacement)
            local file=assert(io.open(second,'r+b'))
            local original=assert(file:read(1))
            assert(file:seek('set',0) and file:write(replacement) and file:close())
            return original
        end
        local original=change_header('X')
        finish_task()
        assert(message==T(tr('Could not verify chapter %1. Read other saved chapters or reconnect to download it.'),2)
            and store:read(id,current).revision==record.revision,
            'an EPUB with modified bytes closed the task')
        change_header(original)
        message=nil
        local original_open=Cache.open
        Cache.open=function(config,account,book_id,entry,...)
            if book_id==id and entry.chapter_uid==seed[2].chapter_uid then
                while true do require('socket').sleep(.1) end
            end
            return original_open(config,account,book_id,entry,...)
        end
        local before=task_action('Finish offline')
        local progress_title=T(tr('Saved chapters verified · %1/%2'),1,2)
        pump(function() return host.busy_message and host.busy_message.title==progress_title end)
        local job=assert(host._download_library_job)
        local dialog=assert(host.busy_message)
        assert(dialog==job.busy and dialog.progress_bar.percentage==.5 and probes==before)
        dialog.buttons[1][1].callback()
        assert(not host._download_library_job and not host.busy_message and not job.worker.job and not message)
        assert(store:read(id,current).revision==record.revision,'cancelling verification closed the task')
        local cache_lease
        pump(function() cache_lease=Cache.acquire(settings,scope.vid,id);return cache_lease end)
        cache_lease:release()
        Cache.open=original_open
        finish_task()
        assert(message==tr('Saved E-Ink chapters verified. Download completed.') and not store:read(id,current))
        assert(Cache.open(settings,scope.vid,id,seed[1],current).path==expected
            and Cache.open(settings,scope.vid,id,seed[2],current).path==second,
            'finishing the task removed a saved chapter')
        local view=assert(host.shelf_view)
        for _,button in ipairs(view._action_buttons or {}) do
            assert(button.text~=T(tr('Unfinished downloads · %1'),1),'finished task stayed visible')
        end
        local listed=false
        for _,book in ipairs(view:getVisibleBooks()) do if book.bookId==id then listed=true;break end end
        assert(listed,'finishing the task removed the book from Downloads')
        return
    end

    local open=Cache.open
    Cache.open=function() error('a missing chapter should stop verification before reading an EPUB') end
    finish_task()
    Cache.open=open
    local missing_message=T(tr('At least %1 chapters need a usable saved copy. Read saved chapters or reconnect to continue.'),1)
    assert(message==missing_message and store:read(id,current).revision==record.revision,
        'a missing chapter triggered unnecessary EPUB reads or closed the task')
    message=nil
    local function saved_menu(before_select)
        local before=task_action('Saved E-Ink chapters',before_select)
        pump(function() return host._native_direct_reading and host._native_direct_reading.menu or message end)
        assert(not message and probes==before,message)
        local menu=assert(host._native_direct_reading.menu)
        assert(menu.subtitle==T(tr('Download range · %1–%2'),1,2) and #menu.item_table==1
            and menu.item_table[1].text:find(expected_title,1,true),
            ('unexpected saved task menu (%s, %d rows, %s)'):format(tostring(menu.subtitle),#menu.item_table,
                menu.item_table[1] and menu.item_table[1].text or 'empty'))
        return menu
    end

    local target_dir=assert(expected:match('^(.+)/[^/]+$'))
    local book_dir=assert(target_dir:match('^(.+)/[^/]+$'))
    local unrelated,ordered={},{}
    local list_directory=LFS.dir
    local old_menu=saved_menu(function()
        for index=1,32 do
            local dir
            if index<=11 then
                dir=add_copy('38',2,record.version+1,record.digest,index)
            elseif index<=22 then
                dir=add_copy('38',2,record.version,string.rep('f',64),index)
            else
                dir=add_copy('39',3,record.version,record.digest,index)
            end
            assert(os.remove(dir..'/entry.txt'))
            local name=assert(dir:match('/([^/]+)$'))
            assert(not unrelated[name]);unrelated[name]=true;ordered[#ordered+1]=name
        end
        assert(not LFS.symlinkattributes(target_dir..'/catalog.txt'))
        assert(os.remove(target_dir..'/entry.txt'))
        LFS.dir=function(path)
            if path~=book_dir then return list_directory(path) end
            local names={}
            for _,name in ipairs(ordered) do names[#names+1]=name end
            for name in list_directory(path) do if not unrelated[name] then names[#names+1]=name end end
            local index=0
            return function() index=index+1;return names[index] end
        end
    end)
    LFS.dir=list_directory
    assert(LFS.symlinkattributes(target_dir..'/entry.txt','mode')=='file')
    for _,name in ipairs(ordered) do
        assert(not LFS.symlinkattributes(book_dir..'/'..name..'/entry.txt'),
            'the saved plan repaired another edition or an out-of-range chapter')
    end
    local replacement=assert(store:begin({book_id=id,reading_digest=record.digest,version=record.version,
        chapters={{downloadable=true},{downloadable=true},{downloadable=true}}},{first=1,last=2},record,current))
    old_menu:onMenuSelect(old_menu.item_table[1])
    pump(function() return message~=nil end)
    assert(message==tr('This download plan changed. Reopen the unfinished downloads list.') and not opened)
    message=nil
    local menu=saved_menu()
    menu:onMenuSelect(menu.item_table[1])
    pump(function() return opened or message end)
    assert(opened==expected and not message and store:read(id,current).revision==replacement.revision,
        'offline reading opened the wrong file or changed the task')
    local doc=assert(require('document/documentregistry'):openDocument(opened))
    assert(doc:loadDocument());doc:setFontFace('Noto Sans');doc:render()
    assert(assert(doc:findAllText('Chapter 37, synthetic paragraph',false,0,8,false,0))[1]);doc:close()
    Catalog.read_saved_catalog=read_catalog
    for _,dir in ipairs(fixtures) do
        require('ffi/util').purgeDir(dir)
        assert(not LFS.symlinkattributes(dir,'mode'))
    end
end
