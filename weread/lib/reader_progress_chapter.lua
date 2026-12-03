-- Reload chapter metadata immediately before a cross-file navigation.
local ReadAccess=require('weread.lib.read_access')
local Catalog=require('weread.lib.cached_catalog_snapshot')
local Identity=require('weread.lib.book_file_identity')
local M={}

function M.document_version(document,book_id)
    return require('weread.lib.chapter_cache_claim').document_single_version(document,book_id)
end

function M.earlier_version(book,document_version,file)
    if require('weread.lib.chapter_cache_claim').earlier_single(book,file,document_version) then
        return document_version
    end
end

local function reachable_tick(snapshot,page,direction)
    local document=snapshot.document
    local flow=document:getPageFlow(page)
    if type(flow)~='number' or flow<0 then return end
    local ticks=snapshot.ui.toc:getTocTicksFlattened(true)
    local first,last=1,#ticks
    if direction<0 then first,last=last,first end
    -- ReaderRolling skips hidden flows other than the one containing the
    -- starting page. Check TOC ticks instead of scanning every rendered page.
    for index=first,last,direction do
        local tick=ticks[index]
        if type(tick)=='number' and tick%1==0 and tick>=1 and tick<=snapshot.total and (tick-page)*direction>0 then
            local target_flow=document:getPageFlow(tick)
            if target_flow==0 or target_flow==flow then return tick end
        end
    end
end

function M.native_target(snapshot,direction,device_epub)
    local ui=snapshot.ui
    local toc=ui.toc
    local method=direction<0 and 'getPreviousChapter' or 'getNextChapter'
    if type(toc)~='table' or type(toc[method])~='function' then return end
    local page=snapshot.page
    -- ReaderRolling considers both visible pages before jumping forward.
    if direction>0 and ui.rolling and snapshot.visible_pages>1 then page=page+1 end
    if device_epub and (direction>0 and page>=snapshot.total or direction<0 and page<=1) then return end
    local ok,target=pcall(function()
        local document=snapshot.document
        if device_epub and ui.rolling and document.hasHiddenFlows and document:hasHiddenFlows() then
            return reachable_tick(snapshot,page,direction)
        end
        return toc[method](toc,page)
    end)
    if ok and type(target)=='number' and target%1==0 and target>=1 and target<=snapshot.total
        and (target-page)*direction>0 then return target end
end

function M.move_native(snapshot,direction)
    snapshot.ui:handleEvent(require('ui/event'):new(direction<0 and 'GotoPrevChapter' or 'GotoNextChapter'))
end

local function id(row)
    if type(row)~='table' then return nil end
    local value=row.chapterUid or row.chapterId
    if type(value)~='string' and type(value)~='number' then return nil end
    if type(value)=='number' and (value~=value or value%1~=0 or math.abs(value)>9007199254740991) then return nil end
    value=tostring(value)
    return value~='' and value or nil
end
local function equal_field(a,b,key)
    if a[key]==nil or b[key]==nil then return a[key]==b[key] end
    return tostring(a[key])==tostring(b[key])
end
local identity_fields={'bookVersion','book_version','version','fileId','file_id','cache_dir'}
function M.book_identity(book)
    local identity={}
    for _,key in ipairs(identity_fields) do identity[key]=book and book[key] end
    return identity
end

function M.same_book_identity(book,identity)
    if type(book)~='table' or type(identity)~='table' then return false end
    for _,key in ipairs(identity_fields) do if not equal_field(book,identity,key) then return false end end
    return true
end

function M.index_of(chapters,uid)
    if uid==nil then return nil end
    for index,chapter in ipairs(chapters) do
        if id(chapter)==tostring(uid) then return index,chapter end
    end
end

-- Match the saved spine to the catalog without consulting the live document.
function M.combined_catalog_positions(book,proof,origin)
    local catalog=book and book.chapters
    if not proof or type(proof.order)~='table' or type(proof.items)~='table'
        or type(catalog)~='table' or #catalog==0 or #catalog>20000 then return nil end
    local version=Identity.version(book.bookVersion or book.book_version)
    if version>0 and (proof.book_version or 0)>0 and version~=proof.book_version then return nil end
    local seen,matched,selected,ending,count={},0,nil,nil,0
    for index,row in ipairs(catalog) do
        local uid=id(row)
        if not uid or seen[uid] then return nil end
        seen[uid]=true;count=index
        local member='chapter_'..uid
        if proof.items[member] then
            matched=matched+1
            if proof.order[matched]~=member then return nil end
            if origin==member then selected=index end
            if matched==#proof.order then ending=index end
        end
    end
    if count==#catalog and matched==#proof.order then return selected,ending end
