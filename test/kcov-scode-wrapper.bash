#!/bin/bash
set -euo pipefail

: "${SCODE_COVERAGE_TARGET:?missing SCODE_COVERAGE_TARGET}"
: "${SCODE_COVERAGE_DIR:?missing SCODE_COVERAGE_DIR}"
: "${SCODE_KCOV_BINARY:?missing SCODE_KCOV_BINARY}"

# On Linux the default method reads a trace of every command. A traced string
# of several lines, such as a part of the profile, then ends up in scode's own
# output. The DEBUG method reports only the line numbers.
method=()
[[ "$(uname -s)" != Linux ]] || method=(--bash-method=DEBUG)

exec "$SCODE_KCOV_BINARY" \
  ${method[@]+"${method[@]}"} \
  --include-path="$SCODE_COVERAGE_TARGET" \
  --exclude-region='SCODE_COVERAGE_EXCLUDE_START:SCODE_COVERAGE_EXCLUDE_END' \
  "$SCODE_COVERAGE_DIR" \
  "$SCODE_COVERAGE_TARGET" \
  "$@"
