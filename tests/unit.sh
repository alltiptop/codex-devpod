#!/usr/bin/env bash
# Sourced by test.sh; exercise local decisions without SSH or listeners.
# shellcheck disable=SC2034 # Fixture state is consumed by sourced functions.
# shellcheck disable=SC2154 # subject and test_root come from test.sh.
(
  options_before=$(set +o)
  traps_before=$(trap -p)
  umask_before=$(umask)
  workspace='source-sentinel'
  # shellcheck source=bin/codex-devpod
  source "$subject"
  # shellcheck source=bin/codex-devpod
  source "$subject"
  [[ $(set +o) == "$options_before" ]] || fail 'sourcing changed shell options'
  [[ $(trap -p) == "$traps_before" ]] || fail 'sourcing changed traps'
  [[ $(umask) == "$umask_before" ]] || fail 'sourcing changed umask'
  [[ $workspace == source-sentinel ]] || fail 'sourcing initialized runtime state'
  initialize_program
  initialize_options

  check_jsonc() {
    local expected_status=$1 expected=$2 document=$3 actual status=0
    # Bash 3.2 otherwise fires the inherited ERR trap for expected parse errors.
    actual=$(jsonc_string_property /dev/stdin workspaceFolder <<<"$document" || exit "$?") || status=$?
    [[ $status -eq $expected_status && $actual == "$expected" ]] ||
      fail "JSONC status $status/value '$actual'; expected $expected_status/'$expected' for $document"
  }
  check_jsonc 0 /workspace '{"customizations":{"example":{"workspaceFolder":"/wrong"}},"workspaceFolder":"/workspace"}'
  check_jsonc 0 /workspace '{"name":"\u0041","workspaceFolder":"/workspace"}'
  check_jsonc 0 /workspace '{"nested":[{"workspaceFolder":"/wrong"}],"workspace\u0046older":"/workspace"}'
  check_jsonc 0 '/é/中/🚀' '{"workspaceFolder":"/\u00e9/\u4e2d/\ud83d\ude80"}'
  check_jsonc 0 '/a"b\c' '{"workspaceFolder":"/a\"b\\c"}'
  check_jsonc 0 '/a//b/*c*/' '{/* comment */"workspaceFolder":"/a//b/*c*/",// comment
    "values":[true,false,null,-1.5e+2,],}'
  check_jsonc 0 /last '{"workspaceFolder":"/first","workspaceFolder":"/last"}'
  check_jsonc 3 '' '{"nested":{"workspaceFolder":"/wrong"}}'
  check_jsonc 3 '' '{}'
  for document in \
    '{"workspaceFolder":42}' \
    '{"workspaceFolder":"/ok","broken":}' \
    '{"workspaceFolder":"/ok"} trailing' \
    '{"workspaceFolder":"/ok" /* unclosed' \
    '{"workspaceFolder":"/\u0000"}' \
    '{"workspaceFolder":"/\uD800"}' \
    '{"workspaceFolder":"/\uDC00"}' \
    '{"workspaceFolder":"/\uD800\u0041"}' \
    '{"workspaceFolder":"/\u00xz"}' \
    '{"workspaceFolder":"/bad\q"}' \
    '{"broken":[1 2]}' \
    '[{"workspaceFolder":"/wrong"}]'; do
    check_jsonc 2 '' "$document"
  done

  check_selection() (
    local expected=$1
    shift
    CODEX_DEVPOD_VERSION=rust-v8.8.8
    # Each case has independent option defaults and preflight state.
    initialize_options
    parse_options "$@" demo-workspace
    validate_options
    host_version='codex-cli 9.9.9'
    preflight_remote_codex=/remote/bin/codex
    preflight_remote_version=$host_version
    preflight_cached_codex='' preflight_cached_version='' preflight_cached_hash=''
    preflight_legacy_codex='' preflight_legacy_version='' preflight_legacy_hash=''
    preflight_portable_codex='' preflight_portable_version='' preflight_portable_hash=''
    check_release() { latest_version='codex-cli 9.9.9'; }
    select_remote_codex
    [[ $remote_codex == /remote/bin/codex && $remote_version == "$expected" ]] || fail 'wrong selection'
  )
  check_selection 'codex-cli 9.9.9' --version=latest
  check_selection 'codex-cli 9.9.9' --version=9.9.9 --sync=never
  check_selection 'codex-cli 9.9.9' --version=rust-v9.9.9 --remote-codex /remote/bin/codex --sync=always
  for argument in --sync=never --remote-codex=/remote/bin/codex; do
    if check_selection '' "$argument" >"$test_root/selection.log" 2>&1; then
      fail 'pinned version mismatch was accepted'
    fi
    assert_contains "$test_root/selection.log" 'does not match --version=rust-v8.8.8'
  done
  check_version_comparison() {
    local expected_status=$1 left=$2 right=$3 status=0
    version_is_newer "$left" "$right" || status=$?
    [[ $status -eq $expected_status ]] ||
      fail "version comparison '$left' > '$right' returned $status; expected $expected_status"
  }
  check_version_comparison 0 'codex-cli 0.154.0' 'codex-cli 0.153.9'
  check_version_comparison 0 'codex-cli 0.154.10' 'codex-cli 0.154.9'
  check_version_comparison 0 'codex-cli 0.154.0' 'codex-cli 0.154.0-alpha.9'
  check_version_comparison 0 'codex-cli 0.154.0-beta' 'codex-cli 0.154.0-alpha'
  check_version_comparison 0 'codex-cli 0.154.0-beta.10' 'codex-cli 0.154.0-beta.2'
  check_version_comparison 1 'codex-cli 0.153.9' 'codex-cli 0.154.0'
  check_version_comparison 1 'codex-cli 0.154.0' 'codex-cli 0.154.0'
  check_version_comparison 1 'codex-cli 0.154.0-alpha.9' 'codex-cli 0.154.0'
  for version in '0.154' '0.154.0-' '0.154.0-alpha.' '0.154.0-gamma' '0x154x0'; do
    check_version_comparison 1 "codex-cli $version" 'codex-cli 0.154.0'
    check_version_comparison 1 'codex-cli 0.154.0' "codex-cli $version"
  done
  printf '%s\n' 'Local parser, sourceability, and selection regressions passed.'
)
