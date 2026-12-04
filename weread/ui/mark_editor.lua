-- Native highlight confirmation and read-only recovery. Submitted work is
-- never replayed; source, account, reader and menu guards survive each step.
local UI=require('ui/uimanager')
local Popup=require('weread.ui.shelf_popup')
local Service=require('weread.lib.mark_edit_service')
local NetworkLink=require('weread.lib.network_link')
local CloudRequest=require('weread.ui.cloud_note_request')
local Draft=require('weread.lib.mark_draft')
local Style=require('weread.lib.mark_style')
local Color=require('weread.lib.mark_color')
local Store=require('weread.lib.thought_edit_store')
local Util=require('weread.lib.plugin_util')
local _,T=Util.tr,Util.T
local M={}
local bookmark_draft={operation='bookmark_create',delete_operation='bookmark_delete',delete_title='Bookmark deletion request',
    kind='Bookmark',title='Local bookmark draft',list='Local bookmark drafts',
    offer='WeRead is temporarily unavailable. Save this bookmark as a local draft?',save_label='Save bookmark locally',
    saved='Bookmark draft saved on this device.',save_error='Could not save this bookmark draft.',
    open='Open bookmark position',submit='Submit bookmark draft',deleted='Local bookmark draft deleted.',
    checking='Checking bookmark position…',empty='No local bookmark drafts for this book.',
    open_id='open_local_bookmark',submit_id='submit_bookmark_draft',delete_id='delete_bookmark_draft'}
local highlight_draft={operation='create',delete_operation='delete',delete_title='Highlight deletion request',
    kind='Highlight',title='Local highlight draft',list='Local highlight drafts',
    offer='WeRead is temporarily unavailable. Save this highlight as a local draft?',save_label='Save highlight locally',
    saved='Highlight draft saved on this device.',save_error='Could not save this highlight draft.',
    open='Open highlighted text',submit='Submit highlight draft',deleted='Local highlight draft deleted.',
    checking='Checking this highlight…',empty='No local highlight drafts for this book.',
    open_id='open_local_highlight',submit_id='submit_highlight_draft',delete_id='delete_highlight_draft'}
local appearance_title='Highlight appearance draft'
local appearance_error='Could not save highlight appearance. Reopen the highlight or check pending changes.'
local function display(host,action,value)
    local module=package.loaded['weread.ui.personal_marks'];if module then module[action](host,value) end
end
local function alive(ctx) return ctx.owner.mark_editor==ctx and ctx.current(ctx.host,ctx.owner) end
local function connected(ctx) return alive(ctx) and NetworkLink.available(ctx.host) end
local function detach(ctx)
    ctx.owner.mark_editor=nil
    CloudRequest.clear(ctx)
    ctx.service:cancel()
    if ctx.worker then ctx.worker:cancel() end
    display(ctx.host,'resume')
end
function M.cancel(_host,owner)
    local ctx=owner.mark_editor;if not ctx then return end
    detach(ctx)
    if Popup.current(owner.menu,ctx.dialog) then Popup.close(owner.menu) end
end
local function present(ctx,dialog)
    ctx.dialog=nil
    Popup.show(ctx.owner.menu,dialog,function(widget) ctx.dialog=widget;UI:show(widget) end)
    local closed=dialog.onCloseWidget
    dialog.onCloseWidget=function(instance,...)
        if ctx.dialog==instance and ctx.owner.mark_editor==ctx then detach(ctx) end
        if closed then return closed(instance,...) end
    end
    return dialog
end
local function show(ctx,title,text,buttons)
    return present(ctx,require('weread.ui.thought_text').viewer{
        title=_(title),text=text,add_default_buttons=true,buttons_table=buttons})
end
local function message(ctx,key)
    if not alive(ctx) then return end
    M.cancel(ctx.host,ctx.owner);ctx.host:showInfo(_(key))
end
local function interrupted(ctx)
    if ctx.owner.mark_editor~=ctx then return end
    local owned=alive(ctx)
    M.cancel(ctx.host,ctx.owner)
    if not owned then return end
    if ctx.redraw then ctx.redraw(ctx.host,ctx.owner) end
    ctx.host:showInfo(_(CloudRequest.interrupted))
