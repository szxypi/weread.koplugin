-- Installed review UI and SQLite in separate save and offline processes.
require('setupkoenv')
local root,mode=assert(arg[1]),assert(arg[2])
assert(dofile(root..'/spec/koreader/offline_network_guard.lua')())
local home=assert(os.getenv('KO_HOME'))
G_defaults=require('luadefaults'):open()
G_reader_settings=require('luasettings'):open(home..'/settings.reader.lua')
G_reader_settings:saveSetting('extra_plugin_paths',{home..'/plugins'})
require('document/canvascontext'):init(require('device'))
local Loader=require('pluginloader')
Loader.enabled_plugins,Loader.disabled_plugins,Loader.loaded_plugins={},{},{}
for _,entry in ipairs(Loader:_discover()) do if entry.name=='weread' then Loader:_load{entry} end end
assert(#Loader.enabled_plugins==1)
package.path=home..'/plugins/weread.koplugin/?.lua;'..package.path

local Client=require('weread.lib.client')
local Common=require('weread.ui.common')
local Cache=require('weread.lib.native_book_reviews_cache')
local Images=require('weread.lib.thought_image_store')
local Util=require('weread.lib.plugin_util')
local tr,T=Util.tr,Util.T
local UI=require('ui/uimanager')
local socket=require('socket')
local ffi=require('ffi')
pcall(ffi.cdef,'void *mmap(void *, size_t, int, int, int, long);')
local memory=ffi.C.mmap(nil,4096,3,0x21,-1,0)
assert(memory~=ffi.cast('void *',-1))
local calls=ffi.cast('volatile unsigned int *',memory)
local prefix='https://weread-picture-1258476243.file.myqcloud.com/'
local shared,late=prefix..'review-batch-shared.png',prefix..'review-batch-late.png'
local body=require('weread.lib.native_missing_image')
local online=mode=='save'
Common.isNetworkConnected=function() return online end
Common.isNetworkOnline=Common.isNetworkConnected
Common.isNetworkLinkAvailable=Common.isNetworkConnected
Client.request=function(self,request)
    if mode~='save' or request.url~=shared and request.url~=late then
        calls[0]=calls[0]+1;error('unexpected request')
    end
    assert(request.method=='GET' and request.skip_cookie and request.persist_response_cookies==false)
    assert(request.sensitive and request.diagnostic_api=='thought_image'
        and request.headers.Accept=='image/*' and request.headers.Referer=='https://weread.qq.com/')
    for header in pairs(request.headers) do
        assert(header=='Accept' or header=='Referer','unexpected credentials on image request')
    end
    if request.url==shared then calls[1]=calls[1]+1
    else
        calls[2]=calls[2]+1
        local deadline=socket.gettime()+8
        while calls[3]==0 and socket.gettime()<deadline do socket.sleep(.01) end
        if calls[3]==0 then error('synthetic image request timed out') end
    end
    assert(request.sink(body));request.sink(nil);return nil,200
end

local function wait(predicate)
    local deadline=socket.gettime()+15
    while not predicate() do
        assert(socket.gettime()<deadline,'image batch timeout')
        UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01)
    end
end
UI:setRunForeverMode()
local FM=require('apps/filemanager/filemanager')
FM:showFiles(home)
local host=assert(FM.instance.weread)
host.isNetworkLinkAvailable=Common.isNetworkLinkAvailable
host.isNetworkConnected=Common.isNetworkConnected
host.isNetworkOnline=Common.isNetworkOnline
local function set_account(id)
    host.settings:set('account',{user_vid=id,login_method='qr'})
    host.settings:set('cookies',{})
    host.settings:flush()
end
local id='42'
local book={book_id=id,title='Synthetic picture reviews'}
local rows={
    {review_id='first',content='First',author='Fixture',rating=5,create_time=1700000000,is_finish=false,idx=0,
        attachment_state='available',attachment_urls=shared},
    {review_id='second',content='Second',author='Fixture',rating=5,create_time=1700000000,is_finish=false,idx=0,
        attachment_state='available',attachment_urls=shared..'\n'..late},
}
local library=host.library_db
if mode=='save' then
    set_account('900000')
    local account=assert(library:accountKey())
    for _,tab in ipairs({'recommended',false}) do
        assert(Cache:new(library,host.client,account,tab or nil):write(id,{items=rows,limit=2,has_more=false,limited=false},1700000000))
    end
    assert(Images:new(library):write(account,assert(Images.key(id,'other-book-image',prefix..'retained.png')),body))
