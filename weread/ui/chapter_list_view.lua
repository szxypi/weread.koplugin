-- Chapter catalog styled consistently with the book detail page.

local BD = require("ui/bidi")
local Blitbuffer = require("ffi/blitbuffer")
local Button = require("ui/widget/button")
local Device = require("device")
local Font = require("ui/font")
local FocusManager = require("ui/widget/focusmanager")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InputContainer = require("ui/widget/container/inputcontainer")
local LineWidget = require("ui/widget/linewidget")
local ScrollableContainer = require("ui/widget/container/scrollablecontainer")
local Size = require("ui/size")
local TextWidget = require("ui/widget/textwidget")
local Time = require("ui/time")
local TitleBar = require("ui/widget/titlebar")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local Screen = Device.screen
local FocusNav = require("weread.ui.focus_nav")
local I18n = require("weread.lib.i18n")
local ListPaint = require("weread.lib.shelf_list_paint")
local ListEvents = require("weread.lib.shelf_list_events")

local function _(text) return I18n.tr(text) end

local ChapterGroup = VerticalGroup:extend{}
function ChapterGroup:paintTo(bb, x, y)
    self._painted_rows = ListPaint.paint(self, bb, x, y, BD.mirroredUILayout(), true)
end
function ChapterGroup:propagateEvent(event)
    local routed, consumed = ListEvents.dispatchPainted(self._painted_rows, event)
    if routed then return consumed end
    return VerticalGroup.propagateEvent(self, event)
end

local ChapterRow = InputContainer:extend{
    text = "",
    status = "",
    width = nil,
    callback = nil,
    show_parent = nil,
}

local function chapter_frame(self)
    local padding = Size.padding.large
    local inner_width = self.width - 2 * padding
    local face = Font:getFace("cfont", 20)
    local layout = self.show_parent and self.show_parent.chapter_layout
    local right = TextWidget:new{
        text = self.status, face = face,
        max_width = layout and layout.fixed_width and math.max(1, math.floor(inner_width / 2)) or nil,
    }
    local right_width = right:getSize().w
    local gap = Size.padding.large
    local left = TextWidget:new{
        text = self.text,
        face = face,
        max_width = math.max(1, inner_width - right_width - gap),
    }
    gap = math.max(gap, inner_width - left:getSize().w - right_width)
    return FrameContainer:new{
        bordersize = 0, radius = 0, margin = 0,
        padding_left = padding, padding_right = padding,
        padding_top = Size.padding.large,
        padding_bottom = Size.padding.large,
        background = Blitbuffer.COLOR_WHITE,
        show_parent = self.show_parent,
        HorizontalGroup:new{
            align = "center",
            left,
            HorizontalSpan:new{ width = gap },
            right,
        },
    }
end

function ChapterRow:_ensureFrame()
    if self.frame then return end
    self.frame = chapter_frame(self)
    self.frame.invert = self._chapter_focused or false
    self[1] = self.frame
end

function ChapterRow:init()
    if not self.dimen then
        self:_ensureFrame()
        self.dimen = self.frame:getSize()
    end
    self.ges_events = {
        TapChapterRow = { GestureRange:new{ ges = "tap", range = self.dimen } },
    }
end

function ChapterRow:paintTo(bb, x, y)
    self:_ensureFrame()
    return InputContainer.paintTo(self, bb, x, y)
end

function ChapterRow:dropFrame()
    if self.frame then
        self.frame:free()
        self.frame, self[1] = nil, nil
    end
end

function ChapterRow:setOffscreenGeometry(x, y)
    self.dimen.x, self.dimen.y = x, y
    self:dropFrame()
end

function ChapterRow:onTapChapterRow()
    if not self.callback then return true end
    self:_ensureFrame()
    if not self.frame.dimen then self.frame.dimen = self.dimen:copy() end
    self.frame.invert = true
    UIManager:widgetRepaint(self.frame, self.frame.dimen.x, self.frame.dimen.y)
    UIManager:forceRePaint()
    self.frame.invert = false
    self._chapter_focused = false
    UIManager:widgetRepaint(self.frame, self.frame.dimen.x, self.frame.dimen.y)
    UIManager:setDirty(nil, "fast", self.frame.dimen)
    self.callback()
    return true
end

function ChapterRow:onFocus()
    self._chapter_focused = true
    if self.frame then self.frame.invert = true end
    return true
end

