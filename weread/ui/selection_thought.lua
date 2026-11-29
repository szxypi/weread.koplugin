-- Reader-owned selection action. Bounded native context capture cooperates
-- with the UI; source parsing/hashing and all HTTP stay in child processes.
local UI=require('ui/uimanager')
local Context=require('weread.lib.source_context')
local Reference=require('weread.lib.selection_reference')
local Bookmark=require('weread.lib.bookmark_reference')
local Editor=require('weread.ui.thought_editor')
local Popup=require('weread.ui.shelf_popup')
local Marks=require('weread.lib.my_cloud_marks')
local Style=require('weread.lib.mark_style')
local Color=require('weread.lib.mark_color')
local Identity=require('weread.lib.book_file_identity')
local DirectPath=require('weread.lib.native_direct_path')
local NativeAccess=require('weread.lib.native_read_access')
local Currentness=require('weread.lib.source_currentness')
local NetworkLink=require('weread.lib.network_link')
local _=require('weread.lib.plugin_util').tr
local M={KEY='04_weread_private_thought'}
local local_fallback={auth_expired=true,web_expired=true,rate_limited=true,transport=true,unavailable=true}
local function viewport_height(host)
    local get=host.progress_sync and host.progress_sync.get_viewport_height
    if type(get)~='function' then return nil end
    local ok,height=pcall(get)
    if not ok or type(height)~='number' or height~=height or height<=0 or height>65536 then return nil end
    return height
end
local function current(host,owner)
    return host._selection_thought_owner==owner and not owner.menu._shelf_closed
        and owner.document==(host.ui and host.ui.document) and owner.document.file==owner.source_file
        and owner.account~=nil and owner.account==host.library_db:accountKey() and owner.session==host._reader_session_gen
        and owner.epoch==(host.discovery_epoch or 0) and host.settings:auth_scope_matches(owner.scope)
        and owner.mode==(host.ui.view and host.ui.view.view_mode or 'page')
        and (owner.mode~='scroll' or owner.viewport_height==viewport_height(host))
        and (host._translation_mode==nil or host._translation_mode=='original')
        and Context.same_location(owner.location,Context.location(owner.document,owner.mode))
        and (not owner.direct or owner.offline_source
            or NativeAccess.matches(host.settings,owner.native) and Currentness.matches(host.settings,owner.web))
end
local function stop(host,owner)
    local notes=package.loaded['weread.ui.my_cloud_marks']
    if notes then notes.cancel_saved(host,owner.menu) end
    Editor.cancel(host,owner)
    require('weread.ui.mark_editor').cancel(host,owner)
    local navigation=package.loaded['weread.ui.my_mark_navigation']
    if navigation then navigation.cancel(host,owner) end
    if owner.task then UI:unschedule(owner.task);owner.task=nil end
    if owner.worker then owner.worker:cancel() end
end
function M.cancel(host)
    local owner=host._selection_thought_owner;host._selection_thought_owner=nil
    if not owner then return end
    stop(host,owner);owner.menu._shelf_closed=true;Popup.close(owner.menu);UI:close(owner.menu)
end
function M.view_changed(host)
    local owner=host._selection_thought_owner
    if owner and not current(host,owner) then owner.error='view_changed';M.cancel(host) end
