"""Run scode on a fresh pseudo-terminal and check terminal control under --strict.

Usage: strict_tty.py <scode> <project> <case>
Cases: raw (termios, window size, and process-group requests work under
default and strict), inject (TIOCSTI is refused under both), profile (the
strict dry-run names this terminal and nothing wider), stdout-only (a
terminal on stdout alone is detected), dev-tty (a descriptor opened through
/dev/tty gets the rule), log-stderr (with --log a terminal on scode's stderr
alone is not granted), no-ps (without a controlling-terminal name a /dev/tty
descriptor is granted as /dev/tty), end-of-file (the pty reader used here
returns once the child has exited; takes no scode or project).
"""
import os
from pathlib import Path
import pty
import re
import select
import subprocess
import sys
import time

sys.dont_write_bytecode = True
TIOCSTI = 0x80017472  # sys/ttycom.h, _IOW('t', 114, char)


def on_pty(argv, seconds=300.0):
    """Run argv with a new pty as stdin, stdout, and stderr; return (exit, output)."""
    pid, master = pty.fork()
    if pid == 0:
        os.execv(argv[0], argv)
    output = b''
    status = None
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if select.select([master], [], [], 0.2)[0]:
            try:
                output += os.read(master, 4096)
            except OSError:
                pass
        done, raw = os.waitpid(pid, os.WNOHANG)
        if done:
            status = os.waitstatus_to_exitcode(raw)
            try:
                while select.select([master], [], [], 0.2)[0]:
                    chunk = os.read(master, 4096)
                    if not chunk:
                        break
                    output += chunk
            except OSError:
                pass
            break
    if status is None:
        os.kill(pid, 9)
        os.waitpid(pid, 0)
        raise AssertionError(f'timed out: {argv[-3:]} {output[-300:]!r}')
    return status, output.decode(errors='replace')


def read_master(master, proc, seconds=300.0):
    """Collect a pty master's output until the child has exited and it is drained.

    On macOS a master at end of file stays readable and returns b'', so an
    empty read after the child exited is the end, not a reason to wait.
    """
    output = b''
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        chunk = b''
        if select.select([master], [], [], 0.2)[0]:
            try:
                chunk = os.read(master, 4096)
            except OSError:
                chunk = b''
        if chunk:
            output += chunk
        elif proc.poll() is not None:
            return output
    proc.kill()
    proc.wait()
    raise AssertionError(f'timed out after {seconds:g} s: {output[-300:]!r}')


def stdout_only(scode, project):
    # Only stdout is a terminal. The device must still be found: the command
    # substitution that asks for its name replaces descriptor 1 with a pipe.
    # That pty is not this process's controlling terminal, so /dev/tty, which
    # would name another terminal, is not granted.
    master, slave = pty.openpty()
    try:
        held = os.ttyname(slave)
        started = time.monotonic()
        proc = subprocess.Popen([scode, '--dry-run', '--strict', '--ro', '-C', project, '--', 'true'],
                                stdin=subprocess.DEVNULL, stdout=slave, stderr=subprocess.DEVNULL)
        os.close(slave)
        slave = -1
        text = read_master(master, proc).decode(errors='replace')
        elapsed = time.monotonic() - started
    finally:
        os.close(master)
        if slave >= 0:
            os.close(slave)
    assert proc.returncode == 0, text[-500:]
    rules = terminal_rule(text)
    assert rules == {'file-ioctl': [held], 'file-read*': [held], 'file-write-data': [held]}, (rules, held)
    # The reader returns when the child exits; it must not sit out its limit.
    assert elapsed < 240, elapsed
    print('stdout-only: a terminal on stdout alone is detected; /dev/tty is not granted for another terminal')


def end_of_file():
    # The reader's own regression: a child that exits at once, with a master
    # that then reads as empty, ends the read in well under the limit.
    master, slave = pty.openpty()
    try:
        proc = subprocess.Popen(['/usr/bin/true'], stdin=subprocess.DEVNULL, stdout=slave,
                                stderr=subprocess.DEVNULL)
        os.close(slave)
        started = time.monotonic()
        read_master(master, proc, seconds=60.0)
        elapsed = time.monotonic() - started
    finally:
        os.close(master)
    assert elapsed < 30, elapsed
    print('end of file: the reader returns once the child has exited')


