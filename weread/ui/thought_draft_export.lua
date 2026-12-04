-- Write a user-selected local draft verbatim. Source references, account and editing state stay in the journal.
local Notes = require('weread.lib.notes_export')
local Files = require('weread.lib.notes_export_file')
local Search = require('weread.lib.exported_notes_search')
local Open = require('weread.ui.cached_chapter_open')
local _ = require('weread.lib.plugin_util').tr
local T = require('ffi/util').template
local M = {}

function M.start(ctx, content, editor_current, revision_current)
    local host = ctx.host
    if host._weread_suspended or host.busy_message or host._cached_chapter_open or not editor_current() then return end
    if not require('weread.lib.thought_edit_contract').valid_content(content) then
        host:showInfo(_('Thought draft text is empty or invalid.'))
        return
    end
    local settings, db = host.settings, host.library_db
    local directory = Notes.directory(settings)
    local title = _('Local thought draft')
    local lfs = require('libs/libkoreader-lfs')
    local function failed()
        host:showInfo(_('Could not export local notes. Check storage and try again.'))
    end
    if not directory then return failed() end
    local function stamp() return Search.directory_stamp(lfs, directory) end
    local identity, missing = stamp()
    if not identity and missing then
        require('util').makePath(directory)
        identity = stamp()
    end
    if not identity then return failed() end
    local made, output = pcall(Files.create, directory, title, 'txt_part')
    if not made or not output then return failed() end
    local function current()
        return not host._weread_suspended and host.settings == settings and host.library_db == db and editor_current()
            and Notes.directory(settings) == directory and stamp() == identity
    end
    return Open.start(host, ctx, current, function()
        if not revision_current() then return {changed=true} end
        return {ok=output:write(content) and output:sync()}
    end, function(result)
        if result and result.changed or not revision_current() then
            host:showInfo(_('This draft changed or is unavailable. Open local thought drafts again.'))
        elseif result and result.ok and output:publish(directory, title, 'txt', #content) then
            local path = output.path
            output = nil
            host:showInfo(T(_('Draft text exported to:\n%1'), path))
        else failed() end
    end, {max_bytes=65536, message=_('Exporting local notes…\nTap or press a key to cancel.'), cleanup=function()
        if output then output:abort() end
    end})
end

return M
