#!/usr/bin/env bash
set -euo pipefail

project_root=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$project_root"

shellcheck bin/codex-devpod install.sh tests/*.sh
# Keep CI formatting independent of a local, ignored .editorconfig.
shfmt -i 2 -ci -d bin/codex-devpod install.sh tests/*.sh
/bin/bash tests/remote-scripts.sh
