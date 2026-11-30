-- Real ReaderUI, ButtonDialog, workers and SQLite; all HTTP is synthetic.
return function(reader,flush_tasks,fixture_dir)
    assert(os.getenv('WEREAD_REAL_RUNTIME')=='1')
    local host=reader.weread;local UI=require('ui/uimanager');local socket=require('socket')
    package.path=package.path..';'..fixture_dir..'../../?.lua'
    local F=require('spec.helpers.readtime_transfer_fixture')
    local Service=require('weread.lib.readtime_transfer_service')
    local Lease=require('weread.lib.readtime_transfer_lease');local Json=require('json');local C=require('weread.lib.readtime_transfer_contract')
    local Wire=require('weread.lib.readtime_protocol');local zone=Wire.time_zone;Wire.time_zone=function() return '+08:00' end
    local original={ledger=host.offline_time.store,coverage=host.readtime_coverage,get_book=host.settings.get_book,
        getBookTitles=host.library_db.getBookTitles,connected=host.isNetworkConnected}
    local roots={};local count=0;local reports={};local lock_checked=false;local home=assert(os.getenv('KO_HOME'))
    local function expect(v,reason) count=count+1;assert(v,reason or 'native time UI fixture failed') end
    local function pump(predicate)
        local deadline=socket.gettime()+20
        while not predicate() do expect(socket.gettime()<deadline,'native time UI timeout');flush_tasks();socket.sleep(.02) end
    end
    local function choose(label)
        local text=require('weread.lib.i18n').tr(label)
        for _i,item in ipairs(assert(host._offline_time_menu).item_table) do
            if item.text==text then host._offline_time_menu:onMenuSelect(item);return end
        end
        error('native time menu missing: '..label)
    end
    local function button(label)
        local widget=assert(host._offline_time_detail);local wanted=require('weread.lib.i18n').tr(label)
        for _i,row in ipairs(widget.buttons) do for _j,item in ipairs(row) do
            if item.text==wanted and item.callback then item.callback();return end
        end end
        error('native time action missing: '..label)
    end
    local function detail() pump(function() return host._offline_time_detail~=nil end) end
    local function menu() pump(function() return host._offline_time_menu~=nil end) end
    local function show() host:showOfflineTimeStatus();menu() end
    local function shot(name)
        UI:forceRePaint();require('device').screen:shot(home..'/../evidence/native-time-'..name..'.png')
    end
    local function setup(mode,cb,config)
        host:closeOfflineTimeUI();host.offline_time_transfer_service=nil
        local f=F.new(mode,expect,roots,cb,config);expect(f.account==host.library_db:accountKey())
        local native_open=require('lua-ljsqlite3/init').open
        local counter_path=f.root..'/synthetic-dispatch.db'
        local db=native_open(counter_path);db:exec('CREATE TABLE synthetic_dispatch(id INTEGER PRIMARY KEY CHECK(id=1))');db:close()
        if not lock_checked then
            -- The old counter shared the journal DB. A parent transaction
            -- could make its synthetic POST fail after the claim committed.
            local held=native_open(f.coverage.path)
            held:exec('CREATE TABLE synthetic_lock_probe(id INTEGER); BEGIN IMMEDIATE')
            local competing=native_open(f.coverage.path);competing:exec('PRAGMA busy_timeout=0')
            local readable=competing:rowexec('SELECT COUNT(*) FROM synthetic_lock_probe')
            expect(tonumber(readable)==0,'WAL reader could not observe the journal')
            local shared_ok=pcall(competing.exec,competing,'INSERT INTO synthetic_lock_probe VALUES(1)')
            expect(not shared_ok,'shared synthetic write unexpectedly bypassed journal lock')
            local separate=native_open(counter_path);separate:exec('INSERT INTO synthetic_dispatch VALUES(1)')
            expect(tonumber(separate:rowexec('SELECT COUNT(*) FROM synthetic_dispatch'))==1,'separate counter blocked by journal lock')
            separate:exec('DELETE FROM synthetic_dispatch');separate:close();competing:close()
            held:exec('ROLLBACK; DROP TABLE synthetic_lock_probe');held:close();lock_checked=true
        end
        local request=f.client.request
        function f.client:request(options)
            if options.method=='POST' then
                local database=native_open(counter_path);local statement=database:prepare('INSERT INTO synthetic_dispatch VALUES(1)')
                statement:step();statement:close();database:close()
            end
            return request(self,options)
        end
        function f.posts_count()
            local database=native_open(counter_path);local q=database:prepare('SELECT COUNT(*) FROM synthetic_dispatch')
            local value=tonumber(q:step()[1]);q:close();database:close();return value
        end
        function f.read_phase()
            local database=native_open(f.coverage.path)
            database:exec('PRAGMA busy_timeout=200')
            local query=database:prepare([[SELECT phase FROM offline_time_records WHERE scope=?
                AND phase IN ('prepared','claimed','acknowledged','unknown','confirmed')]])
            local ok,row=pcall(function() return query:bind(f.account):step() end)
            query:close();database:close();assert(ok,'synthetic read-only phase check failed')
            return row and row[1]
        end
        host.offline_time.store,host.readtime_coverage=f.ledger,f.coverage
        host.settings.get_book=function(settings,id)
            if id==f.book_id then return {cached_file='/synthetic-time/book.epub',chapters={{chapterUid=7,chapterIdx=0}}} end
            return original.get_book(settings,id)
        end
        host.library_db.getBookTitles=function(library,ids)
            local names=original.getBookTitles(library,ids)
            for _,id in ipairs(ids) do
                if id==f.book_id then names[id]='合成书籍 · 历史阅读时长' end
            end
            return names
        end
        host.isNetworkConnected=function() return true end
        host.offline_time_transfer_service=Service:new{settings=f.settings,client=f.client,journal=f.journal,credentials=f.native.store,
            now=function() return f.clock end,scheduler=UI,task_options=f.options,acquire=function(book)
                return Lease.acquire(host,book,function() return host._offline_time_review~=nil end)
            end}
        return f
    end
    local function select_batch()
        show();choose('Check saved time');detail()
        local found=false
        for _i,row in ipairs(host._offline_time_detail.buttons) do for _j,item in ipairs(row) do
            if item.text==require('weread.lib.i18n').tr('Transfer this batch') then found=true end
        end end
        expect(found,'historical batch has no explicit action')
    end
    -- One native action -> real child, durable claim+ACK+two checks+settlement.
    local f=setup();select_batch();shot('selection');button('Transfer this batch');detail();shot('confirmed')
    expect(f.posts_count()==1 and f.ledger:summary(f.account).confirmed==2 and not f.journal:pending(f.account))
    expect(not host._offline_time_transfer_lock and not host.offline_time_transfer_service.job)
    reports[#reports+1]='confirmed'
    -- A source after 128 cached references is found by actual background
    -- workers and libarchive, then checked again by the normal sender.
    f=setup('no_delta')
    local Identity=require('weread.lib.book_file_identity');local Source=require('weread.lib.position_source')
    local Crypto=require('weread.lib.crypto');local Current=require('weread.lib.source_currentness')
    local raw='<html><body><p>Synthetic historical source.</p></body></html>'
    local book,chapter={bookId='42',bookVersion=7},{chapterUid=7,chapterIdx=0}
    local identity_raw=Identity.encode(book,{chapter},Identity.capture(book),Crypto.sha256_hex(raw),7)
    local identity=assert(Identity.decode(identity_raw));local captured=assert(Source.capture(book,chapter,raw,'web_xhtml'))
    local archive_meta=assert(Source.bind(captured,identity,'OEBPS/text/chapter.xhtml',Crypto.sha256_hex(raw)))
    local archive_path=f.root..'/verified.epub';local ffi=require('ffi');require('ffi/posix_h')
    local fd=ffi.C.open(archive_path,ffi.C.O_WRONLY+ffi.C.O_CREAT+ffi.C.O_TRUNC,420);assert(fd>=0)
    local writer=require('weread.lib.epub_export_writer').new(fd)
    local members={[Identity.PATH]=identity_raw,[Source.meta_path('7')]=archive_meta,
        [Source.raw_path(captured.raw_sha256)]=raw,['OEBPS/text/chapter.xhtml']=raw}
    for name,value in pairs(members) do writer:add(name,value,#value,false) end
    assert(writer:close());assert(ffi.C.close(fd)==0)
    local db_many=require('lua-ljsqlite3/init').open(f.ledger:path(f.account))
    local update=db_many:prepare('UPDATE windows SET file_id=?');update:bind(identity.file_id):step();update:close();db_many:close()
    local many,cache={},{}
    for i=1,160 do
        local uid=i==155 and 7 or i+100
        many[i]={chapterUid=uid,chapterIdx=i==155 and 0 or i}
        cache[tostring(uid)]=i==155 and archive_path or f.root..'/missing-'..i..'.epub'
    end
    host.settings.get_book=function(settings,id)
        if id=='42' then return {cached_chapters=cache,chapters=many} end
        return original.get_book(settings,id)
    end
    f.options.observe_source=function(client,web,selection,refs,previous)
        expect(selection.file_id==identity.file_id and #refs==1 and refs[1].file==archive_path)
        return require('weread.lib.readtime_source').observe(client,web,selection,refs,previous,{fetch=function(_client,expected,_web,_format,options)
            local catalog={{bookId='42',book={bookVersion=7},updated=many}};options.verify_catalog(catalog)
            return Current.project(expected,catalog,{book_id='42',psvts='synthetic-session',current_chapter=chapter},raw,catalog)
        end})
    end
    -- Cancel a live source scan before any transfer is claimed or sent.
    select_batch();button('Transfer this batch')
    local scan_job=assert(host.offline_time_review_worker.job);local scan_pid=scan_job.pid
    host:closeOfflineTimeUI();pump(function() return require('ffi/util').isSubProcessDone(scan_pid) end)
    expect(f.posts_count()==0 and f.ledger:summary(f.account).pending==2 and not f.journal:pending(f.account))
    reports[#reports+1]='many_sources_cancel_before_send'
    select_batch();button('Transfer this batch');detail();local saved=assert(f.journal:pending(f.account))
    expect(saved.phase=='acknowledged' and f.posts_count()==1)
    f.posts=1;f.mode=nil;f.applied=true
    show();choose('Review unfinished transfer');detail();button('Check cloud result without sending again');detail()
    expect(f.posts_count()==1 and f.ledger:summary(f.account).confirmed==2 and not f.journal:pending(f.account))
    reports[#reports+1]='many_sources_read_only_recovery'
    -- The scan worker may need to return the largest supported chapter scope.
    -- Keep the archive/HTTP synthetic here so this checks actual UI, pipe,
    -- child processes and SQLite without creating a 10,000-chapter EPUB.
    f=setup(nil,true,{book_version=0,version_source='epub_unknown'})
    host.offline_time_review_worker=nil
    local scope={}
    for i=1,10000 do scope[i]={chapterUid='1'..string.format('%019d',i),chapterIdx=i-1} end
    host.settings.get_book=function(settings,id)
        if id==f.book_id then return {cached_file='/synthetic-time/book.epub',chapters=scope} end
        return original.get_book(settings,id)
    end
    local source=require('weread.lib.readtime_source');local scan_page=source.scan_page
    local ref={file='/synthetic-time/book.epub',chapter_uid='7',chapter_idx=0,chapters=scope}
    local encoded=f.client:json_encode{kind='found',reference=ref}
    expect(#encoded>256*1024 and #encoded<=1024*1024,'large source fixture did not cross the old pipe limit')
    source.scan_page=function() return {kind='found',reference=ref} end
    f.options.observe_source=function(_client,_web,selection,refs)
        expect(selection.file_id==f.file_id and #refs==1 and #refs[1].chapters==10000,'large scope was truncated')
        return {file_id=selection.file_id,raw_hash=string.rep('b',64),format='web_txt'}
    end
    select_batch()
    expect(host.offline_time_review_worker.limit==1024*1024,'review worker kept the old response limit')
    button('Transfer this batch');detail();source.scan_page=scan_page
    expect(f.posts_count()==1 and f.ledger:summary(f.account).confirmed==2 and not f.journal:pending(f.account),
        'large scan result did not reach the transfer task exactly once')
    reports[#reports+1]='large_scope_worker_result'
    -- Use a real whole-book EPUB and paged background scan with long chapter
    -- IDs; only the remote source and transfer endpoints are synthetic.
    local long_chapters={{chapterUid='7',chapterIdx=0,wordCount=100}}
    for i=2,127 do
        long_chapters[i]={chapterUid='9'..string.format('%019d',i),chapterIdx=i-1,wordCount=100}
    end
    local long_book={bookId='CB_Synthetic',bookVersion=0}
    local long_raw='Synthetic imported TXT chapter.'
    local long_root=Identity.encode(long_book,long_chapters,Identity.capture(long_book),Crypto.sha256_hex(long_raw),0)
    local long_identity=assert(Identity.decode(long_root))
    f=setup(nil,true,{file_id=long_identity.file_id,book_version=0,version_source='epub_unknown'})
    local long_file=f.root..'/long-ids.epub'
    fd=ffi.C.open(long_file,ffi.C.O_WRONLY+ffi.C.O_CREAT+ffi.C.O_TRUNC,420);assert(fd>=0)
    writer=require('weread.lib.epub_export_writer').new(fd)
    writer:add(Identity.PATH,long_root,#long_root,false)
    local captured_long=assert(Source.capture(long_book,long_chapters[1],long_raw,'web_txt'))
    writer:add(Source.raw_path(captured_long.raw_sha256),long_raw,#long_raw,false)
    for i,chapter_info in ipairs(long_chapters) do
        local path=string.format('OEBPS/text/chapter-%03d.xhtml',i)
        local capture=assert(Source.capture(long_book,chapter_info,long_raw,'web_txt'))
        local meta=assert(Source.bind(capture,long_identity,path,Crypto.sha256_hex(long_raw)))
        writer:add(Source.meta_path(chapter_info.chapterUid),meta,#meta,false)
        writer:add(Source.path_meta_path(path),meta,#meta,false)
        writer:add(path,long_raw,#long_raw,false)
    end
    assert(writer:close());assert(ffi.C.close(fd)==0)
    host.settings.get_book=function(settings,id)
        if id==f.book_id then return {cached_full_book=long_file,chapters=long_chapters} end
        return original.get_book(settings,id)
    end
    f.options.observe_source=function(client,web,selection,refs,previous)
        local catalog={{bookId=long_book.bookId,book={bookId=long_book.bookId},updated=long_chapters}}
        return source.observe(client,web,selection,refs,previous,{fetch=function(_client,expected,_web,_format,options)
            options.verify_catalog(catalog);options.verify_catalog(catalog)
            local proof=Current.project_cb(expected,catalog,{book_id=long_book.bookId,psvts='synthetic-session'},long_raw,catalog)
            proof.basis='raw_txt_utf16';return proof
        end})
    end
    select_batch();button('Transfer this batch');detail()
    expect(f.posts_count()==1 and f.ledger:summary(f.account).confirmed==2 and not f.journal:pending(f.account),
        'long chapter IDs blocked real archive verification or transfer')
    reports[#reports+1]='long_chapter_ids_real_archive'
    -- A later GET-only inspection settles the saved ACK without another POST.
    f=setup('no_delta');select_batch();button('Transfer this batch');detail();saved=assert(f.journal:pending(f.account))
    expect(saved.phase=='acknowledged' and f.posts_count()==1);local metadata=C.digest(saved.metadata)
    f.posts=1;f.mode=nil;f.applied=true
    show();choose('Review unfinished transfer');detail();shot('acknowledged');button('Check cloud result without sending again');detail()
    expect(f.posts_count()==1 and f.ledger:summary(f.account).confirmed==2)
    expect(C.digest(assert(f.journal:get(f.account,saved.attempt)).metadata)==metadata)
    reports[#reports+1]='read_only_recovery'
    -- A lost reply stays unknown, and explicit retirement retains its seal.
    f=setup('lost');select_batch();button('Transfer this batch');detail();saved=assert(f.journal:pending(f.account))
    expect(saved.phase=='claimed' and f.posts_count()==1)
    show();choose('Review unfinished transfer');detail();shot('unknown')
    expect(#host._offline_time_detail.buttons==2,'lost ACK incorrectly offered cloud confirmation')
    button('Keep as uncertain and continue');detail();expect(not f.journal:pending(f.account) and f.ledger:summary(f.account).unknown==2)
    expect(assert(f.journal:get(f.account,saved.attempt)).phase=='retired' and f.posts_count()==1)
    reports[#reports+1]='lost_ack_no_replay'
    -- A failed local settlement is completed later without any new HTTP.
    f=setup();local db=require('lua-ljsqlite3/init').open(f.coverage.path)
    local trigger=db:prepare([[CREATE TRIGGER fail_settle BEFORE UPDATE ON offline_time_records
        WHEN NEW.phase='settled' BEGIN SELECT RAISE(ABORT,'synthetic'); END]])
    trigger:step();trigger:close();db:close()
    select_batch();button('Transfer this batch');detail();saved=assert(f.journal:pending(f.account))
    expect(saved.phase=='confirmed' and saved.evidence.audit and f.posts_count()==1 and f.ledger:summary(f.account).confirmed==2)
    db=require('lua-ljsqlite3/init').open(f.coverage.path);db:exec('DROP TRIGGER fail_settle');db:close()
    show();choose('Review unfinished transfer');detail()
    expect(host._offline_time_detail.title:find(require('weread.lib.i18n').tr('Cloud accounting is confirmed. Only local bookkeeping remains.'),1,true)~=nil)
    shot('local-recovery');button('Finish local bookkeeping');detail()
    expect(not f.journal:pending(f.account) and f.posts_count()==1 and f.ledger:summary(f.account).confirmed==2)
    reports[#reports+1]='local_settlement_recovery'
    -- Close while the child waits after ACK. Its record survives and is sealed.
    for _i=1,5 do
        f=setup('no_delta');f.options.sleep=function(seconds) socket.sleep(seconds);f.clock=f.clock+seconds end
        select_batch();button('Transfer this batch')
        pump(function() return f.read_phase()=='acknowledged' or host._offline_time_detail~=nil end)
        expect(f.read_phase()=='acknowledged','synthetic worker finished before its ACK could be inspected')
        local worker=assert(host.offline_time_transfer_service.worker.job);local pid=worker.pid
        host:closeOfflineTimeUI()
        pump(function() return require('ffi/util').isSubProcessDone(pid) end)
        expect(not host._offline_time_review and not host.busy_message and not host._offline_time_transfer_lock)
        expect(f.posts_count()==1 and f.journal:pending(f.account).phase=='acknowledged' and f.ledger:summary(f.account).confirmed==0)
    end
    reports[#reports+1]='cancel_after_ack'
    f=setup('no_delta');f.options.sleep=function(seconds) socket.sleep(seconds);f.clock=f.clock+seconds end
    select_batch();button('Transfer this batch')
    pump(function() return f.read_phase()=='acknowledged' end)
    local interrupted_pid=assert(host.offline_time_transfer_service.worker.job).pid
    host.isNetworkConnected=function() return false end
    host:onNetworkDisconnected();detail()
    expect(host._offline_time_review and not host.busy_message and not host._offline_time_transfer_lock)
    expect(host._offline_time_detail.title:find(require('weread.lib.i18n').tr(
        'Connection interrupted. Saved reading time is kept. Review unfinished transfers before trying again.'),1,true))
    pump(function() return require('ffi/util').isSubProcessDone(interrupted_pid) end)
    button('Back');menu();choose('Review unfinished transfer');detail()
    expect(f.posts_count()==1 and f.journal:pending(f.account).phase=='acknowledged' and f.ledger:summary(f.account).confirmed==0)
    f.posts=1;f.mode=nil;f.applied=true
    host.isNetworkConnected=function() return true end
    host:onNetworkConnected();button('Check cloud result without sending again');detail()
    expect(f.posts_count()==1 and not f.journal:pending(f.account) and f.ledger:summary(f.account).confirmed==2)
    reports[#reports+1]='disconnect_after_ack_keeps_review'
    -- Use an actual subprocess and MemoryWorker with a controlled clock to
    -- cross the old 75-second timeout without a real 76-second wait.
    f=setup();host._offline_time_review={}
    local service=host.offline_time_transfer_service
    service.worker=require('weread.lib.memory_worker'):new{scheduler=UI,codec=f.client,now=function() return f.clock end}
    local result
    local input={book_id='CB_Synthetic',book_version=0}
    local refs={{file='/synthetic.epub',chapters={{chapterUid='7',chapterIdx=0},{chapterUid='8',chapterIdx=1}}}}
    expect(service:start('send',f.account,input,refs,function() return host._offline_time_review~=nil end,
        function(value) result=value end))
    expect(service.job.deadline==130 and service.worker.timeout==130,'worker did not receive the extended deadline')
    f.clock=f.clock+76
    pump(function() return result~=nil end)
    expect(result.kind=='unavailable' and not service.job and f.posts_count()==0,
        'long-running worker was terminated by the old timeout or dispatched a request')
    reports[#reports+1]='multi_chapter_worker_deadline'
    host:closeOfflineTimeUI();host.offline_time_transfer_service=nil
    host.offline_time.store,host.readtime_coverage=original.ledger,original.coverage
    host.settings.get_book,host.library_db.getBookTitles,host.isNetworkConnected=original.get_book,original.getBookTitles,original.connected
    Wire.time_zone=zone
    for _i,root in ipairs(roots) do os.execute('rm -rf '..string.format('%q',root)) end
    local report={result='PASS',synthetic_only=true,account_data_posts=0,authentication_posts=0,
        screen_width=require('device').screen:getWidth(),actual_native_reader=true,actual_memory_workers=true,actual_sqlite=true,
        synthetic_counter_isolated=lock_checked,read_only_phase_poll=true,cancel_after_ack_repetitions=5,
        cases=reports,duplicate_dispatches=0,old_metadata_unchanged=true,checks=count}
    local file=assert(io.open(home..'/../evidence/native-time-transfer.json','w'));file:write(Json.encode(report));file:close()
    print('PASS: native time menu -> child -> durable ACK -> accounting; GET-only recovery, lost reply retirement, cancel after ACK')
end