end
local function failure(ctx,reason)
    message(ctx,(reason=='pending' or reason=='unconfirmed') and 'A cloud mark change needs checking. Use Check last cloud mark change before submitting again.'
        or (reason=='login' or reason=='native_expired') and 'Authorize or renew E-Ink login in settings, then try again.'
        or reason=='source_login' and 'Log in again to verify the selected text.'
        or 'The cloud mark or its source changed, overlaps a saved note, or could not be checked. Refresh and try again.')
end
local function busy(ctx,title)
    show(ctx,title,_('Closing this window stops the check. Any submitted change will only be checked, never sent again.'))
end
local function reload(ctx,snapshot)
    if snapshot then display(ctx.host,'changed',snapshot.marks) end
    if not ctx.owner.thoughts and ctx.owner.value then ctx.owner.value=snapshot and snapshot.marks or ctx.cache:read(ctx.owner.id) or ctx.owner.value end
    if ctx.redraw then ctx.redraw(ctx.host,ctx.owner) end
end
local function context(host,owner,current,redraw,highlights)
    require('weread.ui.thought_editor').cancel(host,owner);M.cancel(host,owner)
    display(host,'pause')
    local journal=Service.new_journal(host.library_db,host.client,{highlights=highlights})
    local cache=Service.new_cache(host.library_db,host.client)
    local ctx={host=host,owner=owner,current=current,redraw=redraw,journal=journal,cache=cache}
    ctx.service=Service:new{settings=host.settings,client=host.client,scheduler=UI,journal=journal,cache=cache}
    owner.mark_editor=ctx;return ctx
end
local function save_draft(host,owner,current,kind,value,operation)
    if not current(host,owner) then return false end
    operation=operation or kind.operation
    local lease
    if value.direct then
        lease=require('weread.lib.native_direct_cache').acquire(host.settings,owner.scope.vid,owner.id)
        if not lease then host:showInfo(_(kind.save_error));return false end
    end
    local ok,saved,changed,cleared=pcall(function()
        if not current(host,owner) then return false end
        return Draft.save(Service.new_journal(host.library_db,host.client,{highlights=kind==highlight_draft}),
            host.client,owner.id,operation,value)
    end)
    if lease then lease:release() end
    local notice,err=kind.saved,kind.save_error
    if operation==kind.delete_operation then
        notice,err='Deletion request saved. Open local annotation drafts to submit it.','Could not save this deletion request.'
    else
        if ok and changed then display(host,'drafts_changed',owner.id) end
        if operation=='appearance' then
            notice=cleared and 'Local highlight appearance discarded.' or 'Highlight appearance saved on this device.'
            err=appearance_error
        end
    end
    host:showInfo(_(ok and saved and notice or err))
    return ok and saved==true
end

function M.local_appearance(host,owner,row)
    return Draft.find_appearance(Service.new_journal(host.library_db,host.client,{highlights=true}),host.client,owner.id,row)
end

