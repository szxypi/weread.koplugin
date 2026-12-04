-- Preserve paths and order from a verified catalog before its task is removed.
-- Link paths keep every chapter to detect ambiguous paths, independently of order.
local Access=require('weread.lib.read_access')
local BookLinks=require('weread.lib.book_link_paths')
local Content=require('weread.lib.content')
local Crypto=require('weread.lib.crypto')
local Identity=require('weread.lib.book_file_identity')
local MAX_CHAPTERS=require('weread.lib.chapter_catalog').MAX_CHAPTERS
local M={}

local function dense(value,maximum)
    if type(value)~='table' or #value>maximum then return false end
    local count=0
    for key in pairs(value) do
        if type(key)~='number' or key%1~=0 or key<1 or key>#value then return false end
        count=count+1
    end
    return count==#value
end

local function project_links(chapters)
    if not dense(chapters,MAX_CHAPTERS) or #chapters==0 then return end
    local rows,seen={},{}
    local known_paths=0
    for index,chapter in ipairs(chapters) do
        local uid=type(chapter)=='table' and Access.book_id(chapter.chapterUid or chapter.chapterId)
        if not uid or seen[uid] or chapter.files~=nil and not dense(chapter.files,2048) then return end
        for _,path in ipairs(chapter.files or {}) do if type(path)~='string' then return end end
        local paths=BookLinks.explicit_paths(chapter)
        for _,path in ipairs(paths) do if #path>4096 then return end end
        table.sort(paths)
        known_paths=known_paths+#paths
        rows[index],seen[uid]={chapterUid=uid,files=paths},true
    end
    if known_paths==0 then return end
    table.sort(rows,function(a,b) return a.chapterUid<b.chapterUid end)
    local segments={}
    for index,row in ipairs(rows) do segments[index]=row.chapterUid..'\0'..table.concat(row.files,'\0') end
    return rows,Crypto.sha256_hex(table.concat(segments,'\n'))
end

local function project_order(chapters)
    if not dense(chapters,MAX_CHAPTERS) or #chapters==0 then return end
    local rows,segments,seen={},{},{}
    for index,chapter in ipairs(chapters) do
        if type(chapter)~='table' then return end
        local uid=Access.book_id(chapter.chapterUid)
        local ordinal=chapter.chapterIdx
        if not uid or seen[uid] or ordinal~=nil and (type(ordinal)~='number' or ordinal<0
            or ordinal>1000000 or ordinal%1~=0) then return end
        seen[uid]=true
        rows[index]={chapterUid=uid,chapterIdx=ordinal}
        segments[index]=uid..':'..(ordinal~=nil and string.format('%d',ordinal) or '')
    end
    return rows,Crypto.sha256_hex(table.concat(segments,'\n')),seen
end

function M.path(host,book,version)
    local account=host.library_db and host.library_db:accountKey()
    local id=book and Access.display_book_id(book.book_id or book.bookId)
    if not id or type(account)~='string' or #account~=20 or not account:match('^[0-9a-f]+$')
        or type(version)~='number' or Identity.version(version)==0
        or book._library_account_key and book._library_account_key~=account then return end
    local root=Content.book_resolved_dir(host.settings,id,book):gsub('/+$','')
    if root:match('/([^/]+)$')~=id then return end
    return root..'/.weread-link-paths-'..account..'-v'..version..'.json',id,account
end

local function read(path,id,account,version)
    local value=Content.load_retained_link_catalog(path)
    if not value or value.schema~=1 or value.book_id~=id or value.account~=account or value.version~=version then return end
    return value
end

local function links(value)
    if value.conflict==true then return end
    local rows,digest=project_links(value.chapters)
    if digest and digest==value.sha256 then return rows,digest end
end

local function order(value)
    if value.order_conflict==true then return end
    local rows,digest,ids=project_order(value.order)
    if digest and digest==value.order_sha256 then return rows,digest,ids end
end

local function different_chapters(link_rows,order_rows,ids)
    if not link_rows or not order_rows then return false end
    if #link_rows~=#order_rows then return true end
    for _,row in ipairs(link_rows) do
        if not ids[row.chapterUid] then return true end
    end
    return false
end

function M.preserve(host,book,version,chapters,position_catalog,current)
    local path,id,account=M.path(host,book,version)
    if not path then return true end
    local link_rows,link_digest=project_links(chapters)
    local order_rows,order_digest,ids=project_order(position_catalog)
    if not link_rows and not order_rows then return true end
    local saved=read(path,id,account,version) or {}
    local old_links,old_link_digest=links(saved)
    local old_order,old_order_digest,old_ids=order(saved)
    local membership_conflict=different_chapters(old_links,order_rows,ids) or different_chapters(link_rows,old_order,old_ids)
    local value={schema=1,book_id=id,account=account,version=version}
    if saved.conflict==true or membership_conflict or link_digest and old_link_digest and link_digest~=old_link_digest then
        value.conflict=true
    else
        value.chapters,value.sha256=link_rows or old_links,link_digest or old_link_digest
    end
    if saved.order_conflict==true or membership_conflict or order_digest and old_order_digest and order_digest~=old_order_digest then
        value.order_conflict=true
    else
        value.order,value.order_sha256=order_rows or old_order,order_digest or old_order_digest
    end
    if not current() then return false end
    return Content.save_retained_link_catalog(path,value)
end

local function load_snapshot(host,book,version,stamp,kind)
    local path,id,account=M.path(host,book,version)
    if not path or version>=Identity.version(book.bookVersion) then return end
    local before=stamp(path)
    local value=before and read(path,id,account,version)
    if not value then return end
    return value,{kind=kind,path=path,stamp=before,version=version,previous_version=true,account=account}
end

function M.snapshot(host,book,version,source_uid,stamp)
    local value,source=load_snapshot(host,book,version,stamp,'retained_links')
    if not value then return end
    local rows,digest=links(value)
    if not rows or stamp(source.path)~=source.stamp then return end
    for _,row in ipairs(rows) do
        if row.chapterUid==source_uid and #row.files>0 then return rows,digest,source end
    end
end

function M.order(host,book,version,stamp)
    local value,source=load_snapshot(host,book,version,stamp,'retained_order')
    if not value then return end
    local rows=order(value)
    if rows and stamp(source.path)==source.stamp then return rows,source end
end

function M.current(host,book,snapshot,stamp)
    local path,_,account=M.path(host,book,snapshot.version)
    return path and snapshot.version<Identity.version(book.bookVersion) and path==snapshot.path
        and account==snapshot.account and type(snapshot.stamp)=='string' and stamp(path)==snapshot.stamp
end

return M
