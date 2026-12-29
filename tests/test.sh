#!/usr/bin/env bash

set -Eeuo pipefail
trap 'printf "FAIL: %s:%s: %s\n" "${BASH_SOURCE[0]}" "$LINENO" "$BASH_COMMAND" >&2' ERR

project_root=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
subject="$project_root/bin/codex-devpod"
installer="$project_root/install.sh"
test_root=$(mktemp -d "${TMPDIR:-/tmp}/codex-devpod-test.XXXXXX")
test_root=$(CDPATH='' cd -- "$test_root" && pwd -P)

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

devpod_call_count() {
  awk '$1 == "devpod" { count++ } END { print count + 0 }' "$devpod_log"
}

file_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    fail "neither sha256sum nor shasum is available"
  fi
}

free_port() {
  python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()'
}

"$BASH" -n "$subject"
sh -n "$installer"
"$BASH" "$project_root/tests/remote-scripts.sh"

if command -v ssh >/dev/null 2>&1; then
  ssh -G -F /dev/null codex-devpod.invalid >/dev/null 2>&1 || fail "host OpenSSH does not support config inspection"
fi

[[ $($subject --version) == "codex-devpod 0.1.4" ]] || fail "unexpected version output"
installer_version=$(sed -n 's/^program_version=//p' "$installer")
[[ $installer_version == 0.1.4 ]] || fail "installer version does not match the wrapper version"
$subject --help | grep -F 'Run host-authenticated Codex' >/dev/null || fail "help output is missing"

if $subject --sync invalid demo >/dev/null 2>&1; then
  fail "invalid sync mode was accepted"
fi

mkdir -p "$test_root/bin"
listener="$test_root/listener.py"
pty_capture="$test_root/capture-failed-pty.py"
no_tty_capture="$test_root/capture-no-tty.py"
stream_install_capture="$test_root/capture-stream-install.py"
codex_log="$test_root/codex.log"
devpod_log="$test_root/devpod.log"
ssh_log="$test_root/ssh.log"
startup_log="$test_root/startup.log"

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

cat >"$no_tty_capture" <<'PY'
import subprocess
import sys

answer, output_path, *command = sys.argv[1:]
if command[0] == "--stream":
    with open(command[1], "rb") as script:
        input_data = script.read()
    command = ["/bin/sh"]
else:
    input_data = (answer + "\n").encode()

with open(output_path, "wb") as output:
    result = subprocess.run(
        command,
        input=input_data,
        stdout=output,
        stderr=subprocess.STDOUT,
        start_new_session=True,
    )

raise SystemExit(result.returncode)
PY

cat >"$stream_install_capture" <<'PY'
import errno
import os
import pty
import select
import signal
import sys
import time

answer, output_path, script_path, *command = sys.argv[1:]
script = os.open(script_path, os.O_RDONLY)
pid, master = pty.fork()

if pid == 0:
    os.dup2(script, 0)
    if script != 0:
        os.close(script)
    command = command or ["/bin/sh"]
    os.execve(command[0], command, os.environ.copy())

os.close(script)
chunks = []
answered = False
deadline = time.monotonic() + 15

while True:
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        os.kill(pid, signal.SIGTERM)
        os.waitpid(pid, 0)
        raise SystemExit("interactive prompt timed out")

    readable, _, _ = select.select([master], [], [], remaining)
    if not readable:
        continue

    try:
        chunk = os.read(master, 4096)
    except OSError as error:
        if error.errno == errno.EIO:
            break
        raise
    if not chunk:
        break

    chunks.append(chunk)
    prompts = (b"Update? [y/N]", b"Continue? [y/N]", b"Choose [1/2/3] (default: 1):")
    if not answered and any(prompt in b"".join(chunks) for prompt in prompts):
        os.write(master, (answer + "\n").encode())
        answered = True

os.close(master)
_, wait_status = os.waitpid(pid, 0)
with open(output_path, "wb") as output:
    output.write(b"".join(chunks))

if not answered:
    raise SystemExit("interactive command did not ask for confirmation")
if os.WIFEXITED(wait_status):
    raise SystemExit(os.WEXITSTATUS(wait_status))
raise SystemExit(128 + os.WTERMSIG(wait_status))
PY

cat >"$pty_capture" <<'PY'
import errno
import os
import pty
import subprocess
import sys

output_path, cwd, *command = sys.argv[1:]
master, slave = pty.openpty()
environment = os.environ.copy()
environment["TERM"] = "xterm-256color"

try:
    process = subprocess.Popen(
        command,
        cwd=cwd,
        env=environment,
        stdin=subprocess.DEVNULL,
        stdout=slave,
        stderr=slave,
        close_fds=True,
    )
finally:
    os.close(slave)

chunks = []
while True:
    try:
        chunk = os.read(master, 4096)
    except OSError as error:
        if error.errno == errno.EIO:
            break
        raise
    if not chunk:
        break
    chunks.append(chunk)

os.close(master)
status = process.wait()
with open(output_path, "wb") as output:
    output.write(b"".join(chunks))

if status == 0:
    raise SystemExit("expected the PTY command to fail")
PY

cat >"$test_root/bin/codex" <<'MOCK_CODEX'
#!/usr/bin/env bash
set -eu

