#!/usr/bin/env bash
set -euo pipefail

project_root=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$project_root"

shellcheck bin/codex-devpod install.sh tests/*.sh
shfmt -d bin/codex-devpod install.sh tests/*.sh
/bin/bash tests/remote-scripts.sh
