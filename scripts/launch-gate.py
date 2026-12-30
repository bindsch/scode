#!/usr/bin/env python3
"""Release gate: scode's own time before the command starts.

launch-gate.py SCODE WORK [PARALLEL]

Starts a trivial command alone, then PARALLEL launches at once, each for a
normal and a strict launch, with and without many grants. In the parallel part every command
waits until all of them have started, so the gate can pass only when no launch
waits for another to end. WORK is an empty directory; its files are left there.
"""
from pathlib import Path
import statistics
import subprocess
import sys
import time

LIMIT = 1.0
START_ALL = 120

COMMAND = '''
import os, sys, time
here, count, limit = sys.argv[1], int(sys.argv[2]), float(sys.argv[3])
open(os.path.join(here, 'started-%s' % sys.argv[4]), 'w').write(repr(time.time()))
while sum(name.startswith('started-') for name in os.listdir(here)) < count:
    if time.time() > limit:
        sys.exit(3)
    time.sleep(.05)
'''


def main():
    scode = str(Path(sys.argv[1]).resolve())
    root = Path(sys.argv[2]).resolve()
    parallel = int(sys.argv[3]) if len(sys.argv) > 3 else 0
    failed = False
    project, home = root / 'home/project', root / 'home'
    project.mkdir(parents=True)
    (home / 'empty.yaml').touch()
    env = {'HOME': str(home), 'PATH': '/usr/bin:/bin', 'SCODE_CONFIG': str(home / 'empty.yaml'), 'LANG': 'C.UTF-8'}
    grants = []
    for number in range(200):
        (home / f'grants/{number}').mkdir(parents=True)
        grants += ['--allow-ro', str(home / f'grants/{number}')]
    modes = {'normal': [], 'strict': ['--strict'], '200 grants': grants, 'strict, 200 grants': ['--strict'] + grants}

    def launch(options, mark, number, count, deadline):
        return subprocess.Popen(
            [scode, *options, '-C', str(mark), '--', '/usr/bin/python3', '-I', '-c', COMMAND, str(mark),
             str(count), str(deadline), str(number)],
            env=env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)

    def started(mark, number):
        return float((mark / f'started-{number}').read_text())

    # The command's own start is not scode's time.
    bare = []
    for number in range(5):
        begin = time.time()
        subprocess.run(['/usr/bin/python3', '-I', '-c', COMMAND, str(project), '0', '0', f'bare{number}'], check=True)
        bare.append(started(project, f'bare{number}') - begin)
    own = statistics.median(bare)

    for index, (mode, options) in enumerate(modes.items()):
        times = []
        for number in range(5):
            mark = home / f'one-{index}-{number}'
            mark.mkdir()
            begin = time.time()
            process = launch(options, mark, 0, 1, begin + START_ALL)
            errors = process.communicate()[1]
            if process.returncode:
                sys.exit(f'{mode}: exit {process.returncode}: {errors.decode()}')
            times.append(started(mark, 0) - begin - own)
        median = statistics.median(times)
        failed |= median > LIMIT
        print(f'{mode}: median {median:.3f} s, slowest {max(times):.3f} s before the command (limit {LIMIT:g} s)')

    for index, (mode, options) in enumerate(modes.items() if parallel else ()):
        mark = home / f'all-{index}'
        mark.mkdir()
        begin = time.time()
        processes = [launch(options, mark, number, parallel, begin + START_ALL) for number in range(parallel)]
        errors = [process.communicate()[1] for process in processes]
        bad = [number for number, process in enumerate(processes) if process.returncode]
        if bad:
            failed = True
            print(f'{mode}: {len(bad)} of {parallel} launches failed: {errors[bad[0]].decode()[-400:]}')
            continue
        times = sorted(started(mark, number) - begin for number in range(parallel))
        print(f'{mode}, {parallel} at once: all started while all others ran; '
              f'median {times[parallel // 2]:.2f} s, slowest {times[-1]:.2f} s')
    return 1 if failed else 0


if __name__ == '__main__':
    sys.exit(main())
