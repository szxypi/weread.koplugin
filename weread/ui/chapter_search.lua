-- Search the catalog already on screen without reloading or changing its rows.
local Search = require("weread.lib.shelf_search")
local Catalog = require("weread.lib.chapter_catalog")
local Query = require("weread.lib.search_query")
local Popup = require("weread.ui.shelf_popup")
local Util = require("weread.lib.plugin_util")
local _, T = Util.tr, Util.T

local M = {}
local SEARCH_CPU_SLICE, CLOCK_CHECK_ROWS = .006, 64

local function matches_title(title, needle, terms, normalize)
    local position, folded = Search.find(title, needle, normalize)
    if position then return true end
    if not folded or #terms < 2 then return false end
    for _, term in ipairs(terms) do
        if not folded:find(term, 1, true) then return false end
    end
    return true
end

function M.title_filter(rows, empty_title, match_chapter_id)
    local normalize
    return function(query, incremental)
        local needle = Search.prepare(query)
        if not needle then return end
        -- The cache belongs to this catalog and is allocated on its first search.
        normalize = normalize or Search.cached_fold(Catalog.MAX_CHAPTERS, 1024 * 1024)
        local terms = Search.terms(needle)
        local matches, counts, next_index = {}, {}, 1
        local total = #rows
        local function scan(deadline)
            while next_index <= total do
                local last = deadline and math.min(next_index + CLOCK_CHECK_ROWS - 1, total) or total
                for index = next_index, last do
                    local row = rows[index]
                    local title = row.title == "" and empty_title or row.title
                    local id = match_chapter_id and (row.chapterUid or row.chapter_uid)
                    if type(id)=='string' and type(title)=='string' and id:lower()==needle
                        or matches_title(title, needle, terms, normalize) then
                        matches[#matches + 1] = index
                        counts[title] = (counts[title] or 0) + 1
                    end
                end
                next_index = last + 1
                if next_index <= total and deadline and os.clock() >= deadline then return end
            end
            return matches, counts
        end
        if incremental then return scan end
        return scan()
    end
end

function M.cancel(host, view)
    local job = host._chapter_title_search
    if not job or view and job.view ~= view then return end
    host._chapter_title_search = nil
    local UI = require('ui/uimanager')
    UI:unschedule(job.step)
    UI:unschedule(job.notice)
    if job.redraw and job.view._shelf_redraw == job.redraw then job.view._shelf_redraw = nil end
    if job.busy and host.busy_message == job.busy then host:closeBusy() end
end

function M.submit(host, view, query, current, filter, apply, progress_text)
    if host._weread_suspended or not current() then return end
    M.cancel(host)
    local scan = filter(query, true)
    if not scan then apply(query); return end
    local matches, counts = scan(os.clock() + SEARCH_CPU_SLICE)
    if matches then apply(query, matches, counts); return end

    local UI = require('ui/uimanager')
    local job = {view = view}
    host._chapter_title_search = job
    local function live()
        return host._chapter_title_search == job and current() and not host._weread_suspended
    end
    job.step = function()
        if host._chapter_title_search ~= job then return end
        if not live() then M.cancel(host, view); return end
        matches, counts = scan(os.clock() + SEARCH_CPU_SLICE)
        if not matches then
            -- A future tick gives KOReader a chance to process input and paint.
            UI:scheduleIn(.002, job.step)
            return
        end
        UI:unschedule(job.notice)
        if job.busy and host.busy_message == job.busy then host:closeBusy(); job.busy = nil end
        job.redraw = function()
            if host._chapter_title_search ~= job then return end
            local valid = live()
            M.cancel(host, view)
            if valid then apply(query, matches, counts) end
        end
        Popup.redraw(view, job.redraw)
    end
    job.notice = function()
        if not live() or host.busy_message or view._shelf_popup then return end
        host:showBusy(progress_text or _("Finding chapters…\nTap or press a key to cancel."), function()
            if host._chapter_title_search == job then M.cancel(host, view) end
        end)
        job.busy = host.busy_message
    end
    UI:scheduleIn(.35, job.notice)
    UI:scheduleIn(.002, job.step)
end

function M.label(title, index, counts, label)
    label = label or title
    if index and counts and counts[title] > 1 then
        return T("%1. %2", index, label)
    end
    return label
end

function M.mark_unavailable(menu, entry)
    entry.select_enabled = false
    entry.mandatory = _('Unavailable offline')
    local focus = menu:getFocusItem()
    menu.itemnumber = focus and focus.idx
    menu:updateItems(1, true)
end

function M.focus_entry(menu, index)
    menu.itemnumber = index
    menu:onGotoPage(menu:getPageNumber(index))
    menu.itemnumber = nil
end

function M.prompt(host, view, query, current, filter, apply, total, jump)
    if not current() then return end
    local dialog
    local function submit(value)
        if not current() or not Popup.current(view, dialog) then return end
        local next_query = Query.trim(value)
        if #next_query > 1024 then host:showInfo(_("Search text is too long.")); return end
        Popup.close(view)
        if next_query ~= query then M.submit(host, view, next_query, current, filter, apply)
        else M.cancel(host, view) end
    end
    local buttons = {{
        { text = _("Clear"), callback = function() submit("") end },
        { text = _("Search"), is_enter_default = true, callback = function() submit(dialog:getInputText()) end },
        { text = _("Cancel"), id = "close", callback = function()
            if Popup.current(view, dialog) then Popup.close(view) end
        end },
    }}
    if jump and total > 0 then
        buttons[2] = {{ text = T(_("Go to list entry (1–%1)"), total), callback = function()
            if host._weread_suspended or not current() or not Popup.current(view, dialog) then return end
            local value = Query.trim(dialog:getInputText())
            local digits = #value <= 1024 and Search.prepare(value)
            local index = digits and digits:match("^%d+$") and tonumber(digits)
            if not index or index < 1 or index > total then
                host:showInfo(T(_("Enter a list number from 1 to %1."), total))
                return
            end
            M.cancel(host, view)
            Popup.close(view)
            if current() then jump(index) end
        end }}
    end
    dialog = require("ui/widget/inputdialog"):new{
        title = _("Find chapter"), input = query, input_type = "text", buttons = buttons,
    }
    Popup.show(view, dialog, function(widget) host:showInputDialog(widget) end)
end

return M
