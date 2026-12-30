# Release gate

The canonical checklist is [Release procedure](releases.md).

| Rule | Required evidence |
|---|---|
| scode never reads, copies, changes, or guesses a harness login. It must not invoke a Keychain tool, write a credential file, or initiate a password dialog. | Static launcher checks plus offline fake-harness runs in normal, strict, legacy-flag, and untrusted modes: zero fake security calls, no state writes, existing synthetic mirrors and backups unchanged, no login refusal. |
| Login-store access is opt-in; a harness uses its own store. | macOS profiles deny access by default. CLI/user opt-in grants eligible claude/agy the keychain directory read-write and existing security preferences read-only. Opt-outs, custom blocks, and untrusted suppress the whole grant. Synthetic kernel tests deny preference writes, replacement, and creation when absent. System security remains executable. |
| No sandboxed process can make an authorization session or read the login keychain directories, unless the login-store grant is applied and the login keychain resolves. | One launcher decision yields the file grant and the final Mach deny. Profile-text tests cover default, opt-out, ineligible, untrusted, blocked, strict, read-only, explicit `--allow` of the Keychains directory, and a HOME without a login keychain. Passive kernel tests look up `com.apple.authd`, the security agent names, and `com.apple.securityd.xpc` from inside the sandbox (denied), and `com.apple.trustd` and `com.apple.SecurityServer` (reachable), and show that `AuthorizationCreate` fails there and that a file in the login keychain directory cannot be opened, with and without an `--allow` of it. No test stores to or reads from a keychain. |
| scode's own time before the command starts is at most 1 s on an idle machine, also in strict mode and with 200 grants. | `make launch-gate` on macOS and Linux. It prints the median and the slowest of five launches of each kind and fails when the median is above 1 s; one slow launch can be the machine's. |
| 200 launches at once all start, and none waits for another. | `make launch-gate PARALLEL_LAUNCHES=200`, on a Linux host only. Every command waits until all 200 have started, so a launch that waited for another to end would fail the gate. |
| The number of processes a launch starts is fixed. | `test/27_launch_cost.bats`: none for `--version` and `--help`, and the same number for 200 grants as for two. |
| The generated rules, messages, exit codes, and the engine's environment are those of the last release, or the change is in the changelog. | `make policy-compare`: every fixed case and 300 random ones, byte for byte against the launcher in `test/reference`. Run it on macOS too: only there does it cover letter case and the real temporary directory. |
| Empty retained environment values stay empty, not unset. | Runtime assertions with and without scrubbing and with explicit keep-env exemptions. |

The first rule governs scode's behavior. It does not prohibit a harness from
using its own Keychain item through `/usr/bin/security` when the login-store
grant is applied; in that case a harness or macOS can still display a dialog.
Without the applied grant, the third rule denies the authorization daemon and agents, so no authorization session can be made and the dialog for a missing default keychain cannot be requested, and it closes the login keychain files. securityd stays reachable; see the limits in [security](security.md#keychain-services-on-macos).
It does not cover a process that a child starts outside the sandbox; see
[keychain services](security.md#keychain-services-on-macos). Do not describe
offline fixture success as live authentication verification.
