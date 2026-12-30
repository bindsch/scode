#!/usr/bin/env bats
# macOS sandbox-exec profile generation

load test_helper

LOCAL_TCP_SERVER_PID=""

start_local_tcp_server() {
  local port_file="$1"
  local ready_file="$2"
  node - "$port_file" "$ready_file" <<'NODE' &
const fs = require('fs');
const net = require('net');

const [portFile, readyFile] = process.argv.slice(2);
const server = net.createServer(socket => {
  socket.end('ok');
});

server.on('error', err => {
  fs.writeFileSync(readyFile, `error:${err.message}`);
  process.exit(1);
});

server.listen(0, '127.0.0.1', () => {
  fs.writeFileSync(portFile, String(server.address().port));
  fs.writeFileSync(readyFile, 'ready');
});

setTimeout(() => {
  server.close(() => process.exit(0));
}, 15000);
NODE
  LOCAL_TCP_SERVER_PID=$!
}

wait_for_file() {
  local file_path="$1"
  local attempts="$2"
  local i
  for ((i=0; i<attempts; i++)); do
    [[ -f "$file_path" ]] && return 0
    sleep 0.1
  done
  return 1
}

# ---------- Dry-run profile generation (macOS) ----------

@test "dry-run generates sandbox profile" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  run dry_run_cmd true
  [ "$status" -eq 0 ]
  [[ "$output" == *"(version 1)"* ]]
  [[ "$output" == *"(allow default)"* ]]
  [[ "$output" == *"# Command: true"* ]]
}

@test "dry-run: default blocks personal directories" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  run dry_run_cmd true
  [ "$status" -eq 0 ]
  [[ "$output" == *"$HOME/Documents"* ]]
  [[ "$output" == *"$HOME/Desktop"* ]]
  [[ "$output" == *"$HOME/.aws"* ]]
  [[ "$output" == *"$HOME/.gnupg"* ]]
}

@test "dry-run: default blocks auth tokens" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  run dry_run_cmd true
  [ "$status" -eq 0 ]
  [[ "$output" == *"$HOME/.npmrc"* ]]
  [[ "$output" == *"$HOME/.netrc"* ]]
  [[ "$output" == *"$HOME/.git-credentials"* ]]
  [[ "$output" == *"$HOME/.password-store"* ]]
  [[ "$output" == *"$HOME/.pypirc"* ]]
  [[ "$output" == *"$HOME/.cargo/credentials.toml"* ]]
  [[ "$output" == *"$HOME/.config/gh"* ]]
  [[ "$output" == *"$HOME/.config/hub"* ]]
}

@test "dry-run: ~/.ssh is blocked by default" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  run dry_run_cmd true
  [ "$status" -eq 0 ]
  local blocked_section
  blocked_section=$(echo "$output" | sed -n '/Blocked directories/,/^$/p')
  [[ "$blocked_section" == *"$HOME/.ssh"* ]]
}

@test "dry-run: macOS blocks ~/Library" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  run dry_run_cmd true
  [ "$status" -eq 0 ]
  [[ "$output" == *"(subpath \"$HOME/Library\")"* ]]
}

@test "dry-run: macOS does not auto-allow broad ~/Library subdirs" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  run dry_run_cmd true
  [ "$status" -eq 0 ]
  [[ "$output" != *"carve-outs (read-write)"* ]]
  [[ "$output" != *"$HOME/Library/Application Support"* ]]
  [[ "$output" != *"$HOME/Library/Caches"* ]]
  [[ "$output" != *"$HOME/Library/Preferences"* ]]
}

@test "dry-run: macOS does not auto-allow Keychains for an unknown command" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  run dry_run_cmd true
  [ "$status" -eq 0 ]
  [[ "$output" != *"carve-outs (read-only)"* ]]
  # No allow names the directory; it appears only in the final deny.
  local granted="${output%%"(deny mach-lookup"*}"
  [[ "$granted" != *"$HOME/Library/Keychains"* ]]
  [[ "$output" == *"(deny mach-lookup"*"(deny file-read* file-write*"*"(subpath \"$HOME/Library/Keychains\")"* ]]
}

@test "dry-run: --allow explicitly opens a Library subtree" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  local fake_home="$TEST_PROJECT/home"
  mkdir -p "$fake_home/Library/Caches"
  HOME="$fake_home" run "$SCODE" --dry-run --allow "$fake_home/Library/Caches" -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  local fake_home_real
  fake_home_real="$(realpath "$fake_home")"
  [[ "$output" == *"(subpath \"$fake_home_real/Library\")"* ]]
  [[ "$output" == *"(subpath \"$fake_home_real/Library/Caches\")"* ]]
}

