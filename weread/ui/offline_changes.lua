-- Discover queued changes, including books which are not yet on the shelf.
-- Opening this list only reads local state; actions go through shelf status.
local UI=require('ui/uimanager')
local Popup=require('weread.ui.shelf_popup')
local ShelfSnapshot=require('weread.lib.shelf_snapshot')
local Util=require('weread.lib.plugin_util')
local _,T=Util.tr,Util.T
local M={}
local function context(host)
    return {account=host.library_db:accountKey(),epoch=host.discovery_epoch or 0,
        session=host._reader_session_gen,document=host.ui and host.ui.document,
        parent=host._book_detail_view,owner=host.shelf_view}
end
local function current(host,ctx)
    return not host._weread_suspended and ctx.account and ctx.account==host.library_db:accountKey()
        and ctx.epoch==(host.discovery_epoch or 0)
        and ctx.session==host._reader_session_gen and ctx.document==(host.ui and host.ui.document)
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
    for id in pairs(wanted) do
        local title
        if lookup then
            local ok,value=pcall(lookup,id)
            if ok then title=usable_title(value) end
        end
        if not title and not host.shelf_regular and host.library_db.getShelfEntry then
            local found,entry=pcall(host.library_db.getShelfEntry,host.library_db,id)
            title=found and entry and ShelfSnapshot.persisted_id(entry.book)==id and usable_title(entry.book.title)
        end
        if title then titles[id]=title end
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
        record.value={book_id=entry.book_id,id=entry.id,phase=entry.phase,before=entry.before,desired=entry.desired}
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
    local menu=host:showList(_('Offline changes'),status_row('Loading offline changes…'))
    if not menu then return false end
    host._offline_changes_menu=menu;menu._offline_owner=owner.owner
    local modules={
        finish=require('weread.ui.finish_offline'),membership=require('weread.ui.membership_offline'),
    }
    local function active()
        return host._offline_changes_menu==menu and current(host,owner)
            and (not owner.owner or Popup.current(owner.owner,menu))
    end
    local close=menu.onCloseWidget
    menu.onCloseWidget=function(widget,...)
        if host._offline_changes_menu==widget then host._offline_changes_menu=nil end
        local worker=widget._offline_worker;widget._offline_worker=nil
        if worker then worker:cancel() end
        if close then return close(widget,...) end
    end
    if owner.owner then Popup.show(owner.owner,menu,function() end) end
    local load
    local generation=0
    local function rows(records)
        local items={}
        local version=generation
        for _record_index,record in ipairs(records) do
            local entry=record.value
            local title=record.title or T(_('Book ID: %1'),entry.book_id)
            local action=record.kind=='finish' and (entry.desired and _('Mark finished') or _('Mark unfinished'))
                or (entry.desired and _('Add to shelf') or _('Remove from shelf'))
            local status=_(entry.phase=='queued' and 'Pending sync' or 'Needs review')
            items[#items+1]={text=title,mandatory=T(_('%1 · %2'),action,status),callback=function()
                if not active() or version~=generation or menu._offline_worker then return end
                local ok,fresh,reason=pcall(modules[record.kind].get,host,entry.book_id)
                if not active() or version~=generation then return end
                if not ok or reason then host:showInfo(_('Could not read offline changes.'));return end
                if not fresh or fresh.id~=entry.id or fresh.phase~=entry.phase
                    or fresh.before~=entry.before or fresh.desired~=entry.desired then
                    load(true)
                    return
                end
                M.cancel(host)
                require('weread.ui.shelf_state').show(host,entry.book_id)
            end}
        end
        return items
    end
    load=function(refresh)
        generation=generation+1
        local ok,worker=pcall(function()
            return require('weread.lib.memory_worker'):new{
                scheduler=UI,codec=host.client,max_bytes=4*1024*1024,fast_start=true,
            }
        end)
        if not ok or not worker then
            menu:switchItemTable(nil,status_row('Could not read offline changes.'));return
        end
        menu._offline_worker=worker
        if refresh then menu:switchItemTable(nil,status_row('Loading offline changes…')) end
        local function complete(result)
            if menu._offline_worker~=worker then return end
            menu._offline_worker=nil
            if not active() then return end
            local records=type(result)=='table' and result.records
            if type(records)~='table' then
                menu:switchItemTable(nil,status_row('Could not read offline changes.'));return
            end
            menu:switchItemTable(nil,#records==0 and status_row('No offline changes.') or rows(records))
            if refresh then host:showInfo(_('Offline changes have changed. The list was refreshed.')) end
        end
        local started,running=pcall(worker.start,worker,function() return read(host,owner,modules) end,complete)
        if not started or not running then complete() end
    end
    load()
    return true
end
return M
