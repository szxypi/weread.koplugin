-- Cached account snapshot and independently verified cloud changes.
local Flags=require('weread.lib.shelf_flags')
local Intent=require('weread.lib.shelf_change_intent')
local FlagOffline=require('weread.ui.shelf_flag_offline')
local UIManager=require('ui/uimanager')
local Util=require('weread.lib.plugin_util')
local _,T=Util.tr,Util.T
local M={}
local function cancel_check(host)
    local check=package.loaded['weread.ui.offline_shelf_check']
    if check then check.cancel(host) end
end
local function scope(host)
    local document=host.ui and host.ui.document
    return {account=host.library_db:accountKey(),epoch=host.discovery_epoch or 0,session=host._reader_session_gen,
        document=document,file=document and document.file,parent=host._book_detail_view}
end
local function current(host,owner)
    return not host._weread_suspended and owner.account==host.library_db:accountKey() and owner.epoch==(host.discovery_epoch or 0)
        and owner.session==host._reader_session_gen and owner.document==(host.ui and host.ui.document)
        and (not owner.document or owner.document.file==owner.file)
        and owner.parent==host._book_detail_view
end
function M.cancel(host)
    cancel_check(host)
    FlagOffline.cancel(host)
    local reading_state=package.loaded['weread.ui.reading_state']
    if reading_state then reading_state.cancel(host) end
    local reading_change=package.loaded['weread.ui.reading_state_change']
    if reading_change then reading_change.cancel(host) end
    local offline=package.loaded['weread.ui.finish_offline']
    if offline then offline.cancel_dialog(host) end
    local member_offline=package.loaded['weread.ui.membership_offline']
    if member_offline then member_offline.cancel_dialog(host) end
    if host._shelf_flag_change_ui then require('weread.ui.shelf_flag_change').cancel(host) end
    if host._finish_change_ui then require('weread.ui.finish_change').cancel(host) end
    if host._shelf_membership_ui then require('weread.ui.shelf_membership_write').cancel(host) end
    local menu=host._shelf_state_menu;host._shelf_state_menu=nil
    if menu then
        local parent=host.shelf_view
        UIManager:close(menu)
        if parent then UIManager:nextTick(function()
            local module=package.loaded['weread.ui.finish_offline']
            if module and host.shelf_view==parent and not host._shelf_state_menu then module.flush_view(host) end
        end) end
    end
end
local function text(value)
    if value==true then return _('Yes') elseif value==false then return _('No') end
    return _('Not provided')
end
local function valid_id(id)
    return type(id)=='string' and id~='' and #id<=256 and not id:find('[%z%c]')
end
local function numeric_id(id)
    return #id<=20 and id:match('^[1-9]%d*$')
end
local function projected_change(entry)
    return entry and {id=entry.phase=='dispatching' and entry.id or nil,desired=entry.desired,phase=entry.phase} or nil
end

local function pending_membership(host)
    if host.shelf_membership then return host.shelf_membership:pending() end
end

