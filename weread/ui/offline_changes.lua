-- Discover queued changes, including books which are not yet on the shelf.
-- Opening this list only reads local state; actions go through shelf status.
local UI=require('ui/uimanager')
local Popup=require('weread.ui.shelf_popup')
local ShelfSnapshot=require('weread.lib.shelf_snapshot')
local Util=require('weread.lib.plugin_util')
local _,T=Util.tr,Util.T
local M={}
local function context(host)
    local document=host.ui and host.ui.document
    return {account=host.library_db:accountKey(),epoch=host.discovery_epoch or 0,
        session=host._reader_session_gen,document=document,file=document and document.file,
        parent=host._book_detail_view,owner=host.shelf_view}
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
    local wanted,titles={},{}
    for _,record in ipairs(records) do
        if not usable_title(record.value.title) then wanted[record.value.book_id]=true end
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
    return titles
end

local function read(host,owner,modules)
    local records={}
    for kind,module in pairs(modules) do
        local entries=module.list(host)
        if type(entries)~='table' then return end
        for _,entry in ipairs(entries) do records[#records+1]={kind=kind,value=entry} end
    end
    table.sort(records,function(a,b)
        if a.value.created_at~=b.value.created_at then return a.value.created_at<b.value.created_at end
        if a.value.book_id~=b.value.book_id then return a.value.book_id<b.value.book_id end
        return a.kind<b.kind
    end)
    local titles=title_map(host,records,owner.account)
    for _,record in ipairs(records) do
        local entry=record.value
        record.title=usable_title(entry.title) or titles[entry.book_id]
        record.value={book_id=entry.book_id,id=entry.id,phase=entry.phase,created_at=string.format('%.0f',entry.created_at),
            before=entry.before,desired=entry.desired}
    end
    return {records=records}
end

local function status_row(label)
    return {{text=_(label),select_enabled=false}}
end

function M.show(host)
    M.cancel(host)
    if not host.library_db or not host.library_db.open or not host.client then
        host:showInfo(_('Could not read offline changes.'));return false
    end
    local owner=context(host)
    if not current(host,owner) then host:showInfo(_('Sign in to view offline changes.'));return false end
    local modules={
        finish=require('weread.ui.finish_offline'),membership=require('weread.ui.membership_offline'),
    }
    local menu,load
    local function active()
        return menu and host._offline_changes_menu==menu and current(host,owner)
            and (not owner.owner or Popup.current(owner.owner,menu))
    end
    local function valid_item(item)
        return active() and not menu._offline_worker and type(item)=='table' and item.offline_index
            and menu.item_table[item.offline_index]==item
    end
    local function stop_worker(widget)
        local worker=widget._offline_worker;widget._offline_worker=nil
        if worker then worker:cancel() end
        if widget._offline_notice then UI:unschedule(widget._offline_notice);widget._offline_notice=nil end
        if widget._offline_busy and host.busy_message==widget._offline_busy then host:closeBusy() end
        widget._offline_busy=nil
    end
    local function start_worker(limit,task,done,show_notice)
        local ok,worker=pcall(function()
            return require('weread.lib.memory_worker'):new{
                scheduler=UI,codec=host.client,max_bytes=limit,fast_start=true,
            }
        end)
        if not ok or not worker then if active() then done() end;return end
        menu._offline_worker=worker
        if show_notice then
            menu._offline_notice=function()
                if not active() or menu._offline_worker~=worker or host.busy_message then return end
                host:showBusy(_('Checking saved shelf status…\nTap or press a key to cancel.'),function()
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
    local function select_item(item)
        if not valid_item(item) then return end
        local record=item.offline_record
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
            local action=record.kind=='finish' and (entry.desired and _('Mark finished') or _('Mark unfinished'))
                or (entry.desired and _('Add to shelf') or _('Remove from shelf'))
            local status=_(entry.phase=='queued' and 'Pending sync' or 'Needs review')
            return T(_('%1 · %2'),action,status)
        end
        if key=='callback' then
            local callback=function() select_item(item) end
            item.callback=callback
            return callback
        end
    end}
    menu=host:showList(_('Offline changes'),status_row('Loading offline changes…'),nil,{on_choice=select_item})
    if not menu then return false end
    host._offline_changes_menu=menu;menu._offline_owner=owner.owner
    local close=menu.onCloseWidget
    menu.onCloseWidget=function(widget,...)
        if host._offline_changes_menu==widget then host._offline_changes_menu=nil end
        stop_worker(widget)
        if close then return close(widget,...) end
    end
    if owner.owner then Popup.show(owner.owner,menu,function() end) end
    local function rows(records)
        local items={}
        for index,record in ipairs(records) do
            items[index]=setmetatable({offline_record=record,offline_index=index},row_layout)
        end
        return items
    end
    load=function(refresh)
        if refresh then menu:switchItemTable(nil,status_row('Loading offline changes…')) end
        start_worker(4*1024*1024,function() return read(host,owner,modules) end,function(result)
            local records=type(result)=='table' and result.records
            if type(records)~='table' then
                menu:switchItemTable(nil,status_row('Could not read offline changes.'));return
            end
            menu:switchItemTable(nil,#records==0 and status_row('No offline changes.') or rows(records))
            if refresh then host:showInfo(_('Offline changes have changed. The list was refreshed.')) end
        end)
    end
    load()
    return true
end
return M
