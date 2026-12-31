"""Compare two launchers byte for byte except for empty lines over many options and layouts.

policy_compare.py REFERENCE LAUNCHER WORK [STRIDE [RANDOM_CASES [SEED]]]

REFERENCE is the launcher of a release, plain or gzip-compressed. WORK is an
empty directory; its files are left there. STRIDE n runs every nth case of the
fixed list (default 1: all of them).

Every case runs both launchers with the same arguments, environment and files
and compares standard output (the macOS profile or the bubblewrap arguments),
standard error, and the exit code. Launch cases also start a stand-in for the
sandbox engine and compare the arguments, environment and open descriptors it
receives. Prints one line per difference and a summary; exits 1 on any.
"""
import concurrent.futures
import difflib
import gzip
import os
from pathlib import Path
import plistlib
import random
import re
import shutil
import socket
import subprocess
import sys

HARNESSES = ('opencode claude codex goose gemini agy droid qwen codemux pi aider amp crush '
             'cursor-agent copilot cn kimi openhands cline kiro-cli auggie grok').split()
ENGINE = r'''#!/usr/bin/perl
print "arg:$_\n" for @ARGV;
print "env:$_=$ENV{$_}\n" for sort grep { $_ ne "_" } keys %ENV;
opendir(my $d, "/dev/fd"); my $own = fileno($d) // -1;
print "fd:$_\n" for sort grep { /^\d+$/ && -e "/dev/fd/$_" && $_ > 2 && $_ != 3 && $_ != 4 && $_ != $own } readdir($d);
'''


def install(work, name, source):
    """A copy of the launcher; its twin's path differs in three letters."""
    root = work / name
    root.mkdir()
    shutil.copytree(Path(__file__).resolve().parent.parent / 'lib', root / 'lib')
    text = Path(source).read_bytes()
    if source.endswith('.gz'):
        text = gzip.decompress(text)
    (root / 'scode').write_bytes(text)
    (root / 'engine').write_text(ENGINE)
    engine = os.fsencode(root / 'engine')
    text = text.replace(b'SANDBOX_ENGINE="/usr/bin/bwrap"', b'SANDBOX_ENGINE="' + engine + b'"')
    text = text.replace(b'SANDBOX_ENGINE="/usr/bin/sandbox-exec"', b'SANDBOX_ENGINE="' + engine + b'"')
    assert text.count(engine) == 2, 'the engine assignments moved'
    (root / 'scode-launch').write_bytes(text)
    for file in ('scode', 'scode-launch', 'engine'):
        (root / file).chmod(0o755)
    return root


def write(path, text='x\n', mode=0o644):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)
    path.chmod(mode)
    return path


def plain_home(home):
    for name in ('Documents/project/sub', 'Desktop', '.ssh', '.aws', '.config/gh', '.config/scode', '.claude',
                 '.codex', '.gemini', '.grok', '.local/share/opencode', '.config/opencode', '.cargo', '.docker',
                 'project/.git', 'project/sub/deep', 'project/secret dir', 'store', 'store/nested', 'ro/a', 'ro/b/c',
                 'other', 'odd (1) [x] {y} $z^ +*', 'q"uo\\te', 'ünïcode'):
        (home / name).mkdir(parents=True, exist_ok=True)
    for name in ('.npmrc', '.netrc', '.zsh_history', 'project/.env', 'project/file.txt', 'store/login', 'ro/file'):
        write(home / name)
    for name in HARNESSES:
        write(home / 'bin' / name, '\x7fELF', 0o755)
    write(home / 'project/tool', '#!/bin/sh\n', 0o755)
    write(home / '.ssh/helper', '#!/bin/sh\n', 0o755)
    write(home / 'lib/node_modules/@openai/codex/bin/codex.js', '#!/usr/bin/env node\n', 0o755)
    write(home / '.local/share/claude/versions/2.1.351', '\x7fELF', 0o755)
    (home / 'bin/cursor-link').symlink_to('cursor-agent')


