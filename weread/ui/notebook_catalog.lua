-- Account-scoped native entry point to saved highlights, thoughts and bookmarks.
local Data=require('weread.lib.notebook_catalog')
local Store=require('weread.lib.notebook_catalog_store')
local Recovery=require('weread.lib.native_read_recovery')
local Popup=require('weread.ui.shelf_popup')
local Marks=require('weread.lib.my_cloud_marks')
local Saved=require('weread.lib.my_cloud_marks_store')
local Search=require('weread.lib.shelf_search')
local Query=require('weread.lib.search_query')
local Protocol=require('weread.lib.protocol')
local NetworkLink=require('weread.lib.network_link')
local UI=require('ui/uimanager')
local Util=require('weread.lib.plugin_util')
local _,T=Util.tr,Util.T
local M={}
local INLINE_SEARCH_ROWS,INLINE_SEARCH_BYTES=128,64*1024
local function current(host,owner)
    return host._notebook_owner==owner and host._notebook_menu==owner.menu and not owner.menu._shelf_closed
        and owner.account==host.library_db:accountKey() and owner.account~=nil
        and owner.epoch==(host.discovery_epoch or 0) and owner.session==host._reader_session_gen
        and owner.document==(host.ui and host.ui.document) and host.settings:auth_scope_matches(owner.scope)
end
local function stop_context(host,owner)
    local context=owner.context;owner.context=nil
    if not context then return end
    local worker=context.worker or owner.worker
    if worker then worker:cancel() end
    Recovery.cancel(host,context)
    if context.notice then UI:unschedule(context.notice) end
    if context.busy and host.busy_message==context.busy then host:closeBusy() end
end
function M.network_disconnected(host)
    local owner=host._notebook_owner
    local context=owner and owner.context
    if context and context.on_disconnect then context.on_disconnect() end
end
local function stop(host,owner)
    local notes=package.loaded['weread.ui.my_cloud_marks']
    if notes then notes.cancel_saved(host,owner.menu) end
    require('weread.ui.notebook_bulk').cancel(host,owner)
    require('weread.ui.notebook_image_bulk').cancel(host,owner)
    require('weread.ui.cloud_notes_export').cancel(host,owner)
    require('weread.ui.thought_editor').cancel(host,owner)
    require('weread.ui.mark_editor').cancel(host,owner)
    require('weread.ui.notebook_search').cancel(host,owner)
    stop_context(host,owner)
end
local function close_child(host,owner)
    if owner.child and host._my_marks_owner==owner.child then host:cancelMyCloudMarks() end
    owner.child=nil
end
function M.cancel(host)
    local owner=host._notebook_owner;host._notebook_owner=nil
    local menu=host._notebook_menu;host._notebook_menu=nil
    if owner then stop(host,owner);close_child(host,owner) end
    if menu then menu._shelf_closed=true;Popup.close(menu);UI:close(menu) end
end
local render,refresh
local function search_dialog(host,menu,view,is_current,submit)
    local dialog
    local function valid() return is_current() and Popup.current(menu,dialog) end
    local function apply(value)
        if not valid() then return end
        local query=Query.trim(value)
        if #query>1024 then host:showInfo(_('Search text is too long.'));return end
        Popup.close(menu);submit(query~='' and query or nil)
    end
    dialog=require('ui/widget/inputdialog'):new{title=_('Search notebooks'),input=view.search or '',input_type='text',buttons={{
        {text=_('Clear'),callback=function() apply('') end},
        {text=_('Search'),is_enter_default=true,callback=function() apply(dialog:getInputText()) end},
        {text=_('Cancel'),id='close',callback=function() if Popup.current(menu,dialog) then Popup.close(menu) end end},
    }}}
    Popup.show(menu,dialog,function(widget) host:showInputDialog(widget) end)
end
local sort_labels={original='Original order',count='Most notes first',
    title_asc='Title A-Z',title_desc='Title Z-A',author_asc='Author A-Z',author_desc='Author Z-A'}
