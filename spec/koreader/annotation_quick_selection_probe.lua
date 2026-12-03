-- Synthetic native picker: bounded current window, clear, paging and geometry.
require('ffi').log=function() end
require('setupkoenv')
assert(os.getenv('WEREAD_SYNTHETIC')=='1')
package.path=assert(arg[1])..'/?.lua;'..package.path
assert(dofile(arg[1]..'/spec/koreader/offline_network_guard.lua')())
G_reader_settings=require('luasettings'):wrap({})
G_reader_settings:saveSetting('language','zh_CN')
G_defaults=require('luadefaults'):open()
require('gettext').changeLang('zh_CN')
local Device=require('device');require('document/canvascontext'):init(Device)
local screen=Device.screen
local UI=require('ui/uimanager');UI:setRunForeverMode();UI:setInputTimeout(0)
local socket=require('socket')
local function until_true(check)
    local deadline=socket.gettime()+8
    while not check() do
        UI:setInputTimeout(0);UI:handleInput();socket.sleep(0.01)
        assert(socket.gettime()<deadline,'picker timeout')
    end
end
local chapters={}
for i=1,30 do chapters[i]={chapterUid=tostring(i),title='第'..i..'章 示例内容',level=1} end
local model=require('weread.lib.chapter_selection'):new(chapters,{},nil,9)
model:toggle(model.by_uid['1'])
local selected
local picker=require('weread.ui.annotation_chapter_picker').show{
    model=model,book_title='合成测试书籍',on_select=function(value) selected=value end}
UI:forceRePaint()
local size=picker[1]:getSize()
assert(size.w==screen:getWidth() and size.h==screen:getHeight(),
    string.format('picker bounds %dx%d for screen %dx%d; title=%d hint=%d body=%d action=%d quick=%d+%d',
        size.w,size.h,screen:getWidth(),screen:getHeight(),picker.title_bar:getSize().w,picker.hint:getSize().w,
        picker.body:getSize().w,picker.actions:getSize().w,picker.quick_add:getSize().w,picker.quick_clear:getSize().w))
assert(picker.quick_add.enabled and picker.quick_clear.enabled)
assert(picker.quick_add.dimen.x+picker.quick_add.dimen.w<=picker.quick_range.dimen.x
    and picker.quick_range.dimen.x+picker.quick_range.dimen.w<=picker.quick_clear.dimen.x)
