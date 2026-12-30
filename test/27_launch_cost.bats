#!/usr/bin/env bats
load test_helper

# The number of processes a launch starts is part of the product: on a machine
# that is slow to start one, each costs seconds. Change a number here only with
# the reason in the changelog.

setup_cost() {
  mkdir -p "$TEST_PROJECT/home/project" "$TEST_PROJECT/home/.claude" "$TEST_PROJECT/home/bin" "$TEST_PROJECT/grants"
  COST_ROOT="$(cd "$TEST_PROJECT" && pwd -P)"
  # A spelling without "..", which would cost a realpath.
  SCODE_SOURCE="$(cd "${SCODE_SOURCE%/*}" && pwd -P)/scode"
  export HOME="$COST_ROOT/home"
  export SCODE_CONFIG="$COST_ROOT/empty.yaml"
  : > "$SCODE_CONFIG"
  unset SSH_AUTH_SOCK XDG_RUNTIME_DIR
  # The counts are for the user's own temporary directory; inside another
  # sandbox TMPDIR is a different one, which costs one process less.
  [[ "$(uname -s)" != Darwin ]] || TMPDIR="$(getconf DARWIN_USER_TEMP_DIR)" && export TMPDIR
  # The privilege tools of the host are links or not; a dry run has none here.
  export _SCODE_PRIVILEGE_ROOT="$COST_ROOT/none"
  cp /usr/bin/true "$HOME/bin/claude"
}

many_grants() {
  local i
  GRANTS=()
  for ((i=1; i<=$1; i++)); do
    [[ -d "$COST_ROOT/grants/g$i" ]] || mkdir "$COST_ROOT/grants/g$i"
    GRANTS+=("$2" "$COST_ROOT/grants/g$i")
  done
}

# Processes started by the launcher's shell, from a trace of it: each subshell
# prints N the first time it runs a command, and an external command that does
# not replace a subshell is a process of its own.
traced_processes() {
  local trace="$TEST_PROJECT/trace.txt" functions word times count
  PS4='+@${BASH_SUBSHELL}${_seen[BASH_SUBSHELL]-N}${_seen[BASH_SUBSHELL]=}@ ' \
    /bin/bash -px "$SCODE_SOURCE" "$@" > "$TEST_PROJECT/out.txt" 2> "$trace.raw" || return 1
  # The processes of a pipeline write at the same time, and a long line is
  # written in parts: a marker can stand in the middle of another line.
  awk '{ gsub(/\++@[0-9]+N?@ /, "\n&") } 1' "$trace.raw" > "$trace"
  functions=" $(sed -n 's/^\([a-zA-Z_][a-zA-Z0-9_]*\)() {.*/\1/p' "$SCODE_SOURCE" | tr '\n' ' ')"
  count="$(grep -cE '^\++@[1-9][0-9]*N@ ' "$trace" || true)"
  grep -aE '^\++@[1-9][0-9]*N@ ' "$trace" >> "$TEST_PROJECT/external.txt" || true
  while read -r times word; do
    case "$functions" in *" $word "*) continue ;; esac
    [[ "$(type -t -- "$word")" != file ]] || { count=$((count + times)); echo "$times $word" >> "$TEST_PROJECT/external.txt"; }
  done < <(sed -nE 's/^\++@[0-9]+N?@ ([A-Za-z0-9_.\/-]+)( .*)?$/\1/p' "$trace" | sort | uniq -c)
  echo "$count"
}

# All processes of a launch, the sandbox engine and the command included: in a
# new process namespace the kernel numbers them one after the other.
require_process_namespace() {
  require_linux_bwrap
  counted_processes /bin/true >/dev/null 2>&1 || skip "no nested process namespace in this environment"
}
counted_processes() {
  bwrap --dev-bind / / --proc /proc --unshare-user --unshare-pid -- /bin/bash -c '
    "$@" >/dev/null 2>&1 || exit 1
    /bin/bash -c "echo \$((\$\$ - 4))"
    exit
  ' _ "$@"
}

@test "launch cost: --version and --help need no setup and no process" {
  setup_cost
  local option
  for option in -V --version -h --help; do
    [ "$(traced_processes "$option")" -eq 0 ]
    # Nothing of the setup ran, so an unusable HOME does not matter.
    [ "$(grep -c SCODE_CALLER_PATH "$TEST_PROJECT/trace.txt")" -eq 0 ]
    run env HOME=/nonexistent "$SCODE" "$option"
    [ "$status" -eq 0 ]
    [[ "$output" == "scode "[0-9]* ]]
  done
  # After another option they still work, and an error before them still wins.
  run "$SCODE" --strict --version
  [ "$status" -eq 0 ]
  run "$SCODE" --bogus --version
  [ "$status" -eq 1 ]
}