function M.start(host,owner,operation,reference,current,redraw,style,color,draft)
    local appearance=operation=='appearance'
    local edit_field=operation=='style' or operation=='color'
    if not current(host,owner) or not require('weread.lib.my_cloud_marks').display_id(owner.id)
        or not edit_field and not appearance and operation~='create' and operation~='delete'
            and operation~='bookmark_create' and operation~='bookmark_delete' then return false end
    if operation=='style' and not Style.valid(style) or operation=='color' and not Color.valid(color)
        or appearance and (not draft or not Style.valid(style) or not Color.valid(color)) then return false end
    local bookmark=operation=='bookmark_create' or operation=='bookmark_delete'
    if operation=='create' and not draft then
        style=Style.default(host.settings)
        color=Color.default(host.settings)
    end
    local kind=bookmark and bookmark_draft or highlight_draft
    local deletion=operation==kind.delete_operation
    local can_save=not draft and (operation==kind.operation or deletion or edit_field)
    local online=NetworkLink.available(host)
    if not online and not can_save then host:showOffline(_(kind.kind));return false end
    local ctx=context(host,owner,current,redraw,kind==highlight_draft)
    if online and deletion and not draft and type(reference)=='table' and type(reference.bookmarkId)=='string' then
        local existing=ctx.journal:draft(Store.draft_key(owner.id,operation,reference.bookmarkId))
        local saved=existing and Draft.decode(host.client,existing,owner.id,operation)
        local selected=saved and Draft.deletion_reference(operation,reference)
        if selected and saved.reference.delete_hash==selected.delete_hash then draft=existing end
    end
    local function offer_draft()
        if not can_save or not alive(ctx) then return false end
        local saved_reference=reference
        if deletion then
            saved_reference=Draft.deletion_reference(operation,reference)
        elseif edit_field then
            saved_reference=Draft.appearance_reference(reference)
        end
        if not saved_reference then return false end
        CloudRequest.clear(ctx)
        ctx.service:cancel()
        local prompt,save_label=kind.offer,kind.save_label
        if deletion then
            prompt,save_label='Save a deletion request on this device? You can check and submit it after reconnecting.',
                'Save deletion request'
        elseif edit_field then
            prompt,save_label='Save highlight appearance on this device? You can submit it when connected.',
                'Save highlight appearance locally'
        end
        local dialog
        dialog=require('ui/widget/confirmbox'):new{
            text=_(prompt),ok_text=_(save_label),
            keep_dialog_open=true,ok_callback=function()
                if not alive(ctx) or not Popup.current(owner.menu,dialog) then return end
                M.cancel(host,owner)
                save_draft(host,owner,current,kind,{reference=saved_reference,
                    direct=not deletion and not edit_field and owner.direct==true,style=style,color=color},
                    edit_field and 'appearance' or operation)
            end}
        present(ctx,dialog)
        return true
    end
    if not online or edit_field and Draft.find_appearance(ctx.journal,host.client,owner.id,reference) then
        if offer_draft() then return true end
        message(ctx,edit_field and appearance_error or deletion and 'Could not save this deletion request.' or kind.save_error)
        return false
    end
    CloudRequest.track(ctx,function(active)
        if not offer_draft() then interrupted(active) end
    end)
    busy(ctx,bookmark and 'Checking bookmark position…' or 'Checking this highlight…')
    local file=owner.source_file or host.ui and host.ui.document and host.ui.document.file
    if draft then file=draft.source_file end
    local started,reason=ctx.service:prepare({book_id=owner.id,operation=operation,reference=reference,style=style,color=color,
        source_file=file,draft=draft and {draft_key=draft.draft_key,token=draft.token}},function() return connected(ctx) end,function(plan,why)
        if not alive(ctx) then return end
        if not plan then
            if (why=='temporary' or not NetworkLink.available(host)) and offer_draft() then return end
            if appearance and why=='changed' then
                message(ctx,'The cloud highlight changed or is unavailable. Your appearance draft is kept.')
            else failure(ctx,why) end
            return
        end
        local title=operation=='bookmark_create' and 'Save this cloud bookmark?' or operation=='bookmark_delete' and 'Delete this cloud bookmark?'
            or operation=='create' and 'Save this highlight?' or operation=='style' and 'Change this highlight style?'
            or operation=='color' and 'Change this highlight color?' or appearance and 'Update this highlight appearance?' or 'Delete this highlight?'
        local text=_(operation=='create' and 'Save the quoted text as a WeRead highlight.' or
            'This deletes only the selected highlight from WeRead. Highlights linked to your thoughts cannot be deleted here.')
        if operation=='style' then text=_('Change the style while keeping its saved color setting and quoted text.')..'\n\n'.._(Style.labels[style]) end
        if operation=='color' then text=_('Change the color while keeping its saved style and quoted text.')..'\n\n'.._(Color.labels[color]) end
        if operation=='create' then text=text..'\n\n'.._(Style.labels[style])..' · '.._(Color.labels[color]) end
        if appearance then text=_(Style.labels[style])..' · '.._(Color.labels[color]) end
        if bookmark then text=_(operation=='bookmark_create' and 'Save this original-page position as a WeRead bookmark.'
            or 'Delete only this cloud bookmark. Your highlights and thoughts are kept.') end
        text=text..'\n\n'..(type(reference.markText)=='string' and reference.markText or '')
        local dialog
        dialog=show(ctx,title,text,{{{id='confirm_highlight_change',text=_(operation=='bookmark_create' and 'Save cloud bookmark'
            or operation=='bookmark_delete' and 'Delete cloud bookmark' or operation=='create' and 'Save highlight' or operation=='style' and 'Change highlight style'
            or operation=='color' and 'Change highlight color' or appearance and 'Update highlight appearance' or 'Delete highlight'),callback=function()
            if not alive(ctx) or not Popup.current(owner.menu,dialog) then return end
            if not NetworkLink.available(host) then
                if not offer_draft() then host:showOffline(_(kind.kind)) end
                return
            end
            CloudRequest.track(ctx,interrupted)
            busy(ctx,bookmark and 'Saving cloud bookmark…' or 'Saving this highlight…')
            local sent,err=ctx.service:commit(plan,function(result,finished)
                if not alive(ctx) then return end
                if finished and result.kind=='confirmed' then
                    if draft and not deletion then display(host,'drafts_changed',owner.id) end
                    reload(ctx,result.snapshot);message(ctx,bookmark and 'Cloud bookmark change verified.' or 'Cloud highlight change verified.')
                else failure(ctx,finished and result.kind or 'unconfirmed') end
            end)
            if not sent then failure(ctx,err) end
        end}}})
    end)
    if started then return true end
    if not NetworkLink.available(host) and offer_draft() then return true end
    failure(ctx,reason)
    return false
