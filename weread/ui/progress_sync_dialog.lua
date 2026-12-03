local ConfirmBox = require("ui/widget/confirmbox")
local InfoMessage = require("ui/widget/infomessage")
local UIManager = require("ui/uimanager")
local T = require("ffi/util").template

local I18n = require("weread.lib.i18n")
local Protocol = require("weread.lib.protocol")

local ProgressSyncDialog = {}

local function _(text)
    return I18n.tr(text)
end

local function percent(position)
    return string.format("%.0f", tonumber(position and position.percent) or 0)
end

local function position_label(position, chapter, later)
    local label = percent(position).."%"
    if type(chapter)=="string" and #chapter<=2048 then
        local title=chapter:gsub("[%z%c]", " "):gsub("%s+", " "):match("^%s*(.-)%s*$")
        local short=Protocol.utf8_substr(title,24)
        if short~="" then label=label.." · "..short..(short~=title and "…" or "") end
    end
    if later then label=label.." · ".._("Later in the text") end
    return label
end

function ProgressSyncDialog.show_choice(context)
    local message
    if context.initialize_cloud then
        message=T(_("WeRead has no chapter position for \"%1\" yet. Sync the current KOReader position to begin cloud progress? Later automatic syncing starts only after this position is confirmed."),context.book_title)
    else
        local pattern=context.source_conflict
            and "WeRead's two progress sources disagree for \"%1\".\n\nKOReader: %2\nSelected cloud position: %3\n\nChoose which position to keep."
            or "Reading progress differs for \"%1\".\n\nKOReader: %2\nWeRead: %3\n\nChoose which position to keep."
        message=T(_(pattern),context.book_title,
            position_label(context.local_position,context.local_chapter_title,context.source_order=='local_ahead'),
            position_label(context.remote_position,context.remote_chapter_title,context.source_order=='remote_ahead'))
    end

    local dialog=ConfirmBox:new{
        title = _("Reading progress sync"),
        text = message,
        ok_text = context.initialize_cloud and _("Sync current position") or _("Use WeRead progress"),
        cancel_text = _("Keep KOReader progress"),
        ok_callback = context.initialize_cloud and context.initialize or context.use_remote,
        cancel_callback = context.keep_local,
        other_buttons = {{{ text = _("Later"), callback = context.dismiss }}},
    }
    -- ConfirmBox's default Back and outside-tap handler invokes its left
    -- button. Here that button explicitly accepts the local position.
    function dialog:onClose()
        UIManager:close(self)
        return true
    end
    local closed=dialog.onCloseWidget
    function dialog:onCloseWidget(...)
        context.dismiss()
        return closed(self,...)
    end
    UIManager:show(dialog)
    return function()
        if UIManager:isWidgetShown(dialog) then UIManager:close(dialog) end
    end
end

