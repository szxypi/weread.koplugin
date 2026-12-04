-- Discover queued changes, including books which are not yet on the shelf.
-- Opening this list only reads local state. Resolution uses the existing
-- account-scoped shelf or note journals.
local UI=require('ui/uimanager')
local Popup=require('weread.ui.shelf_popup')
local Query=require('weread.lib.search_query')
local Search=require('weread.lib.shelf_search')
local ShelfSnapshot=require('weread.lib.shelf_snapshot')
local Text=require('weread.lib.utf8_text')
local Util=require('weread.lib.plugin_util')
local Store=require('weread.lib.thought_edit_store')
local _,T=Util.tr,Util.T
local M={}
local function context(host)
    local document=host.ui and host.ui.document
    return {account=host.library_db:accountKey(),epoch=host.discovery_epoch or 0,
        session=host._reader_session_gen,document=document,file=document and document.file,
        parent=host._book_detail_view,owner=host.shelf_view,
        scope=host.settings and host.settings.get_auth_scope and host.settings:get_auth_scope()}
end
local function current(host,ctx)
    return not host._weread_suspended and ctx.account and ctx.account==host.library_db:accountKey()
        and ctx.epoch==(host.discovery_epoch or 0)
        and ctx.session==host._reader_session_gen and ctx.document==(host.ui and host.ui.document)
        and (not ctx.document or ctx.document.file==ctx.file)
        and ctx.parent==host._book_detail_view and ctx.owner==host.shelf_view
        and (not ctx.owner or not ctx.owner._shelf_closed)
end
function M.cancel(host)
    local menu=host._offline_changes_menu;host._offline_changes_menu=nil
    if not menu then return end
    local owner=menu._offline_owner
    if owner and Popup.current(owner,menu) then Popup.close(owner) else UI:close(menu) end
end
local function usable_title(title)
    return type(title)=='string' and title~='' and #title<=1024 and not title:find('[%z%c]') and title or nil