function M.pending_changes(host)
    local records,unreadable={},false
    local function append(kind,record,reason)
        if reason then unreadable=true end
        local intent=Intent.project(record,kind)
        if intent then records[#records+1]=intent end
    end
    append('membership',pending_membership(host))
    append('finish',require('weread.ui.finish_change').pending(host))
    append('reading',require('weread.ui.reading_state_change').pending(host))
    append('flag',require('weread.ui.shelf_flag_change').pending(host))
    return records,unreadable
end

function M.cancel_prepared(host,account,expected)
    if expected.phase~='prepared' or host.library_db:accountKey()~=account then return 'changed' end
    local kind=expected.kind
    local module=kind=='finish' and 'finish_change_store' or kind=='reading' and 'reading_state_change_store'
        or (kind=='private' or kind=='pinned') and 'shelf_flag_change_store'
    if not module then return 'changed' end
    local journal=require('weread.lib.'..module):new(host.library_db,host.client)
    local record,reason=journal:read()
    if reason then return 'storage' end
    if not Intent.matches(record,expected) then return 'changed' end
    if journal:finish(record,'prepared',true) then return 'cancelled' end
    record,reason=journal:read()
    if not reason and not Intent.matches(record,expected) then return 'changed' end
    return 'storage'
end

-- Only display fields cross the worker boundary. Prompts and dispatch still
-- look up their own current records through the normal action handlers.
function M.read(host,id,expected)
    if not valid_id(id) then return nil,'invalid' end
    local owner=scope(host)
    local ok,entry=pcall(host.library_db.getShelfStatus,host.library_db,id)
    if not current(host,owner) then return nil,'session' end
    entry=ok and type(entry)=='table' and entry or {}
    local book=entry.book
    local snapshot={book_id=id,account=owner.account,has_book=not not book,cached_at=entry.cached_at,
        pinned=Flags.display(book,'pinned'),private=Flags.display(book,'private'),finished=Flags.display(book,'finished')}
    if type(entry.present)=='boolean' then snapshot.present=entry.present end
    local pending,pending_errors={},{}
    if host.shelf_membership and require('weread.lib.shelf_membership_write').book_id(id) then
        pending.membership,pending_errors.membership=pending_membership(host)
        snapshot.membership_pending=not not pending.membership
    end
    local offline,member,finish_reason,member_reason
    local flag_requests,flag_errors={},{}
    if host.client and host.library_db.open then
        if numeric_id(id) then
            pending.finish,pending_errors.finish=require('weread.ui.finish_change').pending(host)
            snapshot.finish_pending=not not pending.finish
        end
        if require('weread.lib.reading_state').id(id) then
            pending.reading,pending_errors.reading=require('weread.ui.reading_state_change').pending(host)
            snapshot.reading_pending=not not pending.reading
            snapshot.reading_known=entry.present==true and type(FlagOffline.started(host,id))=='boolean'
            flag_requests.reading,flag_errors.reading=FlagOffline.get(host,id,'reading')
        end
        if require('weread.lib.shelf_flag_change_contract').pin_id(id) then
            pending.flag,pending_errors.flag=require('weread.ui.shelf_flag_change').pending(host)
            local flag=pending.flag
            if flag then
                snapshot.flag_pending=type(flag)=='table' and flag.metadata
                    and flag.metadata.kind=='pinned' and 'pinned' or 'private'
            end
        end
        offline,finish_reason=require('weread.ui.finish_offline').get(host,id)
        member,member_reason=require('weread.ui.membership_offline').get(host,id)
        for _,kind in ipairs({'pinned','private'}) do
            flag_requests[kind],flag_errors[kind]=FlagOffline.get(host,id,kind)
        end
    end
    if not current(host,owner) then return nil,'session' end
    if expected and expected.journal then
        local kind=expected.kind
        local source=(kind=='pinned' or kind=='private') and 'flag' or kind
        if pending_errors[source] then return nil,'storage' end
        if not Intent.matches(pending[source],expected.value) then return nil,'changed' end
        snapshot.pending_intent=expected.value
    elseif expected then
        local fresh,reason
        if expected.kind=='finish' then fresh,reason=offline,finish_reason
        elseif expected.kind=='membership' then fresh,reason=member,member_reason
        else fresh,reason=flag_requests[expected.kind],flag_errors[expected.kind] end
        local selected=expected.value
        if reason then return nil,'storage' end
        if not fresh or fresh.id~=selected.id or fresh.phase~=selected.phase
            or string.format('%.0f',fresh.created_at)~=selected.created_at
            or fresh.before~=selected.before or fresh.desired~=selected.desired then return nil,'changed' end
    end
    snapshot.offline,snapshot.member_offline=projected_change(offline),projected_change(member)
    snapshot.pinned_offline,snapshot.private_offline=projected_change(flag_requests.pinned),projected_change(flag_requests.private)
    snapshot.reading_offline=projected_change(flag_requests.reading)
    snapshot.pinned_known=entry.present==true and type(Flags.flag(book,'isTop').value)=='boolean'
    snapshot.private_known=entry.present==true and type(Flags.flag(book,'secret').value)=='boolean'
    return snapshot
end

function M.show(host,id,snapshot)
    if not valid_id(id) then return false end
    M.cancel(host)
    local owner=scope(host)
    snapshot=snapshot or M.read(host,id)
    if type(snapshot)~='table' or snapshot.account~=owner.account or snapshot.book_id~=id
        or not current(host,owner) then return false end
    local present,finished=snapshot.present,snapshot.finished
    local offline,member_offline=snapshot.offline,snapshot.member_offline
    local items={
        {text=_('In cloud bookshelf'),mandatory=member_offline and (text(member_offline.desired)..' · '.._(member_offline.phase=='queued' and 'Pending sync' or 'Needs review'))
            or (type(present)=='boolean' and text(present) or _('Unknown')),select_enabled=false},
        {text=_('Pinned'),mandatory=text(snapshot.pinned),select_enabled=false},
        {text=_('Private reading'),mandatory=text(snapshot.private),select_enabled=false},
        {text=_('Finished reading'),mandatory=offline and (text(offline.desired)..' · '.._(offline.phase=='queued' and 'Pending sync' or 'Needs review'))
            or text(finished),select_enabled=false},
    }
    if member_offline then items[#items+1]={text=_('Saved cloud bookshelf state'),mandatory=type(present)=='boolean' and text(present) or _('Unknown'),select_enabled=false} end
    if offline then items[#items+1]={text=_('Saved cloud finished mark'),mandatory=text(finished),select_enabled=false} end
    if snapshot.has_book or type(present)=='boolean' then
        local stamp=snapshot.cached_at
        local date=type(stamp)=='number' and stamp>=1 and stamp<=4102444800 and os.date('%Y-%m-%d %H:%M',stamp)
        items[#items+1]={text=_('Saved shelf snapshot'),mandatory=date or _('Time unavailable'),select_enabled=false}
    end
    if present==false then
        items[#items+1]={text=_('The last saved bookshelf does not contain this book.'),select_enabled=false}
    elseif present==true and not snapshot.has_book then
        items[#items+1]={text=_('Saved status fields are unavailable for this book.'),select_enabled=false}
    elseif not snapshot.has_book then
        items[#items+1]={text=_('No saved shelf snapshot for this book.'),select_enabled=false}
    end
    local menu
    local function pending_intent(kind)
        local intent=snapshot.pending_intent
        if intent and intent.kind==kind then return intent end
    end
    local function add_check(label,kind,pending,entry,check_pending)
        if not pending and (not entry or entry.phase~='dispatching') then return end
        local function menu_current() return host._shelf_state_menu==menu and current(host,owner) end
        items[#items+1]={text=_(label),callback=function()
            if not menu_current() then return end
            if pending then check_pending()
            else require('weread.ui.offline_shelf_check').open(host,id,kind,entry,menu_current) end
        end}
    end
    if host.shelf_membership and require('weread.lib.shelf_membership_write').book_id(id) then
        items[#items+1]={text=_('Change cloud membership'),callback=function()
            if host._shelf_state_menu==menu and current(host,owner) then require('weread.ui.shelf_membership_write').open(host,id) end
        end}
        add_check('Check pending bookshelf change','membership',snapshot.membership_pending,member_offline,function()
            require('weread.ui.shelf_membership_write').open(host,id,true,nil,pending_intent('membership'))
        end)
    end
    if host.client and host.library_db.open and numeric_id(id) then
        items[#items+1]={text=_('Change finished mark'),callback=function()
            if host._shelf_state_menu==menu and current(host,owner) then require('weread.ui.finish_change').open(host,id) end
        end}
        add_check('Check pending finished-mark change','finished',snapshot.finish_pending,offline,function()
            require('weread.ui.finish_change').open(host,id,true,pending_intent('finish'))
        end)
    end
    if host.client and host.library_db.open and require('weread.lib.reading_state').id(id) then
        items[#items+1]={text=_('Check started-reading status'),callback=function()
            if host._shelf_state_menu==menu and current(host,owner) then require('weread.ui.reading_state').open(host,id,menu) end
        end}
        items[#items+1]={text=_('Change started-reading status'),callback=function()
            if host._shelf_state_menu==menu and current(host,owner) then require('weread.ui.reading_state_change').open(host,id) end
        end}
        local request=snapshot.reading_offline
        if request or snapshot.reading_known then
            items[#items+1]={text=_(request and 'Saved started-reading request' or 'Save started-reading request for later'),
                mandatory=request and T(_('%1 · %2'),FlagOffline.action('reading',request.desired),
                    _(request.phase=='queued' and 'Awaiting confirmation' or 'Needs review')) or nil,callback=function()
                    if host._shelf_state_menu==menu and current(host,owner) then FlagOffline.open(host,id,'reading') end
                end}
        end
        if snapshot.reading_pending then
            items[#items+1]={text=_('Check pending started-reading change'),callback=function()
                if host._shelf_state_menu==menu and current(host,owner) then
                    require('weread.ui.reading_state_change').open(host,id,true,pending_intent('reading'))
                end
            end}
        end
    end
    if host.client and host.library_db.open and numeric_id(id) then
        items[#items+1]={text=_('Change private reading'),callback=function()
            if host._shelf_state_menu==menu and current(host,owner) then require('weread.ui.shelf_flag_change').open(host,id) end
        end}
        if snapshot.private_offline or snapshot.private_known then
            local request=snapshot.private_offline
            items[#items+1]={text=_(request and 'Saved private-reading request' or 'Save private-reading request for later'),
                mandatory=request and T(_('%1 · %2'),FlagOffline.action('private',request.desired),
                    _(request.phase=='queued' and 'Awaiting confirmation' or 'Needs review')) or nil,callback=function()
                    if host._shelf_state_menu==menu and current(host,owner) then FlagOffline.open(host,id,'private') end
                end}
        end
    end
    if host.client and host.library_db.open and require('weread.lib.shelf_flag_change_contract').pin_id(id) then
        items[#items+1]={text=_('Change cloud pin'),callback=function()
            if host._shelf_state_menu==menu and current(host,owner) then require('weread.ui.shelf_flag_change').open(host,id,false,'pinned') end
        end}
        if snapshot.pinned_offline or snapshot.pinned_known then
            local request=snapshot.pinned_offline
            items[#items+1]={text=_(request and 'Saved cloud pin request' or 'Save cloud pin request for later'),
                mandatory=request and T(_('%1 · %2'),FlagOffline.action('pinned',request.desired),
                    _(request.phase=='queued' and 'Awaiting confirmation' or 'Needs review')) or nil,callback=function()
                    if host._shelf_state_menu==menu and current(host,owner) then FlagOffline.open(host,id,'pinned') end
                end}
        end
        add_check('Check pending cloud pin change','pinned',snapshot.flag_pending=='pinned',
            not snapshot.flag_pending and snapshot.pinned_offline,function()
                require('weread.ui.shelf_flag_change').open(host,id,true,'pinned',nil,pending_intent('pinned'))
            end)
        if numeric_id(id) then
            add_check('Check pending private-reading change','private',snapshot.flag_pending and snapshot.flag_pending~='pinned',
                not snapshot.flag_pending and snapshot.private_offline,function()
                    require('weread.ui.shelf_flag_change').open(host,id,true,'private',nil,pending_intent('private'))
                end)
        end
    end
    items[#items+1]={text=_('Refresh shelf status'),callback=function()
        if host._shelf_state_menu~=menu or not current(host,owner) then return end
        if host.shelf_refreshing then host:showInfo(_('The bookshelf is already refreshing. Please wait.'));return end
        host:closeWeReadUI()
        local refresh_owner=scope(host)
        local applied=false
        host:refreshBookshelf(nil,{on_loaded=function(saved)
            if applied or not current(host,refresh_owner) then return end
            applied=true
            if saved==false then
                host:showInfo(_('The bookshelf was read, but its status could not be saved. The saved snapshot is unchanged.'))
            else M.show(host,id) end
        end})
    end}
    items[#items+1]={text=_('About shelf status'),callback=function()
        if host._shelf_state_menu~=menu or not current(host,owner) then return end
        host:showInfo(_('These statuses come from the last saved bookshelf. Refresh to see changes from other devices. “Unknown” membership means no complete saved list is available. “Not provided” means a status was not returned. Reading progress and the finished mark are separate.'))
    end}
    menu=host:showList(_('Shelf status'),items);host._shelf_state_menu=menu
    if menu then
        local on_close=menu.onCloseWidget
        menu.onCloseWidget=function(instance,...)
            local owned=host._shelf_state_menu==instance
            if host._shelf_state_menu==instance then
                cancel_check(host)
                FlagOffline.cancel(host)
                local reading_state=package.loaded['weread.ui.reading_state'];if reading_state then reading_state.cancel(host) end
                local reading_change=package.loaded['weread.ui.reading_state_change'];if reading_change then reading_change.cancel(host) end
                local member=package.loaded['weread.ui.membership_offline'];if member then member.cancel_dialog(host) end
                if host._shelf_flag_change_ui then require('weread.ui.shelf_flag_change').cancel(host) end
                if host._finish_change_ui then require('weread.ui.finish_change').cancel(host) end
                if host._shelf_membership_ui then require('weread.ui.shelf_membership_write').cancel(host) end
                host._shelf_state_menu=nil
            end
            if owned and host.shelf_view then
                local parent=host.shelf_view
                UIManager:nextTick(function()
                    local module=package.loaded['weread.ui.finish_offline']
                    if module and host.shelf_view==parent and not host._shelf_state_menu then module.flush_view(host) end
                end)
            end
            if on_close then return on_close(instance,...) end
        end
        -- A status opened from a shelf cell remains owned by that shelf.
        -- Background cover/status redraws wait until this menu is dismissed.
        local parent=host.shelf_view
        if parent and not host._book_detail_view and not parent._shelf_closed then
            require('weread.ui.shelf_popup').show(parent,menu,function() end)
        end
    end
    return menu~=nil
end
return M
