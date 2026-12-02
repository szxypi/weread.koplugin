-- Ask before replacing a missing resume chapter with another cached chapter.
local ConfirmBox=require('ui/widget/confirmbox')
local UI=require('ui/uimanager')
local Popup=require('weread.ui.shelf_popup')
local Scope=require('weread.ui.page_scope')
local ReadAccess=require('weread.lib.read_access')
local _=require('weread.lib.plugin_util').tr
local M={}

function M.cancel(host)
    local state=host._missing_resume_confirmation
    host._missing_resume_confirmation=nil
    if not state then return end
    if state.owner and Popup.current(state.owner,state.dialog) then Popup.close(state.owner)
    else UI:close(state.dialog) end
end

function M.show(host,book_id,view,expected_uid,origin,original)
    local owner=host.shelf_view
    if host._weread_suspended or view and (host._book_detail_view~=view or view._detail_closed)
        or origin and not origin.current() then return false end
    M.cancel(host)
    local scope=Scope.capture(host,owner)
    local state={owner=owner};host._missing_resume_confirmation=state
    local dialog
    local function current_page()
        return not host._weread_suspended and scope()
            and (not view or host._book_detail_view==view and not view._detail_closed)
            and (not origin or origin.current())
    end
    local function current()
        return host._missing_resume_confirmation==state and current_page()
            and (not owner or Popup.current(owner,dialog))
    end
    local function load_book()
        local load_saved=view and view._download_book_record or origin and origin.load_book
        if load_saved then return load_saved() end
        return ReadAccess.load_cached_book(host.settings,book_id)
    end
    local text=_('Your last reading chapter is unavailable offline. Opening another cached chapter may change your local reading position, even without turning a page. Continue?')
    local original_owner=view or origin and origin.owner
    local other_buttons
    if original and original_owner then
        text=text..'\n\n'.._('The original file keeps its own reading position on this device.')
        other_buttons={{{text=_('Read original file'),callback=function()
            if not current() then return end
            M.cancel(host)
            local latest=load_book()
            local account=host.library_db and host.library_db:accountKey()
            if not latest or not account or latest._library_account_key and latest._library_account_key~=account then
                host:showInfo(_('Reading position or cache changed. Please try again.'));return
            end
            return require('weread.ui.personal_original').resume(host,book_id,original_owner,current_page,original)
        end}}}
    end
    dialog=ConfirmBox:new{
        text=text,other_buttons=other_buttons,
        ok_text=_('Read cached copy'),cancel_text=_('Cancel'),
        ok_callback=function()
            if not current() then return end
            M.cancel(host)
            local latest=load_book()
            if not latest then return end
            host:openCachedReading(latest,view,origin,{prefer_exact=true,confirmed_missing_uid=expected_uid},function()
                host:showInfo(_('Reading position or cache changed. Please try again.'))
                return false
            end)
        end,
        cancel_callback=function() if current() then M.cancel(host) end end,
    }
    state.dialog=dialog
    local closed=dialog.onCloseWidget
    dialog.onCloseWidget=function(widget,...)
        if host._missing_resume_confirmation==state then host._missing_resume_confirmation=nil end
        if closed then return closed(widget,...) end
    end
    if owner then
        if not Popup.show(owner,dialog) then host._missing_resume_confirmation=nil;return false end
    else UI:show(dialog) end
    return true
end
return M
