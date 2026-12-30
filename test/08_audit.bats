#!/usr/bin/env bats
# Audit subcommand and logging

load test_helper

stop_watch_process() {
  local pid="$1"
  # Kill children first to avoid lingering `tail -f` processes.
  if command -v pgrep >/dev/null 2>&1; then
    local child_pids
    child_pids="$(pgrep -P "$pid" 2>/dev/null || true)"
    for cpid in $child_pids; do
      local grandchild_pids
      grandchild_pids="$(pgrep -P "$cpid" 2>/dev/null || true)"
      for gpid in $grandchild_pids; do
        kill "$gpid" 2>/dev/null || true
      done
      kill "$cpid" 2>/dev/null || true
    done
  fi
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
}

# ---------- Log file ----------

@test "--log creates log file with session header" {
  require_any_runtime_sandbox
  local log_file="$TEST_PROJECT/test-session.log"
  run "$SCODE" --log "$log_file" -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  [ -f "$log_file" ]
  grep -q "scode session" "$log_file"
  grep -q "command: true" "$log_file"
  # realpath may resolve /var -> /private/var on macOS
  local real_project
  real_project="$(realpath "$TEST_PROJECT")"
  grep -q "cwd: ${real_project}" "$log_file"
}

@test "--log includes sandbox profile" {
  require_runtime_sandbox
  local log_file="$TEST_PROJECT/test-profile.log"
  run "$SCODE" --log "$log_file" -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  [ -f "$log_file" ]
  grep -q "profile:" "$log_file"
}

@test "--log creates missing parent directories" {
  require_any_runtime_sandbox
  local log_file="$TEST_PROJECT/nested/logs/session.log"
  run "$SCODE" --log "$log_file" -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  [ -f "$log_file" ]
}

# ---------- Runtime log hardening ----------

@test "runtime: PATH cannot substitute the sandbox engine" {
  require_any_runtime_sandbox
  local fake_bin="$TEST_PROJECT/fake-bin"
  local log_file="$TEST_PROJECT/fixed-engine.log"

  mkdir -p "$fake_bin"
  printf '#!/bin/bash\nexit 99\n' > "$fake_bin/sandbox-exec"
  printf '#!/bin/bash\nexit 99\n' > "$fake_bin/bwrap"
  chmod +x "$fake_bin/sandbox-exec" "$fake_bin/bwrap"

  PATH="$fake_bin:$PATH" run "$SCODE" --log "$log_file" -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  [ -f "$log_file" ]
  grep -q "scode session" "$log_file"
  grep -q "command: true" "$log_file"
}

@test "runtime: --log creates missing parent directories" {
  require_any_runtime_sandbox
  local log_file="$TEST_PROJECT/nested/runtime/logs/session.log"

  run "$SCODE" --log "$log_file" -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  [ -f "$log_file" ]
}

@test "runtime: --log replaces symlinks safely and uses mode 0600" {
  require_any_runtime_sandbox
  local log_file="$TEST_PROJECT/session.log"
  local target_file="$TEST_PROJECT/symlink-target"

  printf 'do-not-overwrite\n' > "$target_file"
  ln -s "$target_file" "$log_file"

  run "$SCODE" --log "$log_file" -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  [ ! -L "$log_file" ]
  [ "$(cat "$target_file")" = "do-not-overwrite" ]
  local mode
  mode="$(stat -c '%a' "$log_file" 2>/dev/null || stat -f '%Lp' "$log_file")"
  [ "$mode" = "600" ]
}

@test "runtime: --log rejects an existing directory destination" {
  require_any_runtime_sandbox
  local log_dir="$TEST_PROJECT/directory.log"
  mkdir -p "$log_dir"

  run "$SCODE" --log "$log_dir" -C "$TEST_PROJECT" -- true
  [ "$status" -ne 0 ]
  [[ "$output" == *"log path is a directory"* ]]
  [ -d "$log_dir" ]
  [ -z "$(find "$log_dir" -mindepth 1 -maxdepth 1 -print -quit)" ]
}

@test "runtime: legacy log header escapes command control characters" {
  require_any_runtime_sandbox
  local log_file="$TEST_PROJECT/control-header.log"

  run "$SCODE" --log "$log_file" -C "$TEST_PROJECT" -- true $'arg\n# blocked: cli /attacker'
  [ "$status" -eq 0 ]
  run grep -q '^# blocked: cli /attacker$' "$log_file"
  [ "$status" -eq 1 ]
  grep -q '^# command: true arg\\n# blocked: cli /attacker$' "$log_file"
}

# ---------- --log tilde expansion ----------

@test "--log expands tilde in path" {
  local fake_home="$TEST_PROJECT/log-home"
  mkdir -p "$fake_home"
  # --log ~/test.log should expand ~ to fake_home
  HOME="$fake_home" run "$SCODE" --dry-run --log "~/test.log" -C "$TEST_PROJECT" -- true
  # Dry-run doesn't write logs, but the path should resolve without error
  [ "$status" -eq 0 ]
}

# ---------- Log header includes allowed paths ----------

@test "runtime: --log records allowed metadata entries on macOS" {
  require_runtime_sandbox
  local allow_dir="$TEST_PROJECT/log-header-allow"
  mkdir -p "$allow_dir"
  local log_file="$TEST_PROJECT/log-with-allowed-darwin.log"
  run "$SCODE" --allow "$allow_dir" --log "$log_file" -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  # The log file should record the allowed path in its metadata
  local real_allow
  real_allow="$(cd "$allow_dir" && pwd -P)"
  grep -q "# allowed:.*${real_allow}" "$log_file" || grep -q "\"allowed\".*${real_allow}" "$log_file"
}

@test "runtime: --log records allowed metadata entries" {
  require_any_runtime_sandbox
  local allow_dir="$TEST_PROJECT/allowed-runtime"
  local log_file="$TEST_PROJECT/log-with-allowed.log"

  mkdir -p "$allow_dir"

  run "$SCODE" --log "$log_file" --allow "$allow_dir" -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  [ -f "$log_file" ]
  local real_allow
  real_allow="$(realpath "$allow_dir")"
  run grep "^# allowed: ${real_allow}$" "$log_file"
  [ "$status" -eq 0 ]
}

# ---------- P3: logging stderr capture ----------

@test "--log captures stderr from sandboxed command" {
  require_any_runtime_sandbox
  local log_file="$TEST_PROJECT/stderr-test.log"
  # Run a command that writes to stderr
  run "$SCODE" --log "$log_file" -C "$TEST_PROJECT" -- bash -c 'echo "scode-stderr-marker" >&2'
  [ "$status" -eq 0 ]
  [ -f "$log_file" ]
  # The stderr output should be captured in the log file
  grep -q "scode-stderr-marker" "$log_file"
}

