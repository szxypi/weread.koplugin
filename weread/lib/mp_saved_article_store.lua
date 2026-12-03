-- Locate downloads in the same account even if the displayed catalog changes.
local Identity=require('weread.lib.mp_cache_identity')
local Accounts=require('weread.lib.shelf_membership_write')
local Text=require('weread.lib.utf8_text')
local M={}
local RECENT='recent_downloaded_mp_article'
local RECENT_BY_BOOK=RECENT..':'

local function recent_entry(value,account)
    return type(value)=='table' and value.schema==1 and value.account==account
        and Accounts.is_account(value.book_id) and type(value.key)=='string' and #value.key==64
        and value.key:match('^[a-f0-9]+$') and type(value.path)=='string' and #value.path<=4096
        and value.path:sub(1,1)=='/' and not value.path:find('[%z%c]')
        and type(value.stamp)=='string' and #value.stamp<=160 and value.stamp:match('^[%d:%-]+$')
end

function M.recent(library,account,book_id)
    if not account or not library.getProfileState or library:accountKey()~=account
        or book_id~=nil and not Accounts.is_account(book_id) then return end
    local name=book_id and RECENT_BY_BOOK..book_id or RECENT
    local value=library:getProfileState(name)
    -- Before the per-group entries existed the global row only proved one group.
    if book_id and value==nil and library:accountKey()==account then value=library:getProfileState(RECENT) end
    if library:accountKey()==account and recent_entry(value,account)
        and (not book_id or value.book_id==book_id) then return value end
end

function M.remember(library,account,book_id,key,path,stamp)
    if not account or not library.putProfileState or library:accountKey()~=account then return end
    local value={schema=1,account=account,book_id=book_id,key=key,path=path,stamp=stamp}
    if recent_entry(value,account) then return library:putProfileState(RECENT,value,RECENT_BY_BOOK..book_id) end
end

function M.is_recent(library,account,book_id,proof)
    local recent=M.recent(library,account,book_id)
    return recent~=nil and recent.key==proof.key and recent.path==proof.path and recent.stamp==proof.stamp
end

local function identifier(value)
    if type(value)=='number' and value>=0 and value<=9007199254740991 and value%1==0 then
        return value==0 and '0' or string.format('%.0f',value)
    end
    return type(value)=='string' and #value<=512 and not value:find('[%z%c%s]') and value or ''
end

local function title(value)
    return Text.valid(value,4096,true) and value or ''
end

function M.record(library,account,book,article,published_key)
    if not account or library:accountKey()~=account then return false end
    local id=book.book_id or book.bookId
    local key=Accounts.is_account(id) and Identity.key(book,article)
    if not key or key~=published_key then return false end
    local db=library:open()
    if not db then return false end
    local stmt
    local ok=pcall(function()
        db:exec([[CREATE TABLE IF NOT EXISTS saved_mp_articles (
            cache_key TEXT PRIMARY KEY, book_id TEXT NOT NULL, book_title TEXT NOT NULL,
            review_id TEXT NOT NULL, original_id TEXT NOT NULL, source_id TEXT NOT NULL,
            title TEXT NOT NULL, date INTEGER NOT NULL)]])
        db:exec('CREATE INDEX IF NOT EXISTS saved_mp_articles_book ON saved_mp_articles (book_id)')
        local date=tonumber(article.createTime)
        date=date and date>=0 and date<=4102444800 and date%1==0 and date or 0
        assert(library:accountKey()==account)
        stmt=db:prepare([[INSERT INTO saved_mp_articles
            (cache_key,book_id,book_title,review_id,original_id,source_id,title,date)
            VALUES (?,?,?,?,?,?,?,?) ON CONFLICT(cache_key) DO UPDATE
            SET book_title=excluded.book_title,title=excluded.title,date=excluded.date]])
        stmt:bind(key,id,title(book.title),identifier(article.reviewId),identifier(article.originalId),
            identifier(article.bookId),title(article.title),date):step()
    end)
    if stmt then pcall(stmt.close,stmt) end
    pcall(db.close,db)
    return ok
end

function M.list(library,account,id,key)
    if not account or library:accountKey()~=account then return end
    if id and not Accounts.is_account(id) then return end
    if key and (not id or type(key)~='string' or #key~=64 or not key:match('^[a-f0-9]+$')) then return end
    local db=library:openRead()
    if not db then
        local path=library:databasePath()
        if path then
            local _,_,reason=require('libs/libkoreader-lfs').attributes(path)
            if reason==2 then return {} end
        end
        return
    end
    local stmt
    local ok,groups=pcall(function()
        if not db:rowexec("SELECT 1 FROM sqlite_master WHERE type='table' AND name='saved_mp_articles'") then return {} end
        stmt=db:prepare([[SELECT cache_key,book_id,book_title,review_id,original_id,source_id,title,date
            FROM saved_mp_articles]]..(id and ' WHERE book_id=?' or '')..(key and ' AND cache_key=?' or '')
            ..' ORDER BY rowid DESC')
        if key then stmt:bind(id,key) elseif id then stmt:bind(id) end
        local result={}
        local row=stmt:step()
        while row do
            local book_id,book_title=row[2],title(row[3])
            local article={reviewId=row[4],originalId=row[5],bookId=row[6],title=title(row[7]),createTime=tonumber(row[8])}
            if Accounts.is_account(book_id) and Identity.key({book_id=book_id},article)==row[1] then
                local group=result[book_id] or {title=book_title,articles={}}
                result[book_id]=group
                if #group.articles<Identity.MAX_CATALOG then group.articles[#group.articles+1]=article end
            end
            row=stmt:step()
        end
        return result
    end)
    if stmt then pcall(stmt.close,stmt) end
    pcall(db.close,db)
    if ok and library:accountKey()==account then return groups end
end

function M.has(library,account,id,key)
    if not account or not id or not key then return false end
    local groups=M.list(library,account,id,key)
    return groups and groups[id] and #groups[id].articles==1 or false
end

-- Exact imported links can identify a saved article even before a download
-- was registered. Callers still have to verify its on-disk identity marker.
function M.candidates(library,account,id,key)
    local groups=M.list(library,account,id,key)
    if not groups or key and groups[id] then return groups end
    local imports=require('weread.lib.mp_link_store').list_saved(library,account)
    if not imports then return end
    for _,row in ipairs(imports) do
        if not id or id==row.book_id then
            local article={bookId=row.book_id,reviewId=row.review_id,title=row.title}
            if not key or Identity.key({book_id=row.book_id},article)==key then
                local group=groups[row.book_id] or {articles={}}
                groups[row.book_id]=group
                group.articles[#group.articles+1]=article
            end
        end
    end
    return groups
end

return M
