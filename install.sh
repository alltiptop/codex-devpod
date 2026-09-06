#!/bin/sh

set -eu

program_name=codex-devpod
script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
source_file="$script_dir/bin/$program_name"
install_dir=${CODEX_DEVPOD_INSTALL_DIR:-"${HOME:?}/.local/bin"}
mode=install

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

  if ( : </dev/tty ) 2>/dev/null; then
    printf '%s' 'Continue? [y/N] ' >/dev/tty
    IFS= read -r answer </dev/tty || answer=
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

[ -f "$source_file" ] || {
  printf 'install.sh: source file not found: %s\n' "$source_file" >&2
  exit 1
}

install_result=Installed
if [ -e "$target" ] || [ -L "$target" ]; then
  printf '%s is already installed at %s and will be updated.\n' "$program_name" "$target"
  install_result=Updated
else
  printf '%s is not installed at %s and will be installed.\n' "$program_name" "$target"
fi

confirm_install || exit 0

mkdir -p -- "$install_dir"
if command -v install >/dev/null 2>&1; then
  install -m 0755 "$source_file" "$target"
else
  cp "$source_file" "$target"
  chmod 0755 "$target"
fi

printf '%s %s\n' "$install_result" "$target"
case ":${PATH:-}:" in
  *":$install_dir:"*) ;;
  *) printf 'Add %s to PATH, then run %s from a project with .devcontainer, or pass WORKSPACE.\n' "$install_dir" "$program_name" ;;
esac
