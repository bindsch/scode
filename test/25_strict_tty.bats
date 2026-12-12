#!/usr/bin/env bats
load test_helper

# Strict mode on macOS is deny-default. Before 0.7.1 it had no rule for
# terminal control requests, so no full-screen program could start:
# `stty raw` under `scode --strict` failed with
# "stty: TIOCGETD: Operation not permitted".

# kcov traces Bash 3.2 through the script's own output: it replaces the
# launcher's stdout and stderr with pipes and forwards what is written there.
# Under coverage only stdin can be a terminal, so a case whose only terminal
# is stdout or stderr cannot be set up and is skipped. The launcher source is
# passed separately, because "$SCODE" is then the coverage wrapper.
require_terminal_on_output() {
  [[ -z "${SCODE_KCOV_BINARY:-}" ]] || skip "kcov replaces stdout and stderr of the traced launcher with pipes"
}

check_tty() {
  [[ "$(uname -s)" == Darwin ]] || skip "macOS Seatbelt terminal rule"
  case "$1" in stdout-only|log-stderr) require_terminal_on_output ;; esac
  require_runtime_sandbox
  run env SCODE_SOURCE="$SCODE_SOURCE" /usr/bin/python3 -I "$BATS_TEST_DIRNAME/strict_tty.py" "$SCODE" "$TEST_PROJECT" "$1"
  echo "$output"
  [ "$status" -eq 0 ]
}

@test "tty: termios, window size, and process-group requests work under default and strict" { check_tty raw; }
@test "tty: input injection (TIOCSTI) is refused under default and strict" { check_tty inject; }
@test "strict tty: the profile names the launch terminal and /dev/tty only" { check_tty profile; }

@test "strict tty: a terminal on stdout alone is detected" { check_tty stdout-only; }
@test "strict tty: a descriptor opened through /dev/tty resolves to the controlling terminal" { check_tty dev-tty; }

@test "strict tty: with --log, a terminal on scode's stderr alone is not granted" { check_tty log-stderr; }
@test "strict tty: without a name from ps, a /dev/tty descriptor is granted as /dev/tty" { check_tty no-ps; }

@test "strict tty: serial and callout terminal names are accepted, unsafe names refused" {
  # Load the launcher's function definitions only, as test 18 does.
  local definitions name
  definitions="$(awk '/^[a-zA-Z_][a-zA-Z0-9_]*\(\) \{/ { emit=1 } emit { print } /^}/ { emit=0 }' "$SCODE_SOURCE")"
  eval "$definitions"
  for name in /dev/ttys003 /dev/ttyp0 /dev/console /dev/tty.usbserial-A50285BI \
      /dev/cu.usbmodem14101 /dev/tty.Bluetooth-Incoming-Port /dev/cu.SLAB_USBtoUART; do
    strict_tty_name_ok "$name" || { echo "refused: $name"; false; }
  done
  for name in /dev/tty /dev/null /dev/cu. '/dev/tty.a b' '/dev/tty.a"b' '/dev/tty.a)b' \
      /dev/tty.a/b /dev/../etc/tty.x /dev/cu.a/../../etc/passwd /private/ttys1 \
      $'/dev/ttys1\n/dev/null' ''; do
    if strict_tty_name_ok "$name"; then echo "accepted: $name"; false; fi
  done
}

@test "strict tty: the access probe reads descriptors 0, 1 and 2 themselves" {
  [[ "$(uname -s)" == Darwin ]] || skip "macOS /dev/fd duplicates the descriptor"
  local definitions fd file="$TEST_PROJECT/probe-target" out="$TEST_PROJECT/probe-result"
  definitions="$(awk '/^[a-zA-Z_][a-zA-Z0-9_]*\(\) \{/ { emit=1 } emit { print } /^}/ { emit=0 }' "$SCODE_SOURCE")"
  eval "$definitions"
  : > "$file"
  for fd in 0 1 2; do
    ( eval "exec $fd<\"\$file\""; strict_tty_fd_mode "$fd"; echo "$_tty_read $_tty_write" > "$out" )
    [[ "$(cat "$out")" == "1 0" ]] || { echo "fd $fd read-only: $(cat "$out")"; false; }
    ( eval "exec $fd>>\"\$file\""; strict_tty_fd_mode "$fd"; echo "$_tty_read $_tty_write" > "$out" )
    [[ "$(cat "$out")" == "0 1" ]] || { echo "fd $fd write-only: $(cat "$out")"; false; }
    ( eval "exec $fd<>\"\$file\""; strict_tty_fd_mode "$fd"; echo "$_tty_read $_tty_write" > "$out" )
    [[ "$(cat "$out")" == "1 1" ]] || { echo "fd $fd read-write: $(cat "$out")"; false; }
  done
}

@test "strict tty: the pty reader ends at end of file once the child has exited" {
  [[ "$(uname -s)" == Darwin ]] || skip "macOS pty end-of-file behavior"
  run /usr/bin/python3 -I "$BATS_TEST_DIRNAME/strict_tty.py" unused unused end-of-file
  echo "$output"
  [ "$status" -eq 0 ]
}

@test "strict tty: no terminal, no terminal rule, and input injection still denied by name" {
  # bats gives the command pipes, not a terminal.
  run env _SCODE_PLATFORM=darwin "$SCODE" --dry-run --strict -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  [[ "$output" == *"(deny default)"* ]]
  [[ "$output" != *"file-ioctl"* ]]
  [[ "$output" == *"(deny hid-control)"* ]]
  [[ "$output" != *"(allow hid-control"* ]]
}

@test "tty: no profile ever allows hid-control" {
  local flags
  for flags in '' '--strict' '--trust untrusted' '--login-store'; do
    # shellcheck disable=SC2086 # the flag list is split on purpose
    run env _SCODE_PLATFORM=darwin "$SCODE" --dry-run $flags -C "$TEST_PROJECT" -- true
    [ "$status" -eq 0 ]
    [[ "$output" != *"(allow hid-control"* ]]
  done
}

@test "tty: default mode denies input injection and adds no terminal rule" {
  run env _SCODE_PLATFORM=darwin "$SCODE" --dry-run -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  [[ "$output" == *"(allow default)"*"(deny hid-control)"* ]]
  [[ "$output" != *"file-ioctl"* ]]
  [[ "$output" != *"(allow hid-control"* ]]
}