def linked_home(home, outside):
    """Dotfiles kept elsewhere: links in every position a block can meet."""
    plain_home(home)
    dot = home / 'dotfiles'
    for name in ('.aws', '.config', '.npmrc', '.docker', '.codex'):
        target = dot / name.lstrip('.')
        target.parent.mkdir(exist_ok=True)
        (home / name).rename(target)
        (home / name).symlink_to(f'dotfiles/{target.name}')
    shutil.rmtree(home / '.ssh')
    (home / '.ssh').symlink_to(home / 'hop1')
    (home / 'hop1').symlink_to('dotfiles/../hop2')
    (home / 'hop2').symlink_to(outside / 'keys')
    shutil.rmtree(home / 'Desktop')
    (home / 'Desktop').symlink_to(home / 'project/secret dir')
    (home / '.pypirc').symlink_to(home / 'gone/pypirc')
    (home / '.kube').symlink_to('loop')
    (home / 'loop').symlink_to('.kube')
    (home / '.azure').symlink_to(outside / 'tab\there')
    (home / 'project-link').symlink_to('project')
    (home / 'project/out').symlink_to(outside)


def keychain_home(home):
    plain_home(home)
    chains = home / 'Library/Keychains'
    chains.mkdir(parents=True)
    write(chains / 'login.keychain-db')
    write(home / 'elsewhere/my.keychain-db')
    prefs = home / 'Library/Preferences/com.apple.security.plist'
    prefs.parent.mkdir(parents=True)
    prefs.write_bytes(plistlib.dumps({
        'DefaultKeychain': [{'DbName': '~/Library/Keychains/login.keychain'}],
        'DLDBSearchList': [{'DbName': '~/Library/Keychains/login.keychain'},
                           {'DbName': str(home / 'elsewhere/my.keychain')},
                           {'DbName': 'relative.keychain'}, {'Guid': 'x'},
                           {'DbName': '/Library/Keychains/System.keychain'}]}))


CONFIGS = {
    'empty': '', 'net-off': 'net: off\n', 'ro': 'fs_mode: ro   # comment\n', 'strict': 'strict: true\r\n',
    'scrub': 'scrub_env: "true"\n', 'login': 'login_store: true\n', 'grok': 'grok_defense: true\n',
    'lists': "blocked:\n  - ~/other\n  - 'it''s'\n  - \"with # hash\"\nallowed:\n  - ~/Documents\n  - store # note\n",
    'lists-ok': "blocked:\n  - ~/other\n  - 'it''s'\n  - \"with # hash\"\nallowed:\n  - ~/Documents\n  - ../store/\n"
                'allowed_ro:\n  - ~/ro/b\n  - ~/ro/a\nnet: off\n',
    'staged': 'allowed_staged:\n  - ~/store/login\n', 'bad-key': 'nonsense: 1\n', 'bad-quote': 'net: "off\n',
    'bad-item': '  - x\n', 'no-newline': 'net: off', 'nul': 'net: off\n\0# x\n', 'large': '#' * 1048577,
    'limit': ('#' * 1023 + '\n') * 1024,
}


