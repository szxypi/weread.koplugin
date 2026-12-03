-- Associate a personal book with its original local file.
-- These account-scoped records are local-only; they never enable cloud sync.
local Model=require('weread.lib.personal_upload')
local Read=require('weread.lib.read_access')
local Content=require('weread.lib.content')
local M={}
local reader_setting='weread_local_original'
local recent_key='personal_original_home_recent'
local recent_limit=24
local pending
function M.register_reader_formats()
    local ok,registry=pcall(require,'document/documentregistry')
    if not ok or registry:getProviders('book.azw3') then return end
    -- Some KOReader builds expose CRE for AZW but omit the AZW3 extension.
    -- Register the alias for this process so FileManager and history can reopen it.
    for _,entry in ipairs(registry:getProviders('book.azw') or {}) do
        if entry.provider.provider=='crengine' then
            registry:addProvider('azw3',entry.mimetype,entry.provider,entry.weight)
            return
        end
    end
end

function M.arm(path,id,account,position)
    if type(path)~='string' or path=='' then return false end
    pending={path=path,started=os.time(),id=id,account=account,position=position};return true
end
function M.disarm(path)
    if pending and pending.path==path then pending=nil end
end
function M.take(path)
    local value=pending
    if not value then return false end
    local age=os.time()-value.started
    if age<0 or age>30 then pending=nil;return false end
    if value.path~=path then return false end
    pending=nil;return true,value.id,value.account,value.position
end
local function key(id)
    id=Read.display_book_id(id)
    -- Keep the existing account-local key so a PDF association can be replaced
    -- by another format or unlinked without copying the old record.
    return id and 'personal_original_pdf:'..id or nil
