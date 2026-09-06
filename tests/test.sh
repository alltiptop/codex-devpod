#!/usr/bin/env bash

set -euo pipefail

project_root=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
subject="$project_root/bin/codex-devpod"
installer="$project_root/install.sh"
test_root=$(mktemp -d "${TMPDIR:-/tmp}/codex-devpod-test.XXXXXX")
test_root=$(CDPATH= cd -- "$test_root" && pwd -P)

cleanup() {
  rm -rf "$test_root"
}
trap cleanup EXIT

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

assert_contains() {
  local file=$1
  local expected=$2
  grep -F -- "$expected" "$file" >/dev/null || fail "$file does not contain: $expected"
}

assert_not_contains() {
  local file=$1
  local unexpected=$2
  if grep -F -- "$unexpected" "$file" >/dev/null; then
    fail "$file unexpectedly contains: $unexpected"
  fi
}

free_port() {
  python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()'
}

bash -n "$subject"
sh -n "$installer"

if command -v ssh >/dev/null 2>&1; then
  ssh -G -F /dev/null codex-devpod.invalid >/dev/null 2>&1 || fail "host OpenSSH does not support config inspection"
fi

[[ $($subject --version) == "codex-devpod 0.1.0" ]] || fail "unexpected version output"
$subject --help | grep -F 'Run host-authenticated Codex' >/dev/null || fail "help output is missing"

if $subject --sync invalid demo >/dev/null 2>&1; then
  fail "invalid sync mode was accepted"
fi

mkdir -p "$test_root/bin"
listener="$test_root/listener.py"
codex_log="$test_root/codex.log"
devpod_log="$test_root/devpod.log"
ssh_log="$test_root/ssh.log"

cat >"$listener" <<'PY'
import socket
import sys

server = socket.socket()
server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
server.bind(("127.0.0.1", int(sys.argv[1])))
server.listen()
while True:
    connection, _ = server.accept()
    connection.close()
PY

cat >"$test_root/bin/codex" <<'MOCK_CODEX'
#!/usr/bin/env bash
set -eu

{
  printf 'codex'
  printf '\t%s' "$@"
  printf '\n'
} >>"$MOCK_CODEX_LOG"

case "${1:-}" in
  --version)
    printf '%s\n' 'mock warning before version' >&2
    printf '%s\n' 'codex-cli 9.9.9'
    ;;
  --help)
    printf '%s\n' '--remote <ADDR> --remote-auth-token-env <ENV_VAR>'
    ;;
  exec-server)
    if [[ ${2:-} == --help ]]; then
      printf '%s\n' '--listen <URL>'
    else
      exit 64
    fi
    ;;
  app-server)
    if [[ ${2:-} == --help ]]; then
      printf '%s\n' '--listen <URL> --code-mode-host <WS_URL> --ws-auth <MODE> --ws-token-file <PATH>'
      exit 0
    fi
    shift
    listen=''
    while (($# > 0)); do
      case "$1" in
        --listen)
          listen=$2
          shift 2
          ;;
        *) shift ;;
      esac
    done
    port=${listen##*:}
    exec python3 "$MOCK_LISTENER" "$port"
    ;;
  --remote)
    exit 0
    ;;
  *)
    exit 64
    ;;
esac
MOCK_CODEX

cat >"$test_root/bin/devpod" <<'MOCK_DEVPOD'
#!/usr/bin/env bash
set -eu

{
  printf 'devpod'
  printf '\t%s' "$@"
  printf '\n'
} >>"$MOCK_DEVPOD_LOG"
printf 'environment\t%s\t%s\t%s\t%s\t%s\t%s\n' \
  "${OPENAI_API_KEY:-}" \
  "${CODEX_API_KEY:-}" \
  "${CODEX_ACCESS_TOKEN:-}" \
  "${CODEX_REMOTE_TOKEN:-}" \
  "${OPENAI_IDENTITY_TOKEN_FILE:-}" \
  "${OPENAI_FEDERATION_RULE_ID:-}" >>"$MOCK_DEVPOD_LOG"

command_string=''
forward=''
workdir=''
while (($# > 0)); do
  case "$1" in
    --command)
      command_string=$2
      shift 2
      ;;
    --forward-ports)
      forward=$2
      shift 2
      ;;
    --workdir)
      workdir=$2
      shift 2
      ;;
    *) shift ;;
  esac
done

