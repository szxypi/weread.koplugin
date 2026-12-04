#!/usr/bin/env python3
"""Check interrupted article selection in three packaged KOReader processes."""
import argparse
import os
from pathlib import Path
import subprocess
import threading

from mock_weread import MockServer, prepare

REPO = Path(__file__).resolve().parent.parent


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--koreader', type=Path, required=True)
    parser.add_argument('--run-dir', type=Path, required=True)
    parser.add_argument('--width', type=int, default=600)
    parser.add_argument('--height', type=int, default=800)
    parser.add_argument('--dpi', type=int, default=167)
    parser.add_argument('--queue-offline', action='store_true')
    args = parser.parse_args()
    root, runtime = args.run_dir.resolve(), args.koreader.resolve()
    server = MockServer(0)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        prepare(root, runtime, server.server_port, args.width, args.height, args.dpi)
        (root/'xdg').mkdir(mode=0o700)
        env = os.environ | dict(KO_HOME=str(root/'profile'), XDG_RUNTIME_DIR=str(root/'xdg'),
                                LD_LIBRARY_PATH=str(runtime/'libs'), EMULATE_READER='1',
                                EMULATE_READER_W=str(args.width), EMULATE_READER_H=str(args.height),
                                EMULATE_READER_DPI=str(args.dpi), EMULATE_BW_SCREEN='1', EMULATE_BB_TYPE='BB8')
        fixture = REPO/'spec/koreader/mp_batch_selection_restart.lua'
        phases = ('queue', 'resume_queued', 'queued_finished') if args.queue_offline else ('start', 'continue', 'finished')
        for phase in phases:
            log = root/'evidence'/(phase+'.log')
            with log.open('wb') as output:
                result = subprocess.run(['./luajit', str(fixture), phase], cwd=runtime, env=env,
                                        stdout=output, stderr=subprocess.STDOUT, timeout=90)
            text = log.read_text(errors='replace')
            if result.returncode or 'PASS:' not in text or '[WeRead] forceRePaint failed:' in text:
                print(text[-6000:])
                raise SystemExit(1)
            if args.queue_offline and phase == 'queue':
                # The fixture's counter reads are not WeRead requests.
                assert all(route == '/__state' for route, _ in server.request_totals), 'queueing offline made a WeRead request'
        assert server.request_totals[('/web/mp/content', '')] == 2
        assert server.request_totals[('/web/book/read', '')] == 0
        path = 'offline queued' if args.queue_offline else 'interrupted'
        print(f'PASS: {path} article selection survived app exit, continued once and cleared at {args.width}×{args.height}')
    finally:
        server.shutdown()
        thread.join()
        server.server_close()


if __name__ == '__main__':
    main()