@test "runtime: logged command forwards TERM and returns 143" {
  [[ -z "${SCODE_COVERAGE_TARGET:-}" ]] || skip "kcov owns the traced process and intercepts signals"
  require_any_runtime_sandbox
  local log_file="$TEST_PROJECT/term-forwarding.log"
  local command_pid=""

  "$SCODE" --log "$log_file" -C "$TEST_PROJECT" -- /bin/sleep 30 &
  command_pid=$!

  local attempts=0
  while [[ ! -f "$log_file" && "$attempts" -lt 50 ]]; do
    sleep 0.1
    attempts=$((attempts + 1))
  done

  kill -TERM "$command_pid"
  local command_status=0
  if wait "$command_pid"; then
    command_status=0
  else
    command_status=$?
  fi

  [ "$command_status" -eq 143 ]
  [ -f "$log_file" ]
}

@test "launch: no command substitution that Bash parses while a stop can arrive" {
  # A stop in that parse ended scode with 2 instead of 143, about once in 100
  # (CI, 2026-12-30). Too rare for a test of the signal itself.
  run grep -nE '="?\$\((exec |mktemp |umask 077; mktemp|od -An|stat_fields |ps -o stat|legacy_log_escape )' "$SCODE_SOURCE"
  echo "$output"
  [ "$status" -eq 1 ]
}

@test "launch: a trace on its own descriptor does not reach the command's stderr" {
  require_any_runtime_sandbox
  /bin/bash -c '((BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] > 0)))' || skip "Bash 4.1 sends a trace to its own descriptor"
  local text=$'first\nTRACED-TEXT'
  BASH_XTRACEFD=9 run /bin/bash -xp "$SCODE_SOURCE" -C "$TEST_PROJECT" -- /usr/bin/true "$text" 9>"$TEST_PROJECT/trace"
  [ "$status" -eq 0 ]
  [[ "$output" != *"TRACED-TEXT"* ]]
}

@test "runtime: TERM before the launch leaves no log writer behind" {
  [[ -z "${SCODE_COVERAGE_TARGET:-}" ]] || skip "kcov owns the traced process and intercepts signals"
  require_any_runtime_sandbox
  # The log writer waits in its FIFO open until the run opens the other
  # end. A TERM landing between the two used to leave it waiting forever.
  # The log file appears shortly before the writer is forked, so a TERM
  # sent soon after it shows often lands in that window. The check is
  # statistical: before the fix it failed in about half the runs.
  local round=0 log_file="" command_pid="" attempts=0 left=""
  while (( round < 12 )); do
    log_file="$TEST_PROJECT/writer-leak-$round.log"
    "$SCODE" --log "$log_file" -C "$TEST_PROJECT" -- /bin/sleep 30 &
    command_pid=$!
    attempts=0
    while [[ ! -f "$log_file" && "$attempts" -lt 500 ]]; do
      sleep 0.01
      attempts=$((attempts + 1))
    done
    # Spread the signal over the next few tens of milliseconds: the log
    # file is installed a little before the writer is forked.
    sleep "0.0$(( (round % 6) * 1 ))"
    kill -TERM "$command_pid"
    wait "$command_pid" || true
    round=$((round + 1))
  done
  attempts=0
  while (( attempts < 50 )); do
    left="$(pgrep -f -- "--log $TEST_PROJECT/writer-leak-" || true)"
    [[ -n "$left" ]] || break
    sleep 0.1
    attempts=$((attempts + 1))
  done
  if [[ -n "$left" ]]; then
    # shellcheck disable=SC2086
    kill -KILL $left 2>/dev/null || true
    echo "left behind: $left"
    false
  fi
}

# ---------- Audit subcommand ----------

@test "audit parses macOS deny patterns" {
  local log_file="$TEST_PROJECT/audit-macos.log"
  cat > "$log_file" <<EOF
deny(file-read-data) $HOME/Documents/secret.txt
deny(file-write-create) $HOME/.aws/credentials
EOF
  run "$SCODE" audit "$log_file"
  [ "$status" -eq 0 ]
  [[ "$output" == *"2 unique denied path(s)"* ]]
  [[ "$output" == *"$HOME/Documents"* ]]
  [[ "$output" == *"$HOME/.aws"* ]]
}

@test "audit parses generic Permission denied patterns" {
  local log_file="$TEST_PROJECT/audit-generic.log"
  cat > "$log_file" <<EOF
$HOME/.gnupg/pubring.kbx: Permission denied
$HOME/Desktop/file.txt: Operation not permitted
EOF
  run "$SCODE" audit "$log_file"
  [ "$status" -eq 0 ]
  [[ "$output" == *"2 unique denied path(s)"* ]]
  [[ "$output" == *"$HOME/.gnupg"* ]]
  [[ "$output" == *"$HOME/Desktop"* ]]
}

@test "audit parses tool-prefixed denials and resolves relative paths via log cwd" {
  local log_file="$TEST_PROJECT/audit-prefixed.log"
  cat > "$log_file" <<EOF
# scode session: 2026-02-16T10:00:00-0800
# cwd: $TEST_PROJECT
#---
cat: /tmp/scode-prefixed-secret.txt: Permission denied
cat: ./relative-secret.txt: Permission denied
EOF
  run "$SCODE" audit "$log_file"
  [ "$status" -eq 0 ]
  [[ "$output" == *"2 unique denied path(s)"* ]]
  [[ "$output" == *"/tmp/scode-prefixed-secret.txt"* ]]
  [[ "$output" == *"$TEST_PROJECT/relative-secret.txt"* ]]
}

@test "audit parses Permission denied path containing colon" {
  local log_file="$TEST_PROJECT/audit-colon-perm.log"
  cat > "$log_file" <<'EOF'
cat: /tmp/my:file.txt: Permission denied
EOF
  run "$SCODE" audit "$log_file"
  [ "$status" -eq 0 ]
  [[ "$output" == *"1 unique denied path(s)"* ]]
  [[ "$output" == *"/tmp/my:file.txt"* ]]
}

@test "audit parses Operation not permitted path containing colon" {
  local log_file="$TEST_PROJECT/audit-colon-op.log"
  cat > "$log_file" <<'EOF'
tool: /opt/data:cache/db.sqlite: Operation not permitted
EOF
  run "$SCODE" audit "$log_file"
  [ "$status" -eq 0 ]
  [[ "$output" == *"1 unique denied path(s)"* ]]
  [[ "$output" == *"/opt/data:cache/db.sqlite"* ]]
}

