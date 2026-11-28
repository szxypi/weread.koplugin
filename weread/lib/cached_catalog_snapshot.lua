-- Read cached chapter order and optionally bind it to a cheap freshness check.
local M={}

function M.read(host,book,stamp)
    local catalog=book.chapters
    if type(catalog)=='table' and #catalog>0 then
        if not stamp then return catalog end
        return catalog,{kind='inline',settings=stamp(host.settings.settings_file),
            metadata=book.cache_dir and stamp(book.cache_dir..'/metadata.json')}
    end
    local Content=require('weread.lib.content')
    local path=stamp and Content.catalog_cache_path(host.settings,book)
    local file_stamp=stamp and stamp(path)
    catalog=Content.load_catalog_cache(host.client,host.settings,book)
    if stamp and stamp(path)~=file_stamp then return nil,false end
    if type(catalog)=='table' and #catalog>0 then
        return catalog,stamp and {kind='file',path=path,stamp=file_stamp} or nil
    end
    local db=host.library_db
    if not db or type(db.getChapters)~='function' then return nil end
    local book_id=book.book_id or book.bookId
    if not stamp then return db:getChapters(book_id) end
    local chapters,revision=db:getChapters(book_id,true)
    if not revision then return nil end
    return chapters,{kind='sqlite',path=path,stamp=file_stamp,revision=revision}
end

function M.current(host,book,source,stamp)
    if not source then return false end
    if source.kind=='inline' then
        return (source.settings or source.metadata)~=nil and type(book.chapters)=='table' and #book.chapters>0
            and stamp(host.settings.settings_file)==source.settings
            and (book.cache_dir and stamp(book.cache_dir..'/metadata.json'))==source.metadata
    end
    if type(book.chapters)=='table' and #book.chapters>0 then return false end
    local path=require('weread.lib.content').catalog_cache_path(host.settings,book)
    if path~=source.path or stamp(path)~=source.stamp then return false end
    if source.kind=='file' then return source.stamp~=nil end
    return source.kind=='sqlite' and host.library_db
        and host.library_db:getChapterCatalogRevision(book.book_id or book.bookId)==source.revision
end

return M
