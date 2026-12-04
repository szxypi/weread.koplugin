-- A verified archive may still differ from the file the active reader opened.
return function(reader,owner,selected,pump)
    local UI=require('ui/uimanager')
    local Reader=require('apps/reader/readerui')
    local Cache=require('weread.lib.native_direct_cache')
    local tr=require('weread.lib.plugin_util').tr
    local host,document,menu=reader.weread,reader.document,owner.menu
    local point,page=document:getXPointer(),reader:getCurrentPage()
    local viewport=menu.item_table
    local path,retained=document.file,document.file..'.before-search-replacement'
    local original=assert(io.open(path,'rb'))
    local bytes=assert(original:read('*a'));assert(original:close())
    local function replace()
        assert(os.rename(path,retained))
        local new=assert(io.open(path,'wb'));assert(new:write(bytes));assert(new:close())
    end
    local function verify_refused(stage)
        menu:onMenuSelect(selected)
        pump(function() return not owner.navigation end,stage)
        local notice=UI:getTopmostVisibleWidget()
        assert(notice and notice.text==tr('Could not locate this downloaded search result. The cached chapter may have changed.')
            and host._native_direct_search==owner and owner.menu==menu and menu.item_table==viewport
            and Reader.instance==reader and reader.document==document and reader:getCurrentPage()==page
            and document:getXPointer()==point,'offline E-Ink search accepted a replacement for the open chapter')
        UI:close(notice)
        assert(os.rename(retained,path))
    end
    replace()
    verify_refused('a replacement before search selection')
    local current,checks=Cache.open_current,0
    Cache.open_current=function(...)
        local valid=current(...)
        if valid then
            checks=checks+1
            if checks==2 then replace() end
        end
        return valid
    end
    verify_refused('a replacement after the final search verification')
    Cache.open_current=current
    assert(checks==2)
    print('PASS: E-Ink search kept the existing results and page after replacement')
end
