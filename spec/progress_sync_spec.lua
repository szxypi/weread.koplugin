-- Unit tests for weread/lib/progress_sync.lua.
-- Run from the repo root with:
--   lua spec/progress_sync_spec.lua

package.path = "./?.lua;" .. package.path
local ProgressSync = require("weread.lib.progress_sync")

local failures, checks = 0, 0
local current_test

local function eq(got, want, label)
    checks = checks + 1
    if got ~= want then
        failures = failures + 1
        print(string.format("FAIL [%s] %s: got %s, want %s",
            current_test, label, tostring(got), tostring(want)))
    end
end

local function test(name, fn)
    current_test = name
    fn()
end

-- Mirrors PULL_RETRY_DELAY_SECONDS in weread/lib/progress_sync.lua.
local PULL_RETRY_DELAY_SECONDS = 15

local chapters = {
    { chapterUid = 11, chapterIdx = 1, wordCount = 100 },
    { chapterUid = 22, chapterIdx = 2, wordCount = 300 },
    { chapterUid = 33, chapterIdx = 3, wordCount = 600 },
}

local function fixture(remote, options)
    options = options or {}
    local fixture_book=options.book_id or "book"
    local document = {
        file = "/cache/book/full.epub",
        page = 25,
        getCurrentPage = function(self) return self.page end,
        getPageCount = function() return 100 end,
    }
    local book = {
        book_id = fixture_book,
        title = "Book",
        summary = "Book",
        cached_file = document.file,
        cached_chapters = {
            ["11"] = document.file,
            ["22"] = document.file,
            ["33"] = document.file,
        },
    }
    local values = {
        account = { user_vid = "fixture-account-a" },
        sync = {
            pull_on_open = true,
            upload_on_close = true,
            ask_on_conflict = true,
        },
        books = { [fixture_book] = book },
    }
    local settings = {
        get = function(_self, key, default)
            return values[key] or default
        end,
        set = function(_self, key, value)
            values[key] = value
        end,
        flush = function() end,
        is_api_configured = function() return true end,
        is_cookie_configured = function() return true end,
    }
    local queue = {}
    local scheduler = {
        scheduleIn = function(_self, delay, callback)
            queue[#queue + 1] = { delay = delay, callback = callback }
        end,
    }
    local choices = {}
    local uploads = {}
    local jumps = {}
    local notifications = {}
    local client = {
        get_progress = function()
            return { book = remote }
        end,
        get_web_progress = function()
            return remote
        end,
    }
    local sync = ProgressSync:new{
        settings = settings,
        client = client,
        scheduler = scheduler,
        get_document = function() return document end,
        get_footer = options.get_footer,
        get_source_position = options.get_source_position,
        get_view_mode = options.get_view_mode,
        get_viewport_height = options.get_viewport_height,
        get_navigation_xpointer = options.get_navigation_xpointer,
        detect_book = function() return fixture_book end,
        get_book = function() return book end,
        get_chapters = options.get_chapters or function() return chapters end,
        refresh_catalog = options.refresh_catalog,
        get_file_context = options.get_file_context or function()
            return nil, nil, true
        end,
        run_online = options.run_online or function(_kind, callback)
            callback()
            return true
        end,
        upload_position = function(_book_id, position, elapsed)
            uploads[#uploads + 1] = position
            eq(elapsed, 0, "progress upload has zero reading time")
            return true, { accepted = true, position_confirmed = true, acknowledged = true }
        end,
        goto_fraction = function(fraction)
            jumps[#jumps + 1] = fraction
            document.page = math.floor(fraction * 100 + 0.5)
            return true
        end,
        open_chapter = function() return true end,
        on_choice = function(context)
            choices[#choices + 1] = context
        end,
        notify = function(code, data)
            notifications[#notifications + 1] = { code = code, data = data }
        end,
        is_online = options.is_online,
        now = options.now,
    }
    local function step()
        local entry = table.remove(queue, 1)
        if not entry then return false end
        entry.callback()
        return true
    end
    local function drain()
        local count = 0
        while #queue > 0 do
            count = count + 1
            assert(count < 20, "scheduler did not quiesce")
            step()
        end
    end
    return {
        sync = sync,
        document = document,
        values = values,
        choices = choices,
        uploads = uploads,
        jumps = jumps,
        notifications = notifications,
        queue = queue,
        client = client,
        step = step,
        drain = drain,
    }
end

test('initial offline lookup leaves page events responsive and checkpoints the latest viewport',function()
    local f=fixture({})
    f.values.sync.pull_on_open=false
    local done,cancelled,reads
    f.sync.prepare_offline_position=function(_id,_document,ready)
        done=ready
        return function() cancelled=true end
    end
    local index=require('weread.lib.position_mapper').single_chapter_index(chapters)
    f.sync.get_offline_position_context=function()
        reads=(reads or 0)+1
        return index,chapters[2]
    end
    f.sync:on_reader_ready()
    assert(f.step())
    f.document.page=50
    f.sync:on_page_update()
    eq(reads,nil,'page move did not force a synchronous catalog read')
    done()
    eq(cancelled,nil,'normal receipt did not cancel the worker')
    eq(f.sync.offline_open,nil,'normal receipt completed startup')
    local position=f.values.books.book.pending_upload_position
    assert(position and position.chapter_uid==22 and position.chapter_offset>75,'page moved while preparing was not saved')
    eq(reads,1,'startup captured once from the prepared index')
end)

test('closing or suspending with an initial lookup pending saves local movement',function()
    for _,closing in ipairs({true,false}) do
        local f=fixture({})
        f.values.sync.pull_on_open=false
        local done,cancelled
        f.sync.prepare_offline_position=function(_id,_document,ready)
            done=ready
            return function() cancelled=(cancelled or 0)+1 end
        end
        local index=require('weread.lib.position_mapper').single_chapter_index(chapters)
        f.sync.get_offline_position_context=function() return index,chapters[2] end
        f.sync:on_reader_ready()
        f.document.page=53
        if closing then f.sync:on_close_document() else f.sync:on_suspend() end
        local position=f.values.books.book.pending_upload_position
        assert(position and position.chapter_uid==22 and position.chapter_offset>75,'early exit lost the local position')
        eq(cancelled,1,'early exit cancelled exactly its own lookup')
        done()
        f.drain()
        eq(f.values.books.book.last_local_position.chapter_offset,position.chapter_offset,'old result left the saved point intact')
        eq(f.sync.offline_open,nil,'early exit cleared the preparation')
    end
end)

test('a pending offline lookup cannot initialize the next account',function()
    local f=fixture({})
    local done,stopped
    f.sync.prepare_offline_position=function(_id,_document,ready)
        done=ready
        return function() stopped=true end
    end
    f.sync:on_reader_ready()
    assert(f.step())
    f.values.account={user_vid='fixture-account-b'}
    f.sync:on_account_changed()
    eq(stopped,true,'account switch cancelled the lookup')
    done()
    f.drain()
    eq(f.values.books.book.last_local_position,nil,'old lookup wrote progress for the new account')
    eq(f.sync.current_book_id,nil,'old lookup initialized a new reader session')
end)

test('an early page turn replaces the previous pending position on startup or exit',function()
    for _,finish in ipairs({'ready','close','suspend','scroll'}) do
        local f=fixture({},{get_view_mode=function() return finish=='scroll' and 'scroll' or 'page' end})
        f.values.sync.pull_on_open=false
        local book=f.values.books.book
        book.pending_upload_position={book_id='book',chapter_uid=22,chapter_offset=150,percent=25}
        book.pending_upload_account=f.sync:_account_key()
        if finish=='scroll' then
            f.document.pos=25
            f.document.info={doc_height=100}
            f.document.getCurrentPos=function(self) return self.pos end
        end
        f.sync:on_reader_ready()
        if finish=='scroll' then f.document.pos=55 else f.document.page=55 end
        f.sync:on_page_update()
        eq(f.sync.local_position,nil,'the early page turn did not run a synchronous catalog lookup')
        if finish=='close' then f.sync:on_close_document()
        elseif finish=='suspend' then f.sync:on_suspend()
        else f.drain() end
        eq(book.last_local_position and book.last_local_position.percent,55,'the latest page was saved after '..finish)
        eq(book.pending_upload_position.percent,55,'the old pending point no longer masked the latest page after '..finish)
        eq(#f.uploads,0,'the startup checkpoint did not authorize an upload')
        f.drain()
        eq(book.pending_upload_position.percent,55,'the delayed startup did not undo the saved page')
    end
end)

test('opening at a saved page and repaginating preserve an existing pending point',function()
    for _,case in ipairs({'unchanged','reflow','changed_navigation','account_change'}) do
        local f=fixture({})
        f.values.sync.pull_on_open=false
        local book=f.values.books.book
        local previous={book_id='book',chapter_uid=22,chapter_offset=160,percent=26}
        book.pending_upload_position=previous
        book.pending_upload_account=f.sync:_account_key()
        f.sync:on_reader_ready()
        if case=='reflow' then
            f.document.getPageCount=function() return 110 end
            f.document.page=29
        elseif case=='changed_navigation' then
            f.sync:begin_local_navigation()
            f.document.page=55
        elseif case=='account_change' then
            f.values.account={user_vid='fixture-account-b'}
            f.sync:on_account_changed()
            f.document.page=55
        end
        f.sync:on_page_update()
        f.drain()
        eq(book.pending_upload_position,previous,'startup adopted an unrelated position during '..case)
    end
end)

test('an unsupported compact catalog uses the same rows for fallback',function()
    local f=fixture({})
    f.sync.get_offline_position_context=function() return nil,nil,chapters end
    f.sync.get_chapters=function() error('fallback read an already loaded catalog') end
    local point,_,context=f.sync:capture_local(true)
    eq(point and point.chapter_uid,22,'fallback retains full-book mapping')
    eq(context and context.chapters,chapters,'fallback retains the existing full context')
    eq(f.sync.document_context.compact,false,'fallback is available for remote comparisons')
end)

test('ordinary current source capture saves an unchanged local viewport proof',function()
    local source={book_id='book',chapter_uid='22',chapter_offset=150,basis='raw_txt_utf16',upload_verified=false,
        file_id=string.rep('a',64),raw_sha256=string.rep('b',64),book_version=0,render_path='chapter.xhtml'}
    local f=fixture({}, {get_source_position=function() return source end,get_viewport_height=function() return 800 end})
    f.document.getXPointer=function() return '/body/p/text().1' end
    f.document.getCurrentPos=function() return 0 end
    f.document.getDocumentRenderingHash=function() return 12345 end
    f.document.info={doc_height=8000}
    eq(f.sync:current_source_target(),nil,'ordinary fixture unexpectedly held a source jump')
    local point=assert(f.sync:capture_local());local View=require('weread.lib.source_view')
    eq(type(point.source_view),'table','ordinary capture lost its local viewport proof')
    eq(View.matches(point.source_view,f.sync:_viewport(f.document),f.sync:_account_key(),source),true,'ordinary source proof was not bound to the actual view')
    eq(f.sync.verified,false,'local proof granted cloud authority')
    f.document.getDocumentRenderingHash=function() return nil end
    eq(assert(f.sync:capture_local()).source_view,nil,'unknown layout created local restoration authority')
    source=nil
    eq(assert(f.sync:capture_local()).source_view,nil,'stale source created a local viewport proof')
end)

test('source no-chapter marker keeps local intent and overrides an older gateway point',function()
    local source={book_id='book',chapter_uid='22',chapter_offset=150,basis='raw_txt_utf16',upload_verified=false,
        file_id=string.rep('a',64),raw_sha256=string.rep('b',64),book_version=0,render_path='chapter.xhtml'}
    local f=fixture({progress=0,chapterUid=0,chapterOffset=0},{get_source_position=function() return source end})
    f.sync.prepare_upload=function() error('no-chapter position reached upload preparation') end
    f.client.get_progress=function() return {book={progress=25,chapterUid=22,chapterIdx=2,chapterOffset=150,updateTime=999}} end
    f.sync:_mark_verified('book','fixture',assert(f.sync:capture_local()),{});f.sync.dirty=true
    f.sync:checkpoint_local('prior_local')
    f.values.sync.upload_interval_minutes=1
    f.sync:sync_now();f.drain()
    eq(f.sync.verified,false,'no-chapter cloud state retained old automatic authority')
    eq(f.sync.state,'unverified','no-chapter state became an ordinary conflict or network error')
    eq(#f.choices,0,'no-chapter marker offered impossible cloud navigation')
    eq(#f.uploads,0,'no-chapter marker sent a guessed first chapter')
    eq(f.sync.interval.task,nil,'no-chapter marker scheduled automatic upload')
    eq(f.values.books.book.pending_upload_position.source_position.chapter_offset,150,'no-chapter marker erased local intent')
    eq(f.values.books.book.last_sync_error,'progress_no_chapter','no-chapter reason was lost')
    eq(f.notifications[#f.notifications].data.error,'progress_no_chapter','no-chapter status lacked its specific notice')
end)

test('conflicting Web zero-chapter response cannot fall back to an older gateway position',function()
    local source={book_id='book',chapter_uid='22',chapter_offset=150,basis='raw_txt_utf16',upload_verified=false,
        file_id=string.rep('a',64),raw_sha256=string.rep('b',64),book_version=0,render_path='chapter.xhtml'}
    local f=fixture({progress=0,chapterUid=0,chapterOffset=0,summary='',chapterTitle='Conflicting title'},
        {get_source_position=function() return source end})
    f.sync.prepare_upload=function() error('conflicting position reached upload preparation') end
    f.client.get_progress=function() return {book={progress=25,chapterUid=22,chapterIdx=2,chapterOffset=150,updateTime=999}} end
    local remote,reason=f.sync:_fetch_remote('book',chapters)
    eq(remote,nil,'conflicting Web state fell back to the gateway')
    eq(reason,'progress_source_incomplete','conflicting Web state lost its reason')
    f.sync:_mark_verified('book','fixture',assert(f.sync:capture_local()),{});f.sync.dirty=true
    f.sync:checkpoint_local('prior_local')
    f.sync:sync_now();f.drain()
    eq(#f.choices,0,'conflicting cloud state offered a choice');eq(#f.uploads,0,'conflicting cloud state uploaded')
    eq(f.values.books.book.pending_upload_position.source_position.chapter_offset,150,'conflicting cloud state erased local intent')
end)

test('incomplete Web zero-chapter responses cannot fall back to an older gateway position',function()
    for _,remote in ipairs({{progress=1,chapterUid=0,chapterOffset=0},
        {progress=0,chapterUid=0}, {progress=0,chapterUid=0,chapterOffset=0,chapterIdx=1},
        {progress=0,chapterUid=0,chapterOffset=0,summary='Existing text'}}) do
        local f=fixture(remote)
        f.sync.prepare_upload=function() error('incomplete position reached upload preparation') end
        f.client.get_progress=function() return {book={progress=25,chapterUid=22,chapterIdx=2,chapterOffset=150}} end
        local point,reason=f.sync:_fetch_remote('book',chapters)
        eq(point,nil,'incomplete zero-chapter Web state fell back to the gateway')
        eq(reason,'progress_source_incomplete','incomplete zero-chapter state lost its reason')
    end
end)

local function cb_fixture()
    local source={book_id='CB_SyntheticOnly',chapter_uid='22',chapter_offset=150,basis='filtered_xhtml_utf16',upload_verified=false,
        file_id=string.rep('a',64),raw_sha256=string.rep('b',64),book_version=7,render_path='chapter.xhtml'}
    local f=fixture({bookId=source.book_id,progress=25,chapterUid=22,chapterIdx=2,chapterOffset=150},
        {book_id=source.book_id,get_source_position=function() return source end})
    f.source=source;f.remote_reads=0;f.prepares=0
    f.client.get_progress=function() f.remote_reads=f.remote_reads+1;error('unsupported CB fetched cloud position') end
    f.client.get_web_progress=f.client.get_progress
    f.sync.prepare_upload=function() f.prepares=f.prepares+1;error('unsupported CB prepared upload') end
    f.sync.current_book_id=source.book_id;f.sync.dirty=true;f.sync:checkpoint_local('cb_prior_local')
    f.values.sync.upload_interval_minutes=1;return f
end

test('unsupported CB sync preserves local intent, reports its limit and does not start remote work',function()
    local f=cb_fixture();local id=f.source.book_id
    for _i=1,2 do
        eq(f.sync:sync_now(),false,'unsupported sync was accepted');f.drain()
        eq(f.sync.verified,false,'CB point gained unproven cloud authority');eq(f.sync.state,'unverified','CB state became transient error')
        eq(#f.choices,0,'unverified CB units offered a cloud jump');eq(f.remote_reads,0,'CB retry fetched known unsupported units')
        eq(f.prepares,0,'CB retry prepared a doomed upload');eq(f.sync.interval.task,nil,'CB retry scheduled automatic upload')
        eq(f.values.books[id].pending_upload_position.source_position.chapter_offset,150,'CB pending point erased')
        eq(f.notifications[#f.notifications].data.error,'progress_book_sync_unsupported','missing stable limit notice')
    end
    f.source.chapter_offset=151;f.document.page=26;f.sync:on_page_update();f.sync:checkpoint_local('cb_new_local')
    eq(f.values.books[id].last_local_position.source_position.chapter_offset,151,'CB guard broke local reading')
end)

test('automatic CB opening and resume stay local without retry tasks',function()
    local f=cb_fixture();f.sync:on_reader_ready();f.drain()
    eq(f.remote_reads,0,'CB automatic opening fetched unsupported cloud coordinates')
    eq(#f.notifications,0,'automatic opening repeatedly showed notices')
    eq(f.sync.verified,false,'CB opening became verified');eq(f.sync.interval.task,nil,'CB opening armed timer')
    f.sync:on_resume();f.drain();eq(f.remote_reads,0,'CB resume retried unsupported sync')
end)

test('stale CB authority cannot upload on close, qualify a report, or apply an old cloud target',function()
    local f=cb_fixture();local id=f.source.book_id;local point=assert(f.sync:capture_local())
    eq(f.sync:_mark_verified(id,'stale_test',point,{}),false,'CB comparison qualified unsupported coordinates')
    local _,why=f.sync:position_for_report(id);eq(why,'progress_unverified','CB time report gained authority')
    f.sync.verified=true;f.sync.dirty=true
    local _,stale_reason=f.sync:position_for_report(id);eq(stale_reason,'progress_unverified','stale CB flag enabled time reports')
    f.sync:on_close_document()
    eq(f.prepares,0,'closing CB prepared unsupported write');eq(#f.uploads,0,'closing CB sent a legacy report')
    f=cb_fixture()
    local ok,reason=f.sync:_apply_remote({book_id=id,chapter_uid='22',chapter_idx=2,chapter_offset=170,percent=25},
        {book_id=id,book=f.values.books[id],chapters=chapters})
    eq(ok,false,'old CB target was applied');eq(reason,'source_book_sync_unsupported','CB target did not explain its limit')
    eq(#f.jumps,0,'CB guard jumped to guessed source units')
    eq(f.values.books[id].pending_upload_position.source_position.chapter_offset,150,'CB jump erased local point')
end)

test('a closed unsupported book cannot revoke a newer reader or copy its point into the wrong book',function()
    local f=cb_fixture();local id=f.source.book_id;local old=assert(f.sync:capture_local())
    f.sync.detect_book=function() return '900001' end;f.sync.current_book_id='900001';f.sync.verified=true
    local timer=function() end;f.sync.interval.task=timer;f.notifications={}
    eq(f.sync:_upload_snapshot(old,'old_closed_book',true),false,'old CB upload was accepted')
    eq(f.sync.current_book_id,'900001','old CB replaced current book');eq(f.sync.verified,true,'old CB revoked current verification')
    eq(f.sync.interval.task,timer,'old CB halted current timer')
    eq(f.values.books[id].last_local_position.book_id,id,'old book checkpoint got a foreign point')
    f.sync.capture_local=function() return {book_id='900001',percent=40} end
    f.sync:_apply_remote({book_id=id},{book_id=id})
    eq(f.values.books[id].last_local_position.book_id,id,'old jump copied current point into a different book')
    eq(f.sync.current_book_id,'900001','old jump replaced current book')
end)

local function cb_manual_fixture()
    local f=cb_fixture();local id=f.source.book_id
    local remote={bookId=id,progress=25,chapterUid=22,chapterIdx=2,chapterOffset=140,updateTime=123}
    f.client.get_web_progress=function() f.remote_reads=f.remote_reads+1;return {book=remote} end
    f.client.get_progress=function() error('imported sync used gateway') end
    local journal=require('weread.lib.source_dispatch'):new{settings=f.sync.settings,nonce=function() return string.rep('a',32) end}
    f.sync.source_dispatch=journal
    f.sync.prepare_upload=function(intent,done)
        f.prepares=f.prepares+1;f.intent=intent;f.ready=done
    end
    f.sync.upload_position=function(_id,position,seconds,plan)
        eq(seconds,0,'CB sync sent reading time')
        eq(plan.transport,'cb_web_position','CB sender was not selected')
        eq(plan.before_send(),true,'CB dispatch journal was not saved')
        eq(plan.before_send(),true,'CB second write did not retain journal')
        f.uploads[#f.uploads+1]=position
        return true,{acknowledged=true,position_confirmed=true,remote={book_id=id,chapter_uid=position.chapter_uid,
            chapter_idx=position.chapter_idx,chapter_offset=position.chapter_offset,percent=position.percent,raw_percent=position.percent,updated_at=123,
            has_chapter_index=true,has_chapter_offset=true,source='web'}}
    end
    return f,remote
end

test('sync choices describe the original chapters and their order instead of their estimates',function()
    for _,imported in ipairs({false,true}) do
        local f=imported and cb_manual_fixture() or fixture({})
        local id=imported and f.source.book_id or 'book'
        f.sync.prepare_upload=function() error('displaying a choice prepared an upload') end
        local catalog={{chapterUid=11,chapterIdx=1,title='Opening'},
            {chapterUid=22,chapterIdx=2,title='Actual local chapter'},
            {chapterUid=33,chapterIdx=3,title='Cloud chapter'}}
        local position={book_id=id,percent=57,chapter_uid=33,is_full_book=true,
            source_position={book_id=id,chapter_uid='22',chapter_offset=150,
                basis='filtered_xhtml_utf16',upload_verified=false}}
        local remote={book_id=id,percent=57,raw_percent=57,chapter_uid='33',chapter_idx=3,chapter_offset=120,
            has_chapter_offset=true,has_chapter_index=true,updated_at=123,source='web'}
        local context={book_id=id,book=f.values.books[id],chapters=catalog}
        f.sync:_resolve(position,remote,context,{manual=true})
        local choice=assert(f.choices[1])
        eq(choice.local_chapter_title,'Actual local chapter','local chapter title followed the full-book estimate')
        eq(choice.remote_chapter_title,'Cloud chapter','verified cloud chapter title not supplied')
        eq(choice.source_order,'remote_ahead','equal percent hid the source order')
        eq(#f.uploads,0,'showing chapter context caused a write')
        remote.chapter_uid,remote.chapter_idx='22',2
        f.sync:_resolve(position,remote,context,{manual=true})
        choice=assert(f.choices[2])
        eq(choice.local_chapter_title,choice.remote_chapter_title,'same chapter was labelled differently')
        eq(choice.source_order,'local_ahead','same-chapter offsets did not distinguish the newer local position')
        if not imported then
            remote.has_chapter_offset=false
            f.sync:_resolve(position,remote,context,{manual=true})
            choice=assert(f.choices[3])
            eq(choice.source_order,nil,'unavailable original positions supplied a direction')
            eq(choice.remote_chapter_title,'Actual local chapter','a known cloud chapter lost its title')
            remote.chapter_idx=3
            f.sync:_resolve(position,remote,context,{manual=true})
            eq(assert(f.choices[4]).remote_chapter_title,nil,'mismatched cloud chapter displayed a title')
        end
    end
end)

test('imported automatic comparison qualifies only an equal clean source point',function()
    local f,raw=cb_manual_fixture();local id=f.source.book_id
    raw.chapterOffset=f.source.chapter_offset
    f.values.books[id].pending_upload_position=nil
    f.values.books[id].pending_upload_reason=nil
    f.values.books[id].pending_upload_account=nil
    local local_position,_,context=f.sync:capture_local()
    local remote=assert(f.sync:_fetch_remote(id,chapters))
    f.sync:_resolve(local_position,remote,context,{manual=false})
    eq(f.sync.verified,true,'equal imported source did not establish automatic baseline')
    eq(f.sync.interval.task,nil,'clean imported position armed a deadline')
    local eligible=f.sync:position_for_report(id)
    eq(eligible and eligible.cb_guarded_sync,true,'equal imported point lacked guarded time intent')
    eq(eligible and eligible.expected_remote.updated_at,123,'time intent lost its cloud baseline')
    f.sync:_clear_verified('test');raw.chapterOffset=raw.chapterOffset+1
    remote=assert(f.sync:_fetch_remote(id,chapters));f.sync:_resolve(local_position,remote,context,{manual=false})
    eq(f.sync.verified,false,'different imported source gained automatic authority')
    eq(#f.choices,0,'automatic open presented a choice unexpectedly')
    eq(f.prepares,0,'automatic open prepared an upload')
end)

test('imported reconnect asks before using an offline local position',function()
    local f=cb_manual_fixture();local id=f.source.book_id
    f.sync.checkpoint_account=f.sync:_account_key();f.sync:on_network_disconnected()
    eq(f.sync:on_network_connected(),true,'reconnect did not compare imported positions');f.drain()
    eq(f.remote_reads,1,'reconnect did not read the imported cloud position')
    eq(#f.choices,1,'offline imported position did not open a choice')
    eq(f.sync.state,'awaiting_choice','reconnect did not hold for a decision')
    eq(f.sync.verified,false,'reconnect granted authority before a decision')
    eq(f.prepares,0,'reconnect prepared an upload before a decision')
    eq(#f.uploads,0,'reconnect sent a position before a decision')
    eq(f.values.books[id].pending_upload_position.source_position.chapter_offset,150,'reconnect discarded the offline intent')
    eq(f.sync:on_network_connected(),false,'duplicate reconnect replaced the active choice')
    eq(f.remote_reads,1,'duplicate reconnect repeated the read')
    f.choices[1].keep_local()
    eq(f.prepares,1,'explicit local choice did not prepare a guarded send')
    eq(f.intent.cb_guarded_sync,true,'reconnect choice lost imported source guard')
    eq(#f.uploads,0,'reconnect choice bypassed source preparation')
end)

test('reconnection during reader startup waits and compares the current offline page',function()
    for _,case in ipairs({'warm','cold','disconnect','manual_only','already_online'}) do
        local f=cb_manual_fixture();local id=f.source.book_id
        local online=case=='disconnect' or case=='already_online'
        f.sync.is_online=function() return online end
        if case=='manual_only' then f.values.sync.pull_on_open=false end
        local ready
        if case=='cold' then
            f.sync.prepare_offline_position=function(_,_,done)
                ready=done
                return function() error('the reconnect cancelled local catalog preparation') end
            end
        end
        f.sync:on_reader_ready()
        if case=='disconnect' then online=false;f.sync:on_network_disconnected() end
        if case~='already_online' then
            f.document.page=46;f.source.chapter_offset=700;f.sync:on_page_update()
        end
        online=true
        eq(f.sync:on_network_connected(),false,'a connection event compared before local startup: '..case)
        eq(f.sync:on_network_connected(),false,'a repeat connection event compared before local startup: '..case)
        eq(f.remote_reads,0,'reader startup fetched cloud progress too early: '..case)
        if ready then
            assert(f.step())
            eq(f.remote_reads,0,'waiting for the cached catalog still allowed a remote read')
            ready()
        end
        f.drain()
        local comparison_expected=case~='manual_only'
        local choice_expected=comparison_expected and case~='already_online'
        eq(f.remote_reads,comparison_expected and 1 or 0,'wrong number of startup comparisons: '..case)
        eq(#f.choices,choice_expected and 1 or 0,'startup lost the reconnect distinction: '..case)
        if choice_expected then
            local choice=f.choices[1]
            eq(choice and choice.local_position.source_position.chapter_offset,700,'startup compared an older point: '..case)
        end
        if case~='already_online' then
            eq(f.values.books[id].pending_upload_position.source_position.chapter_offset,700,
                'startup did not retain the newest offline point: '..case)
        end
        eq(f.prepares+#f.uploads,0,'startup granted cloud write authority: '..case)
    end
end)

test('a reconnect during original-text recovery waits for the restored page',function()
    for _,starts_online in ipairs({false,true}) do
        local f=cb_manual_fixture()
        local online=starts_online
        f.sync.is_online=function() return online end
        f.sync:on_reader_ready()
        local frame=assert(f.sync:begin_file_resume())
        if starts_online then online=false;f.sync:on_network_disconnected() end
        f.source.chapter_offset=750;f.document.page=45
        online=true
        eq(f.sync:on_network_connected(),false,'connection interrupted original-text recovery')
        eq(f.remote_reads,0,'recovery started an early cloud comparison')
        eq(f.sync:finish_file_resume(frame,true,f.source),true,'recovery did not finish')
        f.drain()
        eq(f.remote_reads,1,'recovery did not resume one comparison')
        eq(#f.choices,1,'recovery lost the reconnect position choice')
        local choice=f.choices[1]
        eq(choice and choice.local_position.source_position.chapter_offset,750,'recovery compared an earlier point')
        eq(f.prepares+#f.uploads,0,'recovery proceeded without the reader’s choice')
    end
end)

test('an early disconnect cancels a manual comparison before local startup',function()
    local online=true
    local f=fixture({}, {is_online=function() return online end})
    local receive
    f.sync.fetch_remote_checked=function(_,_,_,_,_,callback) receive=callback end
    f.sync:on_reader_ready()
    eq(f.sync:sync_now(),true,'the manual read did not start')
    assert(receive)
    online=false
    eq(f.sync:on_network_disconnected(),true,'the early network loss did not cancel the read')
    eq(f.sync.pull_job,nil,'the abandoned lookup was still current')
    online=true
    eq(f.sync:on_network_connected(),false,'the link triggered a second read during startup')
    receive({book_id='book',chapter_uid='22',chapter_idx=2,chapter_offset=100,percent=20})
    eq(#f.choices+#f.uploads+#f.jumps,0,'the abandoned lookup changed the reader after reconnect')
    f.drain()
end)

test('imported offline progress is compared when network returns during sleep',function()
    local f=cb_manual_fixture();local id=f.source.book_id;local online=false
    f.sync.is_online=function() return online end;f.sync.checkpoint_account=f.sync:_account_key()
    f.sync:on_network_disconnected();f.sync:on_suspend();online=true
    eq(f.sync:on_network_connected(),false,'network event while sleeping started a comparison')
    eq(f.remote_reads,0,'sleeping reader accessed the network')
    eq(#f.choices,0,'sleeping reader presented a choice')
    f.sync:on_resume();f.drain()
    eq(f.remote_reads,1,'wake did not compare the restored connection')
    eq(#f.choices,1,'wake did not offer the saved offline position')
    eq(f.sync.state,'awaiting_choice','wake failed to wait for the reader')
    eq(f.prepares,0,'wake prepared a write before the reader chose')
    eq(#f.uploads,0,'wake sent an offline position without a choice')
    eq(f.values.books[id].pending_upload_position.source_position.chapter_offset,150,'wake lost the offline intent')
    eq(f.sync:on_network_connected(),false,'late network event duplicated the wake choice')
    eq(f.remote_reads,1,'late event repeated the wake comparison')
end)

test('network loss during sleep preserves the precise checkpoint',function()
    local f=cb_manual_fixture();local id=f.source.book_id
    f.sync.checkpoint_account=f.sync:_account_key();f.sync:on_suspend(f.source)
    local saved=f.values.books[id];local original=saved.pending_upload_position
    eq(original.source_position.chapter_offset,150,'suspend did not capture the exact position')
    f.sync.get_source_position=function() return nil end
    f.sync:on_network_disconnected()
    eq(saved.pending_upload_position.source_position and saved.pending_upload_position.source_position.chapter_offset,150,
        'sleeping network event replaced the exact pending position')
    eq(saved.last_local_position.source_position and saved.last_local_position.source_position.chapter_offset,150,
        'sleeping network event replaced the exact local position')
    eq(f.sync.state,'offline','sleeping disconnect did not record network loss')
    eq(f.remote_reads,0,'sleeping disconnect fetched cloud state')
    eq(#f.uploads,0,'sleeping disconnect sent a position')
end)

test('repeated sleep notification preserves the original checkpoint',function()
    local f=cb_manual_fixture();local id=f.source.book_id
    f.sync.checkpoint_account=f.sync:_account_key();f.sync:on_suspend(f.source)
    f.sync.get_source_position=function() return nil end
    f.sync:on_suspend()
    local saved=f.values.books[id]
    eq(saved.pending_upload_position.source_position and saved.pending_upload_position.source_position.chapter_offset,150,
        'repeated sleep replaced the exact pending position')
    eq(saved.last_local_position.source_position and saved.last_local_position.source_position.chapter_offset,150,
        'repeated sleep replaced the exact local position')
    eq(f.remote_reads,0,'repeated sleep fetched cloud state')
    eq(#f.uploads,0,'repeated sleep sent a position')
end)

test('imported reconnect retains its decision gate after an offline retry',function()
    local f=cb_manual_fixture();local online=false
    f.sync.is_online=function() return online end;f.sync.checkpoint_account=f.sync:_account_key()
    f.sync:on_network_disconnected()
    eq(f.sync:on_network_connected(),false,'offline notification unexpectedly started a request')
    eq(f.remote_reads,0,'offline notification accessed the network')
    online=true;f.drain()
    eq(f.remote_reads,1,'bounded retry did not compare after network recovery')
    eq(#f.choices,1,'retry lost the reconnect choice')
    eq(f.prepares,0,'retry prepared an upload without a choice')
    eq(#f.uploads,0,'retry sent an offline position without a choice')
end)

test('wake cannot compare an imported reader under a changed account',function()
    local f=cb_manual_fixture();local id=f.source.book_id
    f.sync.checkpoint_account=f.sync:_account_key();f.sync:on_network_disconnected();f.sync:on_suspend()
    f.values.account={user_vid='changed-account'};f.sync:on_resume();f.drain()
    eq(f.remote_reads,0,'wake queried cloud under another account')
    eq(#f.choices,0,'wake offered another account the old decision')
    eq(f.prepares,0,'wake prepared another account upload')
    eq(f.values.books[id].pending_upload_position.source_position.chapter_offset,150,'account change lost the previous intent')
end)

test('offline imported wake retries with its choice gate intact',function()
    local f=cb_manual_fixture();local online=false
    f.sync.is_online=function() return online end;f.sync.checkpoint_account=f.sync:_account_key()
    f.sync:on_network_disconnected();f.sync:on_suspend();f.sync:on_resume()
    eq(f.remote_reads,0,'offline wake read remote progress')
    online=true;f.drain()
    eq(f.remote_reads,1,'wake retry did not read remote progress')
    eq(#f.choices,1,'wake retry did not offer the saved local position')
    eq(f.prepares,0,'wake retry prepared an upload before a decision')
    eq(#f.uploads,0,'wake retry sent an upload before a decision')
end)

test('imported wake preserves an unconfirmed write and a held source target',function()
    for _,kind in ipairs({'unknown_reason','unknown_journal','held_target','pending_jump'}) do
        local f=cb_manual_fixture();local id=f.source.book_id;local online=false
        f.sync.is_online=function() return online end;f.sync.checkpoint_account=f.sync:_account_key()
        f.sync:on_network_disconnected();f.sync:on_suspend()
        if kind=='unknown_reason' then f.values.books[id].pending_upload_reason='upload_readback_unconfirmed'
        elseif kind=='unknown_journal' then f.sync.source_dispatch.pending=function() return true end
        elseif kind=='held_target' then f.sync.current_source_target=function() return {upload_verified=false} end
        else f.sync.pending_jump={synthetic=true} end
        online=true;f.sync:on_resume();f.drain()
        eq(#f.choices,0,'wake exposed a protected state: '..kind)
        eq(f.prepares,0,'wake prepared a protected state: '..kind)
        eq(#f.uploads,0,'wake sent a protected state: '..kind)
        eq(f.sync.verified,false,'wake verified a protected state: '..kind)
        if kind=='held_target' or kind=='pending_jump' then eq(f.remote_reads,0,'wake replaced a protected target') end
        eq(f.values.books[id].pending_upload_position.source_position.chapter_offset,150,'wake lost protected intent: '..kind)
    end
end)

test('online imported wake is not mistaken for an offline reconnect',function()
    local f=cb_manual_fixture();f.sync.checkpoint_account=f.sync:_account_key()
    f.sync:on_suspend();f.sync:on_resume();f.drain()
    eq(#f.choices,0,'normal online wake unexpectedly offered a reconnect choice')
    eq(f.prepares,0,'normal online wake prepared an upload')
    eq(#f.uploads,0,'normal online wake sent an upload')
end)

test('explicit account-change event during sleep invalidates wake comparison',function()
    local f=cb_manual_fixture();local id=f.source.book_id
    f.sync.checkpoint_account=f.sync:_account_key();f.sync:on_network_disconnected();f.sync:on_suspend()
    f.values.account={user_vid='changed-account'};f.sync:on_account_changed();f.sync:on_resume();f.drain()
    eq(f.remote_reads,0,'account-change event still allowed a wake comparison')
    eq(#f.choices,0,'account-change event exposed the old decision')
    eq(f.prepares,0,'account-change event prepared an old upload')
    eq(f.values.books[id].pending_upload_position.source_position.chapter_offset,150,'account-change event lost the old intent')
end)

test('imported reconnect choice expires on a second disconnect',function()
    local f=cb_manual_fixture();local id=f.source.book_id
    local chapter_generation=f.sync.chapter_navigation_generation
    f.sync.checkpoint_account=f.sync:_account_key();f.sync:on_network_disconnected()
    eq(f.sync.chapter_navigation_generation,chapter_generation,'disconnect invalidated saved chapter navigation')
    eq(f.sync:on_network_connected(),true,'first reconnect did not compare');f.drain()
    eq(f.sync.chapter_navigation_generation,chapter_generation+1,'fresh cloud comparison did not supersede the old chapter action')
    eq(#f.choices,1,'first reconnect did not offer a choice')
    local old=f.choices[1];f.sync:on_network_disconnected();old.keep_local();old.use_remote()
    eq(f.prepares,0,'stale imported choice prepared an upload')
    eq(#f.uploads,0,'stale imported choice wrote a position')
    eq(f.values.books[id].pending_upload_position.source_position.chapter_offset,150,'stale choice discarded offline position')
    eq(f.sync:on_network_connected(),true,'second reconnect did not start a fresh comparison');f.drain()
    eq(#f.choices,2,'second reconnect did not offer a fresh choice')
end)

test('imported reconnect never offers an unknown or foreign pending write',function()
    for _,kind in ipairs({'missing','foreign','unknown_reason','unknown_journal','manual_only'}) do
        local f=cb_manual_fixture();local id=f.source.book_id
        f.sync.checkpoint_account=f.sync:_account_key();f.sync:on_network_disconnected()
        local book=f.values.books[id]
        if kind=='missing' then book.pending_upload_position=nil
        elseif kind=='foreign' then book.pending_upload_account='another-account'
        elseif kind=='unknown_reason' then book.pending_upload_reason='upload_readback_unconfirmed'
        elseif kind=='unknown_journal' then f.sync.source_dispatch.pending=function() return true end
        else f.values.sync.pull_on_open=false end
        local started=f.sync:on_network_connected();f.drain()
        eq(started,kind~='manual_only','wrong reconnect start for '..kind)
        eq(#f.choices,0,'reconnect exposed a protected state: '..kind)
        eq(f.prepares,0,'reconnect prepared a protected state: '..kind)
        eq(#f.uploads,0,'reconnect sent a protected state: '..kind)
        eq(f.sync.verified,false,'reconnect verified a protected state: '..kind)
    end
end)

test('imported reconnect does not claim a pending point without an account',function()
    local f=cb_manual_fixture();local local_position,_,context=f.sync:capture_local()
    local remote=assert(f.sync:_fetch_remote(f.source.book_id,chapters))
    f.values.account={};f.values.books[f.source.book_id].pending_upload_account=nil
    f.sync:_resolve(local_position,remote,context,{manual=false,reconnect=true})
    eq(#f.choices,0,'anonymous account matched unowned pending state')
    eq(f.prepares,0,'anonymous account prepared a pending upload')
    eq(f.sync.verified,false,'anonymous account obtained a cloud baseline')
end)

test('imported ordinary automatic opening does not reuse reconnect choice',function()
    local f=cb_manual_fixture();local local_position,_,context=f.sync:capture_local()
    local remote=assert(f.sync:_fetch_remote(f.source.book_id,chapters))
    f.sync:_resolve(local_position,remote,context,{manual=false})
    eq(#f.choices,0,'ordinary open was treated as a reconnect')
    eq(f.sync.verified,false,'ordinary open verified a conflicting position')
    eq(f.prepares,0,'ordinary open prepared an upload')
end)

test('manual CB sync requires explicit choice, guarded preparation and durable dispatch',function()
    local f=cb_manual_fixture();local id=f.source.book_id
    eq(f.sync:sync_now(),true,'manual imported sync did not read cloud');f.drain()
    eq(f.remote_reads,1,'imported sync did not use one Web progress read')
    eq(#f.choices,1,'different imported positions did not ask the reader')
    eq(f.prepares,0,'comparison prepared upload before choice')
    eq(f.sync.verified,false,'comparison enabled automatic reports')
    f.choices[1].keep_local()
    eq(f.prepares,1,'explicit local choice did not prepare upload')
    eq(f.intent.cb_guarded_sync,true,'CB guarded intent missing')
    eq(f.intent.expected_remote.chapter_offset,140,'chosen cloud point not pinned')
    local pos={book_id=id,chapter_uid='22',chapter_idx=2,chapter_offset=150,percent=f.intent.percent,summary='synthetic source'}
    f.ready({position=pos,source_position=f.source,basis='filtered_xhtml_utf16',transport='cb_web_position',is_current=function() return true end})
    eq(#f.uploads,1,'manual imported position did not reach sender')
    eq(f.values.books[id].pending_upload_position,nil,'confirmed position did not clear own pending state')
    eq(f.sync.source_dispatch:pending(id),false,'confirmed journal did not retire')
    eq(f.sync.verified,true,'confirmed imported position did not establish a baseline')
    local eligible=f.sync:position_for_report(id)
    eq(eligible and eligible.cb_guarded_sync,true,'confirmed imported position lacked guarded time intent')
    eq(f.sync.interval.task,nil,'manual imported send armed automatic upload')
    eq(f.notifications[#f.notifications].code,'upload_success','success notice missing')
end)

test('CB upload confirmation preserves a newer page reached during the send',function()
    local f=cb_manual_fixture();local id=f.source.book_id;local send=f.sync.upload_position
    f.sync.upload_position=function(...)
        local accepted,outcome=send(...)
        f.source.chapter_offset=151;f.document.page=26;f.sync:on_page_update()
        return accepted,outcome
    end
    eq(f.sync:sync_now(),true);f.drain();f.choices[1].keep_local()
    local pos={book_id=id,chapter_uid='22',chapter_idx=2,chapter_offset=150,percent=f.intent.percent,summary='synthetic source'}
    local sent_source={};for key,value in pairs(f.source) do sent_source[key]=value end
    f.ready({position=pos,source_position=sent_source,basis='filtered_xhtml_utf16',transport='cb_web_position',is_current=function() return true end})
    eq(f.sync.verified,true,'confirmed old point lost its baseline')
    eq(f.sync.dirty,true,'newer page was marked synchronized')
    eq(f.values.books[id].last_local_position.source_position.chapter_offset,151,'confirmation overwrote newer local resume point')
    local pending=f.values.books[id].pending_upload_position
    eq(pending and pending.source_position and pending.source_position.chapter_offset,151,'confirmation saved newer pending source position')
    eq(f.values.books[id].pending_upload_account,f.sync:_account_key(),'newer pending source belongs to the current account')
    eq(f.sync.source_local_anchor.chapter_offset,150,'confirmation changed the uploaded source anchor')
end)

test('CB confirmation retains a newer native page at the same cloud coordinate',function()
    local f=cb_manual_fixture();local id=f.source.book_id;local send=f.sync.upload_position
    f.document.page=2500;f.document.getPageCount=function() return 10000 end
    f.document.getXPointer=function(self) return '/body/p.'..self.page end
    f.document.getCurrentPos=function(self) return self.page-1 end
    f.document.getDocumentRenderingHash=function() return 12345 end
    f.document.info={doc_height=10000};f.sync.get_viewport_height=function() return 800 end
    f.sync.upload_position=function(...)
        local accepted,outcome=send(...)
        f.document.page=2501;f.sync:on_page_update()
        return accepted,outcome
    end
    eq(f.sync:sync_now(),true);f.drain();f.choices[1].keep_local()
    local pos={book_id=id,chapter_uid='22',chapter_idx=2,chapter_offset=150,percent=f.intent.percent,summary='synthetic source'}
    local sent_source={};for key,value in pairs(f.source) do sent_source[key]=value end
    f.ready({position=pos,source_position=sent_source,basis='filtered_xhtml_utf16',transport='cb_web_position',is_current=function() return true end})
    local saved=f.values.books[id]
    eq(saved.last_local_position.fraction,0.2501,'newer native location was not saved')
    eq(saved.pending_upload_position and saved.pending_upload_position.fraction,0.2501,'newer native location is not pending')
    eq(saved.last_local_position.source_view.view.xpointer,'/body/p.2501','newer source-bound viewport was not saved')
    eq(f.sync.local_position.fraction,0.2501,'verification restored the old native location')
    eq(f.sync.dirty,true,'newer native location was treated as synchronized')
    eq(f.sync.source_local_anchor.chapter_offset,150,'confirmed source anchor changed')
end)

test('manual CB TXT sync journals its raw source and retains guarded time eligibility',function()
    local f=cb_manual_fixture();local id=f.source.book_id;f.source.basis='raw_txt_utf16'
    f.sync:sync_now();f.drain();eq(#f.choices,1);f.choices[1].keep_local()
    eq(f.intent.cb_guarded_sync,true);eq(f.intent.expected_remote.chapter_offset,140)
    local pos={book_id=id,chapter_uid='22',chapter_idx=2,chapter_offset=150,percent=f.intent.percent,summary='raw\r\ntext'}
    f.ready({position=pos,source_position=f.source,basis='raw_txt_utf16',transport='cb_web_position',is_current=function() return true end})
    eq(#f.uploads,1);eq(f.sync.verified,true);eq(f.sync.source_dispatch:pending(id),false)
    local eligible=f.sync:position_for_report(id)
    eq(eligible and eligible.cb_guarded_sync,true,'confirmed TXT point lacked guarded time intent')
    eq(eligible and eligible.expected_remote.chapter_offset,150,'TXT time intent lost the verified cloud position')
    f.values.books[id].pending_upload_account=f.sync:_account_key()
    f.values.books[id].pending_upload_reason='upload_readback_unconfirmed'
    eq(f.sync:position_for_report(id),nil,'uncertain TXT upload enabled time reporting')
    f.values.books[id].pending_upload_reason=nil;f.sync.checkpoint_account='different'
    eq(f.sync:position_for_report(id),nil,'different account enabled TXT time reporting')
end)

test('CB reading time requires the same account, exact baseline and no uncertain write',function()
    local f=cb_manual_fixture();local id=f.source.book_id
    eq(f.sync:sync_now(),true);f.drain();f.choices[1].keep_local()
    local pos={book_id=id,chapter_uid='22',chapter_idx=2,chapter_offset=150,percent=f.intent.percent,summary='synthetic source'}
    f.ready({position=pos,source_position=f.source,basis='filtered_xhtml_utf16',transport='cb_web_position',is_current=function() return true end})
    local eligible=f.sync:position_for_report(id)
    eq(eligible.cb_guarded_sync,true);eq(eligible.expected_remote.chapter_offset,150)
    eligible.expected_remote.chapter_offset=999
    eq(f.sync.remote_position.chapter_offset,150,'time intent mutated baseline')
    local saved=f.values.books[id];saved.pending_upload_account=f.sync:_account_key();saved.pending_upload_reason='upload_readback_unconfirmed'
    eq(f.sync:position_for_report(id),nil,'uncertain CB write enabled time')
    saved.pending_upload_reason=nil;local account=f.sync.checkpoint_account;f.sync.checkpoint_account='different'
    eq(f.sync:position_for_report(id),nil,'other account enabled time')
    f.sync.checkpoint_account=account;f.sync.remote_position.updated_at=nil
    eq(f.sync:position_for_report(id),nil,'incomplete CB baseline enabled time')
end)

test('confirmed CB time clears only the matching local position',function()
    for _,moved in ipairs({false,true}) do
        local f=cb_manual_fixture();local id=f.source.book_id
        eq(f.sync:sync_now(),true);f.drain();f.choices[1].keep_local()
        local pos={book_id=id,chapter_uid='22',chapter_idx=2,chapter_offset=150,percent=f.intent.percent,summary='synthetic source'}
        f.ready({position=pos,source_position=f.source,basis='filtered_xhtml_utf16',transport='cb_web_position',is_current=function() return true end})
        f.source.chapter_offset=151;f.document.page=26;f.sync:on_page_update();f.sync:checkpoint_local('new_page')
        local remote={book_id=id,source='web',chapter_uid='22',chapter_idx=2,chapter_offset=151,
            percent=26,raw_percent=26,updated_at=124,has_chapter_index=true,has_chapter_offset=true}
        if moved then f.source.chapter_offset=152;f.document.page=27;f.sync:on_page_update();f.sync:checkpoint_local('newer_page') end
        eq(f.sync:accept_report_confirmation(remote),true,'CB time confirmation rejected')
        eq(f.sync.dirty,moved,'CB time confirmation misclassified newer movement')
        eq(f.values.books[id].pending_upload_position~=nil,moved,'CB time confirmation erased newer pending position')
    end
end)

test('CB close freezes the verified baseline and completes after the reader closes',function()
    local f=cb_manual_fixture();local id=f.source.book_id
    eq(f.sync:sync_now(),true);f.drain();f.choices[1].keep_local()
    local first={book_id=id,chapter_uid='22',chapter_idx=2,chapter_offset=150,percent=f.intent.percent,summary='synthetic source'}
    f.ready({position=first,source_position=f.source,basis='filtered_xhtml_utf16',transport='cb_web_position',is_current=function() return true end})
    eq(f.sync.verified,true,'CB baseline not verified')
    f.source.chapter_offset=151;f.document.page=26;f.sync:on_page_update()
    local token,closed_ready={},nil
    f.sync.freeze_close=function(intent)
        eq(intent.cb_guarded_sync,true,'close lost guarded intent')
        eq(intent.expected_remote.chapter_offset,150,'close did not pin verified cloud baseline')
        return token
    end
    f.sync.prepare_closed=function(receipt,_position,callback)
        eq(receipt,token,'close lost its frozen token');closed_ready=callback
    end
    local frozen,position=f.sync:prepare_close(f.source)
    eq(frozen,token,'verified CB close did not freeze')
    f.sync:on_close_document(f.source,frozen,position)
    eq(f.sync.verified,false,'closed reader remained verified')
    local wire={book_id=id,chapter_uid='22',chapter_idx=2,chapter_offset=151,percent=position.percent,summary='synthetic source'}
    closed_ready({position=wire,source_position=f.source,basis='filtered_xhtml_utf16',transport='cb_web_position',
        detached=true,is_current=function() return true end})
    eq(#f.uploads,2,'detached CB close did not send exactly once')
    eq(f.values.books[id].pending_upload_position,nil,'confirmed CB close retained pending point')
    eq(f.sync.source_dispatch:pending(id),false,'confirmed CB close retained journal')
end)

test('CB close does not freeze an uncertain or unverified baseline',function()
    local f=cb_manual_fixture();local id=f.source.book_id
    local frozen=0;f.sync.freeze_close=function() frozen=frozen+1;return {} end
    f.sync.prepare_closed=function() error('unexpected close preparation') end
    f.sync.verified=true;f.sync.remote_position={};f.sync.dirty=true
    eq(f.sync:prepare_close(f.source),nil,'malformed cloud baseline froze')
    f.sync.remote_position={book_id=id,source='web',chapter_uid='22',chapter_idx=2,chapter_offset=140,
        raw_percent=25,updated_at=123,has_chapter_index=true,has_chapter_offset=true}
    f.values.books[id].pending_upload_account=f.sync:_account_key()
    f.values.books[id].pending_upload_reason='upload_readback_unconfirmed'
    eq(f.sync:prepare_close(f.source),nil,'unconfirmed write froze again')
    eq(frozen,0,'unsafe CB close reached source freezing')
end)

test('CB progress comparison uses captured Web access instead of the numeric-only API',function()
    local f=cb_manual_fixture();local id=f.source.book_id
    f.values.account.user_vid='900000';f.values.cookies={wr_vid='900000',wr_skey='synthetic-session'}
    local scope={vid='900000',epoch=1}
    f.sync.settings.get_auth_scope=function() return scope end
    f.sync.settings.auth_scope_matches=function(_self,value) return value==scope end
    f.sync.recovery={}
    local calls=0
    f.client.get_progress_snapshot=function() error('numeric-only snapshot used for CB') end
    f.client.get_shelf_display_progress=function(_self,book,access,flags)
        calls=calls+1;eq(book,id);eq(access.kind,'web');eq(flags.fresh,true)
        return {book={bookId=id,progress=25,chapterUid=22,chapterIdx=2,chapterOffset=140,updateTime=123}}
    end
    local remote,reason=f.sync:_fetch_remote(id,chapters,function() return true end)
    eq(reason,nil);eq(calls,1);eq(remote.source,'web');eq(remote.chapter_offset,140);eq(remote.updated_at,123)
end)

test('uncertain CB send keeps its dispatch journal and cannot retry automatically',function()
    local f=cb_manual_fixture();local id=f.source.book_id
    f.sync.upload_position=function(_id,_position,_seconds,plan)
        eq(plan.before_send(),true,'uncertain CB dispatch was not recorded')
        f.uploads[#f.uploads+1]=true
        return false,{acknowledged=false,position_confirmed=false,enter_attempted=true,report_attempted=false,
            error='upload_write_unconfirmed',error_kind='unconfirmed'}
    end
    eq(f.sync:sync_now(),true);f.drain();f.choices[1].keep_local()
    local pos={book_id=id,chapter_uid='22',chapter_idx=2,chapter_offset=150,percent=f.intent.percent,summary='synthetic source'}
    f.ready({position=pos,source_position=f.source,basis='filtered_xhtml_utf16',transport='cb_web_position',is_current=function() return true end})
    eq(#f.uploads,1);eq(f.sync.source_dispatch:pending(id),true,'uncertain CB send lost its journal')
    eq(f.values.books[id].pending_upload_reason,'upload_readback_unconfirmed','uncertain CB reason was lost')
    eq(f.sync.verified,false);eq(f.sync.interval.task,nil,'uncertain CB send armed automatic retry')
    f.sync:on_resume();f.drain();eq(#f.uploads,1,'resume retried uncertain CB send')
end)

test('CB choice cannot upload after page change or run automatically',function()
    local f=cb_manual_fixture()
    eq(f.sync:sync_now(),true);f.drain();eq(#f.choices,1)
    f.source.chapter_offset=151;f.choices[1].keep_local()
    eq(f.prepares,0,'stale local selection prepared upload')
    eq(#f.uploads,0,'stale local selection wrote progress')
    eq(f.sync:position_for_report(f.source.book_id),nil,'manual CB sync granted time-report authority')
    eq(f.sync:_upload_snapshot(assert(f.sync:capture_local()),'interval',false),false,'automatic CB upload was enabled')
end)

test('CB cloud choice uses source navigation without granting write authority',function()
    local f=cb_manual_fixture();local invoked=0
    f.sync.apply_source_remote=function(remote,options)
        invoked=invoked+1;eq(remote.chapter_offset,140);eq(options.cb_explicit_sync,true);return true
    end
    eq(f.sync:sync_now(),true);f.drain();f.choices[1].use_remote()
    eq(invoked,1,'explicit cloud choice did not use native source navigation')
    eq(f.prepares,0,'cloud choice prepared local write')
    eq(f.sync.verified,false,'cloud choice granted reporting authority')
end)

local function cb_first_fixture(mode)
    local f=cb_manual_fixture();local id=f.source.book_id
    f.client.get_web_progress=function()
        f.remote_reads=f.remote_reads+1
        return {book={bookId=id,progress=0,chapterUid=0,chapterIdx=0,chapterOffset=0,summary='',updateTime=1}}
    end
    f.sync.upload_position=function(_id,position,seconds,plan)
        eq(seconds,0,'CB first sync sent reading time')
        eq(plan.transport,'cb_web_initial','CB first sender was not selected')
        eq(plan.before_send(),true,'CB first dispatch was not saved')
        f.uploads[#f.uploads+1]=position
        if mode=='unknown' then
            return false,{acknowledged=false,position_confirmed=false,enter_attempted=true,report_attempted=false,error_kind='unconfirmed'}
        end
        if mode=='delayed' then
            f.delayed_position=position
            return false,{acknowledged=true,position_confirmed=false,enter_attempted=true,report_attempted=false,
                error_kind='confirmation_pending',confirmation={}}
        end
        return true,{acknowledged=true,position_confirmed=true,enter_attempted=true,report_attempted=false,
            remote={book_id=id,chapter_uid=position.chapter_uid,chapter_idx=position.chapter_idx,
                chapter_offset=position.chapter_offset,percent=position.percent,raw_percent=position.percent,updated_at=2,
                has_chapter_index=true,has_chapter_offset=true,source='web'}}
    end
    f.sync.confirm_position=function()
        local position=f.delayed_position
        return true,{acknowledged=true,position_confirmed=true,enter_attempted=true,report_attempted=false,
            remote={book_id=id,chapter_uid=position.chapter_uid,chapter_idx=position.chapter_idx,
                chapter_offset=position.chapter_offset,percent=position.percent,raw_percent=position.percent,updated_at=2,
                has_chapter_index=true,has_chapter_offset=true,source='web'}}
    end
    function f:ready_first()
        local position={book_id=id,chapter_uid='22',chapter_idx=2,chapter_offset=self.source.chapter_offset,
            percent=self.intent.percent,summary='synthetic source'}
        self.ready({position=position,source_position=self.source,basis=self.source.basis,transport='cb_web_initial',
            initial_remote=self.intent.expected_remote.no_chapter,is_current=function() return true end})
    end
    return f
end

test('CB first sync requires explicit choice and confirms before granting automatic access',function()
    local f=cb_first_fixture();local id=f.source.book_id
    f.sync:_pull({manual=false});f.drain()
    eq(#f.choices,0,'automatic open offered first sync');eq(f.sync.verified,false,'automatic open gained authority')
    f.sync:sync_now();f.drain();local choice=assert(f.choices[1])
    eq(choice.initialize_cloud,true,'CB first sync choice missing');eq(choice.use_remote,nil,'zero chapter offered navigation')
    eq(f.prepares,0,'first sync prepared before user choice');choice.initialize()
    eq(f.intent.initialize_cloud,true,'CB first intent missing');eq(f.intent.cb_guarded_sync,true,'CB guard missing')
    eq(f.intent.expected_remote.no_chapter.kind,'cb_no_chapter','CB no-chapter observation lost')
    eq(f.sync.verified,false,'first preparation granted authority');f:ready_first()
    eq(#f.uploads,1,'first CB request missing')
    eq(f.sync.source_dispatch:pending(id),false,'confirmed CB first request retained journal')
    eq(f.values.books[id].pending_upload_position,nil,'confirmed CB first request retained local intent')
    eq(f.sync.verified,true,'confirmed CB first point did not grant authority')
    eq(f.notifications[#f.notifications].code,'upload_success','CB first success not shown')
end)

test('CB TXT first sync requires explicit choice and preserves unknown dispatch',function()
    local f=cb_first_fixture();local id=f.source.book_id;f.source.basis='raw_txt_utf16'
    f.sync:_pull({manual=false});f.drain();eq(#f.choices,0,'automatic TXT first write offered')
    f.sync:sync_now();f.drain();eq(f.choices[1].initialize_cloud,true,'TXT first choice missing')
    f.choices[1].initialize();eq(f.intent.cb_guarded_sync,true);f:ready_first()
    eq(#f.uploads,1);eq(f.sync.verified,true);eq(f.sync.source_dispatch:pending(id),false)
    f=cb_first_fixture('unknown');id=f.source.book_id;f.source.basis='raw_txt_utf16'
    f.sync:sync_now();f.drain();f.choices[1].initialize();f:ready_first()
    eq(#f.uploads,1);eq(f.sync.verified,false);eq(f.sync.source_dispatch:pending(id),true)
    local choices=#f.choices;f.sync:sync_now();f.drain()
    eq(#f.choices,choices,'uncertain TXT first write offered another request');eq(#f.uploads,1)
end)

test('CB first sync accepts delayed dual readback without sending again',function()
    local f=cb_first_fixture('delayed');local id=f.source.book_id
    f.sync:sync_now();f.drain();f.choices[1].initialize();f:ready_first()
    eq(#f.uploads,1,'first request missing');eq(f.sync.source_dispatch:pending(id),true,'pending confirmation lost its journal')
    f.drain()
    eq(#f.uploads,1,'delayed confirmation resent first request')
    eq(f.sync.source_dispatch:pending(id),false,'delayed confirmed request retained journal')
    eq(f.sync.verified,true,'delayed confirmed request remained unverified')
end)

test('CB first sync cancellation, unknown receipt and local save failure do not replay',function()
    local f=cb_first_fixture();f.sync:sync_now();f.drain();f.choices[1].keep_local()
    eq(f.prepares,0,'cancel prepared first upload');eq(#f.uploads,0,'cancel sent first upload')
    f=cb_first_fixture('unknown');local id=f.source.book_id
    f.sync:sync_now();f.drain();f.choices[1].initialize();f:ready_first()
    eq(f.sync.source_dispatch:pending(id),true,'unknown first send lost its journal')
    eq(f.sync.verified,false,'unknown first send granted authority')
    local count=#f.uploads;f.sync:prepare_close();f.drain();eq(#f.uploads,count,'unknown first send replayed on close')
    local choices=#f.choices;f.sync:sync_now();f.drain()
    eq(#f.choices,choices,'unknown first send offered another first write')
    eq(f.notifications[#f.notifications].code,'upload_unconfirmed','unknown first send did not explain the pending result')
    eq(#f.uploads,count,'manual check replayed unknown first request')
    f=cb_first_fixture();id=f.source.book_id
    f.sync:sync_now();f.drain();f.choices[1].initialize()
    local original=f.sync._persist
    f.sync._persist=function(self,book,patch)
        if patch.last_uploaded_position then error('synthetic storage failure') end
        return original(self,book,patch)
    end
    eq(pcall(function() f:ready_first() end),true,'CB local save failure escaped the UI')
    eq(f.sync.source_dispatch:pending(id),true,'local save failure lost first dispatch journal')
    eq(f.sync.verified,false,'local save failure granted authority')
    eq(f.notifications[#f.notifications].code,'upload_initial_save_failed','local save failure notice missing')
    f=cb_first_fixture();id=f.source.book_id
    f.sync:sync_now();f.drain();f.choices[1].initialize()
    original=f.sync._persist
    f.sync._persist=function(self,book,patch)
        if patch.verified_source=='cb_upload_confirmed' then error('synthetic verified save failure') end
        return original(self,book,patch)
    end
    eq(pcall(function() f:ready_first() end),true,'CB verified save failure escaped the UI')
    eq(f.sync.source_dispatch:pending(id),true,'verified save failure lost first dispatch journal')
    eq(f.sync.verified,false,'verified save failure granted authority')
end)

local function first_fixture()
    local source={book_id='41',chapter_uid='22',chapter_offset=150,basis='raw_txt_utf16',upload_verified=false,
        file_id=string.rep('a',64),raw_sha256=string.rep('b',64),book_version=0,render_path='chapter.xhtml'}
    local f=fixture({bookId='41',progress=0,chapterUid=0,chapterOffset=0},
        {book_id='41',get_source_position=function() return source end})
    f.source=source;f.document.getXPointer=function() return 'synthetic-xpointer' end
    f.sync.prepare_upload=function(intent,cb)
        f.intent=intent;f.prepared=cb
    end
    f.sync.current_book_id='41';f.values.sync.upload_interval_minutes=1
    function f:plan()
        self.prepared({basis='raw_txt_utf16',transport='native_position',position={book_id='41',chapter_uid='22',chapter_idx=2,
            chapter_offset=150,percent=self.intent.percent,summary='synthetic raw summary'},source_position=self.source,
            is_current=function() return true end,release=function() end,
            dispatch=function(cb) self.complete=cb;return true end})
    end
    function f:confirmed()
        self.complete(true,true,{accepted=true,position_confirmed=true,acknowledged=true,report_attempted=true,
            remote={book_id='41',chapter_uid='22',chapter_idx=2,chapter_offset=150,percent=self.intent.percent,
                raw_percent=self.intent.percent,has_chapter_index=true,has_chapter_offset=true,source='native'}})
    end
    return f
end

test('first sync requires a manual choice, cancels locally and never offers UID0 navigation',function()
    local f=first_fixture();f.sync:_pull({manual=false});f.drain()
    eq(#f.choices,0,'opening offered automatic first write');eq(f.sync.verified,false,'opening granted authority')
    f.sync:sync_now();f.drain();local c=assert(f.choices[1])
    eq(c.initialize_cloud,true,'missing explicit first-sync choice');eq(c.use_remote,nil,'UID0 navigation offered')
    eq(f.intent,nil,'preparation before user choice');c.keep_local()
    eq(f.sync.state,'unverified','cancel verified absent chapter');eq(f.sync.interval.task,nil,'cancel scheduled timer')
    f.sync:prepare_close();eq(f.intent,nil,'close initialized position')
end)

test('first-sync authority is granted only after ACK readback and local save',function()
    local f=first_fixture();f.sync:sync_now();f.drain();f.choices[1].initialize()
    eq(f.intent.initialize_cloud,true,'explicit intent was lost');eq(f.intent.expected_remote.no_chapter.kind,'no_chapter','baseline was invented')
    eq(f.sync.verified,false,'preflight granted authority');f:plan();eq(f.sync.verified,false,'dispatch granted authority')
    f:confirmed();eq(f.sync.verified,true,'confirmed first point did not grant authority')
    eq(f.sync.verified_reason,'first_sync_confirmed','confirmation provenance lost')
    eq(f.values.books['41'].pending_upload_position,nil,'confirmed intent remained pending')
    eq(f.values.books['41'].last_remote_position.chapter_uid,'22','real chapter was not retained')
    eq(f.values.books['41'].last_remote_position.summary,nil,'summary leaked to checkpoint')
end)

test('first sync explains unsupported prior reading time and preserves the local position',function()
    local f=first_fixture();f.sync:sync_now();f.drain();f.choices[1].initialize()
    f.prepared(nil,'source_initial_time_unverified')
    eq(f.notifications[#f.notifications].code,'upload_failed','missing first-sync failure notice')
    eq(f.notifications[#f.notifications].data.error,'source_initial_time_unverified','specific restriction was lost')
    eq(f.sync.verified,false,'unsupported state granted sync authority')
    eq(f.sync.interval.task,nil,'unsupported state armed automatic sync')
    eq(#f.uploads,0,'unsupported state used the Web sender')
    eq(f.values.books['41'].pending_upload_position.source_position.chapter_offset,150,'local position was lost')
end)

test('first-sync unknown result stays unverified and is not resent on close',function()
    local f=first_fixture();f.sync:sync_now();f.drain();f.choices[1].initialize();f:plan()
    f.complete(true,false,{acknowledged=false,report_attempted=true,error_kind='unconfirmed',error='upload_readback_unconfirmed'})
    eq(f.sync.verified,false,'lost receipt became success');eq(f.sync.interval.task,nil,'unknown initial request armed timer')
    eq(f.values.books['41'].pending_upload_reason,'upload_readback_unconfirmed','unknown intent was lost')
    f.intent=nil;f.sync:prepare_close();eq(f.intent,nil,'unknown initial request retried on close')
end)

test('first sync cannot fall back to a Web plan or grant authority from a read-only match',function()
    local f=first_fixture();f.sync:sync_now();f.drain();f.choices[1].initialize()
    f.prepared({basis='raw_txt_utf16',transport='web',position=f.intent,is_current=function() return true end,release=function() end})
    eq(#f.uploads,0,'initial position used a Web sender');eq(f.sync.verified,false,'wrong transport granted authority')
    f=first_fixture();f.sync:sync_now();f.drain();f.choices[1].initialize();f:plan()
    f.complete(true,true,{acknowledged=false,position_confirmed=true,read_only_confirmation=true,report_attempted=false})
    eq(f.sync.verified,false,'read-only match initialized authority')
end)

test('first-sync choice is revoked by movement, document replacement or account change',function()
    for _i,kind in ipairs({'source','page','document','account'}) do
        local f=first_fixture();f.sync:sync_now();f.drain()
        if kind=='source' then f.source.chapter_offset=151
        elseif kind=='page' then f.document.getXPointer=function() return 'changed' end
        elseif kind=='document' then local d=f.document;f.sync.get_document=function() return {file=d.file} end
        else f.values.account.user_vid='other-owner' end
        f.choices[1].initialize();eq(f.intent,nil,'stale '..kind..' dispatched')
        eq(f.sync.verified,false,'stale '..kind..' granted authority')
    end
end)

test('later dismisses first-sync and imported progress choices without preparing a write',function()
    for _,make in ipairs({first_fixture,cb_first_fixture,cb_manual_fixture}) do
        local f=make();f.sync:sync_now();f.drain()
        local choice=assert(f.choices[1]);choice.dismiss()
        if choice.initialize then choice.initialize() else choice.use_remote() end
        choice.keep_local()
        eq(f.sync.state,'unverified','dismissed choice left confirmation active')
        eq(f.intent,nil,'dismissed choice began preparing a write')
        eq(#f.uploads+#f.jumps,0,'dismissal wrote or moved the reading position')
    end
end)

test('confirmed first-sync local-save failure keeps authority closed and callback fails for durable journal recovery',function()
    local f=first_fixture();f.sync:sync_now();f.drain();f.choices[1].initialize();f:plan()
    f.sync._persist=function() error('synthetic storage failure',0) end
    eq(pcall(function() f:confirmed() end),false,'sender would retire receipt before local save')
    eq(f.sync.verified,false,'failed local save enabled automatic first sync');eq(f.sync.state,'error','save failure hidden')
    eq(f.sync.interval.task,nil,'save failure armed timer')
end)

test('later local movement remains pending after a confirmed initial snapshot',function()
    local f=first_fixture();f.sync:sync_now();f.drain();f.choices[1].initialize();f:plan()
    f.source.chapter_offset=151;f.document.page=26;f.sync:checkpoint_local('newer_local');f:confirmed()
    eq(f.sync.verified,true,'confirmed baseline lost');eq(f.sync.dirty,true,'later movement was cleared')
    eq(f.values.books['41'].pending_upload_position.source_position.chapter_offset,151,'newer intent overwritten')
end)

test('first-sync confirmation saves a page reached without a checkpoint',function()
    local f=first_fixture();f.sync:sync_now();f.drain();f.choices[1].initialize();f:plan()
    f.source.chapter_offset=151;f.document.page=26;f.sync:on_page_update();f:confirmed()
    local saved=f.values.books['41']
    eq(saved.last_local_position.source_position.chapter_offset,151,'newer source point did not survive')
    eq(saved.pending_upload_position and saved.pending_upload_position.source_position.chapter_offset,151,'newer source point is not pending')
    eq(saved.pending_upload_account,f.sync:_account_key(),'newer source point lost account ownership')
    eq(f.sync.verified,true,'confirmed baseline was lost')
    eq(f.sync.dirty,true,'newer source point was marked synchronized')
end)

test('source comparison binds a missing index to the explicit catalog value',function()
    local source={book_id='book',chapter_uid='22',chapter_offset=150,basis='raw_txt_utf16',upload_verified=false,
        file_id=string.rep('a',64),raw_sha256=string.rep('b',64),book_version=0,render_path='chapter.xhtml'}
    for _i,bad in ipairs({false,true}) do
        local raw={progress=25.4,chapterUid=22,chapterOffset=150}
        if bad then raw.chapterIdx=0 end
        local f=fixture(raw,{get_source_position=function() return source end})
        f.sync.prepare_upload=function() error('read-only comparison prepared an upload') end
        f.sync:_mark_verified('book','fixture',assert(f.sync:capture_local()),{});f.sync.dirty=true
        f.sync:checkpoint_local('prior_local');f.sync:sync_now();f.drain()
        eq(#f.uploads,0,'catalog binding sent a position')
        eq(#f.choices,0,'catalog binding offered an invalid or already-matching choice')
        eq(f.sync.verified,not bad,'present zero index was silently replaced or absent index was rejected')
        if not bad then
            eq(f.values.books.book.last_remote_position.chapter_idx,2,'array ordinal replaced explicit chapter index')
            eq(f.values.books.book.last_remote_position.chapter_index_source,'catalog','derived index lost provenance')
            eq(f.values.books.book.last_remote_position.raw_percent,25.4,'source comparison changed server percentage units')
            eq(f.values.books.book.last_remote_position.summary,nil,'temporary summary entered local checkpoint')
            eq(f.values.books.book.pending_upload_position,nil,'matching original position retained obsolete intent')
        else
            eq(f.values.books.book.pending_upload_position.source_position.chapter_offset,150,'incomplete response lost local intent')
            eq(f.notifications[#f.notifications].data.error,'progress_source_incomplete','conflicting explicit index lacked a specific notice')
        end
    end
end)

test("malformed cloud rechecks revoke old authority without losing local intent", function()
    for _i, bad in ipairs({
        { bookId = "other", data = { progress = 25 } },
        { bookId = "book", book_id = "other", progress = 25 },
        { progress = 140 },
        { progress = 25, chapterOffset = "bad" },
        { errCode = -1, progress = 25 },
        { data = { { progress = 25 }, { progress = 26 } } },
    }) do
        local f = fixture({ progress = 25, chapterUid = 22, chapterIdx = 2, chapterOffset = 150 })
        f.sync:on_reader_ready(); f.drain()
        -- Use the real state machine to establish a prior accepted decision.
        if #f.choices > 0 then f.choices[#f.choices].keep_local() end
        eq(f.sync.verified, true, "initial comparison verified")
        f.document.page = 30; f.sync:on_page_update(); f.sync:checkpoint_local("test_flush")
        local pending = f.values.books.book.pending_upload_position
        local before = #f.uploads
        f.client.get_progress, f.client.get_web_progress = function() return bad end, function() return bad end
        assert(f.sync:sync_now()); f.drain()
        eq(f.sync.state, "error", "bad response is an error")
        eq(f.sync.verified, false, "old authority revoked")
        eq(f.values.books.book.pending_upload_position, pending, "local intent retained")
        eq(f.document.page, 30, "bad data did not navigate")
        eq(#f.uploads, before, "bad data did not upload")
        local position, reason = f.sync:position_for_report("book")
        eq(position, nil, "time reporter cannot reuse old verification")
        eq(reason, "progress_unverified", "reporter waits for a valid comparison")
    end
end)

test("new comparisons cancel queued writes and busy retries for the same book", function()
    for _i, busy in ipairs({ false, true }) do
        local callbacks, attempts = {}, 0
        local f = fixture({}, { run_online = function(_kind, callback)
            callbacks[#callbacks + 1] = callback; return true
        end })
        f.sync.upload_position = function()
            attempts = attempts + 1; return false, { error_kind = "busy" }
        end
        local position = assert(f.sync:capture_local())
        f.sync:_upload_snapshot(position, "manual_sync", true)
        if busy then callbacks[1]() end
        local pending = f.values.books.book.pending_upload_position
        assert(f.sync:sync_now())
        if busy then f.drain() else callbacks[1]() end
        callbacks[2]()
        eq(attempts, busy and 1 or 0, "replaced write never dispatches again")
        eq(f.sync.uploading, false, "old writer ownership released")
        eq(f.values.books.book.last_uploaded_position, nil, "no old acknowledgement")
        eq(f.values.books.book.pending_upload_position, pending, "queued local intent retained")
    end
end)

test("a unique valid source remains usable when the other source is malformed", function()
    for _i, bad_source in ipairs({ "web", "gateway" }) do
        local good = { progress = 25, chapterUid = 22, chapterIdx = 2, chapterOffset = 150 }
        local f = fixture(good)
        local bad = function() return { bookId = "other", data = good } end
        if bad_source == "web" then f.client.get_web_progress = bad else f.client.get_progress = bad end
        f.sync:on_reader_ready(); f.drain()
        eq(f.sync.verified, true, "valid source can verify the comparison")
        eq(f.sync.remote_position.source, bad_source == "web" and "gateway" or "web", "malformed source was ignored")
        eq(#f.choices, 0, "valid matching response needs no conflict choice")
        eq(#f.uploads, 0, "source fallback remains read-only")
    end
end)

test("page turns reuse word counts and document changes rebuild them", function()
    local word_reads = 0
    local function chapter(uid, words)
        return setmetatable({ chapterUid = uid }, { __index = function(_, key)
            if key == "wordCount" then
                word_reads = word_reads + 1
                return words
            end
        end })
    end
    local catalog = {}
    for index = 1, 5000 do catalog[index] = chapter(index, 10) end
    local f = fixture(nil, { get_chapters = function() return catalog end })
    f.values.sync.pull_on_open = false
    f.sync:on_reader_ready()
    f.drain()
    eq(word_reads, 5000, "opening builds one word-count catalog")
    for page = 26, 80 do
        f.document.page = page
        f.sync:on_page_update()
    end
    eq(word_reads, 5000, "page turns do not reread chapter word counts")
    eq(f.sync.local_position.chapter_uid, 4001, "page turn chapter")
    eq(f.sync.local_position.chapter_offset, 0, "page turn offset")

    catalog = { chapter(44, 200), chapter(55, 800) }
    f.document.page = 50
    f.sync.detect_book = function() return "other" end
    local position = assert(f.sync:capture_local())
    eq(word_reads, 5002, "changed book rebuilds catalog even at the same path")
    eq(position.book_id, "other", "fresh book detection is preserved")
    eq(position.chapter_uid, 55, "new book chapter")
    eq(position.chapter_offset, 300, "new book offset")

    f.document.file = "/cache/other/chapter.epub"
    f.sync.get_file_context = function() return 1, catalog[1], false end
    position = assert(f.sync:capture_local())
    eq(word_reads, 5004, "changed file rebuilds catalog")
    eq(position.chapter_uid, 44, "single chapter file")
    eq(position.chapter_offset, 100, "single chapter offset")
    eq(position.percent, 10, "single chapter overall progress")
    f.sync:on_close_document()
    eq(f.sync.document_context, nil, "close releases the document catalog")
    f.sync:on_reader_ready()
    f.drain()
    eq(word_reads, 5006, "reopen rebuilds catalog")
end)

test("matching open progress verifies the reporting gate", function()
    local f = fixture({
        bookId = "book",
        progress = 25,
        chapterUid = 22,
        chapterIdx = 2,
        chapterOffset = 150,
        updateTime = 10,
    })
    f.sync:on_reader_ready()
    f.drain()
    eq(f.sync:status().verified, true, "session verified")
    eq(#f.choices, 0, "no conflict dialog")
    local position, reason, applies = f.sync:position_for_report("book")
    eq(applies, true, "provider applies")
    eq(reason, nil, "no gate reason")
    eq(position.chapter_uid, 22, "live chapter")
    eq(position.chapter_offset, 150, "live offset")
end)

test("nearby progress within two percent is treated as aligned", function()
    local f = fixture({
        bookId = "book",
        progress = 26.9,
        chapterUid = 22,
        chapterIdx = 2,
        chapterOffset = 169,
        updateTime = 10,
    })
    f.sync:on_reader_ready()
    f.drain()
    eq(f.sync:status().verified, true, "nearby position verifies")
    eq(#f.choices, 0, "nearby position does not prompt")
end)

test("unresolved conflict blocks reports and local choice uploads", function()
    local f = fixture({
        bookId = "book",
        progress = 50,
        chapterUid = 33,
        chapterIdx = 3,
        chapterOffset = 100,
        updateTime = 10,
    })
    f.sync:on_reader_ready()
    f.drain()
    eq(#f.choices, 1, "conflict dialog requested")
    local position, reason, applies = f.sync:position_for_report("book")
    eq(position, nil, "position withheld")
    eq(reason, "progress_unverified", "gate reason")
    eq(applies, true, "provider applies")
    f.choices[1].keep_local()
    eq(f.sync:status().verified, true, "local choice verifies")
    eq(#f.uploads, 1, "local choice uploads immediately")
    eq(f.uploads[1].chapter_offset, 150, "uploaded immutable position")
end)

test("page change uploads once on close", function()
    local f = fixture({
        bookId = "book",
        progress = 25,
        chapterUid = 22,
        chapterIdx = 2,
        chapterOffset = 150,
        updateTime = 10,
    })
    f.sync:on_reader_ready()
    f.drain()
    f.document.page = 50
    f.sync:on_page_update()
    eq(f.sync:status().dirty, true, "page change marks dirty")
    f.sync:on_close_document()
    eq(#f.uploads, 1, "close uploads once")
    eq(f.uploads[1].percent, 50, "close uploads current percent")
    eq(f.uploads[1].chapter_uid, 33, "close uploads current chapter")
    eq(f.values.books.book.pending_upload_position, nil,
        "successful upload clears pending snapshot")
end)

test("remote choice jumps and verifies before reporting", function()
    local f = fixture({
        bookId = "book",
        progress = 50,
        chapterUid = 33,
        chapterIdx = 3,
        chapterOffset = 100,
        updateTime = 10,
    })
    f.sync:on_reader_ready()
    f.drain()
    f.choices[1].use_remote()
    f.drain()
    eq(#f.jumps, 1, "one jump")
    eq(f.jumps[1], 0.5, "jump fraction")
    eq(f.sync:status().verified, true, "remote choice verifies")
    local position = f.sync:position_for_report("book")
    eq(position.percent, 50, "report sees jumped position")
end)

test("busy read report is retried with the immutable snapshot", function()
    local f = fixture({
        bookId = "book",
        progress = 50,
        chapterUid = 33,
        chapterIdx = 3,
        chapterOffset = 100,
        updateTime = 10,
    })
    local attempts = 0
    local uploaded
    f.sync.upload_position = function(_book_id, position)
        attempts = attempts + 1
        if attempts == 1 then
            return false, { error = "busy", error_kind = "busy" }
        end
        uploaded = position
        return true, { accepted = true, position_confirmed = true, acknowledged = true }
    end
    f.sync:on_reader_ready()
    f.drain()
    f.choices[1].keep_local()
    -- Mutating the live page must not change the already captured retry.
    f.document.page = 75
    f.drain()
    eq(attempts, 2, "busy upload retried")
    eq(uploaded.percent, 25, "retry uses immutable position")
    eq((f.values.books.book.pending_upload_position or {}).percent, 75,
        "retry success preserves the newer pending page")
    eq((f.values.books.book.last_local_position or {}).percent, 75,
        "retry success preserves the newer local page")
end)

test("suspend parks movement locally without starting network work", function()
    local f = fixture({
        bookId = "book",
        progress = 25,
        chapterUid = 22,
        chapterIdx = 2,
        chapterOffset = 150,
        updateTime = 10,
    })
    f.sync:on_reader_ready()
    f.drain()
    f.document.page = 40
    f.sync:on_suspend()
    eq(#f.uploads, 0, "suspend does not start network work")
    eq(f.values.books.book.pending_upload_position.percent, 40, "suspend saves current page")
    eq(f.values.books.book.pending_upload_account, f.sync:_account_key(), "suspend binds pending location to account")
end)

test("single chapter cloud choice waits for target chapter then jumps", function()
    local f = fixture({
        bookId = "book",
        progress = 25,
        chapterUid = 22,
        chapterIdx = 2,
        chapterOffset = 150,
        updateTime = 10,
    })
    local current_chapter = chapters[1]
    local requested_chapter
    f.sync.get_file_context = function()
        return 1, current_chapter, false
    end
    f.sync.open_chapter = function(_book, chapter)
        requested_chapter = chapter
        return true
    end
    f.document.page = 50
    f.sync:on_reader_ready()
    f.drain()
    eq(#f.choices, 1, "chapter conflict requested")
    f.choices[1].use_remote()
    eq(requested_chapter.chapterUid, 22, "target chapter requested")
    eq(f.sync:status().verified, false, "reporting remains gated")
    eq(f.sync:status().state, "switching_chapter", "waiting for open")

    -- Simulate the downloader opening the requested single-chapter EPUB.
    current_chapter = chapters[2]
    f.sync:on_reader_ready()
    f.drain()
    eq(f.sync:status().verified, true, "target chapter verifies")
    eq(f.jumps[#f.jumps], 0.5, "target chapter offset applied")
end)

test("cancelling target chapter download clears the pending jump", function()
    local f = fixture({
        bookId = "book",
        progress = 25,
        chapterUid = 22,
        chapterIdx = 2,
        chapterOffset = 150,
        updateTime = 10,
    })
    f.sync.get_file_context = function()
        return 1, chapters[1], false
    end
    f.sync.open_chapter = function() return true end
    f.document.page = 50
    f.sync:on_reader_ready()
    f.drain()
    f.choices[1].use_remote()
    eq(f.sync:cancel_pending_jump("cancelled"), true, "pending cancelled")
    eq(f.sync:status().state, "unverified", "returns to safe state")
    eq(f.sync:status().verified, false, "reporting stays gated")
end)

test("automatic hooks stay disabled when flags are absent", function()
    local f = fixture({
        bookId = "book",
        progress = 75,
        chapterUid = 33,
        chapterIdx = 3,
        chapterOffset = 300,
        updateTime = 10,
    })
    f.values.sync = {}
    f.sync:on_reader_ready()
    f.drain()
    eq(f.sync:status().state, "unverified", "open does not pull by default")
    eq(#f.choices, 0, "open does not prompt by default")

    f.sync.verified = true
    f.sync.dirty = true
    f.sync:on_close_document()
    eq(#f.uploads, 0, "close does not upload by default")
end)

test("manual sync refreshes a missing catalog inside the online task", function()
    local available_chapters, complete
    local refresh_count = 0
    local online_count = 0
    local f = fixture({
        bookId = "book",
        progress = 25,
        chapterUid = 22,
        chapterIdx = 2,
        chapterOffset = 150,
        updateTime = 10,
    }, {
        get_chapters = function() return available_chapters end,
        refresh_catalog = function(book_id, current, done)
            eq(book_id, "book", "refresh receives current book")
            refresh_count = refresh_count + 1
            complete=function()
                if current() then available_chapters=chapters end
                done(true)
            end
            return function() end
        end,
        run_online = function(_kind, callback)
            online_count = online_count + 1
            callback()
            return true
        end,
    })
    eq(f.sync:sync_now(), true, "manual sync starts")
    eq(refresh_count, 1, "catalog refreshed once")
    eq(online_count, 1, "catalog and progress share one online task")
    eq(f.sync:status().pulling, true, "sync returned while the catalog was in flight")
    eq(f.sync:sync_now(), false, "duplicate sync started a second catalog request")
    assert(complete)()
    eq(f.sync:status().verified, true, "refreshed catalog completes sync")
    eq(#f.notifications, 1, "aligned manual sync notifies once")
    eq(f.notifications[1].code, "already_synced", "sync result notified")
end)

test("automatic open never refreshes a missing catalog", function()
    local refresh_count = 0
    local f = fixture({}, {
        get_chapters = function() return nil end,
        refresh_catalog = function(_id,_current,done)
            refresh_count = refresh_count + 1
            done(true)
        end,
    })
    f.sync:on_reader_ready()
    f.drain()
    eq(refresh_count, 0, "automatic path stays offline")
    eq(f.sync:status().state, "unsafe", "missing catalog degrades safely")
end)

test("offline manual catalog refresh reports offline instead of raw reason", function()
    local refresh_count = 0
    local f = fixture({}, {
        get_chapters = function() return nil end,
        refresh_catalog = function(_id,_current,done)
            refresh_count = refresh_count + 1
            done(true)
        end,
        is_online = function() return false end,
    })
    eq(f.sync:sync_now(), false, "offline sync does not start")
    eq(refresh_count, 0, "offline path does not refresh")
    eq(#f.notifications, 1, "offline failure notifies once")
    eq(f.notifications[1].code, "offline", "offline message is explicit")
end)

test("offline automatic pull schedules a delayed retry", function()
    local f = fixture({}, {
        is_online = function() return false end,
    })
    f.sync:on_reader_ready()
    -- Wi-Fi is usually still settling when the open delay expires.
    f.step()
    eq(f.sync:status().state, "offline", "automatic pull records offline")
    eq(#f.queue, 1, "offline automatic pull queues one retry")
    eq(f.queue[1].delay, PULL_RETRY_DELAY_SECONDS, "retry waits for the link")
    eq(#f.notifications, 0, "automatic retry stays silent")
end)

test("automatic pull retries stop at the attempt limit", function()
    local f = fixture({}, {
        is_online = function() return false end,
    })
    f.sync:on_reader_ready()
    f.step()
    eq(#f.queue, 1, "first retry queued")
    f.step()
    eq(#f.queue, 1, "second retry queued")
    f.step()
    eq(#f.queue, 1, "third retry queued")
    f.step()
    eq(#f.queue, 0, "retries stop at the limit")
    eq(f.sync:status().verified, false, "exhausted retries stay gated")
end)

test("offline manual sync never schedules a retry", function()
    local f = fixture({}, {
        is_online = function() return false end,
    })
    eq(f.sync:sync_now(), false, "offline manual sync does not start")
    eq(#f.queue, 0, "manual path leaves the queue empty")
    eq(#f.notifications, 1, "manual offline notifies once")
    eq(f.notifications[1].code, "offline", "offline message is explicit")
end)

test("retries queued for a closed book never pull again", function()
    local online_checks = 0
    local f = fixture({}, {
        is_online = function()
            online_checks = online_checks + 1
            return false
        end,
    })
    f.sync:on_reader_ready()
    f.step()
    eq(#f.queue, 1, "retry queued for the open book")
    f.sync:on_close_document()
    local checks_at_close=online_checks
    f.step()
    eq(online_checks, checks_at_close, "stale retry never reaches the offline check")
    eq(#f.queue, 0, "stale retry does not queue another attempt")
end)

test("a queued retry verifies once the link comes back", function()
    local online = false
    local f = fixture({
        bookId = "book",
        progress = 25,
        chapterUid = 22,
        chapterIdx = 2,
        chapterOffset = 150,
        updateTime = 10,
    }, {
        is_online = function() return online end,
    })
    f.sync:on_reader_ready()
    f.step()
    eq(f.sync:status().verified, false, "offline open leaves the gate closed")
    online = true
    f.drain()
    eq(f.sync:status().verified, true, "retry verifies the reporting gate")
    eq(#f.choices, 0, "no conflict dialog")
    eq(#f.notifications, 0, "automatic retry stays silent")
    local position, reason = f.sync:position_for_report("book")
    eq(reason, nil, "no gate reason")
    eq(position.chapter_uid, 22, "live chapter")
end)

test("automatic pull retries when the online task cannot start", function()
    local run_options
    local f = fixture({}, {
        is_online = function() return true end,
        run_online = function(_kind, _callback, options)
            run_options = options
            return false
        end,
    })
    f.sync:on_reader_ready()
    f.step()
    eq(f.sync:status().state, "offline", "failed online task records offline")
    eq(#f.queue, 1, "failed automatic online task queues one retry")
    eq(f.queue[1].delay, PULL_RETRY_DELAY_SECONDS, "retry remains delayed")
    eq(run_options.silent_offline, true, "automatic preflight stays silent")
    eq(#f.notifications, 0, "automatic start failure does not notify")
end)

test("queued automatic retry does not duplicate a manual conflict", function()
    local online = false
    local f = fixture({
        bookId = "book",
        progress = 80,
        chapterUid = 33,
        chapterIdx = 3,
        chapterOffset = 500,
        updateTime = 10,
    }, {
        is_online = function() return online end,
    })
    f.sync:on_reader_ready()
    f.step()
    online = true
    f.sync:sync_now()
    eq(#f.choices, 1, "manual sync opens one conflict")
    f.step()
    eq(#f.choices, 1, "stale automatic retry does not reopen conflict")
    eq(#f.queue, 0, "stale retry chain ends")
end)

test("a fresh automatic pull replaces an older retry chain", function()
    local now = 0
    local f = fixture({}, {
        is_online = function() return false end,
        now = function() return now end,
    })
    f.sync:on_reader_ready()
    f.step()
    eq(#f.queue, 1, "open queues the first retry chain")
    f.sync:on_suspend()
    now = 5 * 60
    f.sync:on_resume()
    eq(#f.queue, 2, "resume queues its replacement chain")
    f.step()
    eq(#f.queue, 1, "stale chain does not schedule another retry")
    f.step()
    eq(#f.queue, 1, "replacement chain remains active")
end)

test("closed session discards queued pulls before network work", function()
    local callbacks, requests = {}, 0
    local f = fixture({}, { run_online = function(_kind, callback)
        callbacks[#callbacks + 1] = callback
        return true
    end })
    f.client.get_progress = function() requests = requests + 1 return {} end
    f.client.get_web_progress = f.client.get_progress
    f.sync:on_reader_ready()
    f.drain()
    f.sync:on_close_document()
    callbacks[1]()
    eq(requests, 0, "closed pull never sends a request")
    eq(f.sync.pulling, false, "close releases pull ownership")
end)

test("old pull cannot clear a replacement session's pull", function()
    local callbacks = {}
    local f = fixture({}, { run_online = function(_kind, callback)
        callbacks[#callbacks + 1] = callback
        return true
    end })
    f.sync:on_reader_ready()
    f.drain()
    f.sync:on_reader_ready()
    f.drain()
    eq(#callbacks, 2, "reopen starts a fresh pull")
    callbacks[1]()
    eq(f.sync.pulling, true, "stale completion preserves new pull ownership")
    if callbacks[2] then callbacks[2]() end
    eq(f.sync.pulling, false, "current pull completes")
end)

test("account switch cancels queued uploads and busy retries", function()
    for _, busy in ipairs({ false, true }) do
        local callbacks, attempts = {}, 0
        local f = fixture({}, { run_online = function(_kind, callback)
            callbacks[#callbacks + 1] = callback
            return true
        end })
        f.sync.upload_position = function()
            attempts = attempts + 1
            return not busy, { error_kind = "busy" }
        end
        local position = assert(f.sync:capture_local())
        f.sync:_upload_snapshot(position, "manual_sync", true)
        if busy then callbacks[1]() end
        f.values.account.user_vid = "fixture-account-b"
        if busy then f.drain() else callbacks[1]() end
        eq(attempts, busy and 1 or 0, "stale account never dispatches another upload")
        eq(f.sync.uploading, false, "stale account releases upload ownership")
        eq(#f.notifications, 0, "stale account shows no completion notification")
        eq(f.values.books.book.last_uploaded_position, nil, "stale account receives no acknowledgement")
    end
end)

test("old remote-jump refresh cannot persist another book's location", function()
    local f = fixture({ bookId = "book", progress = 50, chapterUid = 33, chapterOffset = 100 })
    f.sync:on_reader_ready()
    f.drain()
    f.choices[1].use_remote()
    local before = f.values.books.book.last_local_position
    f.sync.detect_book = function() return "other" end
    f.document.file = "/cache/other.epub"
    f.drain()
    eq(f.values.books.book.last_local_position, before, "late jump refresh leaves old book untouched")
end)

test("upload acknowledgement preserves newer movement and pending snapshot", function()
    local callbacks = {}
    local f = fixture({}, { run_online = function(_kind, callback)
        callbacks[#callbacks + 1] = callback
        return true
    end })
    f.sync.verified = true
    local first = assert(f.sync:capture_local())
    f.sync:_upload_snapshot(first, "manual_sync", true)
    f.document.page = 75
    local latest = assert(f.sync:capture_local())
    f.sync.local_position = latest
    f.sync.dirty = true
    f.sync:_upload_snapshot(latest, "document_close", false)
    callbacks[1]()
    eq((f.values.books.book.pending_upload_position or {}).percent, 75, "acknowledgement retains newer pending location")
    eq((f.values.books.book.last_local_position or {}).percent, 75, "acknowledgement does not rewind local state")
    eq(f.sync.dirty, true, "movement after dispatch remains dirty")
end)

test("upload acknowledgement durably checkpoints movement during the request", function()
    local callbacks = {}
    local f = fixture({}, { run_online = function(_kind, callback)
        callbacks[#callbacks + 1] = callback
        return true
    end })
    f.sync.verified, f.sync.current_book_id = true, "book"
    local first = assert(f.sync:capture_local())
    f.sync.local_position = first
    f.sync:_upload_snapshot(first, "manual_sync", true)
    f.document.page = 75
    f.sync:on_page_update()
    local original_persist, acknowledged = f.sync._persist
    f.sync._persist = function(self, id, patch)
        if patch.last_uploaded_position then
            acknowledged = patch
        end
        return original_persist(self, id, patch)
    end
    callbacks[1]()
    local saved = f.values.books.book
    eq((saved.last_local_position or {}).percent, 75, "new local page survives acknowledgement")
    eq((saved.pending_upload_position or {}).percent, 75, "new local page remains pending")
    eq(saved.pending_upload_account, f.sync:_account_key(), "pending page belongs to the current account")
    eq(acknowledged.pending_upload_position.percent, 75, "acknowledgement and new pending page are committed together")
    eq(f.sync.dirty, true, "new local page remains dirty")
end)

test("upload acknowledgement keeps a newer page with the same rounded cloud coordinate", function()
    local callbacks = {}
    local f = fixture({}, { run_online = function(_kind, callback)
        callbacks[#callbacks + 1] = callback
        return true
    end })
    f.document.page = 2500
    f.document.getPageCount = function() return 10000 end
    f.sync.verified, f.sync.current_book_id = true, "book"
    local first = assert(f.sync:capture_local())
    f.sync.local_position = first
    f.sync:_upload_snapshot(first, "manual_sync", true)
    f.document.page = 2501
    f.sync:on_page_update()
    local newer = assert(f.sync:capture_local())
    eq(require('weread.lib.progress_readback').same_wire_position(first,newer),true,'fixture cloud coordinates differ')
    callbacks[1]()
    local saved = f.values.books.book
    eq(saved.last_local_position.fraction, 0.2501, "new page local fraction was not saved")
    eq(saved.pending_upload_position and saved.pending_upload_position.fraction, 0.2501, "new page was not kept pending")
    eq(f.sync.local_position.fraction, 0.2501, "new in-memory page was replaced")
    eq(f.sync.dirty, true, "new page was treated as synchronized")
end)

test("reflow that keeps the original text visible does not invent movement", function()
    local callbacks = {}
    local f = fixture({}, { run_online = function(_kind, callback)
        callbacks[#callbacks + 1] = callback
        return true
    end })
    f.document.page, f.document.pages = 25, 100
    f.document.getPageCount = function(self) return self.pages end
    f.document.getXPointer = function() return 'same-visible-text' end
    f.document.isXPointerInCurrentPage = function() return true end
    f.sync.verified, f.sync.current_book_id = true, "book"
    local first = assert(f.sync:capture_local())
    f.sync.local_position = first
    f.sync:_upload_snapshot(first, "manual_sync", true)
    f.document.page, f.document.pages = 50, 200
    f.sync:on_page_update()
    callbacks[1]()
    eq(f.values.books.book.pending_upload_position,nil,'reflow invented a pending upload')
    eq(f.sync.dirty,false,'reflow marked the unchanged text dirty')
end)

test("reflow with the original text no longer visible keeps the new page pending", function()
    local callbacks = {}
    local f = fixture({}, { run_online = function(_kind, callback)
        callbacks[#callbacks + 1] = callback
        return true
    end })
    f.document.page, f.document.pages = 25, 100
    f.document.getPageCount = function(self) return self.pages end
    f.document.getXPointer = function(self) return self.page == 25 and 'old-text' or 'different-text' end
    f.document.isXPointerInCurrentPage = function() return false end
    f.sync.verified, f.sync.current_book_id = true, "book"
    local first = assert(f.sync:capture_local())
    f.sync.local_position = first
    f.sync:_upload_snapshot(first, "manual_sync", true)
    f.document.page, f.document.pages = 50, 200
    f.sync:on_page_update()
    callbacks[1]()
    eq(f.values.books.book.pending_upload_position~=nil,true,'movement during reflow was dropped')
    eq(f.sync.dirty,true,'movement during reflow was marked synchronized')
end)

test("upload acknowledgement does not replace another pending intent", function()
    local callbacks = {}
    local f = fixture({}, { run_online = function(_kind, callback)
        callbacks[#callbacks + 1] = callback
        return true
    end })
    f.sync.verified, f.sync.current_book_id = true, "book"
    local first = assert(f.sync:capture_local())
    f.sync.local_position = first
    f.sync:_upload_snapshot(first, "manual_sync", true)
    local saved = f.values.books.book
    saved.pending_upload_position = { book_id = "book", percent = 80 }
    saved.pending_upload_account = "another-account"
    saved.pending_upload_reason = "upload_readback_unconfirmed"
    f.document.page = 75
    f.sync:on_page_update()
    callbacks[1]()
    eq(saved.pending_upload_position.percent, 80, "another pending page is retained")
    eq(saved.pending_upload_account, "another-account", "another pending owner is retained")
    eq(saved.pending_upload_reason, "upload_readback_unconfirmed", "uncertainty remains visible")
    eq(saved.last_local_position.percent, 75, "current local page is still saved")
end)

test("close upload survives document teardown without changing the next session", function()
    local callbacks = {}
    local f = fixture({}, { run_online = function(_kind, callback)
        callbacks[#callbacks + 1] = callback
        return true
    end })
    f.sync.verified, f.sync.dirty = true, true
    f.sync:on_close_document()
    f.sync.detect_book = function() return "other" end
    f.document.file = "/cache/other.epub"
    f.sync:on_reader_ready()
    f.sync.state, f.sync.dirty = "waiting", true
    callbacks[1]()
    eq(#f.uploads, 1, "same-account close upload completes")
    eq(f.uploads[1].book_id, "book", "close keeps original book identity")
    eq(f.sync.state, "waiting", "old acknowledgement preserves next session state")
    eq(f.sync.dirty, true, "old acknowledgement preserves next session movement")
end)

test("queued pull compares the live page and local choice captures current movement", function()
    local callbacks = {}
    local f = fixture({ bookId = "book", progress = 50, chapterUid = 33, chapterOffset = 100 }, {
        run_online = function(_kind, callback) callbacks[#callbacks + 1] = callback return true end,
    })
    f.sync:on_reader_ready()
    f.drain()
    f.document.page = 50
    callbacks[1]()
    eq(#f.choices, 0, "page changed while queued already matches cloud")
    f.document.page = 25
    f.sync:sync_now()
    callbacks[2]()
    f.document.page = 75
    f.choices[1].keep_local()
    callbacks[3]()
    eq(f.uploads[1].percent, 75, "keep local uses latest local page")
    f.choices[1].keep_local()
    eq(#callbacks, 3, "conflict decision only executes once")
end)

test('dismissing a comparison keeps progress and revokes both choices',function()
    local f=fixture({bookId='book',progress=50,chapterUid=33,chapterOffset=100})
    local show=f.sync.on_choice
    local closed=0
    f.sync.on_choice=function(context)
        show(context)
        return function() closed=closed+1;context.dismiss() end
    end
    f.sync:on_reader_ready();f.drain()
    local first=assert(f.choices[1])
    local saved=f.values.books.book
    saved.pending_upload_position={chapter_uid=33,chapter_offset=123,percent=25}
    saved.pending_upload_account=f.sync:_account_key()
    first.dismiss();first.keep_local();first.use_remote()
    eq(f.sync.state,'unverified','neutral dismissal left a modal comparison active')
    eq(#f.uploads+#f.jumps,0,'dismissal acted on a displayed choice')
    eq(saved.pending_upload_position.chapter_offset,123,'dismissal lost pending progress')
    eq(closed,0,'native dismissal tried to close its own widget again')
    eq(f.sync:on_network_connected(),true,'dismissal blocked a new reconnect comparison');f.drain()
    local second=assert(f.choices[2]);first.dismiss()
    eq(f.sync.state,'awaiting_choice','old dialog dismissal retired a newer one')
    f.sync:on_network_disconnected()
    second.keep_local();second.use_remote();second.dismiss()
    eq(closed,1,'disconnect did not close the active dialog exactly once')
    eq(#f.uploads+#f.jumps,0,'a closed native dialog retained a progress action')
end)

test("account transition revokes decisions and pending cross-chapter jumps", function()
    local f = fixture({ bookId = "book", progress = 50, chapterUid = 33, chapterOffset = 100 })
    f.sync:on_reader_ready()
    f.drain()
    local choice = f.choices[1]
    f.sync:on_account_changed()
    choice.keep_local()
    choice.use_remote()
    eq(#f.uploads, 0, "old decision cannot upload after reauthentication")
    eq(#f.jumps, 0, "old decision cannot navigate after reauthentication")
    eq(f.sync.verified, false, "new account starts with an unverified reader")
    f.sync.pending_jump = { book_id = "book", account_generation = 0, account = "old-account", chapter_uid = 22 }
    eq(f.sync:_apply_pending_jump("book"), false, "old account's chapter jump is discarded")
    eq(f.sync.pending_jump, nil, "old chapter intent removed")
end)

test("account changes during the first source prevent the second source request", function()
    local f = fixture({})
    local web_calls = 0
    f.client.get_progress = function()
        f.values.account.user_vid = "fixture-account-b"
        return {}
    end
    f.client.get_web_progress = function() web_calls = web_calls + 1 return {} end
    f.sync:on_reader_ready()
    f.drain()
    eq(web_calls, 0, "second source never uses replacement account credentials")
    eq(f.values.books.book.last_remote_position, nil, "mixed-account source result not persisted")
end)

test("selecting cloud cancels queued local writes", function()
    local callbacks = {}
    local f = fixture({}, { run_online = function(_kind, callback)
        callbacks[#callbacks + 1] = callback return true
    end })
    local local_position, _, context = f.sync:capture_local()
    f.sync:_upload_snapshot(local_position, "manual_sync", true)
    assert(f.sync:_apply_remote({ percent = 50, chapter_uid = 33, chapter_offset = 100 }, context))
    callbacks[1]()
    eq(#f.uploads, 0, "cloud selection cancels queued local upload")
    eq(f.values.books.book.pending_upload_position, nil, "superseded local intent removed")
    eq(f.sync.uploading, false, "superseded upload ownership released")
end)

test("a shared recent-read marker cannot retire an unowned legacy intent",function()
    local f=fixture({})
    local initial,_,context=f.sync:capture_local()
    local book=f.values.books.book
    book.pending_upload_position=initial
    book.recent_read_account=f.sync:_account_key()
    assert(f.sync:_apply_remote({percent=50,chapter_uid=33,chapter_offset=100},context))
    eq(book.pending_upload_position,initial,'cloud choice treated recent-reading metadata as pending-position ownership')
end)

test("cloud choice protects the intent seen at comparison, checkpoint, jump and handoff", function()
    for _,stage in ipairs({'prompt','checkpoint','jump','handoff','settle'}) do
        local f=fixture({})
        local book=f.values.books.book
        local source_position,_,context=f.sync:capture_local()
        local remote={book_id='book',chapter_uid=33,chapter_idx=3,chapter_offset=100,percent=50}
        local old_receipt={id='first',account=f.sync:_account_key()}
        local newer_receipt={id='newer',account=old_receipt.account}
        local newer_page={book_id='book',chapter_uid=22,chapter_offset=163,percent=26.3}
        local saved_after_conflict=false
        book.pending_upload_position,book.pending_upload_account,book.source_dispatch=source_position,old_receipt.account,old_receipt
        f.sync.source_dispatch={pending=function() return book.source_dispatch~=nil end}
        local function competing_write()
            book.pending_upload_position,book.last_local_position,book.source_dispatch=newer_page,newer_page,newer_receipt
        end
        f.sync.settings.patch_reading_state=function(_settings,_id,patch,_durable,expected)
            if stage=='checkpoint' and expected and not saved_after_conflict then
                saved_after_conflict=true
                competing_write()
            end
            if expected and not expected(book) then return false,'reading state changed' end
            for key,value in pairs(patch) do book[key]=value~=false and value or nil end
            return true
        end
        f.sync.current_book_id='book'
        if stage=='handoff' then
            f.sync.get_file_context=function() return 1,chapters[1],false end
            f.sync.document_context=nil
            source_position,_,context=f.sync:capture_local()
        end
        f.sync:_resolve(source_position,remote,context,{manual=true})
        eq(#f.choices,1,'comparison offered a cloud choice: '..stage)
        if stage=='prompt' then competing_write()
        elseif stage=='jump' then
            local jump=f.sync.goto_fraction
            f.sync.goto_fraction=function(fraction) competing_write();return jump(fraction) end
        end
        f.choices[1].use_remote()
        if stage=='handoff' then
            assert(f.sync.pending_jump)
            competing_write()
            f.sync.get_file_context=function() return 3,chapters[3],false end
            f.sync.document_context=nil
            eq(f.sync:_apply_pending_jump('book'),true,'stale handoff did not terminate its intent')
            eq(f.sync.pending_jump,nil,'stale handoff remained active')
        elseif stage=='settle' then
            assert(f.sync.verified)
            competing_write()
            f.drain()
        end
        if stage=='jump' or stage=='settle' then
            eq(#f.jumps,1,'native jump did not reach the compare-and-save race: '..stage)
            f.sync:checkpoint_for_lifecycle('settings_flush')
        else eq(#f.jumps,0,'stale selection still navigated: '..stage) end
        eq(book.pending_upload_position,newer_page,'stale selection erased pending intent: '..stage)
        eq(book.last_local_position,newer_page,'stale selection rewrote the saved page: '..stage)
        eq(book.source_dispatch,newer_receipt,'stale selection erased a new dispatch: '..stage)
        eq(f.sync.verified,false,'stale selection still grants reporting authority: '..stage)
    end
end)

test("source cloud navigation defers old intent and never grants report permission", function()
    local callbacks={}
    local f=fixture({}, {run_online=function(_kind,callback) callbacks[#callbacks+1]=callback;return true end})
    local local_position=f.sync:capture_local()
    f.sync:_mark_verified('book','fixture',local_position,{})
    f.sync:_upload_snapshot(local_position,'before_source_cloud',false)
    local baseline=assert(f.sync:begin_cloud_source_navigation())
    callbacks[1]()
    eq(#f.uploads,0,'source choice cancels unsent local request')
    eq(f.sync.verified,false,'source choice blocks automatic reporting')
    eq(f.values.books.book.pending_upload_position.percent,local_position.percent,'failed or cancelled lookup retains durable local intent')
    local held={book_id='book',chapter_uid='22',chapter_offset=15,file_id=string.rep('a',64),book_version=7,
        raw_sha256=string.rep('b',64),render_path='chapter.xhtml',basis='filtered_xhtml_utf16',upload_verified=false}
    f.sync.current_source_target=function() return held end
    local wrong={};for key,value in pairs(held) do wrong[key]=value end;wrong.chapter_offset=16
    eq(f.sync:accept_cloud_source_target(wrong),false,'foreign source target cannot discard local intent')
    eq(f.sync:accept_cloud_source_target(held,false,nil,baseline),true,'applied held cloud target supersedes local intent')
    eq(f.values.books.book.pending_upload_position,nil,'successful source choice discards old local intent')
    eq(f.sync.verified,false,'read target cannot grant wire verification')
    local provided,reason=f.sync:position_for_report('book')
    eq(provided,nil,'unverified precise target cannot report')
    eq(reason,'progress_unverified','precise target keeps the report gate closed')
    local other=fixture({})
    local foreign={book_id='other-book'};other.sync.upload_job,other.sync.uploading=foreign,true
    other.sync:begin_cloud_source_navigation()
    eq(other.sync.upload_job,foreign,'source choice does not cancel a different book upload')
    eq(other.sync.uploading,true,'other book keeps upload ownership')
end)

test("suspend invalidates queued pulls and short resume retries unverified session", function()
    local callbacks = {}
    local f = fixture({}, { run_online = function(_kind, callback)
        callbacks[#callbacks + 1] = callback return true
    end })
    local requests = 0
    f.client.get_progress = function() requests = requests + 1 return {} end
    f.sync:on_reader_ready()
    f.drain()
    f.sync:on_suspend()
    callbacks[1]()
    eq(requests, 0, "suspend cancels queued reads")
    f.sync:on_resume()
    eq(#callbacks, 2, "short resume retries a cancelled unverified pull")
end)

test("wake does not replay a queued pre-suspend upload ahead of cloud recheck", function()
    local callbacks = {}
    local f = fixture({}, { run_online = function(_kind, callback)
        callbacks[#callbacks + 1] = callback return true
    end })
    f.sync.verified, f.sync.dirty = true, true
    local position = assert(f.sync:capture_local())
    f.sync:_upload_snapshot(position, "manual_sync", false)
    f.sync:on_suspend()
    f.sync:on_resume()
    callbacks[1]()
    eq(#f.uploads, 0, "pre-suspend upload remains cancelled after wake")
    eq(f.sync.verified, false, "time reporting waits for cloud comparison")
    eq(f.sync.pulling, true, "wake starts a fresh cloud comparison")
    eq(f.values.books.book.pending_upload_position.percent, position.percent, "wake retains unsent local intent")
end)

test("reopening the same book cancels its previous session's queued close upload", function()
    local callbacks = {}
    local f = fixture({}, { run_online = function(_kind, callback)
        callbacks[#callbacks + 1] = callback return true
    end })
    f.sync.verified, f.sync.dirty = true, true
    f.sync:on_close_document()
    f.sync:on_reader_ready()
    callbacks[1]()
    eq(#f.uploads, 0, "reopened book supersedes old close upload")
    eq(f.sync.uploading, false, "old close upload no longer blocks current session")
end)

test("a matching cloud read discards superseded pending intent", function()
    local f = fixture({ bookId = "book", progress = 25, chapterUid = 22, chapterOffset = 150 })
    f.values.books.book.pending_upload_position = { book_id = "book", percent = 10 }
    f.values.books.book.pending_upload_account = f.sync:_account_key()
    f.sync:on_reader_ready()
    f.drain()
    eq(f.values.books.book.pending_upload_position, nil, "aligned current location replaces old unsent intent")
    eq(f.sync.verified, true, "matching cloud location still verifies reporting")
end)

test("capture uses the live document before footer refresh", function()
    local mode = "page"
    local f = fixture({}, {
        get_footer = function() return { percent_finished = 0.99 } end,
        get_view_mode = function() return mode end,
    })
    f.document.page = 31
    local position = assert(f.sync:capture_local())
    eq(position.percent, 31, "stale footer cannot overwrite current page")
    f.document.getCurrentPos = function() return 23345 end
    f.document.info = { doc_height = 100000 }
    mode = "scroll"
    position = assert(f.sync:capture_local())
    eq(position.percent, 23, "scroll capture uses engine position instead of page percentage")
    eq(position.fraction, 0.23345, "scroll capture preserves fractional precision")
end)

test("late jump refresh preserves a subsequent page turn", function()
    local f = fixture({ bookId = "book", progress = 50, chapterUid = 33, chapterOffset = 100 })
    f.sync:on_reader_ready()
    f.drain()
    f.choices[1].use_remote()
    f.document.page = 75
    f.sync:on_page_update()
    f.drain()
    eq(f.sync.dirty, true, "jump refresh does not acknowledge a later page turn")
    eq(f.sync.local_position.percent, 75, "jump refresh keeps the actual current page")
end)

test("local source coordinates remain separate from the existing wire units", function()
    local source = { book_id = "book", chapter_uid = "22", chapter_offset = 12345,
        file_id = string.rep("a", 64), basis = "filtered_xhtml_utf16", upload_verified = false }
    local f = fixture({ chapterUid = 22, chapterOffset = 10, progress = 25 }, {
        get_source_position = function() return source end,
    })
    local before = assert(f.sync:capture_local())
    eq(before.chapter_offset == source.chapter_offset, false, "source offset did not replace wire units")
    eq(before.source_position.chapter_offset, 12345, "read-only local source snapshot included")
    before.source_position.chapter_offset = -1
    eq(source.chapter_offset, 12345, "capture copied source snapshot")
    eq(f.sync:status().source_position.basis, "filtered_xhtml_utf16", "status exposes precise local basis")
    f.sync.current_book_id = "book"
    f.sync.local_position = assert(f.sync:capture_local())
    f.sync.dirty = false
    f.sync:on_source_position_changed("ready", source)
    eq(f.sync.source_state, "ready", "source readiness delivered")
    eq(f.sync.dirty, false, "preparation did not create upload intent")
    f.sync:on_source_position_changed("waiting", nil)
    eq(f.sync.local_position.source_position, nil, "page invalidation cleared source snapshot")
end)

test("selected cloud target survives page rounding until actual navigation", function()
    local f = fixture({})
    local before, _, context = f.sync:capture_local()
    f.sync.local_position = before
    assert(f.sync:_apply_remote({ chapter_uid = 22, chapter_idx = 2,
        chapter_offset = 154, percent = 25.4, has_chapter_offset = true }, context))
    eq(f.document.page, 25, "target is on the current native page")
    local retained = assert(f.sync:capture_local())
    eq(retained.chapter_offset, 154, "page origin did not replace selected target")
    eq(retained.viewport_fraction, 0.25, "actual viewport remains distinguishable from retained target")
    eq(retained.retained_remote_target, true, "retained target is explicit")
    f.sync:on_page_update()
    f.drain()
    eq(f.sync.local_position.chapter_offset, 154, "redraw and delayed capture retained target")
    eq(f.sync.dirty, false, "redraw did not create upload intent")
    eq(assert(f.sync:position_for_report("book")).chapter_offset, 154, "report uses selected target")
    f.document.page = 26
    f.sync:on_page_update()
    eq(f.sync.local_position.chapter_offset, 160, "real navigation resumes live capture")
    eq(f.sync.dirty, true, "real movement is uploadable under existing gate")
    f.document.page = 25
    f.sync:on_page_update()
    eq(f.sync.local_position.chapter_offset, 150, "returning to the page cannot revive an old target")
end)

test("retention preserves exact offsets and the selected chapter at a boundary", function()
    local f = fixture({}, { get_chapters = function()
        return { { chapterUid = 11, chapterIdx = 1, wordCount = 101 },
            { chapterUid = 22, chapterIdx = 2, wordCount = 301 },
            { chapterUid = 33, chapterIdx = 3, wordCount = 5 } }
    end })
    local before, _, context = f.sync:capture_local()
    f.sync.local_position = before
    for _, offset in ipairs({ 4, 9, 14, 19, 301 }) do
        assert(f.sync:_apply_remote({ chapter_uid = 22, chapter_offset = offset, percent = 25 }, context))
        local retained = assert(f.sync:capture_local())
        eq(retained.chapter_uid, 22, "retained source chapter is not inferred from percentage")
        eq(retained.chapter_offset, offset, "known offset does not make a floating-point round trip")
    end
end)

test("reflow retains a visible target but subsequent navigation never revives it", function()
    local mode, layout, xp, visible, at = "page", 1, "original", true, 123
    local f = fixture({}, { get_view_mode = function() return mode end })
    f.document.getXPointer = function() return xp end
    f.document.getDocumentRenderingHash = function() return layout end
    f.document.getCurrentPos = function() return at end
    f.document.getPosFromXPointer = function() return at end
    f.document.info = { doc_height = 10000 }
    f.document.isXPointerInCurrentPage = function() return visible end
    local before, _, context = f.sync:capture_local()
    f.sync.local_position = before
    assert(f.sync:_apply_remote({ chapter_uid = 22, chapter_offset = 154, percent = 25.4 }, context))
    layout, xp, f.document.page, at = 2, "reflowed", 30, 200
    f.sync:on_page_update()
    eq(f.sync.local_position.chapter_offset, 154, "visible native anchor survives reflow")
    eq(f.sync.dirty, false, "reflow is not reading movement")
    mode = "scroll"
    f.sync:on_page_update()
    eq(f.sync.local_position.chapter_offset, 154, "mode switch preserved the same native anchor")
    at = at + 1
    f.sync:on_page_update()
    eq(f.sync.local_position.retained_remote_target, nil, "real scroll invalidates target even while anchor is visible")
    mode, layout, xp, f.document.page, at = "page", 1, "original", 25, 123
    f.sync:on_page_update()
    eq(f.sync.local_position.chapter_offset, 150, "return to original layout does not revive target")

    assert(f.sync:_apply_remote({ chapter_uid = 22, chapter_offset = 154, percent = 25.4 }, context))
    layout, xp, f.document.page, visible = 3, "unrelated", 40, false
    eq(assert(f.sync:capture_local()).retained_remote_target, nil, "reflow without visible anchor is not accepted")
    eq(f.sync.verified, false, "unverified layout cannot report a guessed page-origin position")
    f.sync:on_close_document()
    f.drain()
    eq(#f.uploads, 0, "unverified reflow cannot cause a reverse close upload")
end)

test("retained target is bound to document and account and survives short suspend", function()
    local f = fixture({})
    local before, _, context = f.sync:capture_local()
    f.sync.local_position = before
    assert(f.sync:_apply_remote({ chapter_uid = 22, chapter_offset = 154, percent = 25.4 }, context))
    f.sync:on_suspend()
    f.sync:on_resume()
    eq(assert(f.sync:capture_local()).chapter_offset, 154, "short suspend without movement retains target")
    f.values.account.user_vid = "fixture-other-owner"
    eq(assert(f.sync:capture_local()).chapter_offset, 150, "changed account cannot retain old target")
    f.values.account.user_vid = "fixture-account-a"
    eq(assert(f.sync:capture_local()).retained_remote_target, nil, "restored account cannot revive target")
    assert(f.sync:_apply_remote({ chapter_uid = 22, chapter_offset = 154, percent = 25.4 }, context))
    local replacement = {}
    for key, value in pairs(f.document) do replacement[key] = value end
    f.sync.get_document = function() return replacement end
    eq(assert(f.sync:capture_local()).retained_remote_target, nil, "same-path document replacement invalidates target")
    f.sync:on_reader_ready()
    f.drain()
    eq(f.sync.remote_anchor, nil, "reader ready never inherits a prior target")
end)

test("layout settles once and an explicit native navigation marker cancels retention", function()
    local layout, xp, marker, at = 1, "original", "original", 0
    local f = fixture({}, {
        get_navigation_xpointer = function() return marker end,
        get_viewport_height = function() return 800 end,
    })
    f.document.getXPointer = function() return xp end
    f.document.getDocumentRenderingHash = function() return layout end
    f.document.getCurrentPos = function() return at end
    f.document.isXPointerInCurrentPage = function() return true end
    local before, _, context = f.sync:capture_local()
    f.sync.local_position = before
    assert(f.sync:_apply_remote({ chapter_uid = 22, chapter_offset = 154, percent = 25.4 }, context))
    f.drain()
    layout, xp, at, f.document.page = 2, "intermediate", 50, 30
    f.sync:on_page_update()
    xp, at = "settled", 60
    f.sync:on_page_update()
    eq(f.sync.local_position.chapter_offset, 154, "intermediate layout frame did not become reading movement")
    eq(#f.queue, 1, "layout rebasing is coalesced")
    f.step()
    xp, at = "native-position-restored-on-draw", 70
    eq(assert(f.sync:capture_local()).chapter_offset, 154, "post-draw native restoration retained target")
    f.drain()
    eq(f.sync.local_position.chapter_offset, 154, "settled layout retained target")
    eq(f.sync.dirty, false, "intermediate frames did not mark progress dirty")
    marker = "a-new-target-in-the-same-native-page"
    eq(assert(f.sync:capture_local()).retained_remote_target, nil, "same-page explicit jump cancels old target")

    marker = "original"
    assert(f.sync:_apply_remote({ chapter_uid = 22, chapter_offset = 154, percent = 25.4 }, context))
    f.drain()
    layout, at = 3, 80
    f.sync:on_page_update()
    marker = "new-user-navigation-during-layout"
    eq(assert(f.sync:capture_local()).retained_remote_target, nil, "user navigation during reflow cancels retention")
    f.drain()
    eq(f.sync.remote_anchor, nil, "late layout task cannot revive superseded anchor")

    marker = "original"
    assert(f.sync:_apply_remote({ chapter_uid = 22, chapter_offset = 154, percent = 25.4 }, context))
    f.drain()
    layout, at = 4, 100
    f.sync:on_page_update()
    f.sync:on_suspend()
    f.drain()
    eq(f.sync.remote_anchor.reflow_pending, nil, "suspend stops layout sampling")
    f.sync:on_resume()
    eq(assert(f.sync:capture_local()).chapter_offset, 154, "resume can finish an interrupted layout")
    f.drain()
    layout = 5
    f.sync:on_page_update()
    for index = 1, 4 do
        xp, at = "changing-" .. index, 100 + index * 10
        f.step()
    end
    eq(f.sync.remote_anchor, nil, "never-stable layout has a bounded retry count")
    eq(#f.queue, 0, "bounded layout work leaves no polling loop")
    eq(f.sync.verified, false, "unstable layout requires position verification before reports")
end)

test("closing an unchanged selected cloud target does not upload its page origin", function()
    local f = fixture({})
    local before, _, context = f.sync:capture_local()
    f.sync.local_position = before
    assert(f.sync:_apply_remote({ chapter_uid = 22, chapter_offset = 154, percent = 25.4 }, context))
    f.sync:on_close_document()
    f.drain()
    eq(#f.uploads, 0, "cloud selection without reading movement does not write back")
    eq(f.values.books.book.last_local_position.chapter_offset, 154, "persisted selection remains exact")
    eq(f.sync.remote_anchor, nil, "close releases retained native anchor")
end)

test("chapter-file transitions retain their original offset after opening the target", function()
    local catalog = { { chapterUid = 11, chapterIdx = 1, wordCount = 101 },
        { chapterUid = 22, chapterIdx = 2, wordCount = 301 } }
    local current = catalog[1]
    local f = fixture({}, { get_chapters = function() return catalog end })
    f.sync.get_file_context = function() return 1, current, false end
    local before, _, context = f.sync:capture_local()
    f.sync.local_position = before
    assert(f.sync:_apply_remote({ chapter_uid = 22, chapter_offset = 4, percent = 25 }, context))
    eq(f.sync.pending_jump.chapter_offset, 4, "pending chapter stores exact selected offset")
    current = catalog[2]
    f.document.file = "/cache/book/chapter-two.epub"
    f.sync:on_reader_ready()
    f.drain()
    eq(assert(f.sync:capture_local()).chapter_offset, 4, "new chapter reader retained target offset")
    eq(f.sync.local_position.retained_remote_target, true, "new chapter reader uses retained position")
end)

test("new local navigation revokes queued cloud reads and conflict choices", function()
    local queued = {}
    local f = fixture({ progress = 50, chapterUid = 33, chapterOffset = 100 }, {
        run_online = function(_kind, callback) queued[#queued + 1] = callback;return true end,
    })
    local reads = 0
    f.client.get_progress = function() reads = reads + 1;return {} end
    f.sync:on_reader_ready();f.drain()
    f.sync:begin_local_navigation()
    queued[1]()
    eq(reads, 0, "queued read cannot start after a newer local request")
    eq(f.sync.verified, false, "local request does not grant upload rights")

    local conflict = fixture({ progress = 50, chapterUid = 33, chapterOffset = 100 })
    conflict.sync:on_reader_ready();conflict.drain()
    local choice = conflict.choices[1]
    conflict.sync:begin_local_navigation()
    choice.use_remote();choice.keep_local()
    eq(#conflict.jumps, 0, "superseded conflict choice cannot navigate")
    eq(#conflict.uploads, 0, "superseded conflict choice cannot write")
end)

test("an early local request supersedes the delayed open comparison", function()
    local f = fixture({ progress = 50, chapterUid = 33, chapterOffset = 100 })
    local reads = 0
    f.client.get_progress = function() reads = reads + 1;return {} end
    f.sync:on_reader_ready()
    f.sync:begin_local_navigation()
    f.drain()
    eq(reads, 0, "old open timer cannot start a new cloud pull")
    eq(f.sync.current_book_id, "book", "reader bookkeeping still initialized")
    eq(f.sync.verified, false, "early request preserves verification gate")
end)

test("chapter handoff reaches a new controller once and recomputes file geometry", function()
    local catalog = { { chapterUid = 11, chapterIdx = 1, wordCount = 101 },
        { chapterUid = 22, chapterIdx = 2, wordCount = 301 } }
    local sender = fixture({}, { get_chapters = function() return catalog end })
    sender.sync.get_file_context = function() return 1, catalog[1], false end
    local before, _, context = sender.sync:capture_local();sender.sync.local_position = before
    assert(sender.sync:_apply_remote({ chapter_uid = 22, chapter_offset = 4, percent = 25 }, context))
    local handoff = assert(sender.sync:chapter_handoff("/cache/book/chapter-two.epub"))
    sender.sync:on_close_document()
    local receiver = fixture({}, { get_chapters = function() return catalog end })
    receiver.document.file = "/cache/book/chapter-two.epub"
    receiver.sync.get_file_context = function() return 2, catalog[2], false end
    receiver.sync:on_reader_ready()
    local reader = { document = receiver.document, weread = { progress_sync = receiver.sync } }
    eq(handoff(reader), true, "new reader accepts one explicit handoff")
    eq(handoff(reader), false, "handoff cannot replay")
    receiver.drain()
    eq(receiver.sync.local_position.chapter_uid, 22, "receiver kept target chapter")
    eq(receiver.sync.local_position.chapter_offset, 4, "receiver kept exact offset")
    eq(receiver.sync.verified, true, "receiver applies selected target")
    eq(sender.sync.pending_jump, nil, "sender releases transferred intent")

    local full_sender = fixture({}, { get_chapters = function() return catalog end })
    full_sender.sync.get_file_context = function() return 1, catalog[1], false end
    local _, _, full_context = full_sender.sync:capture_local()
    assert(full_sender.sync:_apply_remote({ chapter_uid = 22, chapter_offset = 154, percent = 25 }, full_context))
    local full_handoff = assert(full_sender.sync:chapter_handoff("/cache/book/full.epub"))
    full_sender.sync:on_close_document()
    local full = fixture({}, { get_chapters = function() return catalog end })
    full.sync:on_reader_ready()
    assert(full_handoff({ document = full.document, weread = { progress_sync = full.sync } }))
    full.drain()
    eq(full.sync.local_position.chapter_offset, 154, "combined file retains selected chapter offset")
    eq(full.jumps[1], 255/402, "combined file uses overall fraction instead of old chapter-file fraction")
end)

test("chapter handoff rejects replacement accounts, paths, archives and newer requests", function()
    for _, mode in ipairs({ "account", "path", "archive", "new_request" }) do
        local sender = fixture({})
        sender.sync.get_file_context = function() return 1, chapters[1], false end
        local _, _, context = sender.sync:capture_local()
        assert(sender.sync:_apply_remote({ chapter_uid = 22, chapter_offset = 154, percent = 25.4 }, context))
        local handoff = assert(sender.sync:chapter_handoff("/cache/book/chapter-two.epub",function()
            return mode~="archive"
        end))
        if mode == "new_request" then sender.sync:begin_local_navigation() end
        sender.sync:on_close_document()
        local receiver = fixture({})
        receiver.document.file = mode == "path" and "/different.epub" or "/cache/book/chapter-two.epub"
        if mode == "account" then receiver.values.account.user_vid = "different-owner" end
        receiver.sync:on_reader_ready()
        eq(handoff({ document = receiver.document, weread = { progress_sync = receiver.sync } }), false,
            "handoff rejected " .. mode)
        eq(receiver.sync.pending_jump, nil, "foreign intent not installed")
    end
end)

for _i,format in ipairs({'web_xhtml','web_txt'}) do
test("native source targets remain file bound and separate from legacy progress: "..format, function()
    local Source = require("weread.lib.position_source")
    local Identity = require("weread.lib.book_file_identity")
    local Crypto = require("weread.lib.crypto")
    local native_point = "/body/DocFragment/body/p/text().12"
    local marker = native_point
    local f
    f = fixture({}, {
        get_navigation_xpointer = function() return marker end,
        get_source_position = function() return f and f.sync:current_source_target() end,
    })
    local book = { book_id = "book", bookVersion = 7 }
    local chapter = { chapterUid = 22 }
    local raw = "<html><body><p>Unique synthetic chapter for native source target binding.</p></body></html>"
    if format=='web_txt' then raw='Literal <tag>&amp; 😀 unique original TXT source for local position binding.' end
    local original = assert(Source.capture(book, chapter, raw, format))
    local root = Identity.encode(book, {chapter}, Identity.capture(book), Crypto.sha256_hex(raw))
    local identity = assert(Identity.decode(root))
    local path = "OEBPS/text/chapter.xhtml"
    local metadata = assert(Source.bind(original, identity, path, Crypto.sha256_hex(raw)))
    f.document.getDocumentFileContent = function(_self, name)
        if name == Identity.PATH then return root end
        if name == Source.meta_path(22) or name == Source.path_meta_path(path) then return metadata end
        error("source target binding read a body member")
    end
    f.document.getHTMLFromXPointers = function() return '<DocFragment Source="' .. path .. '"><body/>' end
    f.document.getNormalizedXPointer = function(_self, xp) return xp end
    f.document.getXPointer = function() return "viewport" end
    f.document.getCurrentPos = function() return 0 end
    f.document.getDocumentRenderingHash = function() return 12345 end
    f.document.info={doc_height=8000};f.sync.get_viewport_height=function() return 800 end
    f.document.isXPointerInCurrentPage = function() return true end
    local position = { book_id = "book", chapter_uid = "22", chapter_offset = 32, file_id = identity.file_id,
        book_version = 7, raw_sha256 = original.raw_sha256, render_path = path,
        basis = Source.coordinate_basis(format), upload_verified = false, raw = "BODY_CANARY" }
    local wrong_basis={};for key,value in pairs(position) do wrong_basis[key]=value end
    wrong_basis.basis=format=='web_txt' and 'filtered_xhtml_utf16' or 'raw_txt_utf16'
    eq(f.sync:retain_source_target(wrong_basis,native_point,metadata),false,'source format and coordinate basis must match')
    eq(f.sync:retain_source_target(position, native_point, metadata), true, "verified visible source target retained")
    local held = assert(f.sync:current_source_target())
    eq(held.retained_source_target, true, "source retention is explicit")
    eq(held.raw, nil, "binding retained only approved metadata")
    eq(held.basis, Source.coordinate_basis(format), 'retained source basis changed')
    if format=='web_txt' then
        eq(f.sync:accept_cloud_source_target(position),false,'TXT local target acquired cloud interpretation')
        eq(f.sync:accept_cloud_source_target(wrong_basis),false,'XHTML target matched a retained TXT position')
    end
    held.chapter_offset = 999
    eq(f.sync:current_source_target().chapter_offset, 32, "returned source target is a copy")
    local captured = assert(f.sync:capture_local())
    eq(captured.chapter_offset, 150, "source target did not replace legacy wire units")
    eq(captured.source_position.chapter_offset, 32, "source target exposed independently")
    eq(type(captured.source_view),'table','visible exact source target saved its local viewport proof')
    eq(require('weread.lib.source_view').matches(captured.source_view,f.sync:_viewport(f.document),f.sync:_account_key(),captured.source_position),true,
        'saved source viewport matches its account, native view and original point')
    eq(f.sync.verified, false, "local source jump did not grant cloud upload rights")
    local _, _, context = f.sync:capture_local()
    local cancelled = 0
    f.sync.on_before_navigate = function() cancelled = cancelled + 1 end
    assert(f.sync:_apply_remote({ chapter_uid = 22, chapter_offset = 154, percent = 25.4 }, context))
    eq(cancelled, 1, "cloud application cancels any pending local source navigation first")
    eq(f.sync:current_source_target(), nil, "new cloud choice clears an old source target even on the same native page")
    assert(f.sync:retain_source_target(position, native_point, metadata))
    marker = "new-point-in-the-same-page"
    eq(f.sync:current_source_target(), nil, "new native marker invalidates source target")
    position.file_id = string.rep("a", 64)
    eq(f.sync:retain_source_target(position, native_point, metadata), false, "foreign file target rejected")
end)
end

test("close keeps the final ready source snapshot after the source service stops", function()
    local source = { book_id = "book", chapter_uid = "22", chapter_offset = 12345,
        file_id = string.rep("a", 64), basis = "filtered_xhtml_utf16", upload_verified = false }
    local f = fixture({}, { get_source_position = function() return nil end })
    local legacy = assert(f.sync:capture_local())
    f.sync.verified, f.sync.dirty = true, true
    f.sync:on_close_document(source)
    source.chapter_offset = 999
    f.drain()
    eq(#f.uploads, 1, "existing close upload still executes")
    eq(f.uploads[1].chapter_offset, legacy.chapter_offset, "close retained wire units")
    eq(f.uploads[1].source_position.chapter_offset, 12345, "close copied final source snapshot")
    eq(f.sync:status().source_position, nil, "closed service exposes no live position")

    local disabled = fixture({})
    disabled.sync.verified, disabled.sync.dirty = true, true
    disabled.values.sync.upload_on_close = false
    disabled.sync:on_close_document(source)
    disabled.drain()
    eq(#disabled.uploads, 0, "source readiness cannot enable disabled uploads")
end)

test("suspend retains a copied source snapshot only for the same book", function()
    local source = { book_id = "book", chapter_uid = "22", chapter_offset = 12345 }
    local f = fixture({})
    f.sync.local_position = assert(f.sync:capture_local())
    f.sync.verified, f.sync.dirty = true, true
    local legacy_offset = f.sync.local_position.chapter_offset
    f.sync:on_suspend(source)
    source.chapter_offset = 999
    local pending = f.values.books.book.pending_upload_position
    eq(pending.source_position.chapter_offset, 12345, "suspend copied ready source before cancellation")
    eq(pending.chapter_offset, legacy_offset, "suspend retained wire units")
    eq(#f.uploads, 0, "suspend only persists existing intent")

    local other = fixture({})
    other.sync.local_position = assert(other.sync:capture_local())
    other.sync.verified, other.sync.dirty = true, true
    other.sync:on_suspend({ book_id = "other", chapter_offset = 54321 })
    eq(other.values.books.book.pending_upload_position.source_position, nil, "other book source rejected")
    local unverified = fixture({})
    unverified.sync.dirty = true
    unverified.sync:on_suspend(source)
    eq(unverified.values.books.book.pending_upload_position, nil, "source cannot bypass verification gate")
end)

test("offline unverified close preserves the latest local reading intent", function()
    local f = fixture({}, { is_online = function() return false end })
    f.sync:on_reader_ready(); f.drain()
    f.document.page = 64; f.sync:on_page_update(); f.sync:on_close_document()
    local saved = f.values.books.book
    eq(saved.last_local_position.percent, 64, "offline close saves latest location")
    eq((saved.pending_upload_position or {}).percent, 64, "unverified movement remains available for later comparison")
    eq(saved.pending_upload_account, f.sync:_account_key(), "offline intent remains account-bound")
    eq(#f.uploads, 0, "local checkpoint does not grant upload permission")
end)

test("switching to exported notes checkpoints an online book without close upload", function()
    local f=fixture({})
    f.values.sync.upload_on_close=true
    f.sync.freeze_close=function() error('local document switch froze a network request') end
    f.sync:_mark_verified('book','fixture',assert(f.sync:capture_local()),{})
    f.document.page=64
    local token,closed=f.sync:prepare_close(nil,true)
    f.sync:on_close_document(nil,token,closed,true)
    f.drain()
    local saved=f.values.books.book
    eq(saved.last_local_position.percent,64,'local document switch missed the visible reading page')
    eq(saved.pending_upload_position.percent,64,'local document switch lost the account-bound intent')
    eq(#f.uploads,0,'local document switch triggered an upload')
end)

test("manual-only reading checkpoints without enabling automatic sync", function()
    local f = fixture({})
    f.values.sync.pull_on_open, f.values.sync.upload_on_close = false, false
    f.sync:on_reader_ready(); f.drain()
    f.document.page = 61; f.sync:on_page_update()
    f.sync:checkpoint_local("settings_flush")
    eq(f.values.books.book.pending_upload_position.percent, 61, "flush saves manual-only movement")
    eq(f.sync.verified, false, "local save cannot verify the cloud session")
    eq(f.sync:on_network_connected(), false, "manual-only settings prevent reconnect lookup")
    f.document.page = 73; f.sync:on_page_update(); f.sync:on_suspend()
    eq(f.values.books.book.pending_upload_position.percent, 73, "unverified sleep captures newer page")
    f.sync:on_resume()
    eq(#f.uploads, 0, "manual-only resume cannot replay checkpoint")
    eq(#f.choices, 0, "manual-only resume does not ask a cloud question")
    f.document.page = 82; f.sync:on_page_update(); f.sync:on_close_document()
    eq(f.values.books.book.pending_upload_position.percent, 82, "close replaces older local checkpoint")
end)

test("unchanged reading and replaced accounts cannot create a new local intent", function()
    local f = fixture({})
    f.values.sync.pull_on_open = false
    f.sync:on_reader_ready(); f.drain()
    f.sync:checkpoint_local("settings_flush")
    eq(f.values.books.book.pending_upload_position, nil, "opening alone is not unsent movement")
    f.document.page = 65; f.sync:on_page_update()
    f.values.account = { user_vid = "fixture-account-b" }
    eq(f.sync:checkpoint_local("settings_flush"), nil, "changed account rejects old document position")
    eq(f.values.books.book.pending_upload_position, nil, "new account did not inherit old movement")
    f.sync:on_account_changed()
    f.sync:on_close_document()
    eq(f.values.books.book.pending_upload_position, nil, "account-change close did not save old reader as new user")
end)

test("reconnect restarts an exhausted offline read chain before any upload", function()
    local online = false
    local f = fixture({ bookId = "book", progress = 25, chapterUid = 22, chapterOffset = 150 },
        { is_online = function() return online end })
    local reads = 0
    f.client.get_progress = function() reads = reads + 1; return { book = { bookId = "book", progress = 25 } } end
    f.sync:on_reader_ready(); f.drain()
    eq(reads, 0, "offline retries made no request")
    f.document.page = 65; f.sync:on_page_update(); f.sync:on_network_disconnected()
    eq(f.values.books.book.pending_upload_position.percent, 65, "disconnect parks the live page")
    online = true
    eq(f.sync:on_network_connected(), true, "link event starts a fresh read after retries exhausted")
    eq(reads, 1, "one gateway lookup on reconnect")
    eq(#f.uploads, 0, "reconnect cannot send before a position decision")
    eq(#f.choices, 1, "changed cloud position is compared with the live local page")
    eq(f.sync:on_network_connected(), false, "duplicate link event keeps current choice")
    eq(reads, 1, "duplicate event does not refetch cloud")
    f.choices[1].keep_local()
    eq(#f.uploads, 1, "explicit current local choice uploads once")
    eq(f.values.books.book.pending_upload_position, nil, "acknowledgement clears chosen checkpoint")
end)

test('reconnect keeps movement before and during the cloud read without a decision',function()
    local online=true
    local f=fixture({}, {is_online=function() return online end})
    f.values.sync.pull_on_open=false
    f.sync:on_reader_ready();f.drain()
    f.document.page=40;f.sync:on_page_update()
    online=false;f.sync:on_network_disconnected()
    f.document.page=54;f.sync:on_page_update()
    local saved=f.values.books.book
    eq(saved.pending_upload_position.percent,40,'offline movement was written before a checkpoint')
    local receive
    f.sync.fetch_remote_checked=function(_,_,_,_,_,callback)
        receive=callback
        eq(saved.pending_upload_position.percent,54,'remote read began before saving the newer offline page')
    end
    f.values.sync.pull_on_open=true
    online=true
    eq(f.sync:on_network_connected(),true,'reconnect did not start the comparison')
    f.document.page=67;f.sync:on_page_update()
    receive({book_id='book',chapter_uid='22',chapter_idx=2,chapter_offset=100,percent=20})
    local choice=assert(f.choices[1])
    eq(choice.local_position.percent,67,'choice did not use the latest page')
    eq(saved.pending_upload_position.percent,67,'comparison did not save the page it used')
    choice.dismiss();choice.keep_local();choice.use_remote()
    eq(saved.pending_upload_position.percent,67,'reopened reader would resume an earlier pending point')
    eq(#f.uploads+#f.jumps,0,'dismissing read-only progress acted on the cloud or reader')
end)

test('reconnect storage failure preserves the earlier checkpoint until the newest page can be saved',function()
    for _,phase in ipairs({'before_read','after_read'}) do
        local f=fixture({})
        f.values.sync.pull_on_open=false
        f.sync:on_reader_ready();f.drain()
        f.document.page=44;f.sync:on_page_update();f.sync:on_network_disconnected()
        f.values.sync.pull_on_open=true
        local saved=f.values.books.book
        local reads,receive=0
        f.sync.fetch_remote_checked=function(_,_,_,_,_,callback) reads=reads+1;receive=callback end
        local remote={book_id='book',chapter_uid='22',chapter_idx=2,chapter_offset=100,percent=20}
        local persist=f.sync._persist
        local initial_read=phase=='after_read'
        if initial_read then eq(f.sync:on_network_connected(),true,'first read was not queued') end
        f.sync._persist=function(self,id,patch)
            if patch.last_local_position then error('synthetic storage failure',0) end
            return persist(self,id,patch)
        end
        f.document.page=53;f.sync:on_page_update()
        if initial_read then receive(remote)
        else eq(f.sync:on_network_connected(),false,'comparison started with an unsaved page') end
        eq(reads,initial_read and 1 or 0,'storage failure started another lookup')
        eq(#f.choices+#f.uploads,0,'storage failure allowed a decision or an upload')
        eq(saved.pending_upload_position.percent,44,'failed save lost the earlier checkpoint')
        eq(f.sync.lifecycle_checkpoint_pending,true,'failure did not retain the need to save')
        f.sync._persist=persist
        f.document.page=59;f.sync:on_page_update()
        eq(f.sync:on_network_connected(),true,'recovered storage did not allow a comparison')
        eq(saved.pending_upload_position.percent,59,'recovered storage used a stale page')
        receive(remote)
        eq(#f.choices,1,'recovered storage did not offer the current decision')
    end
end)

test("network loss revokes queued writes and old conflict decisions", function()
    local callbacks = {}
    local f = fixture({}, { run_online = function(_kind, callback) callbacks[#callbacks + 1] = callback; return true end })
    f.values.sync.pull_on_open = false
    f.sync:on_reader_ready(); f.drain()
    f.sync.verified = true
    f.document.page = 54; f.sync:on_page_update()
    f.sync:_upload_snapshot(assert(f.sync:capture_local()), "manual_sync", false)
    f.sync:on_network_disconnected()
    callbacks[1]()
    eq(#f.uploads, 0, "lost link revoked the queued write")
    eq(f.sync.verified, false, "report gate closes on link loss")
    eq(f.values.books.book.pending_upload_position.percent, 54, "revoked write retains durable intent")
    f.sync:on_network_connected()
    eq(#callbacks, 1, "disabled automatic sync does not restart cloud work")

    local g = fixture({ bookId = "book", progress = 70 })
    g.sync:on_reader_ready(); g.drain()
    local old = g.choices[1]
    g.sync:on_network_disconnected()
    old.keep_local(); old.use_remote()
    eq(#g.uploads, 0, "old conflict decision cannot write after disconnect")
    eq(#g.jumps, 0, "old conflict decision cannot navigate after disconnect")
    g.sync:on_network_connected()
    eq(#g.choices, 2, "reconnect creates a current comparison")
end)

test("disconnect with failed local storage revokes queued writes and gates reconnection", function()
    local callbacks, online = {}, true
    local f = fixture({ bookId="book", progress=70 },
        { is_online=function() return online end,
            run_online=function(_,callback) callbacks[#callbacks+1]=callback;return true end })
    f.values.sync.pull_on_open = false
    f.sync:on_reader_ready(); f.drain()
    f.sync.verified = true
    f.document.page = 54; f.sync:on_page_update()
    f.sync:_upload_snapshot(assert(f.sync:capture_local()),"manual_sync",false)
    local persist = f.sync._persist
    f.sync._persist = function() error("synthetic unavailable storage",0) end
    online = false
    eq(f.sync:on_network_disconnected(),true,"disconnect completed")
    callbacks[1]()
    eq(#f.uploads,0,"stale upload was revoked")
    eq(f.sync.verified,false,"failed checkpoint did not retain report access")
    eq(f.sync.state,"offline","failed checkpoint did not interrupt the offline transition")
    f.document.page = 66; f.sync:on_page_update()
    online = true
    f.values.sync.pull_on_open = true
    eq(f.sync:on_network_connected(),false,"still cannot save before reconnecting")
    eq(f.sync:sync_now(),false,"manual compare also waits for the local save")
    eq(f.notifications[#f.notifications].code,"local_checkpoint_failed","manual sync explains the storage error")
    eq(#callbacks,1,"no cloud work started with an unsaved page")
    f.sync._persist = persist
    eq(f.sync:on_network_connected(),true,"cloud comparison starts once local storage recovers")
    eq(f.values.books.book.pending_upload_position.percent,66,"recovered the latest live page")
    eq(#callbacks,2,"read-only comparison was queued")
    eq(#f.uploads,0,"recovery did not upload")
end)

test("suspend recovers a failed checkpoint before resuming and close releases ownership", function()
    local f = fixture({})
    f.values.sync.pull_on_open = false
    f.sync:on_reader_ready(); f.drain()
    f.document.page = 71; f.sync:on_page_update()
    local persist = f.sync._persist
    f.sync._persist = function() error("synthetic unavailable storage",0) end
    f.sync.verified = true
    f.sync:on_suspend()
    eq(f.sync.suspended_at ~= nil,true,"sleep recorded even if storage rejects the checkpoint")
    eq(f.sync.verified,false,"sleep revoked verification after a storage failure")
    f.sync._persist = persist
    f.sync:on_resume()
    eq(f.values.books.book.pending_upload_position.percent,71,"wake retries even in manual-only mode")
    eq(#f.uploads,0,"wake did not enable an upload")

    f.document.page = 82; f.sync:on_page_update()
    f.sync.verified = true
    f.sync._persist = function() error("synthetic unavailable storage",0) end
    local freezes = 0
    f.sync.freeze_close = function() freezes=freezes+1;return {} end
    local token,position = f.sync:prepare_close()
    eq(token,nil,"failed close save did not freeze an upload token")
    f.sync:on_close_document(nil,token,position)
    eq(f.sync.current_book_id,nil,"close released the reader session")
    eq(f.sync.lifecycle_checkpoint_pending,nil,"close released the deferred save")
    eq(freezes,0,"no close upload prepared")
    eq(#f.uploads,0,"no close upload")
    eq(f.values.books.book.pending_upload_position.percent,71,"close preserved the previous durable position")
    eq(f.notifications[#f.notifications].code,"local_checkpoint_failed","close reported the failed save")
end)

test("wake retries a blocked local checkpoint and preserves the latest page", function()
    local f = fixture({}, { is_online = function() return false end })
    f.values.sync.pull_on_open = false
    f.sync:on_reader_ready(); f.drain()
    f.document.page = 71; f.sync:on_page_update()
    local persist, blocked, attempts = f.sync._persist, true, 0
    f.sync._persist = function(self, book_id, patch)
        if patch.last_local_position then
            attempts = attempts + 1
            if blocked then error("synthetic unavailable storage", 0) end
        end
        return persist(self, book_id, patch)
    end
    f.sync:on_suspend()
    f.sync:on_resume()
    f.sync:on_resume()
    eq(attempts, 2, "sleep and wake each tried once")
    eq(#f.queue, 1, "a duplicate wake did not restart or duplicate the retry")
    eq(f.queue[1].delay, 15, "wake retry waits for storage to recover")
    f.step()
    eq(attempts, 3, "first retry ran once")
    eq(#f.queue, 1, "a second retry is still available")
    f.document.page = 79; f.sync:on_page_update()
    blocked = false; f.drain()
    eq(attempts, 4, "recovered on the second retry")
    eq(f.values.books.book.pending_upload_position.percent, 79, "retry kept the latest page")
    eq(f.sync.lifecycle_checkpoint_pending, nil, "retired the failed checkpoint")
    eq(#f.uploads, 0, "saving offline cannot send progress")
    eq(#f.choices, 0, "saving offline cannot compare progress")
end)

test("wake retry is bounded and belongs to the open reading session", function()
    for _, change in ipairs({ "none", "account", "document", "sleep", "close" }) do
        local f = fixture({}, { is_online = function() return false end })
        f.values.sync.pull_on_open = false
        f.sync:on_reader_ready(); f.drain()
        f.document.page = 71; f.sync:on_page_update()
        local attempts = 0
        f.sync._persist = function()
            attempts = attempts + 1
            error("synthetic unavailable storage", 0)
        end
        f.sync:on_suspend()
        f.sync:on_resume()
        if change == "account" then f.sync:on_account_changed()
        elseif change == "document" then f.sync.get_document = function() return { file = f.document.file } end
        elseif change == "sleep" then f.sync:on_suspend()
        elseif change == "close" then f.sync:on_close_document() end
        local before = attempts
        f.drain()
        eq(attempts - before, change == "none" and 2 or 0, "retry writes after " .. change)
        eq(f.sync.resume_checkpoint_task, nil, "retired task after " .. change)
    end
end)

test("storage errors cannot preserve or grant progress verification", function()
    local f = fixture({})
    f.values.sync.pull_on_open = false
    f.sync:on_reader_ready(); f.drain()
    local persist = f.sync._persist
    f.sync._persist = function(self,book_id,patch)
        if patch.verified_source then error("synthetic verification write error",0) end
        return persist(self,book_id,patch)
    end
    f.sync.verified = true
    f.document.page = 62; f.sync:on_page_update()
    eq(f.sync:on_network_disconnected(),true,"revoke metadata failure did not stop the transition")
    eq(f.sync.verified,false,"revoke applies in memory even if metadata failed")
    eq(f.values.books.book.pending_upload_position.percent,62,"page was saved before revoke failed")
    local position = assert(f.sync:capture_local(true))
    local ok = pcall(f.sync._mark_verified,f.sync,"book","positions_match",position,{})
    eq(ok,false,"failed to persist new verification")
    eq(f.sync.verified,false,"failed persistence did not grant report access")
end)

test("reconnect respects source navigation and session ownership", function()
    local f = fixture({})
    f.values.sync.pull_on_open = false
    f.sync:on_reader_ready(); f.drain()
    f.values.sync.pull_on_open = true
    f.sync.current_source_target = function() return { upload_verified = false } end
    eq(f.sync:on_network_connected(), false, "read-only source target is not replaced by reconnect")
    f.sync.current_source_target = function() return nil end
    f.values.account = { user_vid = "fixture-account-b" }
    eq(f.sync:on_network_connected(), false, "new credentials cannot compare the old reading session")
    eq(#f.choices, 0, "account mismatch did not create a decision")
end)

test("retained chapter keeps the active copy's progress during open, reconnect and close", function()
    local f=fixture({bookId='book',chapterUid=22,chapterIdx=2,chapterOffset=110,progress=25})
    f.sync.is_retained_chapter=function() return true end
    local saved=f.values.books.book
    saved.last_local_position={chapter_uid='22',chapter_offset=230}
    saved.pending_upload_position={chapter_uid='22',chapter_offset=240}
    saved.verified_source='active_copy'
    f.sync:on_reader_ready();f.drain()
    f.sync:on_page_update()
    eq(f.sync:on_network_disconnected(),false,'old copy revoked the current book verification')
    eq(f.sync:on_network_connected(),false,'old copy started a cloud comparison')
    f.sync:on_suspend();f.sync:on_resume();f.drain()
    eq(f.sync:sync_now(),false,'old copy accepted manual sync')
    f.sync:on_close_document();f.drain()
    eq(saved.last_local_position.chapter_offset,230,'old copy rewrote the active reading position')
    eq(saved.pending_upload_position.chapter_offset,240,'old copy overwrote the protected pending position')
    eq(saved.verified_source,'active_copy','old copy changed active sync metadata')
    eq(#f.jumps+#f.uploads+#f.choices,0,'old copy moved to or wrote cloud progress')
end)

test("failed cloud navigation preserves the checkpoint while revoking its queued write", function()
    local callbacks = {}
    local f = fixture({}, { run_online = function(_kind, callback) callbacks[#callbacks + 1] = callback; return true end })
    local position, _, context = f.sync:capture_local()
    f.sync:_upload_snapshot(position, "manual_sync", false)
    f.sync.verified, f.sync.dirty = true, true
    f.sync.goto_fraction = function() return false, "engine_unavailable" end
    eq(f.sync:_apply_remote({ percent = 50, chapter_uid = 33, chapter_offset = 100 }, context), false,
        "native navigation failure is reported")
    eq((f.values.books.book.pending_upload_position or {}).percent, position.percent,
        "failed cloud jump retains the durable local location")
    eq(f.sync.verified, false, "failed jump cannot retain upload verification")
    f.sync:on_close_document()
    callbacks[1]()
    eq(#f.uploads, 0, "failed navigation cannot revive the old queued write")
end)

test("a cloud chapter switch discards local intent only after the new chapter is applied", function()
    for _, mode in ipairs({ "failed", "cancelled", "applied" }) do
        local f = fixture({ bookId = "book", progress = 25, chapterUid = 22, chapterIdx = 2, chapterOffset = 150 })
        local chapter = chapters[1]
        f.sync.get_file_context = function() return 1, chapter, false end
        f.sync.open_chapter = function() return mode ~= "failed", "download_failed" end
        local position = assert(f.sync:capture_local())
        f.values.books.book.pending_upload_position = position
        f.values.books.book.pending_upload_account = f.sync:_account_key()
        f.sync:on_reader_ready(); f.drain()
        f.choices[1].use_remote()
        eq((f.values.books.book.pending_upload_position or {}).percent, position.percent,
            "waiting or failed chapter open retains local intent: " .. mode)
        if mode == "cancelled" then
            f.sync:cancel_pending_jump("cancelled")
            eq((f.values.books.book.pending_upload_position or {}).percent, position.percent, "cancel preserves local intent")
        elseif mode == "applied" then
            chapter = chapters[2]
            f.sync:on_reader_ready(); f.drain()
            eq(f.values.books.book.pending_upload_position, nil, "applied new chapter supersedes old local intent")
            eq(f.sync.verified, true, "applied cloud chapter verifies")
        end
        eq(#f.uploads, 0, "cloud navigation does not write local checkpoint: " .. mode)
    end
end)

test('failed file resume preserves the previous local intent until real movement',function()
    local f=fixture({})
    f.values.sync.pull_on_open=false
    local saved=f.values.books.book
    local old={book_id='book',chapter_uid=33,chapter_offset=100,percent=50}
    saved.last_local_position=old;saved.pending_upload_position=old;saved.pending_upload_account=f.sync:_account_key()
    f.sync:on_reader_ready()
    local frame=assert(f.sync:begin_file_resume())
    f.drain()
    eq(saved.last_local_position,old,'initial reader timer did not replace the old local point')
    eq(f.sync:checkpoint_local('during_restore'),nil,'pending restore checkpointed the default new-file page')
    eq(f.sync:finish_file_resume(frame,false),true,'failed restore did not finish')
    f.sync:on_page_update()
    eq(f.sync:checkpoint_local('unchanged_failed'),nil,'failed unchanged restore overwrote the previous point')
    eq(saved.pending_upload_position,old,'failed restore discarded unsent intent')
    eq(f.sync:on_network_connected(),false,'failed unchanged file resume started automatic sync')
    f.document.page=f.document.page+1;f.sync:on_page_update()
    eq(f.sync.file_resume,nil,'real movement did not release failed-position protection')
    assert(f.sync:checkpoint_local('actual_movement'))
    eq(saved.pending_upload_position.percent,f.document.page,'real movement did not replace old pending intent')
    eq(#f.uploads,0,'file resume state wrote to cloud')
end)

test('closing or suspending a failed unchanged file resume preserves local records',function()
    local f=fixture({});f.values.sync.pull_on_open=false
    local old={book_id='book',chapter_uid=33,chapter_offset=100,percent=50}
    f.values.books.book.last_local_position=old
    local frame=assert(f.sync:begin_file_resume());assert(f.sync:finish_file_resume(frame,false))
    f.sync:on_suspend();f.sync:on_resume()
    eq(f.sync:checkpoint_local('after_resume'),nil,'suspend/resume released unchanged-failure protection')
    f.sync:on_close_document()
    eq(f.values.books.book.last_local_position,old,'closing an unchanged failed target replaced the original local point')
    eq(f.sync.file_resume,nil,'closed reader retained transient file-resume state')
    eq(#f.uploads,0,'failed restore close uploaded a default new-file page')
end)

test('successful file resume carries local intent without approving a cloud write',function()
    local f=fixture({});f.values.sync.pull_on_open=false
    local old=assert(f.sync:capture_local())
    f.values.books.book.pending_upload_position=old;f.values.books.book.pending_upload_account=f.sync:_account_key()
    local frame=assert(f.sync:begin_file_resume())
    f.document.page=40;f.sync:on_page_update()
    eq(f.sync.local_position.percent,old.percent,'automatic restore movement became a premature checkpoint')
    eq(f.sync:finish_file_resume(frame,true),true,'successful restore did not finish')
    eq(f.values.books.book.pending_upload_position.percent,40,'pending intent was not rebound to the actual new viewport')
    eq(f.values.books.book.last_local_position.percent,40,'restored local point was not persisted')
    eq(f.sync.verified,false,'local file restore granted upload verification')
    eq(#f.uploads,0,'local file restore uploaded progress')
end)

test('reopening a partial combined file never infers a whole-book position',function()
    local f=fixture({}, {get_file_context=function() return nil,nil,true,true end})
    local saved=f.values.books.book
    local old={book_id='book',chapter_uid=33,chapter_offset=100,percent=50}
    saved.last_local_position=old;saved.pending_upload_position=old;saved.pending_upload_account=f.sync:_account_key()
    f.sync:on_reader_ready();f.drain()
    eq(f.notifications[#f.notifications].data.error,'partial_combined_book','reopened partial file did not explain the sync restriction')
    local point,reason=f.sync:capture_local()
    eq(point,nil,'partial combined file produced an inferred whole-book position')
    eq(reason,'partial_combined_book','partial combined-file reason was lost')
    eq(f.sync:sync_now(),false,'reopened partial file allowed manual sync')
    eq(f.notifications[#f.notifications].data.error,'partial_combined_book','manual sync did not explain the limitation')
    f.document.page=60;f.sync:on_page_update();f.sync:on_close_document()
    eq(saved.last_local_position,old,'reopened partial file changed the prior position')
    eq(saved.pending_upload_position,old,'reopened partial file changed pending progress')
    eq(#f.uploads,0,'reopened partial file uploaded inferred progress')
end)

test('partial combined selection preserves prior intent and suppresses synchronization',function()
    local f=fixture({})
    local saved=f.values.books.book
    local old={book_id='book',chapter_uid=33,chapter_offset=100,percent=50}
    saved.last_local_position=old;saved.pending_upload_position=old;saved.pending_upload_account=f.sync:_account_key()
    f.sync:on_reader_ready()
    local frame=assert(f.sync:begin_file_resume({partial_combined=true}))
    eq(frame.local_only,true,'partial combined navigation did not block syncing')
    eq(frame.preserve_only,true,'partial combined navigation could replace prior intent')
    f.drain();f.document.page=40;f.sync:on_page_update()
    eq(f.sync:finish_file_resume(frame,true),true,'partial local navigation could not finish')
    eq(f.sync:checkpoint_local('partial'),nil,'partial file produced a whole-book checkpoint')
    eq(f.sync:sync_now(),false,'manual synchronization bypassed the partial-file guard')
    eq(f.sync:_upload_snapshot(old,'guard',false),false,'partial-file guard allowed upload')
    f.sync:on_suspend();f.sync:on_resume();f.sync:on_close_document()
    eq(saved.pending_upload_position,old,'partial navigation changed the pending upload')
    eq(saved.last_local_position,old,'partial navigation changed the prior local position')
    eq(#f.uploads,0,'partial navigation uploaded an approximate position')
    local bad=fixture({});bad.document.file=nil
    eq(bad.sync:begin_file_resume({partial_combined=true}),nil,'missing document accepted as a partial book')
end)

test('local source navigation can opt into a confirmed partial EPUB',function()
    local partial=fixture({}, {get_file_context=function() return nil,nil,true,true end})
    eq(partial.sync:begin_file_resume(),nil,'ordinary source navigation accepted an incomplete EPUB')
    local options={allow_partial_combined=true}
    local frame=assert(partial.sync:begin_file_resume(options))
    eq(frame.local_only,true,'incomplete EPUB was not scoped to this device')
    eq(frame.preserve_only,true,'incomplete EPUB could update the whole-book position')
    local complete=fixture({})
    eq(assert(complete.sync:begin_file_resume(options)).local_only,nil,'a complete book was forced into local-only navigation')
    local missing=fixture({}, {get_chapters=function() return nil end})
    eq(missing.sync:begin_file_resume(options),nil,'missing catalog was treated as a confirmed incomplete EPUB')
end)

test('catalog-free file resume keeps prior intent and suppresses synchronization',function()
    local f=fixture({}, {book_id='41',get_chapters=function() return nil end})
    local saved=f.values.books['41']
    local old={book_id='41',chapter_uid=33,chapter_offset=100,percent=50}
    saved.last_local_position=old;saved.pending_upload_position=old;saved.pending_upload_account=f.sync:_account_key()
    f.sync:on_reader_ready()
    eq(f.sync:begin_file_resume(),nil,'ordinary file resume unexpectedly accepted a missing catalog')
    local frame=assert(f.sync:begin_file_resume({allow_missing_catalog=true}))
    eq(frame.local_only,true,'catalog-free navigation was not scoped to local state')
    f.drain();f.document.page=40;f.sync:on_page_update()
    local point={book_id='41',chapter_uid='22',file_id=string.rep('a',64),raw_sha256=string.rep('b',64),
        basis='filtered_xhtml_utf16',upload_verified=false}
    eq(f.sync:finish_file_resume(frame,true,point),true,'catalog-free navigation could not finish')
    eq(saved.unindexed_resume.chapter_uid,'22','local-only chapter selection was not saved')
    eq(f.sync:checkpoint_local('after_jump'),nil,'catalog-free point was checkpointed as a complete progress')
    eq(f.sync:sync_now(),false,'manual synchronization proceeded without a catalog')
    eq(f.sync:_upload_snapshot(old,'guard',false),false,'direct upload bypassed the local-only guard')
    f.sync:on_suspend();f.sync:on_resume();f.sync:on_close_document()
    eq(saved.pending_upload_position,old,'catalog-free navigation changed the pending upload')
    eq(saved.last_local_position,old,'catalog-free navigation changed the previous bookshelf position')
    eq(#f.uploads,0,'catalog-free navigation wrote to cloud')
end)

test('unweighted chapter keeps pending progress until an explicit comparison is possible',function()
    local available=false
    local unweighted={{chapterUid=11,wordCount=300},{chapterUid=22,wordCount=0}}
    local f=fixture({}, {book_id='41',get_chapters=function() return available and chapters or unweighted end,
        get_file_context=function() return 2,chapters[2],false end})
    local saved=f.values.books['41']
    local old={book_id='41',chapter_uid=33,chapter_offset=100,percent=50}
    saved.last_local_position=old;saved.pending_upload_position=old;saved.pending_upload_account=f.sync:_account_key()
    eq(f.sync:begin_file_resume({allow_missing_catalog=true}),nil,'missing weights were treated as a missing catalog')
    local frame=assert(f.sync:begin_file_resume({allow_missing_weights=true}))
    local point={book_id='41',chapter_uid='22',file_id=string.rep('a',64),raw_sha256=string.rep('b',64),
        basis='filtered_xhtml_utf16',upload_verified=false}
    eq(f.sync:finish_file_resume(frame,true,point),true,'verified unweighted chapter could not be saved')
    eq(saved.unindexed_resume.chapter_uid,'22','the verified chapter was not selected for reopening')
    eq(f.sync:checkpoint_local('after_jump'),nil,'unweighted chapter produced a sync position')
    local comparisons=0
    f.sync._pull=function(_self,options)
        eq(options.manual,true,'restoring weights used automatic comparison');comparisons=comparisons+1;return true
    end
    eq(f.sync:sync_now(),false,'manual sync accepted the unweighted chapter')
    eq(comparisons,0,'unweighted chapter invoked a cloud comparison')
    available=true
    eq(f.sync:sync_now(),true,'manual sync kept using the cached unweighted catalog')
    eq(comparisons,1,'restored weights did not permit exactly one manual comparison')
    eq(saved.last_local_position,old,'unweighted chapter replaced the prior bookshelf position')
    eq(saved.pending_upload_position,old,'unweighted chapter discarded pending progress')
    eq(#f.uploads,0,'opening an unweighted chapter wrote to cloud')
end)

test('a reopened local page keeps both positions until a usable explicit comparison',function()
    local online=false
    local f=fixture({}, {book_id='41',get_file_context=function() return 2,chapters[2],false end})
    f.sync.is_online=function() return online end
    local saved=f.values.books['41']
    local old={book_id='41',chapter_uid=33,chapter_offset=100,percent=50}
    saved.last_local_position=old;saved.pending_upload_position=old;saved.pending_upload_account=f.sync:_account_key()
    local hint=assert(require('weread.lib.unindexed_resume').make({book_id='41',chapter_uid='22',
        file_id=string.rep('a',64),render_sha256=string.rep('b',64),upload_verified=false},'41',f.sync:_account_key(),0))
    saved.unindexed_resume=hint
    local frame=assert(f.sync:begin_file_resume({reuse_local_page=true}))
    eq(f.sync:finish_file_resume(frame,false),true,'reopened page could not retain the local-only frame')
    eq(f.sync:sync_now(),false,'manual comparison started offline')
    eq(f.sync.file_resume,frame,'an offline comparison released the page choice')
    online=true
    local complete
    f.sync.fetch_remote_checked=function(_self,_book,_chapters,_job,_current,callback) complete=callback end
    eq(f.sync:sync_now(),true,'manual comparison did not start with restored counts')
    eq(f.sync.file_resume,frame,'queued comparison released the page choice before readback')
    assert(complete)(nil,'service_unavailable')
    eq(f.sync.file_resume,frame,'failed readback released the page choice')
    f.document.page=40;f.sync:on_page_update()
    eq(f.sync:checkpoint_local('suspend'),nil,'page movement discarded the saved choice after a network failure')
    eq(saved.last_local_position,old,'failed comparison rewrote the last synced position')
    eq(saved.pending_upload_position,old,'failed comparison rewrote pending sync')
    eq(saved.unindexed_resume,hint,'failed comparison replaced the verified file choice')
    f.values.auth_epoch=1
    eq(f.sync:sync_now(),false,'a new login could compare an older session’s local page')
    f.values.auth_epoch=nil
    assert(f.sync:sync_now());assert(complete)({book_id='41',chapter_uid=33,percent=50})
    local choice=assert(f.choices[1])
    eq(choice.local_position.chapter_uid,22,'comparison used the earlier pending chapter')
    eq(f.sync.file_resume,frame,'an unanswered choice released the file guard')
    eq(saved.unindexed_resume,hint,'the read-only comparison dropped the selected offline file')
    eq(saved.last_local_position,old,'an unanswered choice replaced the last saved position')
    eq(saved.pending_upload_position,old,'an unanswered choice replaced pending sync')
    f.sync.apply_source_remote=function() return false,'target_chapter_unavailable' end
    choice.use_remote()
    eq(f.sync.file_resume,frame,'a failed cloud jump released the file guard')
    eq(saved.unindexed_resume,hint,'a failed cloud jump dropped the selected offline file')
    eq(f.notifications[#f.notifications].code,'jump_failed','a failed jump was not reported')
    -- Closing even with a fresh comparison open must retain both records.
    assert(f.sync:sync_now());assert(complete)({book_id='41',chapter_uid=33,percent=50})
    f.sync:on_close_document()
    assert(f.choices[2]).keep_local()
    eq(saved.unindexed_resume,hint,'closing without choosing dropped the selected offline file')
    eq(saved.pending_upload_position,old,'closing without choosing replaced pending sync')
    eq(#f.uploads,0,'opening or comparing wrote old pending sync')
end)

test('an explicit local choice commits a verified reopened page',function()
    local f=fixture({}, {book_id='41',get_file_context=function() return 2,chapters[2],false end})
    local saved=f.values.books['41']
    local old={book_id='41',chapter_uid=33,chapter_offset=100,percent=50}
    saved.last_local_position=old;saved.pending_upload_position=old;saved.pending_upload_account=f.sync:_account_key()
    assert(f.sync:begin_file_resume({reuse_local_page=true}))
    f.sync.fetch_remote_checked=function(_self,_id,_chapters,_job,_current,callback)
        callback({book_id='41',chapter_uid=33,percent=50})
    end
    assert(f.sync:sync_now())
    -- A choice shown under an expired login cannot commit under a new session.
    f.values.auth_epoch=1;assert(f.choices[1]).keep_local();f.values.auth_epoch=nil
    eq(saved.pending_upload_position,old,'a choice from the previous login committed')
    eq(#f.uploads,0,'a choice from the previous login uploaded')
    assert(f.sync:sync_now());assert(f.choices[2]).keep_local()
    eq(f.sync.file_resume,nil,'an explicit local choice did not release the file guard')
    eq(saved.last_local_position.chapter_uid,22,'the commit chose an older pending chapter')
    eq(#f.uploads,1,'the explicit local choice did not invoke sync exactly once')
end)

test('a successful cloud jump supersedes a verified reopened page',function()
    local f=fixture({}, {book_id='41',get_file_context=function() return 2,chapters[2],false end})
    local saved=f.values.books['41']
    saved.pending_upload_position={book_id='41',chapter_uid=33,chapter_offset=100,percent=50}
    saved.pending_upload_account=f.sync:_account_key()
    saved.unindexed_resume=assert(require('weread.lib.unindexed_resume').make({book_id='41',chapter_uid='22',
        file_id=string.rep('a',64),render_sha256=string.rep('b',64),upload_verified=false},'41',f.sync:_account_key(),0))
    local frame=assert(f.sync:begin_file_resume({reuse_local_page=true}))
    f.sync.fetch_remote_checked=function(_self,_id,_chapters,_job,_current,callback)
        callback({book_id='41',chapter_uid=22,chapter_idx=2,chapter_offset=180,has_chapter_offset=true,percent=28})
    end
    assert(f.sync:sync_now())
    eq(f.sync.file_resume,frame,'comparison released the file guard before the jump')
    assert(f.choices[1]).use_remote()
    eq(#f.jumps,1,'the chosen cloud page did not open')
    eq(f.sync.file_resume,nil,'the completed engine jump kept the obsolete frame')
    eq(saved.unindexed_resume,nil,'the completed engine jump kept the obsolete hint')
    eq(saved.pending_upload_position,nil,'the completed engine jump kept the superseded pending position')
    eq(#f.uploads,0,'choosing the cloud page uploaded progress')
end)

test('a cloud jump cannot retire an older offline page when saving the new page fails',function()
    local f=fixture({}, {book_id='41',get_file_context=function() return 2,chapters[2],false end})
    local saved=f.values.books['41']
    local prior={book_id='41',chapter_uid=33,chapter_offset=100,percent=50}
    saved.last_local_position=prior
    saved.pending_upload_position=prior
    saved.pending_upload_account=f.sync:_account_key()
    local frame=assert(f.sync:begin_file_resume({reuse_local_page=true}))
    local remote={book_id='41',chapter_uid=22,chapter_idx=2,chapter_offset=180,has_chapter_offset=true,percent=28}
    f.sync.fetch_remote_checked=function(_self,_id,_chapters,_job,_current,callback)
        callback(remote)
    end
    assert(f.sync:sync_now())
    local persist=f.sync._persist
    f.sync._persist=function(self,id,patch)
        if patch.verified_source=='remote_selected' then error('synthetic unavailable storage',0) end
        return persist(self,id,patch)
    end
    assert(f.choices[1]).use_remote()
    eq(#f.jumps,1,'the already opened cloud page was lost')
    eq(f.sync.file_resume,frame,'failed save retired the offline page guard')
    eq(saved.pending_upload_position,prior,'failed save retired pending progress')
    eq(saved.last_local_position,prior,'failed save replaced the persisted page')
    eq(f.sync.verified,false,'failed save left the reader verified')
    eq(f.notifications[#f.notifications].data.error,'cloud_position_save_failed','storage notice was not reported')
    f.sync._persist=persist
    assert(f.sync:sync_now())
    eq(f.sync.verified,true,'manual comparison could not retry after storage recovered')
    eq(saved.pending_upload_position,nil,'confirmed retry retained the old pending progress')
    eq(#f.uploads,0,'recovering the selected cloud page wrote progress')
end)

test('manual sync after local reopening can recover a missing chapter catalog',function()
    local online,available,refreshes=false,nil,0
    local refresh_fails=true
    local f=fixture({}, {book_id='41',is_online=function() return online end,
        get_chapters=function() return available end,
        get_file_context=function() return 2,chapters[2],false end,
        refresh_catalog=function(id,_current,done)
            eq(id,'41','refresh used a different book')
            refreshes=refreshes+1
            if refresh_fails then done(false,'service_unavailable');return end
            available=chapters
            done(true)
        end})
    local saved=f.values.books['41']
    local old={book_id='41',chapter_uid=33,chapter_offset=100,percent=50}
    saved.last_local_position=old;saved.pending_upload_position=old;saved.pending_upload_account=f.sync:_account_key()
    local frame=assert(f.sync:begin_file_resume({reuse_local_page=true}))
    local complete
    f.sync.fetch_remote_checked=function(_self,_id,_chapters,_job,_current,callback) complete=callback end
    eq(f.sync:sync_now(),false,'offline recovery started a comparison')
    eq(f.notifications[#f.notifications].code,'offline','offline recovery did not explain the network requirement')
    eq(refreshes,0,'offline recovery fetched the chapter list')
    online=true
    eq(f.sync:sync_now(),true,'online recovery did not start')
    eq(refreshes,1,'online recovery should fetch the chapter list once')
    eq(complete,nil,'failed refresh still requested progress')
    eq(f.sync.file_resume,frame,'failed refresh lost the current page guard')
    eq(saved.pending_upload_position,old,'failed refresh dropped older pending progress')
    refresh_fails=false
    available={{chapterUid=22,wordCount=0}}
    eq(f.sync:sync_now(),true,'a legacy catalog without counts prevented refresh')
    eq(refreshes,2,'legacy catalog did not get a single refresh')
    eq(type(complete),'function','successful recovery did not reach read-only progress comparison')
    if complete then complete(nil,'service_unavailable') end
    eq(f.sync.file_resume,frame,'cloud failure after refresh removed the current page guard')
    eq(saved.pending_upload_position,old,'cloud failure after refresh dropped pending sync')
    eq(#f.uploads,0,'catalog recovery wrote to the cloud')
end)

test('interrupted catalog loads keep the verified offline page and ignore late results',function()
    for _,action in ipairs({'cancel','on_close_document','on_suspend','on_network_disconnected'}) do
        local complete,cancel,catalog,reads,cancels=nil,nil,nil,0,0
        local f=fixture({}, {book_id='41',get_chapters=function() return catalog end,
            refresh_catalog=function(_id,_current,done)
                complete=done
                cancel=function() cancels=cancels+1;done(false,nil,true) end
                return cancel
            end})
        local saved=f.values.books['41']
        local old={book_id='41',chapter_uid=33,chapter_offset=100,percent=50}
        saved.last_local_position=old;saved.pending_upload_position=old;saved.pending_upload_account=f.sync:_account_key()
        local frame=assert(f.sync:begin_file_resume({reuse_local_page=true}))
        f.sync.fetch_remote_checked=function() reads=reads+1 end
        eq(f.sync:sync_now(),true,'refresh started before '..action)
        if action=='cancel' then cancel() else f.sync[action](f.sync) end
        eq(f.sync:status().pulling,false,'refresh still owns sync after '..action)
        eq(cancels,1,'refresh was not cancelled exactly once after '..action)
        catalog=chapters;complete(true)
        eq(reads,0,'late refresh compared cloud progress after '..action)
        eq(saved.pending_upload_position,old,'refresh displaced pending sync after '..action)
        eq(saved.last_local_position,old,'refresh displaced the offline position after '..action)
        if action~='on_close_document' then eq(f.sync.file_resume,frame,'refresh lost the file guard after '..action) end
    end
end)

test('background progress reads use captured access and compare the live page',function()
    local f=fixture({}, {book_id='41'})
    f.sync.settings.is_cookie_configured=function() return false end
    f.values.api_key='first-synthetic-key'
    local child,reads,cancels=nil,0,0
    f.sync.make_remote_worker=function()
        return {start=function(_,task,done) child={task=task,done=done};return true end,
            cancel=function() cancels=cancels+1 end}
    end
    f.client.get_progress_snapshot=function(_,id,access)
        eq(id,'41','worker fetched a different book')
        reads=reads+1
        eq(access.api_key,'first-synthetic-key','capture changed during the worker request')
        return {book={bookId=id,chapterUid=33,chapterIdx=3,chapterOffset=100,progress=50}}
    end
    assert(f.sync:sync_now())
    eq(reads,0,'starting cloud comparison executed transport inline')
    eq(f.sync:sync_now(),false,'a second action duplicated the running read')
    local queued=assert(child)
    local result=queued.task()
    eq(result.access,nil,'worker returned access information')
    f.values.api_key='other-synthetic-key';queued.done(result)
    eq(#f.choices,0,'a result under replaced credentials opened a choice')
    eq(f.sync:status().pulling,false,'stale result kept the pull active')
    f.values.api_key='first-synthetic-key'
    assert(f.sync:sync_now())
    f.sync:on_suspend()
    assert(child).done(result)
    eq(#f.choices,0,'late result after suspending opened a choice')
    eq(cancels,2,'lost authority or suspend did not release its worker')
    f.values.sync.pull_on_open=false
    f.sync:on_resume();assert(f.sync:sync_now())
    f.document.page=67;f.sync:on_page_update()
    child.done(child.task())
    eq(assert(f.choices[1]).local_position.percent,67,'comparison used the page from before the background read')
    eq(#f.uploads,0,'read-only comparison wrote to the cloud')
    assert(f.sync:sync_now())
    f.sync.settings.patch_reading_state=function() return false,'synthetic progress store failure' end
    child.done(child.task())
    eq(f.sync:status().pulling,false,'comparison failure left the background task active')
    eq(f.sync:status().verified,false,'comparison failure granted sync authority')
    eq(f.notifications[#f.notifications].code,'local_checkpoint_failed','comparison failure was not reported')
    eq(#f.choices,1,'a result that could not be saved opened a comparison')
end)

test('a combined reopen refreshes missing counts and still checks the current source chapter',function()
    local mixed={{chapterUid=11,wordCount=100},{chapterUid=22,wordCount=0},{chapterUid=33,wordCount=600}}
    local visible,available,refreshes,pulls=nil,mixed,0,0
    local f=fixture({}, {book_id='41',get_chapters=function() return available end,
        get_source_position=function() return visible end,refresh_catalog=function(_id,_current,done)
            refreshes=refreshes+1;available=chapters;done(true)
        end})
    f.sync.fetch_remote_checked=function(_self,_id,_chapters,_job,_current,callback)
        pulls=pulls+1;callback(nil,'service_unavailable')
    end
    local frame=assert(f.sync:begin_file_resume({reuse_local_page=true,unweighted_combined=true}))
    eq(f.sync:sync_now(),false,'an unidentified combined page started a comparison')
    eq(refreshes,0,'unidentified combined page fetched a catalog')
    visible={book_id='41',chapter_uid='22',file_id=string.rep('a',64),raw_sha256=string.rep('b',64),
        basis='filtered_xhtml_utf16',upload_verified=false}
    f.document.page=70
    eq(f.sync:sync_now(),true,'a source-bound combined page did not attempt to refresh missing weights')
    eq(refreshes,1,'source-bound page did not refresh once')
    eq(pulls,0,'refresh allowed a neighboring estimated chapter to be compared')
    eq(f.sync.file_resume,frame,'the neighboring estimate released the verified file choice')
    f.document.page=25
    eq(f.sync:sync_now(),true,'matching the real chapter still failed')
    eq(refreshes,1,'a usable catalog was fetched again')
    eq(pulls,1,'matching the current source did not allow the read-only comparison')
    eq(f.sync.file_resume,frame,'failed cloud read released the verified file choice')
end)

test('combined selection rejects an estimated neighboring chapter until explicit sync agrees with the page',function()
    local counts_restored=false
    local mixed={{chapterUid=11,wordCount=100},{chapterUid=22,wordCount=0},{chapterUid=33,wordCount=600}}
    local point={book_id='41',chapter_uid='22',file_id=string.rep('a',64),raw_sha256=string.rep('b',64),
        basis='filtered_xhtml_utf16',upload_verified=false}
    local visible=nil
    local f=fixture({}, {book_id='41',get_chapters=function() return counts_restored and chapters or mixed end,
        get_source_position=function() return visible end})
    local saved=f.values.books['41']
    local old={book_id='41',chapter_uid=33,chapter_offset=7,percent=74}
    saved.last_local_position=old;saved.pending_upload_position=old;saved.pending_upload_account=f.sync:_account_key()
    eq(assert(f.sync:capture_local()).chapter_uid,33,'fixture did not reproduce the neighboring-chapter estimate')
    local frame=assert(f.sync:begin_file_resume({combined_target_uid='22'}))
    eq(frame.local_only,true,'an unrelated estimated position defeated the selected-chapter guard')
    eq(f.sync:finish_file_resume(frame,true,point),true,'the verified combined chapter was not saved')
    eq(saved.unindexed_resume.chapter_uid,'22','reopening would lose the selection to the neighboring chapter')
    local comparisons=0
    f.sync._pull=function(_self,options)
        eq(options.manual,true,'restored counts triggered an automatic comparison');comparisons=comparisons+1;return true
    end
    visible=point
    eq(f.sync:sync_now(),false,'manual sync accepted an estimated neighboring chapter')
    f.sync:on_page_update();f.sync:on_suspend();f.sync:on_resume();f.sync:on_network_connected()
    eq(f.sync:checkpoint_local('combined_unweighted'),nil,'a reading lifecycle event persisted the estimate')
    eq(saved.last_local_position,old,'the estimate replaced the previous local position')
    eq(saved.pending_upload_position,old,'the estimate replaced the pending position')
    counts_restored=true;visible=nil
    eq(f.sync:sync_now(),false,'manual sync accepted restored counts without a matching visible source')
    eq(comparisons,0,'an unverified position invoked cloud comparison')
    visible=point
    eq(f.sync:sync_now(),true,'fresh counts and the verified same chapter did not allow explicit comparison')
    eq(comparisons,1,'explicit sync did not start exactly one comparison')
    eq(#f.uploads,0,'combined selection wrote a cloud position')
end)

test('catalog-free navigation does not override unrelated capture failures',function()
    local f=fixture({}, {get_chapters=function() return nil end})
    f.document.file=nil
    eq(f.sync:begin_file_resume({allow_missing_catalog=true}),nil,
        'unavailable document was treated as a missing catalog')
    eq(f.sync:begin_file_resume({preserve_missing_catalog=true}),nil,
        'locally verified link accepted an unavailable document')
    eq(f.sync.file_resume,nil,'invalid document left a local-only navigation frame')
    eq(#f.uploads,0,'invalid document caused a cloud write')
end)

test('locally verified anchor keeps old reading intent when the catalog is missing',function()
    local f=fixture({}, {book_id='41',get_chapters=function() return nil end})
    local saved=f.values.books['41']
    local old={book_id='41',chapter_uid=33,chapter_offset=100,percent=50}
    saved.last_local_position=old;saved.pending_upload_position=old;saved.pending_upload_account=f.sync:_account_key()
    f.sync:on_reader_ready()
    local frame=assert(f.sync:begin_file_resume({preserve_missing_catalog=true}))
    f.drain();f.document.page=40;f.sync:on_page_update()
    eq(f.sync:finish_file_resume(frame,true),true,'literal anchor needed an unrelated source-text position')
    eq(f.sync:sync_now(),false,'literal anchor was treated as synchronized progress')
    eq(f.notifications[#f.notifications].data.error,'catalog_unavailable','link displayed the wrong reason for stopping sync')
    f.sync:on_close_document()
    eq(saved.unindexed_resume,nil,'literal anchor invented a source offset')
    eq(saved.last_local_position,old,'literal anchor overwrote prior reading intent')
    eq(saved.pending_upload_position,old,'literal anchor overwrote pending progress')
    eq(#f.uploads,0,'literal anchor wrote to cloud')
end)

test('catalog-free manual sync may resume only after a real catalog is available',function()
    for _,option in ipairs({'allow_missing_catalog','preserve_missing_catalog'}) do
        local available=false
        local f=fixture({}, {book_id='41',get_chapters=function() return available and chapters or nil end})
        local frame=assert(f.sync:begin_file_resume({[option]=true}))
        local point=option=='allow_missing_catalog' and {book_id='41',chapter_uid='22',file_id=string.rep('a',64),
            raw_sha256=string.rep('b',64),basis='filtered_xhtml_utf16',upload_verified=false} or nil
        assert(f.sync:finish_file_resume(frame,true,point))
        local called=0
        f.sync._pull=function(_self,options) called=called+1;eq(options.manual,true,'sync was not explicit');return true end
        eq(f.sync:sync_now(),false,'sync proceeded while catalog was absent')
        eq(called,0,'catalog-free explicit sync invoked the cloud comparison')
        available=true
        eq(f.sync:sync_now(),true,'explicit sync did not resume after catalog was restored')
        eq(called,1,'restored catalog did not start exactly one explicit comparison')
    end
end)

test('new indexed progress clears only its own catalog-free chapter hint',function()
    local f=fixture({}, {book_id='41'})
    local point={book_id='41',chapter_uid='22',file_id=string.rep('a',64),raw_sha256=string.rep('b',64),
        basis='filtered_xhtml_utf16',upload_verified=false}
    local make=require('weread.lib.unindexed_resume').make
    local own=assert(make(point,'41',f.sync:_account_key(),0))
    local saved=f.values.books['41'];saved.unindexed_resume=own
    f.sync:_persist('41',{verified_source='fixture'})
    eq(saved.unindexed_resume,own,'unrelated reading state discarded the selected chapter')
    f.sync:_persist('41',{last_local_position={book_id='41',chapter_uid='33',percent=50}})
    eq(saved.unindexed_resume,nil,'new indexed local progress kept a stale chapter preference')
    local foreign=assert(make(point,'41',string.rep('d',20),0));saved.unindexed_resume=foreign
    f.sync:_persist('41',{last_local_position={book_id='41',chapter_uid='33',percent=50}})
    eq(saved.unindexed_resume,foreign,'a different account discarded the prior selection')
end)

test('local checkpoints record their owner independently of legacy recency',function()
    local f=fixture({}, {book_id='41'})
    local saved=f.values.books['41'];saved.recent_read_account='previous-owner'
    f.sync:_persist('41',{last_local_position={book_id='41',chapter_uid='33',percent=50}})
    eq(saved.last_local_account,f.sync:_account_key(),'new local position did not capture its account')
    eq(saved.recent_read_account,'previous-owner','local checkpoint changed legacy pending ownership')
    f.values.account={};f.sync:_persist('41',{last_local_position={book_id='41',chapter_uid='11',percent=20}})
    eq(saved.last_local_account,'','signed-out position inherited an older account')
end)

test('a login change cannot save a stale catalog-free selection',function()
    local f=fixture({}, {book_id='41',get_chapters=function() return nil end})
    local frame=assert(f.sync:begin_file_resume({allow_missing_catalog=true}))
    f.values.auth_epoch=1
    local point={book_id='41',chapter_uid='22',file_id=string.rep('a',64),raw_sha256=string.rep('b',64),
        basis='filtered_xhtml_utf16',upload_verified=false}
    eq(f.sync:finish_file_resume(frame,true,point),false,'a stale login session persisted a chapter')
    eq(f.values.books['41'].unindexed_resume,nil,'stale navigation changed the local chapter hint')
end)

test('file resume refreshes automatic comparison only after success and under its current scope',function()
    for _i,change in ipairs({'success','account','navigation','failure'}) do
        local f=fixture({});local pulls=0
        f.values.sync.pull_on_open=true
        f.sync._pull=function(_self,options) eq(options.manual,false,'file restore used manual write intent');pulls=pulls+1;return true end
        local frame=assert(f.sync:begin_file_resume())
        eq(pulls,0,'file resume compared before locating its source')
        assert(f.sync:finish_file_resume(frame,change~='failure'))
        if change=='account' then f.sync:on_account_changed()
        elseif change=='navigation' then f.sync:begin_local_navigation() end
        f.drain()
        eq(pulls,change=='success' and 1 or 0,'automatic file-resume comparison ignored its final state/scope')
    end
end)

test('file resume departure revokes queued writes and stale frames cannot finish',function()
    local callbacks={}
    local f=fixture({}, {run_online=function(_kind,callback) callbacks[#callbacks+1]=callback;return true end})
    f.values.sync.pull_on_open=false
    local local_position=assert(f.sync:capture_local())
    f.sync:_mark_verified('book','fixture',local_position,{})
    f.sync:_upload_snapshot(local_position,'before_file_resume',false)
    f.sync:begin_file_resume_departure();callbacks[1]()
    eq(#f.uploads,0,'old queued upload survived local file handoff')
    eq(f.sync.verified,false,'old file retained reporting permission')
    local frame=assert(f.sync:begin_file_resume())
    f.sync:on_account_changed()
    eq(f.sync:finish_file_resume(frame,true),false,'old account file-resume result committed')
end)

test("an acknowledgement without exact readback retains intent and stops automatic replay", function()
    for _i, result in ipairs({ { accepted = true }, { accepted = true, position_confirmed = true, acknowledged = false } }) do
        local f = fixture({ progress = 25, chapterUid = 22, chapterIdx = 2, chapterOffset = 150 })
        f.sync:on_reader_ready(); f.drain()
        local calls = 0
        f.sync.upload_position = function() calls = calls + 1; return true, result end
        local point = f.sync:capture_local()
        f.sync:_upload_snapshot(point, "test_unconfirmed", true)
        eq(f.sync.verified, false, "unconfirmed write revokes reporting permission")
        eq(f.values.books.book.last_uploaded_position, nil, "acknowledgement was recorded as confirmed")
        eq(f.values.books.book.pending_upload_position.chapter_offset, point.chapter_offset, "unconfirmed intent lost")
        eq(f.notifications[#f.notifications].code, "upload_unconfirmed", "clear unconfirmed message missing")
        f.document.page = 50; f.sync:on_page_update(); f.sync:on_close_document(); f.drain()
        eq(calls, 1, "close replayed unconfirmed write")
        eq(f.values.books.book.pending_upload_reason, "upload_readback_unconfirmed", "close discarded uncertain status")
    end
end)

test("delayed confirmation polls only reads and retains a newer page", function()
    local f = fixture({ progress = 25, chapterUid = 22, chapterIdx = 2, chapterOffset = 150 })
    f.sync:on_reader_ready(); f.drain()
    local writes, reads, receipt = 0, 0, {}
    f.sync.upload_position = function()
        writes = writes + 1
        return false, { acknowledged = true, error_kind = "confirmation_pending", confirmation = receipt }
    end
    f.sync.confirm_position = function(value)
        eq(value, receipt, "confirmation belongs to initial write")
        reads = reads + 1
        if reads == 1 then return false, { acknowledged = true, error_kind = "confirmation_pending", confirmation = receipt } end
        return true, { acknowledged = true, position_confirmed = true }
    end
    local point = f.sync:capture_local()
    f.sync:_upload_snapshot(point, "test_delayed", true)
    local available, why = f.sync:position_for_report("book")
    eq(available, nil, "periodic reporter crossed pending confirmation")
    eq(why, "progress_confirmation_pending", "pending reporting reason")
    f.step()
    f.document.page = 75; f.sync:on_page_update(); f.sync:checkpoint_local("newer_page")
    f.drain()
    eq(writes, 1, "confirmation resent a write")
    eq(reads, 2, "bounded read count")
    eq(f.values.books.book.last_uploaded_position.percent, point.percent, "receipt bound to newer page")
    eq(f.values.books.book.pending_upload_position.percent, 75, "old confirmation erased newer page")
    eq(f.sync.dirty, true, "new movement is no longer dirty")
end)

test("confirmation exhaustion and cancellation never dispatch another write", function()
    for _i, change in ipairs({ "exhaust", "suspend", "account", "recheck", "source" }) do
        local f = fixture({ progress = 25, chapterUid = 22, chapterIdx = 2, chapterOffset = 150 })
        f.sync:on_reader_ready(); f.drain()
        local writes, reads, receipt = 0, 0, {}
        f.sync.upload_position = function()
            writes = writes + 1
            return false, { acknowledged = true, error_kind = "confirmation_pending", confirmation = receipt }
        end
        f.sync.confirm_position = function()
            reads = reads + 1
            return false, { acknowledged = true, error_kind = "confirmation_pending", confirmation = receipt }
        end
        f.sync:_upload_snapshot(f.sync:capture_local(), "test_pending", true)
        if change == "suspend" then f.sync:on_suspend()
        elseif change == "account" then f.sync:on_account_changed()
        elseif change == "recheck" then f.sync:sync_now()
        elseif change == "source" then f.sync:begin_cloud_source_navigation() end
        f.drain()
        eq(writes, 1, "pending write replayed")
        eq(reads, change == "exhaust" and 2 or 0, "stale or unbounded confirmation read")
        eq(f.values.books.book.last_uploaded_position, nil, "unconfirmed callback committed")
    end
end)

test("an adjacent newer pending coordinate is not cleared by a tolerant receipt", function()
    local callbacks = {}
    local f = fixture({}, { run_online = function(_kind, callback) callbacks[#callbacks + 1] = callback; return true end })
    local point = f.sync:capture_local()
    f.sync:_upload_snapshot(point, "old", false)
    local pending = f.values.books.book.pending_upload_position
    pending.chapter_offset = pending.chapter_offset + 1
    callbacks[1]()
    eq(f.values.books.book.pending_upload_position, pending, "adjacent pending intent cleared")
    eq(f.values.books.book.last_uploaded_position.chapter_offset, point.chapter_offset, "receipt snapshot was mutated")
end)

test("fresh comparisons require exact coordinates for a prior unconfirmed write", function()
    for _i, mode in ipairs({ "adjacent", "missing_index", "same" }) do
        local remote = { progress = 25, chapterUid = 22, chapterIdx = 2, chapterOffset = mode == "adjacent" and 151 or 150 }
        if mode == "missing_index" then remote.chapterIdx = nil end
        local f = fixture(remote)
        f.values.sync.ask_on_conflict = false
        local point = f.sync:capture_local()
        f.values.books.book.pending_upload_position = point
        f.values.books.book.pending_upload_account = f.sync:_account_key()
        f.values.books.book.pending_upload_reason = "upload_readback_unconfirmed"
        f.sync:on_reader_ready(); f.drain()
        if mode == "same" then
            eq(#f.choices, 0, "matching exact readback needs no new decision")
            eq(f.values.books.book.pending_upload_position, nil, "matching cloud coordinate did not resolve pending intent")
        else
            eq(#f.choices, 1, "approximate comparison silently resolved unknown write")
            eq(f.values.books.book.pending_upload_position, point, "uncertain intent lost before explicit decision")
            eq(f.sync.verified, false, "uncertain comparison granted reporting permission")
        end
        eq(#f.uploads, 0, "read-only recheck replayed unknown write")
    end
end)

test("source snapshot becoming ready during confirmation does not resend an unchanged wire position", function()
    local source
    local f = fixture({}, { get_source_position = function() return source end })
    local point = f.sync:capture_local()
    f.sync:_mark_verified("book", "fixture", point, {})
    local writes, receipt = 0, {}
    f.sync.upload_position = function()
        writes = writes + 1
        return false, { acknowledged = true, error_kind = "confirmation_pending", confirmation = receipt }
    end
    f.sync.confirm_position = function()
        return true, { acknowledged = true, position_confirmed = true }
    end
    f.sync:_upload_snapshot(point, "unchanged", false)
    source = { book_id = "book", chapter_uid = "22", chapter_offset = 12345, upload_verified = false }
    f.drain()
    eq(f.sync.dirty, false, "new read-only metadata became a new cloud intent")
    f.sync:on_close_document(); f.drain()
    eq(writes, 1, "close resent the same wire position after source preparation")
end)

test('prepared source wire coordinates preserve local units and clear only their own intent',function()
    local source={book_id='book',chapter_uid='22',chapter_offset=10000,basis='filtered_xhtml_utf16',upload_verified=false,
        file_id=string.rep('a',64),raw_sha256=string.rep('b',64),book_version=1,render_path='chapter.xhtml'}
    local f=fixture({}, {get_source_position=function() return source end})
    local callback
    f.sync.prepare_upload=function(_position,ready) callback=ready;return true end
    local position=assert(f.sync:capture_local())
    f.sync:_mark_verified('book','fixture',position,{})
    local wire={book_id='book',chapter_uid='22',chapter_idx=2,chapter_offset=10000,percent=position.percent,summary='SOURCE_SUMMARY_CANARY'}
    local plan={position=wire,basis='filtered_xhtml_utf16',is_current=function() return true end}
    f.sync.upload_position=function(_book,sent,elapsed,grant)
        eq(sent.chapter_offset,10000,'dispatch uses source coordinate')
        eq(elapsed,0,'source position upload does not add duration')
        eq(grant,plan,'dispatch owns its fresh plan')
        return true,{acknowledged=true,position_confirmed=true}
    end
    f.sync:_upload_snapshot(position,'explicit_local_choice',true)
    eq(f.sync.uploading,true,'asynchronous preparation owns upload slot')
    eq(f.values.books.book.pending_upload_position.chapter_offset,position.chapter_offset,'pending keeps local projection')
    callback(plan)
    local saved=f.values.books.book
    eq(saved.last_uploaded_position.chapter_offset,10000,'uploaded record has actual wire coordinate')
    eq(saved.last_uploaded_position.wire_basis,'filtered_xhtml_utf16','persisted wire coordinate is labelled')
    eq(saved.last_uploaded_position.summary,nil,'source summary was persisted')
    eq(saved.pending_upload_position,nil,'matching original intent was not cleared')
    eq(f.sync.dirty,false,'unchanged source became dirty after upload')
    f.sync:_upload_snapshot(position,'explicit_local_choice',true)
    source.chapter_offset=10001
    f.sync:on_source_position_changed('ready',source)
    f.sync:checkpoint_local('new_source_point')
    callback(plan)
    eq(f.sync.dirty,true,'new same-page source point was lost')
    eq(f.values.books.book.pending_upload_position.source_position.chapter_offset,10001,'old confirmation cleared later source intent')
end)

test('late source preparation clears only an unchanged viewport intent',function()
    for _i,mode in ipairs({'unchanged','page_changed','layout_changed','unknown_layout','newer_pending','source_changed','navigation','account'}) do
        local source
        local f=fixture({}, {get_source_position=function() return source end,get_viewport_height=function() return 800 end})
        f.document.getXPointer=function(self) return '/body/p/text().'..tostring(self.page) end
        f.document.getCurrentPos=function() return 0 end
        f.document.getDocumentRenderingHash=function(self) return self.hash end
        f.document.hash=123;f.document.info={doc_height=8000}
        local point=assert(f.sync:capture_local());f.sync:_mark_verified('book','fixture',point,{})
        local ready
        f.sync.prepare_upload=function(_intent,callback) ready=callback;return true end
        local sends=0
        f.sync.upload_position=function()
            sends=sends+1
            if mode=='source_changed' then source.chapter_offset=10001 end
            return true,{acknowledged=true,position_confirmed=true}
        end
        f.sync:_upload_snapshot(point,'explicit_local_choice',true)
        eq(f.sync.uploading,true,mode..': source preparation not started')
        source={book_id='book',chapter_uid='22',chapter_offset=10000,basis='filtered_xhtml_utf16',upload_verified=false,
            file_id=string.rep('a',64),raw_sha256=string.rep('b',64),book_version=1,render_path='chapter.xhtml'}
        if mode=='page_changed' then f.document.page=26 elseif mode=='layout_changed' then f.document.hash=124
        elseif mode=='unknown_layout' then f.document.hash=nil
        elseif mode=='navigation' then f.sync:begin_local_navigation()
        elseif mode=='account' then f.values.account={user_vid='fixture-account-b'};f.sync:on_account_changed()
        elseif mode=='newer_pending' then
            local newer=assert(f.sync:capture_local());newer.chapter_offset=newer.chapter_offset+1
            f.values.books.book.pending_upload_position=newer
        end
        ready{position={book_id='book',chapter_uid='22',chapter_idx=2,chapter_offset=10000,percent=point.percent},
            source_position=source,basis='filtered_xhtml_utf16',is_current=function() return true end}
        eq(sends,(mode=='navigation' or mode=='account') and 0 or 1,mode..': unexpected dispatch count')
        local saved=f.values.books.book
        if mode=='unchanged' then
            eq(saved.pending_upload_position,nil,'unchanged source completion left a duplicate pending position')
            eq(f.sync.dirty,false,'unchanged source completion marked reading dirty')
        else
            eq(type(saved.pending_upload_position),'table',mode..': a newer or unverifiable position was cleared')
            if mode=='source_changed' then eq(saved.pending_upload_position.source_position.chapter_offset,10001,'new source point lost') end
        end
    end
end)

test('failed and closed source preparations never fall back to estimated uploads',function()
    for _i,mode in ipairs({'failed','closed','expired'}) do
        local f=fixture({})
        local callback
        f.sync.prepare_upload=function(_position,ready) callback=ready;return true end
        local position=assert(f.sync:capture_local())
        f.sync:_upload_snapshot(position,'source_test',false)
        if mode=='closed' then f.sync:on_close_document() end
        local plan
        if mode~='failed' then plan={position=position,is_current=function() return mode~='expired' end} end
        callback(plan,'source_position_unavailable')
        eq(#f.uploads,0,'source failure used old word-coordinate writer')
        eq(f.sync.uploading,false,'source failure retained upload ownership')
        eq(f.values.books.book.pending_upload_position~=nil,true,'source failure lost durable intent')
    end
end)

test('source comparison distinguishes one unit at identical percentages',function()
    local f=fixture({})
    f.sync.prepare_upload=function() end
    local position=assert(f.sync:capture_local())
    position.source_position={book_id='book',chapter_uid='22',chapter_offset=10000,basis='filtered_xhtml_utf16',upload_verified=false}
    local remote={book_id='book',chapter_uid=22,chapter_idx=2,chapter_offset=10001,percent=position.percent,
        has_chapter_offset=true,has_chapter_index=true}
    eq(f.sync:_compare_source(position,remote,chapters),'remote_ahead','one source unit was swallowed by percent tolerance')
    remote.chapter_offset=9999;eq(f.sync:_compare_source(position,remote,chapters),'local_ahead','source ordering was inverted')
    remote.chapter_offset=10000;eq(f.sync:_compare_source(position,remote,chapters),'same','equal source point differs')
    remote.chapter_idx=3;eq(f.sync:_compare_source(position,remote,chapters),nil,'conflicting chapter index accepted')
    remote.chapter_idx=2;remote.book_id='other';eq(f.sync:_compare_source(position,remote,chapters),nil,'foreign source position accepted')
    remote.book_id='book';position.source_position.basis='raw_txt_utf16'
    eq(f.sync:_compare_source(position,remote,chapters),nil,'TXT borrowed XHTML cloud semantics')
    remote.source='web'
    eq(f.sync:_compare_source(position,remote,chapters),'same','validated raw TXT comparison was not enabled')
    remote.chapter_offset=10001
    eq(f.sync:_compare_source(position,remote,chapters),'remote_ahead','raw UTF16 one-unit movement was lost')
    remote.source='gateway'
    eq(f.sync:_compare_source(position,remote,chapters),nil,'gateway coordinates became raw TXT without proof')
end)

test('source progress keeps server percentages and compares exact coordinates',function()
    local source={book_id='book',chapter_uid='22',chapter_offset=10000,basis='filtered_xhtml_utf16',upload_verified=false}
    local f=fixture({bookId='book',progress=37,chapterUid=22,chapterIdx=2,chapterOffset=10001,summary='SOURCE_SUMMARY_CANARY'},
        {get_source_position=function() return source end})
    f.sync.prepare_upload=function() end
    local remote=f.sync:_fetch_remote('book',chapters)
    eq(remote.percent,37,'source offset was divided by catalog words to invent a percent')
    eq(remote.chapter_offset,10001,'remote source offset was clamped to word count')
    eq(remote.summary,nil,'remote source text entered position checkpoint')
    local position=assert(f.sync:capture_local());position.percent=37
    f.sync:_resolve(position,remote,{book_id='book',book=f.values.books.book,chapters=chapters},{manual=true})
    eq(f.sync.state,'awaiting_choice','same percent swallowed a one-unit source difference')
    eq(#f.choices,1,'source difference did not reach the normal choice dialog')
    local applied
    f.sync.apply_source_remote=function(value) applied=value;return true end
    f.choices[1].use_remote()
    eq(applied.chapter_offset,10001,'cloud choice did not use original source offset')
    eq(#f.jumps,0,'cloud choice fell back to a word fraction')
end)

test('read-only source navigation and normal sync choices keep separate reporting gates',function()
    local f=fixture({})
    f.sync.prepare_upload=function() end
    local point={book_id='book',chapter_uid='22',chapter_offset=10000,basis='filtered_xhtml_utf16',upload_verified=false}
    f.sync.current_source_target=function() return point end
    f.sync.verified=true
    eq(f.sync:accept_cloud_source_target(point,false,nil,f.sync:capture_cloud_choice()),true,'read-only source target was rejected')
    eq(f.sync.verified,false,'read-only location tool granted reporting authority')
    eq(f.sync:accept_cloud_source_target(point,true,nil,f.sync:capture_cloud_choice()),true,'normal cloud sync choice was rejected')
    eq(f.sync.verified,true,'normal source choice did not finish its sync decision')
    eq(f.sync.local_position.source_position.upload_verified,false,'sync choice flipped source metadata upload flag')
end)

test('imported cloud viewing preserves pending local intent and never verifies upload',function()
    local id='CB_SyntheticReading'
    local f=fixture({}, {book_id=id})
    local point={book_id=id,chapter_uid='22',chapter_offset=10000,basis='filtered_xhtml_utf16',upload_verified=false,
        file_id=string.rep('a',64),raw_sha256=string.rep('b',64)}
    f.sync.current_source_target=function() return point end
    f.sync.prepare_upload=function() error('viewing dispatched an upload') end
    local original={book_id=id,chapter_uid='11',chapter_offset=20,percent=3}
    f.values.books[id].pending_upload_position=original
    f.values.books[id].pending_upload_reason='synthetic_pending'
    f.sync.verified=true
    eq(f.sync:accept_cloud_source_target(point,true),true,'imported read-only cloud target rejected')
    eq(f.sync.verified,false,'imported viewing granted upload permission')
    eq(f.values.books[id].pending_upload_position,original,'imported viewing discarded local intent')
    eq(f.values.books[id].pending_upload_reason,'synthetic_pending','imported viewing changed pending reason')
    local hint=assert(f.values.books[id].cb_cloud_view_resume)
    eq(hint.chapter_uid,'22','cloud view did not remember the viewed chapter')
    f.sync.current_book_id=id;f.sync.checkpoint_account=f.sync:_account_key()
    f.sync.dirty=true;f.sync:checkpoint_local('synthetic_flush')
    eq(f.values.books[id].pending_upload_position,original,'provisional cloud view replaced the earlier pending point')
    eq(f.sync.dirty,false,'cloud reflow was treated as a fresh page turn')
    point.chapter_offset=10001;f.sync.dirty=true;f.sync:checkpoint_local('synthetic_user_move')
    eq(f.sync.cb_cloud_view_target,nil,'actual movement retained the provisional cloud guard')
    eq(f.values.books[id].pending_upload_reason,'synthetic_user_move','actual movement failed to checkpoint')
    f.values.books[id].pending_upload_position=original
    f.sync:_persist(id,{last_local_position={book_id=id,chapter_uid='22'}})
    eq(f.values.books[id].cb_cloud_view_resume.chapter_uid,'22','same-chapter position erased the cloud view')
    f.sync:_persist(id,{last_local_position={book_id=id,chapter_uid='23'}})
    eq(f.values.books[id].cb_cloud_view_resume,nil,'new chapter kept a stale cloud view')
    eq(f.values.books[id].pending_upload_position.chapter_uid,'11','local checkpoint discarded prior pending intent')
end)

test('closed source plan survives document generation but releases on terminal confirmation',function()
    local source={book_id='book',chapter_uid='22',chapter_offset=10000,basis='filtered_xhtml_utf16',upload_verified=false,
        file_id=string.rep('a',64),raw_sha256=string.rep('b',64),book_version=1,render_path='chapter.xhtml'}
    local f=fixture({}, {get_source_position=function() return source end})
    f.sync.prepare_upload=function() error('closed document used live preparation') end
    local token,ready={},nil
    f.sync.freeze_close=function(position) eq(position.source_position.chapter_offset,10000,'close did not freeze source');return token end
    f.sync.prepare_closed=function(value,_position,callback) eq(value,token,'close lost opaque token');ready=callback;return true end
    local position=assert(f.sync:capture_local())
    f.sync:_mark_verified('book','fixture',position,{})
    f.sync.dirty=true
    local captured,frozen=f.sync:prepare_close(source)
    eq(captured,token,'eligible close did not freeze')
    f.sync:on_close_document(source,captured,frozen)
    eq(f.sync.uploading,true,'close did not retain asynchronous work')
    local released=0
    local plan={position={book_id='book',chapter_uid='22',chapter_idx=2,chapter_offset=10000,percent=position.percent},
        basis='filtered_xhtml_utf16',source_position=source,detached=true,is_current=function() return true end,
        release=function() released=released+1 end}
    ready(plan)
    eq(#f.uploads,1,'closed generation rejected detached source plan')
    eq(released,1,'confirmed close retained detached plan')
    eq(f.sync.verified,false,'close reactivated closed reader')
    eq(f.values.books.book.last_uploaded_position.chapter_offset,10000,'close wrote old projection')
    eq(f.values.books.book.pending_upload_position,nil,'closed acknowledgement did not clear own intent')
end)

test('superseded dispatch acknowledgement cannot clear a newer pending record',function()
    local f=fixture({})
    local finished,released=0,0
    f.sync.source_dispatch={pending=function() return false end,begin=function() return {} end,
        owns=function() return true end,finish=function() finished=finished+1;return false end}
    f.sync.prepare_upload=function(position,ready)
        ready{position=position,is_current=function() return true end,release=function() released=released+1 end}
    end
    f.sync.upload_position=function(_id,_position,_seconds,plan)
        eq(plan.before_send(),true,'source dispatch did not start')
        return true,{acknowledged=true,position_confirmed=true}
    end
    local position=assert(f.sync:capture_local())
    f.sync:_mark_verified('book','fixture',position,{})
    f.sync:_upload_snapshot(position,'explicit_local_choice',false)
    eq(finished,1,'terminal result did not check dispatch ownership')
    eq(released,1,'superseded plan was retained')
    eq(f.values.books.book.last_uploaded_position,nil,'superseded result was saved as uploaded')
    eq(f.values.books.book.pending_upload_position~=nil,true,'superseded result cleared pending intent')
end)

test('source dispatch interruption keeps journal and blocks replay until explicit comparison',function()
    local source={book_id='book',chapter_uid='22',chapter_offset=10000,basis='filtered_xhtml_utf16',upload_verified=false,
        file_id=string.rep('a',64),raw_sha256=string.rep('b',64),book_version=1,render_path='chapter.xhtml'}
    local f=fixture({}, {get_source_position=function() return source end})
    local journal=require('weread.lib.source_dispatch'):new{settings=f.sync.settings,nonce=function() return string.rep('a',32) end}
    f.sync.source_dispatch=journal
    f.sync.prepare_upload=function(position,callback)
        callback{position={book_id='book',chapter_uid='22',chapter_idx=2,chapter_offset=10000,percent=position.percent},
            source_position=source,basis='filtered_xhtml_utf16',is_current=function() return true end}
    end
    local sends=0
    f.sync.upload_position=function(_book,_position,_elapsed,plan)
        eq(plan.before_send(),true,'dispatch did not reserve before first HTTP')
        eq(plan.before_send(),true,'same dispatch could not check before second HTTP')
        sends=sends+1;f.sync:on_network_disconnected()
        return false,{error_kind='unconfirmed',report_attempted=true}
    end
    local position=assert(f.sync:capture_local())
    f.sync:_mark_verified('book','fixture',position,{})
    f.sync:_upload_snapshot(position,'explicit_local_choice',true)
    eq(journal:pending('book'),true,'interrupted generation lost journal')
    f.sync:_upload_snapshot(position,'document_close',false)
    eq(sends,1,'interrupted dispatch was replayed on close')
    f.sync.verified=true
    local value,why=f.sync:position_for_report('book')
    eq(value,nil,'unresolved dispatch granted periodic position')
    eq(why,'progress_confirmation_pending','journal did not explain reporting pause')
    local remote={book_id='book',chapter_uid=22,chapter_idx=2,chapter_offset=10000,percent=position.percent,
        has_chapter_offset=true,has_chapter_index=true}
    f.sync:_resolve(position,remote,{book_id='book',book=f.values.books.book,chapters=chapters},{manual=true})
    eq(journal:pending('book'),false,'exact read-only comparison did not retire uncertainty')
    eq(sends,1,'read-only comparison resent a write')
end)

test('native asynchronous dispatch bypasses Web sender and journal and preserves later intent',function()
    for _i,mode in ipairs({'confirmed','unknown','newer','readonly','save_failure','readonly_save_failure','notify_failure'}) do
        local source={book_id='book',chapter_uid='22',chapter_offset=10001,basis='raw_txt_utf16',upload_verified=false,
            file_id=string.rep('a',64),raw_sha256=string.rep('b',64),book_version=7,render_path='OEBPS/text/chapter.xhtml'}
        local f=fixture({}, {get_source_position=function() return source end})
        local point=assert(f.sync:capture_local())
        local remote={book_id='book',chapter_uid=22,chapter_idx=2,chapter_offset=10000,raw_percent=20,percent=20,
            source='web',has_chapter_offset=true,has_chapter_index=true}
        local delivered,sends,releases=nil,0,0
        local plan={transport='native_position',basis='raw_txt_utf16',source_position=source,is_current=function() return true end,
            position={book_id='book',chapter_uid='22',chapter_idx=2,chapter_offset=10001,percent=point.percent,summary='RAW_SUMMARY_CANARY'},
            release=function() releases=releases+1 end,
            dispatch=function(cb) sends=sends+1;delivered=cb;return true end}
        f.sync.source_dispatch={pending=function() return false end,begin=function() error('native entered Web journal') end}
        f.sync.upload_position=function() error('native entered Web sender') end
        f.sync.prepare_upload=function(intent,ready)
            eq(intent.native_position_only,true,'native route did not distinguish time reporting')
            eq(intent.expected_remote.chapter_offset,10000,'cloud decision was not pinned')
            ready(plan);return true
        end
        f.sync:_mark_verified('book','fixture',point,remote)
        f.sync:_upload_snapshot(point,'explicit_local_choice',true)
        eq(f.sync.uploading,true,'native async slot closed before result')
        eq(sends,1,'native dispatcher did not start exactly once')
        eq(f.values.books.book.last_uploaded_position,nil,'preparation claimed a completed upload')
        if mode=='newer' then
            source.chapter_offset=10002;f.sync:on_source_position_changed('ready',source);f.sync:checkpoint_local('later')
        end
        local save_failure=mode=='save_failure' or mode=='readonly_save_failure' or mode=='notify_failure'
        if save_failure then
            f.sync.settings.patch_reading_state=function() return false,'synthetic full disk' end
            f.sync.interval.cycle={scope=f.sync:_scope(),minutes=1}
            f.sync.interval.task=function() error('stale timer fired') end
            if mode=='notify_failure' then f.sync.notify=function() error('synthetic notice failure') end end
        end
        local accepted=mode~='unknown'
        local readonly=mode=='readonly' or mode=='readonly_save_failure'
        local returned,save_error=pcall(delivered,true,accepted,{acknowledged=not readonly and accepted,position_confirmed=accepted,
            read_only_confirmation=readonly,report_attempted=not readonly,
            error_kind=not accepted and 'unconfirmed' or nil,error=not accepted and 'upload_readback_unconfirmed' or nil})
        eq(returned,not save_failure,'local commit failure must prevent the sender accepting its durable receipt')
        if save_failure then eq(save_error,'native_position/local_save_failed','storage details escaped callback boundary') end
        eq(f.sync.uploading,false,'native completion retained upload slot')
        eq(releases,1,'native lease was not released')
        if save_failure then
            eq(f.sync.verified,false,'failed local save retained sync authority')
            eq(f.sync.state,'error','failed local save stayed uploading')
            eq(f.sync.dirty,true,'failed local save lost local intent')
            eq(f.sync.interval.cycle,nil,'failed local save retained timer cycle')
            eq(f.sync.interval.task,nil,'failed local save retained scheduled timer')
            eq(f.values.books.book.last_uploaded_position,nil,'failed save claimed cached success')
            eq(f.values.books.book.pending_upload_position.source_position.chapter_offset,10001,'failed save erased pending intent')
            if mode~='notify_failure' then
                eq(f.notifications[#f.notifications].code,'upload_local_save_failed','storage failure lacked a recovery notice')
                eq(f.notifications[#f.notifications].data.acknowledged,not readonly,'notice invented a data acknowledgement')
            end
        elseif mode=='unknown' then
            eq(f.values.books.book.pending_upload_reason,'upload_readback_unconfirmed','unknown dispatch lost durable intent')
            eq(f.sync.verified,false,'unknown native result granted automatic synchronization')
        elseif mode=='newer' then
            eq(f.values.books.book.pending_upload_position.source_position.chapter_offset,10002,'old completion erased a newer source point')
            eq(f.sync.dirty,true,'new native source became clean')
        else
            eq(f.values.books.book.last_uploaded_position.wire_basis,'raw_txt_utf16','native coordinate basis was lost')
            eq(f.values.books.book.last_uploaded_position.summary,nil,'native summary persisted in checkpoint')
            eq(f.values.books.book.pending_upload_position,nil,'completed own native intent remained pending')
        end
    end
end)

test('raw close freezes cloud decision and finishes asynchronously after reader generation closes',function()
    local source={book_id='book',chapter_uid='22',chapter_offset=10001,basis='raw_txt_utf16',upload_verified=false,
        file_id=string.rep('a',64),raw_sha256=string.rep('b',64),book_version=7,render_path='OEBPS/text/chapter.xhtml'}
    local f=fixture({}, {get_source_position=function() return source end})
    local position=assert(f.sync:capture_local())
    local remote={book_id='book',chapter_uid=22,chapter_idx=2,chapter_offset=10000,raw_percent=20,percent=20,
        source='web',has_chapter_offset=true,has_chapter_index=true}
    local frozen,ready,done;local token={};local sends,releases=0,0
    f.sync.freeze_close=function(intent) frozen=intent;return token end
    f.sync.prepare_closed=function(receipt,intent,callback)
        eq(receipt,token,'raw close lost opaque token');eq(intent.native_position_only,nil,'route flag entered saved position')
        eq(intent.expected_remote,nil,'cloud decision entered saved position');ready=callback;return true
    end
    f.sync.prepare_upload=function() error('closed raw point used live document') end
    f.sync.upload_position=function() error('closed raw point used Web sender') end
    f.sync:_mark_verified('book','fixture',position,remote);f.sync.dirty=true
    local captured,closed=f.sync:prepare_close(source)
    eq(frozen.native_position_only,true,'close did not opt into native-only route')
    eq(frozen.expected_remote.chapter_offset,10000,'close lost last cloud decision')
    f.sync.remote_position.chapter_offset=999
    eq(frozen.expected_remote.chapter_offset,10000,'later decision mutated close snapshot')
    f.sync:on_close_document(source,captured,closed)
    ready{position={book_id='book',chapter_uid='22',chapter_idx=2,chapter_offset=10001,percent=position.percent},
        basis='raw_txt_utf16',transport='native_position',source_position=source,detached=true,is_current=function() return true end,
        dispatch=function(cb) sends=sends+1;done=cb;return true end,release=function() releases=releases+1 end}
    eq(sends,1,'closed native generation did not dispatch');eq(f.sync.uploading,true,'async close ended early')
    done(true,true,{acknowledged=true,position_confirmed=true})
    eq(releases,1,'closed raw receipt leaked');eq(f.sync.verified,false,'closed completion reactivated reader')
    eq(f.values.books.book.last_uploaded_position.wire_basis,'raw_txt_utf16','closed raw basis was lost')
    eq(f.values.books.book.pending_upload_position,nil,'closed confirmed raw point retained its intent')
end)
test('failed close freezing retains intent without trying live preparation after stop',function()
    local f=fixture({});local position=assert(f.sync:capture_local())
    f.sync.freeze_close=function() return nil end
    f.sync.prepare_upload=function() error('failed freeze touched stopped live source') end
    f.sync:_mark_verified('book','fixture',position,{});f.sync.dirty=true
    local token,closed=f.sync:prepare_close()
    f.sync:on_close_document(nil,token,closed)
    eq(f.sync.uploading==true,false,'failed freeze started upload')
    eq(f.values.books.book.pending_upload_position~=nil,true,'failed freeze discarded local intent')
end)

test('native review preserves current intent and requires a fresh choice with prompts disabled',function()
    for _i,choice in ipairs({'local','cloud'}) do
        local f=fixture({bookId='book',progress=50,chapterUid=33,chapterIdx=3,chapterOffset=100})
        f.values.sync.pull_on_open=false;f.values.sync.ask_on_conflict=false
        f.sync:on_reader_ready();f.drain()
        local old=assert(f.sync:capture_local());f.sync:_mark_verified('book','fixture',old,{})
        f.sync.dirty=true;f.sync:checkpoint_local('older_pending')
        f.document.page=40;f.sync:begin_native_review()
        eq(f.values.books.book.pending_upload_position.percent,40,'review erased new movement')
        eq(f.sync.verified,false,'review retained old sender authority')
        eq(#f.uploads,0,'begin review sent a request')
        assert(f.sync:compare_after_native_review());f.drain()
        eq(#f.choices,1,'review reused automatic keep-local policy')
        eq(#f.uploads,0,'archive comparison sent before new choice')
        eq(f.values.books.book.pending_upload_position.percent,40,'comparison erased current local intent')
        if choice=='local' then f.choices[1].keep_local();eq(#f.uploads,1,'new explicit local choice could not sync')
        else f.choices[1].use_remote();eq(#f.uploads,0,'cloud choice sent a write') end
    end
end)

test('raw TXT cloud choice accepts only the applied held source and keeps source units',function()
    local point={book_id='41',chapter_uid='22',chapter_offset=1200,file_id=string.rep('a',64),book_version=7,
        raw_sha256=string.rep('b',64),render_path='OEBPS/text/chapter.xhtml',basis='raw_txt_utf16',upload_verified=false}
    local f=fixture({}, {get_source_position=function() return point end})
    f.sync.prepare_upload=function() error('cloud choice dispatched local upload') end
    f.sync.current_source_target=function() return point end
    f.sync.get_chapters=function(book) assert(type(book)=='table');return chapters end
    f.sync.detect_book=function() return '41' end;f.values.books['41']=f.values.books.book;f.values.books['41'].book_id='41'
    f.sync.current_book_id='41';f.sync.dirty=true;f.sync:checkpoint_local('pending_before_cloud')
    local wrong={};for k,v in pairs(point) do wrong[k]=v end;wrong.basis='unknown'
    eq(f.sync:accept_cloud_source_target(wrong,true),false,'unknown source unit accepted')
    wrong.basis='raw_txt_utf16';wrong.chapter_offset=1201
    eq(f.sync:accept_cloud_source_target(wrong,true),false,'wrong applied TXT target accepted')
    local remote={book_id='41',chapter_uid='22',chapter_offset=1200,percent=25,raw_sha256=point.raw_sha256,raw_bytes=2000,basis='raw_txt_utf16',upload_verified=false}
    eq(f.sync:accept_cloud_source_target(point,true),false,'local TXT target gained cloud authority without a checked remote')
    eq(f.sync:accept_cloud_source_target(point,true,remote,f.sync:capture_cloud_choice()),true,'exact applied TXT target rejected')
    eq(f.sync.verified,true,'explicit raw cloud choice did not complete verification')
    eq(f.sync.source_local_anchor.basis,'raw_txt_utf16','TXT source basis replaced')
    eq(f.sync.source_local_anchor.chapter_offset,1200,'TXT source point replaced by local proportional point')
    eq(f.values.books['41'].pending_upload_position,nil,'applied cloud choice retained old local intent')
    eq(#f.uploads,0,'cloud choice posted a position')
end)

test('offline EPUB cancellation is durable across same-page checkpoints and background sends',function()
    local online=false
    local id='41'
    local offset=1234
    local function source()
        return {book_id=id,chapter_uid='22',chapter_offset=offset,basis='filtered_xhtml_utf16',upload_verified=false,
            file_id=string.rep('a',64),raw_sha256=string.rep('b',64),book_version=2,render_path='chapter.xhtml'}
    end
    local f=fixture({}, {book_id=id,is_online=function() return online end,get_source_position=source})
    f.values.account.user_vid='900000'
    local sync=f.sync
    local account=sync:_account_key()
    local saved=f.values.books[id]
    sync.source_dispatch={pending=function() return false end}
    sync.settings.account_state_scope=function() return account end
    sync.settings.patch_reading_state=function(_,_,patch,_,expected)
        if expected and not expected(saved) then return false,'reading state changed' end
        if patch.pending_upload_position~=nil and patch.unsent_local_position==nil then saved.unsent_local_position=nil end
        for key,value in pairs(patch) do saved[key]=value~=false and value or nil end
        return true
    end
    sync.current_book_id=id
    eq(sync:checkpoint_local('offline_open')~=nil,true,'pre-movement reading checkpoint')
    eq(saved.unsent_local_position,nil,'opening a book created an unsent change')
    f.document.page=26
    sync:on_page_update()
    local staged=assert(sync:checkpoint_local('suspend'))
    eq(saved.unsent_local_position~=nil,true,'offline EPUB movement created no unsent proof')
    local queued=assert(saved.unsent_local_position)
    local vid=f.values.account.user_vid
    local auth={vid=vid}
    sync.settings.auth_scope_matches=function(_,scope) return scope==auth end
    sync.settings.get_book=function() return saved end
    local owner={settings=sync.settings,library_db={accountKey=function() return account end}}
    local queue=require('weread.lib.pending_reading_positions')
    local row={kind='pending',book_id=id,checkpoint_cancel_id=queued.id}
    eq(queue.cancel_checkpoint(owner,auth,row,function() return true end),'cancelled','cancel did not commit')
    eq(saved.last_local_position.chapter_offset,staged.chapter_offset,'cancel replaced the reading page')
    eq(saved.pending_upload_position,nil,'cancel kept the pending payload')
    eq(saved.unsent_local_position,nil,'cancel kept the unsent proof')
    eq(queue.cancel_checkpoint(owner,auth,row,function() return true end),'changed','old action cancelled twice')
    sync.dirty=true
    sync:checkpoint_local('document_close')
    eq(saved.pending_upload_position,nil,'same-page close requeued cancellation')
    f.values.sync.pull_on_open=false
    sync:on_reader_ready();f.drain()
    sync.dirty=true
    sync:checkpoint_local('auto_checkpoint')
    eq(saved.pending_upload_position,nil,'same-page reopen requeued cancellation')
    online=true
    eq(sync:_upload_snapshot(staged,'interval',false),false,'background path transmitted cancelled page')
    eq(sync:_upload_snapshot(staged,'explicit_local_choice',true),false,'pre-cancel choice transmitted cancelled page')
    eq(#f.uploads,0,'a cancelled point reached the wire')
    online=false
    offset=offset+40;f.document.page=28
    sync:on_page_update();sync:checkpoint_local('suspend')
    eq(saved.unsent_local_position and saved.unsent_local_position.id~=queued.id,true,'new movement did not queue a fresh intent')
    eq(queue.cancel_checkpoint(owner,auth,row,function() return true end),'changed','old menu erased the newer page')
    offset=1234;f.document.page=26;online=true
    local deliberate=assert(sync:capture_local())
    eq(sync:_upload_snapshot(deliberate,'explicit_local_choice',true,nil,nil,nil,nil,queued.id),true,
        'new explicit comparison could not sync the cancelled page')
    eq(#f.uploads,1,'explicit same-page sync did not reach the sender')
end)

local function prepare_checkpoint_fixture(f)
    local id,sync=f.source.book_id,f.sync
    f.values.account.user_vid='900000'
    local account=sync:_account_key()
    local saved=f.values.books[id]
    saved.pending_upload_position,saved.pending_upload_reason,saved.pending_upload_account=nil,nil,nil
    sync.dirty=false
    f.online=false
    sync.is_online=function() return f.online end
    sync.settings.account_state_scope=function() return account end
    sync.settings.patch_reading_state=function(_,book_id,patch,_,expected)
        assert(book_id==id)
        if expected and not expected(saved) then return false,'reading state changed' end
        if patch.pending_upload_position~=nil and patch.unsent_local_position==nil then saved.unsent_local_position=nil end
        for key,value in pairs(patch) do saved[key]=value~=false and value or nil end
        return true
    end
    local auth={vid=f.values.account.user_vid}
    sync.settings.auth_scope_matches=function(_,scope) return scope==auth end
    sync.settings.get_book=function() return saved end
    local owner={settings=sync.settings,library_db={accountKey=function() return account end}}
    local pending=require('weread.lib.pending_reading_positions')
    function f:cancel_checkpoint(token)
        return pending.cancel_checkpoint(owner,auth,{kind='pending',book_id=id,checkpoint_cancel_id=token},
            function() return true end)
    end
    return f,saved
end

local function cb_checkpoint_fixture(cloud_state)
    return prepare_checkpoint_fixture(cloud_state=='unstarted' and cb_first_fixture() or cb_manual_fixture())
end

test('imported EPUB cancellation stays local and rejects stale, legacy and non-EPUB intent',function()
    local f,saved=cb_checkpoint_fixture()
    local sync,id=f.sync,f.source.book_id
    sync:on_source_position_changed('ready',f.source)
    sync:checkpoint_local('offline_open')
    eq(saved.unsent_local_position,nil,'opening an imported book created an intent')
    local starting=saved.last_local_position
    f.source.chapter_offset=151
    sync:on_source_position_changed('ready',f.source)
    local first=assert(sync:checkpoint_local('suspend'))
    eq(require('weread.lib.progress_readback').same_wire_position(starting,first),true,
        'source movement fixture changed the coarse EPUB position')
    local token=assert(saved.unsent_local_position).id
    eq(f:cancel_checkpoint(token),'cancelled','exact, unsent CB position could not be cancelled')
    eq(saved.last_local_position.source_position.chapter_offset,151,'cancellation changed local source position')
    eq(saved.pending_upload_position,nil,'cancellation left an upload payload')
    sync.dirty=true
    sync:checkpoint_local('document_close')
    eq(saved.pending_upload_position,nil,'same-page checkpoint recreated cancelled intent')
    f.online=true
    sync.remote_position=assert(sync:_fetch_remote(id,chapters))
    sync.checkpoint_account=sync:_account_key()
    sync.verified=true
    eq(sync:position_for_report(id),nil,'cancelled CB position was eligible for reading-time reporting')
    eq(sync:_upload_snapshot(first,'explicit_local_choice',true),false,'an old position choice could upload')
    eq(f.prepares,0,'cancelled CB position entered preparation')
    f.online=false
    f.source.chapter_offset=152
    sync:on_source_position_changed('ready',f.source)
    sync:checkpoint_local('suspend')
    local next_token=assert(saved.unsent_local_position).id
    eq(next_token~=token,true,'new exact offset did not queue a fresh CB intent')
    eq(f:cancel_checkpoint(token),'changed','old menu could erase recent CB navigation')
    eq(f:cancel_checkpoint(next_token),'cancelled')

    -- An approximate position can stay unchanged even across original chapters.
    local approximate=assert(sync:capture_local())
    f.source.chapter_uid='33'
    sync:on_source_position_changed('ready',f.source)
    local other_chapter=assert(sync:checkpoint_local('suspend'))
    eq(require('weread.lib.progress_readback').same_wire_position(approximate,other_chapter),true)
    local other_token=assert(saved.unsent_local_position).id
    eq(other_token~=next_token,true,'a different original chapter reused the previous cancellation')
    eq(f:cancel_checkpoint(other_token),'cancelled')

    f.source.basis='raw_txt_utf16';f.source.chapter_offset=153;f.document.page=26
    sync:on_source_position_changed('ready',f.source)
    sync:checkpoint_local('suspend')
    eq(saved.pending_upload_position.source_position.basis,'raw_txt_utf16','TXT checkpoint was lost')
    eq(saved.unsent_local_position,nil,'TXT checkpoint without source-view proof gained cancellation authority')
    eq(f:cancel_checkpoint(next_token),'changed')
    f.source.basis='filtered_xhtml_utf16';f.source.chapter_offset=154;f.document.page=27
    sync:on_source_position_changed('ready',f.source)
    sync:checkpoint_local('suspend')
    eq(saved.pending_upload_position.source_position.basis,'filtered_xhtml_utf16','checkpoint did not advance')
    eq(saved.unsent_local_position,nil,'a legacy checkpoint acquired cancellation authority')
end)

local function raw_checkpoint_fixture(imported)
    local f,saved
    if imported then f,saved=cb_checkpoint_fixture()
    else f,saved=prepare_checkpoint_fixture(first_fixture());f.sync.source_dispatch={pending=function() return false end} end
    f.source.basis='raw_txt_utf16'
    f.document.getXPointer=function(doc) return 'raw-view-'..doc.page end
    f.document.getCurrentPos=function(doc) return doc.page*50 end
    f.document.getDocumentRenderingHash=function() return 1234 end
    f.document.info={doc_height=8000}
    f.sync.get_viewport_height=function() return 800 end
    f.sync:on_source_position_changed('ready',f.source)
    assert(f.sync:checkpoint_local('offline_open'))
    f.document.page=26;f.source.chapter_offset=151
    f.sync:on_page_update()
    local position=assert(f.sync:checkpoint_local('suspend'))
    assert(require('weread.lib.source_view').matches_point(position.source_view,f.sync:_account_key(),position.source_position))
    return f,saved,position
end

test('TXT intent stays unsent only with exact account-bound viewport proof',function()
    for _,imported in ipairs({false,true}) do
        local f,saved,position=raw_checkpoint_fixture(imported)
        local sync,id=f.sync,f.source.book_id
        local token=assert(saved.unsent_local_position,'raw TXT movement did not queue an intent').id
        sync.now=function() return position.captured_at+1 end
        sync:checkpoint_local('document_close')
        eq(saved.unsent_local_position.id,token,'capturing the same page again invalidated the unsent proof')
        local read_source=sync.get_source_position
        sync.get_source_position=function() return nil end
        sync:checkpoint_local('save_settings')
        eq(saved.unsent_local_position.id,token,'a provisional local save erased the previously confirmed unsent point')
        eq(saved.pending_upload_position.source_position.chapter_offset,151)
        sync.get_source_position=read_source
        sync:checkpoint_local('save_settings')
        local proof=saved.pending_upload_position.source_view
        saved.pending_upload_position.source_view=nil
        eq(f:cancel_checkpoint(token),'changed','cancellation accepted a raw point without a verified viewport')
        saved.pending_upload_position.source_view=proof
        saved.source_dispatch={account=sync:_account_key()}
        eq(f:cancel_checkpoint(token),'changed','cancellation erased an existing dispatch')
        eq(saved.source_dispatch.account,sync:_account_key())
        saved.source_dispatch=nil
        eq(f:cancel_checkpoint(token),'cancelled')
        eq(saved.last_local_position.source_position.chapter_offset,151)
        eq(saved.pending_upload_position,nil)

        sync.get_source_position=function() return nil end
        sync.dirty=true
        local provisional=assert(sync:checkpoint_local('save_settings'))
        eq(saved.pending_upload_position,nil,'unresolved source requeued the cancelled point')
        f.online=true
        eq(sync:_upload_snapshot(provisional,'interval',false),false,'an estimated position reached upload')
        sync.verified=true
        if imported then sync.remote_position=assert(sync:_fetch_remote(id,chapters)) end
        sync.checkpoint_account=sync:_account_key()
        eq(sync:position_for_report(id),nil,'an estimated cancelled position reached the time reporter')
        sync.get_source_position=read_source
        eq(sync:position_for_report(id),nil,'a cancelled TXT position reached the time reporter')
        eq(sync:_upload_snapshot(position,'explicit_local_choice',true),false,'an old choice reached upload')
        f.online=false

        -- The next raw character can be distinct even at the same coarse page position.
        f.source.chapter_offset=152
        sync:on_source_position_changed('ready',f.source)
        local moved=assert(sync:checkpoint_local('suspend'))
        eq(require('weread.lib.progress_readback').same_wire_position(position,moved),true)
        local advanced=assert(saved.unsent_local_position,'a new raw point did not queue a new intent')
        eq(advanced.page.source.chapter_offset,152)
        eq(advanced.id~=token,true)
        eq(f:cancel_checkpoint(token),'changed','an old menu erased the advanced raw position')
    end
end)

test('cancelled ordinary TXT first sync requires a new explicit comparison',function()
    local f,saved=raw_checkpoint_fixture(false)
    local token=assert(saved.unsent_local_position).id
    f.online=true
    assert(f.sync:sync_now());f.drain()
    local before=assert(f.choices[1])
    eq(before.initialize_cloud,true)
    eq(f:cancel_checkpoint(token),'cancelled')
    before.initialize();eq(f.prepared,nil,'old first-sync choice prepared a TXT write')
    assert(f.sync:sync_now());f.drain()
    local after=assert(f.choices[2])
    after.initialize()
    eq(type(f.prepared),'function','fresh first-sync choice could not prepare native TXT sync')
    eq(f.intent.source_position.chapter_offset,151)
    eq(saved.cancelled_local_position,nil)
    eq(saved.unsent_local_position,nil)
    eq(#f.uploads,0,'first-sync preparation dispatched outside the native service')
end)

test('cancelled imported TXT can sync only after a fresh explicit local choice',function()
    local f,saved=raw_checkpoint_fixture(true)
    local token=assert(saved.unsent_local_position).id
    f.online=true
    assert(f.sync:sync_now());f.drain()
    local before=assert(f.choices[1])
    eq(f:cancel_checkpoint(token),'cancelled')
    before.keep_local();eq(f.prepares,0,'old choice prepared a TXT write')
    assert(f.sync:sync_now());f.drain()
    assert(f.choices[2]).keep_local()
    local position={book_id=f.source.book_id,chapter_uid='22',chapter_idx=2,
        chapter_offset=f.source.chapter_offset,percent=f.intent.percent,summary='synthetic raw text'}
    f.ready({position=position,source_position=f.source,basis=f.source.basis,
        transport='cb_web_position',is_current=function() return true end})
    eq(#f.uploads,1,'fresh choice did not reach the journaled imported TXT sender')
    eq(saved.cancelled_local_position,nil)
    eq(saved.pending_upload_position,nil)
end)

test('only a fresh manual choice can retry a cancelled imported EPUB point',function()
    for _,cloud_state in ipairs({'started','unstarted'}) do
        local f,saved=cb_checkpoint_fixture(cloud_state)
        f.document.page=26
        f.source.chapter_offset=151
        f.sync:on_page_update()
        local local_position=assert(f.sync:checkpoint_local('suspend'))
        local token=assert(saved.unsent_local_position).id
        f.online=true
        assert(f.sync:sync_now());f.drain()
        local old_choice=assert(f.choices[1])
        eq(f:cancel_checkpoint(token),'cancelled')
        if cloud_state=='started' then old_choice.keep_local() else old_choice.initialize() end
        eq(f.prepares,0,'a choice shown before cancellation could prepare a send')
        eq(saved.cancelled_local_position.id,token,'an old choice altered cancellation')
        f.sync:_pull({manual=false,reconnect=true});f.drain()
        eq(#f.choices,1,'reconnect presented a cancelled CB position')
        assert(f.sync:sync_now());f.drain()
        local fresh_choice=assert(f.choices[2])
        if cloud_state=='started' then
            fresh_choice.keep_local()
            local position={book_id=f.source.book_id,chapter_uid='22',chapter_idx=2,
                chapter_offset=f.source.chapter_offset,percent=local_position.percent,summary='synthetic source'}
            f.ready({position=position,source_position=f.source,basis=f.source.basis,
                transport='cb_web_position',is_current=function() return true end})
        else
            fresh_choice.initialize()
            f:ready_first()
        end
        eq(#f.uploads,1,'a fresh manual choice could not send the cancelled position')
        eq(saved.cancelled_local_position,nil,'explicit manual sync left the suppression marker')
    end
end)

print(string.format(
    "progress_sync_spec: %d checks, %d failure(s)", checks, failures))
os.exit(failures == 0 and 0 or 1)