@test "audit strips trailing slash from allowed metadata" {
  local log_file="$TEST_PROJECT/audit-trailing-slash.log"
  cat > "$log_file" <<'EOF'
# scode session: 2026-02-15T10:00:00-0800
# blocked: platform /tmp/scode-slash-parent
# allowed: /tmp/scode-slash-parent/child/
#---
deny(file-read-data) /tmp/scode-slash-parent/child/denied.txt
EOF
  run "$SCODE" audit "$log_file"
  [ "$status" -eq 0 ]
  # The denied path is under the allowed subtree (after trailing-slash strip),
  # so it should NOT suggest the blocked parent as --allow.
  local parent_suggestion_count
  parent_suggestion_count="$(echo "$output" | grep -c '^  --allow /tmp/scode-slash-parent$' || true)"
  [ "$parent_suggestion_count" -eq 0 ]
}

@test "audit parses Node.js EACCES patterns" {
  local log_file="$TEST_PROJECT/audit-node.log"
  cat > "$log_file" <<EOF
Error: EACCES: permission denied, open '$HOME/.npmrc'
EOF
  run "$SCODE" audit "$log_file"
  [ "$status" -eq 0 ]
  [[ "$output" == *"1 unique denied path(s)"* ]]
  [[ "$output" == *"$HOME/.npmrc"* ]]
}

@test "audit parses Python OSError patterns" {
  local log_file="$TEST_PROJECT/audit-python.log"
  cat > "$log_file" <<EOF
PermissionError: [Errno 13] Permission denied: '$HOME/.config/gcloud/credentials.db'
EOF
  run "$SCODE" audit "$log_file"
  [ "$status" -eq 0 ]
  [[ "$output" == *"1 unique denied path(s)"* ]]
  [[ "$output" == *"$HOME/.config/gcloud"* ]]
}

@test "audit suggests correct --allow flags" {
  local log_file="$TEST_PROJECT/audit-suggest.log"
  cat > "$log_file" <<EOF
deny(file-read-data) $HOME/Documents/a.txt
deny(file-read-data) $HOME/Documents/b.txt
deny(file-write-create) $HOME/.aws/config
EOF
  run "$SCODE" audit "$log_file"
  [ "$status" -eq 0 ]
  [[ "$output" == *"--allow $HOME/Documents"* ]]
  [[ "$output" == *"--allow $HOME/.aws"* ]]
}

@test "audit deduplicates paths" {
  local log_file="$TEST_PROJECT/audit-dedup.log"
  cat > "$log_file" <<EOF
deny(file-read-data) $HOME/Documents/secret.txt
deny(file-read-metadata) $HOME/Documents/secret.txt
$HOME/Documents/secret.txt: Permission denied
EOF
  run "$SCODE" audit "$log_file"
  [ "$status" -eq 0 ]
  [[ "$output" == *"1 unique denied path(s)"* ]]
}

@test "audit deduplicates --allow suggestions for interleaved parents" {
  local log_file="$TEST_PROJECT/audit-interleaved.log"
  cat > "$log_file" <<EOF
deny(file-read-data) $HOME/Documents/a.txt
deny(file-read-data) $HOME/.aws/creds
deny(file-read-data) $HOME/Documents/b.txt
EOF
  run "$SCODE" audit "$log_file"
  [ "$status" -eq 0 ]
  # Count occurrences of --allow $HOME/Documents — should appear exactly once
  local count
  count=$(echo "$output" | grep -c "\\--allow $HOME/Documents" || true)
  [ "$count" -eq 1 ]
}

@test "audit shows caveat for uncategorized paths" {
  local log_file="$TEST_PROJECT/audit-caveat.log"
  cat > "$log_file" <<EOF
deny(file-read-data) /opt/custom/secret
EOF
  run "$SCODE" audit "$log_file"
  [ "$status" -eq 0 ]
  [[ "$output" == *"audit only considers scode built-in defaults"* ]]
}

@test "audit with missing file errors" {
  run "$SCODE" audit /nonexistent/file.log
  [ "$status" -eq 1 ]
  [[ "$output" == *"log file not found"* ]]
}

@test "audit with empty file errors" {
  local log_file="$TEST_PROJECT/audit-empty.log"
  touch "$log_file"
  run "$SCODE" audit "$log_file"
  [ "$status" -eq 1 ]
  [[ "$output" == *"log file is empty"* ]]
}

@test "audit without arguments errors" {
  run "$SCODE" audit
  [ "$status" -eq 1 ]
  [[ "$output" == *"usage:"* ]]
}

@test "audit with extra arguments errors" {
  local log_file="$TEST_PROJECT/audit-one.log"
  echo "/tmp/audit-one: Permission denied" > "$log_file"
  run "$SCODE" audit "$log_file" extra
  [ "$status" -eq 1 ]
  [[ "$output" == *"usage:"* ]]
}

@test "audit with no denial patterns in file" {
  local log_file="$TEST_PROJECT/audit-clean.log"
  cat > "$log_file" <<'EOF'
# scode session: 2026-02-14T10:00:00-0800
# command: claude
# no errors here, just comments
INFO: all clear
EOF
  run "$SCODE" audit "$log_file"
  [ "$status" -eq 0 ]
  [[ "$output" == *"no denial patterns found"* ]]
}

@test "audit categorizes platform-specific denials" {
  local log_file="$TEST_PROJECT/audit-platform.log"
  cat > "$log_file" <<EOF
# scode session: 2026-07-15T10:00:00+0200
# cwd: $TEST_PROJECT
# blocked: platform $HOME/.mozilla
#---
$HOME/.mozilla/firefox/profiles.ini: Permission denied
EOF
  run "$SCODE" audit "$log_file"
  [ "$status" -eq 0 ]
  [[ "$output" == *"platform"* ]]
  [[ "$output" == *"$HOME/.mozilla"* ]]
  [[ "$output" == *"--allow $HOME/.mozilla"* ]]
}

@test "audit reports uncategorized paths" {
  local log_file="$TEST_PROJECT/audit-uncat.log"
  cat > "$log_file" <<EOF
/opt/custom/secrets/key.pem: Permission denied
EOF
  run "$SCODE" audit "$log_file"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Not covered by scode defaults"* ]]
  [[ "$output" == *"/opt/custom/secrets/key.pem"* ]]
}

# ---------- audit policy-aware ----------