end

function M.save_draft(host,owner,current)
    local kind=owner.bookmarks and bookmark_draft or highlight_draft
    local value={reference=owner.reference,direct=owner.direct==true}
    if kind==highlight_draft then value.style,value.color=Style.default(host.settings),Color.default(host.settings) end
    return save_draft(host,owner,current,kind,value)
end

local function draft_worker(ctx,task,callback)
    local ok,worker=pcall(function()
        return require('weread.lib.memory_worker'):new{scheduler=UI,codec=ctx.host.client,fast_start=true}
    end)
    if ok and worker then
        ctx.worker=worker
        local called,started=pcall(worker.start,worker,task,function(result)
            if alive(ctx) then callback(result) end
        end)
        if called and started then return true end
    end
    message(ctx,'Could not load local annotation drafts.')
    return false
end

local function open_draft(ctx,draft)
    local host,owner=ctx.host,ctx.owner
    local kind=ctx.draft_kind
    local latest=ctx.journal:draft(draft.draft_key)
    local operation=latest and latest.operation
    local deletion=operation==kind.delete_operation
    local appearance=operation=='appearance' and kind==highlight_draft
    local creation=operation==kind.operation
    local saved=(deletion or appearance or creation) and latest.token==draft.token
        and Draft.decode(host.client,latest,owner.id,operation)
    if not saved then message(ctx,'This annotation draft changed or is unavailable.');return false end
    local row=saved.reference
    local dialog
    local function valid() return alive(ctx) and Popup.current(owner.menu,dialog) end
    local buttons={}
    if creation then
        buttons[#buttons+1]={{id=kind.open_id,text=_(kind.open),callback=function()
            if not valid() then return end
            local current=ctx.journal:draft(draft.draft_key)
            if not current or current.token~=draft.token then message(ctx,'This annotation draft changed or is unavailable.');return end
            M.cancel(host,owner)
            require('weread.ui.my_mark_navigation').start(host,owner,row,ctx.current,row.source.raw_sha256,saved.direct)
        end}}
    end
    buttons[#buttons+1]={{id=deletion and 'submit_mark_deletion' or appearance and 'submit_highlight_appearance' or kind.submit_id,
        text=_(deletion and 'Check and submit deletion' or appearance and 'Check and submit appearance' or kind.submit),callback=function()
        if not valid() then return end
        if not NetworkLink.available(host) then host:showOffline(_(kind.kind));return end
        local function submit(file)
            if not connected(ctx) then interrupted(ctx);return end
            draft.source_file=file
            M.start(host,owner,operation,row,ctx.current,ctx.redraw,saved.style,saved.color,draft)
        end
        if not saved.direct then submit(nil);return end
        CloudRequest.track(ctx,interrupted)
        busy(ctx,kind.checking)
        draft_worker(ctx,function()
            return {file=Draft.source_file(host.settings,owner.scope,row)}
        end,function(result)
            if type(result)=='table' and type(result.file)=='string' then submit(result.file)
            else message(ctx,'The selected source is unavailable or changed. Your local draft is kept.') end
        end)
    end}}
    if not deletion and kind==highlight_draft then
        local function appearance_choice(field,model,label)
            return {id='draft_highlight_'..field,text=_(label),callback=function()
                if not valid() then return end
                local choices,picker={}
                for _index,value in ipairs(model.values) do
                    choices[#choices+1]={{id='draft_highlight_'..field..'_'..value,
                        text=_(model.labels[value])..(value==saved[field] and ' ✓' or ''),
                        enabled=value~=saved[field],callback=function()
                            if not alive(ctx) or not Popup.current(owner.menu,picker) or value==saved[field] then return end
                            local style=field=='style' and value or saved.style
                            local color=field=='color' and value or saved.color
                            local updated,cleared=Draft.update_appearance(ctx.journal,host.client,latest,style,color)
                            if not updated and not cleared then
                                message(ctx,'Could not update this highlight draft. Reopen it or check any pending cloud mark change first.')
                                return
                            end
                            display(host,'drafts_changed',owner.id)
                            if cleared then message(ctx,'Local highlight appearance discarded.')
                            else open_draft(ctx,updated) end
                        end}}
                end
                choices[#choices+1]={{text=_('Back'),callback=function()
                    if alive(ctx) and Popup.current(owner.menu,picker) then open_draft(ctx,latest) end
                end}}
                picker=require('ui/widget/buttondialog'):new{title=_(label),buttons=choices}
                present(ctx,picker)
            end}
        end
        buttons[#buttons+1]={appearance_choice('style',Style,'Change highlight style'),
            appearance_choice('color',Color,'Change highlight color')}
    end
    buttons[#buttons+1]={{id=deletion and 'discard_mark_deletion' or appearance and 'discard_highlight_appearance' or kind.delete_id,
        text=_(deletion and 'Discard deletion request' or appearance and 'Discard appearance draft' or 'Delete local draft'),callback=function()
        if not valid() then return end
        if ctx.journal:delete_draft(draft) then
            if not deletion then display(host,'drafts_changed',owner.id) end
            message(ctx,deletion and 'Local deletion request discarded.' or appearance and 'Local highlight appearance discarded.' or kind.deleted)
        else message(ctx,'Could not remove the draft. Check any pending cloud mark change first.') end
    end}}
    local text=row.markText
    if deletion then
        text=_('Connect to check the original mark and confirm deletion.')..(text~='' and '\n\n'..text or '')
    elseif kind==highlight_draft then
        text=text..'\n\n'.._(Style.labels[saved.style])..' · '.._(Color.labels[saved.color])
    end
    dialog=show(ctx,deletion and kind.delete_title or appearance and appearance_title or kind.title,text,buttons)
    return true
