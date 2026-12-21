#!/usr/bin/env bash
# Run the acquired workflow-cli with this run's isolated headless settings.
set -u

if [ -z "${E2E_TMP:-}" ]; then
  printf 'FAIL: E2E_TMP must name the platform E2E run directory\n' >&2
  exit 1
fi

CLI_BINARY="$E2E_TMP/bin/drycc"
if [ ! -x "$CLI_BINARY" ]; then
  printf 'FAIL: CLI binary is missing or not executable: %s\n' "$CLI_BINARY" >&2
  exit 1
fi

for name in DRYCC_ENDPOINT DRYCC_TOKEN; do
  if [ -z "${!name:-}" ]; then
    printf 'FAIL: %s must be set before using the CLI\n' "$name" >&2
    exit 1
  fi
done

LANG=C
LC_ALL=C
DRYCC_PROFILE="$E2E_TMP/client.json"
export LANG LC_ALL DRYCC_PROFILE DRYCC_ENDPOINT DRYCC_TOKEN
if [ -n "${DRYCC_WORKSPACE:-}" ]; then
  export DRYCC_WORKSPACE
fi
# The platform certificate is the CLI's trust anchor; the harness writes it on
# every platform_cli_endpoint call because upgrades can re-issue it.
if [ -n "${DRYCC_CA_CERT:-}" ]; then
  export DRYCC_CA_CERT
fi

exec "$CLI_BINARY" "$@"