@test "dry-run: blocks privilege escalation" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  run dry_run_cmd true
  [ "$status" -eq 0 ]
  [[ "$output" == *"(deny process-exec (regex #"* ]]
  [[ "$output" == *"(sudo|su|login|doas|pkexec)"* ]]
}

@test "dry-run: --no-net denies network" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  run "$SCODE" --dry-run --no-net -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  [[ "$output" == *"(deny network"* ]]
}

@test "dry-run: default allows network" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  run dry_run_cmd true
  [ "$status" -eq 0 ]
  [[ "$output" != *"(deny network"* ]]
}

# ---------- Runtime behavior checks ----------

@test "macOS runtime: default network allows localhost TCP connect" {
  require_runtime_sandbox
  require_node
  local port_file="$TEST_PROJECT/net-port-default"
  local ready_file="$TEST_PROJECT/net-ready-default"
  start_local_tcp_server "$port_file" "$ready_file"
  local server_pid="$LOCAL_TCP_SERVER_PID"

  wait_for_file "$ready_file" 60 || fail "timed out waiting for local TCP server"
  [[ "$(cat "$ready_file")" == "ready" ]]
  local port
  port="$(cat "$port_file")"

  run "$SCODE" -C "$TEST_PROJECT" -- node -e "
    const net = require('net');
    const socket = net.connect({ host: '127.0.0.1', port: ${port} }, () => {
      console.log('CONNECTED');
      socket.end();
    });
    socket.on('error', err => {
      console.error(err.code || err.message);
      process.exit(11);
    });
  "
  [ "$status" -eq 0 ]
  [[ "$output" == *"CONNECTED"* ]]
  kill "$server_pid" 2>/dev/null || true
  wait "$server_pid" 2>/dev/null || true
}

@test "macOS runtime: --no-net blocks localhost TCP connect" {
  require_runtime_sandbox
  require_node
  local port_file="$TEST_PROJECT/net-port-nonet"
  local ready_file="$TEST_PROJECT/net-ready-nonet"
  start_local_tcp_server "$port_file" "$ready_file"
  local server_pid="$LOCAL_TCP_SERVER_PID"

  wait_for_file "$ready_file" 60 || fail "timed out waiting for local TCP server"
  [[ "$(cat "$ready_file")" == "ready" ]]
  local port
  port="$(cat "$port_file")"

  run "$SCODE" --no-net -C "$TEST_PROJECT" -- node -e "
    const net = require('net');
    const socket = net.connect({ host: '127.0.0.1', port: ${port} }, () => {
      console.log('CONNECTED');
      socket.end();
    });
    socket.on('error', err => {
      console.error(err.code || err.message);
      process.exit(12);
    });
  "
  [ "$status" -ne 0 ]
  [[ "$output" != *"CONNECTED"* ]]
  echo "$output" | grep -Eq "EPERM|EACCES|Operation not permitted|Permission denied|deny\\(network"
  kill "$server_pid" 2>/dev/null || true
  wait "$server_pid" 2>/dev/null || true
}

@test "macOS runtime: --block denies reads to blocked path" {
  require_runtime_sandbox
  local blocked_dir="$TEST_PROJECT/runtime-blocked"
  mkdir -p "$blocked_dir"
  echo "blocked-secret" > "$blocked_dir/secret.txt"

  run "$SCODE" --block "$blocked_dir" -C "$TEST_PROJECT" -- cat "$blocked_dir/secret.txt"
  [ "$status" -ne 0 ]
  echo "$output" | grep -Eq "Permission denied|Operation not permitted|deny\\(file-read"
}

@test "macOS runtime: --allow child path overrides parent --block" {
  require_runtime_sandbox
  local blocked_parent="$TEST_PROJECT/runtime-parent"
  local allowed_child="$blocked_parent/allowed-child"
  mkdir -p "$allowed_child"
  echo "allowed-value" > "$allowed_child/value.txt"

  run "$SCODE" --block "$blocked_parent" --allow "$allowed_child" -C "$TEST_PROJECT" -- cat "$allowed_child/value.txt"
  [ "$status" -eq 0 ]
  [[ "$output" == *"allowed-value"* ]]
}

@test "dry-run: --ro makes project read-only" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  run "$SCODE" --dry-run --ro -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  [[ "$output" == *"read-only"* ]]
  [[ "$output" == *"(deny file-write*"* ]]
}

@test "dry-run: --block adds custom blocked dir" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  run "$SCODE" --dry-run --block /tmp/fake-secret -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  [[ "$output" == *"/tmp/fake-secret"* ]]
}