end

function M.open_local_draft(host,owner,current,redraw,draft)
    if not current(host,owner) or owner.thoughts then return false end
    local kind=owner.bookmarks and bookmark_draft or highlight_draft
    local ctx=context(host,owner,current,redraw,kind==highlight_draft)
    ctx.draft_kind=kind
    return open_draft(ctx,draft)
end

local function read_draft_previews(ctx,all_books,query)
    local host,owner,kind=ctx.host,ctx.owner,ctx.draft_kind
    local Search=require('weread.lib.shelf_search')
    local Protocol=require('weread.lib.protocol')
    local needle=Search.prepare(query)
    local terms=needle and Search.terms(needle)
    local fold=terms and Search.cached_fold()
    local values,titles={},{}
    local lookup=(all_books or terms) and host.settings:book_title_lookup()
    local function book_title(id)
        if not titles[id] then
            local title=lookup and lookup(id)
            if not title then
                local cached=host.library_db:getBook(id)
                title=cached and cached.title
            end
            titles[id]=type(title)=='string' and title~='' and not title:find('[%z%c]')
                and title or _('Book ID')..' '..id
        end
        return titles[id]
    end
    local function matches(id,quote)
        if not terms then return true end
        local title,book_id=fold(book_title(id)),fold(id)
        local text
        for _,term in ipairs(terms) do
            if not (title:find(term,1,true) or book_id:find(term,1,true)) then
                text=text or fold(quote:gsub('[%z%c]',' '))
                if not text:find(term,1,true) then return false end
            end
        end
        return #terms>0
    end
    for _i,category in ipairs(all_books and {bookmark_draft,highlight_draft} or {kind}) do
        local highlight=category==highlight_draft
        local journal=all_books and Service.new_journal(host.library_db,host.client,{highlights=highlight}) or ctx.journal
        local drafts=journal:drafts(not all_books and owner.id or nil)
        if not drafts then return nil end
        for _j,draft in ipairs(drafts) do
            local book=draft.book_id
            local saved=Draft.decode(host.client,draft,book,draft.operation)
            if saved and matches(book,saved.reference.markText) then
                local text=Protocol.utf8_substr(saved.reference.markText,80):gsub('[%z%c]',' ')
                if draft.operation==category.delete_operation then
                    text=_(category.delete_title)..(text~='' and ' · '..text or '')
                elseif draft.operation=='appearance' then
                    text=_(appearance_title)..(text~='' and ' · '..text or '')
                elseif all_books then
                    text=_(category.kind)..' · '..text
                end
                values[#values+1]={draft_key=draft.draft_key,token=draft.token,book_id=book,highlight=highlight,
                    text=text,label=all_books and Protocol.utf8_substr(book_title(book),20) or nil}
            end
        end
    end
    return {values=values}