end

function M.combined_shortcut_positions(book,proof,viewport_path,complete,file,trailing_path)
    local current,ending=M.combined_catalog_positions(book,proof,proof.viewport_member)
    if ending and complete and proof.items.cover and viewport_path=='OEBPS/text/cover.xhtml' then current=0 end
    local forward
    if current and complete and trailing_path and proof.rendered_paths then
        local uid=id(book.chapters[current+1])
        -- KOReader already shows the facing page. Step over an adjacent
        -- chapter only if that exact chapter is visible and verified.
        if uid and proof.rendered_paths['chapter_'..uid]==trailing_path
            and require('weread.lib.chapter_cache_claim').chapter_readable(book,file,uid,nil,proof) then
            forward=current+1
        end
    end
    return current,ending,forward
end

function M.combined_main_flow(document)
    return not document.getPageFlow or document:getPageFlow(document:getCurrentPage())==0
end

function M.combined_viewport_path(viewport)
    if not viewport then return nil end
    local document=viewport.document
    local location=require('weread.lib.source_context').location(document,viewport.mode)
    if not location then return nil end
    if viewport.mode=='scroll' then
        local view=viewport.ui.view
        local height=view and view.dimen and view.dimen.h
        if not require('weread.lib.reader_position').contains_anchor(document,
            {view_mode='scroll',pos=location.pos,viewport_height=height},location.xpointer) then return nil end
    end
    local member=require('weread.lib.source_dom').member(document,location.xpointer)
    return member and member.render_path
end

function M.combined_trailing_path(viewport)
    if viewport.mode~='page' or viewport.visible_pages<2 or viewport.page>=viewport.total or not viewport.ui.rolling then return nil end
    local doc=viewport.document
    local ok,point=pcall(doc.getPageXPointer,doc,viewport.page+1)
    local member=ok and require('weread.lib.source_dom').member(doc,point)
    return member and member.render_path or nil
end

-- Identify the visible chapter independently of the catalog's ordering.
function M.file_chapter_uid(evidence)
    if not evidence.combined then return evidence.uid end
    local proof=evidence.proof
    local member=proof and proof.viewport_member
    if member and proof.items[member] then return member:match('^chapter_(.+)$') end
end

-- Authenticate the opened document before applying the saved spine order.
local function combined_index(book,document,proof,viewport)
    if not proof then return nil end
    local verified,opf=require('weread.lib.chapter_cache_claim').document_matches(proof,document,book.book_id or book.bookId)
    if not verified or not M.combined_main_flow(document) then return nil end
    local origin=viewport and require('weread.lib.source_dom').chapter_member(opf,M.combined_viewport_path(viewport))
    if viewport and not origin then return nil end
    local current,ending=M.combined_catalog_positions(book,proof,origin)
    if viewport then return current end
    return ending
end

function M.combined_end(book,document,proof)
    return combined_index(book,document,proof)
end

function M.combined_current(book,viewport,proof)
    if viewport then return combined_index(book,viewport.document,proof,viewport) end
end

local function target_at(catalog,index,direction,expected,combined)
    if not index then return nil end
    local current_id=id(catalog[index])
    if expected and (index~=expected.index or current_id~=expected.current
        or id(catalog[index-1])~=expected.previous or id(catalog[index+1])~=expected.next) then return nil end
    local target=catalog[index+direction]
    local target_id=id(target)
    if not target_id or target_id==current_id or not current_id and not (combined and index==0 and direction==1) then return nil end
    if combined then return target end -- The whole signed order was already checked.
    local current_count,target_count=0,0
    for _,row in ipairs(catalog) do
        local uid=id(row)
        if uid==current_id then current_count=current_count+1 end
        if uid==target_id then target_count=target_count+1 end
    end
    if current_count==1 and target_count==1 then return target end
end

local function terminal_status(catalog,index,direction)
    if not index then return nil end
    local boundary=direction==1 and index==#catalog and 'last' or direction==-1 and index==1 and 'first'
    if not boundary then return nil end
    local uid=id(catalog[index])
    if not uid then return nil end
    for i,row in ipairs(catalog) do
        if i~=index and id(row)==uid then return nil end
    end
    return boundary
