-- Native Reader-link input, background verification, and offline imported list.
local Link=require('weread.lib.reader_link')
local Store=require('weread.lib.reader_link_store')
local NetworkLink=require('weread.lib.network_link')
local Open=require('weread.ui.cached_chapter_open')
local Popup=require('weread.ui.shelf_popup')
local Query=require('weread.lib.search_query')
local ServicePolicy=require('weread.lib.service_policy')
local Text=require('weread.lib.utf8_text')
local UIManager=require('ui/uimanager')
local PluginUtil=require('weread.lib.plugin_util')
local _=PluginUtil.tr
local M={}
local PAGE_SIZE=20
local function storage(host) return Store:new(host.library_db,host.client) end
local function account(host) return host.library_db and host.library_db:accountKey() end
local function close_view(host,key)
    local widget=host[key];host[key]=nil
    if widget then UIManager:close(widget) end
end
local function retain_draft(host,job)
    if job.account and not job.saved_book then
        host._reader_link_draft={account=job.account,input=job.input,page=job.page}
    end
end
function M.cancel(host,completed)
    local job=host.reader_link_context;host.reader_link_context=nil
    if not job then return end
    if not completed then retain_draft(host,job) end
    if host.reader_link_worker then host.reader_link_worker:cancel() end
    if job.renewal_request then require('weread.ui.web_renewal').cancel(host,job.renewal_request) end
    if job.busy and host.busy_message==job.busy then host:closeBusy() end
end
local function cancel_list(host)
    local list_job=host._reader_link_list_job
    if list_job then
        host._reader_link_list_job=nil
        Open.cancel(host,list_job)
    end
end
function M.close(host)
    M.cancel(host)
    cancel_list(host)
    for _,key in ipairs({'_reader_link_confirm','_reader_link_actions','_reader_link_menu','_reader_link_input'}) do close_view(host,key) end
end
local function scope(host)
    return {account=account(host),epoch=host.discovery_epoch or 0,document=host.ui and host.ui.document,
        session=host._reader_session_gen}
end
local function same_scope(host,context)
    return account(host)==context.account and (host.discovery_epoch or 0)==context.epoch
        and (host.ui and host.ui.document)==context.document and host._reader_session_gen==context.session
end
local function owns(host,context) return context.account and not host._weread_suspended and same_scope(host,context) end
local function open_record(host,record,owner,page)
    if not owns(host,owner) then return false end
    local valid,bounded=pcall(Link.record,record)
    if not valid then return false end
    host:closeWeReadUI()
    if account(host)~=owner.account then return false end
    local book=bounded.metadata
    book.book_id=book.bookId
    book.reader_url=bounded.reader_url
    book.detail_updated_at=record.imported_at or os.time();book.detail_source='web'
    host:showBookRecord(book,{verified_metadata=true})
    local detail=host._book_detail_view
    if type(page)=='table' and detail and detail.onClose then
        local close,shown=detail.onClose,scope(host)
        -- An explicit Back returns to the list. Reading the book, signing out,
        -- and other programmatic view closures continue to discard the view.
        function detail:onClose(...)
            local go_back=host._book_detail_view==self and owns(host,shown)
            local result=close(self,...)
            if go_back and not host._book_detail_view then M.list(host,page) end
            return result
        end
    end
    return true
end
local function show_input(host,value,page)
    local owner=scope(host)
    local dialog
    local function dismiss()
        if host._reader_link_input~=dialog then return false end
        local draft=host._reader_link_draft
        if draft and draft.account==owner.account and same_scope(host,owner) then host._reader_link_draft=nil end
        close_view(host,'_reader_link_input');return true
    end
    dialog=require('ui/widget/inputdialog'):new{
        title=_('Paste WeRead reader URL'),input=value or 'https://weread.qq.com/web/reader/',input_type='text',
        buttons={{
            {text=_('Cancel'),id='close',callback=dismiss},
            {text=_('Import reader link'),is_enter_default=true,callback=function()
                if not same_scope(host,owner) then dismiss();return end
                local url=dialog:getInputText();if dismiss() then M.start(host,url,false,page) end
            end},
        },{{text=_('Imported books'),callback=function() if dismiss() and same_scope(host,owner) then M.list(host,page) end end}}},
    }
    host._reader_link_input=dialog
    host:showInputDialog(dialog)
end
function M.input(host,page)
    host:closeWeReadUI()
    local draft=host._reader_link_draft
    if draft and draft.account==account(host) then show_input(host,draft.input,page or draft.page)
    else show_input(host,nil,page) end