assert(picker.quick_add.dimen.y+picker.quick_add.dimen.h<=picker.action_button.dimen.y)
local footer=picker.layout[#picker.layout]
assert(picker.action_button.dimen.y+picker.action_button.dimen.h<=footer[1].dimen.y)
if arg[2] then screen:shot(arg[2]);local shot=assert(io.open(arg[2],'rb'));assert(shot:close()) end
picker.quick_add:onTapSelectButton()
until_true(function() return model.count==11 end)
assert(model.by_uid['1'].selected and model.by_uid['9'].selected and model.by_uid['18'].selected
    and not model.by_uid['19'].selected)
picker.quick_add:onTapSelectButton()
for _=1,10 do UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01) end
assert(model.count==11)
picker.quick_clear:onTapSelectButton()
until_true(function() return model.count==0 end)
assert(not picker.quick_clear.enabled)
model:toggle(model.by_uid['1']);picker:rebuild();UI:forceRePaint()
picker.quick_range:onTapSelectButton()
until_true(function() return picker.range_mode end)
assert(not picker.action_button.enabled and not picker.quick_add.enabled)
local current_row=(9-1)%picker.per_page+1
picker.layout[current_row][1]:onTapSelectButton()
until_true(function() return picker.range_start==9 end)
assert(model.count==1)
UI:forceRePaint()
if arg[3] then screen:shot(arg[3]);local shot=assert(io.open(arg[3],'rb'));assert(shot:close()) end
picker:onNextPage()
UI:forceRePaint()
local last=(picker.page-1)*picker.per_page+1
picker.layout[1][1]:onTapSelectButton()
until_true(function() return not picker.range_mode end)
assert(model.count==last-9+2 and model.by_uid['1'].selected and model.by_uid[tostring(last)].selected)
picker.quick_range:onTapSelectButton()
until_true(function() return picker.range_mode end)
picker.quick_range:onTapSelectButton()
until_true(function() return not picker.range_mode end)
assert(model.count==last-9+2)
picker.quick_clear:onTapSelectButton()
until_true(function() return model.count==0 end)
picker.quick_range:onTapSelectButton()
until_true(function() return picker.range_mode end)
picker.layout[1][1]:onTapSelectButton()
until_true(function() return picker.range_start==last end)
picker:onPrevPage();UI:forceRePaint()
picker.layout[(9-1)%picker.per_page+1][1]:onTapSelectButton()
until_true(function() return not picker.range_mode end)
assert(model.count==last-9+1 and model.by_uid['9'].selected and model.by_uid[tostring(last)].selected)
picker.quick_clear:onTapSelectButton()
until_true(function() return model.count==0 end)
picker.quick_add:onTapSelectButton()
until_true(function() return model.count==10 end)
picker:onNextPage();picker:onPrevPage()
UI:forceRePaint()
picker.action_button:onTapSelectButton()
until_true(function() return selected~=nil end)
assert(#selected==10 and selected[1]==chapters[9] and selected[10]==chapters[18])
local host={showInputDialog=require('weread.ui.common').showInputDialog,
    showBusy=require('weread.ui.common').showBusy,closeBusy=require('weread.ui.common').closeBusy,
    showInfo=function() error('unexpected search message') end}
local function find(view,keyword)
    view.title_bar.left_icon_tap_callback()
    local popup=assert(view._shelf_popup)
    popup:setInputText(keyword)
    popup.buttons[1][2].callback()
    until_true(function() return not view._shelf_popup and not host._chapter_title_search end)
    UI:forceRePaint()
end
for _,index in ipairs{3,24} do chapters[index].title='合成重名 Chapter 章节' end
model=require('weread.lib.chapter_selection'):new(chapters,{},nil,24)
model:toggle(model.by_uid['1'])
selected=nil
picker=require('weread.ui.annotation_chapter_picker').show{
    host=host,model=model,book_title='合成测试书籍',on_select=function(value) selected=value end}
picker:rebuild(model.by_uid['24'],1)
local page,column,row=picker.page,picker.selected.x,picker.selected.y
assert(page>1 and picker.title_bar.has_left_icon)
find(picker,'  合成重名 CHAPTER  ')
assert(picker.page==1 and picker.matches[1]==3 and picker.matches[2]==24
    and model.count==1 and picker.quick_range.enabled)
assert(picker.layout[1][2].text=='3. '..chapters[3].title and picker.layout[2][2].text=='24. '..chapters[24].title)
picker.layout[2][1]:onTapSelectButton()
until_true(function() return model.count==2 end)
assert(model.by_uid['1'].selected and model.by_uid['24'].selected)
picker:onFindChapter()
local discarded=assert(picker._shelf_popup)
discarded:setInputText('未提交')
assert(discarded:onCloseDialog())
assert(not picker._shelf_popup and picker.search_query=='合成重名 CHAPTER')
find(picker,'第23章')
assert(#picker.matches==1 and picker.layout[1][2].text==chapters[23].title)
find(picker,'无匹配的合成章节')
assert(picker.matches and #picker.matches==0 and picker.pages==1 and model.count==2)
local filtered_size=picker[1]:getSize()
assert(filtered_size.w==screen:getWidth() and filtered_size.h==screen:getHeight())
find(picker,'')
assert(not picker.matches and picker.page==page and picker.selected.x==column and picker.selected.y==row)
assert(picker.layout[row][2].text==chapters[24].title)
find(picker,'合成重名')
picker.quick_range:onTapSelectButton()
until_true(function() return picker.range_mode end)
picker.layout[2][1]:onTapSelectButton()
until_true(function() return picker.range_start==24 end)
find(picker,'无匹配的合成章节')
assert(picker.range_start==24 and #picker.matches==0 and picker.quick_range.enabled)
find(picker,'合成重名 Chapter')
assert(picker.layout[1][1].enabled and picker.quick_range.enabled and picker.hint_text.text==
    require('weread.lib.i18n').tr('Choose the end. The range includes chapters hidden by the filter.'))
picker.layout[1][1]:onTapSelectButton()
until_true(function() return not picker.range_mode end)
assert(model.count==23 and not selected and model.by_uid['14'].selected and not model.by_uid['25'].selected)
find(picker,'')
assert(not picker.range_start and picker.page==page and model.count==23)
picker.action_button:onTapSelectButton()
until_true(function() return selected~=nil end)
assert(#selected==23 and selected[1]==chapters[1] and selected[2]==chapters[3] and selected[23]==chapters[24])

local choices={}
for index=1,30 do
    local title=(index==5 or index==24) and '合成同名云端章节' or '云端第'..index..'章'
    choices[index]={title=title,text=title,detail='本机配对',status='状态',
        current=index==24,select_enabled=index==24 or index==30,
        callback=function() selected=index end}
end
picker=require('weread.ui.annotation_chapter_picker').show{
    host=host,choices=choices,local_title='合成本机章节'}
page,row=picker.page,picker.selected.y
find(picker,'合成同名云端章节')
assert(picker.matches[1]==5 and picker.matches[2]==24
    and not picker.layout[1][1].enabled and picker.layout[2][1].enabled)
local function choice_title(index) return picker.layout[index][1].label_widget[2][1][1].text end
assert(choice_title(1)=='5. '..choices[5].title and choice_title(2)=='24. '..choices[24].title)
picker.layout[2][1]:onTapSelectButton()
until_true(function() return selected==24 end)
find(picker,'云端第30章')
assert(#picker.matches==1 and choice_title(1)==choices[30].title)
find(picker,'')
assert(picker.page==page and picker.selected.y==row)
picker:onClose()
print('PASS: offline chapter title search, source numbers for duplicates, selection/range/Back preservation and native layout')
UI:quit()
