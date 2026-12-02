-- Export the two already-saved account snapshots without fetching or changing
-- cloud data. The reader/menu owns cancellation and the worker owns no DOM.
local Model=require('weread.lib.cloud_notes_export')
local Completion=require('weread.ui.notes_export_completion')
local Marks=require('weread.lib.my_cloud_marks')
local Notes=require('weread.lib.notes_export')
local Output=require('weread.lib.notes_export_file')
local Store=require('weread.lib.my_cloud_marks_store')
local Popup=require('weread.ui.shelf_popup')
local UI=require('ui/uimanager')
local PluginUtil=require('weread.lib.plugin_util')
local _,T=PluginUtil.tr,PluginUtil.T
local M={}

local function partial_notice(result)
    return T(_('Partial export. Skipped %1 unreadable snapshots across %2 books.'),
        result.skipped_snapshots,result.affected_books)
end

function M.cancel(host,owner)
    Completion.close(host,owner)
    local picker=owner.export_picker;owner.export_picker=nil
    if picker and Popup.current(owner.menu,picker) then Popup.close(owner.menu) end
    local job=owner.export_job;owner.export_job=nil
    if not job then return end
    if owner.export_worker then owner.export_worker:cancel() end
    if job.output then job.output:abort();job.output=nil end
    if job.busy and host.busy_message==job.busy then host:closeBusy() end
end

local function start(host,owner,current,export)
    if not current(host,owner) or host._weread_suspended or owner.export_job or owner.value~=export.visible then return false end
    local directory=Notes.directory(host.settings)
    local ok,metadata=pcall(Notes.book,export.book,_('WeRead notes'))
    if not ok or not directory then host:showInfo(_('Could not prepare cloud notes export.'));return false end
    local output_format=export.collection and 'txt_part' or export.format
    local made,output=pcall(host.create_notes_output or Output.create,directory,metadata.title,output_format)
    if not made or not output then host:showInfo(_('Could not create the notes export. Check storage and try again.'));return false end
    local job={output=output,started=os.time()};owner.export_job=job
    host:showBusy(_('Exporting saved cloud notes…\nTap or press a key to cancel.'),function()
        if owner.export_job==job then M.cancel(host,owner) end
    end)
    job.busy=host.busy_message
    local function fail(result)
        M.cancel(host,owner)
        if current(host,owner) then
            local message=_(export.failure or 'Could not export cloud notes. Check storage and try again.')
            if result and result.empty==true then
                if result.skipped_snapshots then
                    message=T(_('No readable saved notes to export. Skipped %1 unreadable snapshots across %2 books.'),
                        result.skipped_snapshots,result.affected_books)
                else message=_('No saved cloud notes to export. Refresh the lists while online.') end
            end
            host:showInfo(message)
        end
    end
    if not owner.export_worker then
        local built,worker=pcall(function() return require('weread.lib.memory_worker'):new{scheduler=UI,codec=host.client} end)
        if not built or not worker then fail();return false end
        owner.export_worker=worker
    end
    local labels={author=_('Author'),date=_('Exported at'),marks=_('Cloud marks'),thoughts=_('Thoughts'),
        missing=_('Not saved on this device'),unreadable=_('Saved snapshot unreadable'),
        saved=_('Saved at'),time_unknown=_('Time unavailable'),chapter=_('Chapter'),quoted=_('Quoted text'),note=_('Thought'),
        highlight=_('Highlight'),bookmark=_('Bookmark'),mark=_('Cloud mark'),private=_('Private'),public=_('Public'),unknown=_('Visibility unknown')}
    local launched,active=pcall(owner.export_worker.start,owner.export_worker,function()
        local valid,result=pcall(export.write,function(bytes) return output:write(bytes) end,labels)
        if valid and result and result.ok and output:sync() then return result end
        if valid and result and result.empty==true then return result end
        return {ok=false}
    end,function(result)
        if owner.export_job~=job then return end
        local age=os.time()-job.started
        if not current(host,owner) or host._weread_suspended or owner.value~=export.visible or age<0 or age>120 then
            M.cancel(host,owner);return
        end
        if type(result)~='table' or result.ok~=true or type(result.count)~='number' or result.count<1
            or result.count%1~=0 or result.count>(export.max_items or Model.MAX_ITEMS) or type(result.bytes)~='number' or result.bytes<1
            or result.bytes%1~=0 or result.bytes>Model.MAX_OUTPUT_BYTES then fail(type(result)=='table' and result or nil);return end
        local accepted,complete,identity
        if export.collection then accepted,complete,identity=pcall(output.publish,output,directory,metadata.title,export.format,result.bytes)
        else accepted,complete,identity=pcall(output.accept,output,result.bytes) end
        if not accepted or not complete then fail();return end
        local path=output.path;job.output=nil;M.cancel(host,owner)
        local text=T(_('Exported %1 saved cloud notes to:\n%2'),result.count,path)
        if result.skipped_snapshots then text=partial_notice(result)..'\n\n'..text end
        if export.format=='txt' then
            Completion.show(host,owner,function() return current(host,owner) and owner.value==export.visible end,
                output,result.bytes,identity,text)
        else host:showInfo(text) end
    end)
    if not launched or not active then fail();return false end
    return true
