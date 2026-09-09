#!/usr/bin/env bash
# Sourced by test.sh. All lookup, prompting and installation are local fixtures.
# shellcheck disable=SC2034,SC2154
(
  # shellcheck source=bin/codex-devpod
  source "$subject"
  initialize_program

  check_policy() (
    local mode=$1 existing=$2 available=$3 answer=$4 expected=$5 calls=$6
    local events=$test_root/update-events
    initialize_options
    sync_mode=$mode
    desired_version=''
    preflight_remote_codex=/container/codex
    preflight_remote_version=$existing
    preflight_remote_os=Linux preflight_remote_arch=x86_64
    preflight_cached_codex='' preflight_cached_version='' preflight_cached_hash=''
    preflight_legacy_codex='' preflight_legacy_version='' preflight_legacy_hash=''
    preflight_portable_codex='' preflight_portable_version='' preflight_portable_hash=''
    : >"$events"
    check_release() {
      printf '%s\n' lookup >>"$events"
      latest_version=$available
      [[ -n $available ]]
    }
    confirm_codex_update() {
      printf '%s\n' prompt >>"$events"
      [[ $answer == yes || $answer == fail ]]
    }
    sync_host_codex() {
      printf '%s\n' install >>"$events"
      [[ $answer != fail ]] || return 1
      SYNCED_REMOTE_CODEX=/cache/codex
      SYNCED_REMOTE_VERSION=$available
    }
    select_remote_codex
    [[ $remote_version == "$expected" ]] || fail "wrong version for update policy: $mode/$answer"
    [[ $(tr '\n' ' ' <"$events") == "$calls" ]] || fail "unexpected actions for update policy: $mode/$answer"
  )

  check_policy auto 'codex-cli 9.9.9' 'codex-cli 10.0.0' no 'codex-cli 9.9.9' 'lookup prompt '
  check_policy auto 'codex-cli 9.9.9' 'codex-cli 10.0.0' yes 'codex-cli 10.0.0' 'lookup prompt install '
  check_policy auto 'codex-cli 9.9.9' 'codex-cli 10.0.0' fail 'codex-cli 9.9.9' 'lookup prompt install '
  check_policy always 'codex-cli 9.9.9' 'codex-cli 10.0.0' no 'codex-cli 10.0.0' 'lookup install '
  check_policy never 'codex-cli 9.9.9' 'codex-cli 10.0.0' yes 'codex-cli 9.9.9' ''
  check_policy auto 'codex-cli 10.0.0' 'codex-cli 10.0.0' no 'codex-cli 10.0.0' 'lookup '
  check_policy auto 'codex-cli 11.0.0-alpha.1' 'codex-cli 10.0.0' no 'codex-cli 11.0.0-alpha.1' 'lookup '
  check_policy auto 'codex-cli 10.0.0-alpha.1' 'codex-cli 10.0.0' yes 'codex-cli 10.0.0' 'lookup prompt install '
  check_policy auto 'codex-cli 9.9.9' '' no 'codex-cli 9.9.9' 'lookup '
  check_policy auto '' 'codex-cli 10.0.0' no 'codex-cli 10.0.0' 'lookup install '
  printf '%s\n' 'Update selection regressions passed.'
)
