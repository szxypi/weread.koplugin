-- weread/ui/end_of_book_dialog.lua — WeRead quick navigation dialog.
--
-- Pure presentation layer: given navigation options and callbacks, it builds a
-- ButtonDialog offering bookshelf / chapter-list / next-chapter navigation. It
-- is shown both at the end of a WeRead chapter and through KOReader's gesture
-- actions. It performs no network, settings, or book-store I/O; the controller
-- computes the options and supplies the callbacks.

local ButtonDialog = require("ui/widget/buttondialog")
local UIManager = require("ui/uimanager")
local I18n = require("weread.lib.i18n")

local function _(text)
    return I18n.tr(text)
end

local M = {}

-- Show the quick menu dialog. The title already carries the WeRead brand,
-- so the buttons use plain labels (书架 / 搜索 / 目录 / 下一章).
--   opts.show_chapter_nav : boolean — show the chapter list and adjacent chapter row
--   opts.is_mp_article : boolean — use the downloaded article chooser in this row
--   opts.show_previous_chapter : boolean — show the "previous chapter" button
--   opts.show_next_chapter : boolean — show the "next chapter" button
--   opts.enable_* : boolean — whether each context-dependent action is enabled
--   opts.annotations_visible : boolean — current annotation visibility state
--   callbacks             : { on_bookshelf, on_search, on_chapter_list, on_previous, on_next,
--                             on_search_current, on_book_details, on_shelf_status, on_read_stats, on_sync_progress,
--                             on_toggle_annotations, on_reader_progress, on_delayed_screenshot, on_close_book }
-- Returns the dialog widget instance.
function M.show(opts, callbacks)
    opts = opts or {}
    callbacks = callbacks or {}

    local dialog

    -- Close the dialog first, then defer the action so the UI has a chance to
    -- repaint before a potentially blocking navigation (scheduleIn(0.1) keeps
    -- the event loop cooperative — see CLAUDE.md).
    local function dismiss_then(action)
        UIManager:close(dialog)
        if action then
            UIManager:scheduleIn(0.1, action)
        end
    end

    local buttons = {}

    -- Row 1: chapter list / next chapter. These stay visible in the global quick
    -- menu; the controller reports when the current document lacks WeRead
    -- chapter context.
    if opts.show_chapter_nav then
        local nav_row = {
            {
                id = opts.is_mp_article and 'downloaded_articles' or 'chapter_list',
                text = opts.is_mp_article and _("Downloaded articles")
                    or opts.chapter_list_downloaded and _("Downloaded chapters") or _("Chapter list"),
                enabled = opts.enable_chapter_list ~= false,
                callback = function() dismiss_then(callbacks.on_chapter_list) end,
            },
        }
        if opts.show_previous_chapter then
            table.insert(nav_row, {
                id = 'previous_chapter',
                text = _("Previous chapter"),
                enabled = opts.enable_previous_chapter ~= false,
                callback = function() dismiss_then(callbacks.on_previous) end,
            })
        end
        if opts.show_next_chapter then
            table.insert(nav_row, {
                id = 'next_chapter',
                text = _("Next chapter"),
                enabled = opts.enable_next_chapter ~= false,
                callback = function() dismiss_then(callbacks.on_next) end,
            })
        end
        table.insert(buttons, nav_row)
        if opts.is_mp_article and callbacks.on_adjacent_article then
            local function move_article(direction)
                if UIManager:getTopmostVisibleWidget() == dialog then
                    dismiss_then(function() callbacks.on_adjacent_article(direction) end)
                end
            end
            table.insert(buttons, {
                {id='previous_saved_article',text=_('Previous downloaded article'),callback=function() move_article(-1) end},
                {id='next_saved_article',text=_('Next downloaded article'),callback=function() move_article(1) end},
            })
        end
    end

    -- Row 2: information and actions for the current book, plus reading statistics.
    local book_actions = {{
        text = _("Book details"),
        enabled = opts.enable_book_details ~= false,
        callback = function() dismiss_then(callbacks.on_book_details) end,
    }}
    if callbacks.on_shelf_status then
        book_actions[#book_actions + 1] = { id = 'shelf_status', text = _("Shelf status"),
            callback = function() dismiss_then(callbacks.on_shelf_status) end }
    end
    book_actions[#book_actions + 1] = { text = _("Reading statistics"),
        callback = function() dismiss_then(callbacks.on_read_stats) end }
    table.insert(buttons, book_actions)

    -- Row 3: bookshelf / bookstore search
    table.insert(buttons, {
        {
            text = _("Bookshelf"),
            callback = function() dismiss_then(callbacks.on_bookshelf) end,
        },
        {
            text = _("Search bookstore"),
            callback = function() dismiss_then(callbacks.on_search) end,
        },
    })

    -- KOReader searches the open document, which may be a single chapter.
    table.insert(buttons, {
        {
            text = _("Search current file"),
            enabled = opts.enable_search_current == true,
            callback = function() dismiss_then(callbacks.on_search_current) end,
        },
        {
            id = 'search_book',
            text = _("Search entire book"),
            enabled = opts.enable_search_book == true,
            callback = function() dismiss_then(callbacks.on_search_book) end,
        },
    })

    local downloaded_row={{
        id = 'search_cached',
        text = _("Search downloaded chapters"),
        enabled = opts.enable_search_cached == true,
        callback = function() dismiss_then(callbacks.on_search_cached) end,
    }}
    if callbacks.on_saved_chapters then
        table.insert(downloaded_row, {
            id = 'saved_chapters',
            text = _("Saved chapters"),
            callback = function() dismiss_then(callbacks.on_saved_chapters) end,
        })
    end
    table.insert(buttons, downloaded_row)
    if callbacks.on_download_chapters then
        table.insert(buttons, {{id='download_chapters',text=_('Download E-Ink chapters'),
            callback=function() dismiss_then(callbacks.on_download_chapters) end}})
    end

    if callbacks.on_native_position_check or callbacks.on_native_offline_reminder then
        local row={}
        if callbacks.on_native_position_check then row[#row+1]={id='native_position_check',text=_('Check native reading position'),
            callback=function() dismiss_then(callbacks.on_native_position_check) end} end
        if callbacks.on_native_offline_reminder then row[#row+1]={id='native_offline_reminder',text=_('Offline position'),
            callback=function() dismiss_then(callbacks.on_native_offline_reminder) end} end
        table.insert(buttons,row)
    end
    if callbacks.on_native_cloud_position then
        table.insert(buttons, {{id='native_cloud_position',text=_('Open cloud reading position'),
            callback=function() dismiss_then(callbacks.on_native_cloud_position) end}})
    end
    if callbacks.on_native_refresh_images then
        table.insert(buttons, {{id='native_refresh_images',text=_('Retry missing chapter images'),
            callback=function() dismiss_then(callbacks.on_native_refresh_images) end}})
    end
    if callbacks.on_native_upload_position or callbacks.on_native_bookmark then
        local row={}
        if callbacks.on_native_upload_position then row[#row+1]={id='native_upload_position',text=_('Sync this page to cloud'),
            callback=function() dismiss_then(callbacks.on_native_upload_position) end} end
        if callbacks.on_native_bookmark then row[#row+1]={id='native_save_bookmark',text=_('Save cloud bookmark'),
            callback=function() dismiss_then(callbacks.on_native_bookmark) end} end
        table.insert(buttons,row)
    end

    if opts.show_claim_location then
        table.insert(buttons, {{
            text = _("Save this page locally for this account"),
            callback = function() dismiss_then(callbacks.on_claim_location) end,
        }})
    end

    if callbacks.on_reader_progress or callbacks.on_reader_typography or callbacks.on_local_marks then
        local row={}
        if callbacks.on_reader_progress then row[#row+1]={id='reader_progress',text=_('Reading progress'),
            callback=function() dismiss_then(callbacks.on_reader_progress) end} end
        if callbacks.on_reader_typography then row[#row+1]={id='reader_typography',text=_('Reading settings'),
            callback=function() dismiss_then(callbacks.on_reader_typography) end} end
        if callbacks.on_local_marks then row[#row+1]={id='local_marks',text=_('Local bookmarks and notes'),
            callback=function() dismiss_then(callbacks.on_local_marks) end} end
        table.insert(buttons,row)
    end

    if callbacks.device_read_later then
        table.insert(buttons, {{id='device_read_later', text=callbacks.device_read_later.text,
            callback=function() dismiss_then(callbacks.device_read_later.callback) end}})
    end

    if callbacks.on_delayed_screenshot or callbacks.on_reader_display then
        local row={}
        if callbacks.on_reader_display then row[#row+1]={id='reader_display',text=_('Page display'),
            callback=function() dismiss_then(callbacks.on_reader_display) end} end
        if callbacks.on_delayed_screenshot then row[#row+1]={id='delayed_screenshot',text=_('Delayed screenshot'),
            callback=function() dismiss_then(callbacks.on_delayed_screenshot) end} end
        table.insert(buttons,row)
    end

    -- Penultimate row: progress sync and the shared annotation visibility
    -- toggle. Keep both visible; unsupported context is represented by a
    -- disabled sync button instead of a no-op/error after tapping.
    if opts.show_sync_row~=false then table.insert(buttons, {
        {
            text = _("Sync progress now"),
            enabled = opts.enable_sync_progress ~= false,
            callback = function() dismiss_then(callbacks.on_sync_progress) end,
        },
        {
            text = opts.annotations_visible == false
                and _("Show underlines, thoughts and bookmarks")
                or _("Hide underlines, thoughts and bookmarks"),
            callback = function() dismiss_then(callbacks.on_toggle_annotations) end,
        },
    }) end

    -- Final row: cancel / close book
    table.insert(buttons, {
        {
            text = _("Cancel"),
            callback = function() UIManager:close(dialog) end,
        },
        {
            id = 'close_book',
            text = _(opts.close_to_home and "Close book and return home" or "Close book"),
            callback = function() dismiss_then(callbacks.on_close_book) end,
        },
    })

    dialog = ButtonDialog:new{
        title = _("WeRead · Quick menu"),
        buttons = buttons,
    }

    UIManager:show(dialog)
    return dialog
end

return M