def fixed_cases(homes, extra):
    plain, linked, chains = homes['plain'], homes['linked'], homes['chains']
    for options in ([], ['--strict'], ['--ro'], ['--no-net'], ['--strict', '--ro'], ['--strict', '--ro', '--no-net'],
                    ['--trust', 'trusted'], ['--trust', 'untrusted'], ['--scrub-env', '--keep-env', 'AWS_KEY'],
                    ['--no-net', '--net-proxy-port', '8123']):
        for home in (plain, linked):
            yield home, options, ['claude'], {}
    grants = [
        ['--allow', '~/Documents'], ['--allow', '~/.config/gh/'], ['--allow', '~/.ssh', '--allow', '~/.aws/x'],
        ['--allow', '/'], ['--allow', '~'], ['--allow', 'missing/child'], ['--allow', '~//Documents/./project/../project'],
        ['--allow', '~/.kube'], ['--allow', '~/gone'], ['--allow', '~/odd (1) [x] {y} $z^ +*', '--allow', '~/q"uo\\te'],
        ['--allow-ro', '~/ro/b/c', '--allow-ro', '~/ro/a', '--allow-ro', '~/ro', '--allow-ro', '~/ro/a'],
        ['--allow-ro', '~/.ssh'], ['--allow-ro', '~/project'], ['--allow-ro', '~/project/sub', '--allow', '~/project/sub/deep'],
        ['--allow-ro', '~/missing'], ['--allow-ro', '/usr'], ['--allow', '~/store', '--allow-ro', '~/store/nested'],
        ['--block', '~/other'], ['--block', 'sub', '--allow', 'sub/deep'], ['--block', '../project/sub/'],
        ['--block', '~/project'], ['--block', '~/loop'], ['--block', '~/ünïcode'], ['--block', '/tmp/none/deep'],
        ['--block', 'out', '--block', '~/project-link/sub'], ['--block', '~/store', '--allow', '~/store/nested'],
        ['--block', '~/.claude'], ['--block', '~/Library'], ['--block', '~/bin'], ['--block', '~/missing'],
        ['--block', '/usr/bin/false'], ['--block', '~/other', '--allow', '~/other', '--block', '~/dotfiles'],
        ['--allow-staged', '~/store/login'], ['--allow-staged', '~/.config/gh/HOSTS', '--block', '~/.config/GH'],
        ['--allow-staged', '~/.npmrc'], ['--allow-staged', '~/store'], ['--allow-staged', 'state.json', '--ro'],
    ]
    for options in grants:
        for home in (plain, linked):
            yield home, options, ['codex'], {}
            yield home, ['--strict'] + options, ['codex'], {}
    yield linked, ['--ro'] + grants[10] + grants[17], ['codex'], {}
    for harness in HARNESSES:
        yield linked, ['--strict'], [harness], {}
    commands = [
        ['/usr/bin/env', 'claude'], ['env', '-u', 'X', 'A=b', 'codex', 'x'], ['bash', '-c', 'cd / && claude -p hi'],
        ['nice', '-n', '5', 'codex'], ['timeout', '--', '5', 'claude'], ['sh', '-lc', "'gemini' x"], ['tool'],
        [str(linked / 'bin/cursor-link')], ['../bin/agy'], ['sub/../tool'], ['missing-command'], ['/nope/x'],
        [str(linked / 'lib/node_modules/@openai/codex/bin/codex.js'), 'exec'], [str(plain / '.ssh/helper')],
        [str(linked / '.local/share/claude/versions/2.1.351')], [str(extra['configs'] / 'program')], ['true', 'a b', '$x'],
    ]
    for command in commands:
        yield linked, ['--strict'], command, {}
        yield plain, [], command, {}
    for name in CONFIGS:
        path = str(extra['configs'] / name)
        yield plain, ['--config', path], ['grok'], {}
        yield linked, [], ['claude'], {'SCODE_CONFIG': path}
        yield plain, ['-C', str(extra['project-configs'] / name)], ['claude'], {}
    yield plain, ['-C', str(extra['project-configs'] / 'hardlink')], ['claude'], {}
    yield plain, ['-C', str(extra['project-configs'] / 'symlink')], ['claude'], {}
    for where in ('~', '.', 'sub', '~/Documents/project', '~/project-link', '~/project-link/', '~/.aws', '~/nowhere', '/',
                  '~/.config', '~/project/secret dir'):
        for options in ([], ['--strict'], ['--ro'], ['--strict', '--ro']):
            yield linked, ['-C', where] + options, ['codex'], {}
    child = ['/usr/bin/env', f'HOME={extra["child"]}', 'USERPROFILE=x', str(chains / 'bin/claude')]
    for options in ([], ['--login-store'], ['--login-store', '--strict'], ['--login-store', '--no-login-store'],
                    ['--login-store', '--block', '~/Library'], ['--allow', '~/Library/Keychains'],
                    ['--login-store', '--ro', '--allow-ro', '~/Library']):
        for command in (['claude'], ['agy'], ['codex'], child):
            yield chains, options, command, {}
    for name, value in (('SCODE_NET', 'off'), ('SCODE_NET', 'maybe'), ('SCODE_FS_MODE', 'ro'), ('SCODE_FS_MODE', 'x'),
                        ('SSH_AUTH_SOCK', str(extra['socket'])), ('XDG_RUNTIME_DIR', f'/run/user/{os.getuid()}'),
                        ('XDG_RUNTIME_DIR', '/tmp'), ('CHROMIUM_FLAGS', '--no-sandbox -x'), ('NODE_OPTIONS', '--trace-warnings'),
                        ('HOME', f'{linked}/'), ('HOME', str(extra['home-link'])), ('HOME', '/'), ('HOME', 'rel'),
                        ('TMPDIR', 'relative'), ('TMPDIR', '/nonexistent'), ('LC_ALL', 'C')):
        yield linked, ['--strict', '--allow', '~/ünïcode'], ['claude'], {name: value}
        yield plain, [], ['claude'], {name: value}
    for options in (['--bogus'], ['--block'], ['--net-proxy-port', '1'], ['--trust', 'x'], ['--config', '/none'],
                    ['--block', 'a\tb'], ['--allow', ''], ['--keep-env', 'A=B'], ['--ro', '--ro', '--rw']):
        yield plain, options, ['claude'], {}


