#!/bin/sh

set -eu

program_name=codex-devpod
program_version=0.1.4
repository=alltiptop/codex-devpod
release_tag="v$program_version"
remote_source_url="https://raw.githubusercontent.com/$repository/$release_tag/bin/$program_name"
script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
local_source_file="$script_dir/bin/$program_name"
source_file=
source_mode=remote
install_dir=${CODEX_DEVPOD_INSTALL_DIR:-"${HOME:?}/.local/bin"}
mode=install
temporary_source=
staged_target=

case ${0##*/} in
  sh | bash | dash | ash | ksh | zsh) ;;
  *)
    if [ -f "$local_source_file" ]; then
      source_file=$local_source_file
      source_mode=local
    fi
    ;;
esac

cleanup() {
  [ -z "$temporary_source" ] || rm -f -- "$temporary_source"
  [ -z "$staged_target" ] || rm -f -- "$staged_target"
}

trap cleanup 0

die() {
  printf 'install.sh: %s\n' "$*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Install codex-devpod for the current user.

Usage:
  ./install.sh [--dir PATH]
  ./install.sh --uninstall [--dir PATH]

Environment:
  CODEX_DEVPOD_INSTALL_DIR  Destination directory (default: ~/.local/bin)
EOF
}

confirm_install() {
  answer=

  if (: </dev/tty) 2>/dev/null; then
    printf '%s' 'Continue? [y/N] ' >/dev/tty
    IFS= read -r answer </dev/tty || answer=
  elif [ "$source_mode" = remote ]; then
    printf '%s\n' 'install.sh: an interactive terminal is required for streamed installation' >&2
    return 2
  else
    printf '%s' 'Continue? [y/N] ' >&2
    IFS= read -r answer || answer=
  fi

  case "$answer" in
    y | Y | yes | Yes | YES) return 0 ;;
    *)
      printf '%s\n' 'Cancelled.'
      return 1
      ;;
  esac
}

download_remote_source() {
  command -v curl >/dev/null 2>&1 || die "curl is required for streamed installation"

  temporary_source=$(mktemp "${TMPDIR:-/tmp}/codex-devpod-install.XXXXXX") ||
    die "could not create a temporary file"

  printf 'Downloading %s %s from %s\n' "$program_name" "$program_version" "$remote_source_url"
  curl -fsSL --output "$temporary_source" "$remote_source_url" ||
    die "failed to download $program_name $program_version"
  [ -s "$temporary_source" ] || die "downloaded $program_name is empty"

  downloaded_version=$(sed -n 's/^[[:space:]]*readonly PROGRAM_VERSION="\([^"]*\)"$/\1/p' "$temporary_source")
  [ "$downloaded_version" = "$program_version" ] ||
    die "downloaded $program_name version does not match $program_version"
  bash -n "$temporary_source" || die "downloaded $program_name is not valid Bash"

  source_file=$temporary_source
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --dir)
      [ "$#" -ge 2 ] || {
        printf '%s\n' 'install.sh: --dir requires a value' >&2
        exit 2
      }
      install_dir=$2
      shift 2
      ;;
    --dir=*)
      install_dir=${1#*=}
      [ -n "$install_dir" ] || {
        printf '%s\n' 'install.sh: --dir requires a value' >&2
        exit 2
      }
      shift
      ;;
    --uninstall)
      mode=uninstall
      shift
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      printf 'install.sh: unknown option: %s\n' "$1" >&2
      exit 2
      ;;
  esac
done

target="$install_dir/$program_name"

if [ "$mode" = uninstall ]; then
  if [ -e "$target" ] || [ -L "$target" ]; then
    rm -f -- "$target"
    printf 'Removed %s\n' "$target"
  else
    printf '%s is not installed at %s\n' "$program_name" "$target"
  fi
  exit 0
fi

[ "$source_mode" = remote ] || [ -f "$source_file" ] || die "source file not found: $source_file"
[ ! -d "$target" ] || die "installation target is a directory: $target"

install_result=Installed
if [ -e "$target" ] || [ -L "$target" ]; then
  printf '%s is already installed at %s and will be updated.\n' "$program_name" "$target"
  install_result=Updated
else
  printf '%s is not installed at %s and will be installed.\n' "$program_name" "$target"
fi

confirmation_status=0
confirm_install || confirmation_status=$?
case "$confirmation_status" in
  0) ;;
  1) exit 0 ;;
  *) exit "$confirmation_status" ;;
esac

if [ "$source_mode" = remote ]; then
  download_remote_source
fi

mkdir -p -- "$install_dir"
staged_target=$(mktemp "$install_dir/.codex-devpod.XXXXXX") ||
  die "could not create a temporary file in $install_dir"
if command -v install >/dev/null 2>&1; then
  install -m 0755 "$source_file" "$staged_target"
else
  cp "$source_file" "$staged_target"
  chmod 0755 "$staged_target"
fi
mv -f -- "$staged_target" "$target"
staged_target=

printf '%s %s\n' "$install_result" "$target"
case ":${PATH:-}:" in
  *":$install_dir:"*) ;;
  *) printf 'Add %s to PATH, then run %s from a project with .devcontainer, or pass WORKSPACE.\n' "$install_dir" "$program_name" ;;
esac
