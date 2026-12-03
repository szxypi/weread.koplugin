#!/usr/bin/env python3
"""Exercise the installed chapter picker's offline queue and explicit resume."""
import argparse
import json
import os
from pathlib import Path
import tempfile
import threading

import mock_weread
from run_persistent_ui_probe import extract_candidate, run_child


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--koreader', type=Path, required=True)
    parser.add_argument('--candidate', type=Path, required=True)
    args = parser.parse_args()
    runtime = args.koreader.resolve()
    source = Path(__file__).resolve().parent.parent
    probe = source / 'spec/koreader/offline_selected_download_probe.lua'
    for width, height, dpi in ((600, 800, 167), (1264, 1680, 300)):
        with tempfile.TemporaryDirectory(prefix='weread-queue-selection-', dir='/dev/shm') as temporary:
            profile, xdg = Path(temporary) / 'profile', Path(temporary) / 'xdg'
            xdg.mkdir(mode=0o700)
            (profile / 'plugins').mkdir(parents=True)
            extract_candidate(args.candidate, profile / 'plugins')
            server = mock_weread.MockServer(0)
            server.control['catalog_source_version'] = 7
            threading.Thread(target=server.serve_forever, daemon=True).start()
            chapters = mock_weread.CHAPTERS
            fixture = json.dumps({'book': mock_weread.BOOKS[0], 'chapters': chapters}).encode()
            env = dict(os.environ, KO_HOME=str(profile), XDG_RUNTIME_DIR=str(xdg), EMULATE_READER='1',
                       EMULATE_BW_SCREEN='1', EMULATE_BB_TYPE='BB8',
                       EMULATE_READER_W=str(width), EMULATE_READER_H=str(height), EMULATE_READER_DPI=str(dpi),
                       SDL_VIDEODRIVER='dummy', LD_LIBRARY_PATH=str(runtime / 'libs'),
                       WEREAD_MOCK_PORT=str(server.server_port))
            try:
                for stage in ('save', 'reopen', 'changed', 'version', 'resume'):
                    # Change an unselected chapter without affecting selected IDs or ordinals.
                    mock_weread.CHAPTERS = chapters[:-1] + [dict(chapters[-1],title='Changed')] if stage=='changed' else chapters
                    server.control['catalog_source_version'] = 8 if stage=='version' else 7
                    before = server.request_totals.copy()
                    code, out, repaint = run_child(
                        [str(runtime / 'luajit'), str(probe), str(source), stage], env, fixture, runtime)
                    output = out.decode(errors='replace')
                    passes = [line for line in output.splitlines() if line.startswith('PASS:')]
                    if code or repaint or len(passes) != 1:
                        print(output[-5000:], flush=True)
                        return 1
                    requests = server.request_totals - before
                    if stage in ('save', 'reopen'):
                        assert not requests, f'{stage} made a network request'
                    else:
                        catalog = sum(count for (path,_),count in requests.items() if path=='/web/book/chapterInfos')
                        assert catalog==1, f'{stage}: {requests}'
                        shard = sum(count for (path,_),count in requests.items() if path=='/web/book/chapter/e_0')
                        assert shard==(2 if stage=='resume' else 0), f'{stage}: {requests}'
                        assert not any(path=='/web/book/read' for path,_ in requests)
                    print(f'{width}×{height} {passes[0]}', flush=True)
            finally:
                mock_weread.CHAPTERS = chapters
                server.shutdown()
                server.server_close()
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
