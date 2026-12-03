-- Saved translation copies are linked to the publishing account and the exact archive.
local Store=require('weread.lib.translation_saved_copies')
local Fetch=require('weread.lib.translation_fetch')
local Isolation=require('weread.lib.translation_record_isolation')
local LocalExport=require('weread.lib.local_export')
local Open=require('weread.ui.cached_chapter_open')
local Popup=require('weread.ui.shelf_popup')
local Protocol=require('weread.lib.protocol')
local Query=require('weread.lib.search_query')
local Search=require('weread.lib.shelf_search')
local Text=require('weread.lib.utf8_text')
local Util=require('weread.lib.plugin_util')
local UI=require('ui/uimanager')
local _,T=Util.tr,Util.T
local M={}
local PAGE_SIZE=60

local function fs() return require('libs/libkoreader-lfs') end
local function missing(path)
    local info,_,code=fs().symlinkattributes(path)
    return info==nil and code==2
end

function M.fingerprint(path,bytes,maximum)
    local info=fs().symlinkattributes(path)
    bytes=bytes or info and info.size
    if not info or info.mode~='file' or info.size~=bytes or bytes<1 or bytes>(maximum or Store.MAX_COPY_BYTES) then return end
    local stamp=Open.stamp(path)
    local digest=require('weread.lib.personal_upload').fingerprint({path=path,size=bytes,identity=info},function() return true end)
    if stamp and digest and Open.stamp(path)==stamp then return digest,stamp end
end

function M.remember(host,o,path,result,source_hash)
    if not source_hash then
        local separated,hash=Isolation.check(o.file,path)
        if not separated then return false end
        source_hash=hash
    end
    local digest=result.archive_stamp and result.archive_stamp==Open.stamp(path) and result.archive_sha256 or nil
    local original_digest=result.source_archive_stamp and result.source_archive_stamp==Open.stamp(o.file)
        and result.source_archive_sha256 or nil
    return Store.record(host.library_db,o.account,{path=path,source=o.file,book_id=o.book_id,
        chapter_uid=o.source.chapter_uid,source_file_id=o.source.identity.file_id,file_id=result.file_id,
        bytes=result.bytes,source_hash=source_hash,archive_sha256=digest,source_archive_sha256=original_digest,
        title=host.ui.doc_props and host.ui.doc_props.title or ''})
end

local function verify(value,deep,account)
    local info=fs().symlinkattributes(value.path)
    if not info or info.mode~='file' or info.size~=value.bytes then return end
    local stamp=Open.stamp_info(info)
    if not stamp then return end
    local records
    if deep and value.relocated then
        local digest,fingerprint_stamp=M.fingerprint(value.path,value.bytes)
        if digest~=value.archive_sha256 or fingerprint_stamp~=stamp then return end
    end
    if deep then
        records=Isolation.destination_records(value,account)
        if not records then return end
    end
    local chapters=Fetch.downloaded(value,deep)
    if not chapters or deep and not (Isolation.check(value.source,value.path,nil,nil,nil,value.source_hash)
        and (not value.source_alias or Isolation.check(value.source_alias,value.path,nil,nil,nil,value.source_hash)))
        or Open.stamp(value.path)~=stamp then return end
    return {path=value.path,stamp=stamp,row=value.row,file_id=value.file_id,source=value.source,
        source_file_id=value.source_file_id,book_id=value.book_id,chapter_uid=value.chapter_uid,
        title=value.title,chapters=chapters,source_hash=value.source_hash,source_alias=value.source_alias,
        relocated=value.relocated,records=records}
end

function M.verify_relocated(value,account)
    if value.relocated then return verify(value,true,account) end
end

local function matches(value,terms,fold)
    local filename=value.path:match('[^/]+$')
    for _,term in ipairs(terms) do
        if not (Search.find(value.title,term,fold) or Search.find(filename,term,fold)
            or Search.find(value.book_id,term,fold)) then return false end
    end
    return true
end

