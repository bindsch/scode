#!/usr/bin/env bats
load test_helper

# A blocked path can change between the moment scode looks at it and the
# moment bubblewrap mounts over it: launches that start together in a new home
# create the mount points of each other. The change is made at a fixed point
# here, so no test depends on timing.

# The mask for a path that CHANGE alters before command number STEP of
# append_bwrap_mask.
mask_with_change() {
  /bin/bash -c '
    set -uo pipefail
    source "$1"
    BWRAP_ARGS=() step=0 at="$2" change="$3" target="$4"
    set -T
    trap '\''[[ "${FUNCNAME[0]:-}" != append_bwrap_mask ]] || { step=$((step + 1)); [[ "$step" -ne "$at" ]] || eval "$change"; }'\'' DEBUG
    append_bwrap_mask "$target"
    trap - DEBUG
    echo "$step ${BWRAP_ARGS[*]}"
  ' _ "$TEST_PROJECT/functions" "$@"
}

@test "start race: a directory made while its mask is chosen gets a directory mask" {
  local target="$TEST_PROJECT/home/.config/BraveSoftware" at
  sed -n -e '/^parent_path_var() {/,/^}/p' -e '/^append_bwrap_mask() {/,/^}/p' "$SCODE_SOURCE" > "$TEST_PROJECT/functions"
  for at in 1 2 3 4 5 6 7 8; do
    rm -rf "$TEST_PROJECT/home"
    mkdir -p "${target%/*}"
    run mask_with_change "$at" 'mkdir "$target"' "$target"
    echo "$at: $output"
    [ "$status" -eq 0 ]
    [[ "$output" == *" --tmpfs $target" ]]
  done
  # The change came at the first commands, not after the last one.
  [ -d "$target" ] || [ "${output%% *}" -lt 8 ]
}

# A launcher whose engine runs CHANGE in HOME and then the real bubblewrap.
setup_race() {
  require_linux_bwrap
  RHOME="$(mktemp -d "$HOME/.scode-race.XXXXXX")"
  track_cleanup "$RHOME"
  mkdir -p "$RHOME/project" "$RHOME/tree" "$TEST_PROJECT/bin"
  cp -R "$BATS_TEST_DIRNAME/../lib" "$TEST_PROJECT/lib"
  printf '#!/bin/bash\n(cd "$HOME" && eval "$RACE_CHANGE") || exit 99\nexec /usr/bin/bwrap "$@"\n' > "$TEST_PROJECT/bin/engine"
  sed "s|SANDBOX_ENGINE=\"/usr/bin/bwrap\"|SANDBOX_ENGINE=\"$TEST_PROJECT/bin/engine\"|" "$SCODE_SOURCE" > "$TEST_PROJECT/scode"
  chmod +x "$TEST_PROJECT/bin/engine" "$TEST_PROJECT/scode"
  grep -q "$TEST_PROJECT/bin/engine" "$TEST_PROJECT/scode"
}

# race CHANGE FILE [OPTION...]: a launch that tries to read FILE.
race() {
  local change="$1" file="$2"
  shift 2
  # shellcheck disable=SC2016
  run env HOME="$RHOME" RACE_CHANGE="$change" "$TEST_PROJECT/scode" -C "${RACE_PROJECT:-$RHOME/project}" "$@" -- \
    /bin/sh -c 'echo started; cat "$1"' _ "$RHOME/$file"
  echo "$change: $status: $output"
  # The change happened, and its content did not reach the command.
  grep -rq SECRET "$RHOME"
  [[ "$output" != *SECRET* ]]
}

@test "start race: a blocked directory that appears before the mount is empty in the sandbox" {
  setup_race
  # The parent existed; bubblewrap accepts the new directory.
  race 'mkdir .ssh; echo SECRET > .ssh/key' .ssh/key
  [[ "$output" == *started* ]]
  # The parent appears too.
  race 'mkdir -p .config/gh; echo SECRET > .config/gh/hosts.yml' .config/gh/hosts.yml
  [[ "$output" == *started* ]]
  # The same inside a project in strict mode, a read-only project, and a
  # read-only grant.
  rm -rf "$RHOME/.config"
  RACE_PROJECT="$RHOME" race 'mkdir -p .config/gh; echo SECRET > .config/gh/hosts.yml' .config/gh/hosts.yml --strict
  [[ "$output" == *started* ]]
  race 'mkdir project/private; echo SECRET > project/private/key' project/private/key --ro --block "$RHOME/project/private"
  [[ "$output" == *started* ]]
  race 'mkdir tree/private; echo SECRET > tree/private/key' tree/private/key --allow-ro "$RHOME/tree" --block "$RHOME/tree/private"
  [[ "$output" == *started* ]]
}

@test "start race: a blocked path that changes its type before the mount stops the launch" {
  setup_race
  local case change file
  mkdir "$RHOME/.aws"
  echo x > "$RHOME/.npmrc"
  for case in \
    'echo SECRET > .netrc|.netrc' \
    'rmdir .aws; echo SECRET > .aws|.aws' \
    'rm .npmrc; mkdir .npmrc; echo SECRET > .npmrc/key|.npmrc/key' \
    'mkdir -p .config/rclone; echo SECRET > .config/rclone/rclone.conf|.config/rclone/rclone.conf'; do
    change="${case%|*}" file="${case##*|}"
    race "$change" "$file"
    [ "$status" -ne 0 ]
    [[ "$output" == *"bwrap: "* && "$output" != *started* ]]
    rm -rf "${RHOME:?}/${file%/key}"
  done
}

# bubblewrap 0.12 refuses to mount on such a link; 0.9 follows it and covers
# the directory. The command can read the content in neither case.
@test "start race: a blocked path that becomes a link to a directory is not readable" {
  setup_race
  mkdir -p "$RHOME/deep/a/b/c"
  race 'mkdir .config; echo SECRET > deep/a/b/c/key; ln -s "$HOME/deep/a/b/c" .config/gh' .config/gh/key
  if [[ "$output" == *started* ]]; then
    [[ "$output" == *"No such file or directory"* ]]
  else
    [ "$status" -ne 0 ]
    [[ "$output" == *"bwrap: "* ]]
  fi
}

@test "start race: directories that cannot be searched do not stop a launch" {
  setup_race
  mkdir "$RHOME/.local"
  echo x > "$RHOME/.cargo"
  chmod 000 "$RHOME/.local"
  run env HOME="$RHOME" RACE_CHANGE=true "$TEST_PROJECT/scode" -C "$RHOME/project" -- /bin/echo started
  chmod 700 "$RHOME/.local"
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *started* ]]
}

@test "start race: a missing block in a system tree of strict mode is decided at the mount" {
  local tree
  for tree in /usr /lib /bin; do [ -d "$tree" ] && [ ! -L "$tree" ] && break; done
  _SCODE_PLATFORM=linux run "$SCODE" --dry-run --strict --block "$tree/scode-missing" -C "$TEST_PROJECT" -- true
  [ "$status" -eq 0 ]
  [[ "$output" == *"--ro-bind-try $tree/scode-missing/../../proc/tty/ldisc $tree/scode-missing "* ]]
}
