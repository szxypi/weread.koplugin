-- Registered earlier EPUBs can outlive both the download and its catalog.
local Access=require('weread.lib.read_access')
local Archive=require('weread.lib.source_archive')
local Claims=require('weread.lib.chapter_cache_claim')
local Identity=require('weread.lib.book_file_identity')
local Open=require('weread.ui.cached_chapter_open')
local Popup=require('weread.ui.shelf_popup')
local Position=require('weread.lib.reader_position')
local Util=require('weread.lib.plugin_util')
local _,T=Util.tr,Util.T
local M={}

local function account_matches(book,account)
    if not book or not account then return false end
    local owner=book._library_account_key or book.home_recent_account or book.recent_read_account
    return not owner or owner==account
end

local function stamp(path)
    if type(path)=='string' and #path<=4096 and path:lower():match('%.epub$') and not path:find('[%z%c]') then
        return Open.stamp_info(require('libs/libkoreader-lfs').symlinkattributes(path))
    end
end

local function nonempty(bytes) return bytes~='' end

local function verify(book,id,uid,path,expected_version)
    local before=stamp(path)
    if not before then return end
    local proof=Claims.inspect({book_id=id,cached_chapters={[uid]=path}},path,nil,true)
    local version=proof.book_version
    local member=proof.rendered_paths and proof.rendered_paths.chapter
    if proof.kind~='single' or proof.uid~=uid or not version or version==0
        or version>=Identity.version(book.bookVersion) or expected_version and expected_version~=version
        or not member then return end
    if not Archive.verify_members(path,{
        ['META-INF/container.xml']={maximum=1024*1024,validate=nonempty},
        [member]={maximum=Archive.MAX_MEMBER_BYTES,validate=nonempty},
    },true) or stamp(path)~=before then return end
    return {path=path,uid=uid,version=version,stamp=before,file_id=proof.file_id,opf_hash=proof.opf_hash}
end

