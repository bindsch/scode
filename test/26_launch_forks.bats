#!/usr/bin/env bats
load test_helper

# A launch with the grants and blocks a harness wrapper passes used to start
# about 1,600 subshells, most of them in the path tests that compare each
# pair of policy entries. On a machine that is slow to fork that made one
# launch take minutes. The bound below fails if a per-pair fork comes back;
# 27_launch_cost.bats fixes the exact numbers.
@test "launch: policy construction starts a bounded number of subshells" {
  mkdir -p "$TEST_PROJECT/home/project" "$TEST_PROJECT/home/.tool" "$TEST_PROJECT/home/store"
  export HOME="$TEST_PROJECT/home"
  export SCODE_CONFIG="$TEST_PROJECT/empty.yaml"
  : > "$SCODE_CONFIG"
  local trace="$TEST_PROJECT/trace.txt"
  # The trace is of the launcher's own source: under kcov "$SCODE" is a
  # wrapper, and a trace of it would count nothing.
  # The macOS policy is built on every platform: --allow-staged exists
  # only there, and it is the policy with the per-pair comparisons.
  _SCODE_PLATFORM=darwin PS4='+ ' bash -x "$SCODE_SOURCE" --dry-run --no-credential-sync -C "$HOME/project" \
    --trust standard --ro \
    --block "$HOME/.tool" --block "$HOME/.tool.json" \
    --allow "$HOME/store" --allow "$HOME/.tool/refresh.lock" \
    --allow-staged "$HOME/.tool/refresh.lock.owner" \
    --allow-staged "$HOME/.tool/credentials.json" \
    -- /usr/bin/true > "$TEST_PROJECT/policy.txt" 2> "$trace"
  # The count means something only if the launch got through policy
  # construction: it printed a policy, and the trace shows the per-pair
  # comparison of a staged grant with a block.
  grep -q '(allow file-read\* file-write\*' "$TEST_PROJECT/policy.txt"
  grep -q 'staged_grant_overlaps_block' "$trace"
  local entries
  entries="$(awk '{ d = length($1); if ($1 ~ /^\++$/) { if (d > prev && prev > 0) n++; prev = d } } END { print n + 0 }' "$trace")"
  echo "subshell entries: $entries"
  [ "$entries" -lt 10 ]
}

@test "launch: path tests and lower-casing give the expected forms" {
  local helpers="$TEST_PROJECT/helpers.bash"
  sed -n '/^NORMALIZED_MATCH_PATH=""/,/^paths_overlap_hierarchy() {/p' "$SCODE_SOURCE" | sed '$d' > "$helpers"
  [ -s "$helpers" ]
  # shellcheck disable=SC1090
  source "$helpers"
  local p
  for p in "|" "/|/" "//|/" "/a|/a" "/a/|/a" "//a//b/|/a//b" "/a/b///|/a/b" "a/|a" "/A b/C|/A b/C"; do
    normalize_match_path_var "${p%%|*}"
    [ "$NORMALIZED_MATCH_PATH" = "${p#*|}" ]
  done
  for p in "" /Users/Kane/.Tool "/ÄB/cD" ABCDEFGHIJKLMNOPQRSTUVWXYZ "a.b-C_d"; do
    ascii_lower_var "$p"
    [ "$ASCII_LOWERED" = "$(printf '%s' "$p" | LC_ALL=C tr '[:upper:]' '[:lower:]')" ]
  done
  # In a multibyte locale that is not UTF-8, an ASCII letter after a lead
  # byte is still lowered, as tr lowers it.
  local gb
  gb="$(locale -a 2>/dev/null | grep -i -m1 'gb18030' || true)"
  if [[ -n "$gb" ]]; then
    p=$'/\xe4\xb8\xadA/x'
    LC_ALL="$gb" ascii_lower_var "$p"
    [ "$ASCII_LOWERED" = "$(printf '%s' "$p" | LC_ALL=C tr '[:upper:]' '[:lower:]')" ]
  fi
  # A negated command never fails a bats test by itself, so each negative
  # case is written as a test of the status.
  is_same_or_descendant_path /a/b/ /a
  is_same_or_descendant_path /a /a/
  if is_same_or_descendant_path /ab /a; then false; fi
  if is_same_or_descendant_path /a /a/b; then false; fi
  is_descendant_path /a/b /a
  if is_descendant_path /a /a; then false; fi
  if is_descendant_path /ab /a; then false; fi
  if is_descendant_path "" /a; then false; fi
}
