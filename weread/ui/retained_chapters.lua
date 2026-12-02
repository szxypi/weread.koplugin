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

local function verify(book,id,uid,path)
    local before=stamp(path)
    if not before then return end
    local proof=Claims.inspect({book_id=id,cached_chapters={[uid]=path}},path,nil,true)
    local version=proof.book_version
    local member=proof.rendered_paths and proof.rendered_paths.chapter
    if proof.kind~='single' or proof.uid~=uid or not version or version==0
        or version>=Identity.version(book.bookVersion) or not member then return end
    if not Archive.verify_members(path,{
        ['META-INF/container.xml']={maximum=1024*1024,validate=nonempty},
        [member]={maximum=Archive.MAX_MEMBER_BYTES,validate=nonempty},
    },true) or stamp(path)~=before then return end
    return {path=path,uid=uid,version=version,stamp=before,file_id=proof.file_id,opf_hash=proof.opf_hash}
end

local function scan(book,id,current,first)
    local rows={}
    if not book or Identity.version(book.bookVersion)==0 or type(book.annotation_documents)~='table' then return rows end
    local cache={}
    for path,registered in pairs(book.annotation_documents) do
        local uid=Access.book_id(Claims.retained_uid(book,path,cache))
        if uid then
            if not current() then return {} end
            local row=verify(book,id,uid,path)
            if row then
                if first then return true end
                local chapter=registered.chapters[1]
                local title=chapter.title
                row.title=type(title)=='string' and title~='' and #title<=2048 and not title:find('[%z%c]') and title
                    or T(_('Chapter ID %1'),uid)
                local order=tonumber(chapter.chapterIdx)
                row.order=order and order>=0 and order<=1000000 and order%1==0 and order or nil
                rows[#rows+1]=row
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

function M.present(book,id,account,current)
    return account_matches(book,account) and scan(book,id,current,true)==true
end

function M.show(host,id,owner,current)
    local account=host.library_db:accountKey()
    local function load_book()
        local book=Access.load_cached_book(host.settings,id)
        if account_matches(book,account) then return book end
    end
    local function waiting()
        return not host._weread_suspended and current() and Popup.current(owner,nil)
    end
    local unavailable='The downloaded chapter is unavailable or could not be verified.'
    return Open.start(host,owner,waiting,function()
        return scan(load_book(),id,waiting)
    end,function(rows)
        if type(rows)~='table' then host:showInfo(_('Could not load downloaded chapters.'));return end
        local menu
        local labels,ordinals={},{}
        for _,row in ipairs(rows) do
            local key=row.version..'\0'..row.title
            labels[key]=(labels[key] or 0)+1
        end
        for index,row in ipairs(rows) do
            local key=row.version..'\0'..row.title
            row.row,row.text,row.mandatory=index,row.title,T(_('Version %1'),row.version)
            if labels[key]>1 then
                row.text=row.text..' · '..T(_('Chapter ID %1'),row.uid)
                local copy=key..'\0'..row.uid
                ordinals[copy]=(ordinals[copy] or 0)+1
                if ordinals[copy]>1 then row.text=row.text..' · '..T(_('Copy %1'),ordinals[copy]) end
            end
        end
        menu=host:showList(_('Earlier EPUB copies'),rows,_('No verified chapters are available to read offline.'),{
            subtitle=_('Reading position is saved for this copy.'),
            on_choice=function(row)
                if not menu or type(row)~='table' or rows[row.row]~=row then return end
                local page=menu.page
                local function selected()
                    return not host._weread_suspended and current() and Popup.current(owner,menu)
                        and menu.page==page and rows[row.row]==row
                end
                local function registered(book)
                    return book and row.version<Identity.version(book.bookVersion)
                        and Claims.retained_copy(book,row.path,row.uid) and stamp(row.path)==row.stamp
                end
                if not selected() then return end
                Open.start(host,menu,selected,function()
                    local book=load_book()
                    if registered(book) then return verify(book,id,row.uid,row.path) end
                end,function(copy)
                    if copy and copy.version==row.version and copy.file_id==row.file_id and copy.opf_hash==row.opf_hash
                        and copy.stamp==row.stamp and registered(load_book()) then
                        -- Enter as this file's retained reader, independent of the shelf resume.
                        host:openFile(row.path)
                    else host:showInfo(_(unavailable)) end
                end,{max_bytes=65536})
            end,
        })
        if not menu then return end
        local closing=menu.onCloseWidget
        menu.onCloseWidget=function(widget,...)
            Open.cancel(host,widget)
            if closing then return closing(widget,...) end
        end
        Popup.show(owner,menu,function() end)
    end,{message=_('Loading downloaded chapters…\nTap or press a key to cancel.')})
end

return M