end
local render
render=function(host,owner)
    if not current(host,owner) then return end
    Popup.redraw(owner.menu,function()
    if not current(host,owner) then return end
    local items={}
    if owner.reference then
        if owner.offline_source then items[#items+1]={text=_(owner.bookmarks
            and 'Save the bookmark locally and submit it later when connected.'
            or 'Offline draft uses cached chapter text. The source is checked again before submission.'),select_enabled=false} end
        if not owner.offline_source then
        items[#items+1]={text=_(owner.bookmarks and 'Save cloud bookmark' or 'Save highlight'),callback=function()
            if current(host,owner) then require('weread.ui.mark_editor').start(host,owner,owner.bookmarks and 'bookmark_create' or 'create',owner.reference,current,render) end
        end}
        end
        if owner.bookmarks then
            items[#items+1]={text=_('Save bookmark locally'),callback=function()
                require('weread.ui.mark_editor').save_bookmark_draft(host,owner,current)
            end}
        end
        items[#items+1]={text=_(owner.bookmarks and 'Bookmark source preview' or 'Quoted text'),callback=function()
            if current(host,owner) then Popup.show(owner.menu,require('weread.ui.thought_text').viewer{
                title=_(owner.bookmarks and 'Bookmark source preview' or 'Quoted text'),text=owner.reference.markText,add_default_buttons=true}) end
        end}
        if not owner.bookmarks then items[#items+1]={text=_('Write private thought'),callback=function()
            if current(host,owner) then Editor.start(host,owner,'create',owner.reference,current,render) end
        end} end
        if not owner.bookmarks and not owner.offline_source then
            local preferences={}
            preferences[#preferences+1]={model=Style,key='cloud_highlight_style',label='Default highlight style',prefix='default_highlight_style_'}
            preferences[#preferences+1]={model=Color,key='cloud_highlight_color',label='Default highlight color',prefix='default_highlight_color_'}
            for _i,preference in ipairs(preferences) do
                local choice=preference
                items[#items+1]={text=_(choice.label),mandatory=_(choice.model.labels[choice.model.default(host.settings)]),callback=function()
                    if not current(host,owner) then return end
                    local choices,dialog={}
                    for _j,value in ipairs(choice.model.values) do
                        choices[#choices+1]={{id=choice.prefix..value,
                            text=_(choice.model.labels[value])..(choice.model.default(host.settings)==value and ' ✓' or ''),callback=function()
                            if not current(host,owner) or not Popup.current(owner.menu,dialog) then return end
                            host.settings:set(choice.key,value);host.settings:flush()
                            Popup.close(owner.menu);render(host,owner)
                        end}}
                    end
                    dialog=require('ui/widget/buttondialog'):new{title=_(choice.label),buttons=choices}
                    Popup.show(owner.menu,dialog)
                end}
            end
        end
    else items[#items+1]={text=_(owner.error_message
        or (owner.bookmarks and 'Checking bookmark position…' or 'Checking selected text…')),select_enabled=false} end
    if owner.bookmarks then
        items[#items+1]={text=_('Local bookmark drafts'),callback=function()
            if current(host,owner) then require('weread.ui.mark_editor').bookmark_drafts(host,owner,current,render) end
        end}
    end
    if not owner.bookmarks then
    items[#items+1]={text=_('Local thought drafts'),callback=function()
        if current(host,owner) then Editor.drafts(host,owner,current,render) end
    end}
    items[#items+1]={text=_('Check last thought change'),callback=function()
        if current(host,owner) then Editor.check(host,owner,current,render) end
    end}
    end
    items[#items+1]={text=_('Check last cloud mark change'),callback=function()
        if current(host,owner) then require('weread.ui.mark_editor').check(host,owner,current,render) end
    end}
    owner.menu:switchItemTable(nil,items)
    end)
