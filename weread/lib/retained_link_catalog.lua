-- Preserve only original paths and chapter IDs from a verified older catalog.
-- The complete set is needed to detect paths shared by more than one chapter.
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

local function project(chapters)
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
    if value.conflict==true then return nil,nil,true end
    local rows,digest=project(value.chapters)
    if digest and digest==value.sha256 then return rows,digest end
end

function M.preserve(host,book,version,chapters,current)
    local path,id,account=M.path(host,book,version)
    if not path then return true end
    local rows,digest=project(chapters)
    if not rows then return true end
    local _,saved,conflict=read(path,id,account,version)
    if not current() then return false end
    local value={schema=1,book_id=id,account=account,version=version}
    if conflict or saved and saved~=digest then value.conflict=true
    else value.chapters,value.sha256=rows,digest end
    return Content.save_retained_link_catalog(path,value)
end

function M.snapshot(host,book,version,source_uid,stamp)
    local path,id,account=M.path(host,book,version)
    if not path or version>=Identity.version(book.bookVersion) then return end
    local before=stamp(path)
    if not before then return end
    local rows,digest=read(path,id,account,version)
    if not rows or stamp(path)~=before then return end
    for _,row in ipairs(rows) do
        if row.chapterUid==source_uid and #row.files>0 then
            return rows,digest,{kind='retained_links',path=path,stamp=before,version=version,
                previous_version=true,account=account}
        end
    end
end

function M.current(host,book,snapshot,stamp)
    local path,_,account=M.path(host,book,snapshot.version)
    return path and snapshot.version<Identity.version(book.bookVersion) and path==snapshot.path
        and account==snapshot.account and type(snapshot.stamp)=='string' and stamp(path)==snapshot.stamp
end

return M
