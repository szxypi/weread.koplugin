#!/usr/bin/env python3
"""Exercise the installed native reader and home across offline processes."""
import argparse
import hashlib
from http.server import ThreadingHTTPServer
import json
import os
from pathlib import Path
import struct
import subprocess
import tempfile
import threading
from urllib.parse import parse_qs, urlsplit
import zlib

import test_native_full_book_runtime as fixture
from test_native_chapter_archive_runtime import plain_tar
from run_persistent_ui_probe import extract_candidate
from synthetic_upload_epub import build_reading
from verify_source_coordinates import FilteredSource

REPO = Path(__file__).resolve().parent.parent
fixture.body = lambda uid: '<html><body>' + ''.join(
    f'<p>Chapter {uid}, synthetic paragraph {index} for pagination.</p>' for index in range(100)) + '</body></html>'
TXT_EXCERPT = '独立 TXT cloud excerpt & <tag> with literal characters.'
TXT_BODY = ('\ufeff\t原文 & <tag>  \r\n\r' + '\r\n'.join(
    TXT_EXCERPT if index == 70 else f'Synthetic plain text line {index} for pagination. 😀'
    for index in range(100)))
TXT_START_EXCERPT = 'The unique opening words of this synthetic TXT chapter.'
TXT_START_BODY = TXT_START_EXCERPT + '\r\n' + TXT_BODY.removeprefix('\ufeff')


def large_illustration():
    def chunk(kind, data):
        return struct.pack('>I', len(data)) + kind + data + struct.pack('>I', zlib.crc32(kind + data))

    return (b'\x89PNG\r\n\x1a\n'
            + chunk(b'IHDR', struct.pack('>IIBBBBB', 2, 2, 8, 0, 0, 0, 0))
            + chunk(b'IDAT', zlib.compress(b'\0\x40\x40' * 2))
            + chunk(b'tEXt', b'Comment\0' + b'a' * (8 * 1024 * 1024))
            + chunk(b'IEND', b''))