end
local account=assert(library:accountKey())
local store=Images:new(library)
local function saved(review,url)
    return store:read(account,assert(Images.key(id,review,url)))
end
local function current() return true end
local function open(engine)
    assert(require('weread.ui.'..engine..'_book_reviews').open(host,book,nil,current))
    local owner=assert(host['_'..engine..'_reviews_owner'])
    wait(function() return owner.view end)
    assert(#owner.view.result.items==2 and not owner.view.result.has_more)
    assert(owner.view.on_save_images,'missing image download action on a saved review list')
    return owner
end
local function begin(owner)
    local view=owner.view
    assert(view:onReviewActions())
    local dialog=assert(view._shelf_popup)
    assert(dialog.buttons[1][1].text==tr('Find in loaded reviews'))
    local save=assert(dialog.buttons[2][1])
    assert(save.text==tr('Save review images for offline use'))
    save.callback()
    return owner.review_image_batch
end
local function notice(text)
    local widget=UI:getTopmostVisibleWidget()
    assert(widget and widget.text==text,'unexpected image batch status')
    UI:close(widget)
end
local function prefix_saved()
    assert(saved('first',shared)==body and saved('second',shared)==body)
    assert(saved('other-book-image',prefix..'retained.png')==body)
end
if mode=='save' then
    local owner=open('gateway')
    local job=assert(begin(owner))
    wait(function() return calls[2]==1 end)
    prefix_saved()
    assert(calls[1]==1 and not saved('second',late),'duplicate transfer or an incomplete picture was saved')
    job.dialog.buttons[1][1].callback()
    assert(not owner.review_image_batch and not host.busy_message)
    notice(tr('Review image saving stopped. Previously saved images are kept.'))
    local other_job=assert(begin(owner))
    job.dialog.buttons[1][1].callback()
    assert(owner.review_image_batch==other_job,'stale cancel closed the replacement batch')
    wait(function() return calls[2]==2 end)
    online=false
    require('weread.ui.thought_images').network_disconnected(host)
    assert(not owner.review_image_batch and not host.busy_message)
    notice(tr('Review image saving stopped. Previously saved images are kept.'))
    prefix_saved()
    assert(not saved('second',late) and calls[1]==1)
    assert(not begin(owner))
    assert(calls[2]==2,'offline action attempted a request')
    UI:close(UI:getTopmostVisibleWidget())

    online=true;calls[3]=1
    local quota=Images.MAX_ENTRIES
    Images.MAX_ENTRIES=3
    assert(begin(owner))
    wait(function() return not owner.review_image_batch end)
    notice(tr('Review image saving stopped. Previously saved images are kept.'))
    prefix_saved()
    assert(not saved('second',late),'batch evicted an existing image to accept a new one')
    Images.MAX_ENTRIES=quota
    assert(begin(owner))
    wait(function() return not owner.review_image_batch end)
    notice(T(tr('Review images: %1 saved, %2 already cached.'),'1','2'))
    assert(saved('second',late)==body and calls[1]==1 and calls[2]==4)
    owner.view:onClose()
    owner=open('native')
    assert(begin(owner))
    wait(function() return not owner.review_image_batch end)
    notice(T(tr('Review images: %1 saved, %2 already cached.'),'0','3'))
    assert(calls[1]==1 and calls[2]==4,'already cached pictures were downloaded again')
    owner.view:onClose()
else
    local owner=open('gateway')
    prefix_saved()
    assert(saved('second',late)==body)
    owner.view._review_buttons[2].callback()
    local detail=assert(owner.detail)
    local picture
    for _,row in ipairs(detail.buttons_table) do
        for _,button in ipairs(row) do if button.id=='review_image_2' then picture=button end end
    end
    assert(picture)
    picture.callback()
    wait(function() return owner.review_image_owner and owner.review_image_owner.widget end)
    UI:forceRePaint()
    assert(owner.review_image_owner.widget.image)
    host:onWeReadAccountChanged()
    assert(not host._gateway_reviews_owner)
    set_account('900001')
    assert(library:accountKey()~=account and not saved('second',late))
    assert(calls[1]==0 and calls[2]==0)
end
assert(calls[0]==0)
print('WEREAD_REVIEW_IMAGE_BATCH='..mode)
os.exit(0)
