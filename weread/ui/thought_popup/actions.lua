-- Shared action targets for the two thought popup layouts.
local ButtonDialog = require("ui/widget/buttondialog")
local Device = require("device")
local Protocol = require("weread.lib.protocol")
local UI = require("ui/uimanager")
local _ = require("weread.lib.plugin_util").tr

local M = {}

function M.registerKeys(popup)
    if Device:hasDPad() then
        popup.key_events.ThoughtActions = { { "Menu" } }
    end
end

function M.hint(popup)
    if not Device:isTouchDevice() and Device:hasDPad() then
        return _("Press Menu for thought actions.")
    end
    if popup.on_favorite then return _("Hold a thought for more actions.") end
    if popup.on_replies then return _("Hold a thought to view replies.") end
end

local function visit_pieces(popup, limit, visit)
    local layout = popup._pages and popup._pages.layout
    if not layout or not popup.items then return end
    local index = 0
    for _, piece in ipairs(layout.pieces) do
        local y = piece.y
        if y and y > limit then break end
        if piece.variant == "meta" then index = index + 1 end
        if y and piece.piece_h and piece.kind ~= "separator" then
            local item = popup.items[piece.variant == "quote" and 1 or index]
            if item and visit(item, y, y + piece.piece_h) then return item end
        end
    end
end

function M.findItemAtContentY(popup, y)
    return visit_pieces(popup, y, function(_, top, bottom)
        return top <= y and y < bottom
    end)
end

function M.hold(popup, _, ges)
    local viewport, first, last = popup:_thoughtViewport()
    if viewport and ges.pos:intersectWith(viewport.dimen) then
        local y = first + ges.pos.y - viewport.dimen.y
        local item = y < last and popup:_findItemAtContentY(y)
        if item then popup:_showThoughtActionMenu(item) end
    end
    return true
end

function M.show(popup, child)
    local on_close = child.onCloseWidget
    child.onCloseWidget = function(self)
        if popup._thought_action_dialog == self then popup._thought_action_dialog = nil end
        if on_close then on_close(self) end
    end
    popup._thought_action_dialog = child
    UI:show(child)
end

function M.close(popup)
    local child = popup._thought_action_dialog
    popup._thought_action_dialog = nil
    if child then UI:close(child) end
end

local function copy_text(item)
    local text = tostring(item.content or "")
    if text ~= "" and Device.hasClipboard and Device:hasClipboard() then
        Device.input.setClipboardText(text)
    end
    return text
end

function M.showMenu(popup, item)
    if popup._thought_action_dialog then return end
    local dialog
    local function action(callback)
        return function()
            if popup._thought_action_dialog ~= dialog then return end
            M.close(popup)
            callback()
        end
    end
    local buttons = {{
        { text = _("Copy"), callback = action(function() copy_text(item) end) },
        { text = _("Generate QR code"), callback = action(function()
            local text = copy_text(item)
            if text ~= "" then
                local screen = Device.screen
                UI:show(require("ui/widget/qrmessage"):new{
                    text = text, width = screen:getWidth(), height = screen:getHeight(),
                })
            end
        end) },
    }}
    if popup.on_replies then
        buttons[#buttons + 1] = {{ text = _("View replies"), callback = action(function()
            if popup.on_replies then popup.on_replies(item, popup) end
        end) }}
    end
    if popup.on_favorite then
        buttons[#buttons + 1] = {{ text = _("Favorite this thought…"), callback = action(function()
            if popup.on_favorite then popup.on_favorite(item, popup) end
        end) }}
    end
    dialog = ButtonDialog:new{ buttons = buttons }
    M.show(popup, dialog)
end

function M.openVisible(popup)
    if popup._thought_action_dialog then return true end
    local viewport, first, last = popup:_thoughtViewport()
    if not viewport then return true end
    last = math.min(last, first + viewport.dimen.h)
    local items, seen = {}, {}
    visit_pieces(popup, last, function(item, top, bottom)
        if top < last and first < bottom and not seen[item] then
            seen[item] = true
            items[#items + 1] = item
        end
    end)
    if #items <= 1 then
        if items[1] then popup:_showThoughtActionMenu(items[1]) end
        return true
    end

    local menu
    local entries = {}
    for _, item in ipairs(items) do
        local author = Protocol.utf8_substr(item.author or _("Thoughts"), 24):gsub("%s+", " ")
        local excerpt = Protocol.utf8_substr(item.content, 80):gsub("%s+", " ")
        entries[#entries + 1] = { text = excerpt ~= "" and author .. " · " .. excerpt or author,
            callback = function()
                if popup._thought_action_dialog ~= menu then return end
                M.close(popup)
                popup:_showThoughtActionMenu(item)
            end,
        }
    end
    menu = require("ui/widget/menu"):new{ title = _("Thoughts"), item_table = entries, is_borderless = true }
    M.show(popup, menu)
    return true
end

return M
