-- Prepare only the chapter ordinals and IDs shown in the reading quick menu.
-- Native document methods stay on the interface process.
local Chapters=require('weread.lib.reader_progress_chapter')
local Catalog=require('weread.lib.cached_catalog_snapshot')
local Claims=require('weread.lib.chapter_cache_claim')
local Open=require('weread.ui.cached_chapter_open')
local _=require('weread.lib.plugin_util').tr
local M={}

local function chapter_id(row)
    if type(row)~='table' then return nil end
    local id=row.chapterUid or row.chapterId
    if type(id)=='string' or type(id)=='number' then
        return tostring(id)
    end
end

local function preview(chapters,index)
    if not index then return nil end
    return {index=index,current=chapter_id(chapters[index]),previous=chapter_id(chapters[index-1]),
        next=chapter_id(chapters[index+1])}
end

function M.start(host, book, viewport, at_end, current, done, earlier_version)
    local file=viewport.file
    local stamp=Open.stamp(file)
    if not stamp then return done(nil) end
    local viewport_path=Chapters.combined_viewport_path(viewport)
    local trailing_path=Chapters.combined_trailing_path(viewport)
    return Open.start(host,viewport.ui,current,function()
        local chapters,source=Catalog.navigation(host,book,Open.stamp,earlier_version)
        local result={has_catalog=chapters~=nil,download_version=source and source.kind=='download' and source.version or nil}
        local evidence=host:getChapterFileEvidence(book,file,viewport_path)
        result.combined=evidence.combined
        result.file_uid=Chapters.file_chapter_uid(evidence)
        if evidence.combined then
            local proof=evidence.proof
            if proof then
                result.proof={kind=proof.kind,file_id=proof.file_id,opf_hash=proof.opf_hash}
                if chapters then result.complete=Claims.complete(proof,chapters) end
                if chapters then
                    book.chapters=chapters
                    local index,tail,forward=Chapters.combined_shortcut_positions(book,proof,viewport_path,
                        result.complete,file,trailing_path)
                    result.nearby=preview(chapters,index)
                    result.forward=preview(chapters,forward)
                    if at_end and not result.complete then result.tail=preview(chapters,tail) end
                end
            end
        elseif evidence.uid then
            result.retained=evidence.retained
            result.nearby=preview(chapters,Chapters.index_of(chapters or {},evidence.uid))
        end
        return result
    end,function(result)
        if Open.stamp(file)~=stamp then return false end
        if type(result)~='table' or type(result.has_catalog)~='boolean' then return done(nil) end
        if result.download_version and not Catalog.matches_document(viewport.document,book.book_id or book.bookId,
            result.download_version) then
            result={has_catalog=false,combined=result.combined,proof=result.proof,file_uid=result.file_uid}
        end
        result.from_download=result.download_version~=nil
        result.file_stamp=stamp
        return done(result)
    end,{max_bytes=65536,message=_('Loading chapter shortcuts…\nTap or press a key to cancel.')})
end

return M
