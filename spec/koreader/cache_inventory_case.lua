-- Exercise the real cache menu while a large local inventory is scanned.
return function(host,real_id,pump)
    local FS=require('libs/libkoreader-lfs')
    local UI=require('ui/uimanager')
    local ffi=require('ffi')
    local tr=require('weread.lib.i18n').tr
    local Model=require('weread.lib.book_cache_cleanup')
    assert(host.settings.mock_endpoint)
    local fixture_root=host.settings.cache_dir..'/synthetic-cache-inventory'
    assert(require('util').makePath(fixture_root))
    local books={}
    local function write(path,bytes)
        local file=assert(io.open(path,'wb'))
        assert(file:write(bytes));assert(file:close())
    end
    local count=1500
    local body=string.rep('x',1024)
    for index=1,count do
        local id=tostring(960000+index)
        local dir=fixture_root..'/'..id
        assert(FS.mkdir(dir))
        write(dir..'/metadata.json','{"book_id":"'..id..'"}')
        write(dir..'/fixture.epub',body)
        books[id]={book_id=id,cache_dir=dir,title=('Synthetic cache %04d'):format(index)}
    end

    local parent=tonumber(ffi.C.getpid())
    local scan,get=Model.scan,host.settings.get
    host.settings.get=function(settings,key,...)
        local value=get(settings,key,...)
        if key~='books' or tonumber(ffi.C.getpid())==parent then return value end
        local expanded={}
        for id,record in pairs(value) do expanded[id]=record end
        for id,record in pairs(books) do expanded[id]=record end
        return expanded
    end
    Model.scan=function(root,id,...)
        assert(tonumber(ffi.C.getpid())~=parent,'cache inventory scanned files on the interface thread')
        if tostring(id)==real_id then require('socket').sleep(.65) end
        return scan(root,id,...)
    end

    local menu=assert(host:showCacheManagement())
    assert(host.cache_menu==menu and #menu.item_table==2 and menu.item_table[2].select_enabled==false)
    local worker=assert(host._cache_inventory)
    local job=assert(worker.job)
    local heartbeat=false
    UI:scheduleIn(.1,function() heartbeat=true end)
    pump(function() return heartbeat end)
    assert(worker.job==job and #menu.item_table==2,'interface did not respond before the scan completed')
    UI:close(menu)
    assert(not host.cache_menu and not host._cache_inventory and not worker.job,'closing the menu left a scan active')
    pump(function() return worker.runner.done(job.pid) end)

    menu=assert(host:showCacheManagement())
    host.discovery_epoch=(host.discovery_epoch or 0)+1
    pump(function() return not host._cache_inventory end)
    assert(not host.cache_menu and #menu.item_table==2,'a stale scan published the inventory')

    local Worker=require('weread.lib.memory_worker')
    local new_worker=Worker.new
    Worker.new=function() error('synthetic worker startup error') end
    menu=assert(host:showCacheManagement())
    Worker.new=new_worker
    assert(not host._cache_inventory and menu.item_table[2].text==tr('Could not scan local cache. Tap to retry.'))
    menu.item_table[2].callback()
    pump(function() return not host._cache_inventory end)
    assert(host.cache_menu==menu)
    Model.scan,host.settings.get=scan,get
    local seen=0
    for _,item in ipairs(menu.item_table) do
        if item.text:match('^Synthetic cache ') then
            seen=seen+1
            assert(item.text==('Synthetic cache %04d'):format(seen))
            assert(item.post_text==require('ffi/util').template(tr('%1 files, %2'),'1','1 KB'))
        end
    end
    assert(seen==count,'the cache inventory lost book rows')
    local manage=menu.item_table[1]
    assert(manage.text==tr('Manage unfinished downloads')
        and manage.post_text==tr('Unfinished EPUB downloads are kept during cache cleanup.'))
    manage.callback()
    pump(function() return host.shelf_view and host.shelf_view._discovery_tab=='downloads' end)
    assert(not host.cache_menu)
end
