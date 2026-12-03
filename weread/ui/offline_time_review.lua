-- Native ledger review and explicit background transfer of historical batches.
local C=require('weread.lib.readtime_transfer_contract')
local Queue=require('weread.lib.readtime_transfer_queue')
local Coverage=require('weread.lib.readtime_coverage')
local NetworkLink=require('weread.lib.network_link')
local Popup=require('weread.ui.shelf_popup')
local Query=require('weread.lib.search_query')
local Date=require('weread.lib.readtime_review_date')
local UI=require('ui/uimanager')
local Util=require('weread.lib.plugin_util')
local _,T=Util.tr,Util.T
-- A verified zero-version imported book may return a 10,000-chapter source
-- reference from the scan worker. Its bounded UID/index list can exceed
-- 256 KiB, even though no chapter text or credentials are in that response.
local M={REVIEW_WORKER_MAX_BYTES=1024*1024}
local STATUS={recording='Recording offline reading',recording_native='Recording E-Ink chapter reading time',
    online='Online; offline recording is idle',disabled='Disabled',paused='Paused',
    no_book='Open a WeRead book to record time',reader_hidden='Return to the reading page to record time',
    native_time_checking='Checking the saved E-Ink chapter',
    native_time_unavailable='Could not verify this E-Ink chapter; time is not recorded',
    book_mismatch='This file does not match the reading book; time is not recorded',unsupported_book='Offline time recording is unavailable for public-account articles',
    account_unavailable='Log in to associate offline reading time',statistics_unavailable='Enable KOReader Reading statistics to record time',
    clock_unavailable='Device clock is unavailable',clock_changed='Device clock changed; recording is waiting',
    storage_error='Could not save offline reading time',storage_unavailable='Could not save offline reading time',
    ledger_full='Offline reading time storage is full',network_unavailable='Waiting for a known network state'}
local STATES={pending='Pending local records',in_flight='Checking saved time',unknown='Uncertain time records',covered='Covered time records'}
local TRANSFER_UNAVAILABLE='Could not read transfer status. Saved time is still available.'
local function close_field(host,key)
    local widget=host[key];host[key]=nil
    if widget then
        if key=='_offline_time_menu' then Popup.close(widget) end
        UI:close(widget)
    end
end
function M.close(host)
    local context=host._offline_time_review
    if host.offline_time_transfer_service then host.offline_time_transfer_service:cancel() end
    host._offline_time_review=nil
    if host.offline_time_review_worker then host.offline_time_review_worker:cancel() end
    if context and context.busy and host.busy_message==context.busy then host:closeBusy() end
    close_field(host,'_offline_time_detail');close_field(host,'_offline_time_menu')
end
local function owns(host,context)
    return host._offline_time_review==context and host.library_db:accountKey()==context.account
        and (not context.origin_current or context.origin_current())
        and (host.discovery_epoch or 0)==context.epoch and (host.ui and host.ui.document)==context.document
        and host._reader_session_gen==context.session
        and (not context.auth_checked or context.auth and host.settings:auth_scope_matches(context.auth))