@test "dry-run: --allow removes dir from blocked list" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  # Documents is blocked by default; --allow should remove it
  run "$SCODE" --dry-run --allow "$HOME/Documents" -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  # Documents should NOT appear in the blocked directories section
  local blocked_section
  blocked_section=$(echo "$output" | sed -n '/Blocked directories/,/^$/p')
  [[ "$blocked_section" != *"$HOME/Documents"* ]]
}

@test "dry-run: --allow parent path unblocks blocked descendants" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  # Firewall-style allow: permitting HOME should permit all descendants.
  run "$SCODE" --dry-run --allow "$HOME" -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  local blocked_section
  blocked_section=$(echo "$output" | sed -n '/Blocked directories/,/^$/p')
  [[ "$blocked_section" != *"$HOME/Documents"* ]]
  [[ "$blocked_section" != *"$HOME/.aws"* ]]
  [[ "$blocked_section" != *"$HOME/Library"* ]]
}

@test "dry-run: --allow child path overrides parent block" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  # ~/Documents is blocked by default, but --allow ~/Documents/projects
  # should emit an explicit allow rule for the child path
  run "$SCODE" --dry-run --allow "$HOME/Documents/projects" -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  # Parent is still blocked
  [[ "$output" == *"$HOME/Documents"* ]]
  # Child has an explicit allow override
  [[ "$output" == *"Explicitly allowed"* ]]
  [[ "$output" == *"$HOME/Documents/projects"* ]]
}

@test "dry-run: multiple --block flags accumulate" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  run "$SCODE" --dry-run --block /tmp/a --block /tmp/b -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  [[ "$output" == *"/tmp/a"* ]]
  [[ "$output" == *"/tmp/b"* ]]
}

# ---------- Strict mode ----------

@test "dry-run: --strict uses deny-default" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  run "$SCODE" --dry-run --strict -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  [[ "$output" == *"(deny default)"* ]]
  [[ "$output" == *'(import "system.sb")'* ]]
  [[ "$output" == *"Mode: strict"* ]]
}

@test "dry-run: --strict allows system essentials" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  run "$SCODE" --dry-run --strict -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  [[ "$output" == *'(subpath "/usr")'* ]]
  [[ "$output" == *'(subpath "/System")'* ]]
  [[ "$output" == *'(subpath "/bin")'* ]]
}

@test "dry-run: --strict allows /opt for package-managed tools" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  run "$SCODE" --dry-run --strict -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  [[ "$output" == *'(subpath "/opt")'* ]]
}

@test "macOS runtime: --strict executes simple commands" {
  require_runtime_sandbox
  run "$SCODE" --strict -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
}

@test "dry-run: --strict allows project dir" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  run "$SCODE" --dry-run --strict -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  [[ "$output" == *"$TEST_PROJECT"* ]]
}

@test "dry-run: --strict --ro makes project read-only" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  run "$SCODE" --dry-run --strict --ro -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  [[ "$output" == *"read-only"* ]]
  # Should have file-read but not file-write for project
  [[ "$output" == *"(allow file-read*"* ]]
}

@test "dry-run: --strict --no-net has no network-allow" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  run "$SCODE" --dry-run --strict --no-net -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  [[ "$output" != *"(allow network"* ]]
}

@test "dry-run: --strict allows only the exact scode preload" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  run "$SCODE" --dry-run --strict -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  [[ "$output" == *"scode Node.js preload"* ]]
  [[ "$output" == *"(literal \""* ]]
  [[ "$output" == *"no-sandbox.js"* ]]
  [[ "$output" != *"scode lib directory"* ]]
}

@test "macOS runtime: strict project under a built-in blocked parent remains usable" {
  require_runtime_sandbox
  local fake_home="$TEST_PROJECT/strict-home-parent"
  local project="$fake_home/Documents/project"
  local empty_config="$fake_home/empty-config.yaml"
  mkdir -p "$project"
  : > "$empty_config"

  HOME="$fake_home" SCODE_CONFIG="$empty_config" run "$SCODE" --strict -C "$project" -- /bin/pwd
  [ "$status" -eq 0 ]
  [[ "$output" == *"$(realpath "$project")"* ]]
}

@test "macOS runtime: strict executes an exact user-local binary" {
  require_runtime_sandbox
  local fake_home="$TEST_PROJECT/strict-home-bin"
  local project="$fake_home/project"
  local local_bin="$fake_home/.local/bin/test-tool"
  local empty_config="$fake_home/empty-config.yaml"
  mkdir -p "$project" "$(dirname "$local_bin")"
  : > "$empty_config"
  printf '#!/bin/bash\nprintf "LOCAL_BINARY_OK\\n"\n' > "$local_bin"
  chmod +x "$local_bin"

  HOME="$fake_home" SCODE_CONFIG="$empty_config" run "$SCODE" --strict -C "$project" -- "$local_bin"
  [ "$status" -eq 0 ]
  [[ "$output" == *"LOCAL_BINARY_OK"* ]]
}

