#!/bin/sh
# Shared helpers for the mock CLIs used by the test suite.
#
# The mocks reproduce the *verified* output shapes of the real CLIs (see
# docs/implementation-roadmap.md) so the adapters are exercised exactly as
# they would be in production, without network access or credentials.

FIXTURE_ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)

fixture() {
  printf '%s/json/%s' "$FIXTURE_ROOT" "$1"
}

# Escape stdin as a JSON string body (no surrounding quotes).
json_escape() {
  sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/\r//g' \
    | awk 'BEGIN { ORS = "" } { printf "%s", $0; printf "\\n" }'
}

# Flush stdin so the parent's writer never blocks on a full pipe.
drain_stdin() {
  cat >/dev/null 2>&1 || true
}

mock_delay() {
  if [ -n "${MOCK_DELAY:-}" ]; then
    sleep "$MOCK_DELAY"
  fi
}
