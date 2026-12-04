-- Actions stay tied to the page, account and book that opened the menu.
local ButtonDialog=require('ui/widget/buttondialog')
local UI=require('ui/uimanager')
local Popup=require('weread.ui.shelf_popup')
local Protocol=require('weread.lib.protocol')
local Snapshot=require('weread.lib.shelf_snapshot')
local _=require('weread.lib.plugin_util').tr
local M={}

function M.available(host,id)
    local library=host.library_db
    local account=library and library.accountKey and library:accountKey()
    local membership=account and host.shelf_membership
        and require('weread.lib.shelf_membership_write').book_id(id)
    local finished
    if account and host.client and library.open and library.getShelfStatus
        and #id<=20 and id:match('^[1-9]%d*$') then
        local ok,state=pcall(library.getShelfStatus,library,id)
        finished=ok and type(state)=='table' and state.present==true
    end
    return membership and true or false,finished==true
end

function M.change(host,id,module,current,owner,title)
    -- A second activation must not cancel an existing status/change flow.
    if not current() or host._shelf_state_menu or not host:showShelfState(id) then return false end
    local menu=host._shelf_state_menu
    if not current() or not menu or owner and not Popup.current(owner,menu) then return false end
    return require(module).open(host,id,nil,title)
end

-- Capture the advertised operation. A delayed second tap must never undo the
-- first tap, or remove a book which was removed and added again elsewhere.
function M.read_later_action(host,book,current,changed,source_account)
    local db=host.library_db
    local dir=host.settings and host.settings.data_dir
    if not db or not db.accountKey or not dir then return end
    local Store=require('weread.lib.read_later')
    local account=Store.account(host)
    local id=Snapshot.persisted_id(book)
    if not id or Protocol.is_mp_book(id) then return end
    source_account=source_account or book._official_profile or db:accountKey()
    if not account or source_account~=account then return end
    local function same_book()
        local owner=require('weread.lib.download_book_record').owner(book)
        return Snapshot.persisted_id(book)==id and (not owner or owner==account)
            and (not book._official_profile or book._official_profile==account)
    end
    if not same_book() then return end
    local saved,reason=Store.find_book(host,account,book)
    if reason=='invalid' then return end
    local item={}
    local function bind(before,read_error)
        item.text=_(before and 'Remove from Read later' or 'Add to Read later')
        local function activate()
            if item.callback~=activate or host._weread_suspended or not current()
                or not host.settings or host.settings.data_dir~=dir or Store.account(host)~=account or not same_book() then return end
            local result,err
            if read_error then
                err=read_error
            elseif before then
                result,err=Store.remove(host,before)
            else
                result,err=Store.add_book(host,account,book)
            end
            if not result then
                local message=err=='full' and 'Read later is full. Remove a book and try again.'
                    or err=='stale' and 'Read later has changed. Reopen this book and try again.'
                    or 'Could not update Read later. Check local storage and try again.'
                host:showInfo(_(message))
                return
            end
            if changed then
                if before then bind(nil) else bind(result) end
                changed(item)
            else
                item.callback=nil
                local message=_(before and 'Removed from Read later.' or 'Added to Read later.')
                if host.showTransientInfo then host:showTransientInfo(message) else host:showInfo(message) end
            end
        end
        item.callback=activate
    end
    bind(saved,reason)
    return item
end

local function chapter_source(host,id)
    if not host.settings then return end
    local book,conflict=require('weread.lib.download_book_record').load(host,id)
    if conflict then return end
    -- Only probe paths indexed for this book and the native presence marker.
    -- Directory walks and EPUB verification belong to the catalog workers.
    if book and host:bookRecordHasDownload(book) then return 'standard' end
    if require('weread.ui.checkpoint_reading').has_plan(host,book or {book_id=id}) then return 'standard' end
    if host.nativeChapterCachePresent and host:nativeChapterCachePresent(id) then return 'eink' end
end

function M.open(host,owner,book,current,local_groups,local_pin)
    if not current() or owner._shelf_popup or type(book)~='table' then return false end
    local id=Snapshot.persisted_id(book)
    if not id or Protocol.is_mp_book(id) then return false end
    local membership,finished=M.available(host,id)
    if not current() then return false end
    local dialog
    local function action(callback)
        return function()
            UI:nextTick(function()
                if not current() or not Popup.current(owner,dialog) then return end
                Popup.close(owner)
                if current() and Snapshot.persisted_id(book)==id then callback() end
            end)
        end
    end
    local buttons={
        {{text=_('Read now'),callback=action(function()
            host:readFromBookList(book,owner,current)
        end)}},
        {{text=_('Book details'),callback=action(function()
            local bookstore=owner._bookstore_state
            host:showBookRecord(book,bookstore and bookstore.cached and {cached_only=true} or nil)
        end)}},
    }
    if chapter_source(host,id) then
        table.insert(buttons,2,{{text=_('Downloaded chapters'),callback=action(function()
            local source=chapter_source(host,id)
            if source=='eink' then
                return require('weread.ui.native_direct_reading').start(host,book,owner,{cached=true,shelf_current=current})
            end
            if not source then return host:showInfo(_('No downloaded chapters found.')) end
            local detail=host:showBookMenu(book)
            if not detail then return end
            detail._download_book_record=function() return require('weread.lib.download_book_record').load(host,id) end
            host:showSavedChapters(id,detail,nil,function()
                if Snapshot.persisted_id(book)==id and host.nativeChapterCachePresent and host:nativeChapterCachePresent(id) then
                    return require('weread.ui.native_direct_reading').start(host,book,detail,{cached=true})
                end
                host:showInfo(_('No downloaded chapters found.'))
            end)
        end)}})
    end
    local later=M.read_later_action(host,book,current)
    if later then buttons[#buttons+1]={{text=later.text,callback=action(later.callback)}} end
    if type(local_groups)=='function' then buttons[#buttons+1]={{text=_('Local groups for this book'),callback=action(local_groups)}} end
    if type(local_pin)=='table' and type(local_pin.callback)=='function' then
        buttons[#buttons+1]={{text=_(local_pin.pinned and 'Remove local pin' or 'Pin on this device'),callback=action(local_pin.callback)}}
    end
    if membership then buttons[#buttons+1]={{text=_('Change cloud membership'),callback=action(function()
        M.change(host,id,'weread.ui.shelf_membership_write',current,owner,book.title)
    end)}} end
    if finished then buttons[#buttons+1]={{text=_('Change finished mark'),callback=action(function()
        M.change(host,id,'weread.ui.finish_change',current,owner)
    end)}} end
    buttons[#buttons+1]={{text=_('Shelf status'),callback=action(function() host:showShelfState(id) end)}}
    buttons[#buttons+1]={{text=_('Cancel'),callback=action(function() end)}}
    dialog=ButtonDialog:new{title=book.title or _('Book details'),buttons=buttons}
    Popup.show(owner,dialog)
    return true
end
return M
