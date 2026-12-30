"""Deterministic regressions for fixture readiness and teardown self-checks."""
import contextlib
import errno
import importlib.util
import io
import itertools
from pathlib import Path
import sys
from unittest.mock import Mock, patch

sys.dont_write_bytecode = True


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def pidfile():
    fixture = load('fixture', Path(__file__).with_name('strict_descendant.py'))
    # Force the exact race without scheduling a daemon repeatedly.
    with patch.object(Path, 'read_text', side_effect=[FileNotFoundError(), '', '123']), \
            patch.object(fixture.time, 'sleep') as sleep:
        result = fixture.wait_for(lambda: fixture.read_pid('unused'), 'not ready')
        assert result == 123
        assert sleep.call_count == 2
    print('pidfile: missing and empty reads wait; complete content returns PID')


def probe():
    helper = load('helper', Path(__file__).parent.parent / 'lib/strict-teardown.py')
    api = Mock()
    token = helper.AuditToken()
    token[5], token[7] = 123, 456
    api.fingerprint.side_effect = [(1, 0), (0, 0)]
    api.token.return_value = token
    api.members.return_value = [token]
    api.proc.proc_signal_with_audittoken.return_value = errno.ESRCH
    process = Mock(pid=123)
    process.poll.return_value = None
    with contextlib.ExitStack() as stack:
        stack.enter_context(patch.object(helper.subprocess, 'Popen', return_value=process))
        started = stack.enter_context(patch.object(helper, 'wait_started', return_value=False))
        # A probe that never ran proves nothing, and neither does one that the
        # interface does not recognize once it runs. No second look.
        for runs, message in ((False, 'the probe did not start'), (True, 'sandbox_check cannot identify the probe')):
            started.return_value = runs
            api.fingerprint.side_effect = [(0, 0)]
            try:
                helper.verify(api, Path('/unused'))
            except RuntimeError as exc:
                assert str(exc) == message, str(exc)
            else:
                raise AssertionError('proof without a working probe')
        process.kill.reset_mock()
        process.wait.reset_mock()
        api.fingerprint.side_effect = [(1, 0), (0, 0)]
        try:
            helper.verify(api, Path('/unused'))
        except RuntimeError as exc:
            assert str(exc) == 'live process generation was rejected', str(exc)
        else:
            raise AssertionError('probe accepted an unusable live token')
    api.send.assert_not_called()
    process.kill.assert_called_once()
    process.wait.assert_called_once()
    # The proof comes first: without it nothing is signaled.
    api.reset_mock()
    warning = io.StringIO()
    with patch.object(helper, 'Darwin', return_value=api), \
            patch.object(helper, 'verify', side_effect=RuntimeError('no proof')), \
            patch.object(helper.sys, 'argv', ['helper', 'cleanup', '/unused']), contextlib.redirect_stderr(warning):
        assert helper.main() == 1
    api.send.assert_not_called()
    api.members.assert_not_called()
    assert 'no proof' in warning.getvalue()
    # Beside the command the proof signals nobody but its probe. A sweep that
    # has it does not depend on a second one, which the processes left by the
    # command could slow down until it fails.
    for mode, calls in (('prove', ['verify']), ('proved', ['cleanup']), ('cleanup', ['verify', 'cleanup'])):
        seen = []
        with patch.object(helper, 'Darwin', return_value=api), \
                patch.object(helper, 'verify', side_effect=lambda *_: seen.append('verify')), \
                patch.object(helper, 'cleanup', side_effect=lambda *_: seen.append('cleanup')), \
                patch.object(helper.sys, 'argv', ['helper', mode, '/unused']):
            assert helper.main() == 0
        assert seen == calls, (mode, seen)
    print('probe: stale ESRCH alone cannot pass; live token must work')


def signal_errors():
    helper = load('helper', Path(__file__).parent.parent / 'lib/strict-teardown.py')
    # Exercise the real errno handling without signaling real processes.
    for rejected in ((helper.signal.SIGTERM,), (helper.signal.SIGKILL,),
                     (helper.signal.SIGTERM, helper.signal.SIGKILL)):
        denied, resistant = helper.AuditToken(), helper.AuditToken()
        denied[5], denied[7] = 123, 456
        resistant[5], resistant[7] = 789, 987
        members = [denied, resistant]
        calls = []

        def send(pointer, sig):
            token = pointer._obj
            calls.append((token[5], sig))
            if token[5] == denied[5] and sig in rejected:
                return errno.EPERM
            if sig == helper.signal.SIGKILL and token in members:
                members.remove(token)
            return 0

        api = helper.Darwin.__new__(helper.Darwin)
        api.proc = Mock()
        api.proc.proc_signal_with_audittoken.side_effect = send
        api.fingerprint = Mock(return_value=(0, 0))
        api.members = Mock(side_effect=lambda directory: list(members))
        warning = io.StringIO()
        with patch.object(helper, 'Darwin', return_value=api), patch.object(helper, 'verify'), \
                patch.object(helper.sys, 'argv', ['helper', 'cleanup', '/unused']), \
                patch.object(helper.time, 'monotonic', side_effect=itertools.count()), \
                patch.object(helper, 'SWEEP_SECONDS', 10 ** 6), \
                patch.object(helper.time, 'sleep'), contextlib.redirect_stderr(warning):
            result = helper.main()
        for pid in (123, 789):
            for sig in (helper.signal.SIGTERM, helper.signal.SIGKILL):
                assert (pid, sig) in calls, calls
        assert resistant not in members
        assert result == 1
        message = warning.getvalue()
        assert 'PID 123 generation 456' in message, message
        assert 'EPERM' in message, message
        for sig in rejected:
            assert helper.signal.Signals(sig).name in message, message
        assert 'detached descendants may survive' in message, message
        assert 'Traceback' not in message, message
    print('signal errors: TERM and KILL failures isolated; other member killed; PID and errno warned')


