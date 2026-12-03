-- Explicit, read-only coverage checks for WeRead EPUB downloads.
local Archive=require('weread.lib.source_archive')
local Claims=require('weread.lib.chapter_cache_claim')
local Catalog=require('weread.lib.cached_catalog_snapshot')
local Context=require('weread.lib.reader_context')
local Identity=require('weread.lib.book_file_identity')
local Open=require('weread.ui.cached_chapter_open')
local Popup=require('weread.ui.shelf_popup')
local Protocol=require('weread.lib.protocol')
local Text=require('weread.lib.utf8_text')
local Util=require('weread.lib.plugin_util')
local _,T=Util.tr,Util.T
local MAX_CHAPTERS=require('weread.lib.chapter_catalog').MAX_CHAPTERS
local M={}

local function epub(path)
    return type(path)=='string' and #path<=4096 and path:sub(-5):lower()=='.epub' and not path:find('[%z%c]')
end

local function chapter_id(value)
    local ok,id=pcall(Context.identifier,value,true)
    if ok then return id end
end

local function display_title(title)
    if not Text.valid(title,1024) then return end
    local short=Protocol.utf8_substr(title,64)
    return short==title and title or short..'…'
end

local function catalog_rows(catalog)
    if type(catalog)~='table' or #catalog<1 or #catalog>MAX_CHAPTERS then return end
    local rows,by_id={},{}
    for index in pairs(catalog) do
        if type(index)~='number' or index%1~=0 or index<1 or index>#catalog then return end
    end
    for index=1,#catalog do
        local chapter=catalog[index]
        local uid=type(chapter)=='table' and chapter_id(chapter.chapterUid or chapter.chapterId)
        if not uid or by_id[uid] or chapter.chapterUid and chapter.chapterId
            and chapter_id(chapter.chapterId)~=uid then return end
        local row={id=uid,title=display_title(chapter.title),status=0}
        rows[index],by_id[uid]=row,row
    end
    return rows,by_id
end