def random_case(rng, homes):
    home = homes[rng.choice(('plain', 'linked', 'linked', 'chains'))]
    options = rng.sample(['--strict', '--ro', '--no-net', '--scrub-env', '--login-store'], rng.randrange(4))
    paths = ['~/Documents', '~/.ssh', '~/.aws', '~/.config', '~/.config/gh', '~/store', '~/store/nested', '~/other', 'sub',
             'sub/deep', '~/ro', '~/ro/a', '~/ro/b', '~/dotfiles', '~/dotfiles/aws', '~/hop1', '~/.codex', '~/missing',
             '~/project', '~', '/', '/usr/bin', '/tmp', '~/project/secret dir', '~/Desktop', '~/.npmrc', '~/Library', 'out']
    for _ in range(rng.randrange(7)):
        options += [rng.choice(['--block', '--block', '--allow', '--allow', '--allow-ro', '--allow-staged']), rng.choice(paths)]
    if rng.random() < .3:
        options += ['-C', rng.choice(['~/Documents/project', 'sub', '~/project-link', '~/.config', '~'])]
    return home, options, [rng.choice(['codex', 'claude', 'true', 'grok'])], {}


def main():
    reference, launcher, work = sys.argv[1:4]
    stride, count, seed = (int(value) for value in (sys.argv[4:] + ['1', '0', '1'][len(sys.argv[4:]):]))
    work = Path(work).resolve()
    old, new = install(work, 'old', reference), install(work, 'new', launcher)
    outside = work / 'outside'
    for name in ('keys', 'tab\there'):
        (outside / name).mkdir(parents=True)
    homes = {name: work / 'homes' / name for name in ('plain', 'linked', 'chains')}
    plain_home(homes['plain'])
    linked_home(homes['linked'], outside)
    keychain_home(homes['chains'])
    extra = {'configs': work / 'configs', 'project-configs': work / 'projects', 'child': work / 'child',
             'home-link': work / 'home-link', 'socket': work / 's'}
    extra['home-link'].symlink_to(homes['linked'])
    (extra['child'] / 'Library').mkdir(parents=True)
    (extra['child'] / 'Library/Keychains').symlink_to(homes['chains'] / 'Library/Keychains')
    listener = socket.socket(socket.AF_UNIX)
    os.chdir(work)
    listener.bind('s')
    for name, text in CONFIGS.items():
        write(extra['configs'] / name, text)
        write(extra['project-configs'] / name / '.scode.yaml', text)
    write(extra['configs'] / 'program', '#!/bin/sh\n', 0o755)
    for name, link in (('hardlink', os.link), ('symlink', os.symlink)):
        (extra['project-configs'] / name).mkdir()
        link(extra['configs'] / 'ro', extra['project-configs'] / name / '.scode.yaml')

    def run(root, case, platform):
        home, options, command, environment = case
        env = {'HOME': str(home), 'PATH': f'{home}/bin:/usr/bin:/bin', 'TERM': 'dumb', 'LANG': 'C.UTF-8',
               'AWS_KEY': 'k', 'AWS_SECRET_ACCESS_KEY': 's', 'OUTPUT_PATH': 'caller', 'TMPDIR': '/tmp'}
        env.update(environment)
        program = 'scode'
        if platform:
            env['_SCODE_PLATFORM'] = platform
            options = ['--dry-run'] + options
        else:
            program = 'scode-launch'
        result = subprocess.run([str(root / program), *options, '--', *command], env=env, cwd=home / 'project',
                                stdin=subprocess.DEVNULL, capture_output=True, timeout=600)
        # An error met several times may be reported fewer times. The shells of
        # one launch each warn about a locale the host does not have.
        messages = [line for line in dict.fromkeys(result.stderr.splitlines(True)) if b'warning: setlocale:' not in line]
        text = result.stdout + b'--- stderr\n' + b''.join(messages) + b'--- exit %d\n' % result.returncode
        if root is old:
            text = text.replace(os.fsencode(old), os.fsencode(new))
        # New in 0.8.1, last but for the keychain rule. It only adds a deny.
        text = re.sub(rb'; Directories above a blocked path keep their names\n\(deny file-write-unlink\n(  \(literal ".*"\)\n)+\)\n', b'', text)
        # New in 0.8.2. They hide a block that appears before bubblewrap mounts.
        text = re.sub(rb' --ro-bind-try (?:\\.|\S)*/\.\./(?:proc/tty/ldisc|dev/null) (?:\\.|\S)+', b'', text)
        text = re.sub(rb'arg:--ro-bind-try\narg:.*/\.\./(?:proc/tty/ldisc|dev/null)\narg:.*\n', b'', text)
        if not platform:
            # 0.7.3 left the teardown rules out when its probe was slow, and
            # passed on two variables that starting python3 on macOS had added.
            text = re.sub(rb'\n; Per-run strict teardown identity.*\n(\(.*\n){3}\n?', b'\n', text)
            text = re.sub(rb'env:(MANPATH|__CF_USER_TEXT_ENCODING)=.*\n', b'', text)
            text = re.sub(rb'scode: strict descendant teardown unavailable.*\n', b'', text)
            text = re.sub(rb'scode\.(teardown|no-sandbox|\d+)\.[A-Za-z0-9]{6,8}', rb'scode.\1.X', text)
        # Empty lines mean nothing in a policy, and a new section moves them. In
        # messages they are not compared either.
        return re.sub(rb'\n+', b'\n', text)

    # 0.7.3 ends with "blocked[@]: unbound variable" when the Bash 3.2 of macOS
    # generates the Linux arguments for --allow /; on Linux the case is compared.
    def crashed(before, platform):
        return sys.platform == 'darwin' and platform == 'linux' and b'blocked[@]: unbound variable' in before

    cases = [(case, platform) for case in fixed_cases(homes, extra) for platform in ('darwin', 'linux')][::stride]
    rng = random.Random(seed)
    cases += [(random_case(rng, homes), rng.choice(('darwin', 'linux'))) for _ in range(count)]
    # Real launches: the engine is a stand-in, everything before it is real.
    launch = [([], ['true', 'a b'], {}), (['--strict'], ['codex'], {}), (['--ro', '--allow-ro', '~/ro'], ['claude'], {}),
              (['--strict', '--scrub-env', '--no-net'], ['claude'], {'PERL5OPT': '-Mnone', 'PERL5LIB': '', 'PERL_UNICODE': 'SA'}),
              (['--allow', '~/Documents'], ['codex'], {'LC_ALL': 'xx_YY.none', 'PERL_BADLANG': '1', 'DEVELOPER_DIR': '/none'}),
              ([], ['./tool'], {'OLDPWD': '/', 'SHLVL': '4', 'PWD': '/none', 'BASH_FUNC_x%%': '() { :; }', 'odd.name': '1'}),
              ([], ['claude'], {'MACHTYPE': 'none', 'CDPATH': '/', 'SECONDS': '5'})]
    cases += [((homes[name], *rest), None) for name in ('plain', 'linked') for rest in launch]

    def compare(item):
        case, platform = item
        return item, run(old, case, platform), run(new, case, platform)

    different = 0
    accepted = 0
    skipped = 0
    with concurrent.futures.ThreadPoolExecutor(min(12, os.cpu_count() or 4)) as pool:
        for (case, platform), before, after in pool.map(compare, cases):
            accepted += before.endswith(b'--- exit 0\n')
            if before == after:
                continue
            if crashed(before, platform) and after.endswith(b'--- exit 0\n'):
                skipped += 1
                continue
            different += 1
            print(f'DIFFERENT {platform or "launch"} {case[0].name} {case[1]} {case[2]} {case[3]}')
            lines = [text.decode(errors='backslashreplace').splitlines() for text in (before, after)]
            print('\n'.join(list(difflib.unified_diff(*lines, 'before', 'after', lineterm='', n=0))[:14]))
    print(f'{len(cases)} cases, {accepted} with a policy, {different} different, {skipped} skipped: the reference crashes')
    return 1 if different or accepted < len(cases) // 2 else 0


if __name__ == '__main__':
    sys.exit(main())