@test "log header includes blocked metadata with --block" {
  require_any_runtime_sandbox
  local log_file="$TEST_PROJECT/blocked-meta.log"
  # Linux fails closed when a block's parent does not exist, so the blocked
  # path has to be real for this metadata assertion to run on both platforms.
  local blocked="$TEST_PROJECT/custom/secrets"
  mkdir -p "$blocked"
  blocked="$(cd "$blocked" && pwd -P)"
  run "$SCODE" --log "$log_file" --block "$blocked" -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  # The log must contain the CLI-blocked path with its source
  run grep -F "# blocked: cli ${blocked}" "$log_file"
  [ "$status" -eq 0 ]
  # Should also contain default-blocked paths
  run grep '^# blocked: default ' "$log_file"
  [ "$status" -eq 0 ]
}

@test "runtime: --log records config and project blocked metadata entries" {
  require_any_runtime_sandbox
  local config_file="$TEST_PROJECT/metadata-config.yaml"
  local log_file="$TEST_PROJECT/metadata-sources.log"
  local config_block="/tmp/scode-config-block-$$"
  local project_block="/tmp/scode-project-block-$$"

  printf 'blocked:\n  - %s\n' "$config_block" > "$config_file"
  printf 'blocked:\n  - %s\n' "$project_block" > "$TEST_PROJECT/.scode.yaml"

  run "$SCODE" --log "$log_file" --config "$config_file" -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  [ -f "$log_file" ]
  local config_block_resolved project_block_resolved
  config_block_resolved="$(realpath "$(dirname "$config_block")")/$(basename "$config_block")"
  project_block_resolved="$(realpath "$(dirname "$project_block")")/$(basename "$project_block")"
  run grep "^# blocked: config ${config_block_resolved}$" "$log_file"
  [ "$status" -eq 0 ]
  run grep "^# blocked: project ${project_block_resolved}$" "$log_file"
  [ "$status" -eq 0 ]
}

@test "project-local harness log contains no automatic macOS login-store grants" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  require_runtime_sandbox
  local fake_bin="$TEST_PROJECT/fake-bin"
  local fake_claude="$fake_bin/claude"
  local log_file="$TEST_PROJECT/strict-harness.log"

  mkdir -p "$fake_bin" "$TEST_PROJECT/home/Library/Keychains" \
    "$TEST_PROJECT/home/Library/Preferences"
  export HOME="$(cd "$TEST_PROJECT/home" && pwd -P)"
  export SCODE_CONFIG="$TEST_PROJECT/empty.yaml"
  : > "$SCODE_CONFIG"
  : > "$HOME/Library/Preferences/com.apple.security.plist"
  cp "$(type -P true)" "$fake_claude"

  PATH="$fake_bin:$PATH" run "$SCODE" --login-store --strict --log "$log_file" -C "$TEST_PROJECT" -- claude
  [ "$status" -eq 0 ]
  local library_grants=()
  while IFS= read -r line; do
    case "$line" in "# allowed: ${HOME}/Library"*) library_grants+=("$line") ;; esac
  done < "$log_file"
  [ "${#library_grants[@]}" -eq 0 ]
  [[ "$output" == *"resolved harness executable is inside the project"* ]]
}

@test "audit recognizes custom-blocked paths from log metadata" {
  local log_file="$TEST_PROJECT/audit-custom.log"
  cat > "$log_file" <<'EOF'
# scode session: 2026-02-15T10:00:00-0800
# command: claude
# cwd: /tmp/test
# blocked: default /home/user/.aws
# blocked: cli /custom/secrets
#---
deny(file-read-data) /custom/secrets/key.pem
EOF
  run "$SCODE" audit "$log_file"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Blocked by custom policy"* ]]
  [[ "$output" == *"/custom/secrets"* ]]
  # Must NOT suggest --allow for custom-blocked paths
  [[ "$output" != *"--allow /custom/secrets"* ]]
}

@test "audit falls back to defaults for old log format" {
  local log_file="$TEST_PROJECT/audit-old.log"
  cat > "$log_file" <<EOF
# scode session: 2026-02-14T10:00:00-0800
# command: claude
#---
$HOME/.aws/credentials: Permission denied
EOF
  run "$SCODE" audit "$log_file"
  [ "$status" -eq 0 ]
  # Without # blocked: lines, falls back to built-in defaults
  [[ "$output" == *"Blocked by scode defaults"* ]]
  [[ "$output" == *"--allow $HOME/.aws"* ]]
}

@test "audit handles mix of default and custom blocked paths" {
  local log_file="$TEST_PROJECT/audit-mix.log"
  cat > "$log_file" <<'EOF'
# scode session: 2026-02-15T10:00:00-0800
# command: claude
# cwd: /tmp/test
# blocked: default /home/user/.aws
# blocked: platform /home/user/Library
# blocked: config /opt/internal/secrets
# blocked: cli /tmp/staging
#---
deny(file-read-data) /home/user/.aws/credentials
deny(file-read-data) /opt/internal/secrets/db.key
deny(file-read-data) /tmp/staging/data.csv
EOF
  run "$SCODE" audit "$log_file"
  [ "$status" -eq 0 ]
  # Default paths shown under defaults
  [[ "$output" == *"Blocked by scode defaults"* ]]
  [[ "$output" == *"/home/user/.aws"* ]]
  [[ "$output" == *"--allow "*"/home/user/.aws"* ]]
  # Custom paths shown under custom policy
  [[ "$output" == *"Blocked by custom policy"* ]]
  [[ "$output" == *"/opt/internal/secrets"* ]]
  [[ "$output" == *"/tmp/staging"* ]]
  # No --allow for custom-blocked paths
  [[ "$output" != *"--allow /opt/internal/secrets"* ]]
  [[ "$output" != *"--allow /tmp/staging"* ]]
}

@test "audit prefers custom block over broader default ancestor" {
  local log_file="$TEST_PROJECT/audit-custom-precedence.log"
  cat > "$log_file" <<'EOF'
# scode session: 2026-02-15T10:00:00-0800
# blocked: default /home/user/Documents
# blocked: cli /home/user/Documents/private
#---
deny(file-read-data) /home/user/Documents/private/token.txt
EOF
  run "$SCODE" audit "$log_file"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Blocked by custom policy"* ]]
  [[ "$output" == *"/home/user/Documents/private"* ]]
  [[ "$output" != *"--allow /home/user/Documents"* ]]
  [[ "$output" != *"Blocked by scode defaults:"* ]]
}