def dev_tty(scode, project):
    # Only stdin is a terminal, opened read-only through /dev/tty. It is
    # resolved to the controlling terminal's device, and /dev/tty is granted
    # with it because the launch holds that terminal. The descriptor is
    # read-only, so the terminal is not writable by path: the command cannot
    # reopen it and write past its redirected stdout.
    out = Path(project) / 'devtty.out'
    name = Path(project) / 'devtty.name'
    script = '/usr/bin/tty > "$NAME"; exec "$@" </dev/tty >"$OUT" 2>&1'
    for label, tail, check in (
            ('dry-run', ['--dry-run', '--strict', '--ro', '-C', project, '--', 'true'], None),
            ('raw', ['--strict', '--ro', '-C', project, '--', '/bin/sh', '-c',
                     '/bin/stty raw && /bin/stty -raw && echo tty-control-ok; '
                     '(echo leak > /dev/tty) 2>/dev/null && echo wrote-to-terminal; '
                     '(echo leak > "$(cat "$NAME")") 2>/dev/null && echo wrote-to-device; true'],
             'tty-control-ok')):
        os.environ['OUT'], os.environ['NAME'] = str(out), str(name)
        status, _ = on_pty(['/bin/sh', '-c', script, 'sh', scode, *tail])
        text = out.read_text(errors='replace')
        assert status == 0, (label, text[-500:])
        if check is None:
            held = [name.read_text().strip(), '/dev/tty']
            rules = terminal_rule(text)
            assert rules == {'file-ioctl': held, 'file-read*': held, 'file-write-data': []}, rules
        else:
            assert check in text and 'Operation not permitted' not in text, text[-500:]
            assert 'wrote-to' not in text, text[-500:]
    out.unlink()
    name.unlink()
    print('dev-tty: a descriptor opened through /dev/tty resolves to the controlling terminal')


def has_terminal_rule(output):
    return "; The launch's own terminal" in output


def log_stderr(scode, project):
    # stdin and stdout are not terminals; scode's stderr is. With --log the
    # command's stderr is scode's pipe, so no terminal may be granted.
    out = Path(project) / 'log.out'
    os.environ['OUT'] = str(out)
    script = 'exec "$@" </dev/null >"$OUT"'
    base = ['--strict', '--ro', '-C', project]
    log = ['--log', str(Path(project) / 'run.log')]
    status, _ = on_pty(['/bin/sh', '-c', script, 'sh', scode, '--dry-run', *base, '--', 'true'])
    assert status == 0 and has_terminal_rule(out.read_text(errors='replace')), 'control: stderr terminal'
    status, _ = on_pty(['/bin/sh', '-c', script, 'sh', scode, '--dry-run', *base, *log, '--', 'true'])
    text = out.read_text(errors='replace')
    assert status == 0, text[-500:]
    assert not has_terminal_rule(text) and 'file-ioctl' not in text, text[-800:]
    # At run time the command cannot reach the terminal past the log.
    status, seen = on_pty(['/bin/sh', '-c', script, 'sh', scode, *base, *log, '--', '/bin/sh', '-c',
                           '(echo leak-past-log > /dev/tty) 2>/dev/null && echo wrote || echo refused'])
    text = out.read_text(errors='replace')
    assert 'refused' in text and 'wrote' not in text, text[-500:]
    assert 'leak-past-log' not in seen, seen[-300:]
    out.unlink()
    print('log-stderr: with --log, a terminal on scode stderr alone is not granted')


def no_ps(scode, project):
    # The controlling terminal's name is unknown (ps failed). A descriptor
    # opened through /dev/tty still holds it: /dev/tty alone is granted, with
    # that descriptor's access. A descriptor naming its device keeps the device.
    out = Path(project) / 'nops.out'
    # The definitions come from the launcher source: under coverage `scode`
    # is the kcov wrapper, which defines none of them.
    os.environ['OUT'], os.environ['SRC'] = str(out), os.environ.get('SCODE_SOURCE') or scode
    helper = r"""
definitions="$(awk '/^[a-zA-Z_][a-zA-Z0-9_]*\(\) \{/ { emit=1 } emit { print } /^}/ { emit=0 }' "$SRC")"
eval "$definitions"
strict_tty_controlling_name() { return 0; }
show() { echo "$1: ${STRICT_TTY_DEVICES[*]-} | ${STRICT_TTY_READ[*]-} | ${STRICT_TTY_WRITE[*]-}" >> "$OUT"; }
: > "$OUT"
held="$(/usr/bin/tty)"
( exec </dev/tty >/dev/null 2>/dev/null; detect_strict_tty_devices 0 1 2; show via-tty )
( exec </dev/null 2>/dev/null; detect_strict_tty_devices 0 1 2; show "direct $held" )
( exec </dev/null >/dev/null 2>/dev/null; detect_strict_tty_devices 0 1 2; show none )
"""
    status, seen = on_pty(['/bin/bash', '-c', helper])
    lines = out.read_text().splitlines()
    assert status == 0 and len(lines) == 3, (status, lines, seen[-300:])
    assert 'command not found' not in seen, seen[-300:]
    assert lines[0] == 'via-tty: /dev/tty | 1 | 0', lines
    match = re.fullmatch(r'direct (/dev/ttys[0-9]+): (/dev/ttys[0-9]+) \| 1 \| 1', lines[1])
    assert match and match.group(1) == match.group(2), lines
    assert lines[2] == 'none:  |  | ', lines
    out.unlink()
    print('no-ps: a descriptor opened through /dev/tty is granted as /dev/tty when ps gives no name')


