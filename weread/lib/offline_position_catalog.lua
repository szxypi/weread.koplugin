-- Reuse the compact standalone EPUB position index between ReaderUI instances.
local Catalog=require('weread.lib.cached_catalog_snapshot')
local Claims=require('weread.lib.chapter_cache_claim')
local Identity=require('weread.lib.book_file_identity')
local Mapper=require('weread.lib.position_mapper')
local PositionIndex=require('weread.lib.offline_position_index')
local Open=require('weread.ui.cached_chapter_open')
local UI=require('ui/uimanager')
local M={}
local recent

local function clear(entry)
    if not entry then return end
    if entry.release then UI:unschedule(entry.release);entry.release=nil end
    if recent==entry then recent=nil end
end

local function identify(host,book,document,path)
    local db,settings=host.library_db,host.settings
    local owner=db and db:accountKey()
    local auth=owner and settings:get_auth_scope()
    if not auth or not settings:auth_scope_matches(auth) then return nil end
    local id=tostring(book.book_id or book.bookId or '')
    local identity=Identity.read_document(document,id)
    if identity.chapter_count~=1 then return nil end
    local evidence=host:getChapterFileEvidence(book,path)
    local uid=evidence.uid
    if not uid or evidence.combined or evidence.retained
        or not Claims.document_single(document,id,uid) then return nil end
    return {owner=owner,auth=auth,book_id=id,cache_dir=book.cache_dir,key=tostring(uid)}
end

local function reusable(host,book,scope)
    return recent and recent.owner==scope.owner and recent.book_id==scope.book_id
        and recent.cache_dir==scope.cache_dir and host.settings:auth_scope_matches(recent.auth)
        and Catalog.current(host,book,recent.snapshot,Open.stamp) and recent
end

local function read_index(host,book,id)
    -- Reading catalog.json populates book.chapters.
    local source={book_id=id,cache_dir=book.cache_dir,chapters=book.chapters,
        cached_file=book.cached_file,cached_full_book=book.cached_full_book,cached_chapters=book.cached_chapters}
    local chapters,snapshot=Catalog.read(host,source,Open.stamp)
    return snapshot and Mapper.single_chapter_index(chapters),snapshot,chapters
end

local function use(host,entry)
    if entry.release then UI:unschedule(entry.release);entry.release=nil end
    recent=entry
    host._offline_position_catalog=entry
end

function M.prepare(host,book_id,document,done)
    local book=host.settings:get_book(book_id)
    if not book then return end
    local path=document.file
    local scope=identify(host,book,document,path)
    local stamp=scope and Open.stamp(path)
    if not stamp or reusable(host,book,scope) then return end
    local session=host._reader_session_gen
    local ok,worker=pcall(function()
        return require('weread.lib.memory_worker'):new{
            scheduler=UI,codec=host.client,max_bytes=3*1024*1024,fast_start=true,timeout=5,
        }
    end)
    if not ok then return end
    local started,active=pcall(worker.start,worker,function()
        local index,snapshot=read_index(host,book,scope.book_id)
        if index and index.by_uid[scope.key] then
            return {index=PositionIndex.pack(index) or index,snapshot=snapshot}
        end
    end,function(result)
        if host._reader_session_gen==session and not host._weread_suspended
            and host.ui and host.ui.document==document and document.file==path and Open.matches_opened_file(path,stamp)
            and host.library_db:accountKey()==scope.owner and host.settings:auth_scope_matches(scope.auth) then
            local fresh=host.settings:get_book(book_id)
            local selected=result and PositionIndex.find(result.index,scope.key)
            if fresh and fresh.cache_dir==scope.cache_dir and selected and selected.words>0
                and Catalog.current(host,fresh,result.snapshot,Open.stamp) then
                clear(recent)
                scope.index,scope.snapshot=result.index,result.snapshot
                use(host,scope)
            end
        end
        done()
    end)
    if started and active then return function() worker:cancel() end end
end

function M.get(host,book,document,path)
    local scope=identify(host,book,document,path)
    if not scope then return nil end
    local entry=reusable(host,book,scope)
    local key=scope.key
    if not entry then
        clear(recent)
        -- Reading catalog.json populates book.chapters. Keep that large table
        -- out of the per-reader context and the shared position index.
        local index,snapshot,chapters=read_index(host,book,scope.book_id)
        if not Catalog.current(host,book,snapshot,Open.stamp) then return nil end
        local selected=index and index.by_uid[key]
        if not selected or selected.words<=0 then return nil,nil,chapters end
        scope.index,scope.snapshot=index,snapshot
        entry=scope
    end
    local chapter=PositionIndex.find(entry.index,key)
    if not chapter or chapter.words<=0 then return nil end
    use(host,entry)
    local position_index=entry.index.by_uid and entry.index
        or {total_words=tonumber(entry.index.total_words),by_uid={[key]=chapter}}
    return position_index,{chapterUid=chapter.uid}
end

function M.release(host)
    local entry=host._offline_position_catalog
    host._offline_position_catalog=nil
    if not entry or entry~=recent or entry.release then return end
    entry.release=function() entry.release=nil;clear(entry) end
    UI:scheduleIn(60,entry.release)
end

return M