@test "audit does not suggest blocked-parent allow when denied path is in logged allowed subtree" {
  local log_file="$TEST_PROJECT/audit-allowed-subtree.log"
  cat > "$log_file" <<'EOF'
# scode session: 2026-02-15T10:00:00-0800
# blocked: platform /tmp/scode-parent
# allowed: /tmp/scode-parent/allowed-subtree
#---
deny(file-read-data) /tmp/scode-parent/allowed-subtree/denied.txt
EOF
  run "$SCODE" audit "$log_file"
  [ "$status" -eq 0 ]
  local parent_suggestion_count
  parent_suggestion_count="$(echo "$output" | grep -c '^  --allow /tmp/scode-parent$' || true)"
  [ "$parent_suggestion_count" -eq 0 ]
  [[ "$output" == *"Not covered by scode defaults"* ]]
  [[ "$output" == *"not in the logged blocked list"* ]]
}

@test "audit reads a logged staged grant as an allowed path" {
  local log_file="$TEST_PROJECT/audit-allowed-staged.log"
  cat > "$log_file" <<'EOF'
# scode session: 2026-11-16T10:00:00+0100
# blocked: platform /tmp/scode-parent
# allowed_staged: /tmp/scode-parent/login
#---
deny(file-read-data) /tmp/scode-parent/login
EOF
  run "$SCODE" audit "$log_file"
  [ "$status" -eq 0 ]
  [[ "$output" != *"  --allow "* ]]
  [[ "$output" == *"Covered by logged staged-file grants"* ]]
  [[ "$output" == *"  --allow-staged "*"/scode-parent/login"* ]]
}

@test "audit staged siblings never suggest allowing the blocked parent" {
  local log_file="$TEST_PROJECT/audit-staged-sibling.log" source sibling
  for source in platform cli; do
    for sibling in 'login.tmp.1234abcd' 'LOGIN.TMP.ABCD1234'; do
      cat > "$log_file" <<EOF
# blocked: $source /tmp/scode-parent
# allowed_staged: /tmp/scode-parent/login
#---
deny(file-write-create) /tmp/scode-parent/$sibling
EOF
      run "$SCODE" audit "$log_file"
      [ "$status" -eq 0 ]
      [[ "$output" == *"Covered by logged staged-file grants"*"$sibling"* ]]
      [[ "$output" == *"  --allow-staged "*"/scode-parent/login"* ]]
      [[ "$output" != *"  --allow "* ]]
      [[ "$output" != *"Blocked by scode defaults:"* && "$output" != *"Blocked by custom policy:"* ]]
    done
  done
}

@test "audit matches a staged base spelled in another letter case" {
  local log_file="$TEST_PROJECT/audit-staged-case.log"
  cat > "$log_file" <<'EOF'
# scode session: 2026-11-16T10:00:00+0100
# blocked: platform /tmp/scode-parent
# allowed_staged: /tmp/scode-parent/login
#---
deny(file-read-data) /tmp/scode-parent/LOGIN
EOF
  run "$SCODE" audit "$log_file"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Covered by logged staged-file grants"* ]]
  [ "$(echo "$output" | grep -c 'scode-parent$' || true)" -eq 0 ]
}

@test "audit staged grants do not cover descendants or invalid sibling names" {
  local log_file="$TEST_PROJECT/audit-staged-bounds.log" name
  for name in 'login/child' 'login.tmp.1234abcd/child' 'login.tmp.1234567' 'login.tmp.123456789' 'login.tmp.1234abcg' 'other.tmp.1234abcd'; do
    cat > "$log_file" <<EOF
# blocked: platform /tmp/scode-parent
# allowed_staged: /tmp/scode-parent/login
#---
deny(file-read-data) /tmp/scode-parent/$name
EOF
    run "$SCODE" audit "$log_file"
    [ "$status" -eq 0 ]
    [[ "$output" != *"Covered by logged staged-file grants"* ]]
    [[ "$output" == *"Blocked by scode defaults:"*"$name"* ]]
  done
}

@test "audit with metadata shows metadata-specific caveat for uncategorized" {
  local log_file="$TEST_PROJECT/audit-meta-uncat.log"
  cat > "$log_file" <<'EOF'
# scode session: 2026-02-15T10:00:00-0800
# blocked: default /home/user/.aws
#---
deny(file-read-data) /opt/unknown/thing
EOF
  run "$SCODE" audit "$log_file"
  [ "$status" -eq 0 ]
  [[ "$output" == *"not in the logged blocked list"* ]]
  [[ "$output" != *"audit only considers scode built-in defaults"* ]]
}

# ---------- audit --watch ----------

@test "audit --watch with missing file fails" {
  run "$SCODE" audit --watch /nonexistent/path/to/log
  [ "$status" -eq 1 ]
  [[ "$output" == *"not found"* ]]
}

@test "audit -w is alias for --watch" {
  run "$SCODE" audit -w /nonexistent/path/to/log
  [ "$status" -eq 1 ]
  [[ "$output" == *"not found"* ]]
}

@test "audit --watch without logfile argument fails" {
  run "$SCODE" audit --watch
  [ "$status" -eq 1 ]
  [[ "$output" == *"usage"* ]]
}

# ---------- audit --watch happy-path ----------

@test "audit --watch prints denials from appended lines" {
  [[ -z "${SCODE_COVERAGE_TARGET:-}" ]] || skip "kcov cannot trace the long-running tail pipeline reliably"
  local log_file="$TEST_PROJECT/watch-test.log"
  local out_file="$TEST_PROJECT/watch-out.txt"
  local watch_pid=""
  touch "$log_file"

  # Start audit --watch in background, capture output
  "$SCODE" audit --watch "$log_file" > "$out_file" 2>&1 &
  watch_pid=$!

  # Poll until tail -f is running (output file has the "watching" header)
  local attempts=0
  while ! grep -q "watching" "$out_file" 2>/dev/null; do
    attempts=$((attempts + 1))
    if [[ $attempts -ge 20 ]]; then
      stop_watch_process "$watch_pid"
      printf 'timed out waiting for audit --watch to start\n' >&2
      return 1
    fi
    sleep 0.1
  done

  # Append denial lines
  echo "deny(file-read-data) /tmp/watch-test-path-1" >> "$log_file"
  echo "deny(file-write-data) /tmp/watch-test-path-2" >> "$log_file"
  # Append a duplicate (should be deduped)
  echo "deny(file-read-data) /tmp/watch-test-path-1" >> "$log_file"

  # Poll until both unique denials appear in output.
  # Pattern anchored to "[N] DENIED:" to avoid matching bash job-control output.
  attempts=0
  while true; do
    local count
    count=$(grep -cE '^\[.*\] DENIED:' "$out_file" 2>/dev/null || true)
    [[ "$count" -ge 2 ]] && break
    attempts=$((attempts + 1))
    if [[ $attempts -ge 40 ]]; then
      stop_watch_process "$watch_pid"
      printf 'timed out waiting for denial output (got %s, want 2)\n' "$count" >&2
      return 1
    fi
    sleep 0.1
  done

  stop_watch_process "$watch_pid"
  watch_pid=""

  # Verify content
  local watch_output
  watch_output="$(cat "$out_file")"
  [[ "$watch_output" == *"/tmp/watch-test-path-1"* ]]
  [[ "$watch_output" == *"/tmp/watch-test-path-2"* ]]

  # Exactly 2 denials (dedup removes the third line)
  local final_count
  final_count=$(grep -cE '^\[.*\] DENIED:' "$out_file" || true)
  [ "$final_count" -eq 2 ]
}

