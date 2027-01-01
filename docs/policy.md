# Filesystem and network policy

## Platform and mode matrix

Permissions below remain subject to explicit blocks, grants, and final
invariants in the precedence table.

| Resource | macOS default | macOS strict | Linux default | Linux strict |
|---|---|---|---|---|
| Initial filesystem view | Allow-default minus selected blocks | Deny-default with runtime exceptions | Selected mounts; other host paths absent | Selected system mounts; HOME not broadly mounted |
| Project | Read-write, or read-only with `--ro` | Same | Same | Same |
| System | Accessible under host permissions | Read-only system paths listed below | Existing `/usr /opt /lib /lib64 /bin /sbin /etc` read-only | Same |
| HOME | Accessible except blocks | Only explicit and detected harness grants | Bound read-write except masks | Only explicit and detected harness grants |
| Temporary storage | Shared paths remain reachable; private TMPDIR provided | Private per-run scratch; shared temp denied unless granted | Private `/tmp` tmpfs | Private `/tmp` tmpfs |
| Detected harness state | Usually already reachable unless blocked | Automatic read-write grant | Usually already reachable unless blocked | Automatic read-write bind, only if it exists |
| Runtime sockets | Subject to profile/host permissions; the authorization daemon and agents denied without the login-store grant (securityd stays reachable) | Broad Mach lookup remains, minus the authorization daemon and agents without the login-store grant (securityd stays reachable) | Validated XDG runtime directory when network is on | No automatic XDG runtime bind |

