-- Reuse the compact standalone EPUB position index between ReaderUI instances.
local Catalog=require('weread.lib.cached_catalog_snapshot')
local Claims=require('weread.lib.chapter_cache_claim')
local Mapper=require('weread.lib.position_mapper')
local Open=require('weread.ui.cached_chapter_open')
local UI=require('ui/uimanager')
local M={}
local recent

local function clear(entry)
    if not entry then return end
    if entry.release then UI:unschedule(entry.release);entry.release=nil end
    if recent==entry then recent=nil end
end

function M.get(host,book,document,path)
    local db,settings=host.library_db,host.settings
    local owner=db and db:accountKey()
    local auth=owner and settings:get_auth_scope()
    if not auth or not settings:auth_scope_matches(auth) then return nil end
    local id=tostring(book.book_id or book.bookId or '')
    local identity=require('weread.lib.book_file_identity').read_document(document,id)
    if identity.chapter_count~=1 then return nil end
    local evidence=host:getChapterFileEvidence(book,path)
    local uid=evidence.uid
    if not uid or evidence.combined or evidence.retained
        or not Claims.document_single(document,id,uid) then return nil end
    local key=tostring(uid)
    local entry=recent
    if not entry or entry.owner~=owner or entry.book_id~=id or entry.cache_dir~=book.cache_dir
        or not settings:auth_scope_matches(entry.auth) or not Catalog.current(host,book,entry.snapshot,Open.stamp) then
        clear(entry)
        -- Reading catalog.json populates book.chapters. Keep that large table
        -- out of the per-reader context and the shared position index.
        local source={book_id=id,cache_dir=book.cache_dir,chapters=book.chapters,
            cached_file=book.cached_file,cached_full_book=book.cached_full_book,cached_chapters=book.cached_chapters}
        local chapters,snapshot=Catalog.read(host,source,Open.stamp)
        if not Catalog.current(host,book,snapshot,Open.stamp) then return nil end
        local index=Mapper.single_chapter_index(chapters)
        local selected=index and index.by_uid[key]
        if not selected or selected.words<=0 then return nil,nil,chapters end
        entry={owner=owner,auth=auth,book_id=id,cache_dir=book.cache_dir,snapshot=snapshot,index=index}
    end
    local chapter=entry.index.by_uid[key]
    if not chapter or chapter.words<=0 then return nil end
    if entry.release then UI:unschedule(entry.release);entry.release=nil end
    recent=entry
    host._offline_position_catalog=entry
    return entry.index,{chapterUid=chapter.uid}
end

function M.release(host)
    local entry=host._offline_position_catalog
    host._offline_position_catalog=nil
    if not entry or entry~=recent or entry.release then return end
    entry.release=function() entry.release=nil;clear(entry) end
    UI:scheduleIn(60,entry.release)
end

return M