local sort_fields={title_asc='title',title_desc='title',author_asc='author',author_desc='author'}
local function sort_books(books,mode,normalize)
    local order,values={},{}
    local field=sort_fields[mode]
    local descending=mode=='count' or mode=='title_desc' or mode=='author_desc'
    for index,book in ipairs(books) do
        order[index]=index
        if field then
            local value=Query.trim(book[field])
            if value~='' then values[index]=normalize(value) end
        elseif book.noteCount~=nil and book.reviewCount~=nil and book.bookmarkCount~=nil then
            values[index]=book.noteCount+book.reviewCount+book.bookmarkCount
        end
    end
    table.sort(order,function(a,b)
        local left,right=values[a],values[b]
        if left==right then return a<b end
        if left==nil then return false end
        if right==nil then return true end
        if descending then return left>right end
        return left<right
    end)
    for index,original in ipairs(order) do order[index]=books[original] end
    return order
end
local function book_order(view)
    local cache=view.book_order
    if not cache or cache.snapshot~=view.value then
        cache={snapshot=view.value,normalize=Search.cached_fold()}
        view.book_order=cache
    end
    return cache
end
local function needs_search_worker(cache)
    if cache.long_search==nil then
        local books=cache.snapshot.books
        local bytes=0
        if #books<=INLINE_SEARCH_ROWS then
            for _,book in ipairs(books) do
                bytes=bytes+#book.title+#book.author+#book.bookId
                if bytes>INLINE_SEARCH_BYTES then break end
            end
        end
        cache.long_search=#books>INLINE_SEARCH_ROWS or bytes>INLINE_SEARCH_BYTES
    end
    return cache.long_search
