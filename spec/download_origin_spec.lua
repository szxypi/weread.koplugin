package.path='./?.lua;./?/init.lua;'..package.path
package.preload['ui/uimanager']=function() return {} end
local Origin = require('weread.ui.download_origin')
local host = {ui={}, settings={epoch=4}, library_db={key='downloads-a', official={key='portal-a'}}}
function host.settings:get(key)
    if key=='shelf' then return {source='auto'} end
    if key=='auth_epoch' then return self.epoch end
end
function host.library_db:accountKey() return self.key end
function host.library_db.official:accountKey() return self.key end
function host.library_db:forOfficialProfile() return self.official end
function host:openCachedHome(before_open) self.before_open=before_open end
function host:openCachedBookshelf(restore,position,before_open)
    assert(restore==false)
    self.position,self.before_open=position,before_open
end
local function home()
    return {_discovery_tab='home', _browse_account='portal-a', page=2, page_size=3,
        books={[4]={bookId='4'}}, getFocusedBookId=function() return '6' end}
end
local function enter(source)
    host.shelf_view=source
    local back=assert(Origin.capture(host))
    local marker={}
    host.shelf_view={_download_view=marker}
    return function() return back(marker) end
end
local back=enter(home())
assert(back() and not host._home_browse_position)
assert(host.before_open() and not host.before_open() and not back())
local pos=host._home_browse_position
assert(pos.account=='portal-a' and pos.anchor==4 and pos.book_id=='4' and pos.focus=='6')
local function stale(change,reset)
    host._home_browse_position=nil
    back=enter(home())
    assert(back())
    change()
    assert(not host.before_open() and not back() and not host._home_browse_position)
    reset()
end
stale(function() host.library_db.key='downloads-b' end,function() host.library_db.key='downloads-a' end)
stale(function() host.library_db.official.key='portal-b' end,function() host.library_db.official.key='portal-a' end)
stale(function() host.settings.epoch=5 end,function() host.settings.epoch=4 end)
stale(function() host.shelf_view=home() end,function() end)
stale(function() host._reader_session_gen=1 end,function() host._reader_session_gen=nil end)
stale(function() host.ui.document={} end,function() host.ui.document=nil end)

host.library_db.official.key=nil
back=enter({_shelf_return_position=function() end,mode='books',keyword='',
    getBrowsePosition=function() return {page=1,anchor=1} end})
assert(back() and host.before_open())
assert(host.position.account==nil and host.position.mode=='books' and host.position.anchor==1)
local guest={_discovery_tab='store'}
local opened=0
function host:showBookstore() opened=opened+1 end
back=enter(guest)
assert(back() and not back() and opened==1)
for _,view in ipairs({{}, {_discovery_tab='downloads'}, {_shelf_popup={},_discovery_tab='home'},
    {_discovery_tab='store',_shelf_closed=true},home()}) do
    host.shelf_view=view
    assert(not Origin.capture(host),'unowned or stale view registered a return')
end
print('Download returns preserve portal positions and discard stale account, login, document and page callbacks.')
