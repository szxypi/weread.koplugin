#!/usr/bin/env python3
"""Open an EPUB from a fresh plugin menu and resume it after a native restart."""
import argparse
import hashlib
import os
from pathlib import Path
import shutil
import tempfile

from run_persistent_ui_probe import extract_candidate, run_child
from synthetic_upload_epub import build_reading


def digest(path):
    with path.open('rb') as source:
        return hashlib.file_digest(source, 'sha256').digest()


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
            env = dict(os.environ, KO_HOME=str(profile), XDG_RUNTIME_DIR=str(xdg),
                       EMULATE_READER='1', SDL_VIDEODRIVER='dummy', LD_LIBRARY_PATH=str(runtime / 'libs'),
                       EMULATE_BW_SCREEN='1', EMULATE_BB_TYPE='BB8', EMULATE_READER_W=str(width),
                       EMULATE_READER_H=str(height), EMULATE_READER_DPI=str(dpi))
            for stage in ('open', 'reopen'):
                code, output, repaint = run_child([str(runtime / 'luajit'), str(probe), stage, str(epub)],
                                                  env, b'', runtime)
                marker = f'PASS: device EPUB {stage}, '.encode()
                results = [line for line in output.splitlines() if line.startswith(marker)]
                if code or repaint or len(results) != 1:
                    if not args.source_epub:
                        print(output.decode(errors='replace')[-3000:])
                    raise AssertionError(f'{width}×{height} {stage}: native EPUB verification failed')
                print(f'{width}×{height} {results[0].decode()}', flush=True)
            assert digest(epub) == original_digest, 'the EPUB changed during the reading test'
            assert not (profile / 'unexpected-request').exists(), 'a worker attempted a WeRead request'


if __name__ == '__main__':
    main()