end
local function ordered_books(view)
    local cache=book_order(view)
    if not cache.original or cache.needle~=view.needle then
        local books=view.value.books
        if view.needle then
            books={}
            for _,book in ipairs(view.value.books) do
                if Search.matches(book,view.needle,view.terms,cache.normalize) then books[#books+1]=book end
            end
        end
        cache.needle,cache.original,cache.sorted_mode,cache.sorted=view.needle,books,nil,nil
    end
    if view.sort=='original' then return cache.original end
    if cache.sorted_mode~=view.sort then
        cache.sorted=sort_books(cache.original,view.sort,cache.normalize)
        cache.sorted_mode=view.sort
    end
    return cache.sorted
end
local function submit_search(host,owner,view,menu,valid,update,query)
    if not valid() then return end
    local needle=Search.prepare(query)
    local terms=Search.terms(needle)
    local cache=book_order(view)
    local active=owner.context
    if active and active.search_view==view then stop_context(host,owner) end
    if not needle or needle==cache.needle or not needs_search_worker(cache) then
        view.search,view.needle,view.terms=query,needle,terms
        update()
        return
    end
    if owner.context or host.busy_message then
        host:showInfo(_('Wait for the current operation to finish.'));return
    end
    local snapshot=cache.snapshot
    local job={search_view=view};owner.context=job
    local function complete(result,cancelled)
        if owner.context~=job then return end
        stop_context(host,owner)
        if not valid() or view.value~=snapshot then return end
        local flags=type(result)=='table' and result.flags
        if type(flags)~='string' or #flags~=#snapshot.books or flags:find('[^01]') then
            if view.needle and view.needle~=cache.needle then
                -- The refreshed snapshot cannot reuse the previous filter.
                view.search,view.needle,view.terms=nil,nil,nil
                update()
            end
            if not cancelled then host:showInfo(_('Could not search notebooks.')) end
            return
        end
        local matches={}
        for index,book in ipairs(snapshot.books) do
            if flags:byte(index)==49 then matches[#matches+1]=book end
        end
        cache.needle,cache.original,cache.sorted_mode,cache.sorted=needle,matches,nil,nil
        view.search,view.needle,view.terms=query,needle,terms
        update()
    end
    local ok,worker=pcall(function()
        return require('weread.lib.memory_worker'):new{scheduler=UI,codec=host.client,fast_start=true}
    end)
    if not ok or not worker then complete();return end
    job.worker=worker
    job.notice=function()
        if owner.context~=job then return end
        if not valid() or view.value~=snapshot then complete();return end
        if host.busy_message or menu._shelf_popup then return end
        host:showBusy(_('Searching notebooks…\nTap or press a key to cancel.'),function() complete(nil,true) end)
        job.busy=host.busy_message
    end
    UI:scheduleIn(.35,job.notice)
    local started,running=pcall(worker.start,worker,function()
        local flags={}
        for index,book in ipairs(snapshot.books) do
            flags[index]=Search.matches(book,needle,terms,cache.normalize) and '1' or '0'
        end
        return {flags=table.concat(flags)}
    end,complete)
    if not started or not running then complete() end
end
local function replace_rows(menu,items,position)
    local index
    if position then
        index=position.sort_index
        if position.book_id then
            for i,item in ipairs(items) do
                if item.notebook_id==position.book_id then index=i;break end
            end
        end
        menu.itemnumber=index
    end
    menu:switchItemTable(nil,items,index)
end
local function choice_row(view,index,valid,update,setting,title,labels,choices)
    local item={text=_(title),mandatory=_(labels[view[setting]])}
    item.callback=function()
        local menu=view.menu
        local function active() return valid() and menu.item_table[index]==item end
        if not active() or menu._shelf_popup then return end
        local focused=menu.getFocusItem and menu:getFocusItem()
        local entry=focused and focused.entry
        local position={sort_index=index,book_id=entry and entry.notebook_id}
        local dialog
        local function choice(mode)
            return {text=_(labels[mode])..(view[setting]==mode and ' ✓' or ''),callback=function()
                if not active() or not Popup.current(menu,dialog) then return end
                local changed=view[setting]~=mode
                view[setting]=mode
                Popup.close(menu)
                if changed then update(position) end
            end}
        end
        local buttons={}
        for i,modes in ipairs(choices) do
            buttons[i]={}
            for j,mode in ipairs(modes) do buttons[i][j]=choice(mode) end
        end
        dialog=require('ui/widget/buttondialog'):new{title=_(title),buttons=buttons}
        Popup.show(menu,dialog)
    end
    return item
end
local original_order={'original'}
local title_order={'title_asc','title_desc'}
local author_order={'author_asc','author_desc'}
local saved_sort_choices={original_order,title_order,author_order}
local catalog_sort_choices={original_order,{'count'},title_order,author_order}
local function sort_row(view,index,valid,update,include_count)
    return choice_row(view,index,valid,update,'sort','Sort notebooks',sort_labels,
        include_count and catalog_sort_choices or saved_sort_choices)
end
local count_fields={'noteCount','reviewCount','bookmarkCount'}
local filter_labels={all='All',noteCount='With highlights',reviewCount='With thoughts or reviews',
    bookmarkCount='With bookmarks'}
local function filter_choices(owner)
    local cache=book_order(owner)
    if not cache.filter_choices then
        local choices={{'all'}}
        -- Older catalogs may contain only some of these counts.
        for _,field in ipairs(count_fields) do
            for _,book in ipairs(cache.snapshot.books) do
                if book[field]~=nil then choices[#choices+1]={field};break end
            end
        end
        cache.filter_choices=choices
        local previous=owner.filter
        owner.filter='all'
        for _,choice in ipairs(choices) do
            if choice[1]==previous then owner.filter=previous;break end
        end
    end
    return cache.filter_choices
end
local function open_book(host,owner,book,saved_menu)
    local parent=saved_menu or owner.menu
    local function valid()
        return current(host,owner) and (not saved_menu or
            not saved_menu._shelf_closed and Popup.current(owner.menu,saved_menu))
    end
    if not valid() then return end
    if not Marks.display_id(book.bookId) then host:showInfo(_('This book type is not supported for cloud notes.'));return end
    local dialog
    local function button(label,method,count,variant)
        return {text=_(label)..(count~=nil and ' ('..tostring(count)..')' or ''),callback=function()
            if not valid() or not Popup.current(parent,dialog) then return end
            Popup.close(parent)
            if saved_menu then
                require('weread.ui.my_cloud_marks').open_saved_book(host,book.bookId,variant,saved_menu,
                    function() return valid() and not saved_menu._shelf_popup end,
                    function(opened)
                        if opened then owner.child=host._my_marks_owner
                        else host:showInfo(_('These saved notes are unavailable.')) end
                    end)
                return
            end
            host[method](host,book.bookId,{
                source=parent,
                current=function() return valid() and not parent._shelf_popup end,
                on_open=function(child) owner.child=child end,
            })
        end}
    end
    local buttons={}
    if not saved_menu or book.marks then
        buttons[#buttons+1]={button('My cloud highlights','showMyCloudMarks',book.noteCount)}
    end
    if not saved_menu or book.thoughts then
        buttons[#buttons+1]={button('My cloud thoughts','showMyCloudThoughts',book.reviewCount,'thoughts')}
    end
    if not saved_menu or book.marks then
        buttons[#buttons+1]={button('My cloud bookmarks','showMyCloudBookmarks',book.bookmarkCount,'bookmarks')}
    end
    dialog=require('ui/widget/buttondialog'):new{title=book.title,buttons=buttons}
    Popup.show(parent,dialog)
end

local function show_saved_books(host,owner,books)
    local menu,visible
    local view={value={books=books},sort='original'}
    local function valid() return menu and current(host,owner) and Popup.current(owner.menu,menu) and not menu._shelf_closed end
    local items
    local function redraw(position)
        Popup.redraw(menu,function() if valid() then replace_rows(menu,items(),position) end end)
    end
    items=function()
        visible=ordered_books(view)
        local rows={sort_row(view,1,valid,redraw)}
        for index,book in ipairs(visible) do
            rows[index+1]={text=book.title,mandatory=book.author,notebook_id=book.bookId,notebook_index=index+1}
        end
        if #visible==0 then
            rows[2]={text=_(view.needle and 'No matching notebooks.' or 'No books with saved notes.'),select_enabled=false}
        end
        return rows
    end
    for _i,book in ipairs(books) do
        if book.title=='' then book.title=T(_('Book %1'),book.bookId) end
    end
    menu=host:showList(_('Books with saved notes'),items(),nil,{
        thought_text=true,left_icon='appbar.search',on_choice=function(item)
            local index=item.notebook_index
            if valid() and index and menu.item_table[index]==item then
                require('weread.ui.my_cloud_marks').cancel_saved(host,menu)
                open_book(host,owner,visible[index-1],menu)
            elseif item.callback then
                item.callback()
            end
        end,
    })
    if not menu then return end
    view.menu=menu
    menu.onLeftButtonTap=function()
        if valid() then
            require('weread.ui.my_cloud_marks').cancel_saved(host,menu)
            search_dialog(host,menu,view,valid,function(query)
                submit_search(host,owner,view,menu,valid,redraw,query)
            end)
        end
        return true
    end
    local on_close=menu.onCloseWidget
    menu.onCloseWidget=function(widget,...)
        if owner.context and owner.context.search_view==view then stop_context(host,owner) end
        require('weread.ui.my_cloud_marks').cancel_saved(host,widget)
        widget._shelf_closed=true;Popup.close(widget);close_child(host,owner)
        if on_close then return on_close(widget,...) end
    end
    Popup.show(owner.menu,menu,function() end)
end

local function browse_saved(host,owner)
    if not current(host,owner) or owner.context or owner.menu._shelf_popup then return end
    local function failed() host:showInfo(_('Could not list books with saved notes.')) end
    local ok,worker=pcall(function()
        return require('weread.lib.memory_worker'):new{scheduler=UI,codec=host.client,max_bytes=8*1024*1024}
    end)
    if not ok or not worker then failed();return end
    local context={worker=worker};owner.context=context
    host:showBusy(_('Loading saved notebooks…\nTap or press a key to cancel.'),function()
        if owner.context==context then stop(host,owner) end
    end)
    context.busy=host.busy_message
    local catalog=owner.value
    local started,active=pcall(worker.start,worker,function()
        local ids=Saved.with_read_snapshot(host.library_db,host.client,function(marks,thoughts)
            local marked,reviewed=marks:list_ids(),thoughts:list_ids()
            if marked and reviewed then return {marked,reviewed} end
        end)
        if not ids then return nil end
        local lookup=host.settings.book_lookup and host.settings:book_lookup()
        return Data.saved_books(catalog and catalog.books or {},ids[1],ids[2],function(id)
            local book=lookup and lookup(id)
            if type(book)=='table' and book.book_id==id
                and (not book._library_account_key or book._library_account_key==owner.account) then
                return book
            end
        end)
    end,function(books)
        if owner.context~=context then return end
        stop(host,owner)
        if not current(host,owner) or owner.value~=catalog or owner.menu._shelf_popup then return end
        if type(books)=='table' then show_saved_books(host,owner,books) else failed() end
    end)
    if not started or not active then stop(host,owner);failed() end
end

render=function(host,owner,position)
    local function valid() return current(host,owner) end
    if not valid() then return end
    Popup.redraw(owner.menu,function()
        if not valid() then return end
        local function search(query)
            submit_search(host,owner,owner,owner.menu,valid,function() render(host,owner) end,query)
        end
        if owner.value and owner.needle then
            local cache=book_order(owner)
            if cache.needle~=owner.needle and needs_search_worker(cache) then
                if not owner.context then search(owner.search) end
                return
            end
        end
        local items={{text=_('Refresh my notebooks'),callback=function() if current(host,owner) then refresh(host,owner) end end},
            {text=_('Browse saved notes by book'),callback=function() browse_saved(host,owner) end},
            {text=_('Search all saved notes'),callback=function()
                if current(host,owner) then require('weread.ui.notebook_search').prompt(host,owner,current) end
            end},
            {text=_('Export all saved notebook notes'),callback=function()
                require('weread.ui.cloud_notes_export').show_notebooks(host,owner,current)
            end},
            {text=_('Favorite thoughts'),callback=function()
                if current(host,owner) then host:onShowWeReadFavoriteThoughts() end
            end},
            {text=_('Local thought drafts'),callback=function()
                if current(host,owner) then stop(host,owner);require('weread.ui.thought_editor').drafts(host,owner,current,render) end
            end},
            {text=_('Local bookmark and highlight drafts'),callback=function()
                if current(host,owner) then stop(host,owner);require('weread.ui.mark_editor').drafts(host,owner,current,render,true) end
            end}}
        local books,book_offset
        if owner.value then
            items[#items+1]={text=_('Save all notebook notes for offline use'),callback=function()
                if current(host,owner) then
                    require('weread.ui.notebook_search').cancel(host,owner)
                    require('weread.ui.notebook_bulk').start(host,owner,current)
                end
            end}
            items[#items+1]={text=_('Save only missing notebook notes'),callback=function()
                if current(host,owner) then
                    require('weread.ui.notebook_search').cancel(host,owner)
                    require('weread.ui.notebook_bulk').start(host,owner,current,true)
                end
            end}
            items[#items+1]={text=_('Save images from saved thoughts'),callback=function()
                if current(host,owner) then
                    require('weread.ui.notebook_search').cancel(host,owner)
                    require('weread.ui.notebook_image_bulk').start(host,owner,current)
                end
            end}
            items[#items+1]={text=_('Clear saved thought and review images'),callback=function()
                if current(host,owner) then
                    require('weread.ui.notebook_search').cancel(host,owner)
                    require('weread.ui.notebook_image_bulk').clear(host,owner,current)
                end
            end}
            local search_text=owner.search and Protocol.utf8_substr(owner.search,16) or ''
            if owner.search and #search_text<#owner.search then search_text=search_text..'…' end
            items[#items+1]={text=_('Search notebooks'),mandatory=search_text,callback=function()
                if current(host,owner) then
                    search_dialog(host,owner.menu,owner,valid,search)
                end
            end}
            local function update(at) render(host,owner,at) end
            items[#items+1]=sort_row(owner,#items+1,valid,update,true)
            local choices=filter_choices(owner)
            if #choices>1 then
                items[#items+1]=choice_row(owner,#items+1,valid,update,'filter','Filter notebooks',filter_labels,choices)
            end
            local stamp=owner.value.fetched_at
            local date=stamp<=4102444800 and os.date('%Y-%m-%d %H:%M',stamp) or _('Time unavailable')
            items[#items+1]={text=_('Saved notebooks'),mandatory=date,select_enabled=false}
            books=ordered_books(owner)
            if owner.filter~='all' then
                local matching={}
                for _,book in ipairs(books) do
                    if (book[owner.filter] or 0)>0 then matching[#matching+1]=book end
                end
                books=matching
            end
            book_offset=#items
            for index,book in ipairs(books) do
                local item_index=book_offset+index
                items[item_index]={text=book.title,mandatory=book.author,notebook_id=book.bookId,notebook_index=item_index}
            end
            if #books==0 then
                items[#items+1]={text=_((owner.needle or owner.filter~='all') and 'No matching notebooks.' or 'No notebooks yet.'),select_enabled=false}
            end
        else items[#items+1]={text=_('No saved notebooks. Refresh while online.'),select_enabled=false} end
        owner.visible_books,owner.book_offset=books,book_offset
        replace_rows(owner.menu,items,position)
    end)
end
refresh=function(host,owner,automatic)
    if not current(host,owner) or owner.context then return false end
    if not automatic then
        require('weread.ui.notebook_bulk').cancel(host,owner)
        require('weread.ui.notebook_search').cancel(host,owner)
    end
    if not NetworkLink.available(host) then
        if not automatic then host:showOffline(_('My notebooks')) end
        return false
    end
    local access=Data.capture(host.settings)
    if not access then host:showInfo(_('Authorize or renew E-Ink login in settings, then try again.'));return false end
    local context={};owner.context=context
    local function valid()
        return current(host,owner) and owner.context==context
            and (context.renewing and Recovery.current(host.settings,access,Data.capture) or Data.matches(host.settings,access))
    end
    local function failed() if current(host,owner) then host:showInfo(_('Could not update my notebooks. Saved notebooks are kept.')) end end
    local function cancel()
        if owner.context==context then stop_context(host,owner) end
    end
    context.on_disconnect=function()
        if owner.context~=context then return end
        cancel()
        if not automatic then failed() end
    end
    host:showBusy(_('Loading my notebooks…\nTap or press a key to cancel.'),cancel)
    context.busy=host.busy_message
    if not owner.worker then
        local ok,worker=pcall(function() return require('weread.lib.memory_worker'):new{scheduler=UI,codec=host.client,max_bytes=Store.MAX_PAYLOAD} end)
        if not ok then cancel();failed();return false end
        owner.worker=worker
    end
    local launch
    local function complete(result)
        if not valid() then cancel();return end
        if not NetworkLink.available(host) then context.on_disconnect();return end
        if type(result)=='table' and result.native_expired then
            local recovering=Recovery.start(host,context,access,{capture=Data.capture,
                is_current=function() return current(host,owner) and owner.context==context end,
                stale=cancel,complete=function(success,renewed)
                    access=renewed
                    if not NetworkLink.available(host) then context.on_disconnect()
                    elseif success then launch() else cancel();failed() end
                end})
            if recovering then return end
        end
        cancel()
        local ok,value=pcall(Data.validate,host.client,result)
        if not ok then failed();return end
        local saved,success=pcall(owner.store.write,owner.store,value)
        if not current(host,owner) then return end
        if not saved or not success then host:showInfo(_('Could not save my notebooks. The previous saved copy is kept.'));return end
        owner.value=value;render(host,owner)
    end
    launch=function()
        if not valid() then cancel();return false end
        local ok,started=pcall(owner.worker.start,owner.worker,function()
            local success,value=pcall(Data.fetch,host.client,access,{recover_auth=host.native_renewal~=nil and not context.recovery_attempted})
            return success and value or {native_expired=value==Data.EXPIRED}
        end,complete)
        if not ok or not started then cancel();failed();return false end
        return true
    end
    return launch()
end

local function load_saved_catalog(host,owner,search)
    local context={};owner.context=context
    local function complete(result)
        if owner.context~=context then return end
        owner.context=nil
        if not current(host,owner) then
            if host._notebook_owner==owner then M.cancel(host) end
            return
        end
        local read=type(result)=='table' and result.read==true
            and (result.snapshot==nil or type(result.snapshot)=='table')
        if read then owner.value=result.snapshot end
        render(host,owner)
        if search then
            require('weread.ui.notebook_search').prompt(host,owner,current)
        elseif read and not owner.value and result.has_saved_notes==false then
            refresh(host,owner,true)
        elseif not read then
            host:showInfo(_('Could not list books with saved notes.'))
        end
    end
    local ok,worker=pcall(function()
        return require('weread.lib.memory_worker'):new{scheduler=UI,codec=host.client,
            max_bytes=Store.MAX_PAYLOAD+65536,fast_start=true}
    end)
    if not ok or not worker then complete();return end
    context.worker=worker
    local called,started=pcall(worker.start,worker,function()
        local snapshot=owner.store:read()
        local result={read=true,snapshot=snapshot}
        if not snapshot and not search then
            result.has_saved_notes=Saved.has_saved_snapshots(host.library_db,host.client)
        end
        return result
    end,complete)
    if not called or not started then
        worker:cancel()
        complete()
    end
end

function M.show(host,options)
    if not host.library_db then return false end
    local scope=host.settings:get_auth_scope()
    if not host.library_db:accountKey() or not scope or not host.settings:auth_scope_matches(scope) then
        host:showInfo(_('Please scan the QR code to log in first.'));return false
    end
    host:closeWeReadUI()
    if not host.settings:auth_scope_matches(scope) then return false end
    local account=host.library_db:accountKey()
    if not account then return false end
    local owner={scope=scope,account=account,epoch=host.discovery_epoch or 0,session=host._reader_session_gen,sort='original',
        document=host.ui and host.ui.document,store=Store:new(host.library_db,host.client,account)}
    local menu=host:showList(_('My notebooks'),{{text=_('Loading saved notebooks…'),select_enabled=false}},nil,{
        thought_text=true,on_choice=function(item)
            local index=item.notebook_index
            if index then
                -- An old widget can still hold a row from before a redraw.
                if owner.menu.item_table[index]==item then
                    open_book(host,owner,owner.visible_books[index-owner.book_offset])
                end
            elseif item.callback then
                item.callback()
            end
        end,
    })
    if not menu then return false end
    owner.menu=menu;host._notebook_owner=owner;host._notebook_menu=menu
    local on_close=menu.onCloseWidget
    menu.onCloseWidget=function(instance,...)
        instance._shelf_closed=true;Popup.close(instance);stop(host,owner);close_child(host,owner)
        if host._notebook_owner==owner then host._notebook_owner=nil;host._notebook_menu=nil end
        if on_close then return on_close(instance,...) end
    end
    load_saved_catalog(host,owner,options and options.search)
    return true
end
return M
