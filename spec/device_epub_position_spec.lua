package.path="./?.lua;"..package.path
local path="/books/one.epub"
local attr, checksum, reads
package.preload["ui/uimanager"]=function() return {} end
package.preload["weread.lib.plugin_util"]=function() return {tr=function(s) return s end} end
package.preload["libs/libkoreader-lfs"]=function() return {attributes=function() return attr end} end
package.preload["util"]=function() return {partialMD5=function() reads=reads+1;return checksum end} end
local Position=require("weread.lib.device_epub_position")

local function fixture(data,paged)
    attr={mode="file",dev=1,ino=2,size=30,modification=4,change=5}
    checksum, reads="content-A",0
    local config={data=data or {}, readSetting=function(self,k) return self.data[k] end,
        delSetting=function(self,k) self.data[k]=nil end,saveSetting=function(self,k,v) self.data[k]=v end}
    local document={file=path}
    local book={cached_full_book=path}
    local host={ui={document=document,doc_settings=config,paging=paged and {} or nil},_device_epub_document=document,
        settings={find_book_by_file=function() return "900001","/books/","directory" end,get_book=function() return book end}}
    function host.ui:registerPostInitCallback(callback) self.post_init=callback end
    return host,config,document,book
end

local key="weread_device_epub_position"
do
    local h,c,d,book=fixture({last_xpointer="/account/2",last_percent=0.2,last_page=2,percent_finished=0.2})
    local account={name="untouched"}
    c:saveSetting("weread_account_locations",account)
    Position.load(h,c,d)
    assert(h._device_epub_position and c.data.last_xpointer=="/account/2" and not h.ui.post_init)
    -- Native save first copies the current viewport to the standard fields.
    c:saveSetting("last_xpointer","/device/4");c:saveSetting("percent_finished",0.4);c:delSetting("last_percent")
    Position.save(h)
    assert(c.data[key].xpointer=="/device/4" and c.data.last_xpointer=="/account/2")
    assert(c.data.last_percent==0.2 and c.data.percent_finished==0.2 and c.data.last_page==2)
    assert(c.data.weread_account_locations==account)
    c:saveSetting("last_xpointer","/account/5")
    Position.load(h,c,d)
    assert(c.data.last_xpointer=="/device/4")
    h.ui.post_init()
    assert(c.data.last_xpointer=="/account/5")
    h.ui.document=nil  -- normal KOReader close can save after the engine closes
    c:saveSetting("last_xpointer","/device/6");Position.save(h)
    assert(c.data[key].xpointer=="/device/6" and c.data.last_xpointer=="/account/5")
    h.ui.document=d
    local last=c.data[key]
    attr.change=6;checksum="replacement"
    c:saveSetting("last_xpointer","/wrong");Position.save(h)
    assert(c.data[key]==last and c.data.last_xpointer=="/account/5")
    Position.load(h,c,d)
    assert(c.data.last_xpointer=="/account/5","reused a replaced EPUB's saved location")

    -- An unassociated EPUB in an indexed directory still uses the native
    -- position, even if its sidecar retains an old device-only bookmark.
    book.cached_full_book="/books/other.epub"
    Position.load(h,c,d)
    assert(not h._device_epub_position)
    local before=reads
    c:saveSetting("last_xpointer","/ordinary/8");Position.save(h)
    Position.load(h,c,d)
    assert(c.data.last_xpointer=="/ordinary/8" and c.data[key]==last and reads==before)
    h.settings.find_book_by_file=function() return nil end
    Position.load(h,c,d)
    assert(not h._device_epub_position and reads==before)
end

do
    local positions={[2]=0.2}
    local h,c,d=fixture({last_page=2,page_positions=positions,percent_finished=0.2},true)
    Position.load(h,c,d)
    local active=c.data.page_positions
    assert(active~=positions and active[2]==0.2)
    h.ui.post_init()
    active[2]=0.4;active[8]=0.25
    c:saveSetting("page_positions",active);c:saveSetting("last_page",8)
    Position.save(h)
    assert(c.data[key].page==8 and c.data[key].page_position==0.25)
    assert(c.data.last_page==2 and c.data.page_positions==positions and positions[2]==0.2 and not positions[8])
    Position.load(h,c,d)
    assert(c.data.last_page==8 and c.data.page_positions[8]==0.25)
    h.ui.post_init()
    assert(c.data.last_page==2 and c.data.page_positions==positions)
end
print("device_epub_position_spec: independent positions for indexed EPUBs, shared ordinary positions and file replacement passed")
