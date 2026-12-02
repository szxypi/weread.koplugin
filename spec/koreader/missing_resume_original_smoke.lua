-- Use a linked local original when an imported book's exact cached chapter is absent.
require('setupkoenv')
local home=assert(os.getenv('KO_HOME'))
G_defaults=require('luadefaults'):open()
G_reader_settings=require('luasettings'):open(home..'/settings.reader.lua')
G_reader_settings:saveSetting('extra_plugin_paths',{home..'/plugins'})
G_reader_settings:saveSetting('language','zh_CN')
require('gettext').changeLang('zh_CN')
package.path=home..'/plugins/weread.koplugin/?.lua;'..package.path
require('document/canvascontext'):init(require('device'))
local Common=require('weread.ui.common')
Common.isNetworkOnline=function() return false end
Common.isNetworkConnected=Common.isNetworkOnline
Common.isNetworkLinkAvailable=Common.isNetworkOnline
local marker=home..'/missing-resume-original-unexpected-http'
local Client=require('weread.lib.client')
function Client:request()
    local file=assert(io.open(marker,'wb'));file:close()
    error('offline original recovery attempted HTTP',0)
end
local Loader=require('pluginloader')
Loader.enabled_plugins,Loader.disabled_plugins,Loader.loaded_plugins={},{},{}
for _,entry in ipairs(Loader:_discover()) do if entry.name=='weread' then Loader:_load{entry} end end
assert(#Loader.enabled_plugins==1)

local UI=require('ui/uimanager')
local FM=require('apps/filemanager/filemanager')
local Reader=require('apps/reader/readerui')
local socket=require('socket')
local Original=require('weread.lib.personal_original')
local Upload=require('weread.lib.personal_upload')
local Content=require('weread.lib.content')
local Identity=require('weread.lib.book_file_identity')
local tr=require('weread.lib.i18n').tr
UI:setRunForeverMode()
UI:setInputTimeout(0)

local host
local function file_manager()
    if not FM.instance then FM:showFiles(home) end
    host=assert(FM.instance.weread)
    assert(host.settings.mock_endpoint and host.settings.mock_endpoint:match('^http://127%.0%.0%.1:%d+$'))
end
local function pump(predicate)
    local deadline=socket.gettime()+12
    repeat
        UI:shiftScheduledTasksBy(-1e9)
        UI:setInputTimeout(0)
        UI:handleInput()
        if predicate() then return end
        assert(socket.gettime()<deadline,'linked original missing-resume deadline')
        socket.sleep(.01)
    until false
end
local function text_file(path,content)
    local file=assert(io.open(path,'wb'))
    assert(file:write(content));assert(file:close())
end
local function switch_account(vid)
    local settings=host.settings
    settings:set('account',{user_vid=vid,login_method='qr'})
    settings:set('cookies',{})
    settings:set('read_report',{enabled=false})
    assert(settings:flush())
end

file_manager()
switch_account('900000')
local id='CB_MissingResumeOriginal'
local account=host.library_db:accountKey()
local original=home..'/MissingResumeOriginal.txt'
local book={book_id=id,title='合成离线原版本',bookVersion=7,_library_account_key=account}
local chapter={chapterUid='2',chapterIdx=2,title='合成已下载章节',wordCount=4000}
local target={chapterUid='4',chapterIdx=4,title='合成未下载章节',wordCount=4000}
local body='<html><body>'..('<p>Only the downloaded chapter is saved in this converted edition.</p>'):rep(200)..'</body></html>'
local function archive(row)
    return assert(Content.save_chapter_epub(host.settings,book,row,body,{},nil,Identity.capture(book)))
end
local alternate=archive(chapter)
assert(host.settings:record_download(id,book,{cached_file=alternate,cached_chapters={['2']=alternate}}))
assert(host.library_db:putBook(book) and host.library_db:putChapters(id,{chapter,target}))
local pending={book_id=id,chapter_uid=4,chapter_idx=4,percent=78}
local local_pos={book_id=id,chapter_uid=2,chapter_idx=2,percent=25}
assert(host.settings:patch_reading_state(id,{pending_upload_position=pending,pending_upload_account=account,
    last_local_position=local_pos,last_local_account=account}))
local function preserved()
    local current=assert(host.settings:get_book(id))
    for key,value in pairs(pending) do assert(current.pending_upload_position[key]==value) end
    for key,value in pairs(local_pos) do assert(current.last_local_position[key]==value) end
    assert(current.pending_upload_account==account and current.last_local_account==account)
end

text_file(original,('Native local text. This page stays separate from the converted edition.\n\n'):rep(180))
assert(Original.remember(host,id,assert(Upload.capture(original))))
local function read_from_detail()
    host:closeWeReadUI()
    local detail=assert(host:showBookMenu(book))
    for _,button in ipairs(detail._footer_actions) do
        if button.text==tr('▤ Read') then button.callback();return detail end
    end
    error('detail did not expose Read',0)
end
local function warning()
    pump(function() return host._missing_resume_confirmation end)
    local dialog=assert(host._missing_resume_confirmation.dialog)
    assert(dialog.ok_text==tr('Read cached copy') and not Reader.instance)
    return dialog
end
local function original_choice(dialog)
    for _,row in ipairs(dialog.other_buttons or {}) do
        for _,button in ipairs(row) do
            if button.text==tr('Read original file') then return button.callback end
        end
    end
    error('missing-resume warning did not offer the linked original',0)
end
local function reader_at(path)
    pump(function() return Reader.instance and Reader.instance.weread and Reader.instance.document.file==path end)
    return Reader.instance
end

read_from_detail()
local cancelled=warning()
local retired=original_choice(cancelled)
cancelled.cancel_callback()
retired()
assert(not Reader.instance and not host._cached_chapter_open and not host._missing_resume_confirmation)
preserved()

read_from_detail()
local old=original_choice(warning())
switch_account('951727')
assert(not Original.snapshot(host,id))
old()
assert(not Reader.instance and not host._cached_chapter_open,'foreign account used an old original button')
host:closeWeReadUI()
switch_account('900000')
old()
assert(not Reader.instance and not host._cached_chapter_open,'old page regained authority after switching back')

read_from_detail()
local replaced=original_choice(warning())
assert(os.rename(original,original..'.saved'))
text_file(original,'Unrelated replacement file.')
local notice
local show_info=host.showInfo
host.showInfo=function(_,message) notice=message end
replaced()
pump(function() return notice end)
assert(not Reader.instance and notice==tr('The local original file is unavailable or has changed.'))
host.showInfo=show_info
assert(os.remove(original) and os.rename(original..'.saved',original))
preserved()

read_from_detail()
local unlinked=original_choice(warning())
assert(Original.forget(host,id,assert(Original.snapshot(host,id))))
notice=nil;host.showInfo=function(_,message) notice=message end
unlinked()
pump(function() return notice end)
assert(not Reader.instance and notice==tr('The local original file is unavailable or has changed.'))
host.showInfo=show_info
read_from_detail()
local only_cached=warning()
assert(not only_cached.other_buttons,'a removed association was offered on a new warning')
only_cached.cancel_callback()
assert(Original.remember(host,id,assert(Upload.capture(original))))

read_from_detail()
original_choice(warning())()
local reader=reader_at(original)
assert(reader.weread._personal_original_local_only==original and not reader.weread:detectWeReadBook())
reader.rolling:onGotoViewRel(1)
assert(reader.document:getCurrentPage()==2)
reader:onClose();file_manager();preserved()

assert(host.library_db:cacheShelf({book},{}))
local shelf_settings=host.settings:get('shelf')
shelf_settings.tap_to_read=true
host.settings:set('shelf',shelf_settings)
host:showBookshelf(false)
local shelf=assert(host.shelf_view)
local selected=assert(shelf.books[1])
assert((selected.book_id or selected.bookId)==id)
shelf.on_select(selected,'books')
original_choice(warning())()
reader=reader_at(original)
assert(reader.document:getCurrentPage()==2,'shelf Read lost the linked file’s own saved page')
reader:onClose();file_manager();preserved()

read_from_detail()
warning().ok_callback()
reader=reader_at(alternate)
reader:onClose();file_manager()
local desired=archive(target)
assert(host.settings:record_download(id,book,{cached_file=alternate,cached_chapters={['2']=alternate,['4']=desired}}))
assert(host.settings:patch_reading_state(id,{pending_upload_position=pending,pending_upload_account=account}))
read_from_detail()
reader_at(desired):onClose()
assert(not io.open(marker,'rb'),'offline alternate reading made an HTTP request')
print('PASS: missing imported chapter offered the linked original without replacing its pending position; alternate EPUB and exact resume still work')
