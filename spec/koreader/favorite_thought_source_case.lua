-- The FileManager and each reading case start in different offline processes.
return function(stage, host, Reader, UI, pump, invoke)
    local Store = require('weread.lib.favorite_thoughts')
    local Content = require('weread.lib.content')
    local quote = 'The unique original passage in the local book.'
    local comment = 'Words written by the public reader, absent from the book.'
    local layouts = {['web-html']='941', ['web-txt']='942', ['eink-html']='943', ['eink-txt']='944'}
    local function seed(kind, id)
        local plain = kind:find('txt',1,true)
        local para = 'An offline book may span many pages. Each original line is preserved in the cached chapter.'
        local line = plain and para..'\n' or '<p>'..para..'</p>'
        local body = string.rep(line,85)..(plain and quote or '<p>'..quote..'</p>')..string.rep(line,4)
        local raw = plain and body or '<html><body>'..body..'</body></html>'
        local xhtml = plain and Content.txt_to_xhtml(raw) or raw
        local format = plain and 'web_txt' or 'web_xhtml'
        local book = {book_id=id,bookId=id,title='Saved source '..kind,author='Fixture author',bookVersion=1}
        local chapter = {chapterUid='37',chapterIdx=1,title='Local chapter',wordCount=1800}
        if kind:find('eink',1,true) then
            local cache = require('weread.lib.native_direct_cache')
            local hash = require('weread.lib.crypto').sha256_hex
            local catalog = hash('Synthetic catalog '..id)
            local scope = host.settings:get_auth_scope()
            local function live() return host.settings:auth_scope_matches(scope) end
            local copy = assert(cache.publish(host.settings,scope.vid,book,chapter,{book_id=id,chapter_uid='37',
                book_version=1,source_channel='eink',coordinate_source_authoritative=false,
                catalog_sha256=catalog,reading_catalog_sha256=catalog,source_sha256=hash(raw),
                xhtml=xhtml,css='',assets={},missing_images=0},live))
            local entry = assert(cache.identify(host.settings,scope.vid,copy.path,live))
            assert(require('weread.lib.native_direct_mark_source_store'):new(host.library_db):write(entry,raw,format))
        else
            local source = assert(require('weread.lib.position_source').capture(book,chapter,raw,format))
            book.chapters = {chapter}
            book.cached_full_book = assert(Content.save_book_epub(host.settings,book,{chapter},{['37']=xhtml},
                'favorite-source',{},nil,nil,require('weread.lib.book_file_identity').capture(book),{['37']=source}))
            assert(Content.save_catalog_cache(host.client,host.settings,book,{chapter}))
            local books = host.settings:get('books',{})
            books[id] = book
            host.settings:set('books',books)
            host.settings:flush()
        end
        local first = assert(raw:find(quote,1,true))-1
        for _,suffix in ipairs({'valid','changed'}) do
            assert(Store.add(host,Store.account(host),{book_id=id,review_id=kind..suffix,book_title=book.title,
                author='Public reader',content=comment,chapter_uid='37',chapter_title=chapter.title,
                range=first..'-'..(first+#quote),abstract=suffix=='valid' and quote or comment}))
        end
    end
    if stage=='favorite-source-seed' then
        assert(host.settings:update_auth{account={user_vid='900000',name='Synthetic'},
            cookies={wr_vid='900000',wr_skey='synthetic-source'}})
        for kind,id in pairs(layouts) do seed(kind,id) end
        return
    end
    local kind = assert(stage:match('^favorite%-source%-(.*)$'))
    local id = assert(layouts[kind])
    invoke(host,'Favorite thoughts')
    local menu = assert(host._favorite_thoughts.menu)
    local function select(suffix)
        pump(function() return not host._cached_chapter_open and menu.item_table[1].match end,'missing saved quotes')
        for i,item in ipairs(menu.item_table) do
            if item.match.review_id==kind..suffix then
                menu:onGotoPage(menu:getPageNumber(i))
                menu:onMenuSelect(item)
                local detail = assert(menu._shelf_popup)
                for _,group in ipairs(detail.buttons_table) do
                    for _,button in ipairs(group) do
                        if button.id=='open_thought_quote' then return detail,button.callback end
                    end
                end
            end
        end
        error('missing public quote action')
    end
    local detail,open = select('changed')
    local message
    local show = host.showInfo
    host.showInfo = function(_,text) message=text end
    open()
    pump(function() return message or Reader.instance end,'stale quote did not resolve')
    assert(message and not Reader.instance and UI:getTopmostVisibleWidget()==detail,'wrong quote left the detail')
    host.showInfo = show
    UI:close(detail)
    detail,open = select('valid')
    local account = Store.account(host)
    local saved = assert(Store.find(host,account,id,kind..'valid'))
    assert(Store.remove(host,saved))
    assert(Store.add(host,account,saved))
    message = nil
    host.showInfo = function(_,text) message=text end
    open()
    assert(message and not Reader.instance and not host._favorite_thoughts.navigation,'stale action opened a replacement favorite')
    host.showInfo = show
    local function reopen()
        UI:close(detail)
        require('weread.ui.favorite_thoughts').cancel(host)
        invoke(host,'Favorite thoughts')
        menu = assert(host._favorite_thoughts.menu)
        detail,open = select('valid')
    end
    reopen()
    message = nil
    host.showInfo = function(_,text) message=text end
    open()
    assert(host._favorite_thoughts.navigation,'verification did not start')
    saved = assert(Store.find(host,account,id,kind..'valid'))
    assert(Store.remove(host,saved))
    assert(Store.add(host,account,saved))
    pump(function() return message or Reader.instance end,'stale verification did not end')
    assert(message and not Reader.instance and UI:getTopmostVisibleWidget()==detail,'stale verification opened a reader')
    host.showInfo = show
    reopen()
    open()
    local frame, matches
    pump(function()
        local reader = Reader.instance
        if not reader or not reader.weread or not reader.document or reader.postReaderReadyCallback then return end
        if frame~=reader then
            frame=reader
            matches=reader.document:findAllText(quote,false,0,3,false,0)
        end
        return matches and #matches==1 and reader.document:isXPointerInCurrentPage(matches[1].start)
    end,'the saved quote did not reach the exact reader page')
    assert(frame.document:getCurrentPage()>1,'quote test must leave the opening page')
    local identity=require('weread.lib.book_file_identity').read_document(frame.document,id)
    assert(identity.book_id==id and not frame.weread._native_direct_note_incoming)
    frame:onClose(false)
end