case "$command_string" in
  *'__CODEX_DEVPOD_WORKDIR__'*)
    printf '__CODEX_DEVPOD_WORKDIR__%s\n' "$workdir"
    ;;
  *'XDG_CACHE_HOME'*)
    printf '%s\n' '/tmp/mock-codex-devpod-cache'
    ;;
  *'__CODEX_DEVPOD_VERSION__'*)
    printf '%s\n' '__CODEX_DEVPOD_VERSION__codex-cli 9.9.9'
    ;;
  *'candidate='*)
    printf '%s\n' '/remote/bin/codex'
    ;;
  *'exec-server --listen'*)
    local_port=${forward%%:*}
    exec python3 "$MOCK_LISTENER" "$local_port"
    ;;
  *)
    printf 'mock devpod received an unexpected command: %s\n' "$command_string" >&2
    exit 65
    ;;
esac
MOCK_DEVPOD

cat >"$test_root/bin/ssh" <<'MOCK_SSH'
#!/usr/bin/env bash
set -eu

{
  printf 'ssh'
  printf '\t%s' "$@"
  printf '\n'
} >>"$MOCK_SSH_LOG"
printf 'environment\t%s\t%s\t%s\t%s\t%s\t%s\n' \
  "${OPENAI_API_KEY:-}" \
  "${CODEX_API_KEY:-}" \
  "${CODEX_ACCESS_TOKEN:-}" \
  "${CODEX_REMOTE_TOKEN:-}" \
  "${OPENAI_IDENTITY_TOKEN_FILE:-}" \
  "${OPENAI_FEDERATION_RULE_ID:-}" >>"$MOCK_SSH_LOG"

found_workspace=0
inspect_configuration=0
for argument in "$@"; do
  if [[ $argument == demo-workspace.devpod ]]; then
    found_workspace=1
  elif [[ $argument == -G ]]; then
    inspect_configuration=1
  fi
done
[[ $found_workspace == 1 && $inspect_configuration == 1 ]] || exit 255
printf '%s\n' 'proxycommand "/mock/devpod" ssh --stdio --context test-context --user node demo-workspace --workdir "/workspace"'
MOCK_SSH

chmod 0755 "$test_root/bin/codex" "$test_root/bin/devpod" "$test_root/bin/ssh"

local_exec_port=$(free_port)
local_app_port=$(free_port)
while [[ $local_app_port == "$local_exec_port" ]]; do
  local_app_port=$(free_port)
done
remote_exec_port=$(free_port)

secret_value='must-not-cross-the-devpod-boundary'
PATH="$test_root/bin:$PATH" \
MOCK_CODEX_LOG="$codex_log" \
MOCK_DEVPOD_LOG="$devpod_log" \
MOCK_SSH_LOG="$ssh_log" \
MOCK_LISTENER="$listener" \
OPENAI_API_KEY="$secret_value" \
CODEX_API_KEY="$secret_value" \
CODEX_ACCESS_TOKEN="$secret_value" \
CODEX_REMOTE_TOKEN="$secret_value" \
OPENAI_IDENTITY_TOKEN_FILE="$secret_value" \
OPENAI_FEDERATION_RULE_ID="$secret_value" \
CODEX_DEVPOD_CODEX="$test_root/bin/codex" \
CODEX_DEVPOD_DEVPOD="$test_root/bin/devpod" \
CODEX_DEVPOD_REMOTE_CODEX=/remote/bin/codex \
CODEX_DEVPOD_CONTEXT=test-context \
CODEX_DEVPOD_LOCAL_EXEC_PORT="$local_exec_port" \
CODEX_DEVPOD_LOCAL_APP_PORT="$local_app_port" \
CODEX_DEVPOD_REMOTE_EXEC_PORT="$remote_exec_port" \
CODEX_DEVPOD_TIMEOUT=5 \
"$subject" demo-workspace -- --model test-model

assert_contains "$devpod_log" '--context'
assert_contains "$devpod_log" 'test-context'
assert_contains "$devpod_log" '--agent-forwarding=false'
assert_contains "$devpod_log" '--gpg-agent-forwarding=false'
assert_not_contains "$devpod_log" '--user'
assert_not_contains "$devpod_log" '/var/run/devpod/result.json'
assert_contains "$devpod_log" 'unset OPENAI_API_KEY'
assert_not_contains "$devpod_log" "$secret_value"
assert_not_contains "$devpod_log" 'auth.json'