{
  printf 'codex'
  printf '\t%s' "$@"
  printf '\n'
  printf 'codex-environment\tCODEX_EXEC_SERVER_URL=%s\tCODEX_HOME=%s\n' \
    "${CODEX_EXEC_SERVER_URL:-}" "${CODEX_HOME:-}"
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
    [[ ${CODEX_EXEC_SERVER_URL:-} == ws://127.0.0.1:* ]] || {
      printf '%s\n' 'mock app-server requires CODEX_EXEC_SERVER_URL' >&2
      exit 66
    }
    [[ -f ${CODEX_HOME:-}/environments.toml ]] || {
      printf '%s\n' 'mock app-server requires an environment registry' >&2
      exit 66
    }
    grep -Fx 'default = "remote"' "$CODEX_HOME/environments.toml" >/dev/null || {
      printf '%s\n' 'mock app-server requires remote as the default environment' >&2
      exit 66
    }
    grep -Fx 'include_local = true' "$CODEX_HOME/environments.toml" >/dev/null || {
      printf '%s\n' 'mock app-server requires the local environment for host tools' >&2
      exit 66
    }
    grep -Fx "url = \"${CODEX_EXEC_SERVER_URL}\"" \
      "$CODEX_HOME/environments.toml" >/dev/null || {
      printf '%s\n' 'mock app-server received the wrong remote environment URL' >&2
      exit 66
    }
    if [[ -n ${MOCK_HOST_CODEX_MARKER:-} && ! -L $CODEX_HOME/$MOCK_HOST_CODEX_MARKER ]]; then
      printf '%s\n' 'mock app-server cannot see host Codex state' >&2
      exit 66
    fi
    if [[ ${MOCK_EXPECT_NO_HOST_HOOKS:-0} == 1 && ( -e $CODEX_HOME/hooks.json || -L $CODEX_HOME/hooks.json ) ]]; then
      printf '%s\n' 'mock app-server unexpectedly inherited host hooks.json' >&2
      exit 66
    fi
    if [[ -n ${MOCK_HOOK_WORKDIR:-} ]]; then
      [[ $CODEX_HOME == "$MOCK_HOOK_HOME" ]] || exit 66
      python3 - "$MOCK_HOOK_WORKDIR" <<'PY'
import json, os, subprocess, sys
from pathlib import Path

hooks = json.loads((Path(os.environ["CODEX_HOME"]) / "hooks.json").read_text())
command = hooks["hooks"]["UserPromptSubmit"][0]["hooks"][0]["command"]
assert subprocess.check_output(["/bin/sh", "-c", command], cwd=sys.argv[1]) == b"project marker\n"
assert os.statvfs(sys.argv[1]).f_flag & os.ST_RDONLY
PY
    fi
    if [[ -n ${MOCK_EXPECT_MCP_CWD:-} ]]; then
      expected_override="mcp_servers.hosttool.cwd=\"$MOCK_EXPECT_MCP_CWD\""
      found_override=0
      for argument in "$@"; do
        if [[ $argument == "$expected_override" ]]; then
          found_override=1
        fi
      done
      [[ $found_override == 1 ]] || {
        printf '%s\n' 'mock app-server did not receive a host cwd for stdio MCP' >&2
        exit 66
      }
    fi
    for argument in "$@"; do
      [[ $argument != --code-mode-host ]] || {
        printf '%s\n' 'exec-server must not be passed as --code-mode-host' >&2
        exit 67
      }
    done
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
    exec "${MOCK_PYTHON:-python3}" "$MOCK_LISTENER" "$port"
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

if [[ -n $command_string ]]; then
  printf '%s\n' "$command_string" | /bin/sh -n
fi

if [[ -n $command_string && -n $forward ]]; then
  printf '%s\n' 'mock devpod refuses a combined command and port-forwarding session' >&2
  exit 68
fi

if [[ -n $forward ]]; then
  local_port=${forward%%:*}
  exec "${MOCK_PYTHON:-python3}" "$MOCK_LISTENER" "$local_port"
fi

if [[ ${MOCK_EXECUTE_PREFLIGHT:-0} == 1 && $command_string == *'__CODEX_DEVPOD_PREFLIGHT_WORKDIR__'* ]]; then
  (cd "$workdir" && /bin/sh -c "$command_string")
  exit
fi

case "$command_string" in
  *'__CODEX_DEVPOD_PREFLIGHT_WORKDIR__'*)
    remote_version=${MOCK_REMOTE_CODEX_VERSION:-codex-cli 9.9.9}
    cached_hash=${MOCK_CACHED_CODEX_HASH:-}
    cached_version=${MOCK_CACHED_CODEX_VERSION:-}
    printf '__CODEX_DEVPOD_PREFLIGHT_WORKDIR__%s\n' "$workdir"
    printf '%s\n' '__CODEX_DEVPOD_PREFLIGHT_CACHE__/tmp/mock-codex-devpod-cache'
    printf '__CODEX_DEVPOD_PREFLIGHT_OS__%s\n' "${MOCK_REMOTE_OS:-$(uname -s)}"
    printf '__CODEX_DEVPOD_PREFLIGHT_ARCH__%s\n' "${MOCK_REMOTE_ARCH:-$(uname -m)}"
    case "${MOCK_REMOTE_OS:-$(uname -s)}/${MOCK_REMOTE_ARCH:-$(uname -m)}" in
      Linux/x86_64) target=x86_64-unknown-linux-musl ;;
      Linux/aarch64|Linux/arm64) target=aarch64-unknown-linux-musl ;;
      Darwin/x86_64) target=x86_64-apple-darwin ;;
      Darwin/arm64) target=aarch64-apple-darwin ;;
      *) target=unsupported ;;
    esac
    printf '__CODEX_DEVPOD_PREFLIGHT_TARGET__%s\n' "$target"
    printf '%s\n' '__CODEX_DEVPOD_PREFLIGHT_CODEX__/remote/bin/codex'
    printf '__CODEX_DEVPOD_PREFLIGHT_CODEX_VERSION__%s\n' "$remote_version"
    printf '__CODEX_DEVPOD_PREFLIGHT_SHA256__%s\n' "${MOCK_REMOTE_SHA256:-yes}"
    printf '__CODEX_DEVPOD_PREFLIGHT_GZIP__%s\n' "${MOCK_REMOTE_GZIP:-yes}"
    printf '__CODEX_DEVPOD_PREFLIGHT_BWRAP__%s\n' "${MOCK_REMOTE_BWRAP:-yes}"
    printf '__CODEX_DEVPOD_PREFLIGHT_PACKAGE_MANAGER__%s\n' "${MOCK_PACKAGE_MANAGER:-apk}"
    if [[ -n $cached_hash ]]; then
      printf '__CODEX_DEVPOD_PREFLIGHT_CACHED__%s\n' "/tmp/mock-codex-devpod-cache/codex-devpod/bin/codex-cli_9.9.9/$target/codex"
      printf '__CODEX_DEVPOD_PREFLIGHT_CACHED_HASH__%s\n' "$cached_hash"
    fi
    if [[ -n $cached_version ]]; then
      printf '__CODEX_DEVPOD_PREFLIGHT_CACHED_VERSION__%s\n' "$cached_version"
    fi
    ;;
  *'__CODEX_DEVPOD_INSTALLED_HASH__'*)
    cat >/dev/null
    printf '__CODEX_DEVPOD_INSTALLED_HASH__%s\n' "${MOCK_INSTALLED_HASH:-}"
    printf '__CODEX_DEVPOD_INSTALLED_VERSION__%s\n' "${MOCK_INSTALLED_VERSION:-}"
    ;;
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
    remote_port=${command_string##*ws://127.0.0.1:}
    remote_port=${remote_port%%\'*}
    printf 'ws://127.0.0.1:%s\n' "$remote_port"
    exec "${MOCK_PYTHON:-python3}" "$MOCK_LISTENER" "$remote_port"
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

cat >"$test_root/bin/curl" <<'MOCK_CURL'
#!/bin/sh
set -eu

output=''
url=''
connect_timeout=''
max_time=''
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o | --output)
      output=$2
      shift 2
      ;;
    --connect-timeout) connect_timeout=$2; shift 2 ;;
    --max-time) max_time=$2; shift 2 ;;
    -*) shift ;;
    *)
      url=$1
      shift
      ;;
  esac
