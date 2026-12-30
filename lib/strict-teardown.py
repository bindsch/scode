"""Identify a Seatbelt run by two existing probe files; signal by PID version.

Darwin ABI: xnu/bsd/sys/proc_info_private.h (PROC_PIDUNIQIDENTIFIERINFO)
and libsyscall/wrappers/libproc/libproc.c (proc_signal_with_audittoken).
No process name, environment variable, parent PID, or process group is identity.
"""

import ctypes as C
import errno
import os
from pathlib import Path
import select
import signal
import subprocess
import sys
import time

PROC_ALL_PIDS = 1
PROC_PIDUNIQIDENTIFIERINFO = 17
SANDBOX_FILTER_PATH = 1
TERM_SECONDS = 1.0
KILL_SECONDS = 1.0
SCAN_SECONDS = 0.05
# How long the probe may take to start or to end. Only a machine that has
# almost stopped needs it (27 s for one launch at background priority beside a
# backup): the probe says when it runs, and an interface that does not work is
# found out right then.
PROOF_SECONDS = 60
# One sweep (TERM grace, KILL grace, and the scans in between) should not
# hold the caller longer than this. The limit never cuts a scan short. When
# it passes during a TERM or KILL scan, that scan finishes and sends SIGKILL
# to every member it finds, one more SIGKILL scan and the verification scan
# follow, and the sweep ends as incomplete. When it passes only during the
# verification scan, that scan finishes and nothing follows: the sweep is
# incomplete if the scan found a member and complete otherwise. A scan costs one sandbox
# check for a process that may read the deny marker (outside every sandbox,
# or in one that allows the read, such as a default-mode run), three checks
# and one identity lookup for a process in another sandbox that refuses the
# read (a concurrent strict run), and three checks and two identity lookups
# for a member, so on a loaded machine with thousands of processes
# the scans, not the grace periods, set the duration.
SWEEP_SECONDS = 15.0
AuditToken = C.c_uint32 * 8


class UniqueInfo(C.Structure):
    _fields_ = [("uuid", C.c_uint8 * 16), ("unique", C.c_uint64),
                ("parent", C.c_uint64), ("version", C.c_int32),
                ("parent_version", C.c_int32), ("reserved", C.c_uint64 * 2)]