@test "audit -w prints denials from appended lines" {
  [[ -z "${SCODE_COVERAGE_TARGET:-}" ]] || skip "kcov cannot trace the long-running tail pipeline reliably"
  local log_file="$TEST_PROJECT/watch-short.log"
  local out_file="$TEST_PROJECT/watch-short-out.txt"
  local watch_pid=""
  touch "$log_file"

  "$SCODE" audit -w "$log_file" > "$out_file" 2>&1 &
  watch_pid=$!

  local attempts=0
  while ! grep -q "watching" "$out_file" 2>/dev/null; do
    attempts=$((attempts + 1))
    if [[ $attempts -ge 20 ]]; then
      stop_watch_process "$watch_pid"
      printf 'timed out waiting for audit -w to start\n' >&2
      return 1
    fi
    sleep 0.1
  done

  echo "deny(file-read-data) /tmp/watch-short-path" >> "$log_file"

  attempts=0
  while true; do
    local count
    count=$(grep -cE '^\[.*\] DENIED:' "$out_file" 2>/dev/null || true)
    [[ "$count" -ge 1 ]] && break
    attempts=$((attempts + 1))
    if [[ $attempts -ge 40 ]]; then
      stop_watch_process "$watch_pid"
      printf 'timed out waiting for audit -w denial output\n' >&2
      return 1
    fi
    sleep 0.1
  done

  stop_watch_process "$watch_pid"
  watch_pid=""

  local watch_output
  watch_output="$(cat "$out_file")"
  [[ "$watch_output" == *"/tmp/watch-short-path"* ]]
}

@test "audit --watch ignores pre-existing denials and follows new lines only" {
  [[ -z "${SCODE_COVERAGE_TARGET:-}" ]] || skip "kcov cannot trace the long-running tail pipeline reliably"
  local log_file="$TEST_PROJECT/watch-existing.log"
  local out_file="$TEST_PROJECT/watch-existing-out.txt"
  local watch_pid=""
  touch "$log_file"
  echo "deny(file-read-data) /tmp/watch-existing-old" >> "$log_file"

  "$SCODE" audit --watch "$log_file" > "$out_file" 2>&1 &
  watch_pid=$!

  local attempts=0
  while ! grep -q "watching" "$out_file" 2>/dev/null; do
    attempts=$((attempts + 1))
    if [[ $attempts -ge 20 ]]; then
      stop_watch_process "$watch_pid"
      printf 'timed out waiting for audit --watch to start\n' >&2
      return 1
    fi
    sleep 0.1
  done

  echo "deny(file-read-data) /tmp/watch-existing-new" >> "$log_file"

  attempts=0
  while true; do
    local count
    count=$(grep -cE '^\[.*\] DENIED:' "$out_file" 2>/dev/null || true)
    [[ "$count" -ge 1 ]] && break
    attempts=$((attempts + 1))
    if [[ $attempts -ge 40 ]]; then
      stop_watch_process "$watch_pid"
      printf 'timed out waiting for denial output\n' >&2
      return 1
    fi
    sleep 0.1
  done

  stop_watch_process "$watch_pid"
  watch_pid=""

  local watch_output
  watch_output="$(cat "$out_file")"
  [[ "$watch_output" != *"/tmp/watch-existing-old"* ]]
  [[ "$watch_output" == *"/tmp/watch-existing-new"* ]]

  local final_count
  final_count=$(grep -cE '^\[.*\] DENIED:' "$out_file" || true)
  [ "$final_count" -eq 1 ]
}

# ---------- audit_watch log_cwd regression ----------

@test "audit --watch resolves relative paths via log cwd" {
  [[ -z "${SCODE_COVERAGE_TARGET:-}" ]] || skip "kcov cannot trace the long-running tail pipeline reliably"
  local log_file="$TEST_PROJECT/watch-cwd.log"
  local out_file="$TEST_PROJECT/watch-cwd-out.txt"
  local watch_pid=""
  # Create a log with cwd metadata
  cat > "$log_file" <<'EOF'
# scode session: test
# cwd: /home/testuser/project
#---
EOF

  # Start audit --watch in background
  "$SCODE" audit --watch "$log_file" > "$out_file" 2>&1 &
  watch_pid=$!

  # Poll until watch is running
  local attempts=0
  while ! grep -q "watching" "$out_file" 2>/dev/null; do
    attempts=$((attempts + 1))
    if [[ $attempts -ge 20 ]]; then
      stop_watch_process "$watch_pid"
      printf 'timed out waiting for audit --watch to start\n' >&2
      return 1
    fi
    sleep 0.1
  done

  # Append a denial with a relative path
  echo "deny(file-read-data) ./src/secret.txt" >> "$log_file"

  # Poll until the denial appears
  attempts=0
  while true; do
    local count
    count=$(grep -cE '^\[.*\] DENIED:' "$out_file" 2>/dev/null || true)
    [[ "$count" -ge 1 ]] && break
    attempts=$((attempts + 1))
    if [[ $attempts -ge 40 ]]; then
      stop_watch_process "$watch_pid"
      printf 'timed out waiting for denial output\n' >&2
      return 1
    fi
    sleep 0.1
  done

  stop_watch_process "$watch_pid"
  watch_pid=""

  local watch_output
  watch_output="$(cat "$out_file")"
  # Relative path should be resolved using the logged cwd
  [[ "$watch_output" == *"/home/testuser/project/src/secret.txt"* ]]
}

# ---------- Audit parser edge cases ----------