end
function M.open(host,selection,bookmark)
    M.cancel(host)
    local document=host.ui and host.ui.document;local id=host:detectWeReadBook()
    local direct=document and not id and DirectPath.contains(host.settings,document.file)
    if direct then
        local ok,raw=pcall(document.getDocumentFileContent,document,Identity.PATH)
        local identity=ok and Identity.decode(raw);id=identity and identity.book_id
    end
    if not document or not Marks.display_id(id) or not bookmark and (type(selection)~='table' or type(selection.text)~='string'
        or #selection.text==0 or type(selection.pos0)~='string' or type(selection.pos1)~='string'
        ) or bookmark and host.ui.highlight and host.ui.highlight.selected_text
        or host._translation_mode and host._translation_mode~='original' then return false end
    if not bookmark and #selection.text>4096 then host:showInfo(_('Select less text to write a WeRead thought.'));return false end
    local offline_source=(direct or bookmark) and not NetworkLink.available(host)
    local mode=host.ui.view and host.ui.view.view_mode or 'page'
    local owner={id=id,document=document,source_file=document.file,mode=mode,location=Context.location(document,mode),
        viewport_height=mode=='scroll' and viewport_height(host) or nil,
        account=host.library_db:accountKey(),scope=host.settings:get_auth_scope(),session=host._reader_session_gen,
        epoch=host.discovery_epoch or 0,thoughts=false,bookmarks=bookmark==true,imported=not Marks.id(id),direct=direct,
        offline_source=offline_source}
    if not owner.location or not owner.account or not host.settings:auth_scope_matches(owner.scope) then return false end
    if direct and not offline_source then
        owner.native=NativeAccess.capture(host.settings);owner.web=Currentness.capture(host.settings)
        if not owner.native or owner.native.renewal_pending or not owner.web or not owner.web.web
            or not owner.web.web.cookies or owner.web.web.cookies.wr_vid~=owner.scope.vid then
            owner.offline_source=true
        end
    end
    local menu=host:showList(_(bookmark and 'Save cloud bookmark' or 'WeRead highlight or thought'),
        {{text=_(bookmark and 'Checking bookmark position…' or 'Checking selected text…'),select_enabled=false}})
    if not menu then return false end
    owner.menu=menu;host._selection_thought_owner=owner
    local closed=menu.onCloseWidget
    menu.onCloseWidget=function(instance,...)
        instance._shelf_closed=true;Popup.close(instance);stop(host,owner)
        if host._selection_thought_owner==owner then host._selection_thought_owner=nil end
        if closed then return closed(instance,...) end
    end
    local function unavailable(reason)
        if not current(host,owner) then return end
        owner.error=reason or owner.error or 'selection_unavailable'
        local message=direct and owner.offline_source and 'The offline chapter source is unavailable. Reconnect and select this text again.'
            or direct and owner.error=='auth_expired' and 'Authorize or renew E-Ink login in settings, then try again.'
            or direct and owner.error=='web_expired' and 'Log in again to verify the selected text.'
            or direct and owner.error=='rate_limited' and 'WeRead is limiting requests. Please try again later.'
            or bookmark and 'This page could not be matched to a bookmark position in the original source. Try a text page or download this chapter again.'
            or 'This selection could not be matched to the original source. Try another passage or download this chapter again.'
        if bookmark then
            owner.error_message='This page could not be matched to a bookmark position in the original source. Try a text page or download this chapter again.'
            render(host,owner)
        else M.cancel(host);host:showInfo(_(message)) end
    end
    local function begin_capture()
    local function direct_metadata(doc,book,render_path)
        local e=owner.direct_entry
        if doc~=document or book~=id or render_path~='OEBPS/text/chapter.xhtml' or not e then return nil end
        local identity=Identity.read_document(doc,book)
        if identity.file_id~=e.file_id or identity.book_id~=e.book_id or identity.book_version~=e.book_version then return nil end
        return {metadata=e.file_id..e.source_sha256,identity=identity,chapter_uid=e.chapter_uid}
    end
    owner.thread=coroutine.create(function()
        if bookmark then
            local input=Context.capture(document,id,owner.location,{viewport_height=owner.viewport_height,is_current=function() return current(host,owner) end,
                yield=function() coroutine.yield() end,metadata_resolver=direct and direct_metadata or nil})
            if not input or input.error then owner.error=input and input.error;return nil end
            if not direct then input.chapters=host.library_db:getChapters(id) end;return input
        end
        local inputs={text=selection.text,chapters=not direct and host.library_db:getChapters(id) or nil}
        for _i,pair in ipairs({{'first',selection.pos0},{'last',selection.pos1}}) do
            local location={xpointer=document:getNormalizedXPointer(pair[2]),page=owner.location.page,pos=owner.location.pos,view_mode=mode}
            if not location.xpointer or not location.xpointer:find('/text()',1,true) then return nil end
            inputs[pair[1]]=Context.capture(document,id,location,{is_current=function() return current(host,owner) end,
                yield=function() coroutine.yield() end,metadata_resolver=direct and direct_metadata or nil})
            if inputs[pair[1]].error then owner.error=inputs[pair[1]].error;return nil end
        end
        return inputs
    end)
    local advance
    advance=function()
        owner.task=nil
        if not current(host,owner) then
            owner.error='session_changed'
            if host._selection_thought_owner==owner then M.cancel(host) end
            return
        end
        local ok,input=coroutine.resume(owner.thread)
        if not ok then unavailable();return end
        if coroutine.status(owner.thread)~='dead' then owner.task=advance;UI:scheduleIn(.1,advance);return end
        owner.thread=nil
        if not input then unavailable();return end
        owner.worker=require('weread.lib.memory_worker'):new{scheduler=UI,codec=host.client}
        local started=owner.worker:start(function()
            local row,reason
            if direct then
                local function active() return host.settings:auth_scope_matches(owner.scope) end
                local refs=require('weread.lib.native_direct_reference')
                if owner.offline_source then
                    row,reason=refs.capture_cached(host.settings,host.library_db,owner.direct_entry,owner.source_file,input,owner.scope,bookmark)
                else
                    row,reason=refs.capture(host.client,host.settings,owner.direct_entry,
                        owner.source_file,input,owner.native,owner.web,active,bookmark,host.library_db)
                    if not row and local_fallback[reason] then
                        local draft=refs.capture_cached(host.settings,host.library_db,owner.direct_entry,owner.source_file,input,owner.scope,bookmark)
                        if draft then return {reference=draft,offline=true} end
                    end
                end
            else row,reason=(bookmark and Bookmark or Reference).capture_native(input) end
            return {reference=row,reason=reason}
        end,function(result)
            if not current(host,owner) then
                owner.error='session_changed'
                if host._selection_thought_owner==owner then M.cancel(host) end
                return
            end
            local row=type(result)=='table' and result.reference
            local local_source=owner.offline_source or type(result)=='table' and result.offline==true
            if not row or not (bookmark and Bookmark or Reference).valid(row,id,direct and local_source==true) then
                unavailable(type(result)=='table' and result.reason);return
            end
            owner.offline_source=local_source
            owner.reference=row;render(host,owner)
        end)
        if not started then unavailable() end
    end
    owner.task=advance;UI:scheduleIn(.1,advance);return true
    end
    if not direct then return begin_capture() end
    owner.worker=require('weread.lib.memory_worker'):new{scheduler=UI,codec=host.client}
    local started=owner.worker:start(function()
        local entry=require('weread.lib.native_direct_cache').identify(host.settings,owner.scope.vid,owner.source_file,function()
            return host.settings:auth_scope_matches(owner.scope)
        end)
        return {entry=entry,offline=entry~=nil and (owner.offline_source or not host:isNetworkOnline()
            or bookmark==true and entry.chapter_idx==nil)}
    end,function(result)
        if not current(host,owner) then
            if host._selection_thought_owner==owner then M.cancel(host) end
            return
        end
        local e=type(result)=='table' and result.entry
        if not e or e.book_id~=id or not require('weread.lib.native_direct_cache').valid_entry(e,id,owner.scope.vid) then unavailable();return end
        owner.offline_source=result.offline==true
        owner.direct_entry=e;begin_capture()
    end)
    if not started then unavailable();return false end
    return true