end
local function restore(host,job,message)
    if host._weread_suspended or not same_scope(host,job) then return end
    if job.saved_book then
        M.actions(host,job.saved_book,job.page)
    else
        show_input(host,job.input,job.page)
    end
    if message then host:showTransientInfo(message,2) end
end
function M.network_disconnected(host)
    local job=host.reader_link_context
    if not job then return end
    local current=job.current_access()
    M.cancel(host)
    if current then
        restore(host,job,_('Reader link verification was interrupted. Try again when connected.'))
    end
end
function M.start(host,input,refresh,page)
    M.close(host)
    local url=Link.canonical(input)
    if not url then host:showInfo(_('Use a standard HTTPS WeRead book reading link.'));return false end
    local job=scope(host)
    local draft=host._reader_link_draft
    if not refresh and draft and draft.account==job.account then host._reader_link_draft=nil end
    local cached=job.account and storage(host):find(url)
    if cached and not refresh then return open_record(host,cached,job,page) end
    if not ServicePolicy.allows_legacy(host.settings) then host:showWeReadDeviceProtection();return false end
    job.saved_book=cached and cached.metadata.bookId
    job.input,job.page=input,page or 0
    if not NetworkLink.available(host) then
        retain_draft(host,job)
        restore(host,job,_('Connect to verify this reader link.'))
        return false
    end
    if not job.account then host:requireLogin(true,false);return false end
    local access=Link.capture(host.settings)
    if not access or not access.web then
        host:showTransientInfo(_('Please scan the QR code to log in first.'),2)
        if host.qr_login then UIManager:scheduleIn(0.2,function()
            if owns(host,job) and not host._weread_suspended and NetworkLink.available(host) then host.qr_login:start() end
        end) end
        return false
    end
    local settings=host.settings
    local ticket,protection=settings:get('wr_ticket',''),settings:get('wr_wrpa','')
    job.started=os.time()
    host.reader_link_context=job
    local function current_view()
        local age=os.time()-job.started
        return host.reader_link_context==job and host.settings==settings and owns(host,job) and age>=0 and age<=120
    end
    function job.current_access()
        return current_view() and Link.matches(settings,access)
            and settings:get('wr_ticket','')==ticket and settings:get('wr_wrpa','')==protection
    end
    local function show_busy(message)
        host:showBusy(message,function()
            if host.reader_link_context~=job then return end
            local current=job.current_access()
            M.cancel(host)
            if current then restore(host,job) end
        end)
        job.busy=host.busy_message
    end
    local function failed(message)
        if host.reader_link_context~=job then return end
        M.cancel(host)
        restore(host,job,message or _('Could not verify this reader link. Saved links are kept.'))
    end
    show_busy(_('Importing reader link...'))
    if not host.reader_link_worker then
        local ok,worker=pcall(function() return require('weread.lib.memory_worker'):new{scheduler=UIManager,codec=host.client,max_bytes=256*1024} end)
        if not ok then failed();return false end
        host.reader_link_worker=worker
    end
    local launch
    local function recover_web()
        if job.renewal_attempted then failed();return end
        local Auth=require('weread.lib.web_authorization')
        local captured,original=pcall(Auth.capture,settings)
        if not captured then failed();return end
        local api_key=settings:get('api_key','')
        job.renewal_attempted=true
        local Renewal=require('weread.ui.web_renewal')
        local function same_authorization_owner()
            return current_view() and settings:auth_scope_matches(original.scope) and settings:get('api_key','')==api_key
        end
        show_busy(_('Renewing WeRead login…\nTap or press a key to cancel.'))
        local waiting=true
        local called,started,request=pcall(Renewal.run,host,{
            is_current=function() return same_authorization_owner() and NetworkLink.available(host) end,
            expected_revision=original.revision,
        },function(success,receipt)
            if not waiting or host.reader_link_context~=job then return end
            waiting=false
            job.renewal_request=nil
            if not same_authorization_owner() then M.cancel(host);return end
            if not success then
                if not NetworkLink.available(host) then M.network_disconnected(host)
                elseif receipt=='session_changed' then M.cancel(host)
                else failed(Renewal.error_text(receipt)) end
                return
            end
            local verified,fresh=pcall(Auth.capture,settings)
            if not verified or type(receipt)~='table' or fresh.revision~=receipt.revision
                or fresh.scope.vid~=original.scope.vid or fresh.scope.epoch~=original.scope.epoch then
                M.cancel(host);return
            end
            access=Link.capture(settings)
            if not access or not access.web then M.cancel(host);return end
            ticket,protection=fresh.wr_ticket,fresh.wr_wrpa
            if not NetworkLink.available(host) then M.network_disconnected(host);return end
            show_busy(_('Importing reader link...'))
            launch()
        end)
        if not waiting then return end
        if called and started and request and host.reader_link_context==job then job.renewal_request=request
        elseif called and started and request then Renewal.cancel(host,request)
        else failed(Renewal.error_text(called and request or 'renewal_unconfirmed')) end
    end
    launch=function()
        local pending=true
        local selected=access
        local ok,started=pcall(host.reader_link_worker.start,host.reader_link_worker,function()
            local valid,record=pcall(Link.fetch,host.client,url,selected)
            return valid and record or {web_expired=record=='reader_link/web_http_401'}
        end,function(record)
            if not pending or host.reader_link_context~=job then return end
            pending=false
            if not job.current_access() then M.cancel(host);return end
            if not NetworkLink.available(host) then M.network_disconnected(host);return end
            if type(record)=='table' and record.web_expired==true then recover_web();return end
            local valid,bounded=pcall(Link.record,record)
            if not valid or bounded.reader_url~=url or job.saved_book and bounded.metadata.bookId~=job.saved_book then failed();return end
            if not storage(host):put(bounded) then
                failed(_('Could not save this reader link. Check storage and try again.'));return
            end
            bounded.imported_at=os.time()
            M.cancel(host,true)
            if open_record(host,bounded,job,job.page) then host:showTransientInfo(_('Reader link saved on this device.'),2) end
        end)
        if not ok or not started then failed();return false end
        return true
    end
    return launch()