local function inspect(host,book,current)
    local catalog,reference=Catalog.read(host,book,Open.stamp,true)
    if not reference then return end
    local rows,by_id=catalog_rows(catalog)
    local has_catalog=rows~=nil
    rows,by_id=rows or {},by_id or {}
    local files,order,full_paths={},{},{}
    local function file(path)
        if not epub(path) then return end
        if not files[path] then
            files[path]={mapped={}}
            order[#order+1]=path
        end
        return files[path]
    end
    local function known(uid)
        if not uid then return end
        local row=by_id[uid]
        if not row and not has_catalog and #rows<MAX_CHAPTERS then
            row={id=uid,status=0}
            by_id[uid]=row;rows[#rows+1]=row
        end
        return row
    end
    for _,path in ipairs({book.cached_full_book or false,book.cached_file or false}) do
        local registered=file(path)
        if registered and not registered.full then
            registered.full=true;full_paths[#full_paths+1]=path
        end
    end
    local mappings=type(book.cached_chapters)=='table' and book.cached_chapters or {}
    for key,path in pairs(mappings) do
        local row=epub(path) and known(chapter_id(key))
        if row then file(path).mapped[row.id]=true end
    end

    local existing,uncertain_full=false,false
    local cache={}
    local version=Identity.version(book.bookVersion)
    for _,path in ipairs(order) do
        if not current() then return end
        local entry=files[path]
        local stamp=Open.stamp(path)
        entry.stamp=stamp
        if stamp then
            existing=true
            local proof=Claims.inspect(book,path,cache,true)
            for uid in pairs(entry.mapped) do by_id[uid].status=math.max(by_id[uid].status,1) end
            if proof.kind=='unknown' and entry.full then uncertain_full=true end
            local members,records={},{}
            local function add(uid,item)
                local row=known(uid)
                if not row then return end
                row.status=math.max(row.status,1)
                local name=proof.rendered_paths and proof.rendered_paths[item]
                if name then
                    if records[name]==nil then members[#members+1]=name;records[name]=row
                    else records[name]=false end
                end
            end
            if proof.kind=='combined' then
                for _,item in ipairs(proof.order) do add(chapter_id(item:match('^chapter_(.+)$')),item) end
            elseif proof.kind=='single' then add(proof.uid,'chapter') end
            if #members>0 and (version==0 or not proof.book_version or proof.book_version==0 or proof.book_version==version)
                and Archive.epub_container_readable(path)==true then
                local checked=Archive.epub_chapters_readable(path,members)
                for name,row in pairs(records) do
                    if row and checked and checked[name]==true then row.status=2 end
                end
            end
        end
    end
    if not has_catalog then
        table.sort(rows,function(a,b) return #a.id<#b.id or #a.id==#b.id and a.id<b.id end)
        local ids={}
        for index,row in ipairs(rows) do ids[index]=row.id end
        local titles=Claims.saved_titles(book,full_paths,ids,current) or {}
        for _,row in ipairs(rows) do row.title=display_title(titles[row.id]) end
    end
    for _,path in ipairs(order) do
        if not current() or Open.stamp(path)~=files[path].stamp then return end
    end
    local verified=0
    for _,row in ipairs(rows) do
        if uncertain_full and row.status==0 then row.status=1 end
        if row.status==2 then verified=verified+1 end
    end
    return {rows=rows,verified=verified,catalog=has_catalog,source=reference,existing=existing}
end

local function native_digest(entry)
    return entry.source_catalog_sha256 or entry.catalog_sha256
end

local function inspect_native(host,scope,id,wanted_version,current)
    local cache=require('weread.lib.native_direct_cache')
    local catalogs=require('weread.lib.native_direct_catalog_store')
    local entries=cache.coverage_entries(host.settings,scope.vid,id,current)
    if not entries then return end
    local version=wanted_version
    if version==0 then
        for _,entry in ipairs(entries) do version=math.max(version,entry.book_version) end
    end
    local copies,digest={},nil
    for _,entry in ipairs(entries) do
        if entry.book_version==version then
            copies[#copies+1]=entry
            local bound=native_digest(entry)
            if bound and digest~=false then digest=(not digest or digest==bound) and bound or false end
        end
    end

    local snapshot=digest and catalogs.read_coverage_catalog(
        host.library_db,host.settings,host.client,scope,id,version,digest,current)
    local rows,by_id,receipts={},{},{}
    local orders=snapshot and catalogs.saved_orders(snapshot,copies)
    if orders then
        for index,chapter in ipairs(snapshot.chapters) do
            local row={id=chapter.uid,title=display_title(chapter.title),status=0}
            rows[index],by_id[row.id]=row,row
        end
    end
    for index,entry in ipairs(copies) do
        if not current() then return end
        local row=by_id[entry.chapter_uid]
        local bound=native_digest(entry)
        if not orders then
            if not row then
                row={id=entry.chapter_uid,status=0,order=entry.chapter_idx,digest=bound}
                rows[#rows+1],by_id[row.id]=row,row
            elseif row.digest~=bound then
                -- A single local row cannot certify conflicting editions.
                row.conflict=true
            end
        end
        if row and row.status~=2 and (not orders or orders[index] or not bound or bound==digest) then
            row.title=row.title or display_title(entry.title)
            local status,receipt=cache.check_saved(host.settings,scope.vid,id,entry,current)
            if orders and not orders[index] then status=math.min(status,1) end
            if status>row.status then row.status,row.receipt=status,receipt end
        end
    end
    if not orders then
        table.sort(rows,function(a,b)
            local left,right=a.order or math.huge,b.order or math.huge
            if left~=right then return left<right end
            return #a.id<#b.id or #a.id==#b.id and a.id<b.id
        end)
    end
    for _,row in ipairs(rows) do
        if row.conflict then row.status=math.min(row.status,1) end
        if row.status==2 then receipts[#receipts+1]=row.receipt end
        row.receipt,row.digest,row.order,row.conflict=nil,nil,nil,nil
    end
    if not current() then return end
    return {rows=rows,verified=#receipts,catalog=type(orders)=='table',receipts=receipts}
end

local function present(host,view,result,native)
    local status={ [0]=_(native and 'No saved E-Ink chapter' or 'No saved EPUB'), _('Could not verify'), _('Ready offline') }
    local count=#result.rows
    local items={}
    if not result.catalog then
        items[#items+1]={text=_('No complete saved catalog. Only known local chapters were checked.'),select_enabled=false}
    end
    if count==0 then
        items[#items+1]={text=_(native and 'No indexed E-Ink chapters for this edition.'
            or result.existing and 'No chapter could be identified in the saved EPUB.'
            or 'No saved EPUB found on this device.'),select_enabled=false}
    else
        for index,row in ipairs(result.rows) do
            local title=row.title or T(_('Chapter ID %1'),row.id)
            items[#items+1]={text=result.catalog and index..'. '..title or title,
                mandatory=status[row.status],select_enabled=false}
        end
    end
    local subtitle=result.catalog and T(_('%1 of %2 chapters verified'),result.verified,count)
        or T(_('%1 local chapters verified'),result.verified)
    local menu=host:showList(_(native and 'Offline E-Ink chapter check' or 'Offline EPUB check'),items,nil,{subtitle=subtitle})
    if menu then Popup.show(view,menu,function() end) end
end

function M.start(host,view,load,current)
    local function active() return current() and not host._weread_suspended and not view._detail_closed and not view._shelf_popup end
    local account=host.library_db and host.library_db:accountKey()
    local function book()
        local saved=load()
        if type(saved)=='table' and (not saved._library_account_key or saved._library_account_key==account) then return saved end
    end
    return Open.start(host,view,active,function()
        local saved=book()
        if saved then return inspect(host,saved,active) end
    end,function(result)
        local saved=book()
        if not saved or not result or not Catalog.current(host,saved,result.source,Open.stamp) then
            return host:showInfo(_('Could not check offline chapters. Reopen the book details and try again.'))
        end
        present(host,view,result)
    end,{message=_('Checking offline EPUB chapters…\nTap or press a key to cancel.')})
end

function M.start_native(host,view,id,version,current)
    local settings,db=host.settings,host.library_db
    local scope=settings:get_auth_scope()
    if not scope or not db or db:accountKey()~=require('weread.lib.native_position_contract').account_key(scope.vid) then return end
    local function active()
        return settings==host.settings and db==host.library_db and not host._weread_suspended
            and not view._detail_closed and not view._shelf_popup and current()
    end
    return Open.start(host,view,active,function()
        return inspect_native(host,scope,id,Identity.version(version),active)
    end,function(result)
        local cache=require('weread.lib.native_direct_cache')
        if not result or not cache.checked_saved_current(settings,scope.vid,id,result.receipts) then
            return host:showInfo(_('Could not check offline chapters. Reopen the book details and try again.'))
        end
        present(host,view,result,true)
    end,{message=_('Checking offline E-Ink chapters…\nTap or press a key to cancel.')})
end

return M