end

local function read_indexed(reader,id,indexed)
    if not indexed then return nil,false end
    local value,_,status=reader:read(id)
    if value then return value,false end
    if status=='invalid' then return nil,true end
    -- The index and payload use the same transaction. A missing row or
    -- failed SQLite read means the export cannot verify this generation.
    error('unreadable saved notebook',0)
end

local function write_notebooks(host,owner,catalog,sink,labels)
    if host.library_db:accountKey()~=owner.account then return end
    return Store.with_read_snapshot(host.library_db,host.client,function(marks,thoughts)
        local known,catalog_books={},catalog and catalog.books or {}
        for _,book in ipairs(catalog_books) do known[book.bookId]=book end
        local lookup=host.settings.book_lookup and host.settings:book_lookup()
        local books=require('weread.lib.notebook_catalog').saved_books(catalog_books,marks:list_ids(),thoughts:list_ids(),function() end)
        local index,now=0,os.time()
        local skipped_snapshots,affected_books=0,0
        local function next_book()
            index=index+1
            local row=books[index]
            if not row then return end
            local id=row.bookId
            local marked,unreadable_marks=read_indexed(marks,id,row.marks)
            local reviewed,unreadable_thoughts=read_indexed(thoughts,id,row.thoughts)
            if unreadable_marks or unreadable_thoughts then
                skipped_snapshots=skipped_snapshots+(unreadable_marks and 1 or 0)+(unreadable_thoughts and 1 or 0)
                affected_books=affected_books+1
            end
            local book=known[id] or lookup and lookup(id)
            if type(book)~='table' or book._library_account_key and book._library_account_key~=owner.account then book={} end
            local title=Marks.valid_text(book.title,4096,false) and book.title or T(_('Book ID: %1'),id)
            local author=type(book.author)=='string' and book.author or type(book.authors)=='string' and book.authors or ''
            if not Marks.valid_text(author,4096,true) then author='' end
            return {book_id=id,book={title=title,author=author},marks=marked,thoughts=reviewed,now=now,
                unreadable_marks=unreadable_marks,unreadable_thoughts=unreadable_thoughts}
        end
        local ok,result=pcall(Model.write_collection,next_book,host.client,sink,labels)
        if not ok then
            if result~='cloud_notes_export/empty' then return end
            result={empty=true}
        end
        if skipped_snapshots==0 then return result end
        result.skipped_snapshots=skipped_snapshots
        result.affected_books=affected_books
        if result.ok then
            local footer='\n'..partial_notice(result)..'\n'
            if result.bytes+#footer>Model.MAX_OUTPUT_BYTES or sink(footer)~=true then return end
            result.bytes=result.bytes+#footer
        end
        return result
    end)
end