end

function M.catalog_step(catalog,index,direction,expected,combined)
    local target=target_at(catalog,index,direction,expected,combined)
    if target then return target,'target' end
    if not expected then return nil,terminal_status(catalog,index,direction) or 'order_unavailable' end
end

-- The worker reads the current catalog and archive. The caller authenticates
-- the open KOReader document and the saved catalog revision before navigation.
function M.prepare_adjacent(host,request,expected,stamp)
    local book=ReadAccess.load_cached_book(host.settings,request.book_id)
    if not book or expected and not M.same_book_identity(book,expected.book) then return nil end
    local earlier=M.earlier_version(book,request.document_version,request.file)
    if expected and expected.earlier_version~=earlier then return nil end
    local catalog,source=Catalog.navigation(host,book,stamp,earlier)
    if source==false then return nil end
    local evidence=host:getChapterFileEvidence(book,request.file,request.viewport_path)
    local proof=evidence.combined and evidence.proof
    local result={identity=M.book_identity(book),catalog=source,file_uid=M.file_chapter_uid(evidence),earlier_version=earlier}
    if proof then result.proof={kind=proof.kind,file_id=proof.file_id,opf_hash=proof.opf_hash} end
    if type(catalog)~='table' or #catalog==0 then
        result.status='order_unavailable';return result
    end
    if not source then return nil end
    book.chapters=catalog
    local index
    if evidence.combined then
        if expected and (not proof or not expected.combined_file or expected.combined_file~=proof.file_id
            or expected.combined_opf~=proof.opf_hash) then return nil end
        if proof then
            local complete=require('weread.lib.chapter_cache_claim').complete(proof,catalog)
            if complete and not expected then
                result.status='last';return result
            end
            local current,ending,forward=M.combined_shortcut_positions(book,proof,request.viewport_path,complete,
                request.file,request.trailing_path)
            if expected and expected.from_trailing_view then index=forward
            elseif expected and expected.from_viewport then index=current
            else index=ending end
        end
    else
        if expected and expected.combined_file then return nil end
        index=M.index_of(catalog,evidence.uid)
        if evidence.retained then result.retained=evidence.uid end
    end
    local target,status=M.catalog_step(catalog,index,request.direction,expected,evidence.combined)
    if target then
        -- Carry only the selected row. A subsequent download can need its
        -- title, source index and resource URL, even if the catalog is on disk.
        local chapter={}
        for key,value in pairs(target) do chapter[key]=value end
        chapter.chapterUid=id(target)
        result.status,result.chapter,result.origin_uid=status,chapter,id(catalog[index])
        return result
    end
    if status then
        result.status=status
        if status~='order_unavailable' then result.origin_uid=id(catalog[index]) end
        return result
    end
end

function M.resolve(host,expected,direction)
    if not host or type(expected)~='table' or type(expected.book)~='table'
        or expected.earlier_version
        or type(expected.book_id)~='string' or type(expected.index)~='number'
        or expected.index%1~=0 or expected.index<1 or (direction~=-1 and direction~=1)
        or not host.settings or type(host.settings.get_book)~='function'
        or type(host.getChapterInfoFromFile)~='function' then return nil end
    local book=ReadAccess.load_cached_book(host.settings,expected.book_id)
    if not book or book.book_id==nil and book.bookId==nil then return nil end
    if not M.same_book_identity(book,expected.book) then return nil end
    local catalog=Catalog.read(host,book)
    if type(catalog)~='table' or #catalog==0 then return nil end
    book.chapters=catalog
    local index,current,combined,partial,proof=host:getChapterInfoFromFile(book,expected.file)
    if expected.combined_file then
        local document=host.ui and host.ui.document
        if not document or document.file~=expected.file or not combined or not partial
            or not proof or proof.file_id~=expected.combined_file
            or proof.opf_hash~=expected.combined_opf then return nil end
        if expected.from_viewport then
            index=M.combined_current(book,require('weread.lib.reader_progress_context').capture(host),proof)
        elseif direction==1 then
            index=M.combined_end(book,document,proof)
        else
            return nil
        end
    elseif combined or id(current)~=expected.current then
        return nil
    end
    local target=target_at(catalog,index,direction,expected,combined)
    if target then return book,target end
end
return M
