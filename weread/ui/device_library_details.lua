-- Read only the container and OPF of the selected file, even when the reader
-- already has a different edition at the same path open in its native engine.
local Catalog = require('weread.lib.device_library_catalog')
local Open = require('weread.ui.cached_chapter_open')
local Popup = require('weread.ui.shelf_popup')
local UI = require('ui/uimanager')
local _ = require('weread.lib.plugin_util').tr
local native = require('gettext')
local M = {}

local function metadata(path)
    local Archive = require('weread.lib.source_archive')
    local Package = require('weread.lib.translation_archive')
    local container = 'META-INF/container.xml'
    local contents = assert(Archive.read(path,{[container]=Package.MAX_META}))
    local member = Package.container(contents[container],true)
    contents = assert(Archive.read(path,{[member]=Package.MAX_META}))
    local props = Package.book_properties(contents[member])
    if props.description then props.description = require('util').htmlToPlainTextIfHtml(props.description) end
    local utf8 = require('weread.lib.protocol').utf8_substr
    local fields = {}
    for key,value in pairs(props) do
        value = value:gsub('[%z\1-\8\11\12\14-\31\127]','')
        local short = utf8(value,key=='description' and 3000 or 256)
        if short ~= '' then fields[key] = #short < #value and short..'…' or short end
    end
    return fields
end

function M.show(host,root,row,parent,current)
    local owner = host._device_library
    local function ready()
        local top = UI:getTopmostVisibleWidget()
        return owner and current() and owner.menu == parent and not parent._shelf_popup
            and (top == parent or host.busy_message and top == host.busy_message)
    end
    if not ready() then return end
    local function unavailable() host:showInfo(_('This EPUB is no longer available.')) end
    if not Catalog.current(root,row) then return unavailable() end
    return Open.start(host,owner,ready,function()
        if not Catalog.current(root,row) then return end
        local ok, fields = pcall(metadata,row.path)
        if ok then return fields end
    end,function(fields)
        if not Catalog.current(root,row) then return unavailable() end
        local text = {}
        local function append(label,value)
            if value and value ~= '' then text[#text+1] = native(label)..' '..value end
        end
        fields = type(fields)=='table' and fields or {}
        append('Title:',fields.title)
        append('Author(s):',fields.authors)
        append('Language:',fields.language)
        append('Description:',fields.description)
        if #text==0 then text[1]=_('Embedded book information is unavailable.') end
        append('Filename:',row.name)
        local folder = row.path:match('^(.*)/')
        append('Folder:',folder ~= '' and folder or '/')
        local size = require('libs/libkoreader-lfs').symlinkattributes(row.path,'size')
        if size then append('Size:',require('util').getFriendlySize(size)) end
        local viewer
        local function active() return current() and Popup.current(parent,viewer) end
        local cover = require('weread.ui.device_library_cover').action(host,root,row,function() return viewer end,active)
        viewer = require('weread.ui.thought_text').viewer{
            title=_('Book details'),text=table.concat(text,'\n\n'),
            buttons_table={{cover}},add_default_buttons=true,
        }
        local close = viewer.onCloseWidget
        viewer.onCloseWidget = function(widget,...)
            Open.cancel(host,owner)
            Popup.close(widget)
            if close then return close(widget,...) end
        end
        Popup.show(parent,viewer)
    end,{max_bytes=65536,message=_('Reading EPUB details…')})
end

return M
