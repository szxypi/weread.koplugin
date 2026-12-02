-- Saved translation copies are linked to the publishing account and the exact archive.
local Store=require('weread.lib.translation_saved_copies')
local Fetch=require('weread.lib.translation_fetch')
local Isolation=require('weread.lib.translation_record_isolation')
local Open=require('weread.ui.cached_chapter_open')
local Popup=require('weread.ui.shelf_popup')
local Protocol=require('weread.lib.protocol')
local Util=require('weread.lib.plugin_util')
local _,T=Util.tr,Util.T
local M={}
local PAGE_SIZE=60

function M.remember(host,o,path,result,source_hash)
    if not source_hash then
        local separated,hash=Isolation.check(o.file,path)
        if not separated then return false end
        source_hash=hash
    end
    return Store.record(host.library_db,o.account,{path=path,source=o.file,book_id=o.book_id,
        chapter_uid=o.source.chapter_uid,source_file_id=o.source.identity.file_id,file_id=result.file_id,
        bytes=result.bytes,source_hash=source_hash,title=host.ui.doc_props and host.ui.doc_props.title or ''})
end

local function verify(value,deep)
    local info=require('libs/libkoreader-lfs').symlinkattributes(value.path)
    if not info or info.mode~='file' or info.size~=value.bytes then return end
    local stamp=Open.stamp(value.path)
    if not stamp then return end
    local chapters=Fetch.downloaded(value,deep)
    if not chapters or deep and not Isolation.check(value.source,value.path,nil,nil,nil,value.source_hash)
        or Open.stamp(value.path)~=stamp then return end
    return {path=value.path,stamp=stamp,row=value.row,file_id=value.file_id,source=value.source,
        source_file_id=value.source_file_id,book_id=value.book_id,chapter_uid=value.chapter_uid,
        title=value.title,chapters=chapters}
end

local function scan(host,account,before)
    local items={}
    if Store.visit(host.library_db,account,before,nil,function(value)
        local ok,copy=pcall(verify,value)
        if ok and copy then items[#items+1]=copy end
        return #items<=PAGE_SIZE
    end) then
        local next_page
        if #items>PAGE_SIZE then next_page=items[PAGE_SIZE].row;items[PAGE_SIZE+1]=nil end
        return {copies=items,after=next_page}
    end
end

local function selection(host,account,selected)
    local found
    if Store.visit(host.library_db,account,nil,selected.path,function(value)
        if value.row==selected.row and value.file_id==selected.file_id and value.source_file_id==selected.source_file_id
            and value.source==selected.source and value.book_id==selected.book_id and value.chapter_uid==selected.chapter_uid then
            local ok,copy=pcall(verify,value,true)
            if ok and copy and copy.stamp==selected.stamp then found=copy end
        end
        return false
    end) then return found end
end

local function unavailable(host)
    host:showInfo(_('The saved translated copy is unavailable or has changed.'))
end

local function open_verified(host,account,copy,context_current)
    if not context_current() then return end
    local pref=require('docsettings'):open(copy.path)
    local changed=false
    if not pref:has('weread_translation') then
        pref:saveSetting('weread_translation',{schema=1,book_id=copy.book_id,mode='bilingual',scale=100})
        changed=true
    end
    if not pref:has('weread_translation_original') then
        pref:saveSetting('weread_translation_original',{schema=1,book_id=copy.book_id,account=account,
            path=copy.source,file_id=copy.source_file_id,chapter_uid=copy.chapter_uid,copy_file_id=copy.file_id})
        changed=true
    end
    if changed then
        local saved,where=pcall(pref.flush,pref)
        if not saved or not where then unavailable(host);return end
    end
    if not context_current() or Open.stamp(copy.path)~=copy.stamp then
        unavailable(host);return
    end
    host:openFile(copy.path,function(reader)
        local next_host=reader and reader.weread
        local doc=reader and reader.document
        if not next_host or not doc or doc.file~=copy.path or next_host.library_db:accountKey()~=account
            or not Open.matches_opened_file(copy.path,copy.stamp)
            or require('weread.lib.book_file_identity').read_document(doc,copy.book_id).file_id~=copy.file_id then return end
        if next_host.progress_sync then next_host.progress_sync:begin_cloud_source_navigation() end
    end)
end

function M.open(host,view,current)
    local account=host.library_db:accountKey()
    local settings=host.settings
    local scope=settings:get_auth_scope()
    local function active()
        return account and scope and current() and host.settings==settings and not host._weread_suspended
            and host.library_db:accountKey()==account and settings:auth_scope_matches(scope)
    end
    if not active() then host:showInfo(_('No saved translated copies.'));return false end
    local function work(owner,valid,task,done)
        return Open.start(host,owner,valid,task,done,{shelf_owner=view,message=_('Checking saved translation…')})
    end
    local load
    local cursors={}
    local function render(result,page)
        if type(result)~='table' or type(result.copies)~='table' then unavailable(host);return end
        local menu
        local function ready() return active() and Popup.current(view,menu) and not menu._shelf_popup end
        local items={}
        if page>1 then items[1]={text=_('Previous results'),callback=function() load(menu,page-1) end} end
        for _index,copy in ipairs(result.copies) do
            local name=copy.path:match('[^/]+$')
            local text=copy.title~='' and copy.title or name
            items[#items+1]={text=text,mandatory=T(_('%1 chapters'),copy.chapters),post_text=Protocol.utf8_substr(name,60),
                callback=function()
                    if not ready() or host.busy_message then return end
                    work(menu,ready,function() return selection(host,account,copy) end,function(found)
                        if type(found)~='table' or type(found.path)~='string' or type(found.stamp)~='string'
                            or Open.stamp(found.path)~=found.stamp then unavailable(host);return end
                        open_verified(host,account,found,ready)
                    end)
                end}
        end
        if result.after then
            cursors[page+1]=result.after
            items[#items+1]={text=_('More results'),callback=function() load(menu,page+1) end}
        end
        menu=host:showList(_('Downloaded translations'),items,_('No saved translated copies.'))
        if not menu then return end
        local closed=menu.onCloseWidget
        menu.onCloseWidget=function(widget,...)
            widget._shelf_closed=true
            Open.cancel(host,widget)
            if closed then return closed(widget,...) end
        end
        Popup.show(view,menu,function() end)
    end
    load=function(menu,page)
        local function ready() return active() and Popup.current(view,menu) end
        if not ready() or host.busy_message then return end
        local before=cursors[page]
        return work(menu or view,ready,function() return scan(host,account,before) end,function(result) render(result,page) end)
    end
    return load(nil,1)
end

return M
