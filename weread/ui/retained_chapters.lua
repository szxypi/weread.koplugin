-- Registered earlier EPUBs can outlive both the download and its catalog.
local Access=require('weread.lib.read_access')
local Archive=require('weread.lib.source_archive')
local Claims=require('weread.lib.chapter_cache_claim')
local Identity=require('weread.lib.book_file_identity')
local Open=require('weread.ui.cached_chapter_open')
local Popup=require('weread.ui.shelf_popup')
local Util=require('weread.lib.plugin_util')
local _,T=Util.tr,Util.T
local M={}

local function account_matches(book,account)
    if not book or not account then return false end
    local owner=book._library_account_key or book.home_recent_account or book.recent_read_account
    return not owner or owner==account
end

local function stamp(path)
    if type(path)=='string' and #path<=4096 and path:lower():match('%.epub$') and not path:find('[%z%c]')
        and require('libs/libkoreader-lfs').symlinkattributes(path,'mode')=='file' then
        return Open.stamp(path)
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

function M.active_file_matches(host,path)
    local opened=host._weread_opened_epub
    return opened and host.ui and opened.document==host.ui.document and opened.path==path
        and Open.matches_opened_file(path,opened.stamp)
end

function M.open(host,id,copy,current,options)
    if not current() then return false end
    local account=host.library_db:accountKey()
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
        local document=host.ui and host.ui.document
        if document and document.file==ready.path then
            local identity=Identity.read_document(document,id)
            if not M.active_file_matches(host,ready.path) or not ready.file_id or ready.file_id==''
                or identity.file_id~=ready.file_id or identity.book_version~=ready.version then
                return unavailable('changed')
            end
            host:closeWeReadUI()
        else
            host:openFile(ready.path)
        end
        return true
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
                local page,items=menu.page,menu.item_table
                local function selected()
                    return active() and not menu._shelf_popup and menu.item_table==items
                        and menu.page==page and menu:getPageNumber(row.idx)==page
                end
                return M.open(host,id,row,selected,{owner=menu,load_book=load_book})
            end,
        })
        if not menu then return end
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