end
local function menu(host,key,title,rows)
    local widget=host:showList(title,rows)
    host[key]=widget
    if widget then widget.close_callback=function() if host[key]==widget then host[key]=nil end end end
    return widget
end
function M.actions(host,id,page)
    M.close(host)
    local owner=scope(host)
    local record=storage(host):get(id)
    if not record or not owner.account then host:showInfo(_('Saved reader link is unavailable.'));return end
    local widget
    local function choose(callback)
        return function()
            if host._reader_link_actions~=widget or not owns(host,owner) then return end
            close_view(host,'_reader_link_actions');callback()
        end
    end
    widget=menu(host,'_reader_link_actions',record.metadata.title,{
        {text=_('Open book'),callback=choose(function() open_record(host,record,owner,page) end)},
        {text=_('Refresh imported book'),callback=choose(function() M.start(host,record.reader_url,true,page) end)},
        {text=_('Remove imported book'),callback=choose(function()
            local confirm
            confirm=require('ui/widget/confirmbox'):new{keep_dialog_open=true,
                text=_('Remove this entry from imported books? Downloaded files and your cloud bookshelf are kept.'),
                ok_text=_('Remove'),cancel_text=_('Cancel'),
                cancel_callback=function() if host._reader_link_confirm==confirm then host._reader_link_confirm=nil end end,
                ok_callback=function()
                    if host._reader_link_confirm~=confirm then return end
                    close_view(host,'_reader_link_confirm')
                    if not owns(host,owner) then return end
                    if storage(host):remove(id) then M.list(host,page) else host:showInfo(_('Could not remove this imported entry.')) end
                end}
            host._reader_link_confirm=confirm;UIManager:show(confirm)
        end)},
        {text=_('Imported books'),callback=choose(function() M.list(host,page) end)},
    })
    if widget and type(page)=='table' then
        widget.close_callback=function()
            if host._reader_link_actions~=widget then return end
            host._reader_link_actions=nil
            if owns(host,owner) then M.list(host,page) end
        end
    end
end

local function browse(query,index,base)
    return {query=query,index=index,cursors={},positions={},base=base}
end

