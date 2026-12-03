#!/usr/bin/env python3
"""Reopen previously exported notes using packaged KOReader and a private profile."""
import argparse
import os
from pathlib import Path
import tempfile

from run_persistent_ui_probe import extract_candidate, run_child


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--koreader', type=Path, required=True)
    parser.add_argument('--candidate', type=Path, required=True)
    parser.add_argument('--width', type=int, default=600)
    parser.add_argument('--height', type=int, default=800)
    parser.add_argument('--dpi', type=int, default=167)
    args = parser.parse_args()
    runtime = args.koreader.resolve()
    probe = Path(__file__).resolve().parent.parent / 'spec/koreader/exported_notes_probe.lua'
    with tempfile.TemporaryDirectory(prefix='weread-exported-notes-', dir='/dev/shm') as directory:
        root = Path(directory)
        profile, xdg = root / 'profile', root / 'xdg'
        xdg.mkdir(mode=0o700)
        (profile / 'plugins').mkdir(parents=True)
        extract_candidate(args.candidate, profile / 'plugins')
        env = dict(os.environ, KO_HOME=str(profile), XDG_RUNTIME_DIR=str(xdg), EMULATE_READER='1',
                   EMULATE_BW_SCREEN='1', EMULATE_BB_TYPE='BB8', EMULATE_READER_W=str(args.width),
                   EMULATE_READER_H=str(args.height), EMULATE_READER_DPI=str(args.dpi),
                   SDL_VIDEODRIVER='dummy', LD_LIBRARY_PATH=str(runtime / 'libs'))
        for stage in ('export', 'reopen'):
            code, out, repaint = run_child([str(runtime / 'luajit'), str(probe), stage], env, b'', runtime)
            passes = [line for line in out.decode(errors='replace').splitlines() if line.startswith('PASS:')]
            if code or repaint or len(passes) != 1:
                print(out.decode(errors='replace')[-3000:])
                return 1
            print(passes[0])
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
