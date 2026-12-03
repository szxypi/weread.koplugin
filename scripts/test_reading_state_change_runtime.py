#!/usr/bin/env python3
"""Opt-in packaged KOReader status change menu test with synthetic transport only."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile
import zipfile

from run_persistent_ui_probe import extract_candidate, run_child

FRAME = b'\nWEREAD_READING_CHANGE_RESULT='


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--koreader', type=Path, required=True)
    parser.add_argument('--run-dir', type=Path, required=True)
    parser.add_argument('--width', type=int, default=600)
    parser.add_argument('--height', type=int, default=800)
    parser.add_argument('--dpi', type=int, default=167)
    args = parser.parse_args()
    root = args.run_dir.resolve()
    root.mkdir(parents=True, exist_ok=False)
    repo = Path(__file__).resolve().parent.parent
    candidate = root / 'candidate.zip'
    subprocess.run(['bash', str(repo / 'scripts/package_release.sh'), str(candidate)], check=True, capture_output=True)
    report = {'result': 'UNVERIFIED', 'profile_removed': False, 'installed_bytes_match': False}
    temporary = None
    try:
        with tempfile.TemporaryDirectory(prefix='weread-reading-change-', dir='/dev/shm') as temporary:
            profile = Path(temporary) / 'profile'
            (profile / 'plugins').mkdir(parents=True)
            xdg = Path(temporary) / 'xdg'
            xdg.mkdir(mode=0o700)
            extract_candidate(candidate, profile / 'plugins')
            shots = root / 'screenshots'
            shots.mkdir()
            env = dict(os.environ, KO_HOME=str(profile), XDG_RUNTIME_DIR=str(xdg), EMULATE_READER='1',
                       EMULATE_BW_SCREEN='1', EMULATE_BB_TYPE='BB8', EMULATE_READER_W=str(args.width),
                       EMULATE_READER_H=str(args.height), EMULATE_READER_DPI=str(args.dpi),
                       WEREAD_READING_CHANGE_SHOTS=str(shots))
            command = [str(args.koreader.resolve() / 'luajit'), str(repo / 'spec/koreader/reading_state_change_ui_probe.lua')]
            report['stages'] = []
            for reopening, phase in (('0', 'pending_saved'), ('1', 'prepared_saved'), ('2', 'complete'),
                                     ('3', 'requests_saved'), ('4', 'requests_reviewed')):
                code, out, repaint = run_child(command, env | {'WEREAD_READING_CHANGE_REOPEN': reopening},
                                               b'', args.koreader.resolve(), timeout=150)
                if len(out) > 4 * 1024 * 1024 or out.count(FRAME) != 1:
                    raise ValueError('native_frame')
                stage = json.loads(out.split(FRAME)[1])
                report['stages'].append(stage)
                if code or repaint or stage['result'] != 'PASS' or stage['phase'] != phase:
                    raise ValueError('native_acceptance')
                if reopening == '2' and stage.get('filtered_prepared_and_review_status') is not True:
                    raise ValueError('offline_change_status')
                if reopening == '4' and not (stage.get('saved_positions') is True and
                                               stage.get('filtered_offline_changes') is True and
                                               stage.get('filtered_offline_change_status') is True and
                                               stage.get('filtered_saved_positions') is True and
                                               stage.get('filtered_saved_position_status') is True and
                                               stage.get('retired_offscreen_position_actions') is True and
                                               stage.get('resumed_pending_position') is True and
                                               stage.get('resumed_imported_pending_position') is True and
                                               stage.get('resumed_pending_position_in_full_epub') is True and
                                               stage.get('resumed_pending_position_in_single_epub') is True and
                                               stage.get('resumed_pending_position_from_paused_full_download') is True and
                                               stage.get('resumed_pending_position_from_paused_selected_download') is True and
                                               stage.get('resumed_exact_txt_from_paused_full_download') is True and
                                               stage.get('resumed_exact_txt_from_paused_selected_download') is True and
                                               stage.get('unproved_estimated_position_rejected') is True and
                                               stage.get('stale_pending_epub_rejected') is True and
                                               stage.get('refused_pending_archive_at_dispatch') is True and
                                               stage.get('refused_newer_pending_at_dispatch') is True and
                                               stage.get('refused_native_pending_archive_at_dispatch') is True and
                                               stage.get('refused_newer_native_pending_at_dispatch') is True and
                                               stage.get('resumed_native_offline_reminder') is True and
                                               stage.get('resumed_native_reminder_after_index_recovery') is True and
                                               stage.get('resumed_equivalent_native_offline_reminder') is True and
                                               stage.get('advanced_equivalent_native_offline_reminder') is True and
                                               stage.get('cancelled_native_unsent_position') is True and
                                               stage.get('removed_native_offline_reminder') is True and
                                               stage.get('reviewed_native_position') is True):
                    raise ValueError('saved_positions')
            with zipfile.ZipFile(candidate) as archive:
                for item in archive.infolist():
                    if not item.is_dir():
                        assert (profile / 'plugins' / item.filename).read_bytes() == archive.read(item)
            report.update(result='PASS', installed_bytes_match=True)
    except Exception:
        pass
    finally:
        report['profile_removed'] = temporary is not None and not Path(temporary).exists()
        (root / 'result.json').write_text(json.dumps(report, indent=2) + '\n')
    print(json.dumps(report))
    return int(report['result'] != 'PASS' or not report['profile_removed'])


if __name__ == '__main__':
    raise SystemExit(main())
