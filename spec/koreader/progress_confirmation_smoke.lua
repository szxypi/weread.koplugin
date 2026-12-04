-- Actual candidate controls, HTTP and SQLite; synthetic accounts only.
return function(reader, plugin, pump, shot, clean_popups)
    local Json, HTTP, LTN = require("json"), require("socket.http"), require("ltn12")
    local UI = require("ui/uimanager")
    local function request(path, data)
        local chunks, raw = {}, data and Json.encode(data)
        local _, code = HTTP.request{ url = plugin.settings.mock_endpoint .. path, proxy = plugin.settings.mock_endpoint,
            method = raw and "POST" or "GET", source = raw and LTN.source.string(raw),
            headers = raw and { ["Content-Type"] = "application/json", ["Content-Length"] = tostring(#raw) } or {},
            sink = LTN.sink.table(chunks) }
        assert(code == 200); return Json.decode(table.concat(chunks))
    end
    local function writes()
        local result = 0
        for _i, row in ipairs(request("/__state").totals) do
            if row.path == "/web/book/read" then result = result + row.count end
            assert(row.path ~= "/web/login/renewal", "position confirmation renewed authorization")
        end
        return result
    end
    local book_id = assert(plugin:detectWeReadBook())
    local function choose_local(before_choice)
        clean_popups(reader)
        assert(plugin:onWeReadSyncProgress())
        pump(function() return not plugin.progress_sync.pulling end)
        local choice = UI:getTopmostVisibleWidget()
        if choice and choice.cancel_text == require("weread.lib.plugin_util").tr("Keep KOReader progress") then
            if before_choice then before_choice() end
            choice.cancel_callback(); UI:close(choice)
        end
    end
    local function sync()
        choose_local()
        pump(function() return not plugin.progress_sync.uploading end)
    end
    local evidence=assert(os.getenv('WEREAD_EVIDENCE'))
    local ffi,socket=require('ffi'),require('socket')
    local lfs=require('libs/libkoreader-lfs')
    local state=assert(plugin.settings:get_book(book_id))
    local lock_path=state.cache_dir..'/.weread-accounts/'..plugin.settings:account_state_scope()..'/reading_state.json.lock'
    local lease=assert(require('weread.lib.file_lease').open(lock_path,{create=true,empty=true}))
    pcall(ffi.cdef,'int fork(void); int waitpid(int, int *, int); void _exit(int);')
    local child=tonumber(ffi.C.fork())
    assert(child>=0)
    if child==0 then
        local ok=pcall(function()
            local source={book_id=book_id,chapter_uid='2',chapter_offset=5,basis='filtered_xhtml_utf16',
                upload_verified=false,file_id=string.rep('a',64),raw_sha256=string.rep('b',64),
                book_version=1,render_path='OEBPS/chapter.xhtml'}
            local wire={book_id=book_id,chapter_uid='2',chapter_idx=2,chapter_offset=5,percent=25}
            local wrote,patch_reason=plugin.settings:patch_reading_state(book_id,{last_sync_error='competing patch'})
            assert(not wrote and patch_reason:find('busy',1,true))
            local saved,save_reason=require('weread.lib.book_store').save(plugin.settings,book_id,state)
            assert(not saved and save_reason:find('busy',1,true))
            local attempt=plugin.settings.patch_reading_state
            local checked=false
            function plugin.settings:patch_reading_state(id,patch,...)
                local ok,reason=attempt(self,id,patch,...)
                checked=not ok and reason:find('busy',1,true)
                return ok,reason
            end
            assert(not plugin.source_dispatch:begin(book_id,wire,source,'position') and checked)
        end)
        ffi.C._exit(ok and 0 or 1)
    end
    local status=ffi.new('int[1]')
    pump(function() return ffi.C.waitpid(child,status,1)==child end)
    lease:release()
    assert(status[0]==0 and plugin.settings:get_book(book_id).last_sync_error==state.last_sync_error,
        'a competing process bypassed the shared account reading-state lock')
    local parent=tonumber(ffi.C.getpid())
    local function slow_upload(label)
        local started,finished=evidence..'/epub-'..label..'-started',evidence..'/epub-'..label..'-finished'
        local report=plugin.client.report_read
        function plugin.client:report_read(...)
            self.report_read=report
            local marker=assert(io.open(started,'w'));marker:write(tostring(tonumber(ffi.C.getpid())));marker:close()
            socket.sleep(.9)
            marker=assert(io.open(finished,'w'));marker:close()
            return report(self,...)
        end
        choose_local()
        pump(function() return lfs.attributes(started) end)
        local marker=assert(io.open(started));local worker=tonumber(marker:read('*a'));marker:close()
        assert(worker~=parent and not lfs.attributes(finished) and plugin.progress_sync.uploading
            and plugin.source_dispatch:pending(book_id),'the reader blocked or sent before journaling')
        plugin.client.report_read=report
        return worker,finished
    end
    local cases = {}
    for _i, mode in ipairs({ "delayed", "stale", "noack" }) do
        request("/__control", { progress_confirmation = mode })
        reader.rolling:onGotoPage(reader:getCurrentPage() == 1 and reader.document:getPageCount() or 1)
        local before, origin = writes(), reader.document:getXPointer()
        local prior = plugin.settings:get_book(book_id).last_upload_at
        if mode=='delayed' then
            slow_upload('upload')
            pump(function() return not plugin.progress_sync.uploading end)
        else sync() end
        local saved = plugin.settings:get_book(book_id)
        local reads = request("/__state").confirmation_reads
        assert(writes() == before + 1, "one position report was refreshed or replayed")
        assert(reader.document:getXPointer() == origin, "confirmation navigated the reader")
        if mode == "delayed" then
            assert(reads == 3 and not saved.pending_upload_position and plugin.progress_sync.verified,
                "delayed exact readback did not finish")
        else
            assert(reads == (mode == "stale" and 3 or 0) and saved.pending_upload_position and not plugin.progress_sync.verified,
                "unconfirmed result lost local intent or retained reporting authority")
            assert(saved.last_upload_at == prior, "unconfirmed write was recorded as uploaded")
            local message = assert(UI:getTopmostVisibleWidget())
            assert(message.text == require("weread.lib.plugin_util").tr(
                "The cloud position could not be confirmed.\nYour local position is kept. This upload will not be sent again automatically. Please sync again later to compare positions."),
                "native unconfirmed explanation missing")
            if mode == "stale" then shot("reading-upload-unconfirmed") end
            plugin:onFlushSettings()
            assert(writes() == before + 1 and plugin.settings:get_book(book_id).pending_upload_position,
                "flush replayed or cleared unconfirmed intent")
            assert(plugin.settings:get_book(book_id).pending_upload_reason == "upload_readback_unconfirmed",
                "flush lost the durable unconfirmed state")
        end
        cases[#cases + 1] = { mode = mode, report_posts = 1, readback_gets = reads, result = "PASS" }
    end
    request("/__control", { progress_confirmation = "plain" })
    sync()
    assert(not plugin.settings:get_book(book_id).pending_upload_position and plugin.progress_sync.verified,
        "explicit new comparison did not restore normal synchronization")
    -- Disconnect before the slow worker reaches the actual request.
    reader.rolling:onGotoPage(reader:getCurrentPage() == 1 and reader.document:getPageCount() or 1)
    local interrupted_before=writes()
    local worker,finished=slow_upload('disconnect')
    plugin:onNetworkDisconnected()
    pump(function() return require('ffi/util').isSubProcessDone(worker) end)
    assert(not plugin.progress_sync.uploading and not lfs.attributes(finished) and writes()==interrupted_before
        and plugin.source_dispatch:pending(book_id) and plugin.settings:get_book(book_id).pending_upload_position,
        'network loss did not stop the writer or preserve the pending intent')
    plugin:onNetworkConnected()
    sync()
    assert(plugin.progress_sync.verified and not plugin.source_dispatch:pending(book_id),'manual recheck did not recover')
    local same = require("weread.lib.position_mapper").same_position
    for _i,stage in ipairs({'verification','intent'}) do
        request('/__control',{progress_confirmation='noack'})
        reader.rolling:onGotoPage(reader:getCurrentPage()==1 and reader.document:getPageCount() or 1)
        sync()
        local old=assert(plugin.settings:get_book(book_id).source_dispatch)
        request('/__control',{progress_confirmation='plain'})
        reader.rolling:onGotoPage(reader:getCurrentPage()==1 and reader.document:getPageCount() or 1)
        local page=reader.document:getXPointer()
        local before=writes()
        local persist,blocked=plugin.settings.patch_reading_state,false
        local called=pcall(choose_local,function()
            function plugin.settings:patch_reading_state(id,patch)
                if stage=='verification' and patch.verified_source=='local_selected'
                    or stage=='intent' and patch.pending_upload_position and patch.last_local_position then
                    blocked=true
                    return false,'synthetic unavailable storage'
                end
                return persist(self,id,patch)
            end
        end)
        plugin.settings.patch_reading_state=persist
        assert(called and blocked,'storage failure escaped the keep-local button: '..stage)
        local journal=assert(plugin.settings:get_book(book_id).source_dispatch)
        assert(journal.id==old.id and not plugin.progress_sync.verified and not plugin.progress_sync.uploading
            and writes()==before and reader.document:getXPointer()==page,
            'failed local choice changed the page, journal or cloud: '..stage)
        local message=assert(UI:getTopmostVisibleWidget())
        assert(message.text==require('weread.lib.plugin_util').tr(
            'Could not save the local reading progress. Check the device storage before syncing again.'),
            'storage failure did not explain how to retry: '..stage)
        plugin:onNetworkConnected()
        assert(writes()==before and plugin.source_dispatch:pending(book_id),'reconnect replayed the write: '..stage)
        sync()
        assert(plugin.progress_sync.verified and not plugin.source_dispatch:pending(book_id),
            'explicit sync did not recover after storage came back: '..stage)
    end
    local function move_during_readback(mode, fail_save)
        request('/__control',{progress_confirmation=mode})
        reader.rolling:onGotoPage(reader:getCurrentPage()==1 and reader.document:getPageCount() or 1)
        local before=writes()
        choose_local()
        pump(function() return writes()==before+1 or not plugin.progress_sync.uploading end)
        assert(plugin.progress_sync.uploading,'delayed confirmation did not remain in flight')
        reader.rolling:onGotoPage(reader:getCurrentPage()==1 and reader.document:getPageCount() or 1)
        plugin.progress_sync:on_page_update()
        local moved=assert(plugin.progress_sync:capture_local())
        local persist,failed=plugin.settings.patch_reading_state,false
        if fail_save then
            function plugin.settings:patch_reading_state(id,patch)
                if patch.last_uploaded_position or patch.last_sync_error=='upload_readback_unconfirmed' then
                    failed=true
                    return false,'synthetic unavailable storage'
                end
                return persist(self,id,patch)
            end
        end
        pump(function() return not plugin.progress_sync.uploading end)
        plugin.settings.patch_reading_state=persist
        assert(writes()==before+1,'movement during confirmation replayed the upload')
        if fail_save then
            assert(failed and not plugin.progress_sync.verified and plugin.source_dispatch:pending(book_id),
                'failed save did not retain the dispatch journal')
            assert(plugin.settings:get('sync').pull_on_open~=true,'fixture enabled automatic pull')
            local retried=0
            function plugin.settings:patch_reading_state(id,patch)
                if patch.last_local_position then retried=retried+1 end
                return persist(self,id,patch)
            end
            plugin:onNetworkConnected()
            plugin.settings.patch_reading_state=persist
            assert(retried==1,'reconnect did not retry saving the unsaved local page')
            assert(not plugin.progress_sync.pulling and writes()==before+1,'local save retry contacted the cloud writer')
        end
        local reopened=assert(require('weread.lib.settings'):new():get_book(book_id))
        assert(same(reopened.last_local_position,moved) and same(reopened.pending_upload_position,moved),
            'newer page was not committed to durable storage')
        assert(reopened.pending_upload_account==plugin.progress_sync:_account_key() and plugin.progress_sync.dirty,
            'newer page lost its pending owner or dirty state')
        assert(plugin.progress_sync.verified==(mode=='delayed' and not fail_save)
            and plugin.source_dispatch:pending(book_id)==(mode=='stale' or fail_save==true),
            'readback did not preserve the correct confirmation state')
        return before
    end
    move_during_readback('stale')
    request('/__control',{progress_confirmation='plain'})
    sync()
    for _i,mode in ipairs({'stale','delayed'}) do
        move_during_readback(mode,true)
        request('/__control',{progress_confirmation='plain'})
        sync()
    end
    local before=move_during_readback('delayed')
    cases[#cases + 1] = { mode = "movement_during_confirmation", report_posts = 1, result = "PASS" }
    -- Exercise the actual native viewport and SQLite with a deliberately
    -- rounded synthetic coordinate and a no-network confirmation callback.
    local original = assert(plugin.settings:get_book(book_id))
    local state_fields = { "last_local_position", "last_local_account", "pending_upload_position",
        "pending_upload_reason", "pending_upload_account", "last_uploaded_position", "last_upload_at",
        "last_sync_error", "last_remote_position", "unindexed_resume", "cb_cloud_view_resume" }
    local restore = {}
    for _i, field in ipairs(state_fields) do
        if original[field] == nil then restore[field] = false else restore[field] = original[field] end
    end
    local actual = plugin.progress_sync
    local callback, fixed
    local fake = require("weread.lib.progress_sync"):new{
        settings = plugin.settings, client = {}, scheduler = { scheduleIn = function() end },
        get_document = function() return reader.document end,
        detect_book = function() return book_id end,
        get_book = function(id) return plugin.settings:get_book(id) end,
        get_chapters = function() return {} end, get_file_context = function() end,
        get_view_mode = actual.get_view_mode, get_viewport_height = actual.get_viewport_height,
        run_online = function(_kind, cb) callback = cb; return true end,
        upload_position = function() return true, { acknowledged = true, position_confirmed = true } end,
        goto_fraction = function() return true end, open_chapter = function() return true end,
    }
    function fake:capture_local()
        local value = assert(actual:capture_local())
        if not fixed then
            fixed = { chapter_uid = value.chapter_uid, chapter_idx = value.chapter_idx,
                chapter_offset = value.chapter_offset, percent = value.percent }
        end
        for key, v in pairs(fixed) do value[key] = v end
        value.source_position, value.source_view = nil, nil
        return value
    end
    fake.current_book_id, fake.verified = book_id, true
    local first = assert(fake:capture_local());fake.local_position = first
    assert(fake:_upload_snapshot(first, 'synthetic_rounded_position', false))
    reader.rolling:onGotoPage(reader:getCurrentPage() == 1 and reader.document:getPageCount() or 1)
    fake:on_page_update()
    local newer = assert(fake:capture_local())
    assert(newer.fraction ~= first.fraction and require('weread.lib.progress_readback').same_wire_position(first, newer),
        'synthetic native positions did not share a rounded coordinate')
    assert(callback);callback()
    local disk = assert(require("weread.lib.settings"):new():get_book(book_id))
    assert(math.abs(disk.last_local_position.fraction - newer.fraction) < 1e-12
        and disk.pending_upload_position and math.abs(disk.pending_upload_position.fraction - newer.fraction) < 1e-12
        and fake.dirty, 'same-coordinate page was not preserved on disk')
    assert(plugin.settings:patch_reading_state(book_id, restore))
    assert(writes() == before + 1, 'synthetic rounded-position check sent a network write')
    cases[#cases + 1] = { mode = "same_rounded_coordinate", report_posts = 0, result = "PASS" }
    local out = assert(io.open(assert(os.getenv("WEREAD_EVIDENCE")) .. "/progress-confirmation-result.json", "wb"))
    out:write(Json.encode{ result = "PASS", synthetic_only = true, account_data_writes_attempted = 0,
        cases = cases, automatic_write_retries = 0, authorization_posts = 0, native_location_preserved = true,
        pending_intent_preserved = true, explicit_recheck_recovered = true, background_slow_upload=true,
        disconnect_cancels_upload=true, movement_with_unconfirmed_upload=true,
        checkpoint_retried_after_failed_result_save=true,
        failed_local_choice_preserved_old_dispatch=true }); out:close()
end