# ---------- Strict mode: ancestor metadata of granted paths ----------
#
# Strict grants the paths themselves but no metadata on their ancestors, so
# canonicalize/stat of every prefix (/, /Users, the home) failed and harnesses
# like Codex aborted at startup before touching a granted file.

@test "dry-run: --strict grants metadata on every ancestor of every granted path" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  local empty_config="$TEST_PROJECT/x1-empty-config.yaml"
  : > "$empty_config"
  # Consumer shape: codex auto-allow under the real home, workspace elsewhere.
  SCODE_CONFIG="$empty_config" run "$SCODE" --dry-run --strict -C "$TEST_PROJECT" -- codex
  [ "$status" -eq 0 ]
  [[ "$output" == *"(allow file-read-metadata (literal \"/\"))"* ]]
  case "$HOME" in
    /Users/*)
      [[ "$output" == *"(allow file-read-metadata (literal \"/Users\"))"* ]]
      ;;
  esac
  [[ "$output" == *"(allow file-read-metadata (literal \"$HOME\"))"* ]]
  # Every ancestor of the workspace (project root) up to /.
  local real_project dir
  real_project="$(realpath "$TEST_PROJECT")"
  dir="$(dirname "$real_project")"
  while [[ "$dir" != "/" ]]; do
    [[ "$output" == *"(allow file-read-metadata (literal \"$dir\"))"* ]]
    dir="$(dirname "$dir")"
  done
  # Metadata only, never contents: literal directory nodes, no subpath form.
  [[ "$output" != *"(allow file-read-metadata (subpath"* ]]
  [[ "$output" != *"(allow file-read* (literal \"$HOME\"))"* ]]
  # Nothing that is not an ancestor of a grant: a child of home is not one.
  [[ "$output" != *"(allow file-read-metadata (literal \"$HOME/Library\"))"* ]]
}

@test "dry-run: --strict ancestor metadata follows a granted home outside HOME" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  # A private harness home under its own root (the codemux --harness-home
  # shape): the walk must derive from the granted path, not from $HOME.
  local fake_home
  local granted_root
  local granted_home
  mkdir -p "$TEST_PROJECT/x1-fake-home"
  fake_home="$(realpath "$TEST_PROJECT/x1-fake-home")"
  granted_root="$(realpath "$(mktemp -d)")"
  track_cleanup "$granted_root"
  granted_home="$granted_root/outer/inner/harness-home"
  mkdir -p "$granted_home" "$granted_root/outer/other"
  local empty_config="$TEST_PROJECT/x1-empty-config2.yaml"
  : > "$empty_config"
  HOME="$fake_home" SCODE_CONFIG="$empty_config" run "$SCODE" --dry-run --strict \
    --allow "$granted_home" -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  local dir="$granted_home"
  while [[ "$dir" != "/" ]]; do
    dir="$(dirname "$dir")"
    [[ "$output" == *"(allow file-read-metadata (literal \"$dir\"))"* ]]
  done
  # HOME is granted metadata on its own even though nothing lies under it.
  [[ "$output" == *"(allow file-read-metadata (literal \"$fake_home\"))"* ]]
  # A sibling of the granted chain is not an ancestor of any grant.
  [[ "$output" != *"(allow file-read-metadata (literal \"$granted_root/outer/other\"))"* ]]
}

@test "macOS runtime: strict profile stats ancestors and runs sqlite in a granted harness home" {
  require_runtime_sandbox
  command -v sqlite3 >/dev/null 2>&1 || skip "sqlite3 not installed"
  local fake_home
  local project
  local sibling
  mkdir -p "$TEST_PROJECT/x1-runtime-home/.codex" \
    "$TEST_PROJECT/x1-runtime-workspace" "$TEST_PROJECT/x1-runtime-sibling"
  # Realpath every fixture: the profile emits resolved paths (/private/...),
  # so the sandboxed commands must name the same spellings.
  fake_home="$(realpath "$TEST_PROJECT/x1-runtime-home")"
  project="$(realpath "$TEST_PROJECT/x1-runtime-workspace")"
  sibling="$(realpath "$TEST_PROJECT/x1-runtime-sibling")"
  local empty_config="$TEST_PROJECT/x1-runtime-config.yaml"
  local raw_profile="$TEST_PROJECT/x1-profile-raw.txt"
  local profile="$TEST_PROJECT/x1-profile.sb"
  : > "$empty_config"
  echo "scode-x1-secret" > "$sibling/secret.txt"
  HOME="$fake_home" SCODE_CONFIG="$empty_config" "$SCODE" --dry-run --strict \
    -C "$project" -- codex > "$raw_profile" 2>/dev/null
  sed '/^# Command:/,$d' "$raw_profile" > "$profile"
  # The reported defect: stat of the home prefix is what Codex startup did.
  run /usr/bin/sandbox-exec -f "$profile" -- /usr/bin/stat "$fake_home"
  [ "$status" -eq 0 ]
  run /usr/bin/sandbox-exec -f "$profile" -- /usr/bin/sqlite3 "$fake_home/.codex/x1.sqlite" 'create table t(a);'
  [ "$status" -eq 0 ]
  [[ -f "$fake_home/.codex/x1.sqlite" ]]
  # Metadata on the home does not widen to its contents.
  run /usr/bin/sandbox-exec -f "$profile" -- /bin/ls "$fake_home"
  [ "$status" -ne 0 ]
  # An ungranted sibling directory stays unreadable.
  run /usr/bin/sandbox-exec -f "$profile" -- /bin/cat "$sibling/secret.txt"
  [ "$status" -ne 0 ]
  [[ "$output" != *"scode-x1-secret"* ]]
}

# ---------- Path sanitization ----------

@test "rejects --block path with newline" {
  local bad_path
  bad_path=$'/tmp/evil\npath'
  run "$SCODE" --dry-run --block "$bad_path" -C "$TEST_PROJECT" -- true
  [ "$status" -eq 1 ]
  [[ "$output" == *"invalid path"* ]]
}

@test "dry-run: --block escapes quotes in path" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  # A path with a double-quote should be escaped in the SBPL profile
  run "$SCODE" --dry-run --block '/tmp/has"quote' -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  # The profile should contain the escaped form: has\"quote
  [[ "$output" == *'has\"quote'* ]]
}

# ---------- Strict mode + blocked entries ----------

@test "dry-run: --strict honors --block" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  run "$SCODE" --dry-run --strict --block /tmp/strict-block -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  [[ "$output" == *"(deny default)"* ]]
  [[ "$output" == *"/tmp/strict-block"* ]]
  [[ "$output" == *"Blocked directories"* ]]
}

@test "dry-run: --strict with config blocked" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  local config_file="$TEST_PROJECT/strict-blocked.yaml"
  cat > "$config_file" <<'YAML'
strict: true
blocked:
  - /tmp/cfg-strict-block
YAML
  run "$SCODE" --dry-run --config "$config_file" -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  [[ "$output" == *"(deny default)"* ]]
  [[ "$output" == *"/tmp/cfg-strict-block"* ]]
}

# ---------- macOS: --strict --allow ----------

@test "dry-run: --strict --allow emits allow rule for specified dir" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  local allow_dir="$TEST_PROJECT/strict-allow-test"
  mkdir -p "$allow_dir"
  local real_dir
  real_dir="$(realpath "$allow_dir")"
  run "$SCODE" --dry-run --strict --allow "$allow_dir" -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  [[ "$output" == *"(deny default)"* ]]
  [[ "$output" == *"Explicitly allowed"* ]]
  [[ "$output" == *"${real_dir}"* ]]
}

@test "dry-run: --strict warns when --allow path is missing" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  local missing_allow="$TEST_PROJECT/missing-allow-dir"
  run "$SCODE" --dry-run --strict --allow "$missing_allow" -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  [[ "$output" == *"strict mode: allowed path does not exist"* ]]
  [[ "$output" == *"${missing_allow}"* ]]
}

@test "dry-run: --allow outside blocked parents emits no explicit allow section" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  local allow_dir="$TEST_PROJECT/safe-allow"
  mkdir -p "$allow_dir"
  run "$SCODE" --dry-run --allow "$allow_dir" -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  [[ "$output" != *"Explicitly allowed directories"* ]]
}

# ---------- macOS: project dir under blocked parent ----------

@test "dry-run: custom block covering project fails closed" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  # Create a project inside a blocked parent
  local blocked_parent="$TEST_PROJECT/blocked-parent"
  local project="$blocked_parent/myproject"
  mkdir -p "$project"
  local real_project
  real_project="$(realpath "$project")"
  run "$SCODE" --dry-run --block "$blocked_parent" -C "$project" -- true
  [ "$status" -ne 0 ]
  [[ "$output" == *"custom block covers the project directory"* ]]
}

@test "dry-run: --ro does not weaken custom block covering project" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  local blocked_parent="$TEST_PROJECT/blocked-parent-ro"
  local project="$blocked_parent/myproject"
  mkdir -p "$project"
  local real_project
  real_project="$(realpath "$project")"
  run "$SCODE" --dry-run --ro --block "$blocked_parent" -C "$project" -- true
  [ "$status" -ne 0 ]
  [[ "$output" == *"custom block covers the project directory"* ]]
}

@test "dry-run: project dir NOT under blocked parent emits no override" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  run dry_run_cmd true
  [ "$status" -eq 0 ]
  [[ "$output" != *"override blocked parent"* ]]
}

# ---------- SBPL escaping: backslash in path ----------

@test "dry-run: --block escapes backslash in path" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  run "$SCODE" --dry-run --block '/tmp/has\backslash' -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  # The profile should contain the escaped form: has\\backslash
  [[ "$output" == *'has\\backslash'* ]]
}

# ---------- Dry-run: sandbox environment display ----------

@test "dry-run: shows sandbox environment variables" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  run dry_run_cmd true
  [ "$status" -eq 0 ]
  [[ "$output" == *"Sandbox environment:"* ]]
  [[ "$output" == *"SCODE_SANDBOXED=1"* ]]
  [[ "$output" == *"ELECTRON_DISABLE_SANDBOX=1"* ]]
  [[ "$output" == *"CHROMIUM_FLAGS="* ]]
}

# ---------- Privilege escalation: doas/pkexec ----------

@test "dry-run: blocks doas and pkexec" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  run dry_run_cmd true
  [ "$status" -eq 0 ]
  [[ "$output" == *"doas"* ]]
  [[ "$output" == *"pkexec"* ]]
}

# ---------- macOS runtime: --cwd ----------

@test "macOS runtime: -C sets working directory for command" {
  require_runtime_sandbox
  local alt_dir="$TEST_PROJECT/alt-cwd"
  mkdir -p "$alt_dir"
  local real_alt
  real_alt="$(realpath "$alt_dir")"
  local val
  val=$("$SCODE" -C "$alt_dir" -- pwd 2>/dev/null)
  [[ "$val" == "$real_alt" ]]
}

# ---------- P1 regression: strict mode allow/deny ordering ----------

@test "dry-run: default mode --allow child of blocked parent emits allow AFTER deny" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  local blocked_dir="$TEST_PROJECT/blocked-parent-default"
  local allow_dir="$TEST_PROJECT/blocked-parent-default/child"
  mkdir -p "$allow_dir"
  run "$SCODE" --dry-run --block "$blocked_dir" --allow "$allow_dir" -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  local deny_pos allow_pos
  deny_pos=$(echo "$output" | grep -n "Blocked directories" | head -1 | cut -d: -f1)
  allow_pos=$(echo "$output" | grep -n "Explicitly allowed" | head -1 | cut -d: -f1)
  [ -n "$deny_pos" ]
  [ -n "$allow_pos" ]
  [ "$deny_pos" -lt "$allow_pos" ]
}

@test "dry-run: --strict --allow child of blocked parent emits allow AFTER deny" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  local blocked_dir="$TEST_PROJECT/blocked-parent"
  local allow_dir="$TEST_PROJECT/blocked-parent/child"
  mkdir -p "$allow_dir"
  run "$SCODE" --dry-run --strict --block "$blocked_dir" --allow "$allow_dir" -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  # The allow rule must appear AFTER the deny rule so it wins (later rules win)
  local deny_pos allow_pos
  deny_pos=$(echo "$output" | grep -n "Blocked directories" | head -1 | cut -d: -f1)
  allow_pos=$(echo "$output" | grep -n "Explicitly allowed" | head -1 | cut -d: -f1)
  [ -n "$deny_pos" ]
  [ -n "$allow_pos" ]
  [ "$deny_pos" -lt "$allow_pos" ]
}

@test "dry-run: --strict blocked dirs appear before harness auto-allow" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  local blocked_dir="$TEST_PROJECT/blocked-strict-order"
  mkdir -p "$blocked_dir"
  run "$SCODE" --dry-run --strict --block "$blocked_dir" -C "$TEST_PROJECT" -- claude
  [ "$status" -eq 0 ]
  # Blocked must precede any harness auto-allowed section
  if [[ "$output" == *"Harness auto-allowed"* ]]; then
    local deny_pos harness_pos
    deny_pos=$(echo "$output" | grep -n "Blocked directories" | head -1 | cut -d: -f1)
    harness_pos=$(echo "$output" | grep -n "Harness auto-allowed" | head -1 | cut -d: -f1)
    [ "$deny_pos" -lt "$harness_pos" ]
  fi
}

# ---------- Privilege escalation prevention regression ----------

@test "dry-run: privilege escalation uses regex not literal" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  run "$SCODE" --dry-run -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  # Should use regex pattern instead of literal paths
  [[ "$output" == *'(deny process-exec (regex'* ]]
  [[ "$output" == *"sudo"* ]]
  [[ "$output" == *"pkexec"* ]]
  # Should NOT have the old literal form
  [[ "$output" != *'(deny process-exec (literal "/usr/bin/sudo"))'* ]]
}

@test "dry-run strict: privilege escalation uses regex" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  run "$SCODE" --dry-run --strict -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  [[ "$output" == *'(deny process-exec (regex'* ]]
  [[ "$output" != *'(deny process-exec (literal "/usr/bin/sudo"))'* ]]
}

@test "dry-run: sandbox-exec uses -- separator before command" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  run "$SCODE" --dry-run -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  [[ "$output" == *"# Command: true"* ]]
}

# ---------- Fix 3: CLI --block skips command-binary auto-allow ----------

@test "dry-run: CLI --block prevents command-binary auto-allow" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  local blocked_dir="$TEST_PROJECT/blocked-bin"
  mkdir -p "$blocked_dir"
  local fake_tool="$blocked_dir/mytool"
  printf '#!/bin/bash\ntrue\n' > "$fake_tool"
  chmod +x "$fake_tool"
  run "$SCODE" --dry-run --block "$blocked_dir" -C "$TEST_PROJECT" -- "$fake_tool"
  [ "$status" -eq 0 ]
  # Should NOT contain auto-allow for the binary
  [[ "$output" != *"Command binary (auto-allow"* ]]
}

@test "dry-run: config block prevents command-binary auto-allow" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  local blocked_dir="$TEST_PROJECT/config-blocked-bin"
  mkdir -p "$blocked_dir"
  local fake_tool="$blocked_dir/mytool"
  printf '#!/bin/bash\ntrue\n' > "$fake_tool"
  chmod +x "$fake_tool"
  local config_file="$TEST_PROJECT/block-config-autoallow.yaml"
  printf 'blocked:\n  - %s\n' "$blocked_dir" > "$config_file"
  run "$SCODE" --dry-run --config "$config_file" -C "$TEST_PROJECT" -- "$fake_tool"
  [ "$status" -eq 0 ]
  [[ "$output" != *"Command binary (auto-allow"* ]]
}

# ---------- Fix 10: --block subdir inside project under blocked parent ----------

@test "dry-run: --block on project subdir remains denied" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  local blocked_parent="/tmp/scode-fix10-parent-$$"
  track_cleanup "$blocked_parent"
  local project_dir="$blocked_parent/myproject"
  local secret_dir="$project_dir/secrets"
  mkdir -p "$secret_dir"
  run "$SCODE" --dry-run --block "$secret_dir" -C "$project_dir" -- true
  [ "$status" -eq 0 ]
  # The profile should re-deny the secrets subdir after the project allow
  [[ "$output" == *"(deny file-read* file-write* process-exec"* ]]
  [[ "$output" == *"secrets"* ]]
}

@test "runtime: --block on project subdir blocks access" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  require_runtime_sandbox
  local blocked_parent="/tmp/scode-fix10-rt-$$"
  track_cleanup "$blocked_parent"
  local project_dir="$blocked_parent/myproject"
  local secret_dir="$project_dir/secrets"
  mkdir -p "$secret_dir"
  echo "topsecret" > "$secret_dir/key.txt"
  # The command should fail to read the secret file
  run "$SCODE" --block "$secret_dir" -C "$project_dir" -- cat secrets/key.txt
  [ "$status" -ne 0 ]
  [[ "$output" != *"topsecret"* ]]
}

# ---------- P1: --block denies process-exec (not just file-read/write) ----------

@test "dry-run: --block includes process-exec in deny rule" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  run "$SCODE" --dry-run --block /tmp/exec-block-test -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  [[ "$output" == *"(deny file-read* file-write* process-exec"* ]]
  [[ "$output" == *"/tmp/exec-block-test"* ]]
}

@test "dry-run: --strict --block includes process-exec in deny rule" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  run "$SCODE" --dry-run --strict --block /tmp/exec-block-strict -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  [[ "$output" == *"(deny file-read* file-write* process-exec"* ]]
  [[ "$output" == *"/tmp/exec-block-strict"* ]]
}

@test "dry-run: --strict --allow includes process-exec in allow rule" {
  [[ "$(uname -s)" != "Darwin" ]] && skip "macOS only"
  local allow_dir="$TEST_PROJECT/exec-allow-strict"
  mkdir -p "$allow_dir"
  run "$SCODE" --dry-run --strict --allow "$allow_dir" -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  [[ "$output" == *"(allow file-read* file-write* process-exec"* ]]
}

@test "runtime: --block prevents execution of blocked binary" {
  require_runtime_sandbox
  local blocked_dir="/tmp/scode-exec-block-$$"
  track_cleanup "$blocked_dir"
  mkdir -p "$blocked_dir"
  local fake_script="$blocked_dir/blocked-script.sh"
  printf '#!/bin/bash\necho SHOULD_NOT_PRINT\n' > "$fake_script"
  chmod +x "$fake_script"
  run "$SCODE" --block "$blocked_dir" -C "$TEST_PROJECT" -- "$fake_script"
  [ "$status" -ne 0 ]
  [[ "$output" != *"SHOULD_NOT_PRINT"* ]]
}

@test "runtime: --strict --block prevents execution of blocked binary" {
  require_runtime_sandbox
  local blocked_dir="/tmp/scode-exec-block-strict-$$"
  track_cleanup "$blocked_dir"
  mkdir -p "$blocked_dir"
  local fake_script="$blocked_dir/blocked-script.sh"
  printf '#!/bin/bash\necho SHOULD_NOT_PRINT\n' > "$fake_script"
  chmod +x "$fake_script"
  run "$SCODE" --strict --block "$blocked_dir" -C "$TEST_PROJECT" -- "$fake_script"
  [ "$status" -ne 0 ]
  [[ "$output" != *"SHOULD_NOT_PRINT"* ]]
}

@test "runtime: --block denies exec of binary under blocked path via bash -c" {
  require_runtime_sandbox
  local blocked_dir="/tmp/scode-exec-bash-$$"
  track_cleanup "$blocked_dir"
  mkdir -p "$blocked_dir"
  local fake_script="$blocked_dir/inner.sh"
  printf '#!/bin/bash\necho SHOULD_NOT_PRINT\n' > "$fake_script"
  chmod +x "$fake_script"
  # Execute via bash -c to test that the sandbox blocks the inner exec
  run "$SCODE" --block "$blocked_dir" -C "$TEST_PROJECT" -- bash -c "$fake_script"
  [ "$status" -ne 0 ]
  [[ "$output" != *"SHOULD_NOT_PRINT"* ]]
}

@test "runtime: a directory above a blocked path cannot be renamed to reopen it" {
  # Review of 2026-12-30: with a writable home, `mv ~/.config ~/x` gave the
  # blocked file a name that no rule covered.
  require_runtime_sandbox
  [[ "$(uname -s)" == "Darwin" ]] || skip "macOS only"
  local probe="$TEST_PROJECT/rename-probe.sh" mode
  mkdir -p "$TEST_PROJECT/a/b" "$TEST_PROJECT/free/sub"
  printf 'synthetic\n' > "$TEST_PROJECT/a/b/token"
  ln -s a "$TEST_PROJECT/link"
  cat > "$probe" <<'SH'
#!/bin/sh
cd "$1" || exit 1
mv a c 2>/dev/null && echo RENAMED-TOP
mv a/b a/d 2>/dev/null && echo RENAMED-PARENT
cat a/b/token c/b/token a/d/token 2>/dev/null
: > a/written && : > a/b/written && echo WRITE-BESIDE-OK
mv a/written a/moved && mv free/sub free/new && rm -r free && echo OTHER-RENAMES-OK
echo DONE
SH
  chmod +x "$probe"
  for mode in "--block $TEST_PROJECT/a/b/token" "--block $TEST_PROJECT/link/b/token" \
      "--strict --block $TEST_PROJECT/a/b/token"; do
    mkdir -p "$TEST_PROJECT/free/sub"
    # shellcheck disable=SC2086
    run "$SCODE" $mode -C "$TEST_PROJECT" -- "$probe" "$TEST_PROJECT"
    echo "$mode: $output"
    [[ "$output" == *"DONE"* ]]
    [[ "$output" != *"RENAMED-"* ]]
    [[ "$output" != *"synthetic"* ]]
    [[ "$output" == *"WRITE-BESIDE-OK"* ]]
    [[ "$output" == *"OTHER-RENAMES-OK"* ]]
  done
  [ -f "$TEST_PROJECT/a/b/token" ]
}

@test "runtime: a block with nothing at its path keeps its directories removable" {
  # Review of 2026-12-30: the rule above stopped a build from removing its own
  # directory, and from replacing a regular file that a blocked path ran through.
  require_runtime_sandbox
  [[ "$(uname -s)" == "Darwin" ]] || skip "macOS only"
  mkdir "$TEST_PROJECT/dist"
  printf 'old\n' > "$TEST_PROJECT/settings"
  run "$SCODE" --block "$TEST_PROJECT/dist/none" --block "$TEST_PROJECT/settings/none" \
    --block "$TEST_PROJECT/new/none" -C "$TEST_PROJECT" -- /bin/sh -c \
    'rm -r dist && printf "new\n" > s2 && mv s2 settings && mkdir new && mv new n2 && rm -r n2 && echo ALL-OK'
  echo "$output"
  [[ "$output" == *"ALL-OK"* ]]
  [ "$(cat "$TEST_PROJECT/settings")" = new ]
}
