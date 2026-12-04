package.path='./?.lua;'..package.path
local pending,task,worker,freed,shown,fail_show=nil,nil,nil,0,0,false
local ui={show=function(_,widget) shown=shown+1;if fail_show then error('fixture') end;widget.shown=true end,
    close=function(_,widget) widget:onCloseWidget() end}
package.preload['ui/uimanager']=function() return ui end
package.preload['weread.lib.plugin_util']=function() return {tr=function(value) return value end} end
package.preload['weread.lib.memory_worker']=function() return {new=function()
    worker={start=function(_,run,callback) task,pending=run,callback;return true end,cancel=function(self) self.cancelled=true end}
    return worker end} end
package.preload['mime']=function() return {unb64=function() return 'synthetic-image' end} end
package.preload['weread.lib.crypto']=function() return {sha256_hex=function() return 'fixture-hash' end} end
package.preload['weread.lib.thought_image_data']=function() return {dimensions=function() return 32,32 end} end
package.preload['weread.lib.thought_image_store']=function() return {key=function() return 'fixture-key' end} end
package.preload['ui/renderimage']=function() return {renderImageData=function()
    return {free=function() freed=freed+1 end} end} end
package.preload['ui/widget/imageviewer']=function() return {new=function(_,value)
    value.onCloseWidget=function(self) self.image:free() end;return value end} end
local Images=require('weread.ui.review_images')
local host={library_db={accountKey=function() return 'account' end},client={},settings={}}
function host:isNetworkOnline() return true end
function host:showBusy(_,cancel) self.busy_message={cancel=cancel} end
function host:closeBusy() self.busy_message=nil end
function host:showInfo(value) self.message=value end
local detail={};local owner={account='account',detail=detail};local valid=true
local book={book_id='42'};local row={review_id='fixture',attachment_urls=
    'https://weread-picture-1258476243.file.myqcloud.com/a.png'}
local function current() return valid end
local function open() return Images.open(host,owner,book,row,1,detail,current) end
local result={bytes='encoded',sha256='fixture-hash'}
package.preload['weread.lib.thought_image']=function() return {load=function(_,_,_,_,_,_,online)
    assert(online==false,'a stopped download was allowed to send another request')
    return result
end} end
assert(open() and host.busy_message);pending(result)
assert(not host.busy_message and owner.review_image_owner and owner.review_image_owner.widget and shown==1)
ui:close(owner.review_image_owner.widget);assert(not owner.review_image_owner and freed==1)
assert(open());local stale=pending;host.busy_message.cancel();assert(worker.cancelled and not owner.review_image_owner)
stale(result);assert(shown==1 and not host.busy_message)
assert(open());pending({error='offline'});assert(not owner.review_image_owner and host.message and not host.busy_message)
assert(open());valid=false;pending(result);assert(not owner.review_image_owner and shown==1);valid=true
fail_show=true;assert(open());pending(result);assert(not owner.review_image_owner and freed==2 and not host.busy_message)
fail_show=false;assert(open());pending(result);Images.cancel(host,owner)
assert(not owner.review_image_owner and freed==3 and not host.busy_message)
host._native_reviews_owner=owner
local ViewImages=require('weread.ui.thought_images')
assert(open())
local before_drop=pending
local before_shown=shown
if ViewImages.network_disconnected then ViewImages.network_disconnected(host) end
assert(worker.cancelled and pending~=before_drop and host.busy_message,'disconnect did not replace HTTP with a local lookup')
local checking=pending
ViewImages.network_disconnected(host)
before_drop({error='unavailable'})
assert(pending==checking and host.busy_message and owner.review_image_owner and shown==before_shown,
    'a late HTTP result or repeated disconnect cleared the active cache read')
pending(task())
assert(owner.review_image_owner and owner.review_image_owner.widget and shown==before_shown+1 and not host.busy_message)
ui:close(owner.review_image_owner.widget)
assert(open())
before_drop=pending
Images.cancel(host,owner)
assert(open())
before_drop(result)
assert(host.busy_message and owner.review_image_owner and owner.review_image_owner.thought_image,
    'a cancelled image completion interfered with its replacement')
Images.cancel(host,owner)
print('PASS: review image ownership, cancellation, failure and stale callbacks')
