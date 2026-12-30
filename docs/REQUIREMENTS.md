# Requirements

These are the design requirements of scode. They are binding. A change that breaks one is wrong, whatever else it
fixes, and a release that breaks one does not ship. codemux, scode, and usagemux share them.

## Rules for every change

1. **Other work depends on this.** codemux, scode, and usagemux are used all day by other projects. A release never
   breaks an existing command, option, output format, exit code, or settings file without a major version and a
   warning in the release before it. A setting that is no longer needed is accepted and ignored with one line.
2. **Starts take seconds.** Time before the agent process starts is part of the product. A change that makes it
   slower does not ship.
3. **No delays and no scheduling.** There is no queue, no cap on parallel runs by default, and no waiting for
   another run, for quota, or for a usage query.
4. **Hundreds of runs in parallel.** No shared lock, file, or process scan may make one run wait for the others.
   The number of runs is limited by the machine's memory and by the providers, never by these tools.
5. **Checks must earn their time.** A check before a launch exists only if security or correctness needs it. A check
   that only informs runs beside the launch or not at all. A slow answer is never treated as a failure.
6. **Same behavior everywhere.** Every feature works on every supported harness, with and without the sandbox, with
   every supported model. The only accepted gap is one that is truly impossible, and it is documented.
7. **Models stay current.** Default models are chosen by codemux, kept up to date, and can be changed or held by
   the user.
8. **Logins are safe.** A run never logs the user out, never shows an operating system prompt, and never needs a
   sign-in unless the login is really gone.
9. **Simple.** Users can change what matters. A new setting, layer, or special case needs a user who needs it. Remove
   code before adding code. Replace a wrong design; do not patch around it.
10. **Weak machines count.** Everything above also holds on a 4-core laptop under load and on a shared host with
    several users.
11. **Failures explain themselves.** An error names the real cause and what to do. A warning appears only when the
    user should act on it.

## What the release gate proves

| Requirement | Limit |
| --- | --- |
| scode's own time before the command starts | at most 1 s on an idle machine |
| The same with 200 launches at once | every command starts; none waits for another |
| Processes scode starts before the command | a fixed count, pinned by a test |
| Options, exit codes, and sandbox rules that callers use | unchanged from the last release, or listed as breaking in a major version |
