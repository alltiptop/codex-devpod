#!/usr/bin/env bash
# Sourced by test.sh. No real containers, packages, or sandbox changes.
# shellcheck disable=SC2034,SC2154
(
  # shellcheck source=bin/codex-devpod
  source "$subject"
  initialize_program
  initialize_options
  fixture="$test_root/sandbox"
  mkdir -p "$fixture"
  host_version_slug=codex-cli_9.9.9
  requested_remote_codex="$fixture/missing-codex"
  remote_preflight_script >"$fixture/preflight.sh"
  cat >"$fixture/uname" <<'SH'
#!/bin/sh
case "$1" in -s) echo "${SANDBOX_TEST_OS:-Linux}" ;; -m) echo x86_64 ;; esac
SH
  chmod +x "$fixture/uname"

  # An isolated PATH ensures detection uses the simulated container's tools.
  choose_missing_bwrap_mode() { printf '%s\n' exit; }
  check_manager() {
    local manager=$1 expected=$2 directory output
    directory="$fixture/$manager"
    mkdir -p "$directory"
    ln -s "$fixture/uname" "$directory/uname"
    printf '#!/bin/sh\necho unexpected-package-execution >&2\nexit 99\n' >"$directory/$manager"
    chmod +x "$directory/$manager"
    output=$(PATH="$directory" XDG_CACHE_HOME="$fixture/cache" /bin/sh "$fixture/preflight.sh")
    preflight_remote_os=$(tagged_value "$output" '__CODEX_DEVPOD_PREFLIGHT_OS__')
    preflight_remote_bwrap=$(tagged_value "$output" '__CODEX_DEVPOD_PREFLIGHT_BWRAP__')
    preflight_package_manager=$(tagged_value "$output" '__CODEX_DEVPOD_PREFLIGHT_PACKAGE_MANAGER__')
    [[ $preflight_remote_bwrap == no ]] || fail 'missing container bwrap was not detected'
    if [[ $manager == unknown ]]; then
      [[ -z $preflight_package_manager ]] || fail 'host package manager leaked into container detection'
    else
      [[ $preflight_package_manager == "$manager" ]] || fail 'wrong container package manager'
    fi
    (configure_remote_sandbox) >"$directory/menu.log" 2>&1
    assert_contains "$directory/menu.log" "$expected"
    assert_not_contains "$directory/menu.log" 'unexpected-package-execution'
  }
  check_manager apk 'RUN apk add --no-cache bubblewrap'
  check_manager apt-get 'RUN apt-get update && apt-get install -y bubblewrap'
  check_manager apt 'RUN apt update && apt install -y bubblewrap'
  check_manager dnf 'RUN dnf install -y bubblewrap'
  check_manager microdnf 'RUN microdnf install -y bubblewrap'
  check_manager yum 'RUN yum install -y bubblewrap'
  check_manager unknown 'package manager not detected'

  # A present bwrap is only discovered; its fixture must never be executed.
  ln -s "$fixture/unknown/unknown" "$fixture/unknown/bwrap"
  output=$(PATH="$fixture/unknown" XDG_CACHE_HOME="$fixture/cache" /bin/sh "$fixture/preflight.sh")
  preflight_remote_bwrap=$(tagged_value "$output" '__CODEX_DEVPOD_PREFLIGHT_BWRAP__')
  [[ $preflight_remote_bwrap == yes ]] || fail 'existing bwrap was not detected'
  [[ -z $(tagged_value "$output" '__CODEX_DEVPOD_PREFLIGHT_PACKAGE_MANAGER__') ]] || fail 'package manager checked with bwrap present'
  configure_remote_sandbox >"$fixture/present.log" 2>&1
  [[ ! -s $fixture/present.log && $codex_arg_count -eq 0 ]] || fail 'existing bwrap changed the sandbox'

  output=$(PATH="$fixture/apk" SANDBOX_TEST_OS=Darwin XDG_CACHE_HOME="$fixture/cache" /bin/sh "$fixture/preflight.sh")
  preflight_remote_os=$(tagged_value "$output" '__CODEX_DEVPOD_PREFLIGHT_OS__')
  preflight_remote_bwrap=$(tagged_value "$output" '__CODEX_DEVPOD_PREFLIGHT_BWRAP__')
  [[ -z $preflight_remote_bwrap ]] || fail 'non-Linux target checked for bwrap'
  configure_remote_sandbox >"$fixture/darwin.log" 2>&1
  [[ ! -s $fixture/darwin.log && $codex_arg_count -eq 0 ]] || fail 'non-Linux target changed the sandbox'

  # Bash 3.2 with nounset must accept a menu choice with no forwarded arguments.
  for mode in danger-full-access read-only; do
    codex_args=()
    codex_arg_count=0
    set_codex_sandbox_mode "$mode"
    [[ ${codex_args[0]} == --sandbox && ${codex_args[1]} == "$mode" ]] || fail 'empty arguments lost the sandbox mode'
    if [[ $mode == read-only ]]; then
      [[ $codex_arg_count -eq 4 && ${codex_args[3]} == on-request ]] || fail 'empty arguments lost the approval policy'
    else
      [[ $codex_arg_count -eq 2 ]] || fail 'empty arguments gained extra options'
    fi
  done

  # The final CLI mode must win over conflicting flags, but preserve prompt data.
  codex_args=(resume session-id -sworkspace-write -anever --yolo --approve-for-me -- --sandbox=prompt-text)
  codex_arg_count=${#codex_args[@]}
  set_codex_sandbox_mode read-only
  [[ ${codex_args[*]} == '--sandbox read-only --ask-for-approval on-request resume session-id -- --sandbox=prompt-text' ]] || fail 'limited mode left conflicting flags or changed prompt data'
  codex_args=(--sandbox=read-only --ask-for-approval never --model example)
  codex_arg_count=${#codex_args[@]}
  set_codex_sandbox_mode danger-full-access
  [[ ${codex_args[*]} == '--sandbox danger-full-access --ask-for-approval never --model example' ]] || fail 'full mode changed the approval policy'

  # Real controlling-terminal input, followed by the actual TUI argument builder.
  printf '%s\n' untouched-stdin >"$fixture/input"
  cat >"$fixture/menu.sh" <<'SH'
#!/bin/bash
set -eu
source "$1"
initialize_program
initialize_options
exec 0<"$2"
preflight_remote_os=Linux
preflight_remote_bwrap=no
preflight_package_manager=apk
codex_args=(--sandbox workspace-write --ask-for-approval never --model test-model)
codex_arg_count=${#codex_args[@]}
configure_remote_sandbox
IFS= read -r remaining
[[ $remaining == untouched-stdin ]]
start_execution_transport() { :; }
start_app_server() { :; }
capture_codex() { printf 'tui-arg: %s\n' "$@"; }
host_codex=capture_codex
app_token=fixture-token
local_app_port=12345
remote_workdir=/workspace
run_codex
SH
  for answer in 1 '' 2 3 $'invalid\n1'; do
    menu_log="$fixture/menu.log"
    python3 "$stream_install_capture" "$answer" "$menu_log" "$fixture/menu.sh" "$BASH" "$fixture/menu.sh" "$subject" "$fixture/input"
    assert_contains "$menu_log" 'RUN apk add --no-cache bubblewrap'
    assert_contains "$menu_log" '1. Exit and install Bubblewrap'
    assert_contains "$menu_log" '2. Continue without Codex sandbox'
    assert_contains "$menu_log" '3. Continue with read-only sandbox'
    case "$answer" in
      2)
        assert_contains "$menu_log" 'tui-arg: danger-full-access'
        assert_contains "$menu_log" 'tui-arg: never'
        assert_contains "$menu_log" 'tui-arg: test-model'
        ;;
      3)
        assert_contains "$menu_log" 'tui-arg: read-only'
        assert_contains "$menu_log" 'tui-arg: on-request'
        assert_not_contains "$menu_log" 'tui-arg: never'
        ;;
      *)
        assert_contains "$menu_log" 'stopped; install Bubblewrap'
        assert_not_contains "$menu_log" 'tui-arg:'
        ;;
    esac
    assert_not_contains "$menu_log" 'tui-arg: workspace-write'
  done
  assert_contains "$menu_log" 'Enter 1, 2, or 3.'
  if python3 "$no_tty_capture" 2 "$fixture/no-tty.log" "$BASH" "$fixture/menu.sh" "$subject" "$fixture/input"; then
    fail 'missing bwrap without a terminal was accepted'
  fi
  assert_contains "$fixture/no-tty.log" 'an interactive terminal is required'
  assert_not_contains "$fixture/no-tty.log" 'tui-arg:'

  # The executable must stop before release lookup or transport startup.
  if PATH="$test_root/bin:$PATH" \
    MOCK_CODEX_LOG="$fixture/codex.log" MOCK_DEVPOD_LOG="$fixture/devpod.log" \
    MOCK_CURL_LOG="$fixture/curl.log" MOCK_REMOTE_OS=Linux MOCK_REMOTE_BWRAP=no \
    CODEX_DEVPOD_CODEX="$test_root/bin/codex" CODEX_DEVPOD_DEVPOD="$test_root/bin/devpod" \
    python3 "$no_tty_capture" 2 "$fixture/startup.log" "$subject" --workdir /workspace demo-workspace; then
    fail 'executable skipped the missing-bwrap menu'
  fi
  assert_contains "$fixture/startup.log" 'an interactive terminal is required'
  [[ ! -s $fixture/curl.log ]] || fail 'missing-bwrap cancellation fetched a release'
  assert_not_contains "$fixture/devpod.log" 'exec-server --listen'
  printf '%s\n' 'Bubblewrap detection and sandbox menu regressions passed.'
)
