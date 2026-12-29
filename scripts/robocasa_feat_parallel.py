"""Run the feat unseen plan with bounded concurrency and one process per episode.

Called by robocasa_feat_unseen.sh after its usual configuration and service checks.
The scheduler never retries an episode and never passes credentials on argv.
"""
from __future__ import annotations

import argparse
from dataclasses import dataclass
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time


@dataclass
class Job:
    task: str
    seed: int
    command: list[str]
    directory: Path

    @property
    def identity(self):
        return f'{self.task}_s{self.seed}'


def stop_processes(running, grace_s=20):
    # Give Episode/finally and ffmpeg time to finish the partial records.
    for proc, _, _ in running:
        if proc.poll() is None:
            try:
                os.killpg(proc.pid, signal.SIGINT)
            except ProcessLookupError:
                pass
    deadline = time.monotonic() + grace_s
    while any(proc.poll() is None for proc, _, _ in running) and time.monotonic() < deadline:
        time.sleep(.1)
    for sig, timeout in ((signal.SIGTERM, 5), (signal.SIGKILL, 5)):
        for proc, _, _ in running:
            # The process group also includes the simulator and sandbox children.
            try:
                os.killpg(proc.pid, sig)
            except ProcessLookupError:
                pass
        for proc, _, _ in running:
            try:
                proc.wait(timeout=timeout)
            except subprocess.TimeoutExpired:
                pass


def run_jobs(jobs, parallel, root, *, cwd, stagger=2, poll_s=.2):
    """Return per-task exit codes, writing progress only from this parent process."""
    if parallel < 1:
        raise ValueError('parallel must be positive')
    pending = iter(jobs)
    running, completed = [], {}
    exhausted = False
    next_start = 0.0
    interrupted = False
    status = root / 'process_status.tsv'
    status.write_text('task\tseed\tprocess_exit\n')

    def progress():
        snapshot = dict(total=len(jobs), parallel=parallel,
                        running=[job.identity for _, job, _ in running],
                        completed=completed, interrupted=interrupted)
        tmp = root / 'parallel_progress.json.new'
        tmp.write_text(json.dumps(snapshot, ensure_ascii=False, indent=2))
        tmp.replace(root / 'parallel_progress.json')

    def record(job, code):
        completed[job.identity] = code
        with status.open('a') as stream:
            stream.write(f'{job.task}\t{job.seed}\t{code}\n')
        print(f'[{len(completed)}/{len(jobs)} finished] {job.task} seed={job.seed} '
              f'exit={code}; log={job.directory / ("host_s" + str(job.seed) + ".log")}', flush=True)

    try:
        progress()
        while not exhausted or running:
            for item in list(running):
                proc, job, log = item
                code = proc.poll()
                if code is not None:
                    log.close()
                    running.remove(item)
                    record(job, code)
                    progress()
            if not exhausted and len(running) < parallel and time.monotonic() >= next_start:
                job = next(pending, None)
                if job is None:
                    exhausted = True
                else:
                    job.directory.mkdir(parents=True, exist_ok=True)
                    log = (job.directory / f'host_s{job.seed}.log').open('wb')
                    try:
                        proc = subprocess.Popen(job.command, cwd=cwd, stdin=subprocess.DEVNULL,
                                                stdout=log, stderr=subprocess.STDOUT,
                                                start_new_session=True)
                    except OSError as exc:
                        log.write(f'Launch failed: {exc}\n'.encode())
                        log.close()
                        record(job, 127)
                    else:
                        running.append((proc, job, log))
                        print(f'[start; running={len(running)}/{parallel}] {job.task} '
                              f'seed={job.seed} pid={proc.pid}', flush=True)
                    next_start = time.monotonic() + stagger
                    progress()
            if not exhausted or running:
                time.sleep(poll_s)
    except BaseException:
        interrupted = True
        stop_processes(running)
        for proc, job, _ in running:
            record(job, proc.returncode if proc.returncode is not None else -signal.SIGKILL)
        raise
    finally:
        for _, _, log in running:
            log.close()
        running.clear()
        progress()
    return completed


