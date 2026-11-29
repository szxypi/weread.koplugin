-- Private one-shot direct-chapter highlight lifecycle, supervised by the host.
require('jit').off();require('ffi').log=function() end;require('setupkoenv')
assert(os.getenv('WEREAD_DIRECT_OWNER_TMPFS')=='1')
package.path=assert(arg[1])..'/?.lua;'..package.path
G_reader_settings=require('luasettings'):wrap({});G_defaults=require('luadefaults'):open()
local Device=require('device');require('document/canvascontext'):init(Device)
local json=require('json');local size=assert(tonumber(io.stdin:read('*l')));assert(size>0 and size<=262144)
local input=json.decode(assert(io.stdin:read(size)));local trial=assert(input.trial)
local bookmark=trial.bookmark==true
local local_draft=type(input.mock_endpoint)=='string'
local online=not local_draft
local txt=input.plain_text==true
assert(not txt or input.book_version==0)
local cfg=not txt and assert(input.selection_preview)
_G._direct_trial_error_token=trial.rpc_token
local ffi=require('ffi');local parent=tonumber(ffi.C.getpid())
local function rpc(kind,seq,extra)
    local value=extra or {};value.kind,value.seq=kind,seq
    local raw=json.encode(value);assert(#raw<16000)
    io.stdout:write('\nWEREAD_NATIVE_THOUGHT_'..trial.rpc_token..'_STEP='..raw..'\n');io.stdout:flush()
    local line=assert(io.stdin:read('*l'));assert(#line<=16384);local answer=json.decode(line)
    assert(answer.kind==kind and answer.seq==seq and answer.ok==true,'direct_selection_trial/rejected')
end
local home=assert(os.getenv('KO_HOME'));assert(home:match('^/dev/shm/'))
local scope={vid=input.credentials.vid,epoch=1}
local changed_preferences=false
local settings={data_dir=home,cache_dir=home,mock_endpoint=type(input.mock_endpoint)=='string' and input.mock_endpoint or nil,get=function(_,key,default)
    if key=='cookies' then return input.web_cookies end
    if key=='account' then return {user_vid=scope.vid} end
    if changed_preferences then
        if key=='cloud_highlight_style' then return 2 end
        if key=='cloud_highlight_color' then return 5 end
    end
    return default
end,get_book=function() return nil end,get_auth_scope=function() return scope end,
    auth_scope_matches=function(_,value) return value==scope end}
local credentials={read=function() return input.credentials,1,nil,false end}
local Access=require('weread.lib.native_read_access');local capture=Access.capture
Access.capture=function(s,existing) return capture(s,existing or credentials) end
local client=require('weread.lib.client'):new(settings);local request=client.request
local gate;local sequence=1
local native='https://i.weread.qq.com';local web='https://weread.qq.com'
local writes={[native..'/book/addBookmark']=bookmark and 'bookmark_create' or 'create',
    [native..'/book/removeBookmark']=bookmark and 'bookmark_delete' or 'delete'}
client.request=function(self,options)
    assert(online,'offline annotation draft made a request')
    local url,headers=options.url,options.headers or {};assert(options.skip_cookie and options.persist_response_cookies==false and options.sensitive)
    local operation=writes[url]
    if operation then
        assert(options.method=='POST' and tonumber(ffi.C.getpid())~=parent and gate and type(options.body)=='string')
        local body=json.decode(options.body);local permit=gate:claim(operation,body)
        rpc(trial.armed and 'claim' or 'dry_body',sequence,{body=body})
        if not permit then error('direct_selection_trial/blocked',0) end
    elseif url==native..'/book/info?bookId='..input.book_id
        or url==native..'/book/bookmarklist?bookId='..input.book_id..'&synckey=0'
        or url==native..'/review/list?bookId='..input.book_id..'&listType=11&listMode=0&mine=1&synckey=0&count=20' then assert(options.method=='GET')
    elseif url==native..'/book/chapterInfos' then
        local body=json.decode(options.body);assert(options.method=='POST' and #body.bookIds==1 and body.bookIds[1]==input.book_id
            and body.synckeys[1]==0 and body.updateTimes[1]==0 and body.maxfreeIdx[1]==0)
    elseif url:find(native..'/book/chapterdownload?',1,true)==1 then
        local query=txt and 'chapters='..input.uid..'&bookType=txt&bookVersion=0&' or 'chapters=0%2C'..input.uid..'&'
        assert(options.method=='GET' and url:find('bookId='..input.book_id..'&',1,true)
            and url:find(query,1,true) and url:find('stopAutoPayWhenBNE=1',1,true))
    elseif url==web..'/api/userInfo?userVid='..scope.vid then assert(options.method=='GET')
    elseif url==web..'/web/book/chapterInfos' then
        local body=json.decode(options.body);assert(options.method=='POST' and #body.bookIds==1 and body.bookIds[1]==input.book_id)
        for key in pairs(body) do assert(key=='bookIds') end
    elseif url==require('weread.lib.protocol').reader_url(input.book_id,input.uid) then assert(options.method=='GET')
    elseif url==web..'/web/book/chapter/e_0'
        or txt and (url==web..'/web/book/chapter/t_0' or url==web..'/web/book/chapter/t_1')
        or not txt and (url==web..'/web/book/chapter/e_1' or url==web..'/web/book/chapter/e_3') then
        local body=json.decode(options.body);local p=require('weread.lib.protocol')
        assert(options.method=='POST' and body.b==p.e(input.book_id) and body.c==p.e(input.uid)
            and body.sc==1 and body.prevChapter==false and body.st==0)
        local allowed={b=true,c=true,r=true,ct=true,ps=true,pc=true,sc=true,prevChapter=true,st=true,s=true}
        local count=0;for key in pairs(body) do assert(allowed[key]);count=count+1 end;assert(count==10)
    else error('direct_selection_trial/unexpected_request',0) end
    if url:find(native,1,true)==1 then assert(headers.vid==scope.vid and headers.accessToken==input.credentials.accessToken and not headers.Cookie) end
    return request(self,options)
end
local UI=require('ui/uimanager');local socket=require('socket');local Reader=require('apps/reader/readerui')
local function wait(predicate)
    local deadline=socket.gettime()+150
    while not predicate() do assert(socket.gettime()<deadline,'direct_selection_trial/timeout');UI:setInputTimeout(0);UI:handleInput();socket.sleep(.01) end
end
Reader:showReader(input.path);wait(function() return Reader.instance and Reader.instance.document end)
local reader=Reader.instance;local library=require('weread.lib.library_db'):new(settings)
local entry=assert(require('weread.lib.native_direct_cache').identify(settings,scope.vid,input.path,function() return true end))
assert(entry.book_id==input.book_id and entry.chapter_uid==input.uid and entry.source_sha256==input.source_sha256)
local host={ui=reader,settings=settings,client=client,library_db=library,_reader_session_gen=1,
    isNetworkConnected=function() return online end,isNetworkOnline=function() return online end,
    showBusy=function(self,label,cancel) self.busy_message=require('ui/widget/infomessage'):new{text=label,callback=cancel};UI:show(self.busy_message) end,
    closeBusy=function(self) UI:close(self.busy_message);self.busy_message=nil end,
    showInputDialog=function(_,dialog) UI:show(dialog) end,showInfo=function(self,message) self.checked_message=message end,
    detectWeReadBook=function() return nil end,showList=require('weread.ui.common').showList}
local gatepath=assert(arg[3]);gate=dofile(gatepath):new({permit_writes=trial.armed,book_id=input.book_id,
    bookmarks=bookmark,original_ids=trial.original_ids,create_body=trial.create_body,
    source_format=txt and 'web_txt' or nil},library,client,home)
local Selection=require('weread.ui.selection_thought')
host.closeWeReadUI=Selection.cancel
local function open_selection()
    host.checked_message=nil
    assert(Selection.attach(host))
    if bookmark then
        reader.rolling:onGotoPage(1);reader.document:clearSelection();UI:forceRePaint()
        if txt then
            assert(require('weread.ui.reader_navigation').onShowWeReadQuickMenu(host))
            local button
            wait(function()
                local menu=UI:getTopmostVisibleWidget()
                button=menu and menu.getButtonById and menu:getButtonById('native_save_bookmark')
                return button or host.checked_message~=nil
            end)
            assert(button and button.enabled~=false,'TXT bookmark menu entry unavailable')
            button:onTapSelectButton()
        else
            assert(Selection.open_bookmark(host),'direct bookmark entry unavailable')
        end
    else
        local text=txt and trial.create_body.markText or cfg.reference.markText
        local matches=assert(reader.document:findAllText(text,false,0,3,false,0))
        assert(#matches==1 and matches[1].start and matches[1]['end'])
        local first,last=matches[1].start,matches[1]['end'];reader.rolling:onGotoXPointer(first);UI:forceRePaint()
        local selected=reader.document:getTextFromXPointers(first,last)
        assert(selected==text,'selected native text differs from source')
        reader.highlight.selected_text={text=selected,pos0=first,pos1=last};reader.highlight:onShowHighlightMenu();UI:forceRePaint()
        assert(reader.highlight.highlight_dialog.buttontable:getButtonById('weread_selection_thought')):onTapSelectButton()
    end
    wait(function() return host._selection_thought_owner~=nil or host.checked_message~=nil end)
    local owner=assert(host._selection_thought_owner)
    wait(function() return owner.reference~=nil or owner.error~=nil or host.checked_message~=nil end)
    return owner
end
local owner=open_selection()
local row=assert(owner.reference)
if txt then
    assert(row.range==trial.create_body.range and row.markText==trial.create_body.markText
        and row.chapterUid==tonumber(input.uid) and row.chapterIdx==input.chapter_idx and row.source.book_id==input.book_id
        and row.source.chapter_uid==input.uid and row.source.raw_sha256==input.source_sha256
        and row.source.raw_bytes==input.source_bytes,'TXT mark differs from the independent raw-source check')
else
    local expected=cfg.reference
    assert(row.range==(bookmark and trial.create_body.range or expected.range)
        and row.markText==(bookmark and trial.create_body.markText or expected.markText)
        and (bookmark or row.bookmarkId==expected.bookmarkId)
        and row.chapterUid==expected.chapterUid and row.source.book_id==expected.source.book_id
        and row.source.chapter_uid==expected.source.chapter_uid and row.source.raw_sha256==expected.source.raw_sha256
        and row.source.raw_bytes==expected.source.raw_bytes)
end
local tr=require('weread.lib.plugin_util').tr
local function tap(id)
    UI:forceRePaint();assert(owner.menu._shelf_popup.button_table:getButtonById(id)):onTapSelectButton()
end
local function choose(text)
    for _,item in ipairs(owner.menu.item_table) do
        if item.text==tr(text) then item.callback();return end
    end
    error('direct_selection_trial/missing_bookmark_action')
end
local Service=require('weread.lib.mark_edit_service');local journal=Service.new_journal(library,client,{highlights=not bookmark})
local function drafts()
    choose(bookmark and 'Local bookmark drafts' or 'Local highlight drafts')
    wait(function() local popup=owner.menu._shelf_popup;return popup and popup.item_table end)
    local items=owner.menu._shelf_popup.item_table
    assert(#items==1)
    items[1].callback()
end
if local_draft then
    assert(owner.offline_source)
    local save=bookmark and 'Save bookmark locally' or 'Save highlight locally'
    choose(save);choose(save)
    assert(host.checked_message==tr(bookmark and 'Bookmark draft saved on this device.' or 'Highlight draft saved on this device.')
        and #assert(journal:drafts())==1)
    changed_preferences=not bookmark
    Selection.cancel(host)
    reader:onClose(false);Reader:showReader(input.path)
    wait(function() return Reader.instance and Reader.instance.document end)
    reader=Reader.instance;host.ui=reader;host._reader_session_gen=2
    owner=open_selection()
    assert(owner.reference and owner.reference.bookmarkId==row.bookmarkId)
    drafts();tap(bookmark and 'open_local_bookmark' or 'open_local_highlight')
    wait(function() return not owner.navigation end)
    assert(not host._selection_thought_owner,'local annotation navigation did not finish')
    owner=open_selection()
    assert(owner.reference)
    drafts();online=true
end
local function perform(kind,reference)
    host.checked_message=nil
    if kind=='create' then
        if local_draft then tap(bookmark and 'submit_bookmark_draft' or 'submit_highlight_draft')
        else choose(bookmark and 'Save cloud bookmark' or 'Save highlight') end
    else
        local editor=require('weread.ui.mark_editor')
        assert(editor.start(host,owner,kind,reference,function(h,o) return h._selection_thought_owner==o end))
    end
    wait(function() return not owner.mark_editor or owner.mark_editor.service.preview end)
    assert(owner.mark_editor and owner.mark_editor.service.preview)
    tap('confirm_highlight_change');wait(function() return not owner.mark_editor end)
end
perform('create',row)
if local_draft then
    local values=assert(journal:drafts())
    if journal:read().phase=='pending' then
        assert(#values==1 and not journal:delete_draft(values[1]),'pending draft was lost or removable')
    else assert(#values==0,'confirmed draft was not removed') end
end
if not trial.armed then
    assert(gate:read().phase=='blocked' and journal:read().phase=='pending')
    print('WEREAD_NATIVE_THOUGHT_'..trial.rpc_token..'_RESULT='..json.encode{result='PASS',steps=0,posts=0,blocked=true});return
end
assert(host.checked_message==tr(bookmark and 'Cloud bookmark change verified.' or 'Cloud highlight change verified.') and journal:read().phase=='idle')
local cache=Service.new_cache(library,client);local target;local original={}
for _,id in ipairs(trial.original_ids) do original[id]=true end
for _,item in ipairs(assert(cache:read(input.book_id)).updated) do
    if not original[item.bookmarkId] then assert(not target);target=item end
end
assert(target);rpc('verified',1,{created_id=target.bookmarkId});gate:advance(target.bookmarkId);sequence=2
if txt then
    Selection.cancel(host);host.checked_message=nil
    local Marks=require('weread.ui.my_cloud_marks')
    host.showMyCloudBookmarks=function(self,id) return Marks.show(self,id,'bookmarks') end
    -- The reader passes an options table. The low-level list expects the
    -- optional view name in that argument, so mirror the real plugin method.
    host.showMyCloudMarks=function(self,id) return Marks.show(self,id) end
    assert(require('weread.ui.native_direct_navigation').open_notes(host,bookmark and 'bookmarks' or 'marks'))
    wait(function() return host._my_marks_owner or not host._native_direct_navigation and not host._my_marks_loading_source end)
    owner=assert(host._my_marks_owner)
    local selected
    for _,item in ipairs(owner.menu.item_table) do
        if item.my_note_id==target.bookmarkId then selected=item;break end
    end
    assert(selected,'new TXT mark missing from the list').callback()
    tap(bookmark and 'delete_bookmark' or 'delete_highlight')
    wait(function() return not owner.mark_editor or owner.mark_editor.service.preview end)
    assert(owner.mark_editor and owner.mark_editor.service.preview)
    tap('confirm_highlight_change');wait(function() return not owner.mark_editor end)
    Marks.cancel(host)
else
    perform(bookmark and 'bookmark_delete' or 'delete',target)
end
assert(host.checked_message==tr(bookmark and 'Cloud bookmark change verified.' or 'Cloud highlight change verified.') and journal:read().phase=='idle')
rpc('verified',2,{created_id=target.bookmarkId})
Selection.cancel(host)
print('WEREAD_NATIVE_THOUGHT_'..trial.rpc_token..'_RESULT='..json.encode{result='PASS',steps=2,posts=2,blocked=false})
