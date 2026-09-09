#!/usr/bin/env bash
set -euo pipefail

project_root=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=bin/codex-devpod
source "$project_root/bin/codex-devpod"
initialize_program
initialize_options

script_dir=$(mktemp -d "${TMPDIR:-/tmp}/codex-devpod-scripts.XXXXXX")
trap 'rm -rf "$script_dir"' EXIT

# Exercise serialization of shell metacharacters as data, without execution.
# shellcheck disable=SC2016,SC2034
remote_cache="/tmp/cache with spaces/quote'/"'$literal;value'
host_version_slug=codex-cli_0.0.0
remote_preflight_script >"$script_dir/preflight.sh"
requested_remote_codex="$remote_cache/codex"
sync_mode=never
remote_preflight_script >"$script_dir/explicit.sh"
remote_upload_script "$remote_cache/bin" checksum 'codex-cli 0.0.0' portable target 'gzip -dc' >"$script_dir/upload.sh"
host_compatibility_script $'dynamic\nchecksum\t/lib/example.so' >"$script_dir/compatibility.sh"

for script in "$script_dir"/*.sh; do
  /bin/sh -n "$script"
done
if command -v shellcheck >/dev/null 2>&1; then
  shellcheck -s sh "$script_dir"/*.sh
fi
