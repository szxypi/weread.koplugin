-- The downloads page can open a linked original without a cloud copy.
local Open=require('weread.ui.cached_chapter_open')
local Original=require('weread.lib.personal_original')
local Popup=require('weread.ui.shelf_popup')
local Protocol=require('weread.lib.protocol')
local _=require('weread.lib.plugin_util').tr
local M={}

local function same_record(a,b)
    if not a or a.path~=b.path then return false end
    for field,value in pairs(b.identity) do
        if a.identity[field]~=value then return false end
    end
    return true
end

function M.open(host,view,current)
    local library,settings=host.library_db,host.settings
    local account=library:accountKey()
    local scope=settings:get_auth_scope()
    local menu,load,batch
    local cursors={}
    local function active()
        return account and scope and current() and host.settings==settings and host.library_db==library
            and not host._weread_suspended and library:accountKey()==account and settings:auth_scope_matches(scope)
            and Popup.current(view,menu)
    end
    local function idle()
        return active() and not host.busy_message and not host._cached_chapter_open
    end
    local function work(task,done)
        return Open.start(host,menu or view,active,task,done,{shelf_owner=view,
            message=_('Loading downloaded books…'),max_bytes=1024*1024})
    end
    local function open_entry(entry)
        work(function()
            local path=Original.resolve(host,entry.book_id,entry.record)
            if path then return {path=path,stamp=Open.stamp(path)} end
        end,function(proof)
            if type(proof)~='table' or not proof.stamp or proof.stamp~=Open.stamp(proof.path)
                or not same_record(Original.snapshot(host,entry.book_id),entry.record) then
                host:showInfo(_('The local original file is unavailable or has changed.'));return
            end
            Original.open(host,proof.path,entry.book_id)
        end)
    end
    local function render(result,index)
        local items={}
        if index>1 then items[#items+1]={text=_('Previous results'),batch=index-1} end
        for _,entry in ipairs(result.items) do
            local name=entry.name
            items[#items+1]={text=entry.title or name,entry=entry,
                post_text=entry.title and entry.title~=name and Protocol.utf8_substr(name,60) or nil}
        end
        cursors[index+1]=result.after
        if result.after then items[#items+1]={text=_('More results'),batch=index+1} end
        if #items==0 then host:showInfo(_('No readable linked local originals.'));return end
        batch=index
        if menu then
            menu.page=1
            menu:switchItemTable(nil,items,-1)
            return
        end
        menu=host:showList(_('Linked local originals'),items,nil,{on_choice=function(item)
            if not idle() or not item.idx or menu.item_table[item.idx]~=item then return end
            if item.batch then
                if item.batch==batch-1 or item.batch==batch+1 then load(item.batch) end
            elseif item.entry then open_entry(item.entry) end
        end})
        if not menu then return end
        local closed=menu.onCloseWidget
        menu.onCloseWidget=function(widget,...)
            Open.cancel(host,widget)
            if closed then return closed(widget,...) end
        end
        Popup.show(view,menu,function() end)
    end
    load=function(index)
        if not idle() then return false end
        local after=cursors[index]
        return work(function() return Original.list(host,account,after) end,function(result)
            if type(result)~='table' or type(result.items)~='table' then
                host:showInfo(_('Could not read linked local originals.'));return
            end
            render(result,index)
        end)
    end
    if not account or not scope then host:showInfo(_('No readable linked local originals.'));return false end
    return load(1)
end

return M