end
function M.open_bookmark(host) return M.open(host,nil,true) end
function M.detach(host)
    M.cancel(host)
    local hook=host._selection_thought_hook;host._selection_thought_hook=nil
    if hook and hook.target._highlight_buttons and hook.target._highlight_buttons[M.KEY]==hook.factory then
        hook.target:removeFromHighlightDialog(M.KEY)
    end
end
function M.attach(host)
    M.detach(host)
    local highlight=host.ui and host.ui.highlight
    if not highlight or type(highlight.addToHighlightDialog)~='function' or type(highlight.removeFromHighlightDialog)~='function' then return false end
    local function factory(this)
        return {id='weread_selection_thought',text=_('WeRead highlight or thought'),show_in_highlight_dialog_func=function()
            return (Marks.display_id(host._current_weread_book_id)~=nil or host.ui and host.ui.document
                and DirectPath.contains(host.settings,host.ui.document.file)) and this.selected_text and type(this.selected_text.text)=='string'
                and #this.selected_text.text>0 and this.select_mode~=true and host.library_db:accountKey()~=nil
                and (host._translation_mode==nil or host._translation_mode=='original')
        end,callback=function()
            local hook=host._selection_thought_hook
            if not hook or hook.factory~=factory or hook.target~=this or not host.ui or not host.ui.document then return end
            local selected=this.selected_text
            if not selected then return end
            local copy={text=selected.text,pos0=selected.pos0,pos1=selected.pos1};local document=host.ui.document
            local session,scope,account,epoch=host._reader_session_gen,host.settings:get_auth_scope(),host.library_db:accountKey(),host.discovery_epoch or 0
            this:onClose()
            -- Opening the menu for a saved native highlight has no hold_pos;
            -- ReaderHighlight:clear() then keeps selected_text. Consume only
            -- this transient copy so later source/progress work is not blocked.
            if this.selected_text==selected then this.selected_text=nil end
            UI:scheduleIn(.1,function()
                if host.ui.document==document and session==host._reader_session_gen and host.settings:auth_scope_matches(scope)
                    and account==host.library_db:accountKey() and epoch==(host.discovery_epoch or 0) then M.open(host,copy) end
            end)
        end}
    end
    highlight:addToHighlightDialog(M.KEY,factory);host._selection_thought_hook={target=highlight,factory=factory};return true
end
return M