def scan_cost():
    helper = load('helper', Path(__file__).parent.parent / 'lib/strict-teardown.py')
    # A process that may read the marker costs one check and no identity
    # lookup. A refused process gets the two-file fingerprint and one
    # lookup; only a member gets the second lookup.
    api = helper.Darwin.__new__(helper.Darwin)
    member = helper.AuditToken()
    member[5], member[7] = 30, 7
    api.pids = Mock(return_value=[10, 20, 30])
    api.denied = Mock(side_effect=lambda pid, directory: pid in (20, 30))
    api.fingerprint = Mock(side_effect=lambda pid, directory: (1, 0) if pid == 30 else (1, 1))
    api.token = Mock(return_value=member)
    found = list(api.members(Path('/unused')))
    assert [token[5] for token in found] == [30], found
    assert [call.args[0] for call in api.denied.call_args_list] == [10, 20, 30]
    assert [call.args[0] for call in api.fingerprint.call_args_list] == [20, 30]
    assert [call.args[0] for call in api.token.call_args_list] == [20, 30, 30]
    # Process 20 is in another sandbox: three checks and one identity lookup.
    # The listing covers every process: a member that changed its real user
    # must still be found, so that the sweep reports it.
    api = helper.Darwin.__new__(helper.Darwin)
    api.proc = Mock()
    api.proc.proc_listpids.side_effect = [40, 0]
    try:
        api.pids()
    except RuntimeError as exc:
        assert str(exc) == 'cannot enumerate processes'
    kinds = {call.args[:2] for call in api.proc.proc_listpids.call_args_list}
    assert kinds == {(helper.PROC_ALL_PIDS, 0)}, kinds
    print('scan cost: one check per outside process; identity only for refused ones; every user listed')


def other_user():
    helper = load('helper', Path(__file__).parent.parent / 'lib/strict-teardown.py')
    # A member under another real user: found by the scan, refuses both
    # signals with EPERM, and the sweep says so and that members remain.
    foreign = helper.AuditToken()
    foreign[5], foreign[7] = 4242, 3
    api = helper.Darwin.__new__(helper.Darwin)
    api.proc = Mock()
    api.proc.proc_signal_with_audittoken.return_value = errno.EPERM
    api.fingerprint = Mock(return_value=(0, 0))
    api.pids = Mock(return_value=[1, 4242])
    api.denied = Mock(side_effect=lambda pid, directory: pid == 4242)
    api.token = Mock(return_value=foreign)
    real_fingerprint = {4242: (1, 0)}
    api.fingerprint = Mock(side_effect=lambda pid, directory: real_fingerprint.get(pid, (0, 0)))
    warning = io.StringIO()
    with patch.object(helper, 'Darwin', return_value=api), patch.object(helper, 'verify'), \
            patch.object(helper.sys, 'argv', ['helper', 'cleanup', '/unused']), \
            patch.object(helper.time, 'monotonic', side_effect=itertools.count()), \
            patch.object(helper, 'SWEEP_SECONDS', 10 ** 6), \
            patch.object(helper.time, 'sleep'), contextlib.redirect_stderr(warning):
        result = helper.main()
    message = warning.getvalue()
    assert result == 1
    assert 'PID 4242 generation 3' in message and 'EPERM' in message, message
    assert 'sandbox members remain after SIGKILL' in message, message
    assert 'detached descendants may survive' in message, message
    print('other user: a member that cannot be signaled is found and reported')


class Clock:
    """A settable clock standing in for time.monotonic."""

    def __init__(self):
        self.now = 0.0

    def __call__(self):
        return self.now


def quiet_api(helper, members):
    api = helper.Darwin.__new__(helper.Darwin)
    api.proc = Mock()
    api.proc.proc_signal_with_audittoken.return_value = 0
    api.fingerprint = Mock(return_value=(0, 0))
    api.members = Mock(side_effect=members)
    return api