def terminal_rule(output):
    """The terminal rules of a strict dry-run: devices per operation."""
    start = output.index("; The launch's own terminal")
    block = output[start:output.index('; No input injection', start)]
    rules = {'file-ioctl': [], 'file-read*': [], 'file-write-data': []}
    for operation, body in re.findall(r'\(allow (\S+)\r?\n((?:  \(literal "[^"]+"\)\r?\n)+)\)', block):
        rules[operation] = re.findall(r'\(literal "([^"]+)"\)', body)
    assert re.search(r'; No input injection\r?\n\(deny hid-control\)', output), output[-800:]
    return rules


MODES = {'strict': ['--strict'], 'default': []}
CONTROL = ('/bin/stty raw && /bin/stty -raw && /bin/stty size && '
           # tcgetpgrp and tcsetpgrp on the terminal (TIOCGPGRP, TIOCSPGRP).
           '/usr/bin/perl -MPOSIX -e \'my $g = tcgetpgrp(0); $g > 0 or die "TIOCGPGRP: $!\\n"; '
           'tcsetpgrp(0, $g) or die "TIOCSPGRP: $!\\n"\' && echo tty-control-ok')


def raw(scode, project):
    # stty raw reads and sets termios; stty size reads the window size.
    for mode, flags in MODES.items():
        status, output = on_pty([scode, *flags, '--ro', '-C', project, '--', '/bin/sh', '-c', CONTROL])
        assert status == 0, (mode, output)
        assert 'tty-control-ok' in output, (mode, output)
        assert 'Operation not permitted' not in output, (mode, output)
    print('raw: termios, window size, and process-group requests pass under default and strict')


def inject(scode, project):
    probe = (f'ioctl(STDIN, {TIOCSTI}, my $c = "x") or die "injection refused: $!\\n"; '
             'print "injection accepted\\n"')
    # The request works on this system outside a sandbox, so a refusal below is the profile's.
    status, output = on_pty(['/usr/bin/perl', '-e', probe])
    assert status == 0 and 'injection accepted' in output, output
    for mode, flags in MODES.items():
        status, output = on_pty([scode, *flags, '--ro', '-C', project, '--', '/usr/bin/perl', '-e', probe])
        assert 'injection refused' in output and 'injection accepted' not in output, (mode, output)
        assert status != 0, (mode, output)
    print('inject: TIOCSTI is refused under default and strict while it works outside')


def profile(scode, project):
    status, output = on_pty([scode, '--dry-run', '--strict', '--ro', '-C', project, '--', 'true'])
    assert status == 0, output
    rules = terminal_rule(output)
    devices = rules['file-ioctl']
    assert devices[-1] == '/dev/tty', devices
    assert len(devices) == 2 and re.fullmatch(r'/dev/ttys[0-9]+', devices[0]), devices
    # A pty held read-write on all three descriptors: read and write as held.
    assert rules['file-read*'] == devices and rules['file-write-data'] == devices, rules
    # One file-ioctl rule in the whole profile, and none without a path filter.
    assert output.count('file-ioctl') == 1, output.count('file-ioctl')
    print('profile: the rule names this pty and /dev/tty only')


if __name__ == '__main__':
    if sys.argv[3] == 'end-of-file':
        end_of_file()
    else:
        {'raw': raw, 'inject': inject, 'profile': profile, 'stdout-only': stdout_only,
         'dev-tty': dev_tty, 'log-stderr': log_stderr, 'no-ps': no_ps}[sys.argv[3]](sys.argv[1], sys.argv[2])
