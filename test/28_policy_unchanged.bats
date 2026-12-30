#!/usr/bin/env bats
load test_helper

# The macOS profile, the bubblewrap arguments, the messages, the exit code,
# and the environment and descriptors the engine receives are those of the
# reference release, byte for byte. `make policy-compare` runs every case and
# random ones; this runs a part of them. When a release changes the policy on
# purpose, replace test/reference with that release's launcher.
@test "policy: the generated rules are those of the reference release" {
  [[ -x /usr/bin/python3 ]] || skip "/usr/bin/python3 is required"
  mkdir "$TEST_PROJECT/work"
  # An odd stride alternates between the platforms.
  run /usr/bin/python3 -I "$BATS_TEST_DIRNAME/policy_compare.py" \
    "$BATS_TEST_DIRNAME"/reference/scode-*.gz "$SCODE_SOURCE" "$TEST_PROJECT/work" 29
  echo "$output"
  [ "$status" -eq 0 ]
}

@test "policy: the comparison notices a changed rule" {
  [[ -x /usr/bin/python3 ]] || skip "/usr/bin/python3 is required"
  mkdir "$TEST_PROJECT/work"
  sed 's|"\$HOME/\.gnupg"|"$HOME/.gnupg2"|' "$SCODE_SOURCE" > "$TEST_PROJECT/changed"
  run /usr/bin/python3 -I "$BATS_TEST_DIRNAME/policy_compare.py" \
    "$BATS_TEST_DIRNAME"/reference/scode-*.gz "$TEST_PROJECT/changed" "$TEST_PROJECT/work" 101
  [ "$status" -eq 1 ]
  [[ "$output" == *"DIFFERENT"*".gnupg2"* ]]
}