def signals(api):
    return [(call.args[0]._obj[5], call.args[1])
            for call in api.proc.proc_signal_with_audittoken.call_args_list]


def token(helper, pid, generation):
    result = helper.AuditToken()
    result[5], result[7] = pid, generation
    return result


def sweep_deadline():
    helper = load('helper', Path(__file__).parent.parent / 'lib/strict-teardown.py')
    kill, term = helper.signal.SIGKILL, helper.signal.SIGTERM
    # A clean run: the first pass finds nobody, the verification pass confirms it.
    api = quiet_api(helper, lambda directory: iter(()))
    helper.cleanup(api, Path('/unused'))
    assert api.members.call_count == 2, api.members.call_count
    assert signals(api) == []

    # The limit passes in the middle of a pass. The pass is not cut short:
    # every member it finds is killed, the ones found earlier included, and
    # the sweep reports that it is incomplete.
    clock = Clock()
    first, second, third = token(helper, 11, 1), token(helper, 22, 2), token(helper, 33, 3)

    forked = token(helper, 44, 4)

    def slow_pass(directory):
        # Pass 1 runs past the limit. Member 33 forked 44 after the listing,
        # so only pass 2 sees 44. Pass 3, the verification, finds nobody.
        if api.members.call_count == 1:
            yield first
            clock.now = helper.SWEEP_SECONDS + 1
            yield second
            yield third
        elif api.members.call_count == 2:
            yield forked

    api = quiet_api(helper, slow_pass)
    warning = io.StringIO()
    with patch.object(helper, 'Darwin', return_value=api), patch.object(helper, 'verify'), \
            patch.object(helper.sys, 'argv', ['helper', 'cleanup', '/unused']), \
            patch.object(helper.time, 'monotonic', clock), \
            patch.object(helper.time, 'sleep'), contextlib.redirect_stderr(warning):
        result = helper.main()
    assert result == 1
    assert signals(api) == [(11, term), (22, kill), (33, kill), (11, kill), (44, kill)], signals(api)
    assert api.members.call_count == 3
    assert 'members remain' not in warning.getvalue(), warning.getvalue()
    message = warning.getvalue()
    assert 'passed its limit' in message and 'the sweep is incomplete' in message, message
    assert 'detached descendants may survive' in message, message
    assert 'Traceback' not in message, message
    print('sweep limit: clean run is two passes; an overdue pass kills every member it finds, a later fork too, and warns')


def final_scan():
    helper = load('helper', Path(__file__).parent.parent / 'lib/strict-teardown.py')
    # A member forks and exits between the listing and its own check: the
    # pass finds nobody, yet the child is alive. The verification pass must
    # run anyway, kill the child, and report that members remained.
    child = token(helper, 77, 4)
    passes = iter([[], [child]])
    api = quiet_api(helper, lambda directory: iter(next(passes)))
    try:
        helper.cleanup(api, Path('/unused'))
    except RuntimeError as exc:
        assert 'sandbox members remain after SIGKILL' in str(exc), str(exc)
    else:
        raise AssertionError('a member missed by the first pass went unreported')
    assert api.members.call_count == 2
    assert signals(api) == [(77, helper.signal.SIGKILL)], signals(api)
    # The verification pass itself runs past the limit and finds a member:
    # the report names both the member and the limit.
    clock = Clock()

    def late_and_slow(directory):
        if api.members.call_count == 2:
            clock.now = helper.SWEEP_SECONDS + 1
            yield child

    api = quiet_api(helper, late_and_slow)
    with patch.object(helper.time, 'monotonic', clock), patch.object(helper.time, 'sleep'):
        try:
            helper.cleanup(api, Path('/unused'))
        except RuntimeError as exc:
            message = str(exc)
        else:
            raise AssertionError('an overdue verification pass with a member reported success')
    assert 'sandbox members remain after SIGKILL' in message, message
    assert 'passed its limit' in message and 'the sweep is incomplete' in message, message
    # Only the verification pass is overdue and it finds nobody: the sweep
    # is clean and must not be reported as incomplete.
    clock = Clock()

    def slow_but_clean(directory):
        if api.members.call_count == 2:
            clock.now = helper.SWEEP_SECONDS + 1
        return iter(())

    api = quiet_api(helper, slow_but_clean)
    with patch.object(helper.time, 'monotonic', clock), patch.object(helper.time, 'sleep'):
        helper.cleanup(api, Path('/unused'))
    assert api.members.call_count == 2 and signals(api) == []
    print('final scan: a pass that found nobody is verified; a late member is killed and reported')


if __name__ == '__main__':
    {'pidfile': pidfile, 'probe': probe, 'signal-errors': signal_errors,
     'scan-cost': scan_cost, 'sweep-deadline': sweep_deadline, 'other-user': other_user,
     'final-scan': final_scan}[sys.argv[1]]()