end
local function inside(path,dir)
    if type(dir)~='string' or dir=='' then return false end
    return path:sub(1,#dir:gsub('/+$','')+1)==dir:gsub('/+$','')..'/'
end
-- Match the reader's existing WeRead-file detection so opening this path does
-- not attach it to any cloud book or automatically report its reading position.
function M.local_only_path(settings,path)
    if type(settings)~='table' or type(settings.cache_dir)~='string' or settings.cache_dir==''
        or type(path)~='string' or inside(path,settings.cache_dir) then return false end
    local books=settings:get('books',{})
    if type(books)~='table' then return false end
    for id,book in pairs(books) do
        if type(book)=='table' then
            local ok,dir=pcall(Content.book_resolved_dir,settings,id,book)
            if not ok or type(dir)~='string' or inside(path,dir) or path==book.cached_file or path==book.cached_full_book then
                return false
            end
        end
    end
    return true
end
local function owner(host)
    if not host.library_db or type(host.library_db.accountKey)~='function' then return nil end
    local ok,value=pcall(host.library_db.accountKey,host.library_db)
    return ok and value or nil
end
local function matches(input)
    local ok,value=pcall(Model.matches,input)
    return ok and value==true
end
local function valid_sha256(value)
    return type(value)=='string' and #value==64 and value:match('^[0-9a-f]+$')~=nil
end
function M.remember(host,id,input,sha256,expected)
    local name=key(id);local account=owner(host)
    if not name or not account or type(input)~='table' or not Model.accepts_name(input.name)
        or sha256~=nil and not valid_sha256(sha256) or not M.local_only_path(host.settings,input.path)
        or not matches(input) then return false end
    local info=input.identity
    if type(info)~='table' or type(info.dev)~='number' or type(info.ino)~='number'
        or type(info.size)~='number' or type(info.modification)~='number' or type(info.change)~='number' then return false end
    local data={path=input.path,identity={mode=info.mode,dev=info.dev,ino=info.ino,size=info.size,
        modification=info.modification,change=info.change},content_sha256=sha256}
    local library=host.library_db
    local ok,saved
    if expected~=nil then
        ok,saved=pcall(library.compareProfileState,library,name,expected or nil,data,true)
    else
        ok,saved=pcall(library.putProfileState,library,name,data)
    end
    if not ok or saved~=true or account~=owner(host) then return false end
    local read,stored=pcall(host.library_db.getProfileState,host.library_db,name)
    return read and type(stored)=='table' and stored.path==data.path and type(stored.identity)=='table'
        and stored.content_sha256==data.content_sha256 and matches(stored) and account==owner(host)

end
function M.snapshot(host,id)
    local name=key(id);local account=owner(host)
    if not name or not account then return nil end
    local ok,data=pcall(host.library_db.getProfileState,host.library_db,name)
    if not ok or type(data)~='table' or type(data.path)~='string' or type(data.identity)~='table'
        or not Model.accepts_name(data.path:match('[^/]+$')) or account~=owner(host) then return nil end
    return data
end
function M.forget(host,id,expected)
    local name=key(id);local account=owner(host)
    if not name or not account or type(expected)~='table' then return false end
    local ok,removed=pcall(host.library_db.deleteProfileStateIf,host.library_db,name,expected)
    return ok and removed==true and account==owner(host)
end
local function same_file(record,file)
    local saved,current=record.identity,file.identity
    -- Opening or moving the file may change ctime without changing its contents.
    return saved and current and saved.mode=='file' and current.mode=='file'
        and saved.dev==current.dev and saved.ino==current.ino and saved.size==current.size
        and saved.modification==current.modification
end
local function same_original(record,file)
    return record.path==file.path and same_file(record,file)
end
function M.matches_record(host,id,expected)
    if type(expected)~='table' or type(expected.identity)~='table' then return false end
    local current=M.snapshot(host,id)
    return current~=nil and same_original(expected,current)
end
local function resolve(host,id,expected,routing)
    local account=owner(host);local data=M.snapshot(host,id)
    if not account or not data or not M.local_only_path(routing or host.settings,data.path) then return nil end
    local captured,current=pcall(Model.capture_original,data.path)
    if not captured or not current or not same_original(data,current) or expected and not same_original(expected,current)
        or account~=owner(host) then return nil end
    return data.path,current
end
function M.resolve(host,id,expected,routing)
    local path=resolve(host,id,expected,routing)
    return path
end

local function relocation_source(host,id,expected,path)
    if type(expected)~='table' or not Model.original_name(expected.path)
        or not Model.original_name(path)
        or expected.path:match('%.([A-Za-z0-9]+)$'):lower()~=path:match('%.([A-Za-z0-9]+)$'):lower()
        or not M.local_only_path(host.settings,path) then return end
    local previous=M.snapshot(host,id)
    if previous and same_original(expected,previous) and expected.content_sha256==previous.content_sha256
        and not M.resolve(host,id,expected) then return previous end
end

local function stamp(input)
    local info=input.identity
    -- Preserve the exact identity across the background worker's JSON boundary.
    return ('%.0f:%.0f:%.0f:%.0f:%.0f'):format(info.dev,info.ino,info.size,info.modification,info.change)
end

function M.open_proof(host,id,record)
    local path,input=resolve(host,id,record)
    if path then return {path=path,stamp=stamp(input)} end
end

-- Legacy records can still verify an in-place rename. With a complete digest,
-- a recovery can also verify a copy whose device or inode has changed.
function M.relocation_candidate(host,id,expected,path,current)
    local previous=relocation_source(host,id,expected,path)
    local input=previous and Model.capture_original(path)
    if not input or input.identity.size~=previous.identity.size then return end
    local sha256
    if valid_sha256(previous.content_sha256) then
        sha256=Model.fingerprint(input,current)
        if sha256~=previous.content_sha256 then return end
    elseif path==previous.path or not same_file(previous,input) then return end
    return {path=path,stamp=stamp(input),content_sha256=sha256}
end

function M.relocate(host,id,expected,path,proof,account)
    if not account or account~=owner(host) or type(proof)~='table' or proof.path~=path then return false end
    local previous=relocation_source(host,id,expected,path)
    local input=previous and Model.capture_original(path)
    if not input or proof.stamp~=stamp(input) or input.identity.size~=previous.identity.size then return false end
    if valid_sha256(previous.content_sha256) then
        if proof.content_sha256~=previous.content_sha256 then return false end
    elseif proof.content_sha256 or path==previous.path or not same_file(previous,input) then return false end
    if account~=owner(host) or not matches(input) then return false end
    local updated={path=path,identity=input.identity,content_sha256=proof.content_sha256}
    local ok,saved=pcall(host.library_db.compareProfileState,host.library_db,key(id),previous,updated,true)
    if ok and saved==true and account==owner(host) and M.resolve(host,id,updated)==path then
        return true,updated
    end
    return false
end

local function recent_events(library)
    local ok,events=pcall(library.getProfileState,library,recent_key)
    if ok and (events==nil or type(events)=='table' and #events<=recent_limit) then
        return true,events
    end
end

local function recent_event(event)
    return type(event)=='table' and type(event.book_id)=='string' and event.book_id:match('^CB_[A-Za-z0-9]+$')
        and key(event.book_id) and type(event.at)=='number' and require('weread.lib.shelf_time').value(event.at)
        and type(event.record)=='table' and type(event.record.identity)=='table'
end

-- The open reader has already checked the path against the book cache. Recheck
-- only its association and file identity for actions within that reader.
function M.current_reader_original(host,path,expected_id,expected)
    local document=host.ui and host.ui.document
    if not document or document.file~=path or host._personal_original_local_only~=path then return end
    local account=owner(host)
    local prefs=host.ui.doc_settings
    local hint=prefs and prefs:readSetting(reader_setting)
    if not account or type(hint)~='table' or hint.account~=account or type(hint.book_id)~='string'
        or not hint.book_id:match('^CB_[A-Za-z0-9]+$') or expected_id and hint.book_id~=expected_id then return end
    local id=hint.book_id
    local record=M.snapshot(host,id)
    if not record or record.path~=path then return end
    local ok,file=pcall(Model.capture_original,path)
    if not ok or not file or not same_original(record,file) or expected and not same_original(expected,file)
        or account~=owner(host) then return end
    return record,id,account
end

function M.record_home_recent(host,path)
    local record,id,account=M.current_reader_original(host,path)
    if not record then return end
    local document=host.ui.document
    local opened=host._personal_original_open
    if not opened or opened.document~=document then
        host._personal_original_open={document=document,record=record,id=id,account=account}
        -- KOReader can reuse a sampled checksum from a previous document.
        -- Bind this book's sidecar to a sample read from its verified path.
        local ok,digest=pcall(function() return require('util').partialMD5(path) end)
        if ok and digest and M.current_reader_original(host,path,id,record) then
            host.ui.doc_settings:saveSetting(reader_setting,{book_id=id,account=account,content_md5=digest})
        end
    end
    local at=os.time()
    local library=host.library_db
    for _attempt=1,2 do
        local read,events=recent_events(library)
        if not read or account~=owner(host) then return end
        local updated={{book_id=id,at=at,record=record}}
        for _,event in ipairs(events or {}) do
            if recent_event(event) then
                if event.book_id==id then
                    if event.at==at and same_original(event.record,record) then return end
                elseif #updated<recent_limit then
                    updated[#updated+1]=event
                end
            end
        end
        local saved,written=pcall(library.compareProfileState,library,recent_key,events,updated)
        if not saved or written then return end
    end
end

function M.home_recent(host,account,minimum_time)
    local result={}
    if not account or account~=owner(host) then return result end
    local library,settings=host.library_db,host.settings
    local _,events=recent_events(library)
    local routing
    for _,event in ipairs(events or {}) do
        if recent_event(event) and (not minimum_time or event.at>=minimum_time) then
            if not routing then
                local books=settings:get('books',{})
                routing={cache_dir=settings.cache_dir,get=function() return books end}
            end
            local path=resolve(host,event.book_id,event.record,routing)
            if path then
                local book=library:getBook(event.book_id)
                local name=path:match('[^/]+$')
                local title=book and book.title
                result[event.book_id]={at=event.at,record=event.record,book={
                    title=type(title)=='string' and title:match('%S') and title or name,author=book and book.author,
                    cover=book and book.cover,category=book and book.category,
                }}
            end
        end
    end
    return account==owner(host) and result or {}
end

function M.reader_path(host,document)
    local path=document and document.file
    if type(path)~='string' or path=='' then return end
    local prefs=host.ui and host.ui.doc_settings
    local armed,id,account,position=M.take(path)
    if armed then
        if prefs and id and account and account==owner(host) then
            prefs:saveSetting(reader_setting,{book_id=id,account=account})
            if position and M.resolve(host,id)==path then
                require('weread.lib.personal_original_position').restore(prefs,path,position)
            end
        end
        return path
    end
    local hint=prefs and prefs:readSetting(reader_setting)
    if type(hint)=='table' and type(hint.account)=='string' and hint.account==owner(host)
        and type(hint.book_id)=='string' and M.resolve(host,hint.book_id)==path then return path end
end
function M.open(host,id,record,proof,position)
    if type(record)~='table' or type(record.identity)~='table' or type(proof)~='table'
        or proof.path~=record.path or type(proof.stamp)~='string' then return false end
    local account=owner(host)
    local settings,library,reader=host.settings,host.library_db,host.ui
    local scope=settings.get_auth_scope and settings:get_auth_scope()
    local document=reader and reader.document
    local file=document and document.file
    local session,epoch=host._reader_session_gen,host.discovery_epoch or 0
    local path=proof.path
    local function current(closed)
        if not account or host._weread_suspended or host.settings~=settings or host.library_db~=library
            or host.ui~=reader or (reader and reader.document)~=document or (document and document.file)~=file
            or host._reader_session_gen~=session or (host.discovery_epoch or 0)~=epoch+(closed and 1 or 0)
            or owner(host)~=account or settings.get_auth_scope and not settings:auth_scope_matches(scope)
            or closed and (host.shelf_view or host._book_detail_view) then return false end
        local latest=M.snapshot(host,id)
        local input=Model.capture_original(path)
        if latest and same_original(record,latest) and record.content_sha256==latest.content_sha256
            and input and same_original(latest,input) and stamp(input)==proof.stamp then return true end
        host:showInfo(require('weread.lib.plugin_util').tr('The local original file is unavailable or has changed.'))
        return false
    end
    local reading=host._personal_original_open
    if reading and reading.account==account and reading.id==id and document==reading.document
        and M.current_reader_original(host,path,id,reading.record) then
        if not current(false) then return false end
        host:closeWeReadUI()
        return current(true)
    end
    -- Arm ReaderReady only after the menus and their callbacks have finished.
    local claim
    local function dispatch_guard(closed)
        if not current(closed) then return false end
        if closed then
            if not M.arm(path,id,account,position) then return false end
            claim=pending
        end
        return true
    end
    local ok,result=pcall(require('weread.lib.local_export').open,host,path,nil,{dispatch_guard=dispatch_guard})
    if claim and pending==claim and (not ok or result==false) then pending=nil end
    if not ok then error(result,0) end
    return result
end
function M.list(host,account,after,query)
    if not account or account~=owner(host) or after and not key(after) then return end
    local prefix='personal_original_pdf:'
    local last='personal_original_pdf;'
    local library,settings=host.library_db,host.settings
    local books=settings:get('books',{})
    -- Reuse the path rules without reloading per-book metadata for each row.
    local routing={cache_dir=settings.cache_dir,get=function() return books end}
    local items,limit={},20
    local Text=require('weread.lib.utf8_text')
    local Search=require('weread.lib.shelf_search')
    local needle=Search.prepare(query)
    local terms=needle and Search.terms(needle)
    local fold=terms and Search.cached_fold()
    local candidates={}
    local function fill_titles(entries)
        local ids={}
        for index,entry in ipairs(entries) do ids[index]=entry.book_id end
        local titles=library:getBookTitles(ids)
        for _,entry in ipairs(entries) do
            local title=titles[entry.book_id]
            if not Text.valid(title,1024) then
                local saved=Read.cached_key(books,entry.book_id)
                title=type(saved)=='table' and (not saved._library_account_key or saved._library_account_key==account)
                    and saved.title
            end
            if Text.valid(title,1024) then entry.title=title end
        end
    end
    local function collect(entry)
        local record=entry.record
        if not M.local_only_path(routing,record.path) then return end
        local captured,file=pcall(Model.capture_original,record.path)
        local unavailable=not (captured and file and same_original(record,file))
        local identity=record.identity
        items[#items+1]={book_id=entry.book_id,name=entry.name,title=entry.title,unavailable=unavailable,
            record={path=record.path,identity={mode=identity.mode,dev=identity.dev,ino=identity.ino,
                size=identity.size,modification=identity.modification},content_sha256=record.content_sha256}}
        return #items<=limit
    end
    local function matches_query(entry)
        for _,term in ipairs(terms) do
            if not (Search.find(entry.title,term,fold) or Search.find(entry.name,term,fold)
                or Search.find(entry.book_id,term,fold)) then return false end
        end
        return true
    end
    local function search_batch()
        fill_titles(candidates)
        for _,entry in ipairs(candidates) do
            if matches_query(entry) and collect(entry)==false then return false end
        end
        candidates={}
    end
    local ok=library:visitProfileStateRange(account,after and key(after) or prefix,last,function(name,record)
        local id=name:sub(#prefix+1)
        local filename=Model.original_name(record.path)
        local identity=record.identity
        if key(id)~=name or not filename or type(identity)~='table' or identity.mode~='file'
            or type(identity.dev)~='number' or type(identity.ino)~='number'
            or type(identity.size)~='number' or identity.size<1 or type(identity.modification)~='number' then return end
        local entry={book_id=id,name=filename,record=record}
        if not terms then return collect(entry) end
        -- Look up titles in bounded groups and touch only matching files.
        candidates[#candidates+1]=entry
        if #candidates==limit then return search_batch() end
    end)
    if not ok or account~=owner(host) then return end
    if terms and #items<=limit and #candidates>0 then search_batch() end
    local next_page
    if #items>limit then next_page=items[limit].book_id;items[limit+1]=nil end
    if not terms then fill_titles(items) end
    if account~=owner(host) then return end
    return {items=items,after=next_page}
end

return M
