#!/usr/bin/env python3
"""Check independent native starts from the EPUB picker, home shortcut and shelf."""
import argparse
import hashlib
import os
from pathlib import Path
import shutil
import tempfile
import zipfile

from run_persistent_ui_probe import extract_candidate, run_child
from synthetic_upload_epub import build_reading


def digest(path):
    with path.open('rb') as source:
        return hashlib.file_digest(source, 'sha256').digest()


def make_indexed_book(directory):
    folder = directory / '900001'
    folder.mkdir()
    book = folder / 'indexed.epub'
    book.write_bytes(build_reading())
    with zipfile.ZipFile(book, 'a') as archive:
        checksum = hashlib.sha256(archive.read('EPUB/chapter.xhtml')).hexdigest()
        identity = f'schema=1\nbook_id=900001\nbook_version=1\nchapter_count=1\ntext_digest={checksum}\n'.encode()
        archive.writestr('OEBPS/weread-source.txt', identity + b'source_id=' + hashlib.sha256(identity).hexdigest().encode() + b'\n')
    return book


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--koreader', type=Path, required=True)
    parser.add_argument('--candidate', type=Path, required=True)
    parser.add_argument('--source-epub', type=Path, help='use a private test copy of the supplied EPUB')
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
            stages = ['open', 'home-resume', 'forget', 'reopen', 'moved']
            if not args.source_epub:
                stages.insert(2, 'native-read')
            scenarios = [(stage, epub) for stage in stages]
            if not args.source_epub:
                indexed_book = make_indexed_book(library)
                indexed_digest = digest(indexed_book)
                scenarios.extend((stage, indexed_book) for stage in ('managed-switch', 'managed-home'))
            for stage, book in scenarios:
                command = [str(runtime / 'luajit'), str(probe), stage, str(book)]
                if stage == 'moved':
                    epub.rename(moved)
                    command.append(str(moved))
                code, output, repaint = run_child(command, env, b'', runtime)
                marker = f'PASS: device EPUB {stage}, '.encode()
                results = [line for line in output.splitlines() if line.startswith(marker)]
                if code or repaint or len(results) != 1:
                    if not args.source_epub:
                        print(output.decode(errors='replace')[-3000:])
                    raise AssertionError(f'{width}×{height} {stage}: native EPUB verification failed')
                print(f'{width}×{height} {results[0].decode()}', flush=True)
            assert digest(moved) == original_digest, 'the EPUB changed during the reading test'
            if not args.source_epub:
                assert digest(indexed_book) == indexed_digest, 'the indexed EPUB changed'
            assert not (profile / 'unexpected-request').exists(), 'a worker attempted a WeRead request'


if __name__ == '__main__':
    main()
