-- Installed plugin, real KOReader popup/hold gestures, SQLite and subprocesses.
require('setupkoenv')
local home, mode = assert(os.getenv('KO_HOME')), assert(arg[1])
package.path = home..'/plugins/weread.koplugin/?.lua;'..package.path
G_defaults = require('luadefaults'):open()
G_reader_settings = require('luasettings'):open(home..'/settings.reader.lua')
local Device, UI = require('device'), require('ui/uimanager')
require('document/canvascontext'):init(Device)
local json, socket = require('json'), require('socket')
local Geometry = require('ui/geometry')
local Favorites = require('weread.lib.favorite_thoughts')
local tr = require('weread.lib.plugin_util').tr
local account = '900000'
local position = mode == 'download' and 'center' or 'bottom'
local settings = {data_dir=home, get=function(_, key, default)
    if key=='account' then return {user_vid=account} end
    if key=='thought_popup' then return {position=position,height_ratio=.7,width_ratio=.8} end
    if key=='cache' then return {ignore_edge_thought_taps=false} end
    return default
end}
local function network() error('device-local favorite requested network or credentials') end
require('weread.lib.native_book_reviews_source').capture = network
local source = {book_id='42',chapter_uid='7',reviews={{range='10-20',pageReviews={}}}}
local group = source.reviews[1]
local function thought(id, author, content, quote, range, private)
    return {reviewId=id, likesCount=1, review={reviewId=id,type=1,bookId='42',chapterUid=7,
        author={name=author},content=content,chapterName='第七章',abstract=quote,range=range,isPrivate=private}}
end
group.pageReviews = {
    thought('first','作者甲','短评甲','引用甲','10-20'),
    thought('selected','作者乙',string.rep('很长的乙的想法。\n',180),'引用乙','9-22'),
    thought('private','作者丙','私密测试',nil,nil,1),
}
local shown = require('weread.lib.annotations').buildThoughtPopupItems(group)
local store = require('weread.lib.annotation_store'):new(settings)
local document = {getPageMargins=function() return {left=20,right=20,top=10,bottom=10} end}
local host = {settings=settings, library_db=require('weread.lib.library_db'):new(settings), _reader_session_gen=1,
    _current_weread_book_id='42', ui={document=document,doc_props={title='测试书'}},
    runOnlineTask=network,requireLogin=network,
    client={json_encode=function(_,v) return json.encode(v) end,json_decode=function(_,v) return json.decode(v) end}}
function host:showBusy(_, cancel) self.busy_message={cancel=cancel} end
function host:closeBusy() self.busy_message=nil end
function host:showInfo(message) self.info=message end
local library_account = assert(Favorites.account(host))
local function wait(test)
    local until_time = socket.gettime()+14
    while not test() do
        UI:setInputTimeout(0); UI:handleInput(); socket.sleep(.005)
        assert(socket.gettime()<until_time,'favorite probe timeout: '..tostring(host.info))
    end
    UI:forceRePaint()
end
UI:setRunForeverMode(); UI:setInputTimeout(0)
local pos={x=Device.screen:getWidth()/2,y=200}
local tap
if mode == 'download' then
    local controller, ThoughtDB = require('weread.ui.annotations_controller'), require('weread.lib.thought_db')
    setmetatable(host, {__index=controller})
    local dir=home..'/book'
    local db=assert(ThoughtDB.open(dir))
    assert(ThoughtDB.putReviews(db,7,source.reviews,'42'))
    -- A separately updated overlay cache must never supply a public identity
    -- to a private or unidentified row in the downloaded book.
    group.pageReviews[3] = thought('other-public','作者丙','私密测试',nil,nil,0)
    store:put('42','source','7',source,'7')
    host._thought_db, host._thought_db_dir, host._thought_db_book_id = db, dir, '42'
    host.ui.link={getLinkFromGes=function() return {href='#wrthought-42-7-10-20'} end}
    tap=function() assert(host:_onThoughtTap({pos=pos})) end
