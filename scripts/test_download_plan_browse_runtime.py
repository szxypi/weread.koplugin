#!/usr/bin/env python3
"""Verify offline download task lists and opening an indexed book after restart."""
import argparse
import os
from pathlib import Path
import tempfile

from run_persistent_ui_probe import extract_candidate, run_child
from synthetic_upload_epub import make_indexed_book


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--koreader', type=Path, required=True)
    parser.add_argument('--candidate', type=Path, required=True)
    suites = {'task-lists': ('save', 'reopen'), 'direct': ('direct', 'direct-reopen'),
              'saved-chapters': ('saved-chapters', 'saved-chapters-reopen'),
              'eink-chapters': ('eink-chapters', 'eink-chapters-reopen'),
              'home-queue': ('home-queue', 'home-queue-reopen')}
    parser.add_argument('--suite', choices=suites, help='run just this sequence of offline checks')
    args = parser.parse_args()
    stages = suites[args.suite] if args.suite else sum(suites.values(), ())
    runtime = args.koreader.resolve()
    source = Path(__file__).resolve().parent.parent
    probe = source / 'spec/koreader/download_plan_browse_probe.lua'
    for width, height, dpi in ((600, 800, 167), (1264, 1680, 300)):
        with tempfile.TemporaryDirectory(prefix='weread-task-browse-', dir='/dev/shm') as root:
            profile, xdg = Path(root) / 'profile', Path(root) / 'xdg'
            xdg.mkdir(mode=0o700)
            (profile / 'plugins').mkdir(parents=True)
            extract_candidate(args.candidate, profile / 'plugins')
            env = dict(os.environ, KO_HOME=str(profile), XDG_RUNTIME_DIR=str(xdg), EMULATE_READER='1',
                       EMULATE_BW_SCREEN='1', EMULATE_BB_TYPE='BB8', EMULATE_READER_W=str(width),
                       EMULATE_READER_H=str(height), EMULATE_READER_DPI=str(dpi),
                       SDL_VIDEODRIVER='dummy', LD_LIBRARY_PATH=str(runtime / 'libs'))
            indexed = make_indexed_book(Path(root))
            for stage in stages:
                code, out, repaint = run_child(
                    [str(runtime / 'luajit'), str(probe), str(source), stage, str(indexed)], env, b'', runtime)
                output = out.decode(errors='replace')
                passes = [line for line in output.splitlines() if line.startswith('PASS:')]
                if code or repaint or len(passes) != 1:
                    print(output[-3500:])
                    return 1
                print(f'{width}×{height} {passes[0]}', flush=True)
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