done

printf '%s\n' "$url" >>"$MOCK_CURL_LOG"
[ "${MOCK_CURL_FAIL:-0}" != 1 ] || exit 22
case "$url" in
  https://api.github.com/repos/openai/codex/releases/*)
    [ "$connect_timeout" = 5 ] && [ "$max_time" = 5 ] || exit 66
    cat "$MOCK_RELEASE_JSON" ;;
  https://github.com/openai/codex/releases/download/*)
    cp "$MOCK_RELEASE_ARCHIVE" "$output" ;;
  *)
    [ -n "$output" ] || exit 64
    cp "$MOCK_CURL_SOURCE" "$output" ;;
esac
MOCK_CURL

# Presence-only fixture for the test that executes preflight as POSIX shell.
printf '#!/bin/sh\nexit 99\n' >"$test_root/bin/bwrap"
chmod 0755 "$test_root/bin/codex" "$test_root/bin/devpod" "$test_root/bin/ssh" "$test_root/bin/curl" "$test_root/bin/bwrap"

# Direct function tests do not depend on the executable startup order.
# shellcheck source=tests/unit.sh
source "$project_root/tests/unit.sh"
# shellcheck source=tests/update-policy.sh
source "$project_root/tests/update-policy.sh"
# shellcheck source=tests/sandbox.sh
source "$project_root/tests/sandbox.sh"

# Invalid local settings must fail before probing Codex, SSH, or DevPod.
for setting in \
  CODEX_DEVPOD_LOCAL_EXEC_PORT=invalid \
  CODEX_DEVPOD_LOCAL_APP_PORT=70000 \
  CODEX_DEVPOD_REMOTE_EXEC_PORT=18446744073709553664 \
  CODEX_DEVPOD_TIMEOUT=999999999999999999999 \
  CODEX_DEVPOD_WORKDIR=relative \
  CODEX_HOME=relative; do
  if env PATH="$test_root/bin:$PATH" \
    MOCK_CODEX_LOG="$codex_log" MOCK_DEVPOD_LOG="$devpod_log" MOCK_SSH_LOG="$ssh_log" \
    "$setting" "$subject" demo-workspace >"$test_root/invalid-config.log" 2>&1; then
    fail "invalid setting accepted: $setting"
  fi
  assert_contains "$test_root/invalid-config.log" 'codex-devpod: error:'