end

function M.drafts(host,owner,current,redraw,all_books)
    if not current(host,owner) then return false end
    local kind=owner.bookmarks and bookmark_draft or highlight_draft
    local ctx=context(host,owner,current,redraw,kind==highlight_draft)
    ctx.draft_kind=kind
    busy(ctx,'Loading local annotation drafts…')
    return draft_worker(ctx,function() return read_draft_previews(ctx,all_books) end,function(result)
        local values=type(result)=='table' and result.values
        if not values then message(ctx,'Could not load local annotation drafts.');return end
        if #values==0 then message(ctx,all_books and 'No local bookmark or highlight drafts.' or kind.empty);return end
        local Open=require('weread.ui.cached_chapter_open')
        local Query=require('weread.lib.search_query')
        local Text=require('weread.lib.utf8_text')
        local Protocol=require('weread.lib.protocol')
        local menu,unfiltered_position
        local query=''
        local function valid()
            return menu and alive(ctx) and not host._weread_suspended
                and Popup.current(owner.menu,menu) and not menu._shelf_closed
        end
        local function render(drafts,position)
            local items,focus={}
            for index,selected in ipairs(drafts) do
                local row={text=selected.text,mandatory=selected.label,draft_key=selected.draft_key}
                row.callback=function()
                    if not valid() or menu._shelf_popup or menu.item_table[index]~=row
                        or menu:getPageNumber(index)~=menu.page then return end
                    Open.cancel(host,menu)
                    if not all_books then open_draft(ctx,selected);return end
                    M.cancel(host,owner)
                    local variant=not selected.highlight and 'bookmarks' or nil
                    require('weread.ui.my_cloud_marks').open(host,selected.book_id,variant,{local_draft=selected,source=owner.menu,
                        current=function() return current(host,owner) and not owner.menu._shelf_popup end,
                        on_open=function(child) if current(host,owner) then owner.child=child end end})
                end
                items[index]=row
                if position and position.key==row.draft_key then focus=index end
            end
            if #items==0 then items[1]={text=_('No matching annotation drafts.'),select_enabled=false} end
            return items,focus
        end
        menu=require('weread.ui.thought_text').menu{title=_(all_books and 'Local bookmark and highlight drafts' or kind.list),
            item_table=render(values),title_bar_left_icon='appbar.search',title_bar_fm_style=true,
            is_popout=true,is_borderless=false}
        menu.onLeftButtonTap=function()
            if not valid() or menu._shelf_popup or host.busy_message then return true end
            Open.cancel(host,menu)
            local dialog
            local function submit(value)
                if not valid() or not Popup.current(menu,dialog) then return end
                local next_query=Query.trim(value)
                if not Text.valid(next_query,1024,true) then
                    host:showInfo(_('Search text is too long or invalid.'));return
                end
                Popup.close(menu)
                if next_query==query then return end
                local position
                if query=='' then
                    local focus=menu:getFocusItem()
                    local row=focus and menu.item_table[focus.idx]
                    position={key=row and row.draft_key,first=menu:getFirstVisibleItemIndex()}
                end
                Open.start(host,menu,function() return valid() and not menu._shelf_popup end,function()
                    return read_draft_previews(ctx,all_books,next_query)
                end,function(found)
                    if not found or type(found.values)~='table' then
                        host:showInfo(_('Could not load local annotation drafts.'));return
                    end
                    if position then unfiltered_position=position end
                    query=next_query
                    local restore=query=='' and unfiltered_position or nil
                    local items,focus=render(found.values,restore)
                    local short=Protocol.utf8_substr(query,24)
                    if #short<#query then short=short..'…' end
                    menu.itemnumber=focus
                    menu:switchItemTable(nil,items,focus or restore and restore.first,nil,
                        query~='' and T(_('Search: %1'),short) or '')
                    menu.itemnumber=nil
                end,{max_bytes=65536,message=_('Loading local annotation drafts…')})
            end
            dialog=require('weread.ui.thought_text').input{title=_('Search annotation drafts'),input=query,input_type='text',
                buttons={{
                    {text=_('Clear'),callback=function() submit('') end},
                    {text=_('Search'),is_enter_default=true,callback=function() submit(dialog:getInputText()) end},
                    {text=_('Cancel'),id='close',callback=function()
                        if Popup.current(menu,dialog) then Popup.close(menu) end
                    end},
                }}}
            Popup.show(menu,dialog,function(widget) host:showInputDialog(widget) end)
            return true
        end
        local closed=menu.onCloseWidget
        menu.onCloseWidget=function(widget,...)
            widget._shelf_closed=true
            Open.cancel(host,widget)
            Popup.close(widget)
            if closed then return closed(widget,...) end
        end
        present(ctx,menu)
    end)