@test "audit: deny with file-read* wildcard operation" {
  local log_file="$TEST_PROJECT/audit-wildcard-op.log"
  cat > "$log_file" <<'EOF'
deny(file-read*) /path/with spaces
EOF
  run "$SCODE" audit "$log_file"
  [ "$status" -eq 0 ]
  [[ "$output" == *"1 unique denied path(s)"* ]]
  [[ "$output" == *"/path/with spaces"* ]]
}

@test "audit: tool-prefixed path with spaces" {
  local log_file="$TEST_PROJECT/audit-tool-spaces.log"
  cat > "$log_file" <<'EOF'
tool: /path/with spaces: Permission denied
EOF
  run "$SCODE" audit "$log_file"
  [ "$status" -eq 0 ]
  [[ "$output" == *"1 unique denied path(s)"* ]]
  [[ "$output" == *"/path/with spaces"* ]]
}

@test "audit: shell-quotes suggested allow paths" {
  local log_file="$TEST_PROJECT/audit-quoted-suggestion.log"
  cat > "$log_file" <<'EOF'
# scode session: test
# blocked: platform /path/with spaces
#---
deny(file-read-data) /path/with spaces/secret.txt
EOF
  run "$SCODE" audit "$log_file"
  [ "$status" -eq 0 ]
  [[ "$output" == *'--allow /path/with\ spaces'* ]]
  [[ "$output" != *$'--allow /path/with spaces\n'* ]]
}

@test "audit: drops denied paths containing terminal control characters" {
  local log_file="$TEST_PROJECT/audit-control-path.log"
  printf 'deny(file-read-data) /tmp/unsafe\033]8;;https://example.invalid\aMARKER\n' > "$log_file"
  run "$SCODE" audit "$log_file"
  [ "$status" -eq 0 ]
  [[ "$output" == *"no denial patterns found"* ]]
  [[ "$output" != *"MARKER"* ]]
}

@test "audit: empty line produces no output" {
  local log_file="$TEST_PROJECT/audit-empty-line.log"
  printf 'deny(file-read-data) /valid/path\n\n' > "$log_file"
  run "$SCODE" audit "$log_file"
  [ "$status" -eq 0 ]
  [[ "$output" == *"1 unique denied path(s)"* ]]
}

@test "audit: random noise line produces no false positive" {
  local log_file="$TEST_PROJECT/audit-noise.log"
  cat > "$log_file" <<'EOF'
INFO: starting process
DEBUG: loaded config
deny(file-read-data) /real/denied/path
random noise line with no pattern
EOF
  run "$SCODE" audit "$log_file"
  [ "$status" -eq 0 ]
  [[ "$output" == *"1 unique denied path(s)"* ]]
  [[ "$output" == *"/real/denied/path"* ]]
  [[ "$output" != *"random noise"* ]]
  [[ "$output" != *"INFO"* ]]
}

@test "audit: metadata blocked with all source types" {
  local log_file="$TEST_PROJECT/audit-all-sources.log"
  cat > "$log_file" <<'EOF'
# scode session: 2026-02-24T10:00:00-0800
# blocked: default /home/user/.aws
# blocked: platform /home/user/Library
# blocked: config /opt/config/secrets
# blocked: project /opt/project/private
# blocked: cli /custom/cli-blocked
#---
deny(file-read-data) /home/user/.aws/credentials
deny(file-read-data) /opt/config/secrets/key
deny(file-read-data) /custom/cli-blocked/data
EOF
  run "$SCODE" audit "$log_file"
  [ "$status" -eq 0 ]
  [[ "$output" == *"3 unique denied path(s)"* ]]
  [[ "$output" == *"Blocked by scode defaults"* ]]
  [[ "$output" == *"/home/user/.aws"* ]]
  [[ "$output" == *"Blocked by custom policy"* ]]
  [[ "$output" == *"/opt/config/secrets"* ]]
  [[ "$output" == *"/custom/cli-blocked"* ]]
}

@test "audit: header without #--- delimiter stops at first non-comment" {
  local log_file="$TEST_PROJECT/audit-no-delimiter.log"
  cat > "$log_file" <<'EOF'
# scode session: 2026-02-24T10:00:00-0800
# cwd: /home/user/project
# blocked: default /home/user/.aws
deny(file-read-data) /home/user/.aws/credentials
EOF
  run "$SCODE" audit "$log_file"
  [ "$status" -eq 0 ]
  [[ "$output" == *"1 unique denied path(s)"* ]]
  [[ "$output" == *"Blocked by scode defaults"* ]]
}

@test "audit: cwd relative path resolution without header delimiter" {
  local log_file="$TEST_PROJECT/audit-cwd-no-delim.log"
  cat > "$log_file" <<'EOF'
# scode session: 2026-02-24T10:00:00-0800
# cwd: /home/user/project
deny(file-read-data) ./src/secret.txt
EOF
  run "$SCODE" audit "$log_file"
  [ "$status" -eq 0 ]
  [[ "$output" == *"/home/user/project/src/secret.txt"* ]]
}

# ---------- JSON log header ----------

@test "--log produces file starting with #json:" {
  require_any_runtime_sandbox
  local log_file="$TEST_PROJECT/json-header.log"
  run "$SCODE" --log "$log_file" -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  [ -f "$log_file" ]
  # First line must start with #json:
  local first_line
  first_line="$(head -1 "$log_file")"
  [[ "$first_line" == "#json:"* ]]
}

@test "--log JSON header contains valid JSON" {
  require_any_runtime_sandbox
  require_node
  local log_file="$TEST_PROJECT/json-valid.log"
  run "$SCODE" --log "$log_file" -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  [ -f "$log_file" ]
  local json_line
  json_line="$(head -1 "$log_file" | sed 's/^#json://')"
  # Validate with node
  run node -e "JSON.parse(process.argv[1])" "$json_line"
  [ "$status" -eq 0 ]
}

@test "--log JSON header has expected fields" {
  require_any_runtime_sandbox
  require_node
  local log_file="$TEST_PROJECT/json-fields.log"
  run "$SCODE" --log "$log_file" -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  local json_line
  json_line="$(head -1 "$log_file" | sed 's/^#json://')"
  # Check required fields exist
  run node -e "
    const d = JSON.parse(process.argv[1]);
    if (d.version !== 1) throw new Error('bad version');
    if (typeof d.session !== 'string') throw new Error('bad session');
    if (typeof d.command !== 'string') throw new Error('bad command');
    if (typeof d.cwd !== 'string') throw new Error('bad cwd');
    if (!Array.isArray(d.blocked)) throw new Error('bad blocked');
    if (!Array.isArray(d.allowed)) throw new Error('bad allowed');
  " "$json_line"
  [ "$status" -eq 0 ]
}