else
    store:put('42','source','7',source,'7')
    store:put('42','thought','7:10-20',shown,'7')
    host._annotation_context={book_id='42',store=store}
    host._xpointer_overlay={enabled=true,hitTest=function() return {book_id='42',chapter_uid='7',range='10-20'} end}
    tap=function() assert(require('weread.ui.xpointer_overlay_controller')._onXPointerOverlayTap(host,{pos=pos})) end
end
tap()
wait(function() return UI:getTopmostVisibleWidget() and UI:getTopmostVisibleWidget().on_favorite end)
local popup = UI:getTopmostVisibleWidget()
local function prepare(index)
    local item=popup.items[index]
    local area,first,last=popup:_thoughtViewport()
    local y, content_y
    for _,piece in ipairs(popup._pages.layout.pieces) do
        if piece.y and piece.piece_h and piece.piece_h>1 then
            local target_y=piece.y+1
            if popup:_findItemAtContentY(target_y)==item then
                content_y=content_y or target_y
                local hit=math.max(first+1,target_y)
                if hit<piece.y+piece.piece_h and hit<math.min(last, first+area.dimen.h) then y=hit; break end
            end
        end
    end
    assert(content_y,'no displayed thought')
    if not y then
        if popup._viewport then
            local start=popup.page_index
            while popup.page_index<#popup._page_starts and popup._pages:getPageContentStart(popup.page_index+1,popup._page_starts)<=content_y do
                popup:changePage(1)
            end
            if start==popup.page_index and content_y<first then popup:changePage(1-start) end
            assert(start~=popup.page_index)
        else
            area.scroll_offset=content_y
        end
        UI:forceRePaint()
        return prepare(index)
    end
    popup:onHoldThought(nil,{pos=Geometry:new{x=area.dimen.x+10,y=area.dimen.y+y-first,w=1,h=1}})
    local menu=assert(UI:getTopmostVisibleWidget())
    local button=menu.buttons[#menu.buttons][1]
    assert(button.text==tr('Favorite this thought…'))
    button.callback()
end
if popup._viewport then popup:changePage(1) end
local function offset() local _,first=popup:_thoughtViewport(); return first end
local function action(label)
    prepare(2)
    local before=offset()
    wait(function() return popup._thought_action_dialog and not host.busy_message end)
    local dialog=popup._thought_action_dialog
    assert(dialog.buttons[1][1].text==tr(label))
    dialog.buttons[1][1].callback()
    assert(UI:getTopmostVisibleWidget()==popup and offset()==before)
    return dialog
end
local old=action('Add to favorite thoughts')
local saved=assert(Favorites.find(host,library_account,'42','selected'))
assert(saved.content==shown[2].content and saved.author=='作者乙' and saved.book_title=='测试书')
assert(saved.range=='9-22' and saved.abstract=='引用乙' and saved.chapter_title=='第七章' and saved.chapter_uid=='7')
assert(not Favorites.find(host,library_account,'42','first'))
action('Remove from favorite thoughts')
assert(not Favorites.find(host,library_account,'42','selected'))
old.buttons[1][1].callback()
assert(not Favorites.find(host,library_account,'42','selected'))
prepare(3)
wait(function() return host.info end)
assert(host.info==tr('Could not match this thought. Refresh the chapter and try again.'))
assert(not Favorites.find(host,library_account,'42','private'))
assert(not Favorites.find(host,library_account,'42','other-public'))
prepare(2)
wait(function() return popup._thought_action_dialog end)
local stale=popup._thought_action_dialog
account='900001'
stale.buttons[1][1].callback()
assert(not Favorites.find(host,Favorites.account(host),'42','selected'))
account='900000'
assert(not Favorites.find(host,library_account,'42','selected'))
popup:onClose()
if host._thought_db then require('weread.lib.thought_db').close(host._thought_db) end
print('WEREAD_FAVORITE_CAPTURE='..mode)