local function scan(book,id,current,first,version,chapter_uid)
    local rows={}
    if not book or Identity.version(book.bookVersion)==0 then return rows end
    local cache,seen={},{}
    local documents=type(book.annotation_documents)=='table' and book.annotation_documents or {}
    local function candidate(path,uid)
        if not uid or (chapter_uid and uid~=chapter_uid) or seen[path] then return end
        seen[path]=true
        local row=verify(book,id,uid,path,version)
        if not row or first then return row end
        local registered=documents[path]
        local chapter=type(registered)=='table' and type(registered.chapters)=='table' and registered.chapters[1]
        if type(chapter)~='table' or Access.book_id(chapter.chapterUid or chapter.chapterId)~=uid then chapter=nil end
        local title=chapter and chapter.title
        row.title=type(title)=='string' and #title<=2048 and not title:find('[%z%c]') and title or ''
        local order=chapter and tonumber(chapter.chapterIdx)
        row.order=order and order>=0 and order<=1000000 and order%1==0 and order or nil
        rows[#rows+1]=row
    end
    for path in pairs(documents) do
        if not current() then return {} end
        local uid=Access.book_id(Claims.retained_uid(book,path,cache))
        if candidate(path,uid) and first then return true end
    end
    -- The exact edition comes from the reader. A metadata refresh may
    -- already know a newer version while the saved paths still point here.
    if version and type(book.cached_chapters)=='table' then
        for key,path in pairs(book.cached_chapters) do
            if not current() then return {} end
            local uid=Access.book_id(key)
            if uid and (not chapter_uid or uid==chapter_uid) and type(path)=='string'
                and path~=book.cached_full_book and not Claims.shared(book,path,cache) then
                candidate(path,uid)
            end
        end
    end
    table.sort(rows,function(a,b)
        if a.version~=b.version then return a.version>b.version end
        if a.order~=b.order then return (a.order or math.huge)<(b.order or math.huge) end
        if a.uid~=b.uid then return #a.uid<#b.uid or #a.uid==#b.uid and a.uid<b.uid end
        return a.path<b.path
    end)
    return rows
end

local function chapter_title(row)
    return row.title~='' and row.title or T(_('Chapter ID %1'),row.uid)
end

function M.present(book,id,account,current)
    return account_matches(book,account) and scan(book,id,current,true)==true
end

function M.list(book,id,account,current,version)
    local rows=account_matches(book,account) and scan(book,id,current,false,version) or {}
    for _,row in ipairs(rows) do row.title=chapter_title(row) end
    return rows
end

function M.may_have_copies(host,book)
    return host.client and book and Identity.version(book.bookVersion)>0
        and type(book.annotation_documents)=='table' and next(book.annotation_documents)~=nil
        and account_matches(book,host.library_db and host.library_db:accountKey())
end

function M.open(host,id,copy,current,options)
    if not current() then return false end
    local settings,library,reader=host.settings,host.library_db,host.ui
    local account=library:accountKey()
    local scope=settings.get_auth_scope and settings:get_auth_scope()
    local auth_epoch=settings:get('auth_epoch',0)
    local session,epoch=host._reader_session_gen,host.discovery_epoch or 0
    local document=reader and reader.document
    local file=document and document.file
    local function viewport()
        return Position.snapshot(document,reader and reader.view and reader.view.view_mode)
    end
    local opening=viewport()
    local function source_current(closed)
        return not host._weread_suspended and host.settings==settings and host.library_db==library and host.ui==reader
            and (reader and reader.document)==document and (not document or document.file==file)
            and host._reader_session_gen==session and library:accountKey()==account
            and settings:get('auth_epoch',0)==auth_epoch and (not scope or settings:auth_scope_matches(scope))
            and (host.discovery_epoch or 0)==epoch+(closed and 1 or 0)
            and (not opening or Position.same_view(opening,viewport()))
            and (not closed or not (host.shelf_view or host._book_detail_view or host._saved_chapter_menu
                or host._cached_chapter_open))
    end
    local function load_book()
        local book=options.load_book()
        if account_matches(book,account) and copy.version<Identity.version(book.bookVersion) then return book end
    end
    local function registered(book,target)
        return book and Claims.earlier_single(book,target.path,copy.version)==copy.uid and stamp(target.path)==target.stamp
    end
    local function unavailable(reason)
        if options.on_unavailable then return options.on_unavailable(reason) end
        host:showInfo(_('The downloaded chapter is unavailable or could not be verified.'))
        return false
    end
    return Open.start(host,options.owner,current,function()
        local book=load_book()
        if not book then return end
        if copy.path then
            if registered(book,copy) then return verify(book,id,copy.uid,copy.path,copy.version) end
        else
            -- A catalog can identify a chapter without identifying a
            -- particular reading copy. Leave multiple copies to the picker.
            local matches=scan(book,id,current,false,copy.version,copy.uid)
            if #matches==1 then return matches[1] end
        end
    end,function(ready)
        if not ready or ready.uid~=copy.uid or ready.version~=copy.version
            or copy.path and (ready.path~=copy.path or ready.stamp~=copy.stamp)
            or copy.file_id and ready.file_id~=copy.file_id or copy.opf_hash and ready.opf_hash~=copy.opf_hash
            or not registered(load_book(),ready) then
            return unavailable()
        end
        -- Closing the picker may flush settings or invoke another callback.
        -- Keep the exact copy checked by the worker bound to this selection.
        local function dispatch_guard(closed)
            if not source_current(closed) or not closed and not current() then return false end
            local book=load_book()
            if registered(book,ready) then return true end
            if not closed or options.owner==reader then
                unavailable('changed')
            else
                if options.restore_browse then options.restore_browse(book) end
                host:showInfo(_('The downloaded chapter is unavailable or could not be verified.'))
            end
            return false
        end
        if document and document.file==ready.path then
            local identity=Identity.read_document(document,id)
            if not Open.active_file_stamp(host,ready.path,ready.stamp) or not ready.file_id or ready.file_id==''
                or identity.file_id~=ready.file_id or identity.book_version~=ready.version then
                return unavailable('changed')
            end
            if not dispatch_guard(false) then return false end
            host:closeWeReadUI()
            return dispatch_guard(true)
        else
            return host:openFile(ready.path,nil,nil,nil,{dispatch_guard=dispatch_guard})~=false
        end
    end,{max_bytes=65536})
end

function M.show(host,id,owner,current,options)
    options=options or {}
    local account=host.library_db:accountKey()
    local function load_book()
        local book=Access.load_cached_book(host.settings,id)
        if account_matches(book,account) then return book end
    end
    local function live()
        return not host._weread_suspended and current() and host.library_db:accountKey()==account
    end
    local function waiting()
        return live() and Popup.current(owner,nil)
    end
    return Open.start(host,owner,waiting,function()
        return scan(load_book(),id,waiting)
    end,function(rows)
        if options.on_empty and (type(rows)~='table' or #rows==0) then
            options.on_empty()
            return true
        end
        if type(rows)~='table' then host:showInfo(_('Could not load downloaded chapters.'));return end
        local Search=require('weread.ui.chapter_search')
        local filter=Search.title_filter(rows,nil,true)
        local menu,unfiltered_position
        local page_generation=0
        local query=''
        local subtitle=options.subtitle or _('Reading position is saved for this copy.')
        local function active()
            return menu and not menu._shelf_closed and live() and Popup.current(owner,menu)
        end
        local labels,ordinals={},{}
        for _,row in ipairs(rows) do
            local key=row.version..'\0'..chapter_title(row)
            labels[key]=(labels[key] or 0)+1
        end
        for index,row in ipairs(rows) do
            local title=chapter_title(row)
            local key=row.version..'\0'..title
            row.row,row.chapter_uid,row.text,row.mandatory=index,row.uid,title,T(_('Version %1'),row.version)
            if labels[key]>1 then
                row.text=row.text..' · '..T(_('Chapter ID %1'),row.uid)
                local copy=key..'\0'..row.uid
                ordinals[copy]=(ordinals[copy] or 0)+1
                if ordinals[copy]>1 then row.text=row.text..' · '..T(_('Copy %1'),ordinals[copy]) end
            end
        end
        menu=host:showList(_('Earlier EPUB copies'),rows,_('No verified chapters are available to read offline.'),{
            left_icon='appbar.search',subtitle=subtitle,
            on_choice=function(row)
                if not active() or menu._shelf_popup or type(row)~='table'
                    or rows[row.row]~=row or menu.item_table[row.idx]~=row then return end
                Search.cancel(host,menu)
                local page,items,generation=menu.page,menu.item_table,page_generation
                local function selected()
                    return active() and not menu._shelf_popup and menu.item_table==items
                        and page_generation==generation and menu.page==page and menu:getPageNumber(row.idx)==page
                end
                local shelf=host.shelf_view
                local return_downloads=shelf and shelf._capture_download_return and shelf:_capture_download_return()
                local detail=owner==host._book_detail_view
                return M.open(host,id,row,selected,{owner=menu,load_book=load_book,restore_browse=function(book)
                    if return_downloads then return_downloads() end
                    if detail and book then host:showBookMenu(book) end
                end})
            end,
        })
        if not menu then return end
        local goto_page=menu.onGotoPage
        menu.onGotoPage=function(widget,page,...)
            if widget.page~=page then
                page_generation=page_generation+1
                Open.cancel(host,widget)
            end
            return goto_page(widget,page,...)
        end
        menu.onLeftButtonTap=function()
            if not active() or menu._shelf_popup then return true end
            Open.cancel(host,menu)
            Search.prompt(host,menu,query,active,filter,function(value,indices)
                if query=='' then
                    local focus=menu:getFocusItem()
                    unfiltered_position={first=menu:getFirstVisibleItemIndex(),focus=focus and focus.entry and focus.idx}
                end
                query=value
                local items,position=rows,nil
                if query=='' then
                    position=unfiltered_position
                    unfiltered_position=nil
                else
                    items={}
                    for _,index in ipairs(indices or {}) do items[#items+1]=rows[index] end
                    if #items==0 then items[1]={text=_('No matching chapters.'),select_enabled=false} end
                end
                menu.subtitle=query~='' and T(_('Chapter filter: %1'),query) or subtitle
                menu.itemnumber=position and position.focus
                menu:switchItemTable(nil,items,position and (position.focus or position.first),nil,menu.subtitle)
                menu.itemnumber=nil
            end)
            return true
        end
        local closing=menu.onCloseWidget
        menu.onCloseWidget=function(widget,...)
            widget._shelf_closed=true
            Search.cancel(host,widget)
            Open.cancel(host,widget)
            Popup.close(widget)
            if closing then return closing(widget,...) end
        end
        Popup.show(owner,menu,function() end)
    end,{message=_('Loading downloaded chapters…\nTap or press a key to cancel.'),
        shelf_owner=host.shelf_view==owner and owner or nil})
end

function M.offer(host,book,owner,current,on_empty)
    if not owner or not M.may_have_copies(host,book) then return false end
    local id=Access.display_book_id(book.book_id or book.bookId)
    if not id then return false end
    local detail=host._book_detail_view==owner
    local scope=require('weread.ui.page_scope').capture(host,owner,detail and '_book_detail_view')
    return M.show(host,id,owner,function()
        return (not detail or not owner._detail_closed) and scope() and (not current or current())
    end,{
        on_empty=on_empty,
        subtitle=_('Current edition unavailable. Choose a saved earlier copy.'),
    })
end

return M
