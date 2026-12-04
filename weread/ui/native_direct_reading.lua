-- Read E-Ink chapters through an isolated local-only reader, without using Web
-- position coordinates. Network and EPUB preparation run off the UI thread.
local UIManager=require('ui/uimanager')
local Access=require('weread.lib.native_read_access')
local Recovery=require('weread.lib.native_read_recovery')
local Protocol=require('weread.lib.native_position_protocol')
local Catalog=require('weread.lib.native_direct_catalog_store')
local ChapterSearch=require('weread.ui.chapter_search')
local Popup=require('weread.ui.shelf_popup')
local Crypto=require('weread.lib.crypto')
local PluginUtil=require('weread.lib.plugin_util')
local _,T=PluginUtil.tr,PluginUtil.T
local M={}
local catalog_errors={http_401='auth_expired',http_429='rate_limited',transport='transport',timeout='transport',
    http_408='server_unavailable'}
local expired_notice='E-Ink authorization expired. Please authorize again.'
local plan_changed='This download plan changed. Reopen the unfinished downloads list.'
local saved_chapter_changed='The saved E-Ink chapter is damaged or has changed. The file was kept.'

local function capture(settings,store)
    local native=Access.capture(settings,store)
    if not native then return nil end
    return {native=native,base_revision=Crypto.sha256_hex(native.scope.vid..'\0'..tostring(native.scope.epoch))}
end
local function hash(value)
    return type(value)=='string' and #value==64 and value:match('^[a-f0-9]+$')~=nil