class Darwin:
    def __init__(self):
        self.proc = C.CDLL('/usr/lib/libproc.dylib', use_errno=True)
        self.sandbox = C.CDLL('/usr/lib/libsandbox.1.dylib', use_errno=True)
        self.check = self.sandbox.sandbox_check
        self.check.argtypes = [C.c_int, C.c_char_p, C.c_int]
        self.check.restype = C.c_int
        self.proc.proc_pidinfo.argtypes = [C.c_int, C.c_int, C.c_uint64,
                                          C.c_void_p, C.c_int]
        self.proc.proc_listpids.argtypes = [C.c_uint32, C.c_uint32,
                                           C.c_void_p, C.c_int]
        # XNU libproc.c declares audit_token_t * (not a by-value token).
        # This pointer ABI applies to both arm64 and x86_64.
        self.proc.proc_signal_with_audittoken.argtypes = [C.POINTER(AuditToken), C.c_int]
        self.proc.proc_signal_with_audittoken.restype = C.c_int

    def token(self, pid):
        info = UniqueInfo()
        if self.proc.proc_pidinfo(pid, PROC_PIDUNIQIDENTIFIERINFO, 0,
                                  C.byref(info), C.sizeof(info)) != C.sizeof(info):
            return None
        # The signal syscall uses PID and idversion from the audit token.
        token = AuditToken()
        token[5], token[7] = pid, info.version
        return token

    def pids(self):
        # Every process, not only this user's: a member that changed its real
        # user cannot be signaled from here, but the sweep must find it to
        # report that it is incomplete.
        size = self.proc.proc_listpids(PROC_ALL_PIDS, 0, None, 0)
        if size <= 0:
            raise RuntimeError('cannot enumerate processes')
        while True:
            buf = (C.c_int * (size // C.sizeof(C.c_int) + 128))()
            used = self.proc.proc_listpids(PROC_ALL_PIDS, 0, buf, C.sizeof(buf))
            if used <= 0:
                raise RuntimeError('cannot enumerate processes')
            if used < C.sizeof(buf):
                return [pid for pid in buf[:used // C.sizeof(C.c_int)] if pid > 0]
            size = C.sizeof(buf) * 2

    def denied(self, pid, directory):
        """Whether `pid` is refused the deny marker.

        A member is, and so is a process in any other sandbox that refuses
        the read, so this only rules processes out; the fingerprint decides.
        """
        return self.check(pid, b'file-read-data', SANDBOX_FILTER_PATH,
                          C.c_char_p(os.fsencode(directory / 'deny'))) == 1

    def fingerprint(self, pid, directory):
        return tuple(self.check(pid, b'file-read-data', SANDBOX_FILTER_PATH,
                                C.c_char_p(os.fsencode(directory / name)))
                     for name in ('deny', 'allow'))

    def members(self, directory):
        for pid in self.pids():
            # One call rules out a process that may read the deny marker.
            # A process in any sandbox that refuses the read (this one, a
            # concurrent strict run, an app-sandboxed program) goes on to
            # the fingerprint and one identity lookup; only a member gets
            # the second lookup.
            if not self.denied(pid, directory):
                continue
            before = self.token(pid)
            if before is None or self.fingerprint(pid, directory) != (1, 0):
                continue
            after = self.token(pid)
            if after is not None and bytes(before) == bytes(after):
                yield before

    def send(self, token, sig):
        result = self.proc.proc_signal_with_audittoken(C.byref(token), sig)
        if result not in (0, errno.ESRCH):
            raise OSError(result, 'generation-checked signal failed')


def profile(directory):
    # The same rules scode writes into the profile of the run.
    # Generated paths still need escaping: the caller's temp root may contain
    # quotes. Never interpolate raw path text as SBPL syntax.
    escaped = str(directory).replace('\\', '\\\\').replace('"', '\\"')
    return (f'(deny file-write* (subpath "{escaped}"))\n'
            f'(deny file-read* (literal "{escaped}/deny"))\n'
            f'(allow file-read* (literal "{escaped}/allow"))\n')


def wait_started(probe):
    """Whether the probe said that it runs, which is after it entered its sandbox."""
    ready, _, _ = select.select([probe.stdout], [], [], PROOF_SECONDS)
    return bool(ready) and probe.stdout.read(1) == b'.'


def verify(api, directory):
    """Prove on a probe process that a run can be identified and signaled."""
    probe = subprocess.Popen(['/usr/bin/sandbox-exec', '-p',
                              '(version 1)(allow default)' + profile(directory),
                              # It speaks after its last exec: an exec gives
                              # a process a new generation. It ends with the
                              # input, so it cannot outlive this program.
                              '/bin/sh', '-c', 'printf .; read -r _'],
                             close_fds=True, bufsize=0, stdin=subprocess.PIPE,
                             # scode ignores TERM while it cleans up.
                             preexec_fn=lambda: signal.signal(signal.SIGTERM, signal.SIG_DFL),
                             stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    try:
        if not wait_started(probe):
            raise RuntimeError('the probe did not start')
        if api.fingerprint(probe.pid, directory) != (1, 0):
            raise RuntimeError('sandbox_check cannot identify the probe')
        if api.fingerprint(os.getpid(), directory) != (0, 0):
            raise RuntimeError('sandbox_check cannot exclude the parent')
        token = api.token(probe.pid)
        if token is None or not any(bytes(t) == bytes(token) for t in api.members(directory)):
            raise RuntimeError('cannot identify the probe process generation')
        # Verify the kernel rejects a stale generation without delivering TERM.
        stale = AuditToken.from_buffer_copy(token)
        stale[7] ^= 0x80000000
        if api.proc.proc_signal_with_audittoken(C.byref(stale), signal.SIGTERM) != errno.ESRCH:
            raise RuntimeError('kernel does not reject stale process generations')
        if probe.poll() is not None:
            raise RuntimeError('stale process generation signaled the probe')
        # ESRCH is acceptable during cleanup races, but must never make this
        # ABI self-check pass. This SPI requires a real signal (not signal 0).
        if api.proc.proc_signal_with_audittoken(C.byref(token), signal.SIGTERM) != 0:
            raise RuntimeError('live process generation was rejected')
        if probe.wait(timeout=PROOF_SECONDS) != -signal.SIGTERM:
            raise RuntimeError('generation-checked TERM did not stop the probe')
    finally:
        if probe.poll() is None:
            probe.kill()
        probe.wait()
        probe.stdout.close()
        probe.stdin.close()


def cleanup(api, directory):
    if api.fingerprint(os.getpid(), directory) != (0, 0):
        raise RuntimeError('marker files or sandbox_check are no longer usable')
    limit = time.monotonic() + SWEEP_SECONDS
    failures = {}

    def send(token, sig):
        try:
            api.send(token, sig)
        except OSError as exc:
            # One member may have changed credentials. Retain its
            # error, but still signal others and attempt escalation.
            code = errno.errorcode.get(exc.errno, str(exc.errno))
            failures[bytes(token), sig] = (
                f'PID {token[5]} generation {token[7]} '
                f'{signal.Signals(sig).name}: {code} ({exc})')

    def scan(sig, sent):
        """One pass over all processes; each member is signaled as it is found.

        Signaling inside the pass means a slow pass leaves no found member
        unsignaled. Once the sweep limit has passed, the rest of the pass
        sends SIGKILL, and the members found before that point get it too.
        Returns the members and whether the limit passed.
        """
        members, killed = [], set()
        for token in api.members(directory):
            identity = bytes(token)
            members.append(token)
            overdue = time.monotonic() >= limit
            if overdue or sig == signal.SIGKILL:
                send(token, signal.SIGKILL)
                killed.add(identity)
            elif identity not in sent:
                send(token, sig)
                sent.add(identity)
        overdue = time.monotonic() >= limit
        if overdue:
            for token in members:
                if bytes(token) not in killed:
                    send(token, signal.SIGKILL)
        return members, overdue

    def incomplete(*found):
        return RuntimeError('; '.join([
            *failures.values(), *found,
            f'the sweep passed its limit of {SWEEP_SECONDS:g} s; the sweep is incomplete']))

    # Rescan through the grace period: a TERM handler may fork another child.
    late = False
    for sig, seconds in ((signal.SIGTERM, TERM_SECONDS), (signal.SIGKILL, KILL_SECONDS)):
        sent = set()
        deadline = time.monotonic() + seconds
        while True:
            members, late = scan(sig, sent)
            if late or not members:
                break
            if time.monotonic() >= deadline:
                break
            time.sleep(SCAN_SECONDS)
        if late or not members:
            break
    if late:
        # A member killed by the overdue pass may have forked after the
        # process listing and before its own SIGKILL. One more SIGKILL pass
        # reaches that child before the verification below.
        scan(signal.SIGKILL, set())
    # Always verify with one more pass. A pass is not a snapshot: a member can
    # fork and exit between the process listing and its own check, so a pass
    # that found nobody does not prove that nobody is left.
    members, overdue = scan(signal.SIGKILL, set())
    remain = ['sandbox members remain after SIGKILL'] if members else []
    # The limit passing during this pass alone does not make a clean sweep
    # incomplete: the pass ran to its end and found nobody.
    if late or (overdue and remain):
        raise incomplete(*remain)
    problems = [*failures.values(), *remain]
    if problems:
        raise RuntimeError('; '.join(problems))


def main():
    try:
        if len(sys.argv) != 3:
            raise ValueError('expected prove|proved|cleanup and a marker directory')
        mode, raw_directory = sys.argv[1:]
        if mode not in ('prove', 'proved', 'cleanup'):
            raise ValueError('unknown teardown operation')
        directory = Path(raw_directory).resolve()
        api = Darwin()
        # scode makes the marker files and writes their rules into the profile.
        # It proves the interface beside the command, so no launch waits and
        # nothing the command starts can get in the way. A sweep without that
        # proof makes its own first.
        if mode != 'proved':
            verify(api, directory)
        if mode != 'prove':
            cleanup(api, directory)
    except (OSError, RuntimeError, AttributeError, ValueError, subprocess.TimeoutExpired) as exc:
        print(f'scode: strict descendant teardown unavailable: {exc}; '
              'detached descendants may survive', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
