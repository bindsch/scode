#!/usr/bin/env bats
load test_helper

# `make coverage` runs scode with a shell trace. kcov prints each trace line
# that it cannot place as output of scode, and tests then read it there. A
# [[ ]] test of a text with several lines makes such lines; use case, or
# ${name:+1} for an empty text. So does $'\n' in an array assignment.
#
# The trace needs a descriptor of its own, which the Bash 3.2 of macOS does not
# have; an installed newer Bash is used there.
bash_with_trace_descriptor() {
  local candidate
  for candidate in /bin/bash /opt/homebrew/bin/bash /usr/local/bin/bash; do
    [[ -x "$candidate" ]] || continue
    # shellcheck disable=SC2016  # expanded by the candidate
    if "$candidate" -c '(( BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1] >= 401 ))'; then
      TRACE_BASH="$candidate"
      return 0
    fi
  done
  return 1
}

trace_launch() {
  local platform="$1"
  shift
  _SCODE_PLATFORM="$platform" BASH_ENV="$TEST_PROJECT/trace-env.sh" BASH_XTRACEFD=19 \
    "$TRACE_BASH" "$SCODE_SOURCE" --dry-run -C "$TEST_PROJECT/project" "$@" -- true \
    > "$TEST_PROJECT/out.txt" 2>&1 19> "$TEST_PROJECT/trace.txt" || { cat "$TEST_PROJECT/out.txt"; return 1; }
  /usr/bin/python3 -I "$BATS_TEST_DIRNAME/trace_lines.py" "$TEST_PROJECT/trace.txt"
}

@test "trace: a launch leaves no line that the coverage tool takes for output" {
  [[ -z "${SCODE_KCOV_BINARY:-}" ]] || skip "kcov sets its own trace"
  bash_with_trace_descriptor || skip "no Bash here has a trace descriptor"
  local platform
  export HOME="$TEST_PROJECT/home" SCODE_CONFIG="$TEST_PROJECT/empty.yaml"
  mkdir -p "$TEST_PROJECT/project" "$HOME/.ssh" "$HOME/.aws" "$HOME/Documents/open"
  : > "$SCODE_CONFIG"
  # shellcheck disable=SC2016  # expanded by the traced shell
  printf '%s\n' 'PS4='\''kcov@${BASH_SOURCE}@${LINENO}@'\' 'set -x' > "$TEST_PROJECT/trace-env.sh"
  for platform in darwin linux; do
    trace_launch "$platform"
    trace_launch "$platform" --strict --allow "$HOME/.ssh" --ro
    trace_launch "$platform" --block "$HOME/Documents" --allow "$HOME/Documents/open" --allow "$HOME/.aws"
    trace_launch "$platform" --no-net --scrub-env --allow-ro "$HOME/Documents/open"
    printf '%s\n' 'blocked:' "  - $HOME/Documents" 'net: off' > "$TEST_PROJECT/project/.scode.yaml"
    trace_launch "$platform"
    rm "$TEST_PROJECT/project/.scode.yaml"
  done
}

@test "trace: the reader finds a line that is not in quotes" {
  printf '%s\n' "kcov@scode@1@x='one" 'two' "three'" 'kcov@scode@2@[[ one' 'two == x ]]' > "$TEST_PROJECT/trace.txt"
  run /usr/bin/python3 -I "$BATS_TEST_DIRNAME/trace_lines.py" "$TEST_PROJECT/trace.txt"
  [ "$status" -eq 1 ]
  [ "$output" = "scode@2: two == x ]]" ]
}