@test "--log JSON header preserves exact argv boundaries" {
  require_any_runtime_sandbox
  command -v jq >/dev/null 2>&1 || skip "jq not installed"
  local log_file="$TEST_PROJECT/json-argv.log"

  run "$SCODE" --log "$log_file" -C "$TEST_PROJECT" -- true "argument with spaces" ""
  [ "$status" -eq 0 ]

  local json_line
  json_line="$(head -1 "$log_file")"
  json_line="${json_line#\#json:}"
  run jq -e '.argv == ["true", "argument with spaces", ""]' <<< "$json_line"
  [ "$status" -eq 0 ]
}

@test "--log JSON and legacy headers agree on command" {
  require_any_runtime_sandbox
  require_node
  local log_file="$TEST_PROJECT/json-agree.log"
  run "$SCODE" --log "$log_file" -C "$TEST_PROJECT" -- echo hello
  [ "$status" -eq 0 ]
  # Extract command from JSON
  local json_line
  json_line="$(head -1 "$log_file" | sed 's/^#json://')"
  local json_cmd
  json_cmd="$(node -e "process.stdout.write(JSON.parse(process.argv[1]).command)" "$json_line")"
  # Extract command from legacy header
  local legacy_cmd
  legacy_cmd="$(grep '^# command: ' "$log_file" | head -1 | sed 's/^# command: //')"
  [ "$json_cmd" = "$legacy_cmd" ]
}

@test "--log JSON blocked array contains --block entries" {
  require_any_runtime_sandbox
  require_node
  local log_file="$TEST_PROJECT/json-blocked.log"
  # See above: the blocked path must exist for Linux to accept it.
  local blocked="$TEST_PROJECT/custom/secrets"
  mkdir -p "$blocked"
  blocked="$(cd "$blocked" && pwd -P)"
  run "$SCODE" --log "$log_file" --block "$blocked" -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  local json_line
  json_line="$(head -1 "$log_file" | sed 's/^#json://')"
  # The blocked path must appear in the blocked array with source "cli"
  run node -e "
    const d = JSON.parse(process.argv[1]);
    const want = process.argv[2];
    const found = d.blocked.some(b => b.path === want && b.source === 'cli');
    if (!found) throw new Error('cli block not found in JSON: ' + JSON.stringify(d.blocked));
  " "$json_line" "$blocked"
  [ "$status" -eq 0 ]
}

@test "runtime: --log produces JSON header" {
  require_any_runtime_sandbox
  local log_file="$TEST_PROJECT/runtime-json.log"

  run "$SCODE" --log "$log_file" -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  [ -f "$log_file" ]
  local first_line
  first_line="$(head -1 "$log_file")"
  [[ "$first_line" == "#json:"* ]]
}

@test "json_escape handles backslashes, quotes, newlines, tabs" {
  require_node
  # We test json_escape indirectly by creating a log with special characters
  # in the command. The JSON must be parseable by node.
  require_any_runtime_sandbox
  local log_file="$TEST_PROJECT/json-escape.log"
  # Command with special chars (backslash and double-quote in args)
  run "$SCODE" --log "$log_file" -C "$TEST_PROJECT" -- echo 'back\slash' 'quo"te'
  [ "$status" -eq 0 ]
  local json_line
  json_line="$(head -1 "$log_file" | sed 's/^#json://')"
  # Must be valid JSON even with special chars in command
  run node -e "JSON.parse(process.argv[1])" "$json_line"
  [ "$status" -eq 0 ]
}

@test "json_escape handles C0 control characters (backspace, form feed, etc.)" {
  require_node
  require_any_runtime_sandbox
  local log_file="$TEST_PROJECT/json-escape-c0.log"
  # Create a command containing C0 control chars: backspace (0x08) and form feed (0x0C)
  local bs=$'\x08'
  local ff=$'\x0c'
  local bel=$'\x07'
  run "$SCODE" --log "$log_file" -C "$TEST_PROJECT" -- echo "a${bs}b" "c${ff}d" "e${bel}f"
  [ "$status" -eq 0 ]
  local json_line
  json_line="$(head -1 "$log_file" | sed 's/^#json://')"
  # Must be valid JSON AND control chars must survive the round-trip
  run node -e "
    const d = JSON.parse(process.argv[1]);
    const cmd = d.command;
    if (!cmd.includes('\\b')) throw new Error('backspace not preserved');
    if (!cmd.includes('\\f')) throw new Error('form feed not preserved');
    if (!cmd.includes('\\u0007')) throw new Error('bell not preserved as \\\\u0007');
    console.log('OK: control chars preserved');
  " "$json_line"
  [ "$status" -eq 0 ]
  [[ "$output" == *"OK: control chars preserved"* ]]
}

@test "audit parses log with JSON header + legacy header correctly" {
  local log_file="$TEST_PROJECT/audit-json-compat.log"
  cat > "$log_file" <<'EOF'
#json:{"version":1,"session":"2026-02-24T10:00:00-0800","command":"node index.js","cwd":"/home/user/project","blocked":[{"source":"default","path":"/home/user/.ssh"}],"allowed":["/tmp"]}
# scode session: 2026-02-24T10:00:00-0800
# command: node index.js
# cwd: /home/user/project
# blocked: default /home/user/.ssh
# allowed: /tmp
#---
/home/user/.ssh/id_rsa: Permission denied
EOF
  run "$SCODE" audit "$log_file"
  [ "$status" -eq 0 ]
  [[ "$output" == *"1 unique denied path(s)"* ]]
  [[ "$output" == *"/home/user/.ssh"* ]]
  [[ "$output" == *"Blocked by scode defaults"* ]]
}

@test "Makefile has test-js target" {
  local makefile="$BATS_TEST_DIRNAME/../Makefile"
  [[ -f "$makefile" ]]
  grep -q "^test-js:" "$makefile"
}

# ---------- Packaging: make install/uninstall dry-run ----------

@test "Makefile has install and uninstall targets" {
  local makefile="$BATS_TEST_DIRNAME/../Makefile"
  [[ -f "$makefile" ]]
  grep -q "^install:" "$makefile"
  grep -q "^uninstall:" "$makefile"
}

@test "Makefile has test and lint targets" {
  local makefile="$BATS_TEST_DIRNAME/../Makefile"
  [[ -f "$makefile" ]]
  grep -q "^test:" "$makefile"
  grep -q "^lint:" "$makefile"
}