end
function M.check(host,owner,current,redraw,expected)
    if not current(host,owner) then return false end
    local ctx=context(host,owner,current,redraw)
    local record,read_error=ctx.journal:read()
    if not record then failure(ctx,read_error);return false end
    local function changed()
        message(ctx,'Offline changes have changed. The list was refreshed.')
        if redraw then redraw(host,owner) end
        return false
    end
    if expected and not Store.same_intent(record,expected) then return changed() end
    if record.phase=='idle' then message(ctx,'No cloud mark change needs checking.');return false end
    if record.phase=='prepared' then
        if ctx.journal:finish(record,'prepared') then
            message(ctx,'The unsent change was cancelled. Your local draft is kept.')
            if redraw then redraw(host,owner) end
            return true
        end
        if expected then return changed() end
        failure(ctx,'pending');return false
    end
    if not NetworkLink.available(host) then M.cancel(host,owner);host:showOffline(_('Cloud mark'));return false end
    CloudRequest.track(ctx,interrupted)
    busy(ctx,'Checking cloud mark change…')
    local started,reason=ctx.service:prepare({},function() return connected(ctx) end,function(plan,why)
        if not alive(ctx) then return end
        if not plan then message(ctx,why=='no_pending' and 'No cloud mark change needs checking.' or
            'The cloud mark or its source changed, overlaps a saved note, or could not be checked. Refresh and try again.');return end
        local dialog
        dialog=show(ctx,'Check last cloud mark change',_(plan.confirmed and 'The cloud mark matches the submitted change.' or
            'The cloud mark does not match a confirmed change. Keep the current cloud state without sending again?'),
            {{{id='resolve_highlight_change',text=_('Keep current cloud state'),callback=function()
                if not alive(ctx) or not Popup.current(owner.menu,dialog) then return end
                local finished,snapshot=ctx.service:resolve(plan,true)
                if finished then
                    if plan.confirmed and (plan.operation=='create' or plan.operation=='bookmark_create' or plan.operation=='appearance') then
                        display(host,'drafts_changed',plan.book_id)
                    end
                    reload(ctx,snapshot);message(ctx,'Cloud mark check finished. No change was sent again.')
                else failure(ctx,'unconfirmed') end
            end}}})
    end,true,expected)
    if not started then
        if reason=='intent_changed' then return changed() end
        message(ctx,reason=='no_pending' and 'No cloud mark change needs checking.' or
            'A cloud mark change needs checking. Use Check last cloud mark change before submitting again.')
    end
    return started
end
return M
