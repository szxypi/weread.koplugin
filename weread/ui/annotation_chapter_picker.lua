-- Paginated native widgets: at most one screen of catalog rows is allocated.
local BB = require("ffi/blitbuffer")
local Button = require("ui/widget/button")
local CenterContainer = require("ui/widget/container/centercontainer")
local LeftContainer = require("ui/widget/container/leftcontainer")
local Device = require("device")
local Font = require("ui/font")
local FocusManager = require("ui/widget/focusmanager")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local LineWidget = require("ui/widget/linewidget")
local TextWidget = require("ui/widget/textwidget")
local TitleBar = require("ui/widget/titlebar")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local FocusNav = require("weread.ui.focus_nav")
local PluginUtil = require("weread.lib.plugin_util")
local _ = PluginUtil.tr
local T = PluginUtil.T
local Screen = Device.screen
local Picker = FocusManager:extend{ page = 1 }

function Picker:current()
    return not self._closed and not (self.host and self.host._weread_suspended)
        and (not self.is_current or self.is_current())
end

function Picker:catalogRows()
    return self.choices or self.model:visible()
end

function Picker:clearFilter()
    local position = self.unfiltered_position
    self.search_query, self.matches, self.title_counts, self.unfiltered_position = "", nil, nil, nil
    self.page = position.page
    self:rebuild(nil, position.column, position.row)
end

function Picker:onFindChapter()
    if not self.host or not self:current() or self._shelf_popup then return true end
    local Search = require("weread.ui.chapter_search")
    local rows = self:catalogRows()
    self.title_filter = self.title_filter or Search.title_filter(rows)
    local position = { page = self.page, column = self.selected.x, row = self.selected.y }
    Search.prompt(self.host, self, self.search_query, function()
        return self:current() and self:catalogRows() == rows
    end, self.title_filter, function(query, matches, counts)
        if query == "" then self:clearFilter(); return end
        if self.search_query == "" then self.unfiltered_position = position end
        self.search_query, self.matches, self.title_counts, self.page = query, matches, counts, 1
        self:rebuild()
    end)
    return true
end

function Picker:button(text, width, callback, options)
    local generation = self.page_generation
    local args = { text = text, width = width,
        -- Rebuilding or closing frees this button. Let native press feedback finish first.
        callback = callback and function()
            UIManager:nextTick(function()
                if self:current() and not self._shelf_popup and generation == self.page_generation then callback() end
            end)
        end,
        height = self.row_height, bordersize = 0, padding = 0, margin = 0, radius = 0,
        text_font_size = 20, text_font_bold = false,
        avoid_text_truncation = false, show_parent = self }
    for key, value in pairs(options or {}) do args[key] = value end
    return Button:new(args)
end

function Picker:line()
    return LineWidget:new{
        dimen = Geom:new{ w = self.width, h = self.line_height }, background = BB.COLOR_LIGHT_GRAY,
    }
end