end
local function title_map(host,records,account)
    local wanted,titles,note_ids={},{},{}
    for _,record in ipairs(records) do
        if not usable_title(record.value.title) then wanted[record.value.book_id]=true end
        if record.value.operation or record.journal then note_ids[record.value.book_id]=true end
    end
    if not next(wanted) then return titles end
    local function add(book)
        local id=ShelfSnapshot.persisted_id(book)
        local title=wanted[id] and usable_title(book.title)
        if title then titles[id]=title end
    end
    local discovery=host.discovery_state
    for _,list in ipairs({host.shelf_regular or {},host.shelf_mp or {},
        type(discovery)=='table' and discovery.account==account and discovery.books or {}}) do
        if type(list)=='table' then for _,book in ipairs(list) do add(book) end end
    end
    local lookup
    if host.settings and host.settings.book_title_lookup then
        local ok,result=pcall(host.settings.book_title_lookup,host.settings)
        if ok and type(result)=='function' then lookup=result end
    end
    local missing={}
    for id in pairs(wanted) do
        local title
        if lookup then
            local ok,value=pcall(lookup,id)
            if ok then title=usable_title(value) end
        end
        if title then titles[id]=title
        elseif not host.shelf_regular then missing[#missing+1]=id end
    end
    if #missing>0 then
        local ok,cached=pcall(host.library_db.getShelfTitles,host.library_db,missing)
        if ok and type(cached)=='table' then
            for _,id in ipairs(missing) do titles[id]=usable_title(cached[id]) or titles[id] end
        end
    end
    local missing_notes={}
    for id in pairs(note_ids) do if not titles[id] then missing_notes[#missing_notes+1]=id end end
    if #missing_notes>0 then
        local ok,cached=pcall(host.library_db.getBookTitles,host.library_db,missing_notes)
        if ok and type(cached)=='table' then
            for _,id in ipairs(missing_notes) do titles[id]=usable_title(cached[id]) end
        end
    end
    return titles
end

local function read(host,owner,modules)
    local records,shelf_error={},false
    for kind,module in pairs(modules) do
        local entries=module.list(host)
        if type(entries)=='table' then
            for _,entry in ipairs(entries) do records[#records+1]={kind=kind,value=entry} end
        else
            shelf_error=true
        end
    end
    table.sort(records,function(a,b)
        if a.value.created_at~=b.value.created_at then return a.value.created_at<b.value.created_at end
        if a.value.book_id~=b.value.book_id then return a.value.book_id<b.value.book_id end
        return a.kind<b.kind
    end)
    local changes,journal_error=require('weread.ui.shelf_state').pending_changes(host)
    for _,intent in ipairs(changes) do
        local record={kind=intent.kind,value=intent,journal=true}
        local slot
        for index,queued in ipairs(records) do
            local value=queued.value
            local linked_reading=queued.kind=='reading' and intent.phase=='prepared' and value.phase=='queued'
                and value.id==intent.queue_token
            if not queued.journal and queued.kind==intent.kind and (value.phase=='dispatching' or linked_reading)
                and value.book_id==intent.book_id and value.desired==intent.desired
                and (value.id==intent.queue_token or not intent.queue_token and intent.phase=='pending' and value.before==intent.before) then
                intent.title=value.title
                slot=index
                break
            end
        end
        records[slot or #records+1]=record
    end
    local note_error=false
    local journals={{kind='thought',store=Store:new(host.library_db,host.client)},
        {kind='mark',store=require('weread.lib.mark_edit_service').new_journal(host.library_db,host.client)}}
    for _,journal in ipairs(journals) do
        local entry=journal.store:peek()
        if not entry then note_error=true
        elseif entry.account==owner.account then
            local intent=Store.intent(entry)
            if intent then records[#records+1]={kind=journal.kind,value=intent} end
        end
    end
    local titles=title_map(host,records,owner.account)
    for _,record in ipairs(records) do
        local entry=record.value
        record.title=usable_title(entry.title) or titles[entry.book_id]
        if entry.created_at then
            record.value={book_id=entry.book_id,id=entry.id,phase=entry.phase,created_at=string.format('%.0f',entry.created_at),
                before=entry.before,desired=entry.desired}
        end
    end
    return {records=records,note_error=note_error,shelf_error=shelf_error or journal_error}
end

local function status_row(label)
    return {{text=_(label),select_enabled=false}}
end

local status_labels={all='All statuses',pending='Pending sync',confirmation='Awaiting confirmation',
    unsent='Unsent',review='Needs review',reminder='Offline position'}
local change_statuses={'all','pending','confirmation','unsent','review'}
local position_statuses={'all','pending','unsent','review','reminder'}

local function is_flag(kind)
    return kind=='pinned' or kind=='private' or kind=='reading'
end

local function change_status(record)
    local phase=record.value.phase
    if phase=='queued' then return is_flag(record.kind) and 'confirmation' or 'pending' end
    return phase=='prepared' and 'unsent' or 'review'
end

local function position_status(row)
    return row.checkpoint_cancel_id and 'unsent' or row.kind
end

local function controls(menu,ready,actions)
    if not ready() or menu._shelf_popup then return true end
    local dialog,buttons=nil,{}
    for _index,entry in ipairs(actions) do
        buttons[#buttons+1]={{text=_(entry[1]),enabled=entry.enabled,callback=function()
            if not ready() or not Popup.current(menu,dialog) then return end
            Popup.close(menu)
            return entry[2]()
        end}}
    end
    dialog=require('ui/widget/buttondialog'):new{buttons=buttons}
    return Popup.show(menu,dialog)
end

local function searchable(host,menu,label,ready,build,statuses)
    local query,status='','all'
    local plain,searched={},{}
    local normalize
    local function positions() return query=='' and plain or searched end
    local function row(item) return item and (item.offline_record or item.position) end
    local function remember()
        local first=menu:getFirstVisibleItemIndex()
        local focus=menu:getFocusItem()
        positions()[status]={first=first,anchor=row(menu.item_table[first]),
            focus=focus and focus.entry and focus.idx,selected=focus and row(focus.entry)}
    end
    local function render(position)
        local needle=Search.prepare(query)
        local matches
        if needle then
            normalize=normalize or Search.cached_fold()
            local terms=Search.terms(needle)
            matches=function(book) return Search.matches(book,needle,terms,normalize) end
        end
        local items=build(matches,status~='all' and status or nil)
        local first,focus
        if position then
            first=position.first
            focus=position.focus and math.min(position.focus,#items)
            for index,item in ipairs(items) do
                local record=row(item)
                if record and record==position.anchor then first=index end
                if record and record==position.selected then focus=index end
            end
        end
        local subtitle=query
        if status~='all' then
            local selected=_(status_labels[status])
            subtitle=query=='' and selected or T(_('%1 · %2'),selected,query)
        end
        menu.itemnumber=focus
        menu:switchItemTable(nil,items,focus or first,nil,subtitle)
        menu.itemnumber=nil
    end
    local function prompt()
        if not ready() or menu._shelf_popup then return true end
        local dialog
        local function submit(value)
            if not ready() or not Popup.current(menu,dialog) then return end
            local next_query=Query.trim(value)
            if not Text.valid(next_query,1024,true) then host:showInfo(_('Search text is too long or invalid.'));return end
            Popup.close(menu)
            if query==next_query then return end
            remember()
            if next_query~='' then searched={} end
            query=next_query
            render(positions()[status])
        end
        dialog=require('ui/widget/inputdialog'):new{title=_(label),input=query,input_type='text',buttons={{
            {text=_('Clear'),callback=function() submit('') end},
            {text=_('Search'),is_enter_default=true,callback=function() submit(dialog:getInputText()) end},
            {text=_('Cancel'),id='close',callback=function() if Popup.current(menu,dialog) then Popup.close(menu) end end},
        }}}
        Popup.show(menu,dialog,function(widget) host:showInputDialog(widget) end)
        return true
    end
    local function filter()
        if not ready() or menu._shelf_popup then return true end
        local dialog,buttons=nil,{}
        for _index,choice in ipairs(statuses) do
            buttons[#buttons+1]={{text=_(status_labels[choice]),checked_func=function() return choice==status end,
                callback=function()
                    if not ready() or not Popup.current(menu,dialog) then return end
                    Popup.close(menu)
                    if status==choice then return end
                    remember()
                    status=choice
                    render(positions()[status])
                end}}
        end
        buttons[#buttons+1]={{text=_('Cancel'),callback=function()
            if Popup.current(menu,dialog) then Popup.close(menu) end
        end}}
        dialog=require('ui/widget/buttondialog'):new{title=_('Filter by status'),buttons=buttons}
        return Popup.show(menu,dialog)
    end
    if menu.key_events then
        menu.key_events.LeftButtonTap=nil
        menu.key_events.OfflineBookSearch={{'Menu'}}
    end
    menu.onOfflineBookSearch=prompt
    return function(position)
        if not position then plain,searched={},{} end
        render(position)
    end,prompt,filter
end

local function note_action(record)
    if record.kind=='thought' then return 'Thought change' end
    if record.kind=='mark' then
        local op=record.value.operation
        return (op=='bookmark_create' or op=='bookmark_delete') and 'Bookmark change' or 'Highlight change'
    end
end

function M.show(host)
    M.cancel(host)
    if not host.library_db or not host.library_db.open or not host.client then
        host:showInfo(_('Could not read offline changes.'));return false
    end
    local owner=context(host)
    if not current(host,owner) then host:showInfo(_('Sign in to view offline changes.'));return false end
    local FlagOffline=require('weread.ui.shelf_flag_offline')
    local function flag_module(kind)
        return {list=function() return FlagOffline.queue(host,kind):list() end}
    end
    local modules={
        finish=require('weread.ui.finish_offline'),membership=require('weread.ui.membership_offline'),
        pinned=flag_module('pinned'),private=flag_module('private'),reading=flag_module('reading'),
    }
    local menu,load,note_owner,list_result
    local function active()
        return menu and host._offline_changes_menu==menu and current(host,owner)
            and (not owner.owner or Popup.current(owner.owner,menu))
    end
    local function valid_item(item)
        return active() and not menu._offline_worker and not menu._shelf_popup and type(item)=='table' and item.offline_index
            and menu.item_table[item.offline_index]==item
    end
    local function scoped()
        return active() and owner.scope and host.settings:auth_scope_matches(owner.scope)
    end
    local function stop_worker(widget)
        local worker=widget._offline_worker;widget._offline_worker=nil
        local gate=widget._offline_worker_gate;widget._offline_worker_gate=nil
        if gate then gate:close() end
        if worker then worker:cancel() end
        if widget._offline_notice then UI:unschedule(widget._offline_notice);widget._offline_notice=nil end
        if widget._offline_busy and host.busy_message==widget._offline_busy then host:closeBusy() end
        widget._offline_busy=nil
    end
    local function start_worker(limit,task,done,show_notice,gate)
        local ok,worker=pcall(function()
            return require('weread.lib.memory_worker'):new{
                scheduler=UI,codec=host.client,max_bytes=limit,fast_start=true,
            }
        end)
        if not ok or not worker then
            if gate then gate:close() end
            if active() then done() end
            return
        end
        menu._offline_worker,menu._offline_worker_gate=worker,gate
        if show_notice then
            menu._offline_notice=function()
                if not active() or menu._offline_worker~=worker or host.busy_message then return end
                host:showBusy(_(type(show_notice)=='string' and show_notice or 'Checking saved shelf status…\nTap or press a key to cancel.'),function()
                    if menu._offline_worker==worker then stop_worker(menu) end
                end)
                menu._offline_busy=host.busy_message
            end
            UI:scheduleIn(.35,menu._offline_notice)
        end
        local function complete(result)
            if menu._offline_worker~=worker then return end
            stop_worker(menu)
            if active() then done(result) end
        end
        local started,running=pcall(worker.start,worker,task,complete)
        if not started or not running then complete() end
    end
    local function show_positions()
        if not scoped() or menu._offline_worker or menu._shelf_popup then return true end
        local Pending=require('weread.lib.pending_reading_positions')
        start_worker(8*1024*1024,function()
            if scoped() then return Pending.read(host,owner.account) end
        end,function(result)
            if not scoped() or menu._shelf_popup then return end
            local rows=type(result)=='table' and result.rows
            if type(rows)~='table' then host:showInfo(_('Could not read some saved reading positions.'));return end
            local descriptions={
                pending='This local reading position is waiting to sync.',
                review='This reading position has a cloud result to check.',
                reminder='This E-Ink reading position is saved as a local reminder.',
                unsent='This reading position was prepared but never sent.',
            }
            local function format_position(row)
                local chapter=T(_('Chapter ID %1'),row.chapter_uid)
                local percent=row.percent and require('weread.lib.shelf_progress').label(row.percent,false,row.percent)
                return percent and T(_('%1 · %2'),chapter,percent) or chapter
            end
            local layout={__index=function(item,key)
                local row=item.position
                if key=='text' then return row.title or T(_('Book ID: %1'),row.book_id) end
                if key=='mandatory' then
                    local percent=row.percent and require('weread.lib.shelf_progress').label(row.percent,false,row.percent)
                    local status=_(status_labels[position_status(row)])
                    return percent and T(_('%1 · %2'),status,percent) or status
                end
            end}
            local function build(matches,status)
                local items={}
                for _,row in ipairs(rows) do
                    if (not status or status==position_status(row)) and (not matches or matches(row)) then
                        items[#items+1]=setmetatable({position=row,position_index=#items+1},layout)
                    end
                end
                if #items==0 and (status or matches) then
                    items=status_row(status and 'No records match these filters.' or 'No matching books.')
                end
                if result.partial then
                    items[#items+1]={text=_('Could not read some saved reading positions.'),select_enabled=false}
                end
                if #items==0 then return status_row('No saved reading positions need attention.') end
                return items
            end
            local child,refresh,cancellation_gate
            local page_revision=0
            local function child_open()
                return child and active() and Popup.current(menu,child) and not child._shelf_closed
            end
            local function child_current()
                return child_open() and not menu._offline_worker and host.settings:auth_scope_matches(owner.scope)
            end
            local function remove_row(item)
                for index,saved in ipairs(rows) do
                    if saved==item.position then
                        table.remove(rows,index)
                        refresh({focus=item.position_index})
                        return
                    end
                end
            end
            local function cancel_unsent(ConfirmBox,item,details,selected)
                local confirm
                local function failed() host:showInfo(_('Could not remove the saved offline change.')) end
                confirm=ConfirmBox:new{keep_dialog_open=true,text=details..'\n\n'.._('Cancel this unsent position sync?'),
                    ok_text=_('Cancel unsent change'),cancel_text=_('Back'),ok_callback=function()
                        if not selected() or not Popup.current(child,confirm) then return end
                        Popup.close(child)
                        local sync=host.progress_sync
                        if host.busy_message or host._native_direct_position or host._native_position_review_ui
                            or host._offline_time_transfer_lock or host.source_upload and host.source_upload.job
                            or sync and (sync.uploading or sync.pulling) then
                            host:showInfo(_('Another synchronization is running. Try again after it finishes.'));return
                        end
                        local ok,gate=pcall(function() return require('weread.lib.native_position_guard'):new() end)
                        if not ok or not gate then failed();return end
                        cancellation_gate=gate
                        local cancel=item.position.checkpoint_cancel_id and Pending.cancel_checkpoint or Pending.cancel_prepared
                        start_worker(65536,function()
                            return {status=cancel(host,owner.scope,item.position,function() return gate:valid() end)}
                        end,function(outcome)
                            if not selected() then return end
                            local status=type(outcome)=='table' and outcome.status
                            if status=='cancelled' then
                                remove_row(item)
                                host:showInfo(_('The saved offline change was removed.'))
                            elseif status=='changed' then host:showInfo(_('The saved offline position changed. Please open it again.'))
                            else failed() end
                        end,'Reading saved positions…\nTap or press a key to cancel.',gate)
                    end}
                Popup.show(child,confirm)
            end
            local function confirm_remove(ConfirmBox,item,selected)
                local row=item.position
                local confirm
                local function confirming() return selected() and Popup.current(child,confirm) end
                confirm=ConfirmBox:new{keep_dialog_open=true,
                    text=item.text..'\n'..format_position(row)..'\n\n'
                        .._('Remove this offline position reminder? The local reading page and cloud position will not change.'),
                    ok_text=_('Remove reminder'),cancel_text=_('Keep reminder'),ok_callback=function()
                        if not confirming() then return end
                        local removed=require('weread.lib.native_direct_pending').remove_saved_position(
                            host.library_db,host.settings,owner.scope,row,confirming)
                        Popup.close(child)
                        if not selected() then return end
                        if removed then remove_row(item) end
                        host:showInfo(_(removed and 'Offline reminder removed.'
                            or 'Could not remove the offline reminder. It was kept.'))
                    end}
                Popup.show(child,confirm)
            end
            child=host:showList(_('Pending reading positions'),build(),_('No saved reading positions need attention.'),{
                left_icon='appbar.settings',subtitle='',
                on_choice=function(item)
                    local row=item.position
                    local index,revision=item.position_index,page_revision
                    local function selected()
                        return row and revision==page_revision and child_current() and child.item_table[index]==item
                            and child:getPageNumber(index)==child.page
                    end
                    if not selected() or child._shelf_popup then return end
                    local details=item.text..'\n'..format_position(row)..'\n\n'.._(descriptions[position_status(row)])
                    if row.kind=='unsent' and row.cancel_stamp then
                        return cancel_unsent(require('ui/widget/confirmbox'),item,details,selected)
                    end
                    if row.kind=='review' and row.review_stamp then
                        return require('weread.ui.native_position_review').open_inventory(host,child,row,selected,function()
                            if selected() then remove_row(item) end
                        end)
                    end
                    local ConfirmBox=require('ui/widget/confirmbox')
                    if row.checkpoint_cancel_id and not row.resume_stamp then
                        return cancel_unsent(ConfirmBox,item,details,selected)
                    end
                    if not row.resume_stamp then host:showInfo(details);return end
                    local prompt,other_buttons
                    if row.kind=='reminder' then
                        other_buttons={{{text=_('Remove offline reminder'),callback=function()
                            if not selected() or not Popup.current(child,prompt) then return end
                            Popup.close(child)
                            return confirm_remove(ConfirmBox,item,selected)
                        end}}}
                    elseif row.checkpoint_cancel_id then
                        other_buttons={{{text=_('Cancel unsent change'),callback=function()
                            if not selected() or not Popup.current(child,prompt) then return end
                            Popup.close(child)
                            return cancel_unsent(ConfirmBox,item,details,selected)
                        end}}}
                    end
                    prompt=ConfirmBox:new{keep_dialog_open=true,text=details,other_buttons=other_buttons,
                        ok_text=_('Continue on this device'),cancel_text=_('Back'),ok_callback=function()
                            if not selected() or not Popup.current(child,prompt) then return end
                            Popup.close(child)
                            return require('weread.ui.pending_position_open').open(host,child,owner.account,row,
                                function() return selected() and not child._shelf_popup end)
                        end}
                    Popup.show(child,prompt)
                end,
            })
            if child then
                local find,filter
                refresh,find,filter=searchable(host,child,'Search pending reading positions',child_current,build,position_statuses)
                child.onLeftButtonTap=function()
                    return controls(child,child_current,{{'Search pending reading positions',find},{'Filter by status',filter}})
                end
                local function retire_selection(widget)
                    -- Turning back must not revive a confirmation from the previous visit.
                    page_revision=page_revision+1
                    if cancellation_gate and menu._offline_worker_gate==cancellation_gate then stop_worker(menu) end
                    cancellation_gate=nil
                    local review=package.loaded['weread.ui.native_position_review']
                    if review then review.close_inventory(host,widget) end
                    require('weread.ui.cached_chapter_open').cancel(host,widget)
                    Popup.close(widget)
                end
                local goto_page,close=child.onGotoPage,child.onCloseWidget
                child.onGotoPage=function(widget,page)
                    if widget.page~=page and child_open() then retire_selection(widget) end
                    return goto_page(widget,page)
                end
                child.onCloseWidget=function(widget,...)
                    widget._shelf_closed=true
                    retire_selection(widget)
                    if close then return close(widget,...) end
                end
                Popup.show(menu,child,function() end)
            end
        end,'Reading saved positions…\nTap or press a key to cancel.')
        return true
    end
    local function review_note(item,label)
        if not scoped() then host:showInfo(_('Sign in to view offline changes.'));return end
        local record=item.offline_record
        local intent=record.value
        local prepared=intent.phase=='prepared'
        local dialog
        dialog=require('ui/widget/confirmbox'):new{
            text=_(label)..'\n\n'.._(prepared and 'This change was not sent. You can cancel it and keep any local draft.'
                or 'This change may have reached WeRead. Connect to check the result. Checking never sends the change again.'),
            cancel_text=_('Back'),ok_text=_(prepared and 'Cancel unsent change' or 'Check cloud result'),keep_dialog_open=true,
            ok_callback=function()
                if not scoped() or menu.item_table[item.offline_index]~=item or not Popup.current(menu,dialog) then return end
                Popup.close(menu)
                if not valid_item(item) then return end
                local action={id=intent.book_id,menu=menu,scope=owner.scope,account=owner.account}
                note_owner=action
                local editor=require(record.kind=='thought' and 'weread.ui.thought_editor' or 'weread.ui.mark_editor')
                editor.check(host,action,function() return note_owner==action and scoped() end,function()
                    if note_owner==action and scoped() then load() end
                end,intent)
            end}
        Popup.show(menu,dialog)
    end
    local function cancel_prepared(item)
        if not scoped() then host:showInfo(_('Sign in to view offline changes.'));return end
        local dialog
        dialog=require('ui/widget/confirmbox'):new{
            text=_('Cancel this unsent shelf change? Any linked local request will also be removed.'),
            cancel_text=_('Back'),ok_text=_('Cancel unsent change'),keep_dialog_open=true,
            ok_callback=function()
                if not scoped() or not Popup.current(menu,dialog) then return end
                Popup.close(menu)
                if not valid_item(item) then return end
                local expected=item.offline_record.value
                start_worker(nil,function()
                    local status=scoped() and require('weread.ui.shelf_state').cancel_prepared(host,owner.account,expected)
                    return {status=status or 'changed'}
                end,function(result)
                    local status=type(result)=='table' and result.status
                    if status=='cancelled' then
                        load()
                        host:showInfo(_('The saved offline change was removed.'))
                    elseif status=='changed' then load(true)
                    else host:showInfo(_('Could not remove the saved offline change.')) end
                end)
            end,
        }
        Popup.show(menu,dialog)
    end
    local function select_item(item)
        if not valid_item(item) then return end
        local record=item.offline_record
        local label=note_action(record)
        if label then review_note(item,label);return end
        if record.journal and record.value.phase=='prepared' then cancel_prepared(item);return end
        local id=record.value.book_id
        local ShelfState=require('weread.ui.shelf_state')
        start_worker(nil,function()
            local snapshot,reason=ShelfState.read(host,id,record)
            return {snapshot=snapshot,changed=reason=='changed'}
        end,function(result)
            if not valid_item(item) then return end
            if type(result)=='table' and result.changed==true then load(true);return end
            local snapshot=type(result)=='table' and result.snapshot
            if type(snapshot)~='table' or snapshot.book_id~=id or snapshot.account~=owner.account then
                host:showInfo(_('Could not read offline changes.'));return
            end
            M.cancel(host)
            ShelfState.show(host,id,snapshot)
        end,true)
    end
    local row_layout={__index=function(item,key)
        local record=item.offline_record
        local entry=record.value
        if key=='text' then return record.title or T(_('Book ID: %1'),entry.book_id) end
        if key=='mandatory' then
            local label=note_action(record)
            local action=label and _(label) or record.kind=='finish' and (entry.desired and _('Mark finished') or _('Mark unfinished'))
                or is_flag(record.kind) and FlagOffline.action(record.kind,entry.desired)
                or (entry.desired and _('Add to shelf') or _('Remove from shelf'))
            local status=_(status_labels[change_status(record)])
            return T(_('%1 · %2'),action,status)
        end
        if key=='callback' then
            local callback=function() select_item(item) end
            item.callback=callback
            return callback
        end
    end}
    menu=host:showList(_('Offline changes'),status_row('Loading offline changes…'),nil,{
        left_icon='appbar.settings',subtitle='',on_choice=select_item,
    })
    if not menu then return false end
    host._offline_changes_menu=menu;menu._offline_owner=owner.owner
    local close=menu.onCloseWidget
    menu.onCloseWidget=function(widget,...)
        if host._offline_changes_menu==widget then host._offline_changes_menu=nil end
        stop_worker(widget)
        Popup.close(widget)
        if note_owner then
            require('weread.ui.thought_editor').cancel(host,note_owner)
            require('weread.ui.mark_editor').cancel(host,note_owner)
            note_owner=nil
        end
        if close then return close(widget,...) end
    end
    if owner.owner then Popup.show(owner.owner,menu,function() end) end
    local function build(matches,status)
        local items={}
        for _,record in ipairs(list_result.records) do
            if (not status or status==change_status(record))
                and (not matches or matches({title=record.title,book_id=record.value.book_id})) then
                items[#items+1]=setmetatable({offline_record=record,offline_index=#items+1},row_layout)
            end
        end
        if #items==0 and (status or matches) then
            items=status_row(status and 'No records match these filters.' or 'No matching books.')
        end
        if list_result.shelf_error then items[#items+1]={text=_('Could not read saved shelf changes.'),select_enabled=false} end
        if list_result.note_error then items[#items+1]={text=_('Could not read saved note changes.'),select_enabled=false} end
        if #items==0 then return status_row('No offline changes.') end
        return items
    end
    local refresh_list,find,filter=searchable(host,menu,'Search offline changes',function()
        return scoped() and list_result~=nil and not menu._offline_worker
    end,build,change_statuses)
    menu.onLeftButtonHold=show_positions
    menu.onLeftButtonTap=function()
        return controls(menu,function() return scoped() and not menu._offline_worker end,{
            {'Search offline changes',find,enabled=list_result~=nil},
            {'Pending reading positions',show_positions},
            {'Filter by status',filter,enabled=list_result~=nil},
        })
    end
    load=function(refresh)
        list_result=nil
        if refresh then menu:switchItemTable(nil,status_row('Loading offline changes…')) end
        start_worker(4*1024*1024,function() return read(host,owner,modules) end,function(result)
            local records=type(result)=='table' and result.records
            if type(records)~='table' then
                menu:switchItemTable(nil,status_row('Could not read offline changes.'));return
            end
            list_result=result
            refresh_list()
            if refresh then host:showInfo(_('Offline changes have changed. The list was refreshed.')) end
        end)
    end
    load()
    return true
end
return M