done
if CODEX_DEVPOD_LOCAL_EXEC_PORT=02048 CODEX_DEVPOD_LOCAL_APP_PORT=2048 \
  "$subject" demo-workspace >"$test_root/invalid-config.log" 2>&1; then
  fail 'equal local ports accepted'
fi
assert_contains "$test_root/invalid-config.log" 'ports must differ'
for log_file in "$devpod_log" "$codex_log" "$ssh_log"; do
  [[ ! -s $log_file ]] || fail 'invalid configuration triggered an external command'
done
for release in '../bad' ''; do
  if "$subject" "--version=$release" demo-workspace >"$test_root/invalid-config.log" 2>&1; then
    fail 'invalid release accepted'
  fi
  assert_contains "$test_root/invalid-config.log" '--version'
done

local_exec_port=$(free_port)
local_app_port=$(free_port)
while [[ $local_app_port == "$local_exec_port" ]]; do
  local_app_port=$(free_port)
done
remote_exec_port=$(free_port)
host_codex_home="$test_root/host-codex-home"
mkdir -p "$host_codex_home"
: >"$host_codex_home/global-marker"
printf '%s\n' '{"hooks":{}}' >"$host_codex_home/hooks.json"
unset CODEX_DEVPOD_NO_HOST_HOOKS
cat >"$host_codex_home/config.toml" <<'TOML'
[mcp_servers.hosttool]
command = "/bin/true"

[mcp_servers.hosttool_with_cwd]
command = "/bin/true"
cwd = "/already/configured"

[mcp_servers.http]
url = "https://mcp.invalid"
TOML
host_launch_cwd=$(pwd -P)

secret_value='must-not-cross-the-devpod-boundary'
PATH="$test_root/bin:$PATH" \
  CODEX_HOME="$host_codex_home" \
  MOCK_CODEX_LOG="$codex_log" \
  MOCK_DEVPOD_LOG="$devpod_log" \
  MOCK_SSH_LOG="$ssh_log" \
  MOCK_LISTENER="$listener" \
  MOCK_HOST_CODEX_MARKER=hooks.json \
  MOCK_EXPECT_MCP_CWD="$host_launch_cwd" \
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
  "$subject" demo-workspace 2>"$startup_log"

assert_contains "$startup_log" 'checking DevPod (first setup can take some time)'
assert_contains "$startup_log" 'checks: pwd; cache path; uname; command -v codex; codex --version; bwrap on Linux; SHA-256 when syncing'
ansi_escape=$(printf '\033')
assert_not_contains "$startup_log" "$ansi_escape"
[[ $(devpod_call_count) == 3 ]] || fail "warm startup did not use separate preflight, exec-server, and tunnel connections"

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
assert_contains "$codex_log" "CODEX_EXEC_SERVER_URL=ws://127.0.0.1:$local_exec_port"
assert_contains "$codex_log" "mcp_servers.hosttool.cwd=\"$host_launch_cwd\""
assert_not_contains "$codex_log" 'mcp_servers.hosttool_with_cwd.cwd='
assert_not_contains "$codex_log" 'mcp_servers.http.cwd='
assert_not_contains "$codex_log" '--code-mode-host'

executed_workdir="$test_root/executed-workspace"
executed_home="$test_root/executed-home"
mkdir -p "$executed_workdir" "$executed_home"
executed_exec_port=$(free_port)
executed_app_port=$(free_port)
while [[ $executed_app_port == "$executed_exec_port" ]]; do
  executed_app_port=$(free_port)
done
executed_remote_port=$(free_port)
devpod_calls_before=$(devpod_call_count)

PATH="$test_root/bin:$PATH" \
  HOME="$executed_home" \
  CODEX_HOME="$host_codex_home" \
  MOCK_HOST_CODEX_MARKER=global-marker \
  MOCK_EXPECT_NO_HOST_HOOKS=1 \
  XDG_CACHE_HOME='' \
  MOCK_CODEX_LOG="$codex_log" \
  MOCK_DEVPOD_LOG="$devpod_log" \
  MOCK_SSH_LOG="$ssh_log" \
  MOCK_LISTENER="$listener" \
  MOCK_EXECUTE_PREFLIGHT=1 \
  CODEX_DEVPOD_CODEX="$test_root/bin/codex" \
  CODEX_DEVPOD_DEVPOD="$test_root/bin/devpod" \
  CODEX_DEVPOD_REMOTE_CODEX="$test_root/bin/codex" \
  CODEX_DEVPOD_LOCAL_EXEC_PORT="$executed_exec_port" \
  CODEX_DEVPOD_LOCAL_APP_PORT="$executed_app_port" \
  CODEX_DEVPOD_REMOTE_EXEC_PORT="$executed_remote_port" \
  CODEX_DEVPOD_TIMEOUT=5 \
  "$subject" --no-host-hooks --workdir "$executed_workdir" demo-workspace -- --model executed-preflight