function ChapterRow:onUnfocus()
    self._chapter_focused = false
    if self.frame then self.frame.invert = false end
    return true
end

local ChapterListView = FocusManager:extend{
    title = nil,
    chapters = nil,
    chapter_layout = nil,
    subtitle = nil,
    empty_text = nil,
    on_refresh = nil,
    on_select_download = nil,
    on_search = nil,
    on_select = nil,
    on_close = nil,
}

function ChapterListView:toolbar()
    local count = 1 + (self.on_select_download and 1 or 0) + (self.on_search and 1 or 0)
    local width = math.floor(self.screen_w / count)
    local function button(label, size, action)
        return Button:new{
            text = _(label), width = size,
            radius = 0, margin = 0, bordersize = Size.border.thin,
            text_font_size = 19, text_font_bold = false, show_parent = self,
            callback = function() if action and not self._catalog_closed then action() end end,
        }
    end
    local buttons = {button(self.on_search and "Refresh" or "↻ Refresh chapter list",
        count==1 and self.screen_w or width, self.on_refresh)}
    if self.on_select_download then
        buttons[#buttons+1] = button(self.on_search and "Select download…" or "✓ Select chapters to download",
            self.on_search and width or self.screen_w - width, self.on_select_download)
    end
    if self.on_search then
        buttons[#buttons+1] = button("Find chapter", self.screen_w - width * #buttons, self.on_search)
    end
    self._toolbar_buttons = buttons
    return HorizontalGroup:new{ unpack(buttons) }
end

local function row_width(title_meter, title, list_width, padding, status_width)
    title_meter:setText(title or "")
    title_meter:setMaxWidth(math.max(1, list_width - 3 * padding - status_width))
    return math.max(list_width, title_meter:getWidth() + status_width + 3 * padding)
end

local function prepare_layout(view, face, padding)
    -- A catalog supplies stable row indices and owns these measurements.
    local layout = view.chapter_layout
    if not layout then return end
    local language, mirrored = I18n.language(), BD.mirroredUILayout()
    if layout.width ~= view.list_width or layout.screen_width ~= view.screen_w or layout.face ~= face
        or layout.padding ~= padding or layout.text_padding ~= TextWidget.padding
        or layout.language ~= language or layout.mirrored ~= mirrored or layout.use_xtext ~= TextWidget.use_xtext then
        layout.width, layout.screen_width, layout.face = view.list_width, view.screen_w, face
        layout.padding, layout.text_padding = padding, TextWidget.padding
        layout.language, layout.mirrored, layout.use_xtext = language, mirrored, TextWidget.use_xtext
        layout.widths, layout.numbered_widths, layout.height = {}, {}, nil
    end
    return layout
end

local function invalidate_width(layout, index)
    if layout and layout.widths and index then
        layout.widths[index], layout.numbered_widths[index] = nil, nil
    end
end

function ChapterListView:content()
    local group = ChapterGroup:new{
        align = "left",
        HorizontalSpan:new{ width = self.list_width },
    }
    self._chapter_rows = {}
    if self.empty_text then
        group[#group + 1] = FrameContainer:new{
            bordersize = 0, padding = Size.padding.large,
            TextWidget:new{
                text = self.empty_text, face = Font:getFace("cfont", 20),
                max_width = self.list_width - 2 * Size.padding.large,
            },
        }
        return group
    end
    local padding = Size.padding.large
    local face = Font:getFace("cfont", 20)
    local layout = prepare_layout(self, face, padding)
    local height = layout and layout.height
    if not height then
        local probe = ChapterRow:new{ text = "", status = "", width = self.list_width }
        height = probe:getSize().h
        probe:free()
        if layout then layout.height = height end
    end
    local title_meter, status_meter
    local status_widths = {}
    local fixed_width = layout and layout.fixed_width
    -- The divider has no per-row state. The group's offsets position each copy.
    local divider = HorizontalGroup:new{
        HorizontalSpan:new{ width = padding },
        LineWidget:new{
            dimen = Geom:new{ w = self.list_width - 2 * padding, h = 1 },
            background = Blitbuffer.COLOR_GRAY,
        },
    }
    local row_top = 0
    local row_stride = height + divider:getSize().h
    for _i, chapter in ipairs(self.chapters or {}) do
        local index = chapter.catalog_index
        local widths = not fixed_width and layout and index and (chapter.numbered and layout.numbered_widths or layout.widths)
        local width = fixed_width and self.list_width or widths and widths[index]
        if not width then
            title_meter = title_meter or TextWidget:new{ text = "", face = face }
            status_meter = status_meter or TextWidget:new{ text = "", face = face }
            local status = chapter.status or ""
            local status_width = status_widths[status]
            if status_width == nil then
                status_meter:setText(status)
                status_width = status_meter:getWidth()
                status_widths[status] = status_width
            end
            -- Preserve exact dimensions when a very wide status limits the title.
            width = row_width(title_meter, chapter.title, self.list_width, padding, status_width)
            if widths then widths[index] = width end
        end
        local row = ChapterRow:new{
            text = chapter.title,
            status = chapter.status,
            width = self.list_width,
            dimen = Geom:new{ w = width, h = height },
            _shelf_list_row = true,
            _focus_content_top = row_top,
            show_parent = self,
            callback = function()
                if self.on_select then self.on_select(chapter.source) end
            end,
        }
        self._chapter_rows[#self._chapter_rows + 1] = row
        group[#group + 1] = row
        group[#group + 1] = divider
        row_top = row_top + row_stride
    end
    if title_meter then title_meter:free() end
    if status_meter then status_meter:free() end
    return group
end

local function status_width_matches(view,check,index)
    local row = view._chapter_rows[index]
    local label = check.changed[view.chapters[index].source]
    local status_width = check.widths[label]
    if not status_width then
        local meter = TextWidget:new{ text = label, face = check.face }
        status_width = meter:getWidth()
        meter:free()
        check.widths[label] = status_width
    end
    return row_width(check.meter,row.text,view.list_width,Size.padding.large,status_width)==row.dimen.w
end

local function apply_statuses(self,changed,indices)
    local scroll = self._nav_scroll
    local area = scroll._is_scrollable and scroll:getCropRegion() or scroll.dimen
    local offset = scroll:getScrolledOffset().y
    local dirty
    for _, index in ipairs(indices) do
        local row = self._chapter_rows[index]
        local chapter = self.chapters[index]
        local label = changed[chapter.source]
        invalidate_width(self.chapter_layout, chapter.catalog_index)
        chapter.status = label
        row.status = label
        row:dropFrame()
        local y = area.y + row._focus_content_top - offset
        local top = math.max(area.y, y)
        local bottom = math.min(area.y + area.h, y + row.dimen.h)
        if bottom > top then
            local region = Geom:new{ x = area.x, y = top, w = area.w, h = bottom - top }
            dirty = dirty and dirty:combine(region) or region
        end
    end
    if dirty then UIManager:setDirty(self, "ui", dirty) end
end

function ChapterListView:cancelChapterStatusUpdate()
    local check=self._chapter_status_update
    if not check then return end
    self._chapter_status_update=nil
    UIManager:unschedule(check.advance)
    if check.meter then check.meter:free() end
end

function ChapterListView:updateChapterStatuses(changed,on_complete)
    local pending=self._chapter_status_update
    if pending then
        for chapter,label in pairs(pending.changed) do
            if changed[chapter]==nil then changed[chapter]=label end
        end
        self:cancelChapterStatusUpdate()
    end
    local indices={}
    for index,chapter in ipairs(self.chapters or {}) do
        local label=changed[chapter.source]
        if label and self._chapter_rows[index].status~=label then indices[#indices+1]=index end
    end
    if #indices==0 then return true end

    local check={changed=changed}
    if not (self.chapter_layout and self.chapter_layout.fixed_width) then
        check.face=Font:getFace('cfont',20)
        check.widths={}
        check.meter=TextWidget:new{text='',face=check.face}
    end
    -- A width change requires a new layout. Check every affected row before
    -- applying any status so the directory needs at most one redraw.
    if not on_complete or #indices<=64 then
        if check.meter then
            for _,index in ipairs(indices) do
                if not status_width_matches(self,check,index) then check.meter:free();return false end
            end
            check.meter:free()
        end
        apply_statuses(self,changed,indices)
        return true
    end

    self._chapter_status_update=check
    local cursor=1
    local function finish(same_width)
        self:cancelChapterStatusUpdate()
        if same_width then apply_statuses(self,changed,indices) end
        on_complete(same_width)
    end
    check.advance=function()
        if self._chapter_status_update~=check then return end
        if not check.meter then finish(true);return end
        local deadline=Time.to_s(Time.monotonic())+.012
        local last=math.min(#indices,cursor+127)
        for step=cursor,last do
            if not status_width_matches(self,check,indices[step]) then finish(false);return end
            cursor=step+1
            if step%8==0 and Time.to_s(Time.monotonic())>=deadline then break end
        end
        if cursor>#indices then finish(true)
        else UIManager:scheduleIn(.01,check.advance) end
    end
    UIManager:scheduleIn(.01,check.advance)
end

function ChapterListView:browsingPosition()
    local item = self:getFocusItem()
    return { offset = self._nav_scroll:getScrolledOffset(), x = self.selected.x, y = self.selected.y,
        focused = item and (item._chapter_focused or item.frame and item.frame.invert) }
end

function ChapterListView:focusChapter(index)
    if not self:moveFocusTo(1, index + 1, FocusManager.FORCED_FOCUS) then return end
    local scroll = self._nav_scroll
    if scroll._is_scrollable == nil then scroll:initState() end
    if scroll._is_scrollable then FocusNav.scrollFocusedToTop(self) end
end

function ChapterListView:init()
    self.screen_w = Screen:getWidth()
    self.screen_h = Screen:getHeight()
    self.dimen = Geom:new{ x = 0, y = 0, w = self.screen_w, h = self.screen_h }
    self.list_width = self.screen_w - 3 * Screen:scaleBySize(6)
    self.covers_fullscreen = true
    if Device:hasKeys() then self.key_events.Close = { { Device.input.group.Back } } end
    self.title_bar = TitleBar:new{
        width = self.screen_w,
        title = self.title or _("Chapter list"),
        subtitle = self.subtitle,
        title_face = Font:getFace("tfont", 28),
        title_multilines = true,
        align = "center",
        with_bottom_line = true,
        close_callback = function() self:onClose() end,
        show_parent = self,
    }
    local toolbar = self:toolbar()
    local scroll = ScrollableContainer:new{
        dimen = Geom:new{
            w = self.screen_w,
            h = self.screen_h - self.title_bar:getHeight() - toolbar:getSize().h,
        },
        show_parent = self,
        self:content(),
    }
    local rows = { self._toolbar_buttons }
    for _i, chapter_row in ipairs(self._chapter_rows) do
        rows[#rows + 1] = { chapter_row }
    end
    local outside_scroll = {}
    for _i, button in ipairs(self._toolbar_buttons) do outside_scroll[button] = true end
    FocusNav.apply(self, rows, { scroll = scroll, outside_scroll = outside_scroll, windowed = true })
    -- Chapters follow the toolbar row.
    FocusNav.initialFocus(self, 1, #rows > 1 and 2 or 1)
    self[1] = FrameContainer:new{
        background = Blitbuffer.COLOR_WHITE,
        bordersize = 0, padding = 0, margin = 0,
        dimen = self.dimen:copy(),
        VerticalGroup:new{ align = "left", self.title_bar, toolbar, scroll },
    }
end

function ChapterListView:onShow()
    UIManager:setDirty(self, function() return "ui", self.dimen end)
    return true
end

function ChapterListView:onCloseWidget()
    self:cancelChapterStatusUpdate()
    UIManager:setDirty(nil, function() return "ui", self.dimen end)
end

function ChapterListView:onClose()
    UIManager:close(self)
    if self.on_close then
        UIManager:scheduleIn(0.1, self.on_close)
    end
    return true
end

local M = { invalidate_width = invalidate_width }
function M.show(data, callbacks)
    callbacks = callbacks or {}
    local view = ChapterListView:new{
        title = data.title,
        chapters = data.chapters,
        chapter_layout = data.chapter_layout,
        subtitle = data.subtitle,
        empty_text = data.empty_text,
        on_refresh = callbacks.on_refresh,
        on_select_download = callbacks.on_select_download,
        on_search = callbacks.on_search,
        on_select = callbacks.on_select,
        on_close = callbacks.on_close,
    }
    local position = data.browsing_position
    if position then
        local scroll = view._nav_scroll
        scroll:initState()
        scroll:setScrolledOffset{
            x = math.min(position.offset.x, scroll._max_scroll_offset_x),
            y = math.min(position.offset.y, scroll._max_scroll_offset_y),
        }
        scroll:_updateScrollBars()
        if position.focused then view:moveFocusTo(position.x, position.y, FocusManager.FORCED_FOCUS)
        else FocusNav.initialFocus(view, position.x, position.y) end
    end
    UIManager:show(view)
    return view
end

return M
