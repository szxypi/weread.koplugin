-- A moved original is always selected explicitly and opened as a local book.
local Isolation=require('weread.lib.translation_record_isolation')
local Store=require('weread.lib.translation_saved_copies')
local Open=require('weread.ui.cached_chapter_open')
local Popup=require('weread.ui.shelf_popup')
local UI=require('ui/uimanager')
local _=require('weread.lib.plugin_util').tr
local M={}

local function fs() return require('libs/libkoreader-lfs') end

function M.missing(path)
    local info,_,reason=fs().symlinkattributes(path)
    return info==nil and reason==2
end

function M.registration(host,entry,path)
    if not host.library_db or type(host.library_db.openRead)~='function' then return end
    local copy
    if Store.visit(host.library_db,entry.account,nil,path,function(value)
        if Isolation.matches_link(entry,value,entry.account) then copy=value end
    end) and copy and copy.source_archive_sha256 and copy.archive_sha256 then return copy end
end

local function eligible(host,copy,path)
    if not Isolation.epub_directory(path) or path==copy.path then return false end
    local settings=host.settings
    local id,_,evidence=settings:find_book_by_file(path)
    local cache=type(settings.cache_dir)=='string' and settings.cache_dir:gsub('/+$','')..'/'
    local cache_id=cache and path:sub(1,#cache)==cache and path:sub(#cache+1):match('^([^/]+)/')
    if evidence=='ambiguous' or id and tostring(id)~=copy.book_id or cache_id and cache_id~=copy.book_id
        or require('weread.lib.native_direct_path').contains(settings,path)
        or require('weread.lib.local_export').kind(settings,path) then return false end
    return true
end

function M.verify(host,copy,account,path,copy_stamp)
    if not eligible(host,copy,path) then return end
    local fingerprint=require('weread.ui.downloaded_translations').fingerprint
    local digest,stamp=fingerprint(path,nil,require('weread.lib.personal_upload').MAX_BYTES)
    if digest~=copy.source_archive_sha256 or not stamp then return end
    local current_digest,current_stamp=fingerprint(copy.path,copy.bytes)
    if current_digest~=copy.archive_sha256 or current_stamp~=copy_stamp then return end
    local records=Isolation.original_records(copy,account,path)
    if not records or not Isolation.check(copy.path,path) or Open.stamp(path)~=stamp then return end
    return {path=path,stamp=stamp,records=records}
end

function M.current(host,copy,account,proof)
    return type(proof)=='table' and type(proof.stamp)=='string' and type(proof.records)=='table'
        and eligible(host,copy,proof.path) and fs().symlinkattributes(proof.path,'mode')=='file'
        and Open.stamp(proof.path)==proof.stamp and Isolation.original_records(copy,account,proof.path,proof.records)
end

function M.cancel(host)
    local choice=host._translation_original_choice;host._translation_original_choice=nil
    if choice then Popup.close(choice) end
end

function M.view_changed(host)
    local choice=host._translation_original_choice
    if choice and not choice.current() then M.cancel(host) end
end

function M.choose(host,path,active,callback)
    M.cancel(host)
    local choice={current=active};host._translation_original_choice=choice
    local function visible(dialog)
        return host._translation_original_choice==choice and active() and Popup.current(choice,dialog)
    end
    local function show(dialog)
        local close=dialog.onCloseWidget
        dialog.onCloseWidget=function(widget,...)
            if host._translation_original_choice==choice and Popup.current(choice,widget) then
                host._translation_original_choice=nil
            end
            if close then return close(widget,...) end
        end
        return Popup.show(choice,dialog)
    end
    local confirm
    confirm=require('ui/widget/confirmbox'):new{
        text=_('The original book is unavailable or has changed.'),ok_text=_('Find moved original'),
        cancel_text=_('Cancel'),keep_dialog_open=true,
        ok_callback=function()
            if not visible(confirm) then return end
            local folder=Isolation.epub_directory(path)
            if not folder or fs().attributes(folder,'mode')~='directory' then
                folder=G_reader_settings and G_reader_settings:readSetting('home_dir') or '/'
            end
            local chooser
            chooser=require('ui/widget/pathchooser'):new{path=folder,select_directory=false,select_file=true,
                title=_('Choose the moved original EPUB'),
                file_filter=function(name) return type(name)=='string' and name:lower():match('%.epub$')~=nil end,
                onConfirm=function(candidate)
                    if not visible(chooser) then return end
                    M.cancel(host)
                    UI:nextTick(function()
                        if active() then callback(candidate) end
                    end)
                end,
            }
            show(chooser)
        end,
    }
    return show(confirm)
end

return M