function M.show_notebooks(host,owner,current)
    if not current(host,owner) or host._weread_suspended or owner.context or owner.export_job or owner.menu._shelf_popup then return false end
    local catalog=owner.value
    local dialog
    dialog=require('ui/widget/confirmbox'):new{
        keep_dialog_open=true,
        text=_('Export saved notes from all books into one TXT file? Only notes saved on this device are included.')
            ..'\n\n'.._('Unreadable snapshots are skipped and reported.'),
        ok_text=_('Plain text (TXT)'),cancel_text=_('Cancel'),
        ok_callback=function()
            if not current(host,owner) or owner.value~=catalog or owner.export_picker~=dialog
                or not Popup.current(owner.menu,dialog) then return end
            owner.export_picker=nil;Popup.close(owner.menu)
            start(host,owner,current,{
                visible=catalog,book={title=_('My notebooks')},format='txt',collection=true,
                max_items=Model.MAX_ITEMS*2*Store.MAX_BOOKS,
                failure='Could not export all saved notes. Check storage and saved notes, then try again.',
                write=function(sink,labels) return write_notebooks(host,owner,catalog,sink,labels) end,
            })
        end,
        cancel_callback=function() if owner.export_picker==dialog then owner.export_picker=nil end end,
    }
    dialog.onCloseWidget=function() if owner.export_picker==dialog then owner.export_picker=nil end end
    owner.export_picker=dialog;Popup.show(owner.menu,dialog)
    return true
end

function M.show(host,owner,current)
    if not current(host,owner) or not owner.value or owner.context or owner.editor or owner.export_job then return false end
    local variant;if not owner.thoughts then variant='thoughts' end
    local ok,other=pcall(function() return Store:new(host.library_db,host.client,variant):read(owner.id) end)
    if not ok then other=nil end
    if not current(host,owner) then return false end
    local marks,thoughts
    if owner.thoughts then marks,thoughts=other,owner.value else marks,thoughts=owner.value,other end
    local count=(marks and #marks.updated or 0)+(thoughts and #thoughts.reviews or 0)
    if count==0 then host:showInfo(_('No saved cloud notes to export. Refresh the lists while online.'));return false end
    local loaded,book=pcall(host.settings.get_book,host.settings,owner.id)
    if not loaded or book~=nil and type(book)~='table' then host:showInfo(_('Could not prepare cloud notes export.'));return false end
    if not current(host,owner) then return false end
    book=book or {}
    local author=type(book.author)=='string' and book.author or type(book.authors)=='string' and book.authors or ''
    local snapshot={visible=owner.value,marks=marks,thoughts=thoughts,book={
        title=type(book.title)=='string' and book.title or _('WeRead notes'),
        author=author}}
    local function describe(value,rows)
        return value and tostring(#value[rows]) or _('Not saved or unavailable')
    end
    local dialog
    local function choose(format)
        return function()
            if not current(host,owner) or owner.export_picker~=dialog or not Popup.current(owner.menu,dialog) then return end
            owner.export_picker=nil;Popup.close(owner.menu)
            start(host,owner,current,{
                visible=snapshot.visible,book=snapshot.book,format=format,
                write=function(sink,labels)
                    local input={book_id=owner.id,book=snapshot.book,marks=snapshot.marks,thoughts=snapshot.thoughts,now=os.time()}
                    return Model.write(input,format,host.client,sink,labels)
                end,
            })
        end
    end
    dialog=require('ui/widget/confirmbox'):new{keep_dialog_open=true,
        text=T(_('Export all saved cloud marks and thoughts, regardless of the current filter.\nMarks: %1\nThoughts: %2\n\nOnly data saved on this device is included.'),
            describe(marks,'updated'),describe(thoughts,'reviews')),
        ok_text=_('JSON'),ok_callback=choose('json'),cancel_text=_('Cancel'),
        cancel_callback=function() if owner.export_picker==dialog then owner.export_picker=nil end end,
        other_buttons={{
            {text=_('Markdown'),callback=choose('markdown')},
            {text=_('Plain text (TXT)'),callback=choose('txt')},
        }},other_buttons_first=true}
    dialog.onCloseWidget=function() if owner.export_picker==dialog then owner.export_picker=nil end end
    owner.export_picker=dialog;Popup.show(owner.menu,dialog)
    return true
end
return M