local function scan(host,account,before,query)
    local items={}
    local last_row,next_page
    local needle=Search.prepare(query)
    local terms=needle and Search.terms(needle)
    local fold=terms and Search.cached_fold()
    if Store.visit(host.library_db,account,before,nil,function(value)
        if terms and not matches(value,terms,fold) then return end
        -- Keep unavailable registrations in their original order and count
        -- them toward the same bound as readable copies.
        if #items==PAGE_SIZE then next_page=last_row;return false end
        last_row=value.row
        local ok,copy=pcall(verify,value)
        if not ok or not copy then
            copy={row=value.row,title=value.title,unavailable=true,
                path=Text.valid(value.path,4096,false) and value.path or nil,
                recover=value.archive_sha256 and missing(value.path) and value or nil}
        end
        items[#items+1]=copy
    end) then
        return {copies=items,after=next_page}
    end
end

local function selection(host,account,selected)
    local found
    if Store.visit(host.library_db,account,nil,selected.path,function(value)
        if value.row==selected.row and value.file_id==selected.file_id and value.source_file_id==selected.source_file_id
            and value.source==selected.source and value.book_id==selected.book_id and value.chapter_uid==selected.chapter_uid then
            local ok,copy=pcall(verify,value,true,account)
            if ok and copy and copy.stamp==selected.stamp then found=copy end
        end
        return false
    end) then return found end
end

local function relocation(host,account,expected,path)
    if not Isolation.epub_directory(path) or path==expected.path or path==expected.source or path==expected.source_alias
        or not missing(expected.path) then return end
    local registered,known
    if not Store.visit(host.library_db,account,nil,expected.path,function(value) registered=value end)
        or not Store.same(expected,registered)
        or not Store.visit(host.library_db,account,nil,path,function() known=true end) or known then return end
    local settings=host.settings
    local id,_,evidence=settings:find_book_by_file(path)
    local under_cache=type(settings.cache_dir)=='string' and settings.cache_dir:gsub('/+$','')..'/'
    local cache_book=under_cache and path:sub(1,#under_cache)==under_cache and path:sub(#under_cache+1):match('^([^/]+)/')
    if evidence=='ambiguous' or id and tostring(id)~=expected.book_id or cache_book and cache_book~=expected.book_id
        or require('weread.lib.native_direct_path').contains(settings,path) or LocalExport.kind(settings,path) then return end
    registered.path,registered.relocated=path,true
    local ok,verified=pcall(M.verify_relocated,registered,account)
    if ok then return verified end
end

local function unavailable(host)
    host:showInfo(_('The saved translated copy is unavailable or has changed.'))
    return false
end

local function archive_current(copy)
    return Open.stamp_info(fs().symlinkattributes(copy.path))==copy.stamp
end

local function destination_current(copy,account)
    return type(copy.records)=='table' and archive_current(copy)
        and Isolation.check(copy.source,copy.path,nil,nil,nil,copy.source_hash)
        and (not copy.source_alias or Isolation.check(copy.source_alias,copy.path,nil,nil,nil,copy.source_hash))
        and Isolation.destination_records(copy,account,copy.records) and archive_current(copy)
end

function M.open_verified(host,account,scope,copy,context_current)
    if not context_current() then return end
    local sync=host.progress_sync
    if sync and (sync.uploading or sync.pulling) or host.read_report and host.read_report.job then
        host:showInfo(_('The reader is busy. Please try again shortly.'))
        return
    end
    if require('weread.ui.translation').is_opened_copy(host,account,copy) then
        host:closeWeReadUI()
        return
    end
    local settings,db,ui=host.settings,host.library_db,host.ui
    local document,session=ui and ui.document,host._reader_session_gen
    local function dispatch_guard(closed)
        if host.settings~=settings or host.library_db~=db or host.ui~=ui or ui and ui.document~=document
            or host._reader_session_gen~=session or host._weread_suspended
            or db:accountKey()~=account or not settings:auth_scope_matches(scope) then return false end
        if not closed then return context_current() and (archive_current(copy) or unavailable(host)) end
        if not destination_current(copy,account) then return unavailable(host) end

        -- Closing the menus can run callbacks. Check the worker's stamps
        -- before DocSettings reads, removes or rewrites any reading record.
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
            local saved,where=pcall(pref.flush,pref,nil,copy.relocated or nil)
            if not saved or not where then return unavailable(host) end
        end
        return archive_current(copy) or unavailable(host)
    end
    local launch=copy.relocated and LocalExport.open_resume or LocalExport.open
    return launch(host,copy.path,function(reader)
        local next_host=reader and reader.weread
        local doc=reader and reader.document
        if not next_host or not doc or doc.file~=copy.path or next_host.library_db:accountKey()~=account
            or not next_host.settings:auth_scope_matches(scope)
            or not Open.matches_opened_file(copy.path,copy.stamp)
            or require('weread.lib.book_file_identity').read_document(doc,copy.book_id).file_id~=copy.file_id then return end
        if next_host.progress_sync then next_host.progress_sync:begin_cloud_source_navigation() end
    end,{dispatch_guard=dispatch_guard})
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
    local menu,shown,load
    local page_generation=0
    local browse={query='',cursors={},positions={}}
    local function ready()
        return active() and Popup.current(view,menu) and (not menu or not menu._shelf_popup)
    end
    local function idle()
        return ready() and not host.busy_message and not host._cached_chapter_open
    end
    local function page_scope()
        if not menu then return ready end
        local page,items,generation=menu.page,menu.item_table,page_generation
        return function()
            return ready() and menu.page==page and menu.item_table==items and page_generation==generation
        end
    end
    local function find_moved(previous)
        local generation,items=page_generation,menu.item_table
        local function same_page()
            return active() and Popup.current(view,menu) and menu.item_table==items and page_generation==generation
        end
        local root=Isolation.epub_directory(previous.path)
        if fs().attributes(root,'mode')~='directory' then
            root=host.ui and host.ui.file_chooser and host.ui.file_chooser.path
                or G_reader_settings and G_reader_settings:readSetting('home_dir') or '/'
        end
        local chooser,selected
        chooser=require('ui/widget/pathchooser'):new{
            path=root,select_directory=false,select_file=true,title=_('Choose the moved translated EPUB'),
            file_filter=function(name) return type(name)=='string' and name:lower():match('%.epub$')~=nil end,
            onConfirm=function(path)
                if selected or not same_page() or not Popup.current(menu,chooser) then return end
                selected=true
                UI:nextTick(function()
                    if not same_page() or not idle() then return end
                    local live=page_scope()
                    work(menu,live,function()
                        return relocation(host,account,previous,path)
                    end,function(found)
                        local function safe_to_relink()
                            local document=host.ui and host.ui.document
                            return live() and (not document or document.file~=path) and missing(previous.path)
                                and destination_current(found,account)
                        end
                        if type(found)~='table' or found.path~=path or not safe_to_relink() then
                            host:showInfo(_('The selected file could not be verified as the moved translated copy.'));return
                        end
                        if not Store.relocate(host.library_db,account,previous,path,safe_to_relink) then
                            unavailable(host);return
                        end
                        M.open_verified(host,account,scope,found,live)
                        -- A busy reader can keep the selection menu open.
                        -- Refresh it from the updated registration in that case.
                        if live() then load(shown,shown.batch) end
                    end)
                end)
            end,
        }
        return Popup.show(menu,chooser)
    end
    local function render(result,state,batch)
        local items={}
        if batch>1 then items[1]={text=_('Previous results'),key='previous',batch=batch-1} end
        for _index,copy in ipairs(result.copies) do
            local name=copy.path and copy.path:match('[^/]+$')
            local title=copy.title~='' and copy.title or name or _('Unavailable')
            local item={text=title,key=copy.row,post_text=name and name~=title and Protocol.utf8_substr(name,60) or nil}
            if copy.unavailable then
                item.mandatory=_('Unavailable')
                item.unavailable=true
                item.saved_path=copy.path
                item.recover=copy.recover
            else
                item.mandatory=T(_('%1 chapters'),copy.chapters)
                item.copy=copy
            end
            items[#items+1]=item
        end
        state.cursors[batch+1]=result.after
        if result.after then
            items[#items+1]={text=_('More results'),key='next',batch=batch+1}
        end
        local empty=_(state.query=='' and 'No saved translated copies.' or 'No matching books.')
        if #items==0 then
            if not menu then host:showInfo(empty);return end
            items[1]={text=empty,select_enabled=false}
        end
        shown,state.batch=state,batch
        if menu then
            local position=state.positions[batch]
            menu.page=position and position.page or 1
            if position and position.key then
                for index,item in ipairs(items) do
                    if item.key==position.key then
                        menu.page=math.ceil(index/menu.perpage)
                        menu.itemnumber=index
                        break
                    end
                end
            end
            menu:switchItemTable(nil,items,-1,nil,state.query)
            return
        end
        menu=host:showList(_('Downloaded translations'),items,nil,{left_icon='appbar.search',subtitle=state.query,
            on_choice=function(item)
                if not idle() or not item.idx or menu.item_table[item.idx]~=item or menu:getPageNumber(item.idx)~=menu.page then return end
                if item.batch then load(shown,item.batch);return end
                if item.unavailable then
                    local guidance=_('Restore the translated EPUB at its saved location, or download its translation again from the original book.')
                    local details,buttons
                    if item.recover then
                        guidance=_('If you moved this copy, choose its new location.')
                        local selected=page_generation
                        buttons={{{text=_('Find moved translated copy'),callback=function()
                            if not active() or not Popup.current(view,menu) or not Popup.current(menu,details)
                                or page_generation~=selected or menu.item_table[item.idx]~=item then return end
                            Popup.close(menu)
                            return find_moved(item.recover)
                        end}}}
                    end
                    details=require('ui/widget/textviewer'):new{title=item.text,
                        text=item.saved_path and item.saved_path..'\n\n'..guidance or guidance,
                        add_default_buttons=buttons~=nil,buttons_table=buttons}
                    return Popup.show(menu,details)
                end
                local copy=item.copy
                if not copy then return end
                local selected=page_scope()
                work(menu,selected,function() return selection(host,account,copy) end,function(found)
                    if type(found)~='table' or type(found.path)~='string' or type(found.stamp)~='string'
                        or Open.stamp(found.path)~=found.stamp then unavailable(host);return end
                    M.open_verified(host,account,scope,found,selected)
                end)
            end,
        })
        if not menu then return end
        local goto_page=menu.onGotoPage
        menu.onGotoPage=function(widget,page,...)
            if widget.page~=page then
                page_generation=page_generation+1
                Open.cancel(host,widget);Popup.close(widget)
            end
            return goto_page(widget,page,...)
        end
        local closed=menu.onCloseWidget
        menu.onCloseWidget=function(widget,...)
            widget._shelf_closed=true
            Open.cancel(host,widget)
            Popup.close(widget)
            if closed then return closed(widget,...) end
        end
        menu.onLeftButtonTap=function()
            if not idle() then return true end
            local dialog
            local function submit(value)
                if not active() or not Popup.current(view,menu) or not Popup.current(menu,dialog) then return end
                local query=Query.trim(value)
                if not Text.valid(query,1024,true) then host:showInfo(_('Search text is too long or invalid.'));return end
                Popup.close(menu)
                if query==shown.query then return end
                local next_state=query=='' and browse or {query=query,cursors={},positions={}}
                load(next_state,next_state.batch or 1)
            end
            dialog=require('ui/widget/inputdialog'):new{
                title=_('Find downloaded translations'),input=shown.query,input_type='text',buttons={{
                    {text=_('Clear'),callback=function() submit('') end},
                    {text=_('Search'),is_enter_default=true,callback=function() submit(dialog:getInputText()) end},
                    {text=_('Cancel'),id='close',callback=function()
                        if Popup.current(menu,dialog) then Popup.close(menu) end
                    end},
                }},
            }
            return Popup.show(menu,dialog,function(widget) host:showInputDialog(widget) end)
        end
        Popup.show(view,menu,function() end)
    end
    load=function(state,batch)
        if not idle() then return end
        if shown then
            local focus=menu:getFocusItem()
            shown.positions[shown.batch]={page=menu.page,key=focus and focus.entry and focus.entry.key}
        end
        local before,query=state.cursors[batch],state.query
        return work(menu or view,page_scope(),function() return scan(host,account,before,query) end,function(result)
            if type(result)~='table' or type(result.copies)~='table' then
                unavailable(host);return
            end
            render(result,state,batch)
        end)
    end
    return load(browse,1)
end

return M