def episode_command(args, task, seed):
    from hexashell.benches.robocasa.protocol import REPLIES, task_set

    cmd = [args.python, '-u', '-m', 'hexashell.benches.run',
           '--bench', 'robocasa', '--task', task, '--seed', str(seed),
           '--split', args.split, '--python', args.casa_python,
           '--env-file', str(args.out / 'simulator.env'), '--egl', args.gpu,
           '--record-video', '--out', str(args.out / task)]
    settings = dict(api=os.environ.get('PLANNER_API', 'responses'), model=args.model,
                    api_base=args.base_url, api_key_file='', reasoning_effort='xhigh',
                    max_tokens=str(args.max_tokens), max_turns=str(REPLIES[task_set(task)]), budget_s='7200',
                    skills=args.skills, ladder='false', script='', sam3_url=args.sam3_url)
    for key, value in settings.items():
        cmd += ['--set', f'{key}={value}']
    return cmd


def suite_tasks(registry, suite):
    """Keep the native registry order; rc50 includes all three task groups."""
    tasks = [task for group in registry.values() for task, _ in group] if suite == 'rc50' else [
        task for task, _ in registry[suite]]
    if len(tasks) != len(set(tasks)) or (suite == 'rc50' and len(tasks) != 50):
        raise ValueError('Task registry must contain distinct tasks (exactly 50 for rc50)')
    return tasks


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source', type=Path, required=True)
    parser.add_argument('--suite', choices=['composite_unseen', 'rc50'], default='composite_unseen')
    parser.add_argument('--out', type=Path, required=True)
    parser.add_argument('--python', required=True)
    parser.add_argument('--casa-python', required=True)
    seeds = parser.add_mutually_exclusive_group(required=True)
    seeds.add_argument('--seed', type=int, help='Single seed, for compatibility')
    seeds.add_argument('--seeds', type=int, nargs='+', help='One distinct episode per seed per task')
    parser.add_argument('--parallel', type=int, default=5)
    parser.add_argument('--split', choices=['target', 'pretrain', 'pretrain50'], required=True)
    parser.add_argument('--skills', choices=['true', 'false'], required=True)
    parser.add_argument('--gpu', required=True)
    parser.add_argument('--sam3-url', required=True)
    parser.add_argument('--base-url', required=True)
    parser.add_argument('--model', required=True)
    parser.add_argument('--max-tokens', type=int, required=True)
    args = parser.parse_args()
    if not 1 <= args.parallel <= 16:
        parser.error('--parallel must be in 1..16')
    seed_list = args.seeds if args.seeds is not None else [args.seed]
    if any(seed < 0 for seed in seed_list) or len(set(seed_list)) != len(seed_list):
        parser.error('seeds must be distinct nonnegative integers')
    args.source, args.out = args.source.resolve(), args.out.resolve()
    sys.path.insert(0, str(args.source))
    from hexashell.benches.robocasa.protocol import TASKS
    # Interleave tasks by seed; each task/seed pair gets its own native episode.
    jobs = [Job(task, seed, episode_command(args, task, seed), args.out / task)
            for seed in seed_list for task in suite_tasks(TASKS, args.suite)]
    with (args.out / 'code_variant.txt').open('a') as stream:
        stream.write(f'suite={args.suite}\nparallel={args.parallel}\npolicy_workflow=vla_pick_goto_place\n')
    print(f'feat {args.suite}: {len(jobs)} episodes, seeds={seed_list}, '
          f'up to {args.parallel} sims, GPU={args.gpu}; {args.out}', flush=True)

    def interrupted(signum, frame):
        raise KeyboardInterrupt
    signal.signal(signal.SIGTERM, interrupted)
    code = 0
    try:
        completed = run_jobs(jobs, args.parallel, args.out, cwd=args.source)
        code = int(any(value != 0 for value in completed.values()))
    except KeyboardInterrupt:
        print('Stopped this batch; partial results retained. No automatic retries.', flush=True)
        code = 130
    finally:
        # Only summarize once the writers have stopped; concurrent summaries can race.
        summary = subprocess.run([args.python, str(args.source / 'scripts/summarize_tools8.py'),
                                  str(args.out)], cwd=args.source, check=False)
        if summary.returncode:
            code = code or summary.returncode
    print(f'Batch output: {args.out}; use result.json/summary.json for task success.', flush=True)
    return code


if __name__ == '__main__':
    sys.exit(main())