class ResumeHandler(fixture.Handler):
    def book_format(self):
        return 'txt' if self.server.txt_chapter else 'epub'

    def chapter_rows(self):
        rows = super().chapter_rows()
        if self.server.checkpoint_outage:
            for index, row in enumerate(rows, start=1):
                row['chapterIdx'] = index
        return rows

    def chapter_archive(self, uid):
        if self.server.txt_chapter:
            manifest = json.dumps(dict(bookId='42', chapters=[dict(chapterUid=int(uid))])).encode()
            raw = TXT_START_BODY if self.server.txt_start else TXT_BODY
            return plain_tar([('info.txt', manifest), ('chapter-body', raw.encode())])
        return super().chapter_archive(uid)

    def dispatch(self):
        target = urlsplit(parse_qs(urlsplit(self.path).query).get('url', [''])[0])
        hold = getattr(self.server, 'read_hold', None)
        if hold and (target.hostname, target.path) == ('i.weread.qq.com', hold):
            self.server.read_hold = None
            self.server.read_hold_marker.touch()
            try:
                if self.server.read_release.wait(30):
                    super().dispatch()
                else:
                    self.server.valid = False
                    self.send_error(504)
            except (BrokenPipeError, ConnectionResetError):
                pass
            finally:
                self.server.read_done.set()
            return
        outage = getattr(self.server, 'chapter_outage', None)
        if outage and (target.hostname, target.path) == ('i.weread.qq.com', '/book/chapterdownload'):
            query = parse_qs(target.query, keep_blank_values=True)
            self.server.valid &= (self.command == 'GET' and query.get('chapters') == ['0,' + outage]
                                  and query.get('bookId') == ['42'] and query.get('bookType') == ['epub']
                                  and query.get('bookVersion') == ['1'] and query.get('preview') == ['0']
                                  and query.get('stopAutoPayWhenBNE') == ['1'])
            self.server.leaked |= any(key.lower() in ('vid', 'accesstoken', 'cookie') for key in self.headers)
            self.server.chapters.append(outage)
            self.send_error(503)
            return
        if (target.hostname, target.path) == ('i.weread.qq.com', '/store/search'):
            server = self.server
            server.search_requests += 1
            server.valid &= self.command == 'GET' and parse_qs(target.query) == dict(
                keyword=['Synthetic'], scope=['10'], count=['20'], maxIdx=['0'])
            server.leaked |= any(key.lower() in ('vid', 'accesstoken', 'cookie') for key in self.headers)
            body = json.dumps(dict(books=[dict(bookId='42', title='Synthetic book', author='Fixture', searchIdx=1)],
                                   hasMore=0)).encode()
            self.send_response(200 if server.valid else 400)
            self.send_header('Content-Length', str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if (target.hostname, target.path) != ('i.weread.qq.com', '/book/getProgress'):
            return super().dispatch()
        server = self.server
        server.progress_requests += 1
        server.valid &= (self.command == 'GET' and target.query == 'bookId=42' and server.cloud_chapter is not None)
        server.leaked |= any(key.lower() in ('vid', 'accesstoken', 'cookie') for key in self.headers)
        point = dict(bookId='42', chapterUid=server.cloud_chapter, progress=25)
        if server.cloud_chapter == '0':
            point.update(chapterOffset=0, progress=0)
        if server.exact_resume:
            if server.txt_chapter:
                summary = TXT_START_EXCERPT if server.txt_start else TXT_EXCERPT
                offset = 0 if server.txt_start else len(TXT_BODY[:TXT_BODY.index(summary)].encode('utf-16-le')) // 2
                if server.wrong_txt_offset:
                    offset += 1
            else:
                summary = f'Chapter {server.cloud_chapter}, synthetic paragraph 70 for pagination.'
                source = FilteredSource(fixture.body(server.cloud_chapter))
                offset = source.starts[''.join(source.characters).index(summary)]
            point.update(summary=summary, chapterOffset=offset)
        body = json.dumps(dict(book=point)).encode()
        self.send_response(200 if server.valid else 400)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def frame(child, marker, case=None):
    if child.returncode:
        raise AssertionError(f'{case or marker}\n{child.stdout[-5000:]}{child.stderr[-5000:]}')
    lines = [line for line in child.stdout.splitlines() if line.startswith(marker)]
    assert len(lines) == 1
    return json.loads(lines[0][len(marker):])


READ_ENTRIES = ('details_txt_start', 'shelf_txt_start', 'details_txt_exact', 'shelf_txt_exact',
                'shelf_txt_missing', 'details_txt_wrong', 'details_txt', 'shelf_txt', 'details_preferred',
                'shelf_preferred', 'details', 'details_exact', 'details_new', 'catalog', 'catalog_pending',
                'shelf', 'shelf_new', 'shelf_partial', 'shelf_partial_offline',
                'shelf_partial_outage', 'details_partial_outage', 'shelf_disconnect_catalog', 'shelf_disconnect_chapter',
                'details_disconnect_catalog', 'details_disconnect_chapter', 'details_batch_disconnect_catalog',
                'reader_batch_disconnect_catalog', 'shelf_legacy', 'shelf_missing_catalog',
                'shelf_txt_missing_catalog')


def check_read_entry(runtime, candidate, server, width, height, dpi, entry):
    with tempfile.TemporaryDirectory(prefix='weread-native-read-entry-', dir='/dev/shm') as directory:
        root = Path(directory)
        for name in ('xdg', 'settings', 'plugins'):
            (root/name).mkdir(mode=0o700)
        extract_candidate(candidate, root/'plugins')
        env = dict(os.environ, KO_HOME=str(root), XDG_RUNTIME_DIR=str(root/'xdg'),
                   LD_LIBRARY_PATH=str(runtime/'libs'), SDL_VIDEODRIVER='dummy', EMULATE_READER='1',
                   EMULATE_BW_SCREEN='1', EMULATE_BB_TYPE='BB8', EMULATE_READER_W=str(width),
                   EMULATE_READER_H=str(height), EMULATE_READER_DPI=str(dpi), WEREAD_SYNTHETIC='1',
                   WEREAD_DIRECT_OWNER_TMPFS='1')
        server.resume = server.expired = False
        server.chapters = []
        server.valid = True
        server.leaked = False
        server.image_requests = server.tar_requests = 0
        outage = entry.endswith('_partial_outage')
        disconnect_phase = entry.rsplit('_', 1)[-1] if '_disconnect_' in entry else None
        batch_disconnect = '_batch_disconnect_' in entry
        use_saved = outage or disconnect_phase is not None
        server.chapter_outage = None
        server.read_hold = None
        partial = entry in ('shelf_partial', 'shelf_partial_offline') or use_saved
        legacy = entry == 'shelf_legacy'
        missing_catalog = entry.endswith('_missing_catalog')
        cached_target = legacy or missing_catalog
        offline_shelf = entry == 'shelf_partial_offline'
        server.txt_chapter = '_txt' in entry
        server.txt_start = entry in ('shelf_txt_start', 'details_txt_start')
        raw_txt = TXT_START_BODY if server.txt_start else TXT_BODY
        exact_txt = server.txt_chapter and (missing_catalog or entry.endswith(('_exact', '_missing', '_wrong', '_start')))
        missing_txt = entry == 'shelf_txt_missing'
        server.wrong_txt_offset = entry == 'details_txt_wrong'
        unread = (server.txt_chapter and not exact_txt) or entry in ('details_new', 'shelf_new')
        prefer_eink = entry in ('details_preferred', 'shelf_preferred')
        server.cloud_chapter = '38' if exact_txt or prefer_eink or use_saved or entry in (
            'details', 'details_exact', 'shelf', 'shelf_partial', 'shelf_legacy', 'shelf_missing_catalog') else None
        if unread:
            server.cloud_chapter = '0'
        server.exact_resume = exact_txt or prefer_eink or cached_target or (use_saved and not batch_disconnect) or entry in (
            'details_exact', 'shelf_partial')
        server.progress_requests = server.search_requests = 0
        uid = '37' if unread else server.cloud_chapter or '37'
        payload = dict(credentials=dict(vid='12345678', accessToken='synthetic-access',
            refreshToken='synthetic-refresh', deviceId='eink334691225'+'0'*19),
            mock_endpoint='http://127.0.0.1:'+str(server.server_port), book_id='42', uid=uid,
            book_version=0 if server.txt_chapter else 1,
            source_sha256=hashlib.sha256((raw_txt if server.txt_chapter else fixture.body(uid)).encode()).hexdigest(),
            read_entry=entry.split('_', 1)[0])
        if server.txt_chapter:
            payload['plain_text'] = True
        if exact_txt:
            payload.update(cloud_excerpt=TXT_START_EXCERPT if server.txt_start else TXT_EXCERPT,
                           txt_start_fixture=server.txt_start, wrong_cloud_offset=server.wrong_txt_offset,
                           missing_txt_resume_source=missing_txt)
        if partial or cached_target:
            seed = dict(credentials=payload['credentials'], mock_endpoint=payload['mock_endpoint'],
                        mode='two' if cached_target else 'single', plugin_profile=True)
            child = subprocess.run([str(runtime/'luajit'), str(REPO/'spec/koreader/native_direct_nav_prepare.lua'),
                                    str(REPO)], input=json.dumps(seed), text=True, env=env, cwd=runtime,
                                   capture_output=True, timeout=90)
            saved = Path(frame(child, 'WEREAD_DIRECT_NAV_PREPARED=')[uid if cached_target else '37'])
            expected_seed = ['37', '38'] if cached_target else ['37']
            assert saved.is_file() and server.chapters == expected_seed and server.valid and not server.leaked
            server.chapters.clear()
            payload.update(require_cached=True, offline=offline_shelf)
            if use_saved:
                if outage:
                    server.chapter_outage = uid
                epub_sha256 = hashlib.sha256(saved.read_bytes()).hexdigest()
                payload.update(saved_fallback=dict(path=str(saved), uid='37'),
                               source_sha256=hashlib.sha256(fixture.body('37').encode()).hexdigest())
            if cached_target:
                epub_sha256 = hashlib.sha256(saved.read_bytes()).hexdigest()
                original = saved.parent/('catalog.txt' if missing_catalog else 'native-source.txt')
                original.unlink()
            if missing_catalog:
                payload['preserve_cloud_position'] = True
        if server.cloud_chapter is not None:
            payload['cloud_chapter_uid'] = server.cloud_chapter
        if server.exact_resume:
            payload['exact_resume'] = True
        if unread:
            payload['start_unread'] = True
        if entry == 'catalog_pending':
            payload['close_pending'] = True
        if prefer_eink:
            payload['prefer_eink_chapters'] = True
        if entry == 'details_preferred':
            payload['store_search_keyword'] = 'Synthetic'
        if disconnect_phase:
            server.read_hold = '/book/chapterInfos' if disconnect_phase == 'catalog' else '/book/chapterdownload'
            server.read_hold_marker = root/'held-read-request'
            server.read_release, server.read_done = threading.Event(), threading.Event()
            payload['disconnect_phase'] = disconnect_phase
        if batch_disconnect:
            payload['batch_disconnect'] = True
        try:
            child = subprocess.run([str(runtime/'luajit'), str(REPO/'spec/koreader/native_direct_home_full_owner_probe.lua')],
                                   input=json.dumps(payload), text=True, env=env, cwd=runtime, capture_output=True, timeout=90)
        finally:
            if disconnect_phase:
                server.read_release.set()
                if server.read_hold_marker.is_file():
                    assert server.read_done.wait(10)
        result = frame(child, 'WEREAD_DIRECT_HOME_FULL=', entry)
        assert result['ok'] and result['source_matches'] and Path(result['path']).is_file()
        assert server.search_requests == int(entry == 'details_preferred')
        chapter_requests = [] if offline_shelf or missing_catalog or disconnect_phase == 'catalog' else (
            [uid, uid] if missing_txt else [uid])
        assert server.chapters == chapter_requests and server.valid and not server.leaked
        if partial:
            assert (Path(result['path']) == saved) == (offline_shelf or use_saved)
        if use_saved:
            assert hashlib.sha256(saved.read_bytes()).hexdigest() == epub_sha256
            assert result['saved_fallback_verified'] and not result['cloud_position_verified']
        if disconnect_phase:
            assert server.read_hold_marker.is_file() and result['disconnect_verified']
        if cached_target:
            assert Path(result['path']) == saved and hashlib.sha256(saved.read_bytes()).hexdigest() == epub_sha256
            assert not original.exists()
        if missing_catalog:
            assert result['cloud_position_verified']
            book_format = 'TXT' if server.txt_chapter else 'EPUB'
            print(f'PASS: {book_format} shelf resume reused the downloaded chapter without its catalog record at {width}x{height}',
                  flush=True)
        if server.txt_chapter:
            assert server.image_requests == server.tar_requests == 0
            assert not Path(result['path']).with_name('native-source.txt').exists()
            original = Path(result['path']).with_name('native-plain-source.txt')
            if missing_txt:
                assert not original.exists()
            else:
                assert original.read_bytes() == raw_txt.encode()
            assert result['cloud_position_verified'] == (exact_txt and not server.wrong_txt_offset)
        expected_reads = 0 if disconnect_phase == 'catalog' else 1 if use_saved else (
            3 if server.exact_resume else 2 if unread else int(server.cloud_chapter is not None))
        if server.wrong_txt_offset:
            expected_reads = 2
        assert server.progress_requests == expected_reads
        if payload['read_entry'] in ('details', 'catalog') or server.txt_chapter or missing_catalog or use_saved:
            mode = 'reopen' if use_saved else {'details': 'detail_read_saved', 'catalog': 'detail_catalog_saved',
                                            'shelf': 'reopen'}[payload['read_entry']]
            offline = dict(mode=mode, path=result['path'])
            child = subprocess.run([str(runtime/'luajit'), str(REPO/'spec/koreader/native_home_resume_probe.lua'), str(REPO)],
                                   input=json.dumps(offline), text=True, env=env, cwd=runtime, capture_output=True, timeout=110)
            assert frame(child, 'WEREAD_NATIVE_HOME=') == dict(ok=True, mode=mode, network_blocked=True)
            assert server.chapters == chapter_requests
        if outage:
            print(f'PASS: {entry} picked a saved chapter after HTTP 503 and resumed it offline at {width}x{height}', flush=True)
        if disconnect_phase:
            print(f'PASS: {entry} cancelled the held request, picked a saved chapter and resumed offline at {width}x{height}', flush=True)


def run(runtime, read_entries_only=False, offline_fallback_only=False, checkpoint_retry_only=False,
        catalog_selection_only=False, mixed_navigation_only=False, paused_resume_only=False, archive=None,
        duplicate_only=False, sidecar_only=False, read_entries=None, retained_resume_only=False,
        dispatch_swap_only=False, shelf_cache_presence_only=False, download_filter_only=False):
    read_entries_only = read_entries_only or bool(read_entries)
    standard_modes = ('standard_cancel', 'standard_home', 'standard_menu', 'standard_shelf', 'standard_downloads')
    filter_modes = ('select_filtered_standard', 'select_filtered_eink')
    paused_cases = ('paused_home_standard', 'paused_home_selected', 'paused_home_damaged', 'paused_downloads_mixed',
                    'paused_home_index', 'paused_home_index_selected', 'paused_home_index_incomplete',
                    'paused_home_index_ambiguous', 'paused_home_index_competing', 'paused_home_index_changed',
                    'paused_home_index_no_weights', 'paused_home_images',
                    'paused_home_index_images', 'paused_home_index_images_shelf',
                    'paused_home_index_images_menu', 'paused_home_index_images_reader_catalog',
                    'paused_home_index_images_search', 'paused_home_index_images_note',
                    'paused_home_index_images_search_no_weights', 'paused_home_index_images_note_no_weights',
                    'paused_home_index_images_chapter_selection_no_weights', 'paused_home_index_chapter_selection_cached_no_weights')
    paused_modes = tuple(mode for case in paused_cases for mode in ('record', case))
    fallback_modes = ('fallback_eink_web_unavailable', 'fallback_eink_home', 'fallback_eink_missing_home', 'fallback_eink_downloads',
                      'fallback_eink_downloads_cancel', 'fallback_eink_catalog', 'fallback_eink_catalog_closed',
                      'fallback_eink_catalog_online', 'fallback_eink_catalog_unavailable', 'fallback_eink_catalog_limited',
                      'fallback_eink_catalog_badges', 'fallback_eink_catalog_badges_invalid',
                      'fallback_eink_catalog_badges_standard', 'fallback_eink_reader', 'fallback_eink_checkpoint_adjacent')
    retained_cases = ('retained_home', 'retained_detail', 'retained_menu', 'retained_missing')
    retained_modes = ('record', 'retained_record', *retained_cases)
    server = ThreadingHTTPServer(('127.0.0.1', 0), ResumeHandler)
    server.cloud_chapter = None
    server.txt_chapter = False
    server.checkpoint_outage = checkpoint_retry_only
    server.exact_resume = False
    server.progress_requests = 0
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        with tempfile.TemporaryDirectory(prefix='weread-native-home-package-', dir='/dev/shm') as package:
            candidate = archive or Path(package) / 'candidate.zip'
            if archive is None:
                subprocess.run(['bash', str(REPO/'scripts/package_release.sh'), str(candidate)], cwd=REPO,
                               check=True, capture_output=True)
            for width, height, dpi in ((600, 800, 167), (1264, 1680, 300)):
                if not (offline_fallback_only or checkpoint_retry_only or catalog_selection_only or mixed_navigation_only
                        or paused_resume_only or duplicate_only or sidecar_only or retained_resume_only or dispatch_swap_only
                        or shelf_cache_presence_only or download_filter_only):
                    for entry in read_entries or READ_ENTRIES:
                        check_read_entry(runtime, candidate, server, width, height, dpi, entry)
                server.cloud_chapter = None
                if read_entries_only:
                    continue
                with tempfile.TemporaryDirectory(prefix='weread-native-home-', dir='/dev/shm') as root:
                    root = Path(root)
                    for directory in ('xdg', 'settings', 'plugins'):
                        (root/directory).mkdir(mode=0o700)
                    extract_candidate(candidate, root/'plugins')
                    env = dict(os.environ, KO_HOME=str(root), XDG_RUNTIME_DIR=str(root/'xdg'),
                               LD_LIBRARY_PATH=str(runtime/'libs'), SDL_VIDEODRIVER='dummy', EMULATE_READER='1',
                               EMULATE_BW_SCREEN='1', EMULATE_BB_TYPE='BB8', EMULATE_READER_W=str(width),
                               EMULATE_READER_H=str(height), EMULATE_READER_DPI=str(dpi), WEREAD_SYNTHETIC='1')
                    if shelf_cache_presence_only:
                        mode = 'shelf_cache_presence'
                        child = subprocess.run([str(runtime/'luajit'), str(REPO/'spec/koreader/native_home_resume_probe.lua'),
                                                str(REPO)], input=json.dumps(dict(mode=mode)), text=True, env=env,
                                               cwd=runtime, capture_output=True, timeout=150)
                        assert frame(child, 'WEREAD_NATIVE_HOME=', mode) == dict(ok=True, mode=mode, network_blocked=True)
                        assert server.progress_requests == 0
                        print(f'PASS: offline shelf filters and details without writable cache badges at {width}x{height}',
                              flush=True)
                        continue
                    server.resume = server.expired = False
                    server.resume_marker = root/'resume'
                    server.chapters = []
                    server.valid = True
                    server.leaked = False
                    server.image_requests = server.tar_requests = 0
                    payload = dict(credentials=dict(vid='12345678', accessToken='synthetic-access',
                        refreshToken='synthetic-refresh', deviceId='eink334691225'+'0'*19),
                        mock_endpoint='http://127.0.0.1:'+str(server.server_port),
                        mode='duplicate' if duplicate_only or dispatch_swap_only else 'full', plugin_profile=True)
                    child = subprocess.run([str(runtime/'luajit'), str(REPO/'spec/koreader/native_direct_nav_prepare.lua'),
                                            str(REPO)], input=json.dumps(payload), text=True, env=env, cwd=runtime,
                                           capture_output=True, timeout=150)
                    prepared = frame(child, 'WEREAD_DIRECT_NAV_PREPARED=')
                    path, alternative = Path(prepared['37']), Path(prepared['38'])
                    if duplicate_only or sidecar_only or dispatch_swap_only:
                        before = (list(server.chapters), server.progress_requests, server.tar_requests, server.image_requests)
                        def reader(mode, chosen, **options):
                            payload = dict(mode=mode, path=str(chosen), alternative=str(alternative), **options)
                            result = subprocess.run([str(runtime/'luajit'), str(REPO/'spec/koreader/native_home_resume_probe.lua'),
                                                     str(REPO)], input=json.dumps(payload), text=True, env=env, cwd=runtime,
                                                    capture_output=True, timeout=150)
                            assert frame(result, 'WEREAD_NATIVE_HOME=', mode) == dict(ok=True, mode=mode, network_blocked=True)
                        if dispatch_swap_only:
                            primary = path.read_bytes()
                            duplicate = Path(prepared['duplicate'])
                            equivalent = duplicate.read_bytes()
                            reader('record', path, duplicate=True, sidecar=True)
                            for mode in ('dispatch_home_swap', 'dispatch_detail_swap', 'dispatch_auth_epoch',
                                         'dispatch_view_epoch'):
                                reader(mode, path)
                            reader('dispatch_touch', path)
                            assert path.read_bytes() == primary
                            damaged = b'damaged original chapter'
                            path.write_bytes(damaged)
                            reader('dispatch_duplicate_swap', duplicate)
                            reader('reopen', duplicate)
                            assert path.read_bytes() == damaged and duplicate.read_bytes() == equivalent
                            assert server.valid and not server.leaked
                            assert before == (server.chapters, server.progress_requests, server.tar_requests, server.image_requests)
                            print(f'PASS: offline Home, details and equivalent-copy dispatch at {width}x{height}', flush=True)
                            continue
                        if sidecar_only:
                            primary = path.read_bytes()
                            reader('record', path, sidecar=True)
                            for mode in ('sidecar_missing', 'sidecar_newer', 'sidecar_invalid'):
                                reader(mode, path)
                            assert path.read_bytes() == primary and server.valid and not server.leaked
                            assert before == (server.chapters, server.progress_requests, server.tar_requests, server.image_requests)
                            print(f'PASS: offline position recovery, bookmark, and newer page at {width}x{height}', flush=True)
                            continue
                        duplicate = Path(prepared['duplicate'])
                        reader('record', path, duplicate=True)
                        damaged = b'damaged original chapter'
                        path.write_bytes(damaged)
                        hidden = duplicate.with_suffix('.hidden')
                        duplicate.rename(hidden)
                        reader('damage', path)
                        hidden.rename(duplicate)
                        reader('duplicate_interrupted', duplicate)
                        reader('reopen_duplicate', duplicate)
                        reader('reopen', duplicate)
                        assert path.read_bytes() == damaged and server.valid and not server.leaked
                        assert before == (server.chapters, server.progress_requests, server.tar_requests, server.image_requests)
                        print(f'PASS: exact replacement and offline reopen at {width}x{height}', flush=True)
                        continue
                    standard_path = root/'standard.epub'
                    standard_bytes = build_reading()
                    standard_path.write_bytes(standard_bytes)
                    modes = ('record', 'record_standard', *standard_modes) if offline_fallback_only else (
                        'downloads_inventory', 'record_alternative', 'record_suspended', 'close_home', 'quick_home',
                        'quick_shelf', 'quick_store', 'shelf_close', 'shelf_close_prior', 'reopen', 'invalid_resume',
                        'detail', 'shelf_detail', 'detail_closed', 'downloads', 'damage', 'shelf_damage', 'no_alternative',
                        'detail_damage', 'downloads_choose', 'quick_choose', 'downloads_repair',
                        'downloads_repair_unwritable', 'downloads_missing_all', 'downloads_pending', 'downloads_discard',
                        'record_standard', 'select_standard_detail', 'select_standard_downloads', 'select_native_downloads',
                        'select_removed_downloads', *filter_modes, *standard_modes)
                    cases = ('record_retry', 'record_reconnect_retry', 'reopen_reconnect_retry', 'record_outage', 'reopen_outage') \
                        if checkpoint_retry_only else (*modes, *fallback_modes, *paused_modes, *retained_modes, 'switch')
                    if catalog_selection_only:
                        cases = ('record', 'record_standard', 'fallback_eink_catalog', 'fallback_eink_catalog_closed',
                                 'fallback_eink_catalog_online', 'fallback_eink_catalog_unavailable', 'fallback_eink_catalog_limited')
                    if mixed_navigation_only:
                        cases = ('record', 'fallback_eink_checkpoint_adjacent')
                    if paused_resume_only:
                        cases = paused_modes
                    if retained_resume_only:
                        cases = retained_modes
                    if download_filter_only:
                        cases = ('record', 'record_standard', *filter_modes)
                    for mode in cases:
                        standard = mode.startswith('standard_')
                        fallback = mode in fallback_modes
                        damaged_standard = fallback and mode not in (
                            'fallback_eink_web_unavailable', 'fallback_eink_missing_home', 'fallback_eink_catalog_badges_standard')
                        if damaged_standard:
                            standard_path.write_bytes(b'damaged EPUB fixture')
                        invalid_badge = mode == 'fallback_eink_catalog_badges_invalid'
                        receipt = (alternative if invalid_badge else path).parent/'receipt.txt'
                        original = receipt.read_bytes() if standard or invalid_badge or mode in paused_cases or mode in (
                            'damage', 'detail_damage', 'no_alternative', *retained_cases) else None
                        repair = mode in ('downloads_repair', 'downloads_repair_unwritable', 'downloads_missing_all')
                        missing = []
                        if mode == 'fallback_eink_web_unavailable':
                            missing.append(standard_path)
                        if mode in ('shelf_damage', 'downloads_missing_all'):
                            missing.append(path)
                        if (standard and mode != 'standard_menu') or mode == 'no_alternative' or repair:
                            missing.append(alternative)
                        if mode in retained_cases and mode != 'retained_menu':
                            missing.append(alternative)
                        if mode in ('paused_home_standard', 'paused_home_damaged'):
                            missing.append(alternative)
                        marker = alternative.parents[2] / ('.native-presence-' + alternative.parents[1].name)
                        stale = 'native-presence-v1\nkey=' + alternative.parent.name + '\ncopy=0\n'
                        if repair:
                            marker.write_text(stale)
                        if original is not None:
                            receipt.write_bytes(original+b'corrupt')
                        for hidden in missing:
                            hidden.rename(hidden.with_suffix('.hidden'))
                        case = dict(mode=mode, path=str(alternative if mode in ('record_alternative', 'record_outage', 'reopen_outage') else path),
                                    alternative=str(alternative))
                        if mode == 'record_standard':
                            case['path'] = str(standard_path)
                        if standard or fallback or mode.startswith('select_'):
                            case['standard'] = str(standard_path)
                        if mode.startswith(('paused_home_images', 'paused_home_index_images')):
                            illustration = root / 'large.png'
                            illustration.write_bytes(large_illustration())
                            case['large_image'] = str(illustration)
                        try:
                            child = subprocess.run([str(runtime/'luajit'), str(REPO/'spec/koreader/native_home_resume_probe.lua'),
                                                    str(REPO)], input=json.dumps(case), text=True,
                                                   env=env, cwd=runtime, capture_output=True, timeout=150)
                        except subprocess.TimeoutExpired as error:
                            trace = (error.stdout or b'')[-6000:] + (error.stderr or b'')[-6000:]
                            raise AssertionError(f'{width}x{height} {mode} timed out\n{trace.decode(errors="replace")}') from None
                        assert frame(child, 'WEREAD_NATIVE_HOME=', f'{width}x{height} {mode}') == dict(
                            ok=True, mode=mode, network_blocked=True)
                        if mode == 'reopen_outage':
                            assert (root/'outage-requests').read_text() == '503\n'
                        if damaged_standard:
                            assert standard_path.read_bytes() == b'damaged EPUB fixture'
                            standard_path.write_bytes(standard_bytes)
                        if original is not None:
                            assert receipt.read_bytes() == original+b'corrupt'
                            receipt.write_bytes(original)
                        for hidden in missing:
                            assert not hidden.exists()
                            hidden.with_suffix('.hidden').rename(hidden)
                        if repair:
                            expected = stale if mode != 'downloads_repair' else stale.replace(
                                alternative.parent.name, path.parent.name)
                            assert marker.read_text() == expected
                    assert standard_path.read_bytes() == standard_bytes
                    assert server.chapters == ['37', '38'] and server.valid and not server.leaked
        if read_entries:
            print('PASS: selected read entries at both screen sizes')
            return
        if download_filter_only:
            print('PASS: tapping a mixed-format download under each filter opened the selected copy at its own page at both sizes')
            return
        if checkpoint_retry_only:
            print('PASS: installed E-Ink reader recovered offline positions after SQLite contention during reading and sleep at both sizes')
            print('PASS: E-Ink reconnect saved the latest page after a turn during SQLite contention and reopened offline at both sizes')
            print('PASS: installed E-Ink reader saved the page and reminder after a connected progress outage and reopened offline at both sizes')
            return
        if catalog_selection_only:
            print('PASS: ordinary chapter catalog opens saved E-Ink copies online and offline at both sizes')
            print('PASS: missing ordinary catalog falls back to saved E-Ink chapters after HTTP 503 or 429 at both sizes')
            return
        if mixed_navigation_only:
            print('PASS: E-Ink reader opened adjacent chapters from paused full and selected downloads at both sizes')
            return
        if retained_resume_only:
            print('PASS: missing E-Ink continuation offered a verified earlier EPUB, with its page and note, at both sizes')
            return
        if duplicate_only or sidecar_only or dispatch_swap_only or shelf_cache_presence_only:
            return
        if paused_resume_only:
            print('PASS: home and Downloads recovered paused chapters and indexed positions, and rejected invalid catalogs at both sizes')
            print('PASS: paused chapters repaired and reused verified offline illustrations, including images over 8 MiB, at both sizes')
            print('PASS: home and shelf repaired published illustrations and reopened the verified page at both sizes')
            print('PASS: Downloads and the reader catalog repaired published illustrations at both sizes')
            print('PASS: offline search and saved notes repaired illustrations and located the exact source at both sizes')
            print('PASS: offline search, notes and chapter selection reopened with an unweighted catalog and preserved pending sync')
            return
        if not read_entries_only:
            print('PASS: E-Ink recovery offers a checked standard download, cancels a slow check and reopens its saved page at both sizes')
            print('PASS: standard reading outages and missing or damaged downloads offer saved E-Ink chapters at both sizes')
            print('PASS: the offline standard catalog offers only matching saved E-Ink copies at both sizes')
            print('PASS: long offline catalogs show checked E-Ink badges with regional redraws at both sizes')
            print('PASS: long offline catalogs check ordinary EPUBs in a worker and keep ordinary and E-Ink status in search results')
            print('PASS: offline reader shortcuts, progress and end-of-chapter offer only the matching E-Ink copy')
            print('PASS: E-Ink navigation can return to the exact regular EPUB or combined chapter offline at both sizes')
            print('PASS: combined offline search locates standard and E-Ink hits at both sizes')
        if offline_fallback_only:
            return
        print('PASS: native-only reading and catalogs from details and bookshelf, and offline details reopening at both sizes')
        print('PASS: preferred E-Ink reading with both authorizations from bookstore details and bookshelf at both sizes')
        print('PASS: partial downloads keep cloud chapter selection online and are selectable offline at both sizes')
        print('PASS: one-tap read from details and bookshelf to a verified cloud location at both sizes')
        print('PASS: raw TXT offsets and offline pages, including missing source and mismatched cloud offset at both sizes')
        print('PASS: one-tap read opens the first chapter of a confirmed unread book at both sizes')
        print('PASS: precise cloud continuation reuses the saved EPUB without its original at both sizes')
        print('PASS: a newly downloaded chapter saves the last offline page and reminder on close at both sizes')
        if not read_entries_only:
            print('PASS: off-shelf native downloads are searchable and open offline with missing cache markers at both sizes')
            print('PASS: installed native home resume, offline fresh process, both screen sizes')
            print('PASS: quick menu closes to WeRead home and reopens the same offline page at both sizes')
            print('PASS: normal KOReader close preserves the verified chapter chosen from the offline shelf at both sizes')
            print('PASS: quick offline turns save a reminder on close and preserve prior reminders at both sizes')
            print('PASS: missing E-Ink resume can open the standard downloaded page or cancel at both sizes')
            print('PASS: choose either available download, keep its saved page and reject a removed copy at both sizes')
    finally:
        server.shutdown()
        server.server_close()
        thread.join()


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--koreader', type=Path, required=True)
    parser.add_argument('--candidate', type=Path, help='use an existing release archive')
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument('--read-entries-only', action='store_true')
    modes.add_argument('--read-entry', choices=READ_ENTRIES, action='append')
    modes.add_argument('--offline-fallback-only', action='store_true')
    modes.add_argument('--checkpoint-retry-only', action='store_true')
    modes.add_argument('--catalog-selection-only', action='store_true')
    modes.add_argument('--mixed-navigation-only', action='store_true')
    modes.add_argument('--paused-resume-only', action='store_true')
    modes.add_argument('--retained-resume-only', action='store_true')
    modes.add_argument('--duplicate-only', action='store_true')
    modes.add_argument('--sidecar-only', action='store_true')
    modes.add_argument('--dispatch-swap-only', action='store_true')
    modes.add_argument('--shelf-cache-presence-only', action='store_true')
    modes.add_argument('--download-filter-only', action='store_true')
    args=parser.parse_args()
    run(args.koreader.resolve(), args.read_entries_only, args.offline_fallback_only, args.checkpoint_retry_only,
        args.catalog_selection_only, args.mixed_navigation_only, args.paused_resume_only, args.candidate,
        args.duplicate_only, args.sidecar_only, args.read_entry, args.retained_resume_only, args.dispatch_swap_only,
        args.shelf_cache_presence_only, args.download_filter_only)
