#!/usr/bin/env python3
"""Run a pinned project simulation runner as a durable host user service.

No native tool session ID is needed on resume. Never restart an existing label.
Detailed source/oracle/compiler snapshots remain the responsibility of the runner.
"""
import argparse
import fcntl
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
ALLOWED = {'run_m5_compositor_timing.py','run_m5_intro_timing.py','run_m2_mixer.py','run_m5_volume_timing.py','run_m5_frontend.py','run_m5_mmio.py','run_m5_memory.py','run_m5_video.py','run_m5_audio.py','run_m5_profile.py','run_m5_machine.py','collect_m5_fit_review.py','run_m5_reference.py','collect_m4_fit_review.py','run_m4_sdram_fitcheck.py','run_m4_roz_linepipe.py','run_m4_reset_hold.py','run_m4_tag_inference.py','run_m4_roz_rdw.py','run_m4_roz_victimpipe.py','run_m4_roz_reset_owner.py','run_m4_roz_tags.py','run_m4_fast_continue.py','run_m4_machine_diag.py','run_m4_fast.py','run_m4_rgb_continue.py','run_m4_audio_state.py','run_m4_controls.py','run_m4_machine.py','run_m4_sprite.py','run_m4_rgb.py','run_m4_video.py','run_m4_audio.py','run_m4_memory.py','run_m4_mmio.py','run_m4_lvc_external.py','run_m4_road_psram.py','run_m4_lvc_continuous.py','run_m4_lvc_candidate.py','run_m4_roz_shared.py', 'run_m4_video_ram.py', 'run_m4_lvc_baseline.py', 'run_m4_road_state.py', 'run_m4_k053250.py', 'run_m4_reference.py'}


def now():
    return datetime.now(timezone.utc).isoformat()


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def save(path, record):
    temp = path.with_suffix('.tmp')
    temp.write_text(json.dumps(record, indent=2) + '\n')
    temp.replace(path)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=['start', 'run', 'status', 'finish'])
    parser.add_argument('label')
    parser.add_argument('runner', nargs='?', choices=sorted(ALLOWED))
    parser.add_argument('runner_args', nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if not re.fullmatch(r'[a-z0-9][a-z0-9-]{0,47}', args.label):
        raise SystemExit('Use a fresh lowercase label, max48 characters')
    folder = ROOT / 'build/jobs' / args.label
    status = folder / 'status.json'
    if args.action == 'start':
        if args.runner is None:
            raise SystemExit('Choose an allowed project simulation runner')
        runner = ROOT / 'scripts' / args.runner
        forwarded = args.runner_args
        if forwarded[:1] == ['--']:
            forwarded = forwarded[1:]
        folder.mkdir(parents=True, exist_ok=False)
        record = {
            'label': args.label, 'unit': 'pregx-job-' + args.label + '.service',
            'state': 'launch_requested', 'created_utc': now(),
            'command': [sys.executable, str(runner)] + forwarded,
            'frozen_sha256': {str(p): sha(p) for p in
                [Path(__file__).resolve(), runner, ROOT / 'scripts/env.sh']},
            'scope': 'Process persistence/exit record only; runner manifests qualify actual simulation inputs/results.',
        }
        save(status, record)
        env = os.environ.copy()
        env.setdefault('XDG_RUNTIME_DIR', '/run/user/' + str(os.getuid()))
        result = subprocess.run(['systemd-run', '--user', '--no-block', '--collect',
            '--unit=' + record['unit'], '--property=WorkingDirectory=' + str(ROOT),
            '--property=KillMode=control-group', '--property=RuntimeMaxSec=9h',
            '--property=CPUAccounting=yes',
            '--property=ExecStopPost=' + sys.executable + ' ' + str(Path(__file__).resolve()) +
                ' finish ' + args.label,
            sys.executable, str(Path(__file__).resolve()), 'run', args.label],
            env=env, capture_output=True, text=True)
        (folder / 'launch.log').write_text(result.stdout + result.stderr)
        if result.returncode:
            record.update(state='launch_failed', exit_code=result.returncode, finished_utc=now())
            save(status, record)
        print(result.stdout + result.stderr, end='')
        print('Checkpoint: ' + str(status))
        return result.returncode
    record = json.loads(status.read_text())
    if args.action == 'status':
        print(json.dumps(record, indent=2))
        return 0
    if args.action == 'finish':
        # Runs on the host after the entire service control group stopped,
        # including timeout/signal/OOM paths that bypass the Python return.
        record['service_result'] = os.environ.get('SERVICE_RESULT', 'unknown')
        record['service_exit_code'] = os.environ.get('EXIT_CODE')
        record['service_exit_status'] = os.environ.get('EXIT_STATUS')
        record['service_stopped_utc'] = now()
        if record['state'] in ('running', 'launch_requested'):
            record.update(state='interrupted', exit_code=None, finished_utc=now(),
                          error='Service stopped before the runner returned; inspect logs and service result, never restart blindly.')
        save(status, record)
        return 0
    lock = (folder / 'owner.lock').open('w')
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        raise SystemExit('Another process already owns this job')
    if record['state'] != 'launch_requested':
        raise SystemExit('Existing job was already started; inspect status instead')
    unchanged = all(sha(Path(p)) == h for p, h in record['frozen_sha256'].items())
    if not unchanged:
        record.update(state='failed', error='Launcher/runner/environment changed before execution',
                      exit_code=1, finished_utc=now())
        save(status, record)
        return 1
    record.update(state='running', started_utc=now(), pid=os.getpid())
    save(status, record)
    code = 1
    try:
        # Constant shell program; all runner arguments stay positional, without
        # interpolation. The child inherits the pinned read-only toolchain.
        with (folder / 'run.log').open('wb') as output:
            result = subprocess.run(['/bin/bash', '-c',
                'source scripts/env.sh\nexec "$@"', 'pregx-native-job'] + record['command'],
                cwd=ROOT, stdin=subprocess.DEVNULL, stdout=output, stderr=subprocess.STDOUT)
        code = result.returncode
    except Exception as exc:
        record['error'] = str(exc)
    record['frozen_inputs_unchanged'] = all(sha(Path(p)) == h for p, h in record['frozen_sha256'].items())
    if not record['frozen_inputs_unchanged']:
        record['error'] = 'Launcher/runner/environment changed while active'
        code = 1
    (folder / 'run.exit').write_text(str(code) + '\n')
    record.update(state='awaiting_review' if code == 0 else 'failed', exit_code=code,
                  finished_utc=now(), child_reaped=True,
                  log_sha256=sha(folder / 'run.log'))
    save(status, record)
    return code


if __name__ == '__main__':
    raise SystemExit(main())