@test "launch cost: the policy is built with at most three processes" {
  setup_cost
  local platform mode count strict
  for platform in darwin linux; do
    for mode in "" --strict; do
      count="$(_SCODE_PLATFORM="$platform" traced_processes --dry-run $mode -C "$HOME/project" -- "$HOME/bin/claude")"
      echo "$platform $mode: $count"
      cat "$TEST_PROJECT/external.txt" 2>/dev/null || true
      # A macOS host asks realpath once, for the letter case of the names
      # given, and its own policy asks stat once about TMPDIR. Strict mode asks
      # realpath again for the state directory of the harness.
      strict="${mode:+1}"
      case "$(uname -s) $platform" in
        Darwin\ darwin) [ "$count" -eq $((2 + ${strict:-0})) ] ;;
        Darwin\ linux) ;; # no such launch exists
        *) [ "$count" -eq 0 ] ;;
      esac
    done
  done
}

@test "launch cost: 200 grants start no more processes than two" {
  setup_cost
  local platform mode flag two many
  for platform in darwin linux; do
    for mode in "" --strict; do
      for flag in --allow --allow-ro; do
        many_grants 2 "$flag"
        two="$(_SCODE_PLATFORM="$platform" traced_processes --dry-run $mode -C "$HOME/project" "${GRANTS[@]}" -- "$HOME/bin/claude")"
        many_grants 200 "$flag"
        many="$(_SCODE_PLATFORM="$platform" traced_processes --dry-run $mode -C "$HOME/project" "${GRANTS[@]}" -- "$HOME/bin/claude")"
        echo "$platform $mode $flag: $two, $many"
        [ -n "$two" ]
        [ "$many" -eq "$two" ]
        [ "$many" -le 6 ]
      done
    done
  done
}

@test "launch cost: a macOS launch starts a fixed number of processes" {
  setup_cost
  unset _SCODE_PRIVILEGE_ROOT
  require_runtime_sandbox
  local count
  # realpath, stat of the temporary directory, mktemp of the private one, the
  # command, and rm.
  [ "$(traced_processes -C "$HOME/project" -- "$HOME/bin/claude")" -eq 5 ]
  # strict: also realpath of the harness state, mktemp, and, after the command,
  # the teardown helper, rm, and rmdir. The proof beside the command is one
  # more; its output is closed, so the trace does not show it.
  count="$(traced_processes --strict -C "$HOME/project" -- "$HOME/bin/claude")"
  echo "strict: $count"; cat "$TEST_PROJECT/external.txt"
  [ "$count" -eq 10 ]
}

@test "launch cost: a Linux launch starts a fixed number of processes" {
  setup_cost
  require_process_namespace
  unset _SCODE_PRIVILEGE_ROOT
  local mode count links=0 tool engine
  # What bubblewrap itself starts, the command included.
  engine="$(counted_processes /usr/bin/bwrap --ro-bind / / --dev /dev --proc /proc --new-session --die-with-parent \
    --unshare-user --unshare-ipc --unshare-pid -- /bin/true)"
  # One realpath for all privilege tools of this host that are links.
  for tool in $(sed -n '/^LINUX_PRIVILEGE_TOOLS=(/,/^)/p' "$SCODE_SOURCE" | grep '^  /'); do
    [[ ! -L "$tool" || ! -e "$tool" ]] || links=1
  done
  many_grants 200 --allow-ro
  for mode in "" --strict; do
    # mktemp, the launch (which becomes bubblewrap), and rm.
    count="$(counted_processes "$SCODE_SOURCE" $mode -C "$HOME/project" -- "$HOME/bin/claude")"
    echo "$mode: $count, engine $engine, links $links"
    [ "$count" -eq $((3 + engine + links)) ]
    # Several read-only grants are sorted: three more.
    count="$(counted_processes "$SCODE_SOURCE" $mode -C "$HOME/project" "${GRANTS[@]}" -- "$HOME/bin/claude")"
    echo "$mode, 200 grants: $count"
    [ "$count" -eq $((6 + engine + links)) ]
  done
}