function ProgressSyncDialog.notify(code, data)
    data = data or {}
    if code == 'reconnect_source_unavailable' then
        UIManager:show(InfoMessage:new{
            text = _("Your offline position is kept. Open a page with original text to resume comparing progress."),
            timeout = 4,
        })
        return
    end
    local text
    if code == "upload_success" then
        text = T(_("Progress uploaded to WeRead: %1%"),
            percent(data.position))
    elseif code == "upload_initial_save_failed" then
        text=_("WeRead confirmed the position, but it could not be saved locally. The pending sync record is kept. Check storage, then sync again to review the cloud position.")
    elseif code == "upload_local_save_failed" then
        text=data.acknowledged and _("WeRead confirmed the upload, but the local result could not be saved. The confirmed record is kept. Check storage, then sync again to review it.")
            or _("The cloud position matches, but the local result could not be saved. Check storage, then sync again.")
    elseif code == "local_checkpoint_failed" then
        text = _("Could not save the local reading progress. Check the device storage before syncing again.")
    elseif code == "upload_unconfirmed" then
        text = _("The cloud position could not be confirmed.\nYour local position is kept. This upload will not be sent again automatically. Please sync again later to compare positions.")
    elseif code == "upload_failed" then
        if data.error=='source_book_sync_unsupported' then
            text=_("Cloud progress sync is not supported for this book yet. Your local reading position is kept.")
        elseif data.error=='source_authentication_unavailable' then
            text=_("Could not restore login for checking this position. Your local position is kept. Please check login and sync again.")
        elseif data.error=='source_remote_changed' then
            text=_("The cloud position changed while preparing this upload. Your local position is kept. Sync again to compare positions.")
        elseif data.error=='source_initial_time_unverified' then
            text=_("WeRead has recorded reading, audio or recorded time but has no chapter position for this book. First-time sync is not available for this state yet. Your local position is kept; nothing was uploaded.")
        elseif data.error=='source_native_authentication_unavailable' then
            text=_("E-ink authorization is unavailable for syncing this position. Your local position is kept. Check E-ink login in account settings, then sync again.")
        elseif data.error=='source_format_unsupported' then
            text=_("Cloud position sync is not available for this file format yet. Your local position is kept.")
        elseif data.error=='source_no_visible_text' then
            text=_("This page has no text position to check.")
        elseif data.error=='source_data_unavailable' then
            text=_("This file has no original position data. Download the chapter again to check its position.")
        elseif type(data.error)=='string' and data.error:match('^source_') then
            text=_("The original reading position is not ready to sync. Your local position is kept. Please try again shortly.")
        else text = T(_("Progress upload failed:\n%1"), tostring(data.error or "")) end
    elseif code == "already_synced" then
        text = _("KOReader and WeRead are already at the same position.")
    elseif code == "remote_applied" then
        text = T(_("Jumped to WeRead progress: %1%"),
            percent(data.position))
    elseif code == "local_kept" then
        text = _("Kept the current KOReader position.")
    elseif code == "pull_failed" then
        if data.error=='progress_temporary' then
            text=_("WeRead progress is temporarily unavailable. Your local position is kept. Try syncing again later.")
        elseif data.error=='progress_book_sync_unsupported' then
            text=_("Cloud progress sync is not supported for this book yet. Your local reading position is kept.")
        elseif data.error=='progress_authentication_unavailable' then
            text=_("Could not restore login for checking this position. Your local position is kept. Please check login and sync again.")
        elseif data.error=='progress_no_chapter' then
            text=_("WeRead has no chapter position for this book yet. Your local reading position is kept. First-time cloud sync is not available yet.")
        elseif data.error=='progress_source_incomplete' then
            text=_("A complete cloud chapter position could not be verified. Your local reading position is kept.")
        elseif data.error == "progress_book_mismatch" then
            text = _("WeRead returned a position that does not match this book.\nYour current position is kept. Please try syncing again later.")
        elseif data.error == "progress_invalid" or data.error == "progress_ambiguous"
            or data.error == "progress_rejected" or data.error == "progress_not_found" then
            text = _("WeRead's reading position could not be verified.\nYour current position is kept. Please try syncing again later.")
        else
            text = T(_("Could not fetch WeRead progress:\n%1"), tostring(data.error or ""))
        end
    elseif code == "jump_failed" then
        if data.error=='source_book_sync_unsupported' then
            text=_("Cloud progress sync is not supported for this book yet. Your local reading position is kept.")
        elseif data.error=='local_checkpoint_failed' then
            text=_("Could not save the local reading progress. Check the device storage before syncing again.")
        elseif data.error=='cloud_position_save_failed' then
            text=_("Cloud position opened, but sync state could not be saved. Check storage before syncing.")
        elseif data.error=='local_intent_changed' then
            text=_("Local progress changed. Sync again to compare positions.")
        elseif data.error=='cloud_intent_changed' then
            text=_("Cloud position opened, and newer local progress was kept. Sync again to compare positions.")
        else text = T(_("Could not jump to WeRead progress:\n%1"),
            tostring(data.error or "")) end
    elseif code == "local_unavailable" then
        if data.error=='partial_combined_book' then
            text=_("This combined file cannot be verified against the complete book. Progress sync is paused for this reading session; the previous position is kept.")
        elseif data.error=='combined_chapter_unweighted' then
            text=_("Could not match this page to a chapter with a word count. Refresh the chapter list before syncing. The previous pending sync is preserved.")
        elseif data.error=='retained_chapter' then
            text=_("This is a previous chapter copy. Its position is saved on this device. Open the current download from your bookshelf to sync.")
        elseif data.error=='source_preparation_timeout' or data.error=='source_position_unavailable' then
            text=_("Reading position is temporarily unavailable. Please try again shortly.")
        else
            text = T(_("Could not determine the current reading position:\n%1"),
                tostring(data.error or ""))
        end
    elseif code == "authentication_required" then
        text = _("Please scan the QR code to log in first.")
    elseif code == "offline" then
        text = _("No network connection. Please connect Wi-Fi and try again.")
    else
        return
    end
    UIManager:show(InfoMessage:new{ text = text })
end

return ProgressSyncDialog