[[ $(devpod_call_count) == $((devpod_calls_before + 3)) ]] || fail "executed POSIX preflight used unexpected DevPod connections"
assert_contains "$codex_log" 'executed-preflight'
assert_not_contains "$codex_log" '--no-host-hooks'
assert_contains "$host_codex_home/hooks.json" '{"hooks":{}}'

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
devpod_calls_before=$(devpod_call_count)

(
  cd "$local_project/src/nested"
  PATH="$test_root/bin:$PATH" \
    CODEX_HOME="$host_codex_home" \
    CODEX_DEVPOD_NO_HOST_HOOKS=1 \
    MOCK_HOST_CODEX_MARKER=config.toml \
    MOCK_EXPECT_NO_HOST_HOOKS=1 \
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
assert_contains "$host_codex_home/hooks.json" '{"hooks":{}}'
[[ $(wc -l <"$ssh_log") -eq "$ssh_lines_before" ]] || fail "local devcontainer discovery unexpectedly used an SSH alias"
[[ $(devpod_call_count) == $((devpod_calls_before + 3)) ]] || fail "inferred warm startup used unexpected DevPod connections"

# Exercise a real hook cwd and a private mount without starting a container.
if [[ $(uname -s) == Linux ]] && command -v bwrap >/dev/null 2>&1 &&
  bwrap --ro-bind / / -- /bin/true 2>/dev/null; then
  hook_project="$test_root/hook project"
  hook_home="$test_root/hook home"
  hook_workdir="/${test_root##*/}/workspace"
  mkdir -p "$hook_project/.devcontainer" "$hook_project/src" "$hook_home"
  # shellcheck disable=SC2016
  printf '{"workspaceFolder":"%s","workspaceMount":"source=${localWorkspaceFolder},target=%s,type=bind"}\n' \
    "$hook_workdir" "$hook_workdir" >"$hook_project/.devcontainer/devcontainer.json"
  printf '%s\n' 'project marker' >"$hook_project/marker"
  printf '%s\n' '{"hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"cat marker","onFailure":"block"}]}]}}' >"$hook_home/hooks.json"
  printf '%s\n' 'host registry' >"$hook_home/environments.toml"
  (
    cd "$hook_project/src"
    CODEX_HOME="$hook_home" MOCK_HOOK_HOME="$hook_home" MOCK_HOOK_WORKDIR="$hook_workdir" \
      MOCK_CODEX_LOG="$codex_log" MOCK_DEVPOD_LOG="$devpod_log" MOCK_LISTENER="$listener" \
      CODEX_DEVPOD_CODEX="$test_root/bin/codex" CODEX_DEVPOD_DEVPOD="$test_root/bin/devpod" \
      CODEX_DEVPOD_REMOTE_CODEX=/remote/bin/codex CODEX_DEVPOD_TIMEOUT=5 \
      "$subject"
  )
  [[ ! -e $hook_workdir ]] || fail 'hook workspace leaked onto the host'
  assert_contains "$hook_home/environments.toml" 'host registry'
  assert_contains "$codex_log" "$hook_workdir"
fi

sync_binary="$test_root/mock-native-codex"
printf '\177ELFmock-codex-binary\n' >"$sync_binary"
chmod 0755 "$sync_binary"
sync_hash=$(file_sha256 "$sync_binary")

# Release metadata and archive used by the full mocked transport runs.
export MOCK_CURL_LOG="$test_root/releases.log"
export MOCK_RELEASE_JSON="$test_root/release.json"
export MOCK_RELEASE_ARCHIVE="$test_root/release.tar.gz"
export XDG_CACHE_HOME="$test_root/download-cache"
python3 - "$sync_binary" "$MOCK_RELEASE_JSON" "$MOCK_RELEASE_ARCHIVE" <<'PY_RELEASE'
import hashlib, io, json, pathlib, platform, sys, tarfile
binary, metadata, archive = map(pathlib.Path, sys.argv[1:])
arch = {"arm64": "aarch64", "aarch64": "aarch64", "x86_64": "x86_64"}[platform.machine()]
target = arch + ("-apple-darwin" if platform.system() == "Darwin" else "-unknown-linux-musl")
name = "codex-" + target
with tarfile.open(archive, "w:gz") as bundle:
    member = tarfile.TarInfo(name)
    member.size = binary.stat().st_size
    bundle.addfile(member, io.BytesIO(binary.read_bytes()))
metadata.write_text(json.dumps({"tag_name": "rust-v9.9.9", "draft": False, "prerelease": False, "assets": [{
    "name": name + ".tar.gz", "digest": "sha256:" + hashlib.sha256(archive.read_bytes()).hexdigest(),
    "browser_download_url": "https://github.com/openai/codex/releases/download/rust-v9.9.9/" + name + ".tar.gz"}]}))
PY_RELEASE

cached_exec_port=$(free_port)
cached_app_port=$(free_port)
while [[ $cached_app_port == "$cached_exec_port" ]]; do
  cached_app_port=$(free_port)
done
cached_remote_port=$(free_port)
cached_log="$test_root/cached-startup.log"
devpod_calls_before=$(devpod_call_count)

PATH="$test_root/bin:$PATH" \
  MOCK_CODEX_LOG="$codex_log" \
  MOCK_DEVPOD_LOG="$devpod_log" \
  MOCK_SSH_LOG="$ssh_log" \
  MOCK_LISTENER="$listener" \
  MOCK_REMOTE_CODEX_VERSION='codex-cli 8.8.8' \
  MOCK_CACHED_CODEX_HASH="$sync_hash" \
  MOCK_CACHED_CODEX_VERSION='codex-cli 9.9.9' \
  CODEX_DEVPOD_CODEX="$test_root/bin/codex" \
  CODEX_DEVPOD_HOST_BINARY="$sync_binary" \
  CODEX_DEVPOD_DEVPOD="$test_root/bin/devpod" \
  CODEX_DEVPOD_LOCAL_EXEC_PORT="$cached_exec_port" \
  CODEX_DEVPOD_LOCAL_APP_PORT="$cached_app_port" \
  CODEX_DEVPOD_REMOTE_EXEC_PORT="$cached_remote_port" \
  CODEX_DEVPOD_TIMEOUT=5 \
  "$subject" --debug --workdir /workspace demo-workspace -- --model cached-model 2>"$cached_log"

[[ $(devpod_call_count) == $((devpod_calls_before + 3)) ]] || fail "cached synchronized Codex used unexpected DevPod connections"
assert_contains "$cached_log" 'container Codex is already current'
assert_not_contains "$cached_log" 'caching codex-cli'

cold_exec_port=$(free_port)
cold_app_port=$(free_port)
while [[ $cold_app_port == "$cold_exec_port" ]]; do
  cold_app_port=$(free_port)
done
cold_remote_port=$(free_port)
cold_log="$test_root/cold-startup.log"
devpod_calls_before=$(devpod_call_count)

PATH="$test_root/bin:$PATH" \
  MOCK_CODEX_LOG="$codex_log" \
  MOCK_DEVPOD_LOG="$devpod_log" \
  MOCK_SSH_LOG="$ssh_log" \
  MOCK_LISTENER="$listener" \
  MOCK_REMOTE_CODEX_VERSION='codex-cli 8.8.8' \
  MOCK_REMOTE_GZIP=no \
  MOCK_INSTALLED_HASH="$sync_hash" \
  MOCK_INSTALLED_VERSION='codex-cli 9.9.9' \
  OPENAI_API_KEY="$secret_value" \
  CODEX_API_KEY="$secret_value" \
  CODEX_ACCESS_TOKEN="$secret_value" \
  CODEX_REMOTE_TOKEN="$secret_value" \
  OPENAI_IDENTITY_TOKEN_FILE="$secret_value" \
  OPENAI_FEDERATION_RULE_ID="$secret_value" \
  CODEX_DEVPOD_CODEX="$test_root/bin/codex" \
  CODEX_DEVPOD_HOST_BINARY="$sync_binary" \
  CODEX_DEVPOD_DEVPOD="$test_root/bin/devpod" \
  CODEX_DEVPOD_LOCAL_EXEC_PORT="$cold_exec_port" \
  CODEX_DEVPOD_LOCAL_APP_PORT="$cold_app_port" \
  CODEX_DEVPOD_REMOTE_EXEC_PORT="$cold_remote_port" \
  CODEX_DEVPOD_TIMEOUT=5 \
  "$subject" --sync=always --workdir /workspace demo-workspace -- --model cold-model 2>"$cold_log"

[[ $(devpod_call_count) == $((devpod_calls_before + 4)) ]] || fail "first Codex setup used unexpected extra DevPod connections"
assert_contains "$cold_log" 'caching codex-cli 9.9.9 inside DevPod; this can take some time'
assert_contains "$cold_log" 'setup: receive temporary file; SHA-256; version and capabilities; atomic publication'
assert_contains "$cold_log" 'warning: gzip not found on both sides; using uncompressed Codex transfer fallback'
assert_not_contains "$devpod_log" "$secret_value"

fallback_bin="$test_root/fallback-bin"
mkdir -p "$fallback_bin"
for command_name in bash awk cat grep ln mkdir mktemp od rm rmdir sed sleep tail tr uname; do
  command_path=$(command -v "$command_name") || fail "required test command was not found: $command_name"
  ln -s "$command_path" "$fallback_bin/$command_name"
done
ln -s "$test_root/bin/codex" "$fallback_bin/codex"
ln -s "$test_root/bin/devpod" "$fallback_bin/devpod"
python_executable=$(command -v python3) || fail "python3 is required for tests"
fallback_log="$test_root/fallback.log"

PATH="$fallback_bin" \
  MOCK_PYTHON="$python_executable" \
  MOCK_CODEX_LOG="$codex_log" \
  MOCK_DEVPOD_LOG="$devpod_log" \
  MOCK_SSH_LOG="$ssh_log" \
  MOCK_LISTENER="$listener" \
  MOCK_REMOTE_CODEX_VERSION='codex-cli 8.8.8' \
  CODEX_DEVPOD_CODEX="$fallback_bin/codex" \
  CODEX_DEVPOD_HOST_BINARY="$sync_binary" \
  CODEX_DEVPOD_DEVPOD="$fallback_bin/devpod" \
  CODEX_DEVPOD_TIMEOUT=5 \
  "$subject" --workdir /workspace demo-workspace -- --model fallback-model 2>"$fallback_log"

assert_contains "$fallback_log" 'warning: python3/python not found; using random high-port probing fallback'
assert_contains "$fallback_log" 'warning: nc not found; using Bash /dev/tcp fallback for local port checks'
assert_contains "$fallback_log" 'warning: openssl not found; using /dev/urandom with od fallback for token generation'
assert_contains "$fallback_log" 'keeping existing codex-cli 8.8.8'
assert_not_contains "$fallback_log" "$ansi_escape"

no_devcontainer="$test_root/no-devcontainer"
mkdir -p "$no_devcontainer"
no_devcontainer_warning="$test_root/no-devcontainer-warning.log"
if (cd "$no_devcontainer" && "$subject" >/dev/null 2>"$no_devcontainer_warning"); then
  fail "a missing local devcontainer was accepted without WORKSPACE"
fi
assert_contains "$no_devcontainer_warning" 'warning: no devcontainer configuration found'
assert_contains "$no_devcontainer_warning" 'pass WORKSPACE explicitly'
assert_not_contains "$no_devcontainer_warning" "$ansi_escape"

ansi_blue="${ansi_escape}[34m"
ansi_orange="${ansi_escape}[38;5;208m"
ansi_red="${ansi_escape}[31m"
ansi_reset="${ansi_escape}[0m"
color_warning_log="$test_root/color-warning.log"
color_error_log="$test_root/color-error.log"
no_color_log="$test_root/no-color.log"

NO_COLOR='' python3 "$pty_capture" "$color_warning_log" "$no_devcontainer" "$subject"
assert_contains "$color_warning_log" "${ansi_blue}codex-devpod:${ansi_reset} ${ansi_orange}warning:"

NO_COLOR='' python3 "$pty_capture" "$color_error_log" "$project_root" "$subject" --sync invalid demo
assert_contains "$color_error_log" "${ansi_blue}codex-devpod:${ansi_reset} ${ansi_red}error:"

NO_COLOR=1 python3 "$pty_capture" "$no_color_log" "$no_devcontainer" "$subject"
assert_not_contains "$no_color_log" "$ansi_escape"

warning_log="$test_root/workdir-warning.log"
if PATH="$test_root/bin:$PATH" \
  MOCK_CODEX_LOG="$codex_log" \
  MOCK_DEVPOD_LOG="$devpod_log" \
  MOCK_SSH_LOG="$ssh_log" \
  CODEX_DEVPOD_CODEX="$test_root/bin/codex" \
  CODEX_DEVPOD_DEVPOD="$test_root/bin/devpod" \
  "$subject" missing-workspace >/dev/null 2>"$warning_log"; then
  fail "missing SSH alias was accepted without an explicit workdir"
fi
assert_contains "$warning_log" 'warning: could not detect the working directory'
assert_contains "$warning_log" '--workdir /absolute/path'

# The update prompt uses the controlling terminal and preserves piped stdin.
prompt_script="$test_root/update-prompt.sh"
prompt_input="$test_root/prompt-input"
printf '%s\n' 'untouched-stdin' >"$prompt_input"
cat >"$prompt_script" <<'PROMPT_SH'
#!/bin/bash
set -eu
source "$1"
initialize_program
remote_version='codex-cli 9.9.9'
latest_version='codex-cli 10.0.0'
exec 0<"$2"
if confirm_codex_update; then printf '%s\n' 'selected-update'; else printf '%s\n' 'selected-existing'; fi
IFS= read -r remaining
[ "$remaining" = untouched-stdin ]
PROMPT_SH
for answer in y n ''; do
  prompt_log="$test_root/prompt-${answer:-default}.log"
  python3 "$stream_install_capture" "$answer" "$prompt_log" "$prompt_script" "$BASH" "$prompt_script" "$subject" "$prompt_input"
  if [[ $answer == y ]]; then
    assert_contains "$prompt_log" 'selected-update'
  else
    assert_contains "$prompt_log" 'selected-existing'
  fi
done
python3 "$no_tty_capture" y "$test_root/prompt-no-tty.log" "$BASH" "$prompt_script" "$subject" "$prompt_input"
assert_contains "$test_root/prompt-no-tty.log" 'selected-existing'
assert_contains "$test_root/prompt-no-tty.log" '--sync=always'

install_dir="$test_root/install-bin"
install_log="$test_root/install.log"
CODEX_DEVPOD_INSTALL_DIR="$install_dir" python3 "$no_tty_capture" y "$install_log" "$installer"
assert_contains "$install_log" "codex-devpod is not installed at $install_dir/codex-devpod and will be installed."
assert_contains "$install_log" 'Continue? [y/N]'
assert_contains "$install_log" "Installed $install_dir/codex-devpod"
[[ -x $install_dir/codex-devpod ]] || fail "installer did not create an executable"

update_log="$test_root/update.log"
CODEX_DEVPOD_INSTALL_DIR="$install_dir" python3 "$no_tty_capture" y "$update_log" "$installer"
assert_contains "$update_log" "codex-devpod is already installed at $install_dir/codex-devpod and will be updated."
assert_contains "$update_log" 'Continue? [y/N]'
assert_contains "$update_log" "Updated $install_dir/codex-devpod"

declined_install_dir="$test_root/declined-install-bin"
declined_install_log="$test_root/declined-install.log"
CODEX_DEVPOD_INSTALL_DIR="$declined_install_dir" python3 "$no_tty_capture" n "$declined_install_log" "$installer"
assert_contains "$declined_install_log" "codex-devpod is not installed at $declined_install_dir/codex-devpod and will be installed."
assert_contains "$declined_install_log" 'Continue? [y/N]'
assert_contains "$declined_install_log" 'Cancelled.'
[[ ! -e $declined_install_dir ]] || fail "installer created the destination after declining confirmation"

CODEX_DEVPOD_INSTALL_DIR="$install_dir" "$installer" --uninstall >/dev/null
[[ ! -e $install_dir/codex-devpod ]] || fail "uninstaller did not remove the executable"

remote_install_dir="$test_root/remote-install-bin"
remote_install_log="$test_root/remote-install.log"
remote_curl_log="$test_root/remote-curl.log"
PATH="$test_root/bin:$PATH" \
  MOCK_CURL_LOG="$remote_curl_log" \
  MOCK_CURL_SOURCE="$subject" \
  CODEX_DEVPOD_INSTALL_DIR="$remote_install_dir" \
  python3 "$stream_install_capture" y "$remote_install_log" "$installer"
assert_contains "$remote_install_log" "codex-devpod is not installed at $remote_install_dir/codex-devpod and will be installed."
assert_contains "$remote_install_log" 'Continue? [y/N]'
assert_contains "$remote_install_log" 'Downloading codex-devpod 0.1.4'
assert_contains "$remote_install_log" "Installed $remote_install_dir/codex-devpod"
assert_contains "$remote_curl_log" 'https://raw.githubusercontent.com/alltiptop/codex-devpod/v0.1.4/bin/codex-devpod'
cmp -s "$subject" "$remote_install_dir/codex-devpod" || fail "streamed installer did not install the downloaded wrapper"

remote_update_log="$test_root/remote-update.log"
PATH="$test_root/bin:$PATH" \
  MOCK_CURL_LOG="$remote_curl_log" \
  MOCK_CURL_SOURCE="$subject" \
  CODEX_DEVPOD_INSTALL_DIR="$remote_install_dir" \
  python3 "$stream_install_capture" y "$remote_update_log" "$installer"
assert_contains "$remote_update_log" "codex-devpod is already installed at $remote_install_dir/codex-devpod and will be updated."
assert_contains "$remote_update_log" "Updated $remote_install_dir/codex-devpod"

remote_before_failure=$(file_sha256 "$remote_install_dir/codex-devpod")
remote_failure_log="$test_root/remote-failure.log"
if PATH="$test_root/bin:$PATH" \
  MOCK_CURL_LOG="$remote_curl_log" \
  MOCK_CURL_SOURCE="$subject" \
  MOCK_CURL_FAIL=1 \
  CODEX_DEVPOD_INSTALL_DIR="$remote_install_dir" \
  python3 "$stream_install_capture" y "$remote_failure_log" "$installer"; then
  fail "streamed installer accepted a failed download"
fi
assert_contains "$remote_failure_log" 'failed to download codex-devpod 0.1.4'
[[ $(file_sha256 "$remote_install_dir/codex-devpod") == "$remote_before_failure" ]] || fail "failed download changed the installed wrapper"

remote_declined_dir="$test_root/remote-declined-bin"
remote_declined_log="$test_root/remote-declined.log"
remote_declined_curl_log="$test_root/remote-declined-curl.log"
PATH="$test_root/bin:$PATH" \
  MOCK_CURL_LOG="$remote_declined_curl_log" \
  MOCK_CURL_SOURCE="$subject" \
  CODEX_DEVPOD_INSTALL_DIR="$remote_declined_dir" \
  python3 "$stream_install_capture" n "$remote_declined_log" "$installer"
assert_contains "$remote_declined_log" 'Cancelled.'
[[ ! -e $remote_declined_dir ]] || fail "declined streamed install created the destination"
[[ ! -e $remote_declined_curl_log ]] || fail "declined streamed install downloaded the wrapper"

remote_no_tty_log="$test_root/remote-no-tty.log"
if PATH="$test_root/bin:$PATH" \
  MOCK_CURL_LOG="$remote_curl_log" \
  MOCK_CURL_SOURCE="$subject" \
  CODEX_DEVPOD_INSTALL_DIR="$test_root/remote-no-tty-bin" \
  python3 "$no_tty_capture" y "$remote_no_tty_log" --stream "$installer"; then
  fail "streamed installer ran without an interactive terminal"
fi
assert_contains "$remote_no_tty_log" 'an interactive terminal is required for streamed installation'

# Exercise real POSIX setup commands against isolated local fixtures.
# shellcheck source=tests/binary-setup.sh
source "$project_root/tests/binary-setup.sh"

printf '%s\n' 'All tests passed.'
