#!/usr/bin/env python3
"""Check the local EPUB picker, reading history, home shortcut and account shelf."""
import argparse
import hashlib
import os
from pathlib import Path
import shutil
import tempfile

from run_persistent_ui_probe import extract_candidate, run_child
from synthetic_upload_epub import build_reading, make_indexed_book


def digest(path):
    with path.open('rb') as source:
        return hashlib.file_digest(source, 'sha256').digest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--koreader', type=Path, required=True)
    parser.add_argument('--candidate', type=Path, required=True)
    parser.add_argument('--source-epub', type=Path, help='use a private test copy of the supplied EPUB')
    group = parser.add_mutually_exclusive_group()
    group.add_argument('--device-library-open-only', action='store_true', help='save an unread local EPUB and keep indexed account and local positions separate')
    group.add_argument('--device-read-later-only', action='store_true', help='verify standalone EPUB reading-list shortcuts after restarting')
    group.add_argument('--read-later-only', action='store_true', help='run offline reading-list cases with a saved WeRead EPUB')
    group.add_argument('--favorite-thoughts-only', action='store_true', help='verify offline favorite thoughts across restarts')
    group.add_argument('--favorite-entry-only', action='store_true', help='open favorite thoughts from a standalone EPUB and switch offline accounts')
    group.add_argument('--favorite-source-only', action='store_true', help='locate saved thought quotes in offline EPUB and E-Ink copies')
    group.add_argument('--device-library-only', action='store_true', help='browse, search and open a device library across offline restarts')
    group.add_argument('--device-library-cover-only', action='store_true', help='verify original and custom covers in the offline EPUB library')
    group.add_argument('--device-library-details-only', action='store_true', help='read embedded EPUB metadata without opening the book')
    group.add_argument('--marks-only', action='store_true', help='verify native marks across two offline restarts')
    group.add_argument('--history-only', action='store_true', help='run the multi-book restart cases')
    args = parser.parse_args()
    runtime = args.koreader.resolve()
    probe = Path(__file__).resolve().parent.parent / 'spec/koreader/device_epub_probe.lua'
    for width, height, dpi in ((600, 800, 167), (1264, 1680, 300)):
        with tempfile.TemporaryDirectory(prefix='weread-device-epub-', dir='/dev/shm') as directory:
            root = Path(directory)
            profile, library, xdg = root / 'profile', root / 'books', root / 'xdg'
            (profile / 'plugins').mkdir(parents=True)
            library.mkdir()
            xdg.mkdir(mode=0o700)
            extract_candidate(args.candidate, profile / 'plugins')
            epub = library / '本机测试 reading.EPUB'
            if args.source_epub:
                shutil.copyfile(args.source_epub, epub)
            else:
                epub.write_bytes(build_reading())
            (library / 'unrelated.txt').write_text('This file should be hidden by the EPUB picker.')
            original_digest = digest(epub)
            moved = library / 'moved.EPUB'
            env = dict(os.environ, KO_HOME=str(profile), XDG_RUNTIME_DIR=str(xdg),
                       EMULATE_READER='1', SDL_VIDEODRIVER='dummy', LD_LIBRARY_PATH=str(runtime / 'libs'),
                       EMULATE_BW_SCREEN='1', EMULATE_BB_TYPE='BB8', EMULATE_READER_W=str(width),
                       EMULATE_READER_H=str(height), EMULATE_READER_DPI=str(dpi))
            def run(stage, book, environment, *extra):
                command = [str(runtime / 'luajit'), str(probe), stage, str(book), *map(str, extra)]
                code, output, repaint = run_child(command, environment, b'', runtime)
                marker = f'PASS: device EPUB {stage}, '.encode()
                results = [line for line in output.splitlines() if line.startswith(marker)]
                if code or repaint or len(results) != 1:
                    if not args.source_epub:
                        print(output.decode(errors='replace')[-3000:])
                    raise AssertionError(f'{width}×{height} {stage}: native EPUB verification failed')
                print(f'{width}×{height} {results[0].decode()}', flush=True)

            if args.device_library_open_only:
                if args.source_epub:
                    parser.error('--device-library-open-only uses an indexed synthetic WeRead EPUB')
                book = make_indexed_book(library)
                initial = digest(book)
                for stage in ('lib-open-save', 'lib-open-account', 'lib-open-reopen'):
                    run(stage, book, env)
                assert digest(book) == initial and not (profile / 'unexpected-request').exists()
                continue

            if args.favorite_thoughts_only:
                for stage in ('favorite-browser-seed', 'favorite-browser-browse', 'favorite-browser-removed',
                              'favorite-browser-card', 'favorite-browser-card-reopen'):
                    run(stage, epub, env)
                assert digest(epub) == original_digest and not (profile / 'unexpected-request').exists()
                continue

            if args.device_library_only:
                collection = library / '外出书库'
                collection.mkdir()
                target = collection / epub.name
                epub.rename(target)
                for subdir in ('第一组', '第二组', '.hidden', 'backup.sdr'):
                    child = collection / subdir
                    child.mkdir()
                    (child / epub.name).write_bytes(build_reading())
                (collection / 'notes.txt').write_text('non-EPUB file')
                for stage in ('library-select', 'library-search', 'library-resume'):
                    run(stage, epub, env, collection)
                detached = root / 'detached'
                collection.rename(detached)
                run('library-missing', epub, env, collection)
                detached.rename(collection)
                run('library-recovered', epub, env, collection)
                many = collection / '丛书'
                many.mkdir()
                small_epub = build_reading()
                for number in range(300, 0, -1):
                    (many / f'第{number}册.epub').write_bytes(small_epub)
                run('library-many', epub, env, collection)
                assert digest(target) == original_digest and not (profile / 'unexpected-request').exists()
                continue

            if args.device_library_cover_only:
                if args.source_epub:
                    parser.error('--device-library-cover-only uses synthetic pixel fixtures')
                from device_library_cover_fixture import cover_png, with_cover
                covered = library / 'cover.epub'
                covered.write_bytes(with_cover())
                covered_digest = digest(covered)
                run('book-cover-original', covered, env)
                custom = covered.with_suffix('.sdr')
                custom.mkdir()
                (custom / 'cover.png').write_bytes(cover_png(48, 74, 182, 15))
                run('book-cover-custom', covered, env)
                run('book-cover-missing', epub, env)
                run('book-cover-stale', covered, env)
                assert list(custom.iterdir()) == [custom / 'cover.png']
                assert not epub.with_suffix('.sdr').exists()
                (custom / 'cover.png').unlink()
                custom.rmdir()
                (library / 'replacement.bin').write_bytes(with_cover(76, 140))
                run('book-cover-current', covered, env)
                assert digest(covered) == covered_digest and digest(epub) == original_digest
                assert not (profile / 'unexpected-request').exists()
                continue

            if args.device_library_details_only:
                from xml.etree import ElementTree
                from zipfile import ZipFile
                import json
                with ZipFile(epub) as z:
                    container = ElementTree.fromstring(z.read('META-INF/container.xml'))
                    package = container.find('.//{*}rootfile').attrib['full-path']
                    meta = ElementTree.fromstring(z.read(package)).find('{*}metadata')
                    reference = {key: meta.findtext('{*}' + key) for key in ('title', 'creator', 'language')}
                assert reference['title'] and reference['creator']
                wanted = root / 'expected.json'
                wanted.write_text(json.dumps(reference, ensure_ascii=False), encoding='utf-8')
                bad = library / 'damaged.epub'
                bad.write_bytes(b'not an EPUB')
                run('lib-details-read', epub, env, wanted, bad)
                run('lib-details-reopen', epub, env, wanted, bad)
                assert digest(epub) == original_digest and not (profile / 'unexpected-request').exists()
                continue

            if args.favorite_entry_only:
                source = make_indexed_book(library)
                run('fav-entry-seed', source, env)
                assert (source.parent / 'thoughts.db').is_file()
                shutil.rmtree(source.parent)
                for stage in ('fav-entry-reader', 'fav-entry-switch'):
                    run(stage, epub, env)
                assert digest(epub) == original_digest and not (profile / 'unexpected-request').exists()
                continue

            if args.favorite_source_only:
                for stage in ('seed', 'web-html', 'web-txt', 'eink-html', 'eink-txt'):
                    run('favorite-source-' + stage, epub, env)
                assert not (profile / 'unexpected-request').exists()
                continue

            if args.device_read_later_only:
                for stage in ('later-device-save', 'later-device-history', 'later-device-resume'):
                    run(stage, epub, env)
                epub.rename(moved)
                replacement = make_indexed_book(library)
                shutil.copyfile(replacement, epub)
                replacement_digest = digest(epub)
                run('later-device-replaced', epub, env)
                run('later-device-removed', epub, env)
                assert digest(epub) == replacement_digest and digest(moved) == original_digest
                assert not (profile / 'unexpected-request').exists()
                continue

            if args.read_later_only:
                if args.source_epub:
                    parser.error('--read-later-only uses an indexed synthetic WeRead book')
                indexed = make_indexed_book(library)
                before = digest(indexed)
                for stage in ('later-account-add', 'later-account-reopen', 'later-account-forget', 'later-account-many'):
                    run(stage, indexed, env)
                assert digest(indexed) == before and not (profile / 'unexpected-request').exists()
                continue

            if not args.history_only:
                # These tests write a real KOReader sidecar. Keep the library and the profile
                # separate so the first-open and history scenarios below start untouched.
                marks_book = epub
                marks_profile = profile
                if not args.marks_only:
                    marks_profile = root / 'marks-profile'
                    (marks_profile / 'plugins').mkdir(parents=True)
                    extract_candidate(args.candidate, marks_profile / 'plugins')
                    marks_book = library / 'bookmarks.epub'
                    shutil.copyfile(epub, marks_book)
                for stage in ('marks-add', 'marks-find', 'marks-removed'):
                    run(stage, marks_book, dict(env, KO_HOME=str(marks_profile)))
                assert digest(marks_book) == original_digest and not (marks_profile / 'unexpected-request').exists()
                if args.marks_only:
                    continue

            if not args.source_epub:
                indexed_book = make_indexed_book(library)
                indexed_book.with_name('companion.epub').write_bytes(build_reading())
                indexed_digest = digest(indexed_book)
            if not args.history_only:
                stages = ['open', 'home-resume', 'forget', 'reopen']
                if not args.source_epub:
                    stages.insert(2, 'native-read')
                for stage in stages:
                    run(stage, epub, env)
                epub.rename(moved)
                run('moved', epub, env, moved)
                if not args.source_epub:
                    for stage in ('managed-switch', 'managed-home'):
                        run(stage, indexed_book, env)
            history_profile = root / 'history-profile'
            (history_profile / 'plugins').mkdir(parents=True)
            extract_candidate(args.candidate, history_profile / 'plugins')
            editions = []
            for directory_name in ('first-edition', 'second-edition'):
                directory = library / directory_name
                directory.mkdir()
                edition = directory / 'book.epub'
                shutil.copyfile(epub if args.history_only else moved, edition)
                editions.append(edition)
            for stage, index in (('history-first', 0), ('history-second', 1),
                                 ('history-reopen', 0), ('history-reopen-second', 1),
                                 ('history-remove', 1), ('history-check', 0)):
                run(stage, editions[index], dict(env, KO_HOME=str(history_profile)))
            assert all(digest(edition) == original_digest for edition in editions)
            assert digest(epub if args.history_only else moved) == original_digest, 'the EPUB changed during the reading test'
            if not args.source_epub:
                assert digest(indexed_book) == indexed_digest, 'the indexed EPUB changed'
            assert not (profile / 'unexpected-request').exists(), 'a worker attempted a WeRead request'
            assert not (history_profile / 'unexpected-request').exists(), 'the history attempted a WeRead request'


if __name__ == '__main__':
    main()