macOS strict permits reads from `/usr`, `/opt`, `/System`, `/Library`,
`/private/var/db`, `/private/var/run`, `/private/var/select`,
`/private/etc`, `/dev`, `/bin`, `/sbin`, and `/etc`. It imports Apple's
private `system.sb` and allows process execution/fork, sysctl reads, and Mach
lookup. These are material runtime exceptions to deny-default. In both macOS
modes the profile ends with a deny of Mach lookups for `com.apple.authd`, the security agent names, and
`com.apple.securityd.xpc`, and a deny of the login keychain directories
(`com.apple.SecurityServer` stays reachable), unless the login-store grant is
applied and `login.keychain-db` resolves; see
[keychain services](security.md#keychain-services-on-macos). Strict mode
also permits metadata-only reads (`file-read-metadata`) of the home and of
every ancestor directory of a granted path, so a harness can stat and
canonicalize its way to a grant; contents outside grants stay denied.

Linux supplies private `/proc` and `/dev`. Its default runtime bind requires
`XDG_RUNTIME_DIR` to resolve to `/run/user/$UID`, owned by the user with mode
0700. Strict mode and `--no-net` omit that automatic bind.

## Trust presets

| Preset | Scalar settings | Additional behavior |
|---|---|---|
| `standard` | No overrides; same as omitting `--trust` | Normal config precedence |
| `trusted` | Read-write project, network on, strict off, scrub off | Default path blocks still apply |
| `untrusted` | Read-only project, network off, strict on, scrub on | Disables automatic harness-state and Keychain grants |

The four explicit flags `--strict --no-net --scrub-env --ro` do not disable
automatic harness-state grants or opt-in macOS login-store grants. They are not
equivalent to `untrusted`. scode never reads or copies a login.

Presets override config scalars for their four settings. Explicit CLI scalar
flags override presets. Config path grants still apply. Selecting a credential
directory as the project can expose it even under `untrusted`.
For unknown code, start with `scode --trust untrusted --cwd ./review -- command`
and inspect `--dry-run` before adding grants.

## Precedence

Scalar priority is explicit CLI, preset, user config, restrictive project
config, environment, then defaults. Grok defense forces strict and scrub on
after those choices for a detected Grok command.

Path policy has separate rules; it is not a single last-option-wins list:

| Source or invariant | Effect |
|---|---|
| Built-in/platform blocks | Removed when covered by an explicit CLI or user-config allow |
| User/project blocks | Retained unless explicitly reopened by a user-config or CLI allow |
| CLI blocks | Beat overlapping config allows in either ancestor direction; CLI allows can make exceptions |
| Project `allowed` / `allowed_ro` / `allowed_staged` | Never authorizes access; redundant entries add no authority |
| Project grant | Reopens a project inside a built-in blocked parent; built-in and custom blocks inside the project stay blocked in both modes; a custom block covering the project requires an authoritative read or read-write grant |
| Internal command/preload grants | Cannot override retained custom blocks; the command exception applies only to default/platform blocks |
| Automatic harness state | Read-write; skipped under `untrusted`, outside effective HOME after symlink resolution, or when blocked; built-in blocks inside state remain denied |
| macOS login store | Off by default; `--login-store` or user `login_store: true` opts in; `--no-login-store`, `no_login_store: true`, `untrusted`, a custom block on either path, a missing `~/Library/Keychains/login.keychain-db`, or a default or login keychain recorded in `com.apple.security.plist` that is absent or outside `~/Library/Keychains`, or a preference file that cannot be read (see [security](security.md#keychain-services-on-macos)) suppresses the whole grant. Without the applied grant, Mach lookups of `com.apple.authd`, the security agent names, and `com.apple.securityd.xpc` are denied by the final rule, and so are the login keychain directories; file allows do not reopen either |
| Explicit child allow | Can reopen a child of a blocked parent; allowing a parent also covers descendants |
| Grok mandatory blocks | Overlapping explicit allows are refused |
| Final project read-only rule | `--ro` remains effective even with a broader writable grant, and for an `--allow` of a directory inside the project: that directory stays readable and is not writable, on macOS and on Linux |
| Terminal control in strict mode (macOS) | When the command's stdin, stdout, or stderr is a terminal, strict allows control requests (`file-ioctl`) on that device and on `/dev/tty` when it is the controlling terminal, and data writes by path only when one of the launch's descriptors holds the device open for writing (reads of device files under `/dev` are allowed by strict's system rule whatever the descriptors hold); `/dev/tty` is granted only when `/bin/ps` names the controlling terminal or a descriptor was opened through `/dev/tty`; with `--log`, stderr is scode's pipe and does not count; device names are limited to `/dev/console`, `/dev/tty*`, and `/dev/cu.*` with letters, digits, dots, underscores, and hyphens; input injection (`hid-control`, which governs `TIOCSTI`) stays denied |
| Input injection (macOS) | `hid-control` is denied in default and strict mode (0.7.1+); no grant reopens it |
| Privilege-command restriction | Reasserted after all grants in this working tree; see below |

Order among `--allow`, `--allow-ro`, `--allow-staged`, and `--block` flags does not determine
precedence. `--allow` grants reads and writes. Repeatable `--allow-ro PATH`
grants reads and execution while capping writes at read-only, including when
the project or another writable grant overlaps it. On macOS it emits
`file-read*` and `process-exec` grants followed by a `file-write*` denial;
Linux uses `bwrap --ro-bind`. The final privilege execution restriction still
applies. Use the narrowest subtree required.

Read-only grants work in strict mode and can reopen a CLI block, a built-in
block, or the account-home block created by a synthetic HOME. They do not
remove write denials. User config `allowed_ro:` has the same read authority,
except that an overlapping CLI block wins in either ancestor direction.
Project `allowed_ro:` entries are ignored. Paths resolve against the selected
project, follow symbolic links, and undergo the same validation as `--allow`.
Missing read-only paths are refused on both backends, including in dry-run;
create them before granting access. Dry-run shows the resolved grants.
Blocks nested inside a read-only grant remain blocked. An explicit grant at
or below a block can reopen that path, but does not lift deeper blocks.

For example, `--strict --block /store --allow-ro /store/bin/tool` can execute
that tool without allowing it to change itself or read siblings in `/store`.

Since 0.6.8, macOS `--allow-staged PATH` grants read-write access to the exact
file and siblings named `PATH.tmp.<8 hex digits>`. The escaped,
anchored SBPL regex matches case-insensitively across the whole staged path,
including directory and base names, and adds no directory listing access or
descendants. It supports creating a missing base file and atomically renaming
a staging file onto it, in normal and strict modes. Existing directories and
other non-regular base paths are refused, as are symlinked base files (including
dangling links). Linked ancestor directories are resolved like `--allow`.

User config `allowed_staged:` has the same authority, except that overlapping
CLI blocks win, including blocks naming a matching staging sibling. Explicit
CLI grants can reopen blocks. Project entries add no authority. The untrusted
preset retains explicit grants, as it does for `--allow`, but adds none
automatically. Project read-only and `--allow-ro` write caps still apply.
JSON and legacy logs record the base paths as `allowed_staged`.

The macOS kernel matches this path regex without regard to letter case
(observed on macOS 27.2.1, also on a case-sensitive volume). This applies to the
whole staged path, not just the suffix: `/vol/STORE/Login.tmp.ABCDEF12` can match
a grant for `/vol/store/login`. Block conflict checks compare the whole path without regard
to ASCII letter case, so a block spelled in another case still wins. Names that are not eight hexadecimal digits
stay denied.

Linux rejects `--allow-staged` and user-config `allowed_staged:`. The bind-mount
backend cannot restrict future filenames to this pattern or provide atomic
replacement through an individual file mount without exposing its directory.

On Linux, paths must exist to be bound. In releases through v0.6.0, default-mode
allows only rebind children of blocked paths; they do not introduce arbitrary
host subtrees. This working tree fixes that limitation. Strict mode already
binds existing explicit paths. Missing strict allows warn and are not created.

## Default blocks and project overrides

The canonical exact path lists are `DEFAULT_BLOCKED`, `DARWIN_EXTRA_BLOCKED`,
and `LINUX_EXTRA_BLOCKED` in [scode](../scode). They protect named paths, not
all possible copies of sensitive data.

Common blocks include Documents, Desktop, Pictures, Downloads, Music, Movies,
Videos, SSH/signing keys, cloud/container credentials, password stores,
package/VCS tokens, and shell/database histories. macOS also blocks all of
`~/Library`, except for opt-in [login-store grants](harnesses.md#claude-code-on-macos)
for `claude` and `agy` in normal and strict modes. `~/Library/Keychains` is
read-write; `~/Library/Preferences/com.apple.security.plist` is read-only when
present. Project `login_store` cannot enable the grant. Every process in an
enabled sandbox can read without a dialog items whose access list trusts
`/usr/bin/security`, including the harness login with its refresh token and
tokens stored by other tools. It can read and copy out `login.keychain-db`,
encrypted under the account's login password, which can then be attacked offline.
It can create, modify or delete files in the keychain directory. It cannot change
the default keychain or search list through the read-only preference file.
Without the grant, a sandboxed `claude` on macOS falls back to
`~/.claude/.credentials.json` if one exists and is accessible; scode does not
inspect that file. See [security](security.md) for manual-grant precedence.
No browser data is
automatically granted. Linux adds
Mozilla, Chrome, Chromium, Brave, Thunderbird, Signal, Flatpak, and Snap state.

When effective HOME differs from account home, the latter is blocked as a whole.
Explicit grants and project selection still matter. Custom blocks inside the
project are reasserted after the project grant.

Strict mode applies built-in blocks inside every grant. Deny-default already
hides a built-in block outside the grants, but a grant that covers one used to
reopen it: through v0.6.5, `scode --strict -C ~` left `~/.ssh` readable
because it lay inside the project. Now a built-in block with any spelling
strictly inside the project, an explicit allow, or detected harness state is
denied again after that grant on macOS and masked after the bind on Linux.
This includes a block whose link resolves into the grant from outside it,
including a system read grant or the private per-invocation macOS temp grant.

An explicit allow of the block, its link name, its resolved target, or an
ancestor lifts it, as in default mode. An explicitly allowed child of a block
is granted again after the block. Automatic harness state cannot lift a
built-in block, even when a state symlink points inside it. A project that is
itself a built-in block, or lies inside one, is granted: selecting the project is an
explicit choice, as in default mode. A custom block that covers the whole
project is refused unless an authoritative grant reopens it. A read-only
grant at or below that block can reopen project reads while keeping the
project read-only. A broader read-only grant does not lift nested custom blocks.

The project exception covers only the project and its descendants, including
under automatic harness state: with `~/.aws -> ~/.codex/aws`, selecting
`~/.codex/aws/project` grants that project while `~/.codex/aws/credentials`
stays blocked despite the broader `~/.codex` state grant. Selecting
`~/.codex/aws` itself grants that entire project. Blocks strictly inside the
project still apply. Every later re-denial preserves this exception, including
when a different spelling of the block lies inside a restored child allow.
macOS excludes the project from its built-in parent's denial predicate. Linux
masks built-in parents, restores only the project, then masks blocked children.

On Linux, strict mode also masks custom blocks inside detected harness state
and system read grants; through v0.6.5 they were masked only inside the project
or an explicit allow. Read-only project binds follow all
ancestor grant restorations and precede the final Linux masks, so `--ro`
cannot reopen a blocked child or be hidden by a writable ancestor in either
mode. Only child exceptions that cannot cover the project are restored after
these masks. macOS applies its final project write denial after all restores.
Missing targets on read-only mounts cannot be created from inside the sandbox.

On Linux a block that does not exist gets no fixed mask when its parent
directory is missing or is mounted read-only. Another process can create it
before bubblewrap mounts. For each such block scode adds two `--ro-bind-try`
arguments whose sources lead through the blocked path, so bubblewrap itself
decides at the mount: a new directory is covered with an empty one (on a kernel
without `/proc/tty/ldisc` it stops the launch), a new file stops the
launch, and a path that is still missing is skipped. Three cases stay visible:
a block of this kind that another process creates after the command has
started, one below a directory that has no search permission, and one that
becomes a link to a directory more than 32 levels deep.

The command executable and scode's injected Node preload have exact-file
exceptions after built-in blocks on both platforms. The preload is granted
read-only, including its resolved target and any temporary space-free alias;
its directory and sibling files remain blocked. macOS also permits ancestor
metadata so Node can resolve the preload path. Custom blocks remain
authoritative: a custom block covering the preload disables its injection,
and one covering the command suppresses the command exception. If an
installation path contains spaces and a retained custom block covers the
temporary preload alias (for example, `--block /tmp`), scode refuses the
launch before creating the link or emitting policy. Use an installation
path without spaces or revise the custom block to launch.

Both platforms use the same emission rule after resolving policy sources:
grants expose their selected paths, retained blocks restrict those grants,
and authoritative child allows reopen only their selected children. A later
restoration must preserve every retained block within it and the built-in
project exception. Final guards apply this same rule; they add no authority.
On macOS, each block denial excludes its authoritative child allows in its
predicate. Repeating the denial therefore cannot revoke those exceptions;
a different retained block still applies its own predicate. This also covers
chains whose intermediate link lies inside a restored allow and whose target
contains a separately allowed file.
The project remains read-only under `--ro`. Exact command and preload
exceptions follow the blocks, subject to custom policy, and cannot add write
access. They also cannot revoke writes granted by the project or an explicit
allow: Linux adds an exact read-only bind only when the preceding mounts hide
the file. Metadata-only ancestor access on macOS supports path resolution.
The final privilege-command restriction overrides every execution grant.

The pure reference model in `test/policy_model.js` expresses these decisions
without inspecting emitted rules. `test/19_generated_policy.bats` compares it
with full CLI dry-runs on both backends. The generator covers link chains,
block spellings, child/ancestor/target grants, automatic state, runtime files,
strict mode, and read-only projects. Separate evaluators apply SBPL rules in
order and Linux mounts in order, including parent mounts that hide earlier
child mounts. Queries concern existing synthetic host files, not files created
inside private tmpfs mounts or macOS metadata-only access.
The matrix includes projects nested inside resolved built-in targets and
queries sibling credentials under automatic state grants.

macOS denies execution of basenames `sudo`, `su`, `login`, `doas`, and
`pkexec`. Linux masks the installed files `LINUX_PRIVILEGE_TOOLS` names in
[scode](../scode): those in `/usr/bin`, the classic `sudo.ws`, and the sudo-rs
names that Ubuntu 26.04 installs (`sudo-rs`, `su-rs`, and the binaries in
`/usr/lib/cargo/bin`).

On Linux every mask is mounted on the path with all symbolic links resolved.
bubblewrap cannot mount on a link: it resolves an absolute link against its
staging root and refuses to start. A mount on the resolved target covers every
name that leads to it, such as `/usr/bin/sudo` through `/etc/alternatives/sudo`
on Ubuntu 26.04, or a dotfile manager's `~/.aws` link. A missing privilege tool
or a dangling link to one is skipped. A dangling link in a block list is
blocked at its target path, or at the topmost missing directory above the
target, so neither the target nor its parents can be created in the sandbox.

On macOS Seatbelt matches a rule against the path the kernel resolved, so a
deny on a link name alone does not protect the link's target. Through v0.6.4,
with `~/.aws` linked to `~/dotfiles/aws`, `cat ~/dotfiles/aws/credentials`
printed the secret inside the sandbox. Every macOS deny rule now names each
spelling of the blocked path: the link name as written, each path met while
its links resolve (a link in the final component, in an ancestor such as
`~/.config`, or in a chain of links), and the canonical target. A dangling link
is denied at the target path its creation would use; a link cycle is denied
under every name in it. A custom block keeps its spelling before resolution as
well as its canonical path. Later grants (the project override, `~/Library`
carve-outs, and child allows) are followed by a deny for any block spelling
inside them, so a grant never reopens a block's resolved target. An allow of a
built-in block's link name or of its resolved target lifts that block on both
platforms, as an allow of the literal path already did.
For a custom block, only an allow covering its resolved target lifts the
block. Allowing an ancestor of its written link name does not lift it when
the target lies outside that ancestor.
Releases through v0.6.0 could reopen these with later grants; the working tree
reasserts them after grants. These restrictions do not identify renamed copies
or every privilege mechanism and do not replace the OS user boundary.

## Network and other authority

Network access is on by default. `--no-net` denies macOS network operations or
creates a Linux network namespace. Nonstandard inherited file descriptors are
closed. Standard streams and explicitly allowed pathname Unix sockets can still
carry data or authority. A Docker socket grant, for example, gives access to
the service behind that socket. Read-only project access does not make the
entire sandbox read-only.

## One proxy port without network

Since 0.7.0, `--net-proxy-port PORT` keeps one path out of a sandbox whose
network is off. It is meant for a caller that runs a filtering proxy outside
the sandbox and points the sandboxed command at `http://127.0.0.1:PORT`.
scode opens the port; it does not run or configure a proxy and sets no
environment variable. What the port reaches is decided by whatever listens
behind it.

- The option requires the resolved network mode to be off (`--no-net`,
  config `net: off`, or the untrusted preset). With the network on it is
  refused, so it never widens a sandbox.
- PORT is 1024 to 65535.
- macOS: the profile adds one rule,
  `(allow network-outbound (remote tcp "localhost:PORT"))`: after the
  network deny in the default profile, and as the only network rule under
  the strict profile's deny-default. The sandboxed
  command reaches that port of the host's loopback. Every other port, every
  other address, name resolution, and listening stay denied. Any local
  process can reach the same port, as it can any loopback listener.
- Linux: the network namespace has its own loopback and cannot reach the
  host's. `--net-proxy-socket PATH` is required and names an existing Unix
  socket by absolute path. scode resolves links in the path, requires the
  socket to be owned by the invoking user, binds it read-only into the sandbox, and
  starts `lib/net-relay.py` inside it with `/usr/bin/python3`: the helper
  listens on `127.0.0.1:PORT` in the namespace, forwards each connection to
  the socket, and then executes the command under the same PID with the
  caller's environment. The command runs only after the relay reported
  that it is serving; a relay that cannot start ends the launch with
  status 125. The relay is a detached process inside the sandbox's PID
  namespace and ends with it. Without `/usr/bin/python3` or the helper the
  launch is refused. Naming the socket is an explicit grant: it is the last
  mount, after every policy pass, so it is reachable even under a `--block`
  or a read-only parent that covers its path. scode checks the socket once and bubblewrap resolves the
  path again when it mounts it, so keep the socket where no sandboxed
  command can replace it. The socket is bound read-only, which still
  allows connecting and stops the sandbox from changing its mode. An error
  the relay itself sees on a connection is passed to the sandboxed command
  as a TCP reset. A Unix socket has no reset in either direction: toward
  the caller's socket an error is an ordinary close, and a listener that
  dies mid-reply reaches the sandboxed command as a clean end of stream.
  The protocol spoken through the port must not treat end of stream as the
  end of a message; an HTTP proxy request and a TLS stream do not.
- macOS refuses `--net-proxy-socket`.

The sandboxed command can send anything through the port that the listener
accepts. A proxy that allows a host allows every use of that host.

## macOS strict descendant teardown

Seatbelt has no session lifetime boundary. In strict mode, scode adds a
unique pair of existing marker files to the profile: one denies reads and
the other permits reads. Both files are protected against sandboxed writes.
scode reads the helper before the command starts and keeps it in memory, so
the command cannot change it. The helper runs outside Seatbelt at exit, before
scratch accounting and removal. It enumerates processes and uses
`sandbox_check` to identify this pair of permissions, regardless of parent,
process group, `setsid`, or double fork. It sends SIGTERM, rescans during a
one-second grace period, then sends SIGKILL and rescans for up to one second.
A verification scan always follows and itself sends SIGKILL to any member it
finds. The sweep has a limit of 15 seconds: a scan in progress is never cut
short, but once the limit passes during a TERM or KILL scan, one more KILL
scan and the verification scan follow and scode warns that the sweep is
incomplete and that detached descendants may survive. See
[strict teardown cost](security.md#strict-teardown-cost-on-macos).
Signals use Darwin audit tokens with PID generations, so PID reuse cannot
redirect a signal to a different process.

Before it signals anything, the helper checks the API against a sandboxed
probe and the unsandboxed parent, including rejection of a stale PID
generation. The check starts just before the command and runs beside it, so no
launch waits for it and processes that the command leaves behind cannot slow it
down. If it fails, it is made once more after the command, and its warning
appears at the end of the run. This requires the
installed `lib/scode/strict-teardown.py` and `/usr/bin/python3`. If identity
or generation-checked signaling is unavailable, scode warns that detached
descendants may survive. It does not fall back to process names, environment
markers, or process-group guesses. An exit-time failure also warns and keeps
the command's exit status.

Runtime tests on macOS 27.2 (26B123, arm64) killed a TERM-ignoring,
double-forked `setsid` descendant after normal exit, a logged run, and parent
TERM and QUIT. They also preserved an unrelated process and a concurrent scode
sandbox. These tests do not establish a kernel lifetime boundary: SIGKILL
of scode prevents its exit trap, API failures can prevent identification,
and continuous forking or uninterruptible processes can exceed the bounded
cleanup window. A process whose sandbox no longer exposes the identifying
permission pair cannot be classified by this mechanism. Default mode has
no descendant sweep. macOS versions other than the tested one require their
own runtime evidence.
