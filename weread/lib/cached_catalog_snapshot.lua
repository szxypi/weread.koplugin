-- Read cached chapter order and optionally bind it to a cheap freshness check.
local M={}

function M.read(host,book,stamp,allow_missing)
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
    local chapters,revision
    if db and type(db.getChapters)=='function' then
        local book_id=book.book_id or book.bookId
        if not stamp then return db:getChapters(book_id) end
        chapters,revision=db:getChapters(book_id,true)
    end
    -- Catalog-free reading also needs to detect a catalog created after the
    -- check, including when the database did not exist or the reader was signed out.
    if not revision and not (stamp and allow_missing) then return nil end
    return chapters,{kind='sqlite',path=path,stamp=file_stamp,revision=revision or false}
end

function M.download(host,book,stamp,source,raw_digest)
    if not source then return end
    local saved,snapshot=require('weread.ui.checkpoint_reading').order_catalog(host,book,stamp,raw_digest)
    if saved then snapshot.regular=source;return saved,snapshot end
end

function M.navigation(host,book,stamp,previous_version)
    if previous_version then
        local catalog,source,has_plan=require('weread.ui.checkpoint_reading').order_catalog(host,book,stamp,nil,previous_version)
        if catalog or has_plan or not stamp then return catalog,source end
        return require('weread.lib.retained_link_catalog').order(host,book,previous_version,stamp)
    end
    local catalog,source=M.read(host,book,stamp)
    if catalog then return catalog,source end
    local saved,snapshot=M.download(host,book,stamp,source)
    return saved,snapshot or source
end

function M.matches_document(document,book_id,version)
    local identity=require('weread.lib.book_file_identity').read_document(document,book_id)
    return identity.book_id==tostring(book_id)
        and (version==0 or identity.book_version==0 or version==identity.book_version)
end

function M.current(host,book,source,stamp,restored)
    if not source then return false end
    if source.kind=='retained_links' or source.kind=='retained_order' then
        return require('weread.lib.retained_link_catalog').current(host,book,source,stamp)
    end
    if source.kind=='download' then
        return (source.previous_version or M.current(host,book,source.regular,stamp,restored))
            and require('weread.ui.checkpoint_reading').order_current(host,book,source,stamp)
    end
    if source.kind=='inline' then
        return (source.settings or source.metadata)~=nil and type(book.chapters)=='table' and #book.chapters>0
            and stamp(host.settings.settings_file)==source.settings
            and (book.cache_dir and stamp(book.cache_dir..'/metadata.json'))==source.metadata
    end
    if type(book.chapters)=='table' and #book.chapters>0 then return false end
    local path=require('weread.lib.content').catalog_cache_path(host.settings,book)
    local expected=source.stamp
    -- The chapter opener may have just republished the missing catalog.
    if not expected and source.kind=='sqlite' and restored and restored.path==path then expected=restored.stamp end
    if path~=source.path or stamp(path)~=expected then return false end
    if source.kind=='file' then return source.stamp~=nil end
    local db=host.library_db
    return source.kind=='sqlite' and (db and db:getChapterCatalogRevision(book.book_id or book.bookId) or false)==source.revision
end

return M