end
local function text(value,limit)
    return type(value)=='string' and #value<=limit and not value:find('[%z%c]')
        and require('weread.lib.protocol').utf8_substr(value,#value)==value
end
local function project(model,id)
    if type(model)~='table' or model.book_id~=id or not Protocol.integer(model.version,0,2147483647)
        or not hash(model.reading_digest) or type(model.reading_chapters)~='table'
        or #model.reading_chapters==0 or #model.reading_chapters>20000 then return nil end
    local count,seen,rows=0,{},{}
    for key in pairs(model.reading_chapters) do
        if type(key)~='number' or key%1~=0 or key<1 or key>#model.reading_chapters then return nil end
        count=count+1
    end
    if count~=#model.reading_chapters then return nil end
    for index,row in ipairs(model.reading_chapters) do
        if type(row)~='table' or type(row.chapterUid)~='string' or Protocol.id(row.chapterUid)~=row.chapterUid
            or seen[row.chapterUid] or not text(row.title,2048) or type(row.downloadable)~='boolean'
            or row.wordCountKnown~=nil and type(row.wordCountKnown)~='boolean'
            or row.wordCountKnown==true and not Protocol.integer(row.wordCount,0,100000000)
            or row.wordCountKnown==false and row.wordCount~=nil and row.wordCount~=0
            or row.level~=nil and not Protocol.integer(row.level,0,100)
            or row.chapterIdx~=nil and not Protocol.integer(row.chapterIdx,0,1000000) then return nil end
        seen[row.chapterUid]=true
        rows[index]={chapterUid=row.chapterUid,title=row.title,chapterIdx=row.chapterIdx,downloadable=row.downloadable,
            wordCount=row.wordCountKnown and row.wordCount or nil,wordCountKnown=row.wordCountKnown,level=row.level,
            catalog_order=index,catalog_count=#model.reading_chapters}
    end
    for index,row in ipairs(rows) do
        row.catalog_prev=rows[index-1] and rows[index-1].chapterUid or nil
        row.catalog_next=rows[index+1] and rows[index+1].chapterUid or nil
    end
    return {book_id=id,version=model.version,reading_digest=model.reading_digest,chapters=rows}
end
M.project=project

-- A section starts where the next chapter is deeper. Count actual ancestors
-- so a catalog that skips level numbers does not over-indent its titles.
local function chapter_outline(rows,visible)
    local sections,depths,headings,parents={},{},{},{}
    for index,row in ipairs(rows) do
        local level=row.level or 1
        while #parents>0 and parents[#parents].level>=level do parents[#parents]=nil end
        if #parents>0 then depths[index]=math.min(#parents,3) end
        local target=not visible and index or visible[index]
        if target then
            for i=#parents,1,-1 do
                if parents[i].target then break end
                parents[i].target=target
            end
        end
        local following=rows[index+1]
        if following and (following.level or 1)>level then
            local section={order=index,title=row.title,level=level,depth=depths[index],target=target}
            sections[#sections+1]=section
            headings[index]=true
            parents[#parents+1]=section
        end
    end
    local available={}
    for _,section in ipairs(sections) do
        if section.target then available[#available+1]=section end
    end
    if #available>0 then return available,depths,headings end
end

local function saved_catalog_entry(rows,anchor)
    local function digest(row)
        local saved=row.source_catalog_sha256
        if saved and row.catalog_sha256 and saved~=row.catalog_sha256 then return nil end
        return saved or row.catalog_sha256
    end
    if anchor and digest(anchor) then return anchor end
    local entry,edition
    for _,row in ipairs(rows) do
        local bound=digest(row)
        if bound then
            if entry and (edition~=bound or entry.book_version~=row.book_version) then return nil end
            if not entry or not entry.catalog_sha256 and row.catalog_sha256 then entry,edition=row,bound end
        end
    end
    return entry
end

local function arrange_saved_catalog(rows,catalog)
    local orders=Catalog.saved_orders(catalog,rows)
    if not orders then return rows end
    local positions={}
    for index=1,#rows do positions[index]=index end
    table.sort(positions,function(a,b)
        local left,right=orders[a] or math.huge,orders[b] or math.huge
        if left~=right then return left<right end
        return a<b
    end)
    local sorted,visible={},{}
    for index,old_index in ipairs(positions) do
        local order=orders[old_index]
        sorted[index]=rows[old_index]
        if order and not visible[order] then visible[order]=index end
    end
    local sections,depths,headings
    if catalog.schema==2 then sections,depths,headings=chapter_outline(catalog.chapters,visible) end
    local layout={}
    for index,old_index in ipairs(positions) do
        local order=orders[old_index]
        layout[index]=order and {order=order,depth=depths and depths[order],heading=headings and headings[order]} or false
    end
    return sorted,{rows=layout,sections=sections}
end

local function current_row(rows,entry,catalog)
    if not entry or catalog and entry.book_version~=catalog.version then return nil end
    for index,row in ipairs(rows) do
        if catalog then
            if row.chapterUid==entry.chapter_uid then return index end
        elseif row.chapter_uid==entry.chapter_uid and row.book_version==entry.book_version
            and row.key==entry.key and row.copy==entry.copy and row.source_sha256==entry.source_sha256 then
            return index
        end
    end
end

local function saved_neighbor(rows,anchor,direction,current_index,outline)
    if not direction or not current_index then return end
    local reference=Catalog.trusted_reference(anchor)
    local layout=outline and outline.rows
    local current_layout=layout and layout[current_index]
    local order=current_layout and current_layout.order or reference and reference.catalog_order
    if not order then return end
    local neighbor,distance=nil,math.huge
    for index,row in ipairs(rows) do
        local row_layout=layout and layout[index]
        local candidate=not current_layout and Catalog.trusted_reference(row)
        local position=current_layout and row_layout and row_layout.order
        if reference and candidate and candidate.book_version==reference.book_version
            and candidate.catalog_sha256==reference.catalog_sha256 and candidate.catalog_count==reference.catalog_count then
            position=candidate.catalog_order
        end
        local steps=position and (position-order)*direction
        if steps and steps>0 and steps<distance then neighbor,distance=index,steps end
    end
    return neighbor
end

local function cloud_row(rows,hint)
    if type(hint)~='table' or not Protocol.id(hint.uid) then return nil end
    for index,row in ipairs(rows) do
        if row.chapterUid==hint.uid and (row.chapterIdx==nil or hint.idx==nil or row.chapterIdx==hint.idx) then return index end
    end
end

local function direct_chapter(catalog,cloud)
    if type(cloud)~='table' then return end
    if cloud.unstarted==true then return catalog.chapters[1] end
    local index=cloud_row(catalog.chapters,cloud)
    local chapter=index and catalog.chapters[index]
    local position=chapter and cloud.target
    if position and require('weread.lib.native_direct_resume').valid_target(position)
        and position.book_id==catalog.book_id and position.chapter_uid==chapter.chapterUid
        and position.chapter_idx==cloud.idx then return chapter,position end
end

local function connected(host)
    return host.isNetworkConnected and host:isNetworkConnected()
        or not host.isNetworkConnected and host:isNetworkOnline()
end

local matches_catalog=Catalog.matches_chapter

local function valid_saved_rows(rows,id,vid,chapter_uid,matches)
    local cache=require('weread.lib.native_direct_cache')
    if type(rows)~='table' or #rows>cache.MAX_ENTRIES then return false end
    local count,seen=0,{}
    for index in pairs(rows) do
        if not Protocol.integer(index,1,#rows) then return false end
        count=count+1
    end
    if count~=#rows then return false end
    for _,entry in ipairs(rows) do
        if not cache.valid_entry(entry,id,vid) or chapter_uid and entry.chapter_uid~=chapter_uid
            or matches and not matches(entry)
            or entry.pending_offline~=nil and entry.pending_offline~=true then
            return false
        end
        local identity=entry.key..':'..tostring(entry.copy)
        if seen[identity] then return false end
        seen[identity]=true
    end
    return true
end

function M.cancel(host,catalog_view,collected)
    local ctx=host._native_direct_reading
    if not ctx or catalog_view and ctx.catalog_owner~=catalog_view then return end
    if ctx.save_browse then ctx.save_browse() end
    host._native_direct_reading=nil
    if host._native_direct_worker then host._native_direct_worker:cancel(collected)
    elseif collected then collected() end
    if host._native_direct_worker then host._native_direct_worker.timeout=180 end
    Recovery.cancel(host,ctx)
    if ctx.busy and host.busy_message==ctx.busy then host:closeBusy() end
    ctx.busy=nil
    local copies=ctx.copy_menu;ctx.copy_menu=nil
    if copies then UIManager:close(copies) end
    local menu=ctx.menu;ctx.menu=nil
    if menu then UIManager:close(menu) end
    local confirm=ctx.confirm;ctx.confirm=nil
    if confirm then UIManager:close(confirm) end
    if ctx.pending_shelf_redraw then Popup.resumeMetadata(host,ctx) end
end

function M.view_changed(host)
    local ctx=host._native_direct_reading
    if ctx and ctx.reader_current and not ctx.reader_current() then M.cancel(host) end
end

function M.network_disconnected(host)
    local ctx=host._native_direct_reading
    if not ctx then return end
    if ctx.phase=='batch' and ctx.on_batch_interrupted then ctx.on_batch_interrupted()
    elseif ctx.phase=='catalog' and ctx.on_resume_interrupted then ctx.on_resume_interrupted(ctx.batch_started)
    elseif ctx.phase=='catalog' and ctx.busy and ctx.on_batch_catalog_disconnected then ctx.on_batch_catalog_disconnected()
    elseif ctx.busy and ctx.on_read_disconnected and (ctx.phase=='catalog' or ctx.phase=='chapter') then
        ctx.on_read_disconnected()
    end
end

function M.start(host,book,view,options)
    local from_reader=type(options)=='table' and options.from_reader==true
    local shelf_current=type(options)=='table' and options.shelf_current
    local from_shelf=type(shelf_current)=='function'
    local requested_uid=type(options)=='table' and options.saved_chapter_uid or nil
    local catalog_uid=requested_uid and Protocol.id(requested_uid)
    local cached=type(options)=='table' and options.cached==true
    local reader_current=from_reader and type(options.reader_current)=='function' and options.reader_current
    local reader_fallback=catalog_uid and type(reader_current)=='function'
    if requested_uid and (not catalog_uid or not cached or from_shelf or from_reader and not reader_fallback) then return false end
    local saved_fallback=catalog_uid~=nil and type(options.on_saved_unavailable)=='function'
    local catalog_owner=catalog_uid and not from_reader and view or nil
    local owner_key=from_reader and 'ui' or from_shelf and 'shelf_view'
        or catalog_uid and '_chapter_list_view' or '_book_detail_view'
    if type(book)~='table' or not view or host[owner_key]~=view then return false end
    if catalog_owner and view._catalog_closed then return false end
    if from_shelf and (from_reader or not shelf_current()) then return false end
    local settings,library,reader=host.settings,host.library_db,host.ui
    local document=reader and reader.document
    if reader_fallback then
        if not document or not reader_current() then return false end
    elseif from_reader and not require('weread.lib.native_direct_path').contains(host.settings,document and document.file) then
        return false
    end
    local cleanup=package.loaded['weread.ui.native_direct_cleanup'];if cleanup then cleanup.cancel(host) end
    local id=Protocol.id(book.book_id or book.bookId)
    if not id then return false end
    local offline_notice=cached and options.offline_notice
    local offline=cached or not connected(host)
    local browse=cached and require('weread.lib.native_saved_browse')
    if browse and not browse.manual(options) then browse=nil end
    local repair_images=type(options)=='table' and options.repair_images==true
    local batch=repair_images or type(options)=='table' and options.batch==true
    local resume_plan=type(options)=='table' and options.resume_plan or nil
    local saved_plan=type(options)=='table' and options.saved_plan or nil
    local batch_title=_(repair_images and 'Recover missing images in downloaded chapters' or 'Download E-Ink chapters')
    if batch and offline and (repair_images or resume_plan) then host:showOffline(batch_title);return false end
    local scope=host.settings.get_auth_scope and host.settings:get_auth_scope()
    if not scope or not host.settings:auth_scope_matches(scope) then
        if catalog_uid then return false end
        host:showInfo(_('Sign in to the account that saved these E-Ink chapters.'))
        return false
    end
    local plan_store
    local Plan=require('weread.lib.native_direct_batch_plan')
    if saved_plan then
        if not cached or not from_shelf or batch or catalog_uid or not host.library_db then return false end
        plan_store=Plan:new(host.library_db,scope)
        if not plan_store:verified(saved_plan,id) then host:showInfo(_(plan_changed));return false end
    end
    local Cache=require('weread.lib.native_direct_cache')
    if catalog_uid and not Cache.book_directory(host.settings,scope.vid,id) then return false end
    local anchor=type(options)=='table' and options.anchor or nil
    if anchor and not Cache.valid_entry(anchor,id,scope.vid) then anchor=nil end
    if from_reader and anchor and not batch and not reader_current then
        local Context=require('weread.lib.source_context')
        local function location() return Context.location(document,view.view and view.view.view_mode) end
        local opening=location()
        if opening then reader_current=function() return Context.same_location(opening,location()) end end
    end
    local link_target=type(options)=='table' and options.unavailable_link_target
    if link_target and (not from_reader or not cached or not reader_current or not anchor
        or Protocol.id(link_target)~=link_target) then return false end
    local function same_link_edition(entry)
        return not link_target or entry.chapter_uid~=link_target and entry.book_version==anchor.book_version
            and (anchor.source_catalog_sha256 and anchor.source_catalog_sha256==entry.source_catalog_sha256
                or not anchor.source_catalog_sha256 and anchor.book_version>0)
    end
    local target=type(options)=='table' and options.target or nil
    if target and (not from_reader or cached or batch or type(target)~='table' or not anchor or not Catalog.trusted_reference(anchor)
        or target.direction~=1 and target.direction~=-1
        or target.from_uid~=anchor.chapter_uid or target.catalog_sha256~=anchor.catalog_sha256
        or target.book_version~=anchor.book_version or target.count~=anchor.catalog_count
        or target.order~=anchor.catalog_order+target.direction
        or not target.uid or target.uid~=anchor[target.direction==1 and 'catalog_next' or 'catalog_prev']) then return false end
    local failed_copy=type(options)=='table' and options.failed_copy or nil
    if failed_copy and (not (cached or target) or not Cache.valid_entry(failed_copy,id,scope.vid)
        or target and (failed_copy.chapter_uid~=target.uid
            or (failed_copy.source_catalog_sha256 or failed_copy.catalog_sha256)~=target.catalog_sha256
            or failed_copy.book_version~=target.book_version)) then return false end
    local resume_fallback=cached and not from_reader and (failed_copy or options.resume_fallback==true)
    local adjacent_direction=type(options)=='table' and options.adjacent_direction
    if adjacent_direction and (not from_reader or batch or target or not anchor or Catalog.trusted_reference(anchor)
        or adjacent_direction~=-1 and adjacent_direction~=1) then return false end
    local saved_direction=type(options)=='table' and options.saved_direction
    if saved_direction and (not from_reader or not cached or batch or not anchor
        or saved_direction~=-1 and saved_direction~=1) then return false end
    saved_direction=saved_direction or target and target.direction or adjacent_direction
    if target and offline then
        offline_notice='Chapter unavailable offline'
        target=nil
    end
    local want_cloud_chapter=not from_reader and not anchor and not batch and not target
        and type(options)=='table' and options.cloud_chapter==true
    local standard_read=want_cloud_chapter and type(options.standard_read)=='function' and options.standard_read
    local selected=not offline and capture(host.settings) or nil
    local fallback_reason,offer_standard,catalog_notice
    if not offline and (not selected or selected.native.renewal_pending) then
        fallback_reason='E-Ink authorization is required to read these chapters.'
        if batch then host:showInfo(_(fallback_reason));return false end
        offline,selected,target=true,nil,nil
        offer_standard=true
    end
    local title=text(book.title,2048) and book.title or id
    local author=text(book.author,2048) and book.author or ''
    local ctx={epoch=host.discovery_epoch or 0,session=host._reader_session_gen,document=document,
        file=document and document.file,account=host.library_db and host.library_db:accountKey(),selected=selected,
        book={book_id=id,title=title,author=author},scope=scope,offline=offline,target=target,batch=batch,
        shelf_owner=from_shelf and view or nil,catalog_owner=catalog_owner}
    if batch and not repair_images and host.library_db then
        ctx.batch_store=Plan:new(host.library_db,scope)
    end
    if batch and offline and not ctx.batch_store then host:showOffline(batch_title);return false end
    if resume_plan and (not ctx.batch_store or not ctx.batch_store:verified(resume_plan,id)) then return false end
    M.cancel(host)
    host._native_direct_reading=ctx
    local function session_current()
        local now=host.ui and host.ui.document
        return not host._weread_suspended and host.ui==reader and host.settings==settings and host.library_db==library
            and host._reader_session_gen==ctx.session
            and now==ctx.document and (not now or now.file==ctx.file)
            and (not library or library:accountKey()==ctx.account) and settings:auth_scope_matches(ctx.scope)
    end
    local function origin_current()
        return session_current() and host[owner_key]==view
            and (not from_shelf or shelf_current())
            and (not catalog_owner or not view._catalog_closed)
            and (host.discovery_epoch or 0)==ctx.epoch
    end
    function ctx.open_chapter(result,handoff)
        local path,entry=result.path,result.saved_entry
        local open_options
        if entry then
            local archive_stamp=result.open_snapshot and result.open_snapshot.archive
            handoff=require('weread.ui.native_home_resume').for_verified_open(path,entry,scope,handoff,archive_stamp)
            local Context=document and require('weread.lib.source_context')
            local function location()
                return Context.location(document,reader.view and reader.view.view_mode)
            end
            local page=Context and location()
            open_options={dispatch_guard=function(closed)
                -- Closing the overlays retires their epoch. The source reader remains current.
                if not session_current() or host._native_direct_reading
                    or (host.discovery_epoch or 0)~=ctx.epoch+(closed and 1 or 0)
                    or page and not Context.same_location(page,location()) then return false end
                if Cache.open_current(settings,scope.vid,entry,result) then return true end
                host:showInfo(_(saved_chapter_changed))
                return false
            end}
        end
        M.cancel(host)
        return host:openFile(path,handoff,nil,nil,open_options)
    end
    local function worker_view_current()
        return host._native_direct_reading==ctx and origin_current()
    end
    local function saved_plan_current(is_current)
        local latest=plan_store:read(id,is_current)
        return latest and latest.revision==saved_plan.revision and latest.digest==saved_plan.digest
            and latest.version==saved_plan.version and latest.count==saved_plan.count
            and latest.first==saved_plan.first and latest.last==saved_plan.last
    end
    local function view_current()
        return worker_view_current() and (not reader_current or reader_current())
    end
    if resume_plan and type(options.on_resume_interrupted)=='function' then
        ctx.on_resume_interrupted=function(transferring,read_saved)
            local live=view_current()
            M.cancel(host)
            if live and origin_current() then options.on_resume_interrupted(transferring,read_saved) end
        end
    end
    local function saved_unavailable()
        M.cancel(host)
        if origin_current() and (not reader_current or reader_current()) then options.on_saved_unavailable() end
    end
    if reader_current then ctx.reader_current=view_current end
    local current,worker_current=view_current,worker_view_current
    local function select_access(native)
        current=Access.guard(host.settings,view_current,native)
        worker_current=Access.guard(host.settings,worker_view_current,native)
    end
    if not offline then select_access(selected.native) end
    local function phase_guard(phase)
        return (phase=='offline_open' or phase=='saved_matches' or phase=='offline_download_catalog'
            or phase=='queue_download') and view_current or current
    end
    local function close_busy()
        if ctx.busy and host.busy_message==ctx.busy then host:closeBusy() end
        ctx.busy=nil
    end
    local function cancel_request()
        ctx.generation=ctx.generation+1
        host._native_direct_worker:cancel()
        Recovery.cancel(host,ctx)
        ctx.renewing=nil
    end
    local function stop_chapter_open()
        ctx.generation=ctx.generation+1
        ctx.entry=nil
        ctx.chapter=nil
        ctx.cloud_target=nil
        ctx.recovery_attempted=nil
        ctx.mark_unavailable=nil
        host._native_direct_worker:cancel()
        close_busy()
    end
    local show_chapter_menu,online_filter
    local function show_resume_catalog(after_close)
        local cloud=ctx.auto_open;ctx.auto_open=nil
        local copies=ctx.copy_menu;ctx.copy_menu=nil
        if copies then UIManager:close(copies) end
        stop_chapter_open()
        local function show()
            if host._native_direct_reading~=ctx then return end
            if current() then show_chapter_menu(ctx.catalog.chapters,nil,nil,cloud) else M.cancel(host) end
        end
        if after_close then UIManager:nextTick(show) else show() end
    end
    local function show_confirmation(dialog,on_dismiss)
        ctx.confirm=dialog
        local closed=dialog.onCloseWidget
        dialog.onCloseWidget=function(widget,...)
            if ctx.confirm==widget then
                ctx.confirm=nil
                if on_dismiss then on_dismiss() else M.cancel(host) end
            end
            if closed then return closed(widget,...) end
        end
        UIManager:show(dialog)
    end
    local function open_batch_saved()
        if origin_current() and (not reader_current or reader_current()) and not host._native_direct_reading and not host.busy_message then
            M.start(host,ctx.book,view,{cached=true,from_reader=from_reader,anchor=anchor,reader_current=reader_current,
                shelf_current=from_shelf and shelf_current or nil})
        end
    end
    if batch then
        ctx.on_batch_interrupted=function()
            local live=view_current()
            M.cancel(host,nil,live and function()
                UIManager:nextTick(function()
                    if not origin_current() or host._native_direct_reading or host.busy_message then return end
                    if ctx.on_resume_interrupted then
                        options.on_resume_interrupted(true)
                        return
                    end
                    local message=repair_images and 'Image recovery stopped. Existing and completed copies were kept.'
                        or 'The download connection was interrupted. Completed chapters were kept. Reconnect to retry.'
                    local dialog=require('ui/widget/confirmbox'):new{
                        text=_(message),ok_text=_('Saved E-Ink chapters'),cancel_text=_('Close'),
                        ok_callback=open_batch_saved,
                    }
                    UIManager:show(dialog)
                end)
            end or nil)
        end
    end
    local function can_read_standard()
        return standard_read and view_current() and connected(host)
            and require('weread.lib.shelf_source').web_access(host.settings)~=nil
    end
    local function confirm_alternative(notice,question,label,available,open)
        ctx.generation=(ctx.generation or 0)+1
        close_busy()
        local dialog
        dialog=require('ui/widget/confirmbox'):new{
            text=notice..'\n\n'..question,
            ok_text=label,cancel_text=_('Cancel'),keep_dialog_open=true,
            ok_callback=function()
                if ctx.confirm~=dialog then return end
                local choice=available()
                M.cancel(host)
                if choice and origin_current() then open(choice) end
            end,
            cancel_callback=function()
                if ctx.confirm==dialog then ctx.confirm=nil;M.cancel(host) end
            end,
        }
        show_confirmation(dialog)
    end
    local load_download=view._download_book_record
    if from_shelf and view._discovery_tab=='downloads' then
        load_download=function() return require('weread.ui.download_library').load_book(host,id) end
    end
    local function cached_standard_record()
        if not resume_fallback or not view_current() then return end
        if load_download then return load_download() end
        local record=require('weread.lib.read_access').load_cached_book(host.settings,id)
        if record and (not record._library_account_key or record._library_account_key==ctx.account) then return record end
    end
    local function cached_standard_copy(kind)
        local record=cached_standard_record()
        if record and (host:bookRecordHasDownload(record) or kind=='paused'
            and require('weread.ui.checkpoint_reading').has_workspace(host,record)) then return record end
    end
    local function open_cached_standard(record)
        local origin=from_shelf and {owner=view,current=origin_current,load_book=load_download} or nil
        return host:readCachedCopy(record,not from_shelf and view or nil,origin)
    end
    local function open_retained_standard(notice)
        local record=cached_standard_record()
        if not record then return false end
        local Retained=require('weread.ui.retained_chapters')
        if not Retained.may_have_copies(host,record) then return false end
        M.cancel(host)
        local function fallback_current()
            return origin_current() and not host._native_direct_reading and not host._native_home_resume
        end
        local function unavailable()
            if fallback_current() then host:showInfo(notice) end
        end
        if fallback_current() and not Retained.offer(host,record,view,fallback_current,unavailable) then unavailable() end
        return true
    end
    local function fail(message,close_catalog,try_standard,try_retained)
        if host._native_direct_reading~=ctx then return end
        local notice=_(message or 'Could not prepare the E-Ink chapter. Please try again.')
        if try_standard and can_read_standard() then
            confirm_alternative(notice,_('Continue with standard reading?'),_('Use standard reading'),
                can_read_standard,standard_read)
            return
        end
        if try_retained and open_retained_standard(notice) then return end
        local live=view_current()
        if live and not close_catalog and ctx.busy and phase_guard(ctx.phase)() then
            if ctx.auto_open then show_resume_catalog()
            elseif ctx.menu then stop_chapter_open()
            else M.cancel(host) end
        else M.cancel(host) end
        if live then host:showInfo(notice) end
    end
    if not host._native_direct_worker then
        local ok,worker=pcall(function() return require('weread.lib.memory_worker'):new{
            scheduler=UIManager,codec=host.client,max_bytes=8*1024*1024,timeout=180} end)
        if not ok then fail();return reader_fallback==true or saved_fallback end
        host._native_direct_worker=worker
    end
    local launch
    local function load_chapters(phase)
        close_busy()
        ctx.phase=phase
        local busy
        local message=phase=='queue_download' and 'Checking the download task…\nTap or press a key to cancel.'
            or (phase=='offline_list' or phase=='offline_download_catalog') and 'Loading saved E-Ink chapters...'
            or 'Loading E-Ink chapters...'
        host:showBusy(_(message),function()
            if host._native_direct_reading==ctx and ctx.busy==busy then M.cancel(host) end
        end)
        busy=host.busy_message;ctx.busy=busy
        launch()
    end
    local function use_saved_chapters(message,try_standard,notice)
        fallback_reason=message or 'Could not prepare the E-Ink chapter. Please try again.'
        offer_standard=try_standard
        offline_notice=notice or offline_notice
        offline,ctx.offline,ctx.selected=true,true,nil
        ctx.target,ctx.chapter,ctx.catalog=nil,nil,nil
        ctx.auto_open,ctx.cloud_target=nil,nil
        current,worker_current=view_current,worker_view_current
        local menu=ctx.menu;ctx.menu=nil
        if menu then UIManager:close(menu) end
    end
    local function load_saved_chapters(message,try_standard,notice)
        use_saved_chapters(message,try_standard,notice)
        load_chapters('offline_list')
    end
    local function catalog_unavailable(message,try_standard)
        if ctx.batch or not view_current() or not ctx.target and (ctx.phase~='catalog' or ctx.catalog) then
            fail(message,true,try_standard);return
        end
        load_saved_chapters(message,try_standard)
    end
    local function begin_open(phase,missing_notice,show_saved_list,outage)
        close_busy()
        ctx.phase,ctx.saved_notice=phase,missing_notice
        ctx.show_saved_list=show_saved_list
        ctx.chapter_outage=outage
        if phase=='saved_matches' and (ctx.menu or outage) then ctx.cloud_target=nil end
        local busy
        host:showBusy(_(phase=='chapter' and 'Preparing E-Ink chapter...' or 'Checking saved E-Ink chapter...'),function()
            if host._native_direct_reading~=ctx or ctx.busy~=busy then return end
            if ctx.menu and not ctx.renewing and phase_guard(phase)() then stop_chapter_open()
            else M.cancel(host) end
        end)
        busy=host.busy_message;ctx.busy=busy
        launch()
    end
    if not offline and (from_reader or not batch) then
        ctx.on_read_disconnected=function()
            if not view_current() then M.cancel(host);return end
            cancel_request()
            if ctx.phase=='chapter' then
                begin_open('saved_matches',nil,true,true)
            else
                load_saved_chapters('No verified chapters are available to read offline.',false,
                    ctx.target and 'Chapter unavailable offline' or nil)
            end
        end
    end
    local function try_saved_choice(message)
        if ctx.phase~='chapter' or not ctx.menu or not view_current() then return false end
        begin_open('saved_matches',message)
        return true
    end
    local function show_saved_copies(rows,complete_only)
        close_busy()
        local labels=require('weread.ui.native_direct_copies').labels(rows)
        local items,menu={}
        for index,label in ipairs(labels) do items[index]={text=label,copy_index=index} end
        menu=host:showList(_('Choose a saved chapter copy'),items,nil,{
            subtitle=_(complete_only and 'Each copy keeps its own reading position.'
                or 'Each copy keeps its own reading position. Reopen online to retry missing images.'),
            on_choice=function(item)
                local index=type(item)=='table' and item.copy_index
                if not menu or ctx.copy_menu~=menu or ctx.busy or not index or items[index]~=item then return end
                if not view_current() then M.cancel(host);return end
                ctx.entry=rows[index]
                begin_open('offline_open')
            end,
        })
        if not menu then fail();return end
        ctx.copy_menu=menu
        local closed=menu.onCloseWidget
        menu.onCloseWidget=function(widget,...)
            if ctx.copy_menu==widget then
                ctx.copy_menu=nil
                if ctx.auto_open then show_resume_catalog(true)
                elseif ctx.busy then stop_chapter_open() end
            end
            if closed then return closed(widget,...) end
        end
    end
    local function renew()
        local generation=ctx.generation
        local function renewal_current() return ctx.generation==generation and view_current() end
        local function unavailable()
            if not try_saved_choice(expired_notice) then catalog_unavailable(expired_notice,true) end
        end
        local started=Recovery.start(host,ctx,ctx.selected,{capture=capture,is_current=renewal_current,
            stale=function()
                if ctx.generation~=generation then return end
                if not try_saved_choice(expired_notice) and host._native_direct_reading==ctx then M.cancel(host) end
            end,
            complete=function(ok,fresh)
                if not renewal_current() then return end
                ctx.selected=fresh
                if not ok then unavailable();return end
                select_access(fresh.native)
                launch()
            end})
        if not started then unavailable() end
    end
    show_chapter_menu=function(rows,picker,saved_outline,cloud_chapter,standard_copy,edition)
        if #rows==0 then
            if saved_plan then fail('No saved E-Ink chapters are available in this download range.');return end
            if catalog_uid then
                if saved_fallback then
                    return saved_unavailable()
                end
                fail('This chapter is not saved on this device. Connect to download it.');return
            end
            if standard_copy=='epub' or standard_copy=='paused' then
                local paused=standard_copy=='paused'
                confirm_alternative(_('The last E-Ink chapter is unavailable.'),
                    _(paused and 'Open chapters saved by the paused standard download?'
                        or 'Open the standard downloaded copy at its saved reading position?'),
                    _(paused and 'Downloaded chapters' or 'Read cached copy'),
                    function() return cached_standard_copy(standard_copy) end,open_cached_standard)
                return
            end
            local message=from_reader and offline_notice or fallback_reason
                or 'No usable saved E-Ink chapters for this book and account. Existing files are kept.'
            if offline and type(options)=='table' and type(options.on_catalog_unavailable)=='function' then
                local notice=_(message)
                M.cancel(host)
                if origin_current() and not options.on_catalog_unavailable(notice) then host:showInfo(notice) end
                return
            end
            fail(message,nil,offer_standard,true);return
        end
        close_busy()
        local sections,depths,headings
        if saved_outline then
            sections=saved_outline.sections
        elseif not offline or picker then sections,depths,headings=chapter_outline(rows) end
        local saved_labels=offline and not picker and require('weread.ui.native_direct_copies').labels(rows)
        local empty_title=_('Untitled chapter')
        local filter_titles=ChapterSearch.title_filter(rows,empty_title,offline)
        local carry=offline and online_filter
        online_filter=nil
        local current_index
        if picker then
            local row=anchor and rows[anchor.catalog_order]
            if row and matches_catalog(anchor,row,ctx.catalog) then current_index=anchor.catalog_order end
        else
            current_index=current_row(rows,anchor,ctx.catalog)
        end
        if current_index and offline and from_reader
            and not require('weread.ui.cached_chapter_open').active_file_stamp(host,ctx.file) then
            current_index=nil
        end
        local adjacent_index,adjacent_notice
        if adjacent_direction and not offline then
            local current_chapter=current_index and rows[current_index]
            if ctx.catalog.version==0 or anchor.source_catalog_sha256 and anchor.source_catalog_sha256~=ctx.catalog.reading_digest
                or current_chapter and anchor.chapter_idx~=nil
                and current_chapter.chapterIdx~=anchor.chapter_idx then current_index=nil end
            if current_index then
                local index=current_index+adjacent_direction
                if rows[index] then adjacent_index=index
                else adjacent_notice=_(adjacent_direction==1 and 'You have reached the last chapter.'
                    or 'You have reached the first chapter.') end
            end
            adjacent_notice=adjacent_notice or _('Choose a chapter from the updated list.')
        end
        local subtitle=picker and picker.subtitle
            or offline_notice and _(offline_notice)
            or (failed_copy or resume_fallback) and _('The last E-Ink chapter is unavailable. Choose another saved chapter.')
            or fallback_reason and _('The online catalog is unavailable. Showing saved chapters.')
            or saved_plan and T(_('Download range · %1–%2'),saved_plan.first,saved_plan.last)
            or offline and _('Each copy keeps its own reading position. Reopen online to retry missing images.')
            or catalog_notice or adjacent_notice or _('Online: sync position or save selected highlights and private thoughts.')
        local neighbor_index=offline and saved_neighbor(rows,anchor,saved_direction,current_index,saved_outline)
        local neighbor_label=neighbor_index and _(saved_direction==1 and 'Next saved chapter' or 'Previous saved chapter')
        local cloud_index=not current_index and cloud_row(rows,cloud_chapter) or nil
        local initial_index=picker and picker.start or adjacent_index or neighbor_index or current_index or cloud_index
        local screen=require('device').screen
        local indent=sections and screen:scaleBySize(16)
        -- A single item per page can otherwise make the keyboard shortcut
        -- as wide as the screen, leaving no room for chapter titles.
        local shortcut_width=screen:scaleBySize(24)
        local search=''
        local unavailable={}
        local by_index,menu,unfiltered_position
        local matches,counts
        local saved,write,positions
        if browse and edition then
            saved,write=browse.open(library,ctx,edition,anchor)
            positions=require('weread.lib.saved_chapter_browse')
        end
        local restoring=saved~=nil
        local selected_copy,focus_at_selection
        local function save()
            if not write or restoring or ctx.menu~=menu or not view_current() then return end
            local focus=menu:getFocusItem()
            local visible=positions.position(menu.item_table,{first=menu:getFirstVisibleItemIndex(),focus=focus and focus.idx})
            if selected_copy and visible.focus==focus_at_selection then visible.focus=selected_copy end
            if search=='' then write(search,visible)
            else
                local base=unfiltered_position or {}
                write(search,{first=browse.copy_id(rows[base.index]),focus=browse.copy_id(rows[base.focus])},visible)
            end
        end
        local current_prefix=_('Current chapter')..' · '
        local function items()
            local result={}
            by_index={}
            for number=1,(matches and #matches or #rows) do
                local index=matches and matches[number] or number
                local row=rows[index]
                local chapter_title=row.title~='' and row.title or empty_title
                local chapter_layout=saved_outline and saved_outline.rows[index]
                local order=not offline and index or chapter_layout and chapter_layout.order
                local heading=chapter_layout and chapter_layout.heading or headings and headings[index]
                local depth=chapter_layout and chapter_layout.depth or depths and depths[index]
                local label=picker and T('%1. %2',index,chapter_title)
                    or ChapterSearch.label(chapter_title,order or row.catalog_order,counts,saved_labels and saved_labels[index])
                if (not offline or picker) and not row.downloadable then label=label..'  ·  '.._('Unavailable') end
                if row.pending_offline then label=label..'  ·  '.._('Offline position to review') end
                if index==current_index then label=current_prefix..label
                elseif index==neighbor_index then label=neighbor_label..' · '..label
                elseif index==adjacent_index then label=_(adjacent_direction==1 and 'Next chapter' or 'Previous chapter')..' · '..label
                elseif index==cloud_index then label=_('Cloud reading chapter')..' · '..label end
                local item={text=label,select_enabled=not unavailable[index] and (picker~=nil or offline or row.downloadable),
                    chapter_index=index,mandatory=unavailable[index] and _('Unavailable offline') or nil,
                    chapter_id=write and browse.copy_id(row) or nil,
                    bold=heading,indent=depth and depth*indent,
                    shortcut_icon_width=shortcut_width}
                result[number],by_index[index]=item,item
            end
            if #result==0 then
                result[1]={text=_('No matching chapters.'),select_enabled=false,shortcut_icon_width=shortcut_width}
            end
            return result
        end
        local menu_title=picker and picker.title or _(catalog_uid and 'Choose a saved chapter copy'
            or offline and 'Saved E-Ink chapters' or 'E-Ink chapters')
        local reader_saved=offline and from_reader
        local offer_download=catalog_owner and saved_fallback and options.offer_standard_download
        local show_actions=sections or standard_copy or offer_download
        menu=host:showList(menu_title,items(),nil,
            {subtitle=subtitle,left_icon=show_actions and 'appbar.menu' or 'appbar.search',on_choice=function(item)
                local index=type(item)=='table' and item.chapter_index
                if ctx.menu~=menu or ctx.busy or ctx.copy_menu or not index
                    or by_index[index]~=item or not item.select_enabled then return end
                if (reader_saved or write) and (menu._shelf_popup or not item.idx or menu.item_table[item.idx]~=item
                    or menu:getPageNumber(item.idx)~=menu.page) then return end
                if not view_current() then M.cancel(host);return end
                if write then
                    restoring=false
                    local focus=menu:getFocusItem()
                    focus_at_selection=focus and focus.entry and focus.entry.chapter_id
                    selected_copy=item.chapter_id;save()
                end
                ChapterSearch.cancel(host,menu)
                if picker then
                    if not view_current() then M.cancel(host);return end
                    ctx.menu=nil;UIManager:close(menu)
                    picker.choose(index);return
                end
                Popup.close(menu)
                if offline then
                    ctx.entry=rows[index]
                    ctx.mark_unavailable=function()
                        if ctx.menu~=menu or by_index[index]~=item then return end
                        selected_copy=nil
                        unavailable[index]=true
                        if index==current_index then
                            current_index=nil
                            item.text=item.text:sub(#current_prefix+1)
                        end
                        ChapterSearch.mark_unavailable(menu,item)
                    end
                    begin_open('offline_open')
                else
                    ctx.chapter=rows[index]
                    ctx.cloud_target=index==cloud_index and cloud_chapter.target or nil
                    if not connected(host) then begin_open('saved_matches',nil,nil,true)
                    elseif current() then begin_open('chapter')
                    else begin_open('saved_matches',expired_notice) end
                end
            end})
        if not menu then M.cancel(host);return end
        ctx.menu=menu
        if write then
            ctx.save_browse=save
            local flush=menu.onFlushSettings
            menu.onFlushSettings=function(widget,...)
                save()
                if flush then return flush(widget,...) end
            end
        end
        if reader_saved then
            local goto_page=menu.onGotoPage
            menu.onGotoPage=function(widget,page,...)
                if widget.page~=page and ctx.menu==widget and ctx.busy and ctx.phase=='offline_open' then
                    stop_chapter_open()
                end
                return goto_page(widget,page,...)
            end
        end
        local closed=menu.onCloseWidget
        menu.onCloseWidget=function(widget,...)
            save()
            ChapterSearch.cancel(host,widget)
            widget._shelf_closed=true
            Popup.close(widget)
            if ctx.menu==widget and host._native_direct_reading==ctx then ctx.menu=nil;M.cancel(host) end
            if closed then return closed(widget,...) end
        end
        local function menu_current()
            return ctx.menu==menu and not ctx.busy and not ctx.copy_menu and view_current()
        end
        local function filter(query,index,focus,indices,title_counts,remembered)
            search,matches,counts=query,indices,title_counts
            restoring=false
            selected_copy=nil
            local entries=items()
            if remembered then
                local at=positions.resolve(entries,remembered)
                if at then index,focus=at.first,at.focus end
            end
            menu.subtitle=search~='' and T(_('Chapter filter: %1'),search) or subtitle
            menu.itemnumber=focus
            menu:switchItemTable(nil,entries,focus or index,nil,menu.subtitle)
            menu.itemnumber=nil
            if search=='' then unfiltered_position=nil end
            if not offline and not picker then
                local position=unfiltered_position
                local first=position and rows[position.index]
                local focused=position and position.focus and rows[position.focus]
                online_filter=position and {query=query,first_uid=first and first.chapterUid,
                    focus_uid=focused and focused.chapterUid}
            end
            save()
        end
        local function search_titles()
            ChapterSearch.prompt(host,menu,search,menu_current,filter_titles,function(query,indices,title_counts)
                if query=='' then
                    local position=unfiltered_position
                    filter(query,position and position.index,position and position.focus)
                    return
                end
                if search=='' then
                    local focused=menu:getFocusItem()
                    unfiltered_position={index=menu:getFirstVisibleItemIndex(),
                        focus=focused and focused.entry and focused.entry.chapter_index}
                end
                filter(query,nil,nil,indices,title_counts)
            end,#rows,function(index)
                if matches then
                    filter('',index,index)
                else
                    ChapterSearch.focus_entry(menu,index)
                end
            end)
        end
        local function select_section()
            local choices,sections_menu={}
            for number,section in ipairs(sections) do
                choices[number]={text=T('%1. %2',section.order,section.title~='' and section.title or empty_title),
                    section_index=number,indent=section.depth and section.depth*indent,shortcut_icon_width=shortcut_width}
            end
            sections_menu=host:showList(_('Sections'),choices,nil,{on_choice=function(item)
                local number=type(item)=='table' and item.section_index
                if not number or choices[number]~=item or not menu_current() or not Popup.current(menu,sections_menu) then return end
                local index=sections[number].target
                ChapterSearch.cancel(host,menu)
                Popup.close(menu)
                if search~='' then filter('',index)
                else menu:onGotoPage(menu:getPageNumber(index)) end
            end})
            if sections_menu then Popup.show(menu,sections_menu,function() end) end
        end
        menu.onLeftButtonTap=function()
            if not show_actions then search_titles();return true end
            if not menu_current() or menu._shelf_popup then return true end
            local actions
            local function action(callback)
                return function()
                    UIManager:nextTick(function()
                        if not menu_current() or not Popup.current(menu,actions) then return end
                        Popup.close(menu)
                        if callback then callback() end
                    end)
                end
            end
            local buttons={{{text=_('Find chapter'),callback=action(search_titles)}}}
            if sections then buttons[#buttons+1]={{text=_('Go to section'),callback=action(select_section)}} end
            if standard_copy=='retained' then
                buttons[#buttons+1]={{text=_('Earlier EPUB copies'),callback=action(function()
                    if not open_retained_standard(_('No verified chapters are available to read offline.')) then
                        host:showInfo(_('No cached file.'))
                    end
                end)}}
            elseif standard_copy then
                buttons[#buttons+1]={{text=_(standard_copy=='paused' and 'Downloaded chapters' or 'Read standard download'),callback=action(function()
                    local record=cached_standard_copy(standard_copy)
                    if not record then host:showInfo(_('No cached file.'));return end
                    M.cancel(host)
                    if origin_current() then open_cached_standard(record) end
                end)}}
            end
            if offer_download then
                buttons[#buttons+1]={{text=_('Download chapter and read'),callback=action(function()
                    if not require('weread.lib.network_link').available(host) then
                        host:showOffline(_('Download chapter and read'));return
                    end
                    saved_unavailable()
                end)}}
            end
            buttons[#buttons+1]={{text=_('Cancel'),callback=action()}}
            actions=require('ui/widget/buttondialog'):new{title=_('E-Ink chapters'),buttons=buttons}
            Popup.show(menu,actions)
            return true
        end
        if carry then
            local first,focus
            for index,row in ipairs(rows) do
                local uid=row.chapterUid or row.chapter_uid
                if not first and uid==carry.first_uid then first=index end
                if not focus and uid==carry.focus_uid then focus=index end
            end
            unfiltered_position={index=first or initial_index,focus=focus}
            ChapterSearch.submit(host,menu,carry.query,menu_current,filter_titles,function(query,indices,title_counts)
                filter(query,nil,nil,indices,title_counts)
            end)
        elseif saved then
            local base=positions.resolve(menu.item_table,saved.base) or {}
            if saved.query~='' then
                unfiltered_position={index=base.first or initial_index,focus=base.focus}
                ChapterSearch.submit(host,menu,saved.query,menu_current,filter_titles,function(query,indices,title_counts)
                    filter(query,nil,nil,indices,title_counts,saved.filtered)
                end)
            else
                local index=base.focus or base.first or initial_index
                if index then ChapterSearch.focus_entry(menu,index) end
                restoring=false
            end
        elseif initial_index then
            if offline and current_index or adjacent_index and rows[adjacent_index].downloadable then
                menu.itemnumber=initial_index
            end
            menu:onGotoPage(menu:getPageNumber(initial_index))
        end
    end
    local function take_confirmation(dialog,is_current)
        if ctx.confirm~=dialog then return false end
        ctx.confirm=nil
        if (is_current or current)() then return true end
        M.cancel(host);return false
    end
    local function queue_range(range)
        if not ctx.batch_store or not (ctx.download_catalog_digest or ctx.batch_catalog_online) then
            fail('Connect to load the E-Ink download catalog for this book.');return
        end
        ctx.batch_range=range or {first=1,last=#ctx.catalog.chapters}
        load_chapters('queue_download')
    end
    local function offer_queued_range(range)
        range=range or {first=1,last=#ctx.catalog.chapters}
        local dialog
        dialog=require('ui/widget/confirmbox'):new{
            text=T(_('Save E-Ink chapters %1–%2 as a download task? Continue it from Unfinished downloads when connected.'),
                range.first,range.last),
            ok_text=_('Save download task'),cancel_text=_('Cancel'),
            ok_callback=function() if take_confirmation(dialog,view_current) then queue_range(range) end end,
            cancel_callback=function() if take_confirmation(dialog,view_current) then M.cancel(host) end end,
        }
        show_confirmation(dialog)
    end
    local function start_batch(range)
        if ctx.offline or not connected(host) then
            if ctx.on_resume_interrupted then ctx.on_resume_interrupted(ctx.batch_started)
            elseif not repair_images and not resume_plan then offer_queued_range(range)
            else M.cancel(host);host:showOffline(batch_title) end
            return
        end
        ctx.batch_range=range
        ctx.batch_progress=nil
        ctx.batch_started=true
        ctx.phase='batch';host._native_direct_worker.timeout=3600
        local ok,widget=pcall(function() return require('weread.ui.download_dialog'):new{
            title=batch_title,
            description=_(repair_images and 'Improved chapters are saved as separate copies. Cancel to keep completed copies.'
                or 'Readable chapters are saved individually. Cancel to keep completed chapters.'),
            buttons={{{text=_('Cancel'),callback=function() M.cancel(host) end}}},
        } end)
        if not ok or not widget then fail();return end
        host.busy_message=widget;ctx.busy=widget;widget:show();launch()
    end
    local function confirm_image_repair()
        local dialog
        dialog=require('ui/widget/confirmbox'):new{
            text=_('Retry missing images in downloaded chapters of this book? Improved chapters will be saved as new copies.'),
            ok_text=_('Recover images'),cancel_text=_('Cancel'),
            ok_callback=function() if take_confirmation(dialog) then start_batch() end end,
            cancel_callback=function() if take_confirmation(dialog) then M.cancel(host) end end,
        }
        show_confirmation(dialog)
    end
    local function show_batch_retry(reason)
        cancel_request()
        close_busy()
        host._native_direct_worker.timeout=180
        local message,prompt
        if ctx.catalog then
            local range=ctx.batch_range
            local first,last=range and range.first or 1,range and range.last or #ctx.catalog.chapters
            message=_(reason=='rate_limited' and 'WeRead is limiting requests. Completed chapters were kept; try again later.'
                or 'The download connection was interrupted. Completed chapters were kept. Try again later.')
            prompt=repair_images and _('Retry recovering missing chapter images?') or T(_('Retry chapters %1–%2?'),first,last)
        else
            message=_(reason=='rate_limited' and 'WeRead is limiting requests. Please try again later.'
                or 'Could not load the E-Ink chapter list. Check the connection and try again.')
            prompt=_('Retry loading the chapter list?')
        end
        local dialog
        local function leave(read_saved)
            if ctx.on_resume_interrupted then
                ctx.on_resume_interrupted(ctx.batch_started,read_saved)
            else
                M.cancel(host)
                if read_saved then UIManager:nextTick(open_batch_saved) end
            end
        end
        local retry_available=current()
        dialog=require('ui/widget/multiconfirmbox'):new{
            text=retry_available and message..'\n\n'..prompt or _(expired_notice),
            choice1_text=_('Saved E-Ink chapters'),choice2_text=_('Retry'),choice2_enabled=retry_available,
            cancel_text=_('Cancel'),
            choice1_callback=function() if take_confirmation(dialog,view_current) then leave(true) end end,
            choice2_callback=function()
                if not take_confirmation(dialog,view_current) then return end
                if not connected(host) or not current() then show_batch_retry(reason);return end
                ctx.recovery_attempted=nil
                load_chapters('catalog')
            end,
            cancel_callback=function() if take_confirmation(dialog,view_current) then leave(false) end end,
        }
        show_confirmation(dialog,function() leave(false) end)
    end
    if batch then
        ctx.on_batch_catalog_disconnected=function()
            if view_current() then show_batch_retry('transport') else M.cancel(host) end
        end
    end
    local function show_batch_options(chapters)
        local function count_readable(first,last)
            local count=0
            for index=first,last do if chapters[index].downloadable then count=count+1 end end
            return count
        end
        local available=count_readable(1,#chapters)
        if available==0 then fail('No readable E-Ink chapters are available for this book.');return end
        local function choose_end(start)
            show_chapter_menu(chapters,{title=_('Choose the last chapter to download'),start=start,
                subtitle=T(_('Chapter %1 selected first'),start),choose=function(ending)
                    local first,last=math.min(start,ending),math.max(start,ending)
                    local count=count_readable(first,last)
                    if count==0 then
                        choose_end(start);host:showInfo(_('No readable E-Ink chapters in this range.'));return
                    end
                    if ctx.offline or not connected(host) then offer_queued_range({first=first,last=last});return end
                    local confirm
                    confirm=require('ui/widget/confirmbox'):new{
                        text=T(_('Save chapters %1–%2 for offline reading? %3 readable chapters will be saved. %4 unavailable chapters will be skipped.'),
                            first,last,count,last-first+1-count),
                        ok_text=_('Download'),cancel_text=_('Cancel'),
                        ok_callback=function() if take_confirmation(confirm,view_current) then start_batch({first=first,last=last}) end end,
                        cancel_callback=function() if take_confirmation(confirm,view_current) then M.cancel(host) end end,
                    }
                    show_confirmation(confirm)
                end})
        end
        local dialog
        dialog=require('ui/widget/multiconfirmbox'):new{
            text=T(_('Choose how to save %1 readable E-Ink chapters. %2 unavailable chapters will be skipped.'),
                available,#chapters-available),
            choice1_text=_('Select range'),choice2_text=_(ctx.offline and 'Save all for later' or 'Download all'),cancel_text=_('Cancel'),
            choice1_callback=function()
                if take_confirmation(dialog,view_current) then
                    show_chapter_menu(chapters,{title=_('Choose the first chapter to download'),
                        subtitle=_('Unavailable chapters in the range will be skipped.'),choose=choose_end})
                end
            end,
            choice2_callback=function() if take_confirmation(dialog,view_current) then start_batch() end end,
            cancel_callback=function() if take_confirmation(dialog,view_current) then M.cancel(host) end end,
        }
        show_confirmation(dialog)
    end
    local function show_batch_plan(range,chapters)
        local dialog
        dialog=require('ui/widget/multiconfirmbox'):new{
            text=T(_('Continue downloading chapters %1–%2? Completed chapters will be reused.'),range.first,range.last),
            choice1_text=_('Continue download'),choice2_text=_('Choose new download'),cancel_text=_('Cancel'),
            choice1_callback=function() if take_confirmation(dialog) then start_batch(range) end end,
            choice2_callback=function() if take_confirmation(dialog) then show_batch_options(chapters) end end,
            cancel_callback=function() if take_confirmation(dialog) then M.cancel(host) end end,
        }
        show_confirmation(dialog)
    end
    local function open_saved(entry,is_current)
        local result,verified=Cache.open(host.settings,scope.vid,id,entry,is_current,true)
        if result then
            local saved=verified or entry
            if ctx.catalog and ctx.chapter and not matches_catalog(saved,ctx.chapter,ctx.catalog) then return nil end
            result.saved_entry=saved
        end
        return result
    end
    local function lookup_saved(is_current,complete_only)
        local chapter=ctx.chapter
        local function eligible(entry,reference)
            return (not complete_only or entry.missing_images==0 and entry.chapter_idx==chapter.chapterIdx)
                and matches_catalog(entry,chapter,ctx.catalog,reference)
        end
        local rows=Cache.list(host.settings,scope.vid,id,is_current,chapter.chapterUid,nil,{
            matches=function(entry,_,reference) return eligible(entry,reference) end,
        })
        if not rows then return nil,'storage' end
        local matches,saved={}
        for _,entry in ipairs(rows) do
            if eligible(entry) then
                if not complete_only then
                    matches[#matches+1]=entry
                else
                    local verified=open_saved(entry,is_current)
                    if verified then
                        matches[#matches+1]=entry
                        saved=verified
                    end
                end
            end
        end
        if #matches>1 then return {copies=matches} end
        if #matches==0 then return nil,'not_saved' end
        saved=saved or open_saved(matches[1],is_current)
        if saved then return saved end
        return nil,'damaged'
    end
    local function read_cloud(auth,credentials)
        local ok,raw=pcall(auth._request,auth,'direct_progress',
            'https://i.weread.qq.com/book/getProgress?bookId='..id,nil,credentials,{2,3})
        if ok then return require('weread.lib.native_direct_resume').hint(raw,id) end
    end
    local function confirm_first_chapter(result)
        if not ctx.auto_open or ctx.auto_open.unstarted~=true or not result.path then return result end
        local latest
        if connected(host) and worker_current() then
            local native=ctx.selected.native
            local auth=require('weread.lib.native_authorization'):new(host.client,{
                expected_vid=native.scope.vid,is_current=worker_current})
            latest=read_cloud(auth,native.credentials)
            auth:cancel()
        end
        if latest and latest.unstarted==true then return result end
        return {error='new_book_position_changed',cloud_chapter=latest}
    end
    local function list_saved_chapters(task_current,unavailable_uid)
        if saved_plan and not saved_plan_current(task_current) then return {error='saved_plan_changed'} end
        local recovered,filter,positions,repair
        if link_target then
            filter=same_link_edition
            repair={matches=same_link_edition}
        end
        if saved_plan then
            recovered,positions={},{}
            local lookup=Catalog.plan_chapter_lookup(host.library_db,host.settings,host.client,scope,saved_plan,task_current)
            local function recover(uid)
                local order=lookup(uid);recovered[uid]=order;return order
            end
            filter=function(entry)
                local order=Plan.saved_chapter_order(saved_plan,entry,recover)
                if order then positions[entry]=order;return true end
            end
            repair={matches=function(entry,_,reference)
                return Plan.saved_chapter_order(saved_plan,entry,lookup,reference)~=nil
            end}
        end
        local rows=Cache.list(host.settings,scope.vid,id,task_current,catalog_uid or nil,filter,repair)
        if not rows then return {error='storage'} end
        if unavailable_uid then
            -- The selected chapter did not match the online catalog or could
            -- not be opened. Offer other chapters without relabeling it.
            local alternatives={}
            for _,entry in ipairs(rows) do
                if entry.chapter_uid~=unavailable_uid then alternatives[#alternatives+1]=entry end
            end
            rows=alternatives
        end
        if failed_copy then
            for index,row in ipairs(rows) do
                if row.key==failed_copy.key and row.copy==failed_copy.copy then table.remove(rows,index);break end
            end
        end
        local saved_outline
        if host.library_db then
            pcall(require('weread.lib.native_direct_pending').mark,host.library_db,host.settings,scope,id,rows,task_current)
            local entry=not catalog_uid and saved_catalog_entry(rows,anchor)
            if entry then
                local ok,snapshot=pcall(Catalog.read_saved_catalog,
                    host.library_db,host.settings,host.client,scope,entry,task_current)
                if ok and snapshot then rows,saved_outline=arrange_saved_catalog(rows,snapshot) end
            end
        end
        if not saved_outline and recovered and next(recovered) then
            local indices={}
            for index,entry in ipairs(rows) do indices[entry]=index end
            table.sort(rows,function(a,b)
                if positions[a]~=positions[b] then return positions[a]<positions[b] end
                return indices[a]<indices[b]
            end)
        end
        if saved_plan and not saved_plan_current(task_current) then return {error='saved_plan_changed'} end
        local record=cached_standard_record()
        local standard_copy
        if record then
            if host:bookRecordHasDownload(record) then standard_copy='epub'
            elseif require('weread.ui.checkpoint_reading').book_has_saved_text(host,record,scope,task_current) then
                standard_copy='paused'
            elseif #rows>0 and require('weread.ui.retained_chapters').present(record,id,ctx.account,task_current) then
                standard_copy='retained'
            end
        end
        return {rows=rows,saved_outline=saved_outline,standard_copy=standard_copy,recovered_orders=recovered,
            browse_edition=browse and browse.edition(rows)}
    end
    function ctx.finish_queued_download(result)
        local range,store=ctx.batch_range,ctx.batch_store
        local version=require('weread.lib.book_file_identity').version(book.bookVersion)
        local receipt=ctx.download_catalog_digest
        local catalog_current=receipt and Catalog.download_catalog_current(library,settings,scope,id,receipt,view_current)
            or not receipt and ctx.batch_catalog_online
        if type(result)~='table' or result.book_id~=id or result.version~=ctx.catalog.version
            or version>0 and version~=result.version
            or result.reading_digest~=ctx.catalog.reading_digest or result.chapter_count~=#ctx.catalog.chapters
            or result.first~=range.first or result.last~=range.last or type(result.downloadable)~='string'
            or not catalog_current then
            fail('The saved E-Ink download catalog changed. Reopen the chapter list.');return
        end
        local previous=store:read(id,view_current)
        local existing=previous and store:range(previous,result)
        local message
        if existing and existing.first==range.first and existing.last==range.last
            and previous.downloadable==result.downloadable then
            message='This task is already in Unfinished downloads.'
        elseif previous then
            message='Another E-Ink download task exists. It was kept in Unfinished downloads.'
        elseif store:begin(result,range,nil,view_current) then
            message='Download task saved. Continue it from Unfinished downloads when connected.'
        else
            message='Could not save the download task. Check the saved catalog or unfinished downloads.'
        end
        M.cancel(host)
        host:showInfo(_(message));return
    end
    function ctx.saved_download_catalog(phase,task_current)
        local catalog,digest
        if phase=='queue_download' and not ctx.download_catalog_digest and ctx.batch_catalog_online then
            -- A verified visible list remains usable even if it exceeded the
            -- snapshot budget. The task stores only the selected identity.
            catalog=ctx.catalog
        else
            catalog,digest=Catalog.read_download_catalog(library,settings,host.client,scope,id,task_current)
        end
        if not catalog then return end
        local version=require('weread.lib.book_file_identity').version(book.bookVersion)
        if version>0 and version~=catalog.version then return end
        if phase=='queue_download' then
            if digest==ctx.download_catalog_digest then return Plan.einkQueueIdentity(catalog,ctx.batch_range) end
            return
        end
        catalog.download_catalog_digest=digest
        return catalog
    end
    function ctx.persist_download_catalog(result,task_current)
        if not repair_images and not from_reader and not want_cloud_chapter then
            local saved,digest=pcall(Catalog.save_download_catalog,library,settings,host.client,
                scope,result,task_current)
            if saved then result.download_catalog_digest=digest end
        end
    end
    launch=function()
        local phase,saved_entry=ctx.phase,ctx.entry
        local is_current=phase_guard(phase)
        if not is_current() then
            if not try_saved_choice(expired_notice) then M.cancel(host) end
            return
        end
        -- Viewport and catalog checks use the live reader only in the parent.
        local task_current=(phase=='offline_open' or phase=='saved_matches' or phase=='offline_download_catalog'
            or phase=='queue_download') and worker_view_current or worker_current
        ctx.generation=(ctx.generation or 0)+1
        local generation=ctx.generation
        local ok,started=pcall(host._native_direct_worker.start,host._native_direct_worker,function(progress)
            if phase=='batch' then
                local worker=require('weread.lib.native_direct_batch')
                if repair_images then
                    return worker.repair(host.client,host.settings,ctx.book,ctx.catalog,ctx.selected.native,task_current,progress)
                end
                local store=ctx.batch_store
                local record=store and store:begin(ctx.catalog,ctx.batch_range,ctx.batch_record,task_current)
                if store and type(host.library_db.compareProfileState)=='function' and not record then
                    return {error='storage'}
                end
                local result=worker.run(host.client,host.settings,ctx.book,ctx.catalog,
                    ctx.selected.native,task_current,progress,ctx.batch_range)
                if record then
                    if result.ok==true and not store:remove(id,record,task_current) then
                        result.ok,result.error=false,'download_completion_pending'
                    end
                    result.batch_record=record
                end
                return result
            end
            if phase=='offline_download_catalog' or phase=='queue_download' then
                return ctx.saved_download_catalog(phase,task_current)
            elseif phase=='offline_list' then
                return list_saved_chapters(task_current)
            elseif phase=='offline_open' then
                local lookup,order
                if saved_plan then
                    if not saved_plan_current(task_current) then return {error='saved_plan_changed'} end
                    lookup=Catalog.plan_chapter_lookup(host.library_db,host.settings,host.client,scope,saved_plan,task_current)
                    order=Plan.saved_chapter_order(saved_plan,saved_entry,lookup)
                    if not order then return {error='damaged'} end
                end
                local result=open_saved(saved_entry,task_current)
                if saved_plan and not saved_plan_current(task_current) then return {error='saved_plan_changed'} end
                if result and saved_plan and Plan.saved_chapter_order(saved_plan,result.saved_entry,lookup)~=order then
                    return {error='damaged'}
                end
                return result or {error='damaged'}
            elseif phase=='saved_matches' then
                local saved,reason=lookup_saved(task_current,false)
                if ctx.chapter_outage then
                    if saved then return saved end
                    if not ctx.target and not ctx.show_saved_list and (reason=='not_saved' or reason=='damaged') then
                        local listing=list_saved_chapters(task_current,ctx.chapter.chapterUid)
                        if listing.rows and #listing.rows>0 then listing.saved_alternatives=true;return listing end
                    end
                end
                return saved and confirm_first_chapter(saved) or {error=reason}
            end
            if phase=='catalog' then
                local native=ctx.selected.native
                local auth=require('weread.lib.native_authorization'):new(host.client,{
                    expected_vid=native.scope.vid,is_current=task_current})
                local good,value=pcall(require('weread.lib.native_book_catalog').read,auth,
                    native.credentials,id,'native_catalog')
                if not good then
                    auth:cancel()
                    local reason=type(value)=='string' and value:match('^native_auth/native_catalog_%a+/([%w_]+)$')
                    local kind=catalog_errors[reason]
                        or reason and reason:match('^http_5%d%d$') and 'server_unavailable'
                    return {error=kind or 'unavailable'}
                end
                local result=project(value,id)
                if result and want_cloud_chapter then
                    result.cloud_chapter=read_cloud(auth,native.credentials)
                end
                auth:cancel()
                if result and host.library_db then
                    pcall(Catalog.save,host.library_db,host.settings,host.client,
                        scope,result,task_current)
                    ctx.persist_download_catalog(result,task_current)
                end
                if result and not ctx.catalog and ctx.batch_store then
                    result.batch_record=ctx.batch_store:read(id,task_current)
                end
                return result or {error='unavailable'}
            end
            if phase=='chapter' and (ctx.menu or ctx.auto_open) then
                local saved=lookup_saved(task_current,true)
                if saved then return confirm_first_chapter(saved) end
            end
            local expected={book_id=id,chapter_uid=ctx.chapter.chapterUid,book_version=ctx.catalog.version,
                reading_catalog_sha256=ctx.catalog.reading_digest,access_fingerprint=ctx.selected.native.fingerprint}
            local result,why=require('weread.lib.native_direct_reader').build(host.client,host.settings,
                ctx.book,ctx.chapter,expected,{is_current=task_current,allow_missing_images=true})
            return result and confirm_first_chapter(result) or {error=why or 'unavailable'}
        end,function(result,worker_error)
            if host._native_direct_reading~=ctx or ctx.generation~=generation then return end
            if not is_current() then
                if not try_saved_choice(expired_notice) then M.cancel(host) end
                return
            end
            if phase=='queue_download' then return ctx.finish_queued_download(result) end
            if phase=='batch' and type(result)=='table' and ctx.batch_store and ctx.batch_store:verified(result.batch_record,id) then
                ctx.batch_record=result.batch_record
            end
            local reason=type(result)=='table' and result.error
            if reason=='saved_plan_changed' then fail(plan_changed,true);return end
            if reason=='new_book_position_changed' and ctx.auto_open and ctx.auto_open.unstarted==true then
                ctx.auto_open=result.cloud_chapter or ctx.auto_open
                show_resume_catalog();return
            end
            if phase=='chapter' and (ctx.menu or ctx.auto_open or ctx.target)
                and (reason=='transport' or reason=='timeout' or reason=='server_unavailable' or worker_error=='worker_timeout') then
                begin_open('saved_matches',nil,nil,true);return
            end
            if reason=='rate_limited' and try_saved_choice('WeRead is limiting requests. Please try again later.') then return end
            if reason=='unavailable' and try_saved_choice('Could not prepare the E-Ink chapter. Please try again.') then return end
            if (ctx.target or ctx.show_saved_list) and phase=='saved_matches' and reason then
                load_saved_chapters('No saved copy matches this chapter. Connect to download it.',false,
                    'Chapter unavailable offline');return
            end
            if ctx.target and phase=='chapter' and (reason=='rate_limited' or reason=='catalog_changed') then
                local message=reason=='rate_limited' and 'WeRead is limiting requests. Please try again later.'
                    or 'The chapter list changed. Please open it again.'
                load_saved_chapters(message,false,message);return
            end
            if reason=='auth_expired' then renew();return end
            if ctx.batch and (phase=='batch' or phase=='catalog')
                and (reason=='transport' or reason=='rate_limited' or reason=='server_unavailable') then
                show_batch_retry(reason);return
            end
            if phase=='catalog' and reason then
                local interrupted=reason=='transport' or reason=='server_unavailable'
                catalog_unavailable(reason=='rate_limited' and 'WeRead is limiting requests. Please try again later.'
                    or interrupted and 'Could not load the E-Ink chapter list. Check the connection and try again.' or nil,interrupted)
                return
            end
            if reason=='rate_limited' then
                fail('WeRead is limiting requests. Please try again later.');return
            end
            if phase=='batch' then
                if reason=='catalog_changed' then fail('The chapter list changed. Please open it again.');return end
                if reason=='download_completion_pending' then
                    fail('E-Ink chapters were saved. Open Downloads to read them or retry closing the unfinished task.');return
                end
                if repair_images then
                    if reason=='changed' then
                        fail('The saved chapter changed or could not be verified. Existing files were kept.');return
                    end
                    local count=#ctx.catalog.chapters
                    local ok=type(result)=='table' and result.ok==true
                        and Protocol.integer(result.improved,0,count) and Protocol.integer(result.remaining,0,count)
                        and Protocol.integer(result.unverified,0,count)
                    M.cancel(host)
                    if ok then
                        host:showInfo(T(_('Images recovered in %1 chapters. %2 chapters still have missing images. %3 could not be verified.'),
                            result.improved,result.remaining,result.unverified))
                    else host:showInfo(_('Image recovery stopped. Existing and completed copies were kept.')) end
                    return
                end
                local range=ctx.batch_range
                local count=range and range.last-range.first+1 or #ctx.catalog.chapters
                local good=type(result)=='table' and result.ok==true
                    and Protocol.integer(result.downloaded,0,count)
                    and Protocol.integer(result.saved,0,count)
                    and Protocol.integer(result.unavailable,0,count)
                    and Protocol.integer(result.missing,0,count)
                    and result.downloaded+result.saved+result.unavailable==count
                    and result.missing<=result.downloaded+result.saved
                local downloaded,saved,unavailable,missing=good and result.downloaded,good and result.saved,
                    good and result.unavailable,good and result.missing
                M.cancel(host)
                if good then
                    host:showInfo(T(_('E-Ink chapters ready: %1 downloaded, %2 already saved, %3 unavailable. %4 chapters have missing images.'),
                        tostring(downloaded),tostring(saved),tostring(unavailable),tostring(missing)))
                    if options and type(options.on_batch_complete)=='function' and origin_current() then
                        options.on_batch_complete(true)
                    end
                else host:showInfo(_('The download stopped. Completed E-Ink chapters were kept; check the connection or storage and try again.')) end
                return
            end
            local saved_alternatives=phase=='saved_matches' and type(result)=='table' and result.saved_alternatives==true
            if phase=='offline_list' or saved_alternatives then
                local rows=type(result)=='table' and result.rows
                local recovered=type(result)=='table' and result.recovered_orders
                local filter=link_target and same_link_edition or nil
                if saved_plan then
                    if type(recovered)~='table' then fail(fallback_reason);return end
                    local function lookup(uid) return recovered[uid] end
                    filter=function(entry) return Plan.saved_chapter_order(saved_plan,entry,lookup) end
                end
                if not valid_saved_rows(rows,id,scope.vid,catalog_uid,filter) then fail(fallback_reason);return end
                if saved_alternatives then
                    use_saved_chapters(nil,false,'The online chapter could not be loaded. Choose a saved chapter.')
                end
                local standard_copy=result.standard_copy
                show_chapter_menu(rows,nil,result.saved_outline,nil,
                    (standard_copy=='epub' or standard_copy=='paused' or standard_copy=='retained') and standard_copy or nil,
                    result.browse_edition);return
            end
            if phase=='catalog' or phase=='offline_download_catalog' then
                local checked=type(result)=='table' and project({book_id=result.book_id,version=result.version,
                    reading_digest=result.reading_digest,reading_chapters=result.chapters},id)
                if not checked then
                    if phase=='offline_download_catalog' then fail('Connect to load the E-Ink download catalog for this book.')
                    else catalog_unavailable() end
                    return
                end
                local previous=ctx.catalog
                ctx.catalog=checked
                ctx.download_catalog_digest=result.download_catalog_digest
                if ctx.batch then
                    ctx.batch_catalog_online=phase=='catalog'
                    close_busy()
                    if phase=='offline_download_catalog' then
                        show_batch_options(checked.chapters)
                    elseif previous then
                        if checked.version~=previous.version or checked.reading_digest~=previous.reading_digest
                            or #checked.chapters~=#previous.chapters then
                            fail('The chapter list changed. Please open it again.');return
                        end
                        start_batch(ctx.batch_range)
                    elseif repair_images then confirm_image_repair()
                    else
                        if ctx.batch_store and ctx.batch_store:verified(result.batch_record,id) then
                            ctx.batch_record=result.batch_record
                        end
                        local range=ctx.batch_store and ctx.batch_store:range(ctx.batch_record,checked)
                        if resume_plan then
                            if not ctx.batch_record or ctx.batch_record.revision~=resume_plan.revision
                                or ctx.batch_record.first~=resume_plan.first or ctx.batch_record.last~=resume_plan.last
                                or ctx.batch_record.digest~=resume_plan.digest or ctx.batch_record.version~=resume_plan.version
                                or ctx.batch_record.count~=resume_plan.count then
                                fail(plan_changed);return
                            end
                            if not range then fail('The chapter list changed. Please open it again.');return end
                        end
                        if range then show_batch_plan(range,checked.chapters)
                        else show_batch_options(checked.chapters) end
                    end
                    return
                end
                if ctx.target then
                    local wanted=ctx.target;local chapter=checked.chapters[wanted.order]
                    local neighbor=chapter and chapter[wanted.direction==1 and 'catalog_prev' or 'catalog_next']
                    if checked.version~=wanted.book_version or checked.reading_digest~=wanted.catalog_sha256
                        or #checked.chapters~=wanted.count or not chapter or chapter.chapterUid~=wanted.uid
                        or neighbor~=wanted.from_uid then
                        ctx.target=nil
                        catalog_notice=_('The chapter list changed. Choose a chapter from the updated list.')
                        show_chapter_menu(checked.chapters);return
                    end
                    if not chapter.downloadable then
                        ctx.target=nil
                        catalog_notice=_('The adjacent E-Ink chapter is unavailable.')
                        show_chapter_menu(checked.chapters);return
                    end
                    ctx.chapter=chapter
                    begin_open(connected(host) and 'chapter' or 'saved_matches');return
                end
                local cloud=result.cloud_chapter
                local chapter,position=direct_chapter(checked,cloud)
                if want_cloud_chapter and chapter and chapter.downloadable and connected(host) then
                    ctx.auto_open,ctx.chapter,ctx.cloud_target=cloud,chapter,position
                    begin_open('chapter');return
                end
                show_chapter_menu(checked.chapters,nil,nil,cloud);return
            end
            if (phase=='saved_matches' or phase=='chapter') and type(result)=='table' then
                if phase=='saved_matches' and result.error=='not_saved' then
                    if standard_read and ctx.auto_open then fail(nil,nil,true)
                    else fail(ctx.saved_notice or 'No saved copy matches this chapter. Connect to download it.') end
                    return
                end
                if reason=='unsupported_format' then
                    fail('This book format is unavailable in E-Ink reading.',nil,true);return
                end
                if result.copies~=nil then
                    local rows=result.copies
                    if not valid_saved_rows(rows,id,scope.vid) or #rows<2 then fail();return end
                    for _,entry in ipairs(rows) do
                        if not matches_catalog(entry,ctx.chapter,ctx.catalog)
                            or phase=='chapter' and (entry.missing_images~=0 or entry.chapter_idx~=ctx.chapter.chapterIdx) then
                            fail();return
                        end
                    end
                    show_saved_copies(rows,phase=='chapter');return
                end
            end
            local version=phase=='offline_open' and saved_entry.book_version or ctx.catalog.version
            if type(result)~='table' or not require('weread.lib.native_direct_path').contains(host.settings,result.path)
                or not hash(result.source_sha256) or result.book_version~=version
                or not Protocol.integer(result.missing_images,0,64) then
                if phase=='offline_open' and reason=='damaged' and ctx.mark_unavailable then ctx.mark_unavailable() end
                fail(reason=='damaged' and 'The saved E-Ink chapter is damaged or has changed. The file was kept.'
                    or reason=='catalog_changed' and 'The chapter list changed. Please open it again.'
                    or phase=='saved_matches' and ctx.saved_notice or nil,
                    reason=='catalog_changed');return
            end
            local path=result.path
            local checked=result.saved_entry
            if checked and not Cache.open_current(host.settings,scope.vid,checked,result) then
                if phase=='offline_open' and ctx.mark_unavailable then ctx.mark_unavailable() end
                fail('The saved E-Ink chapter is damaged or has changed. The file was kept.');return
            end
            if phase=='offline_open' and from_reader and path==ctx.file then
                -- An unchanged chapter identity can also belong to a new file at the same path.
                local active=checked and require('weread.ui.cached_chapter_open').active_file_stamp(host,path)
                local identity=active and require('weread.lib.book_file_identity').read_document(document,id)
                if identity and identity.book_id==id and identity.book_version==checked.book_version
                    and identity.file_id==checked.file_id then
                    M.cancel(host)
                else
                    if ctx.mark_unavailable then ctx.mark_unavailable() end
                    fail('The saved E-Ink chapter is damaged or has changed. The file was kept.')
                end
                return
            end
            local handoff
            if ctx.cloud_target and current() and connected(host) then
                handoff=require('weread.ui.native_direct_cloud_open').for_catalog(host,result,ctx.catalog,
                    ctx.chapter,ctx.cloud_target,ctx.selected.native)
            end
            ctx.open_chapter(result,handoff)
        end,phase=='batch' and function(value)
            if host._native_direct_reading~=ctx or ctx.generation~=generation then return end
            if not current() or ctx.busy~=host.busy_message then M.cancel(host);return end
            if type(value)=='number' and value>=0 and value<=99 and value%1==0
                and value>(ctx.batch_progress or -1) then
                ctx.batch_progress=value
                ctx.busy:reportProgress(value)
            end
        end or nil)
        if not ok or not started then fail() end
    end
    load_chapters(offline and (batch and 'offline_download_catalog' or 'offline_list') or 'catalog')
    return reader_fallback or saved_fallback or host._native_direct_reading==ctx
end
return M