function M.list(host,page)
    host:closeWeReadUI()
    local owner=scope(host)
    if not owner.account then host:showInfo(_('Sign in to view this account\'s imported books.'));return end
    local initial=type(page)=='table' and page or browse('',(page or 0)+1)
    if initial.account and initial.account~=owner.account then return end
    initial.account=owner.account
    local widget,shown,load
    local function current()
        return owns(host,owner) and host._reader_link_menu==widget and (not widget or not widget._shelf_closed)
    end
    local function idle()
        return current() and not host._reader_link_list_job and not host.busy_message and (not widget or not widget._shelf_popup)
    end
    local function remember(selected)
        if not widget then return end
        local focus=widget:getFocusItem()
        local item=selected or focus and widget.item_table[focus.idx] or widget.item_table[widget:getFirstVisibleItemIndex()]
        shown.positions[shown.index]={index=item and item.idx or 1,book_id=item and item.book_id}
    end
    local function render(result,state,index)
        local rows={}
        local function choose(action)
            return function(item)
                if idle() and widget.item_table==rows then return action(item) end
            end
        end
        rows[1]={text=_('Import reader link'),callback=choose(function() remember();M.input(host,state) end)}
        for _,book in ipairs(result.books) do
            local id=book.book_id
            local item={text=book.title,mandatory=book.author,book_id=id}
            item.callback=choose(function() remember(item);M.actions(host,id,state) end)
            rows[#rows+1]=item
        end
        if #result.books==0 then
            rows[#rows+1]={text=_(state.query=='' and 'No imported books on this page.' or 'No matching books.'),select_enabled=false}
        end
        if index>1 then rows[#rows+1]={text=_('Previous batch'),callback=choose(function() load(state,index-1) end)} end
        if result.has_more then rows[#rows+1]={text=_('Next batch'),callback=choose(function() load(state,index+1) end)} end
        if state.query~='' then state.cursors[index+1]=result.after end
        shown,state.index=state,index
        local position=state.positions[index]
        local already_shown=widget~=nil
        if not widget then
            widget=host:showList(_('Imported books'),rows,nil,{left_icon='appbar.search',subtitle=state.query})
            host._reader_link_menu=widget
            if not widget then return end
            local closed=widget.onCloseWidget
            widget.onCloseWidget=function(instance,...)
                instance._shelf_closed=true
                Popup.close(instance)
                if host._reader_link_menu==instance then
                    host._reader_link_menu=nil
                    cancel_list(host)
                end
                if closed then return closed(instance,...) end
            end
            widget.onMenuSelect=function(instance,item)
                if item.select_enabled==false then return true end
                return instance:onMenuChoice(item)
            end
            local function prompt()
                if not idle() then return true end
                local dialog
                local function submit(value)
                    if not current() or not Popup.current(widget,dialog) then return end
                    local query=Query.trim(value)
                    if not Text.valid(query,1024,true) then host:showInfo(_('Search text is too long or invalid.'));return end
                    Popup.close(widget)
                    if query==shown.query then return end
                    local base=shown.base or shown
                    local next_state=query=='' and base or browse(query,1,base)
                    next_state.account=owner.account
                    load(next_state,next_state.index)
                end
                dialog=require('ui/widget/inputdialog'):new{title=_('Search saved books'),input=shown.query,input_type='text',buttons={{
                    {text=_('Clear'),callback=function() submit('') end},
                    {text=_('Search'),is_enter_default=true,callback=function() submit(dialog:getInputText()) end},
                    {text=_('Cancel'),id='close',callback=function()
                        if Popup.current(widget,dialog) then Popup.close(widget) end
                    end},
                }}}
                Popup.show(widget,dialog,function(input) host:showInputDialog(input) end)
                return true
            end
            widget.onLeftButtonTap=prompt
            widget.onReaderLinkSearch=prompt
            if widget.key_events then
                widget.key_events.LeftButtonTap=nil
                widget.key_events.ReaderLinkSearch={{'Menu'}}
            end
        end
        if already_shown or position then
            local row=position and math.min(position.index,#rows) or 1
            if position and position.book_id then
                for i,item in ipairs(rows) do
                    if item.book_id==position.book_id then row=i;break end
                end
            end
            widget.itemnumber=row
            widget:switchItemTable(nil,rows,row,nil,state.query)
        end
    end
    load=function(state,index)
        if not idle() then return end
        remember()
        local job={}
        host._reader_link_list_job=job
        local function active() return current() and host._reader_link_list_job==job end
        local function finish() if host._reader_link_list_job==job then host._reader_link_list_job=nil end end
        local result=Open.start(host,job,active,function()
            local store=storage(host)
            if state.query~='' then return store:search(state.query,state.cursors[index],PAGE_SIZE) end
            return store:list((index-1)*PAGE_SIZE,PAGE_SIZE)
        end,function(found)
            finish()
            if type(found)~='table' or type(found.books)~='table' then
                host:showInfo(_('Saved reader links could not be read. Check storage.'));return
            end
            -- Removing the only item in the last result batch returns to the preceding batch.
            if state.query~='' and index>1 and #found.books==0 then return load(state,index-1) end
            render(found,state,index)
        end,{message=_('Loading saved books…\nTap or press a key to cancel.'),max_bytes=2*1024*1024,on_cancel=finish,on_stale=finish})
        if not result then finish() end
        return result
    end
    return load(initial,initial.index)
end
return M
