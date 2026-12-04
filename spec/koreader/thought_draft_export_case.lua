local C = {}
local lfs = require('libs/libkoreader-lfs')
local Notes = require('weread.lib.notes_export')

local function files(plugin)
    local directory = Notes.directory(plugin.settings)
    local paths = {}
    if lfs.attributes(directory, 'mode') == 'directory' then
        for name in lfs.dir(directory) do
            if name ~= '.' and name ~= '..' then
                assert(require('weread.lib.exported_notes_search').format(name) == 'txt', 'unpublished draft output')
                paths[#paths+1] = directory..'/'..name
            end
        end
    end
    return paths
end

function C.export(plugin, owner, tap, wait, text)
    local before = files(plugin)
    local ui = require('ui/uimanager')
    local source = owner.editor.dialog
    tap(owner, 'export_thought_draft')
    wait(function() return not plugin._cached_chapter_open end)
    assert(owner.editor.dialog == source)
    local notice = ui:getTopmostVisibleWidget()
    local paths = files(plugin)
    assert(#paths == #before + 1 and notice ~= source and notice.text,
        "export count "..#before.." -> "..#paths..", notice "..tostring(notice and notice.text))
    local found
    for _, path in ipairs(paths) do
        if notice.text:find(path, 1, true) then
            local file = assert(io.open(path, 'rb'))
            assert(file:read('*a') == text)
            assert(file:close())
            found = true
        end
    end
    assert(found, 'missing exact exported draft text')
    ui:close(notice)
    return paths
end

function C.check_cancellation_and_revision(plugin, owner, tap, wait, journal, draft)
    local files_before = files(plugin)
    local output = require('weread.lib.notes_export_file')
    local sync = output.sync
    output.sync = function(file)
        require('socket').sleep(1)
        return sync(file)
    end
    tap(owner, 'export_thought_draft')
    wait(function() return plugin.busy_message end)
    plugin.busy_message:onTapClose()
    assert(not plugin._cached_chapter_open and #files(plugin) == #files_before)
    tap(owner, 'export_thought_draft')
    local changed = assert(journal:save_draft(draft.book_id, draft.operation, draft.reference_id,
        draft.base_hash, draft.content, draft.token))
    assert(changed.token ~= draft.token)
    wait(function() return not plugin._cached_chapter_open end)
    output.sync = sync
    local ui = require('ui/uimanager')
    local notice = ui:getTopmostVisibleWidget()
    assert(notice.text == require('weread.lib.plugin_util').tr('This draft changed or is unavailable. Open local thought drafts again.'))
    assert(#files(plugin) == #files_before and journal:draft(draft.draft_key).token == changed.token)
    ui:close(notice)
end

function C.reopen(plugin, wait, text)
    local paths = files(plugin)
    assert(#paths == 2)
    local actions = {}
    local tr = require('weread.lib.plugin_util').tr
    plugin:addToMainMenu(actions)
    for _, action in ipairs(actions.weread.sub_item_table_func()) do
        if action.text == tr('Exported notes') then action.callback();break end
    end
    wait(function() return plugin._discovery_menu end)
    local menu = plugin._discovery_menu
    assert(menu.title == tr('Exported notes') and #menu.item_table == #paths)
    menu:onMenuSelect(menu.item_table[1])
    local Reader = require('apps/reader/readerui')
    wait(function() return Reader.instance and Reader.instance.document and not Reader.instance.postReaderReadyCallback end)
    local reader = Reader.instance
    assert(reader.document.file == paths[1] or reader.document.file == paths[2])
    local matches = reader.document:findAllText(text:match('^[^\n]+'), false, 0, 1, false, 0)
    assert(matches and matches[1] and matches[1].start, 'draft text missing in the rendered reader')
    reader:onClose(false)
end
return C