assert_contains "$ssh_log" 'demo-workspace.devpod'
assert_contains "$ssh_log" '-G'
assert_not_contains "$ssh_log" "$secret_value"

assert_contains "$devpod_log" '--workdir'
assert_contains "$devpod_log" '/workspace'
assert_contains "$devpod_log" '--start-services=false'

assert_contains "$codex_log" '--remote'
assert_contains "$codex_log" "ws://127.0.0.1:$local_app_port"
assert_contains "$codex_log" '--remote-auth-token-env'
assert_contains "$codex_log" '-C'
assert_contains "$codex_log" '/workspace'
assert_contains "$codex_log" '--model'
assert_contains "$codex_log" 'test-model'

local_project="$test_root/local-project"
mkdir -p "$local_project/.devcontainer" "$local_project/src/nested"
cat >"$local_project/.devcontainer/devcontainer.json" <<'JSONC'
{
  // The parser must ignore commented properties such as "workspaceFolder": "/wrong".
  "workspaceFolder":
    "/workspaces/${localWorkspaceFolderBasename}",
}
JSONC

inferred_exec_port=$(free_port)
inferred_app_port=$(free_port)
while [[ $inferred_app_port == "$inferred_exec_port" ]]; do
  inferred_app_port=$(free_port)
done
inferred_remote_port=$(free_port)
ssh_lines_before=$(wc -l <"$ssh_log")

(
  cd "$local_project/src/nested"
  PATH="$test_root/bin:$PATH" \
  MOCK_CODEX_LOG="$codex_log" \
  MOCK_DEVPOD_LOG="$devpod_log" \
  MOCK_SSH_LOG="$ssh_log" \
  MOCK_LISTENER="$listener" \
  CODEX_DEVPOD_CODEX="$test_root/bin/codex" \
  CODEX_DEVPOD_DEVPOD="$test_root/bin/devpod" \
  CODEX_DEVPOD_REMOTE_CODEX=/remote/bin/codex \
  CODEX_DEVPOD_LOCAL_EXEC_PORT="$inferred_exec_port" \
  CODEX_DEVPOD_LOCAL_APP_PORT="$inferred_app_port" \
  CODEX_DEVPOD_REMOTE_EXEC_PORT="$inferred_remote_port" \
  CODEX_DEVPOD_TIMEOUT=5 \
  "$subject" -- --model inferred-model
)

assert_contains "$devpod_log" "$local_project"
assert_contains "$devpod_log" '/workspaces/local-project'
assert_contains "$codex_log" '/workspaces/local-project'
assert_contains "$codex_log" 'inferred-model'
[[ $(wc -l <"$ssh_log") == "$ssh_lines_before" ]] || fail "local devcontainer discovery unexpectedly used an SSH alias"

no_devcontainer="$test_root/no-devcontainer"
mkdir -p "$no_devcontainer"
no_devcontainer_warning="$test_root/no-devcontainer-warning.log"
if (cd "$no_devcontainer" && "$subject" > /dev/null 2>"$no_devcontainer_warning"); then
  fail "a missing local devcontainer was accepted without WORKSPACE"
fi
assert_contains "$no_devcontainer_warning" 'warning: no devcontainer configuration found'
assert_contains "$no_devcontainer_warning" 'pass WORKSPACE explicitly'

warning_log="$test_root/workdir-warning.log"
if PATH="$test_root/bin:$PATH" \
  MOCK_CODEX_LOG="$codex_log" \
  MOCK_DEVPOD_LOG="$devpod_log" \
  MOCK_SSH_LOG="$ssh_log" \
  CODEX_DEVPOD_CODEX="$test_root/bin/codex" \
  CODEX_DEVPOD_DEVPOD="$test_root/bin/devpod" \
  "$subject" missing-workspace > /dev/null 2>"$warning_log"; then
  fail "missing SSH alias was accepted without an explicit workdir"
fi
assert_contains "$warning_log" 'warning: could not detect the working directory'
assert_contains "$warning_log" '--workdir /absolute/path'

install_dir="$test_root/install-bin"
CODEX_DEVPOD_INSTALL_DIR="$install_dir" "$installer" >/dev/null
[[ -x $install_dir/codex-devpod ]] || fail "installer did not create an executable"
CODEX_DEVPOD_INSTALL_DIR="$install_dir" "$installer" --uninstall >/dev/null
[[ ! -e $install_dir/codex-devpod ]] || fail "uninstaller did not remove the executable"

printf '%s\n' 'All tests passed.'