end
local function format_title(text)
    if type(text)~='string' or text=='' then return nil end
    local chars={};local count=0
    for char in text:gsub('[%c]+',' '):gmatch('[%z\1-\127\194-\244][\128-\191]*') do
        count=count+1;if count>60 then chars[#chars+1]='…';break end;chars[#chars+1]=char
    end
    return #chars>0 and table.concat(chars) or nil
end
local function titles(host,ids,matches)
    local stored=host.library_db:getBookTitles(ids)
    local result,seen,lookup={},{},nil
    for _id_index,id in ipairs(ids) do
        if not seen[id] then
            seen[id]=true
            local name=stored[id]
            local caption=format_title(name)
            if not caption and host.settings.book_title_lookup then
                lookup=lookup or host.settings:book_title_lookup()
                name=lookup(id)
                caption=format_title(name)
            end
            if not matches then result[id]=caption or _('Unknown book')
            elseif matches(id,name) then result[id]=caption or T(_('Book ID: %1'),id) end
        end
    end
    return result
end
local function matching_titles(host,query)
    local matches
    if query then
        local search=require('weread.lib.shelf_search')
        local needle=search.prepare(query)
        local terms,fold=search.terms(needle),search.cached_fold()
        matches=function(id,name) return search.matches({book_id=id,title=name},needle,terms,fold) end
    end
    return function(ids)
        local found={}
        -- The library title projection accepts at most 20 distinct book IDs.
        for first=1,#ids,20 do
            for id,name in pairs(titles(host,{unpack(ids,first,math.min(first+19,#ids))},matches)) do
                found[id]=name
            end
        end
        return found
    end
end
local function title(host,id)
    return titles(host,{id})[id]
end
local function time_label(row)
    local stamp=Date.local_stamp(row.start_time,row.time_zone)
    if not stamp then return _('Time needs verification') end
    local valid,value=pcall(os.date,'!%Y-%m-%d %H:%M:%S',stamp)
    return valid and type(value)=='string' and value..' '..row.time_zone or _('Time needs verification')
end
local function seconds(value) return T(_('%1 s'),tostring(value)) end
local load,transfer
local function clear_busy(host,context)
    if context.busy and host.busy_message==context.busy then host:closeBusy() end
    context.busy=nil
end
function M.network_disconnected(host)
    local context=host._offline_time_review
    local operation=context and context.operation
    if operation and operation.on_disconnect then operation.on_disconnect() end
end
local function selection_diagnostics(value)
    local report=assert(value.report)
    assert(type(report)=='table' and type(report.scan_complete)=='boolean' and C.integer(report.scanned,0,50000))
    local fields={'unsupported','conflicting','covered','untracked','deferred','deferred_today','deferred_zone','deferred_other_day','skipped'}
    for _,key in ipairs(fields) do assert(C.integer(report[key],0,3000000)) end
    assert(report.deferred==report.deferred_today+report.deferred_zone+report.deferred_other_day)
    local lines={T(_('Pending records checked: %1'),tostring(report.scanned)),
        _('The amounts below describe this check and may not cover every book or time period. Overlapping records may be counted more than once.')}
    local labels={
        {'deferred_today','Today in Beijing time: %1'},
        {'deferred_zone','Other time zones, not yet transferable: %1'},
        {'deferred_other_day','Other historical dates, for a later batch: %1'},
        {'unsupported','Source or time needs verification: %1'},
        {'untracked','Before coverage tracking began: %1'},
        {'covered','Reserved for other reports: %1'},
        {'conflicting','Overlapping local records: %1'},
        {'skipped','Books skipped in this session: %1'},
    }
    local found=false
    for _i,entry in ipairs(labels) do
        local amount=report[entry[1]]
        if amount>0 then lines[#lines+1]=T(_(entry[2]),seconds(amount));found=true end
    end
    if not found then lines[#lines+1]=_('No excluded time was identified in this check.') end
    if not report.scan_complete then lines[#lines+1]=_('The check stopped after preparing a full batch.') end
    return table.concat(lines,'\n')
end
local function dialog(host,context,text,back,actions)
    close_field(host,'_offline_time_detail')
    local widget
    local buttons={{
        {text=_('Back'),callback=function()
            if host._offline_time_detail~=widget then return end
            if not owns(host,context) then M.close(host);return end
            close_field(host,'_offline_time_detail');back()
        end},
        {text=_('Close'),callback=function() if host._offline_time_detail==widget then M.close(host) end end},
    }}
    for _i,action in ipairs(actions or {}) do
        local item=action
        buttons[#buttons+1]={{text=_(item.text),callback=function()
            if host._offline_time_detail~=widget then return end
            if not owns(host,context) then M.close(host);return end
            close_field(host,'_offline_time_detail');item.callback()
        end}}
    end
    widget=require('ui/widget/buttondialog'):new{title=text,buttons=buttons,tap_close_callback=function()
        if host._offline_time_detail==widget then host._offline_time_detail=nil;M.close(host) end
    end}
    host._offline_time_detail=widget;UI:show(widget)
end
local function menu_position(widget)
    local focus=widget.getFocusItem and widget:getFocusItem()
    for index,row in ipairs(widget.item_group or {}) do
        if row==focus then return {page=widget.page,focus=index} end
    end
    return {page=widget.page}
end
local function search_label(args)
    local date=args.last_date and T(_('Dates %1 to %2'),args.date,args.last_date) or args.date
    if date and args.query then return date..'  ·  '..args.query end
    return date or args.query
end
local function search_menu(host,context,widget,args)
    local function current()
        return owns(host,context) and host._offline_time_menu==widget and not context.busy
    end
    widget.onLeftButtonTap=function()
        if not current() or widget._shelf_popup then return true end
        local input
        local function submit(clear)
            if not current() or not Popup.current(widget,input) then return end
            local keyword,date,last_date='','',''
            if not clear then keyword,date,last_date=unpack(input:getFields()) end
            keyword,date,last_date=Query.trim(keyword),Query.trim(date),Query.trim(last_date)
            if not require('weread.lib.utf8_text').valid(keyword,1024,true) then
                host:showInfo(_('Search text is too long or invalid.'));return
            end
            if date~='' and not Date.midnight(date) or last_date~='' and not Date.midnight(last_date) then
                host:showInfo(_('Enter a valid date in YYYY-MM-DD format.'));return
            end
            if last_date~='' and (date=='' or last_date<date) then
                host:showInfo(_('Enter an end date on or after the start date.'));return
            end
            Popup.close(widget)
            if keyword==(args.query or '') and date==(args.date or '') and last_date==(args.last_date or '') then return end
            local original=args.original or args
            if not args.original then original.position=menu_position(widget) end
            local next_page=original
            if keyword~='' or date~='' then
                next_page={category=args.category,cursors={0},index=1,upper_id=args.upper_id,original=original,
                    query=keyword~='' and keyword or nil,date=date~='' and date or nil,
                    last_date=last_date~='' and last_date or nil}
            end
            load(host,context,'page',next_page,widget)
        end
        local function search() submit(false) end
        input=require('ui/widget/multiinputdialog'):new{
            title=_('Search saved reading time'),enter_callback=search,fields={
                {description=_('Book title or ID'),text=args.query or ''},
                {description=_('Date or start date (YYYY-MM-DD)'),text=args.date or ''},
                {description=_('End date (optional)'),text=args.last_date or ''},
            },buttons={{
                {text=_('Clear'),callback=function() submit(true) end},
                {text=_('Search'),callback=search},
                {text=_('Cancel'),id='close',callback=function()
                    if Popup.current(widget,input) then Popup.close(widget) end
                end},
            }},
        }
        Popup.show(widget,input,function(prompt) host:showInputDialog(prompt) end)
        return true
    end
end
local function menu(host,context,name,items,page)
    close_field(host,'_offline_time_menu')
    local widget
    for _i,item in ipairs(items) do
        if item.callback then
            local callback=item.callback
            item.callback=function()
                if host._offline_time_menu~=widget or context.busy or widget._shelf_popup then return end
                if not owns(host,context) then M.close(host);return end
                callback(widget)
            end
        else item.select_enabled=false end
    end
    widget=host:showList(name,items,nil,{items_per_page=8,left_icon=page and 'appbar.search',subtitle=page and search_label(page)})
    host._offline_time_menu=widget
    if not widget then return end
    widget.close_callback=function()
        Popup.close(widget)
        if host._offline_time_menu==widget then host._offline_time_menu=nil;M.close(host) end
    end
    if page then
        -- Page actions own their transitions. The stock menu calls its close
        -- callback after a tap, which would cancel a search's next batch.
        widget.onMenuSelect=function(instance,item)
            if item.select_enabled~=false then return instance:onMenuChoice(item) end
            return true
        end
        search_menu(host,context,widget,page)
        local position=page.position
        if position and position.page and widget.updateItems then
            widget.page=math.min(position.page,widget.page_num)
            local first=widget.items_max_lines and widget.page_items[widget.page][1] or (widget.page-1)*widget.perpage+1
            local focus=position.focus and math.min(position.focus,#items-first+1)
            widget.itemnumber=focus and first+focus-1
            widget:updateItems(focus,true)
        end
    end
end
local function render(host,context,kind,value,args)
    if kind=='summary' then
        local summary=value.summary;local state=STATUS[context.error or context.state] or 'Could not save offline reading time'
        context.transfer_unavailable=value.transfer_unavailable
        local items={
            {text=_(state)},
            {text=_('Pending local records'),mandatory=seconds(summary.pending),callback=function() load(host,context,'page',{category='pending',cursors={0},index=1}) end},
            {text=_('Uncertain time records'),mandatory=seconds(summary.unknown+summary.in_flight),callback=function() load(host,context,'page',{category='review',cursors={0},index=1}) end},
            {text=_('Covered time records'),mandatory=seconds(summary.covered),callback=function() load(host,context,'page',{category='covered',cursors={0},index=1}) end},
            {text=_('Confirmed transferred time'),mandatory=seconds(summary.confirmed)},
        }
        if context.transfer_unavailable then
            items[#items+1]={text=_(TRANSFER_UNAVAILABLE)}
        else
            if value.record then items[#items+1]={text=_('Review unfinished transfer'),callback=function()
                load(host,context,'transfer_record',{})
            end} end
            items[#items+1]={text=_('Check saved time'),callback=function() load(host,context,'selection',{}) end}
            items[#items+1]={text=_('Check today’s E-Ink chapter time'),callback=function()
                load(host,context,'selection',{current_day=true})
            end}
        end
        items[#items+1]={text=_('Refresh local records'),callback=function() M.show(host,context.origin_current) end}
        if not context.transfer_unavailable then
            items[#items+1]={text=_('Historical and today’s E-Ink batches are checked separately.')}
        end
        local options=host.settings.get and host.settings:get('offline_time',{})
        local auto_enabled=type(options)=='table' and options.auto_native==true
        if auto_enabled and not context.transfer_unavailable then
            local auto_item
            if NetworkLink.protected(host) then
                auto_item={text=_('Saved reading time stays on this device while account protection is active.')}
            elseif options.enabled~=true then
                auto_item={text=_('Automatic E-Ink time sync is paused while local recording is off.')}
            elseif value.record then
                auto_item={text=_('Automatic E-Ink time sync is waiting for transfer review.')}
            elseif host._native_auto_time_blocked then
                auto_item={text=_('Retry automatic E-Ink time sync'),callback=function()
                    require('weread.lib.native_direct_time_auto').start(host,true)
                    load(host,context,'summary',{})
                end}
            elseif host._native_auto_time then
                auto_item={text=_('Automatic E-Ink time sync is enabled.')}
            else
                auto_item={text=_('Automatic E-Ink time sync is waiting for a connected reader.')}
            end
            table.insert(items,2,auto_item)
        end
        menu(host,context,_('Local reading time'),items)
    elseif kind=='page' then
        local page=value.page;local items={}
        args.upper_id=page.upper_id
        local function goto_batch(widget,index)
            load(host,context,'page',{category=args.category,cursors=args.cursors,index=index,upper_id=args.upper_id,
                query=args.query,date=args.date,last_date=args.last_date,original=args.original},args.original and widget or nil)
        end
        for _i,entry in ipairs(page.rows) do
            items[#items+1]={text=time_label(entry.source)..'\n'..entry.title,mandatory=seconds(entry.source.duration),
                callback=function(widget)
                    args.position=menu_position(widget)
                    load(host,context,'detail',{entry=entry,back=args})
                end}
        end
        if #items==0 then items[1]={text=_(args.original and 'No matching saved time records.' or 'No saved time in this category.')} end
        if args.index>1 then items[#items+1]={text=_('Previous batch'),callback=function(widget)
            goto_batch(widget,args.index-1)
        end} end
        if page.has_more then items[#items+1]={text=_('Next batch'),callback=function(widget)
            args.cursors[args.index+1]=page.last_id
            goto_batch(widget,args.index+1)
        end} end
        items[#items+1]={text=_('Local reading time'),callback=function() load(host,context,'summary',{}) end}
        menu(host,context,_(args.category=='review' and 'Uncertain time records' or args.category=='covered' and 'Covered time records' or 'Pending local records'),items,args)
    elseif kind=='detail' then
        local entry=value.entry;local row=entry.source
        local verified=C.verified(row,os.time(),true,true)
        local source_label=row.version_source=='native_direct' and 'E-Ink chapter source will be checked before transfer'
            or verified and (row.book_version==0 and 'Cached source will be checked before transfer'
            or 'Captured download source is available') or 'Download source needs verification'
        local text=entry.title..'\n'..time_label(row)..'\n'..T(_('Duration: %1'),seconds(row.duration))
            ..'\n'.._(STATES[entry.state])..'\n'.._(source_label)
        if entry.state=='pending' then
            if value.coverage then
                text=text..'\n'..T(_('Known covered time: %1'),seconds(value.coverage.covered))
                    ..'\n'..T(_('Time before coverage tracking: %1'),seconds(value.coverage.unverified))
            else
                text=text..'\n'.._(TRANSFER_UNAVAILABLE)
            end
        end
        if entry.conflict then text=text..'\n'.._('Overlapping local time is kept for review.') end
        if entry.state=='unknown' or entry.state=='in_flight' then text=text..'\n'.._('Uncertain records are kept and will not be sent again automatically.') end
        dialog(host,context,text,function() load(host,context,'page',args.back) end)
    elseif kind=='selection' then
        local chosen=value.selection
        local selection_args=args.current_day and {current_day=true} or {}
        local text=chosen and value.title..'\n'..T(_('Local duplicate check: %1'),seconds(chosen.seconds))
            ..'\n'..time_label(chosen.protocol_rows[1]) or _('No locally verified time is available in this check.')
        local protected=NetworkLink.protected(host)
        local actions={}
        if chosen then
            if not protected then
                actions[1]={text='Transfer this batch',callback=function() transfer(host,context,'send',chosen) end}
            end
            actions[#actions+1]={text='Skip this book for now',callback=function()
                context.excluded[chosen.book_id]=true;load(host,context,'selection',selection_args)
            end}
        end
        local details=selection_diagnostics(value)
        actions[#actions+1]={text='Why some time was not selected',callback=function()
            dialog(host,context,details,function() load(host,context,'selection',selection_args) end)
        end}
        dialog(host,context,text..'\n\n'.._(protected and 'Saved reading time stays on this device while account protection is active.' or args.current_day
            and 'Only the displayed current-day batch is sent. Uncertain requests are kept and never resent.'
            or 'Only the displayed historical batch is sent. Uncertain requests are kept and never resent.'),
            function() load(host,context,'summary',{}) end,actions)
    elseif kind=='transfer_record' then
        local record=value.record
        if not record then load(host,context,'summary',{});return end
        local receipt=record.evidence~=nil
        local confirmed=record.phase=='confirmed' and receipt and record.evidence.audit~=nil
        local text=value.title..'\n'.._(confirmed and 'Cloud accounting is confirmed. Only local bookkeeping remains.'
            or receipt and 'Receipt saved; cloud accounting still needs checking.'
            or 'This transfer needs review. It will not be sent again.')
        if record.metadata.seconds then text=text..'\n'..T(_('Duration: %1'),seconds(record.metadata.seconds)) end
        local actions={}
        if record.phase=='acknowledged' and not NetworkLink.protected(host) then
            actions[#actions+1]={text='Check cloud result without sending again',callback=function() transfer(host,context,'resolve',record) end}
        elseif record.phase=='prepared' or record.phase=='confirmed' and receipt then
            actions[#actions+1]={text='Finish local bookkeeping',callback=function() transfer(host,context,'recover',record) end}
        end
        if record.phase~='prepared' and not (record.phase=='confirmed' and receipt) then
            actions[#actions+1]={text='Keep as uncertain and continue',callback=function() transfer(host,context,'retire',record) end}
        end
        text=text..'\n\n'.._(confirmed and 'Only local bookkeeping will be completed. No network request is needed.'
            or 'Keeping an uncertain transfer preserves its records and prevents duplicate sends. It does not confirm cloud accounting.')
        dialog(host,context,text,function() load(host,context,'summary',{}) end,actions)
    end
end
transfer=function(host,context,mode,input)
    if not owns(host,context) then M.close(host);return end
    local online=mode=='send' or mode=='resolve'
    if online and NetworkLink.protected(host) then
        host:showWeReadDeviceProtection();return
    end
    if online and not NetworkLink.available(host) then
        host:showInfo(_('No network connection. Please connect Wi-Fi and try again.'));load(host,context,'summary',{});return
    end
    local operation={}
    local function active() return owns(host,context) and context.operation==operation end
    local function current() return active() and (not online or NetworkLink.available(host)) end
    if not host.offline_time_transfer_service then
        local journal=require('weread.lib.readtime_transfer_store'):new{ledger=host.offline_time.store,
            coverage=host.readtime_coverage or Coverage:new(host.settings.data_dir),codec=host.client}
        host.offline_time_transfer_service=require('weread.lib.readtime_transfer_service'):new{settings=host.settings,client=host.client,
            scheduler=UI,journal=journal,task_options={experimental_cb=true,allow_current_native=true},acquire=function(book)
                return require('weread.lib.readtime_transfer_lease').acquire(host,book,current)
            end}
    else
        host.offline_time_transfer_service.acquire=function(book)
            return require('weread.lib.readtime_transfer_lease').acquire(host,book,current)
        end
    end
    local references,book,chapters
    local selection=mode=='send' and input or input.metadata
    local direct=online and (selection.native_direct==true or type(selection.source)=='table' and selection.source.kind=='native_direct')
    if online then
        local id=input.book_id or input.metadata.book_id
        if direct then
            if mode=='resolve' then references={selection.source.ref} end
        else
            book=host.settings:get_book(id)
            chapters=book and book.chapters
            if type(chapters)~='table' or #chapters==0 then chapters=host.library_db:getChapters(id) end
            if type(chapters)~='table' or #chapters<=126 then
                references=require('weread.lib.readtime_source').references(book,chapters,selection)
                if not references then host:showInfo(_('Download source needs verification'));load(host,context,'summary',{});return end
            end
        end
    end
    context.operation=operation
    if online then
        operation.on_disconnect=function()
            if not active() then return end
            context.operation=nil
            if operation.source_page then host.offline_time_review_worker:cancel() end
            if operation.service then operation.service:cancel() end
            clear_busy(host,context)
            dialog(host,context,_('Connection interrupted. Saved reading time is kept. Review unfinished transfers before trying again.'),
                function() load(host,context,'summary',{}) end)
        end
    end
    local function outdated()
        if active() and online and not NetworkLink.available(host) then operation.on_disconnect()
        elseif host._offline_time_review==context and context.operation==operation then M.close(host) end
    end
    host:showBusy(_(online and 'Checking and transferring saved time...' or 'Updating saved time...'),function() M.close(host) end)
    context.busy=host.busy_message
    local function start(refs)
        if not current() then outdated();return end
        local service=host.offline_time_transfer_service
        local started,reason=service:start(mode,context.account,input,refs,current,function(result)
            if not active() or result.kind=='cancelled' then outdated();return end
            context.operation=nil
            clear_busy(host,context)
            local auto=package.loaded['weread.lib.native_direct_time_auto']
            if auto and (result.kind=='confirmed' or result.kind=='completed') then auto.start(host,true) end
            local labels={confirmed='This batch is independently confirmed in cloud reading time.',
                saved_confirmation='Cloud accounting is confirmed. Finish local bookkeeping from the review menu.',
                completed='Local records updated. Original transfer evidence is kept.',
                unconfirmed='Cloud accounting is not confirmed. The request is kept and will not be sent again.',
                unsupported_source='This imported book format cannot transfer saved time yet. Its records are kept.',
                position_required='This book has no cloud reading position yet. Sync a page first, then transfer the saved reading time. The local records are kept.',
                unavailable='Could not complete this operation. Saved records are kept.',login='Log in again before checking saved time.'}
            local actions={}
            if result.kind=='position_required' and direct and context.document and refs and refs[1]
                and context.document.file==refs[1].file then
                actions[1]={text='Open reading quick menu',callback=function()
                    M.close(host);require('weread.ui.reader_navigation').onShowWeReadQuickMenu(host)
                end}
            end
            dialog(host,context,_(labels[result.kind] or labels.unconfirmed),function() load(host,context,'summary',{}) end,actions)
        end)
        if started and active() then
            operation.service=service
        elseif not started and active() then
            if not current() then outdated();return end
            context.operation=nil
            clear_busy(host,context)
            local label=reason=='position_pending' and 'Review the unfinished position synchronization for this book first.'
                or reason=='busy' and 'Another synchronization is running. Try again after it finishes.'
                or reason=='login' and 'Log in again before checking saved time.' or 'Could not complete this operation. Saved records are kept.'
            dialog(host,context,_(label),function() load(host,context,'summary',{}) end)
        end
    end
    if not online or references then start(references);return end
    local previous=mode=='resolve' and input.metadata.source or nil
    local scope=direct and host.settings:get_auth_scope() or nil
    local worker=host.offline_time_review_worker
    local scan
    scan=function(cursor,prior)
        if not current() then outdated();return end
        local page={};operation.source_page=page
        local ran,started=pcall(worker.start,worker,function()
            if direct then
                return require('weread.lib.native_direct_readtime_source').scan_page(
                    host.settings,context.account,scope,selection,cursor,prior,current)
            end
            return require('weread.lib.readtime_source').scan_page(book,chapters,selection,previous,cursor)
        end,function(result)
            if operation.source_page~=page then return end
            operation.source_page=nil
            if not current() then outdated();return end
            if type(result)=='table' and result.kind=='found' and type(result.reference)=='table' then
                start({result.reference})
            elseif type(result)=='table' and result.kind=='more' and result.cursor==cursor+32
                and result.cursor<=(direct and 2001 or #chapters+2) then
                scan(result.cursor,result.prior)
            else
                if context.busy and host.busy_message==context.busy then host:closeBusy() end;context.busy=nil
                host:showInfo(_('Download source needs verification'));load(host,context,'summary',{})
            end
        end)
        if not ran or not started then
            if context.busy and host.busy_message==context.busy then host:closeBusy() end;context.busy=nil
            host:showInfo(_('Download source needs verification'));load(host,context,'summary',{})
        end
    end
    if worker and type(worker.start)=='function' then scan(1)
    else
        if context.busy and host.busy_message==context.busy then host:closeBusy() end;context.busy=nil
        host:showInfo(_('Download source needs verification'));load(host,context,'summary',{})
    end
end
load=function(host,context,kind,args,source_menu)
    if not owns(host,context) then M.close(host);return end
    close_field(host,'_offline_time_detail')
    if not source_menu then close_field(host,'_offline_time_menu') end
    if host.offline_time_review_worker then host.offline_time_review_worker:cancel() end
    local operation={};context.operation=operation
    local function active()
        return owns(host,context) and context.operation==operation
            and (not source_menu or host._offline_time_menu==source_menu)
    end
    if kind=='summary' then context.state,context.error=host.offline_time.state,host.offline_time.error end
    local message=args.original and 'Searching saved reading time…\nTap or press a key to cancel.' or 'Reading saved time...'
    host:showBusy(_(message),function()
        if not active() then return end
        if not source_menu then M.close(host);return end
        context.operation=nil
        if host.offline_time_review_worker then host.offline_time_review_worker:cancel() end
        clear_busy(host,context)
    end)
    context.busy=host.busy_message
    local function fail()
        if source_menu and host._offline_time_menu==source_menu then
            context.operation=nil
            clear_busy(host,context)
        else M.close(host) end
        host:showInfo(_('Could not read saved time. The records are kept.'))
    end
    if not host.offline_time_review_worker then
        local ok,worker=pcall(function() return require('weread.lib.memory_worker'):new{scheduler=UI,codec=host.client,max_bytes=M.REVIEW_WORKER_MAX_BYTES} end)
        if not ok then fail();return end;host.offline_time_review_worker=worker
    end
    local ledger=host.offline_time.store;local coverage=host.readtime_coverage or Coverage:new(host.settings.data_dir)
    local ran,started=pcall(host.offline_time_review_worker.start,host.offline_time_review_worker,function()
        if kind=='summary' or kind=='transfer_record' or kind=='selection' then
            local journal=require('weread.lib.readtime_transfer_store'):new{ledger=ledger,coverage=coverage,codec=host.client}
            local summary=kind=='summary' and assert(ledger:summary(context.account)) or nil
            local saved=journal:read(context.account)
            local record=saved and saved.record
            if summary then return {summary=summary,record=record,transfer_unavailable=not saved} end
            if not saved then return {transfer_unavailable=true} end
            if kind=='transfer_record' then return {record=record,title=record and title(host,record.metadata.book_id)} end
        end
        if kind=='page' then
            if args.original then
                return {page=assert(ledger:search_review_page(context.account,args.category,args.cursors[args.index],
                    args.upper_id,20,matching_titles(host,args.query),args.date,args.last_date))}
            end
            local page=assert(ledger:review_page(context.account,args.category,args.cursors[args.index],args.upper_id,20))
            local ids={}
            for _,entry in ipairs(page.rows) do ids[#ids+1]=entry.source.book_id end
            local names=titles(host,ids)
            for _,entry in ipairs(page.rows) do entry.title=names[entry.source.book_id] end
            return {page=page}
        end
        if kind=='detail' then
            local original=args.entry.source
            local page=assert(ledger:review_page(context.account,'all',original.id-1,original.id,1));local entry=assert(page.rows[1])
            assert(C.digest(entry.source)==C.digest(original),'changed');entry.title=title(host,entry.source.book_id)
            local counts=entry.state=='pending' and not context.transfer_unavailable
                and coverage:preview_individual(context.account,{entry.source})
            return {entry=entry,coverage=counts or nil}
        end
        local result=assert(Queue:new{ledger=ledger,coverage=coverage}:select(context.account,nil,
            {historical=not args.current_day,current_day=args.current_day==true,allow_cb=true,allow_native=true,exclude_book_ids=context.excluded}))
        result.title=result.selection and title(host,result.selection.book_id) or nil;return result
    end,function(value)
        if not active() then
            if host._offline_time_review==context and context.operation==operation then M.close(host) end
            return
        end
        context.operation=nil
        clear_busy(host,context)
        if type(value)~='table' or value.error then fail();return end
        if kind~='summary' and value.transfer_unavailable then load(host,context,'summary',{});return end
        local ok=pcall(render,host,context,kind,value,args)
        if not ok then fail() end
    end)
    if not ran or not started then fail() end
end
function M.show(host,origin_current)
    if origin_current then
        if not origin_current() then return end
        M.close(host)
    else
        host:closeWeReadUI()
    end
    if not host.offline_time or not host.library_db then return end
    local account=host.library_db:accountKey()
    if not C.account(account) then host:showInfo(_('Log in to associate offline reading time'));return end
    host.offline_time:update('status')
    local context={account=account,epoch=host.discovery_epoch or 0,session=host._reader_session_gen,excluded={},
        document=host.ui and host.ui.document,state=host.offline_time.state,error=host.offline_time.error,
        auth_checked=host.settings.get_auth_scope~=nil,origin_current=origin_current,
        auth=host.settings.get_auth_scope and host.settings:get_auth_scope()}
    if context.auth_checked and not context.auth then host:showInfo(_('Log in to associate offline reading time'));return end
    host._offline_time_review=context;load(host,context,'summary',{})
end
return M