function Picker:actionBar()
    local border = self.choices and 0 or self.line_height
    local padding = Screen:scaleBySize(10)
    local label = self.choices and _("Remove this chapter match")
        or T(_("Get thoughts (%1 chapters)"), self.model.count)
    self.action_button = self:button(label, self.width - 2 * padding, function()
        if self.choices then
            if self.on_remove then self.on_remove() end
        else
            local chapters = self.model:selection()
            if #chapters == 0 then return end
            self:onClose()
            self.on_select(chapters)
        end
    end, {
        enabled = self.choices and self.on_remove ~= nil or not self.choices and not self.range_mode and self.model.count > 0,
        height = Screen:scaleBySize(self.choices and 40 or 64) - 2 * border,
        bordersize = border, text_font_size = self.choices and 16 or 22,
        text_font_bold = not self.choices,
    })
    local action=FrameContainer:new{
        padding = padding, margin = 0, bordersize = 0, self.action_button,
    }
    if self.choices then return action end
    local available=self.width-2*padding
    local first=math.floor(available*0.43)
    local second=math.floor(available*0.29)
    self.quick_add=self:button(_("Add current and next 9 chapters"),first,function()
        self.model:addCurrentWindow();self:rebuild('quick',1)
    end,{enabled=not self.range_mode and self.model.current_index~=nil and self.model.current~=nil,
        height=Screen:scaleBySize(44),text_font_size=16})
    local can_range = self.range_mode or (not self.matches or #self.matches > 0) and next(self.model.by_uid) ~= nil
    self.quick_range=self:button(self.range_mode and _("Cancel range") or _("Select range"),second,function()
        if not can_range then return end
        self.range_mode=not self.range_mode;self.range_start=nil;self:rebuild('quick',2)
    end,{enabled=can_range,
        height=Screen:scaleBySize(44),text_font_size=16})
    self.quick_clear=self:button(_("Clear chapter selection"),available-first-second,function()
        self.model:clear()
        if self.model.current_index then self:rebuild('quick',1) else self:rebuild() end
    end,{enabled=not self.range_mode and self.model.count>0,height=Screen:scaleBySize(44),text_font_size=16})
    return VerticalGroup:new{align='center',
        HorizontalGroup:new{self.quick_add,self.quick_range,self.quick_clear},action}
end

function Picker:init()
    self.search_query, self.page_generation = "", 0
    self.width, self.height = Screen:getWidth(), Screen:getHeight()
    self.row_height, self.line_height = Screen:scaleBySize(88), math.max(1, Screen:scaleBySize(1))
    self.page_bar_height = Screen:scaleBySize(54)
    self.dimen = Geom:new{ x = 0, y = 0, w = self.width, h = self.height }
    self.covers_fullscreen = true
    self.title_bar = TitleBar:new{
        width = self.width, title = self.choices and _("Choose WeRead chapter") or _("Choose chapters to match"),
        subtitle = self.book_title, title_face = Font:getFace("tfont", 24),
        with_bottom_line = true, show_parent = self,
        left_icon = self.host and "appbar.search" or nil,
        left_icon_tap_callback = function() self:onFindChapter() end,
        close_callback = function() self:onClose() end,
    }
    local hint_width=self.width-2*Screen:scaleBySize(10)
    self.default_hint = self.choices and _("Choose a match for local chapter")
        or _("Select chapters. Fetching again replaces their saved thoughts.")
    self.hint_text = TextWidget:new{ text = self.default_hint,
        face = Font:getFace("cfont", 14), fgcolor = BB.COLOR_DARK_GRAY, max_width = hint_width }
    local hint = self.choices and VerticalGroup:new{ align = "left",
        self.hint_text,
        VerticalSpan:new{ width = Screen:scaleBySize(5) },
        TextWidget:new{ text = self.local_title, face = Font:getFace("cfont", 20), bold = true,
            max_width = hint_width },
    } or self.hint_text
    self.hint = FrameContainer:new{
        padding = Screen:scaleBySize(10), margin = 0, bordersize = 0,
        background = self.choices and BB.COLOR_GRAY_E or BB.COLOR_WHITE,
        LeftContainer:new{ dimen = Geom:new{
            w = hint_width, h = hint:getSize().h }, hint },
    }
    self.actions = self:actionBar()
    local available = self.height - self.title_bar:getHeight() - self.hint:getSize().h
        - self.page_bar_height - self.line_height - self.actions:getSize().h
    self.per_page = math.max(1, math.floor(available / (self.row_height + self.line_height)))
    self.list_height = available
    for index, node in ipairs(self:catalogRows()) do
        if self.choices and node.current or not self.choices and node == self.model.current then
            self.page = math.ceil(index / self.per_page); break
        end
    end
    if Device:hasKeys() then
        self.key_events.Close = { { Device.input.group.Back } }
        self.key_events.NextPage = { { Device.input.group.PgFwd } }
        self.key_events.PrevPage = { { Device.input.group.PgBack } }
        if self.host then self.key_events.FindChapter = { { "Menu" } } end
    end
    self.ges_events.Swipe = { GestureRange:new{ ges = "swipe", range = self.dimen } }
    self:rebuild()
end

function Picker:edit(node)
    if self.range_mode or not self.on_edit or not node.xpointer then return end
    local previous = self.model
    self.on_edit(node, function(model)
        if not self:current() or self.model ~= previous then return end
        local selected = {}
        for _, old in ipairs(previous.nodes) do
            if old.selected then selected[old.toc_index or old.index] = true end
        end
        for _, new in ipairs(model.nodes) do
            if selected[new.toc_index or new.index] then model:toggle(new) end
        end
        self.model = model
        self.title_filter = nil
        -- A changed chapter mapping normally retains the local table of
        -- contents. Keep the filtered indices only while their titles and
        -- order still describe the rebuilt list.
        if self.matches then
            local before, after = previous:visible(), model:visible()
            if #before ~= #after then self:clearFilter(); return end
            for index, row in ipairs(before) do
                if row.title ~= after[index].title then self:clearFilter(); return end
            end
        end
        self:rebuild(model.nodes[node.index], 3)
    end)
end

function Picker:choiceRow(item, title_text)
    local side, status_width = Screen:scaleBySize(14), Screen:scaleBySize(108)
    local text_width = self.width - 2 * side - status_width
    local half = math.floor(self.row_height / 2)
    local row = self:button("", self.width, item.select_enabled and item.callback, { enabled = item.select_enabled })
    local title = TextWidget:new{ text = title_text, face = Font:getFace("cfont", 20),
        bold = item.current, max_width = text_width,
        fgcolor = item.select_enabled and BB.COLOR_BLACK or BB.COLOR_DARK_GRAY }
    local detail = TextWidget:new{ text = item.detail, face = Font:getFace("cfont", 14),
        max_width = text_width, fgcolor = BB.COLOR_DARK_GRAY }
    row.label_widget:free()
    row.label_widget = HorizontalGroup:new{
        HorizontalSpan:new{ width = side },
        VerticalGroup:new{ align = "left",
            LeftContainer:new{ dimen = Geom:new{ w = text_width, h = half }, title },
            LeftContainer:new{ dimen = Geom:new{ w = text_width, h = self.row_height - half }, detail },
        },
        CenterContainer:new{ dimen = Geom:new{ w = status_width, h = self.row_height },
            TextWidget:new{ text = item.status, face = Font:getFace("cfont", 13), bold = item.current,
                max_width = status_width, fgcolor = item.current and BB.COLOR_BLACK or BB.COLOR_DARK_GRAY } },
        HorizontalSpan:new{ width = side },
    }
    row.label_container[1] = row.label_widget
    return row, { row }
end

function Picker:chapterRow(node, title_text)
    local side, status_width = Screen:scaleBySize(44), Screen:scaleBySize(92)
    local half = math.floor(self.row_height / 2)
    local indent = math.min(node.depth, 5) * Screen:scaleBySize(14)
    local selectable = node.selectable
    local toggle = function()
        if not selectable then return end
        if self.range_mode then
            local index = self.model:chapterIndex(node)
            if not index then return end
            if not self.range_start then self.range_start = index
            else
                self.model:addRange(self.range_start, index)
                self.range_mode, self.range_start = false, nil
            end
        else self.model:toggle(node) end
        self:rebuild(node, 2)
    end
    local content_width = self.width - side - indent - status_width
    local title = self:button(title_text, content_width, toggle, {
        height = half, align = "left", text_font_bold = node.branch or node == self.model.current,
        enabled = selectable })
    local remote = self:button(node.chapter and T(_("Linked WeRead chapter: %1"), node.chapter.title or "")
        or _("No matching chapter selected"), content_width, toggle, {
        height = self.row_height - half, align = "left", text_font_size = 14,
        enabled = selectable })
    remote.label_widget.fgcolor = BB.COLOR_DARK_GRAY
    local check = self:button(node.selected and "✓" or "□", side, toggle,
        { text_font_size = 24, enabled = selectable })
    local matched = node.state == "matched"
    local status = self.range_mode and self.range_start and self.range_start == self.model:chapterIndex(node) and _("Range start")
        or node.state == "ready_to_fetch" and _("Ready to fetch")
        or node.state == "ready_to_match" and _("Ready to match")
        or matched and "✓ " .. _("Matched") or _("Unlinked")
    local border = node.chapter and not matched and self.line_height or 0
    local padding = Screen:scaleBySize(3)
    local label = CenterContainer:new{ dimen = Geom:new{ w = status_width, h = half },
        FrameContainer:new{ bordersize = border, color = BB.COLOR_GRAY, margin = 0, padding = padding,
            background = matched and BB.COLOR_BLACK or BB.COLOR_WHITE,
            TextWidget:new{ text = status, face = Font:getFace("cfont", 13), bold = matched,
                max_width = status_width - 2 * (padding + border),
                fgcolor = matched and BB.COLOR_WHITE or BB.COLOR_DARK_GRAY } } }
    local edit = self:button(node.chapter and _("Change match") or _("Select match"), status_width,
        function() self:edit(node) end, { height = self.row_height - half, text_font_size = 16,
            enabled = not self.range_mode and self.on_edit ~= nil and node.xpointer ~= nil })
    return HorizontalGroup:new{ align = "center", check, HorizontalSpan:new{ width = indent },
        VerticalGroup:new{ align = "left", title, remote },
        VerticalGroup:new{ align = "center", label, edit } }, { check, title, edit }
end

function Picker:rebuild(focus_node, focus_column, focus_row)
    -- The title and hint are reused; free all previous page widgets before
    -- allocating new ones. No hidden chapter owns a font/gesture/widget tree.
    if self.body then
        self.body:free()
        self.page_generation = self.page_generation + 1
        self.actions = self:actionBar()
    end
    local hint = self.default_hint
    if self.range_mode then
        hint = _("Choose the start chapter for the range.")
        if self.range_start then
            hint = self.matches and _("Choose the end. The range includes chapters hidden by the filter.")
                or _("Choose the end chapter; catalog order is used.")
        end
    elseif self.matches then
        hint = T(_("Chapter filter: %1"), self.search_query)
    end
    self.hint_text:setText(hint)
    local rows = self:catalogRows()
    local total = #(self.matches or rows)
    self.pages = math.max(1, math.ceil(total / self.per_page))
    self.page = math.max(1, math.min(self.page, self.pages))
    local list, focus_rows = VerticalGroup:new{ align = "left" }, {}
    local focus_y = 1
    local search_label = self.title_counts and require("weread.ui.chapter_search").label
    for index = (self.page - 1) * self.per_page + 1, math.min(total, self.page * self.per_page) do
        local source_index = self.matches and self.matches[index] or index
        local node = rows[source_index]
        local title = self.choices and node.text or node.title
        if search_label then title = search_label(node.title, source_index, self.title_counts, title) end
        local row, focus
        if self.choices then row, focus = self:choiceRow(node, title)
        else row, focus = self:chapterRow(node, title) end
        list[#list + 1], list[#list + 2] = row, self:line()
        focus_rows[#focus_rows + 1] = focus
        if node == focus_node or not focus_node and self.choices and node.current then focus_y = #focus_rows end
    end
    if self.matches and total == 0 then
        list[1] = CenterContainer:new{ dimen = Geom:new{ w = self.width, h = self.row_height },
            TextWidget:new{ text = _("No matching chapters."), max_width = self.width,
                face = Font:getFace("cfont", 20), fgcolor = BB.COLOR_DARK_GRAY } }
    end
    list[#list + 1] = VerticalSpan:new{ width = math.max(0, self.list_height - list:getSize().h) }
    -- getSize() caches offsets for the rows above. The appended spacer needs
    -- its own offset before the first paint (and after every page rebuild).
    list:resetLayout()
    local third = math.floor(self.width / 3)
    local previous = self:button(_("Previous"), third, function() self:onPrevPage() end,
        { enabled = self.page > 1, height = self.page_bar_height, text_font_size = 22, text_font_bold = true })
    local counter = self:button(T(_("%1/%2 pages"), tostring(self.page), tostring(self.pages)), third, nil,
        { enabled = false, height = self.page_bar_height, text_font_size = 18 })
    local next_page = self:button(_("Next"), self.width - third * 2, function() self:onNextPage() end,
        { enabled = self.page < self.pages, height = self.page_bar_height, text_font_size = 22, text_font_bold = true })
    if not self.choices then
        focus_rows[#focus_rows + 1] = { self.quick_add,self.quick_range,self.quick_clear }
        if focus_node=='quick' then focus_y=#focus_rows end
    end
    focus_rows[#focus_rows + 1] = { self.action_button }
    focus_rows[#focus_rows + 1] = { previous, counter, next_page }
    self.layout = focus_rows
    self.body = VerticalGroup:new{ align = "left", list, self.actions, self:line(),
        HorizontalGroup:new{ previous, counter, next_page } }
    self[1] = FrameContainer:new{
        background = BB.COLOR_WHITE, bordersize = 0, padding = 0, margin = 0,
        VerticalGroup:new{ align = "left", self.title_bar, self.hint, self.body },
    }
    local column = focus_column or (self.choices and 1 or 2)
    focus_y = math.min(focus_row or focus_y, #focus_rows)
    FocusNav.initialFocus(self, math.min(column, #focus_rows[focus_y]), focus_y)
    UIManager:setDirty(self, "ui")
end

function Picker:onNextPage()
    if self:current() and not self._shelf_popup and self.page < self.pages then
        self.page = self.page + 1; self:rebuild()
    end
    return true
end

function Picker:onPrevPage()
    if self:current() and not self._shelf_popup and self.page > 1 then
        self.page = self.page - 1; self:rebuild()
    end
    return true
end

function Picker:onSwipe(_, ges)
    if ges.direction == "west" then return self:onNextPage() end
    if ges.direction == "east" then return self:onPrevPage() end
    return true
end

function Picker:onShow()
    UIManager:setDirty(self, "ui")
    return true
end

function Picker:onClose()
    UIManager:close(self)
    return true
end

function Picker:onCloseWidget()
    self._closed, self._shelf_closed = true, true
    if self.host then
        local Search = package.loaded["weread.ui.chapter_search"]
        if Search then Search.cancel(self.host, self) end
        local Popup = package.loaded["weread.ui.shelf_popup"]
        if Popup then Popup.close(self) end
    end
    UIManager:setDirty(nil, "ui")
end

local M = {}
function M.show(options)
    local picker = Picker:new(options)
    UIManager:show(picker)
    return picker
end
return M
