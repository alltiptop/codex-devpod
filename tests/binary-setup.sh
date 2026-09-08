#!/usr/bin/env bash
# Sourced by test.sh; all binaries, downloads and remote files are local fixtures.
# Globals below are provided by test.sh and consumed by the extracted wrapper functions.
# shellcheck disable=SC2034,SC2154
(
  set -euo pipefail
  fixture=$test_root/binary-setup
  mkdir -p "$fixture/bin" "$fixture/remote-home" "$fixture/workspace"
  awk '/^workspace=""$/ {exit} {print}' "$subject" > "$fixture/functions.sh"
  awk '/^last_nonempty_line\(\)/ {copy=1} /^if \[\[ -z \$remote_workdir &&/ {copy=0} copy {print}' "$subject" >> "$fixture/functions.sh"
  # shellcheck source=/dev/null
  source "$fixture/functions.sh"
  export XDG_CACHE_HOME=$fixture/host-cache
  export FIXTURE_ROOT=$fixture
  export FIXTURE_PROBE_LOG=$fixture/probes.log
  export FIXTURE_CURL_LOG=$fixture/curl.log
  : > "$FIXTURE_PROBE_LOG"
  : > "$FIXTURE_CURL_LOG"
  cat > "$fixture/codex.c" <<'C'
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifndef VERSION
#define VERSION "10.0.0"
#endif
int main(int argc, char **argv) {
  const char *log = getenv("FIXTURE_PROBE_LOG");
  FILE *f = log ? fopen(log, "a") : NULL;
  if (f) { fprintf(f, "%s %s\n", argv[0], argc > 1 ? argv[1] : ""); fclose(f); }
#ifdef BAD_HOST
  fprintf(stderr, "Error loading shared library libonig.so.5\n");
  return 127;
#endif
  int uploaded = strstr(argv[0], ".codex-upload.") != NULL;
  if (argc > 1 && !strcmp(argv[1], "--version")) {
    puts(uploaded && getenv("FIXTURE_WRONG_VERSION") ? "codex-cli 11.0.0" : "codex-cli " VERSION);
    return uploaded && getenv("FIXTURE_VERSION_FAILURE") ? 7 : 0;
  }
  if (argc > 1 && !strcmp(argv[1], "--help")) {
    puts("--remote --remote-auth-token-env"); return 0;
  }
  if (argc > 2 && !strcmp(argv[1], "app-server") && !strcmp(argv[2], "--help")) {
    puts("--listen --ws-auth --ws-token-file"); return 0;
  }
  if (argc > 2 && !strcmp(argv[1], "exec-server") && !strcmp(argv[2], "--help")) {
    puts("--listen");
    return uploaded && getenv("FIXTURE_CAPABILITY_FAILURE") ? 8 : 0;
  }
  return 64;
}
C
  command -v cc >/dev/null || fail "cc is required to build native binary setup fixtures"
  cc -O0 "$fixture/codex.c" -o "$fixture/portable"
  cc -O0 -DBAD_HOST "$fixture/codex.c" -o "$fixture/host-bad"
  cc -O0 '-DVERSION="9.9.9"' "$fixture/codex.c" -o "$fixture/host-good"
  cat > "$fixture/bin/curl" <<'SH'
#!/bin/sh
set -eu
url= output=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) output=$2; shift 2 ;;
    https://*) url=$1; shift ;;
    *) shift ;;
  esac
done
printf '%s\n' "$url" >> "$FIXTURE_CURL_LOG"
[ "${FIXTURE_OFFLINE:-0}" != 1 ] || exit 6
case "$url" in
  https://api.github.com/repos/openai/codex/releases/latest|https://api.github.com/repos/openai/codex/releases/tags/rust-v*)
    cp "$FIXTURE_ROOT/release.json" "$output" ;;
  https://github.com/openai/codex/releases/download/rust-v10.0.0/codex-*.tar.gz)
    [ "${FIXTURE_DOWNLOAD_MISSING:-0}" != 1 ] || exit 22
    cp "$FIXTURE_ROOT/archive.tar.gz" "$output" ;;
  *) echo "unexpected URL: $url" >&2; exit 65 ;;
esac
SH
  printf '#!/bin/sh\nexit 127\n' > "$fixture/bin/codex"
  chmod +x "$fixture/bin/codex"
  actual_mv=$(command -v mv)
  actual_sha256=$(command -v sha256sum || true)
  if [[ -z $actual_sha256 ]]; then
    actual_sha256=$(command -v shasum)
  fi
  export FIXTURE_MV=$actual_mv FIXTURE_SHA256=$actual_sha256
  cat > "$fixture/bin/mv" <<'SH'
#!/bin/sh
set -eu
if [ "${FIXTURE_PUBLICATION_FAILURE:-0}" = 1 ]; then
  case "$*" in *'.codex-upload.'*) echo 'fixture publication failure' >&2; exit 1 ;; esac
fi
exec "$FIXTURE_MV" "$@"
SH
  cat > "$fixture/bin/sha256sum" <<'SH'
#!/bin/sh
set -eu
if [ "${FIXTURE_TRANSFER_CORRUPT:-0}" = 1 ]; then
  case "$1" in *'.codex-upload.'*/codex) printf '%064d  %s\n' 0 "$1"; exit 0 ;; esac
fi
case "$FIXTURE_SHA256" in *shasum) exec "$FIXTURE_SHA256" -a 256 "$@" ;; *) exec "$FIXTURE_SHA256" "$@" ;; esac
SH
  chmod +x "$fixture/bin/curl" "$fixture/bin/mv" "$fixture/bin/sha256sum"
  export PATH=$fixture/bin:$PATH
  remote_ssh() {
    local command_string=''
    while (($#)); do
      case "$1" in --command) command_string=$2; shift 2 ;; *) shift ;; esac
    done
    case "$command_string" in *'__CODEX_DEVPOD_INSTALLED_HASH__'*) echo upload >> "$fixture/remote.log" ;; esac
    (cd "$fixture/workspace" && XDG_CACHE_HOME=$fixture/remote-cache HOME=$fixture/remote-home /bin/sh -c "$command_string")
  }
  host_version='codex-cli 9.9.9'
  host_version_slug=codex-cli_9.9.9
  host_sync_binary=$fixture/host-bad
  requested_remote_codex=/nonexistent/codex
  sync_mode=auto
  codex_release=latest
  desired_version=''
  debug_enabled=1
  : > "$fixture/remote.log"
  # Enable cache inspection while ensuring command -v codex finds no fixture.
  requested_remote_codex=''
  refresh_preflight() {
    local output label field variable
    output=$(remote_preflight "$fixture/workspace")
    remote_cache=$(tagged_value "$output" '__CODEX_DEVPOD_PREFLIGHT_CACHE__')
    preflight_remote_os=$(tagged_value "$output" '__CODEX_DEVPOD_PREFLIGHT_OS__')
    preflight_remote_arch=$(tagged_value "$output" '__CODEX_DEVPOD_PREFLIGHT_ARCH__')
    preflight_remote_target=$(tagged_value "$output" '__CODEX_DEVPOD_PREFLIGHT_TARGET__')
    preflight_remote_sha256=$(tagged_value "$output" '__CODEX_DEVPOD_PREFLIGHT_SHA256__')
    preflight_remote_gzip=$(tagged_value "$output" '__CODEX_DEVPOD_PREFLIGHT_GZIP__')
    preflight_rejected_hash=$(tagged_value "$output" '__CODEX_DEVPOD_PREFLIGHT_REJECTED_HASH__')
    for label in cached legacy portable; do
      case "$label" in cached) field=CACHED ;; legacy) field=LEGACY ;; portable) field=PORTABLE ;; esac
      variable=preflight_${label}_codex; printf -v "$variable" '%s' "$(tagged_value "$output" "__CODEX_DEVPOD_PREFLIGHT_${field}__")"
      variable=preflight_${label}_hash; printf -v "$variable" '%s' "$(tagged_value "$output" "__CODEX_DEVPOD_PREFLIGHT_${field}_HASH__")"
      variable=preflight_${label}_version; printf -v "$variable" '%s' "$(tagged_value "$output" "__CODEX_DEVPOD_PREFLIGHT_${field}_VERSION__")"
    done
  }
  refresh_preflight
  target=$preflight_remote_target
  export FIXTURE_TARGET=$target
  make_archive() {
    python3 - "$fixture" "$target" "${1:-valid}" <<'PY'
import gzip, hashlib, io, json, pathlib, sys, tarfile
root, target, mode = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3]
name = 'codex-' + target
binary = (root / 'portable').read_bytes()
contents = io.BytesIO()
with tarfile.open(fileobj=contents, mode='w') as tar:
    member = tarfile.TarInfo('../escape' if mode == 'traversal' else name)
    member.size = len(binary)
    if mode == 'symlink':
        member.type = tarfile.SYMTYPE
        member.linkname = '/tmp/escape'
        member.size = 0
    tar.addfile(member, io.BytesIO(binary))
    if mode == 'duplicate':
        tar.addfile(member, io.BytesIO(binary))
(root / 'archive.tar.gz').write_bytes(gzip.compress(contents.getvalue(), mtime=0))
digest = hashlib.sha256((root / 'archive.tar.gz').read_bytes()).hexdigest()
asset = {'name': name + '.tar.gz', 'digest': 'sha256:' + digest,
         'browser_download_url': 'https://github.com/openai/codex/releases/download/rust-v10.0.0/' + name + '.tar.gz'}
if mode == 'checksum': asset['digest'] = 'sha256:' + '0' * 64
if mode == 'digest': asset.pop('digest')
if mode == 'url': asset['browser_download_url'] = 'https://example.invalid/binary'
release = {'tag_name': 'rust-v10.0.0', 'draft': False, 'prerelease': False, 'assets': [asset]}
if mode == 'missing': release['assets'] = []
(root / 'release.json').write_text(json.dumps(release))
PY
  }
  make_archive
  sync_host_codex "$preflight_remote_os" "$preflight_remote_arch" 2> "$fixture/cold.log" || fail 'portable fallback failed'
  assert_contains "$fixture/cold.log" 'libonig.so.5'
  [[ $SYNCED_REMOTE_VERSION == 'codex-cli 10.0.0' ]] || fail 'latest portable version not selected'
  [[ $(wc -l < "$fixture/remote.log") -eq 2 ]] || fail 'expected one failed host upload and one portable upload'
  [[ -f $remote_cache/codex-devpod/bin/$host_version_slug/$target/host-rejected.sha256 ]] || fail 'incompatible host hash was not remembered'
  published=$SYNCED_REMOTE_CODEX
  [[ $(file_sha256 "$published") == "$(file_sha256 "$fixture/portable")" ]] || fail 'wrong binary published'
  refresh_preflight
  : > "$FIXTURE_CURL_LOG"
  : > "$fixture/remote.log"
  sync_host_codex "$preflight_remote_os" "$preflight_remote_arch" 2> "$fixture/warm.log" || fail 'warm cache failed'
  [[ ! -s $FIXTURE_CURL_LOG && ! -s $fixture/remote.log ]] || fail 'warm startup downloaded or uploaded again'

  # Force setup with the existing verified host download, including offline use.
  sync_mode=always
  export FIXTURE_OFFLINE=1
  sync_host_codex "$preflight_remote_os" "$preflight_remote_arch" 2> "$fixture/offline-warm.log" || fail 'verified offline reuse failed'
  unset FIXTURE_OFFLINE
  assert_contains "$fixture/offline-warm.log" 'skipping known-incompatible host'
  assert_contains "$fixture/offline-warm.log" 'previously verified portable download'
  assert_not_contains "$FIXTURE_CURL_LOG" '/releases/download/'
  [[ $(wc -l < "$fixture/remote.log") -eq 1 ]] || fail 'known-incompatible host was uploaded again'

  # Legacy caches from the old wrapper must also suppress the bad host upload.
  legacy=$remote_cache/codex-devpod/bin/$host_version_slug/codex
  cp "$fixture/host-bad" "$legacy"
  refresh_preflight
  preflight_rejected_hash=''
  : > "$fixture/remote.log"
  sync_host_codex "$preflight_remote_os" "$preflight_remote_arch" 2> "$fixture/legacy.log" || fail 'legacy fallback failed'
  [[ $(wc -l < "$fixture/remote.log") -eq 1 ]] || fail 'bad legacy binary was uploaded again'

  # All failed validations/publications must preserve the working binary.
  original_hash=$(file_sha256 "$published")
  for failure in FIXTURE_TRANSFER_CORRUPT FIXTURE_VERSION_FAILURE FIXTURE_WRONG_VERSION FIXTURE_CAPABILITY_FAILURE FIXTURE_PUBLICATION_FAILURE; do
    export "$failure=1"
    : > "$FIXTURE_PROBE_LOG"
    if sync_codex_binary "$fixture/portable" 'codex-cli 10.0.0' "$target" portable 2> "$fixture/$failure.log"; then
      fail "$failure was accepted"
    fi
    [[ $(file_sha256 "$published") == "$original_hash" ]] || fail "$failure destroyed working cache"
    if [[ $failure == FIXTURE_TRANSFER_CORRUPT && -s $FIXTURE_PROBE_LOG ]]; then
      fail 'corrupt transfer was executed'
    fi
    unset "$failure"
  done
  [[ -z $(find "$remote_cache" -name '.codex-upload.*' -print) ]] || fail 'failed upload left temporary files'

  # Fresh caches: reject release metadata, archive corruption and unsafe entries.
  for failure in checksum digest url missing traversal symlink duplicate; do
    make_archive "$failure"
    export XDG_CACHE_HOME=$fixture/failure-$failure
    if acquire_portable_codex "$target" > /dev/null 2> "$fixture/archive-$failure.log"; then
      fail "unsafe/unverified $failure archive accepted"
    fi
    [[ -z $(find "$XDG_CACHE_HOME" -name codex -type f -print) ]] || fail "$failure published a binary"
  done
  make_archive
  export XDG_CACHE_HOME=$fixture/failure-offline FIXTURE_OFFLINE=1
  if acquire_portable_codex "$target" > /dev/null 2> "$fixture/offline.log"; then fail 'cold offline setup accepted'; fi
  unset FIXTURE_OFFLINE
  assert_contains "$fixture/offline.log" 'cannot resolve the latest official Codex release'
  export FIXTURE_DOWNLOAD_MISSING=1
  if acquire_portable_codex "$target" > /dev/null 2> "$fixture/missing-download.log"; then fail 'unavailable download accepted'; fi
  unset FIXTURE_DOWNLOAD_MISSING
  assert_contains "$fixture/missing-download.log" 'download unavailable'

  # Existing compatible native host and legacy cache remain usable without curl.
  host_sync_binary=$fixture/host-good
  cp "$fixture/host-good" "$legacy"
  refresh_preflight
  : > "$FIXTURE_CURL_LOG"
  : > "$fixture/remote.log"
  sync_host_codex "$preflight_remote_os" "$preflight_remote_arch" || fail 'compatible legacy cache rejected'
  [[ $SYNCED_REMOTE_CODEX == "$legacy" ]] || fail 'compatible legacy path changed'
  [[ ! -s $FIXTURE_CURL_LOG && ! -s $fixture/remote.log ]] || fail 'compatible legacy cache caused setup'

  # Pinning a release bypasses a differently versioned host and latest pointer.
  codex_release=rust-v10.0.0
  desired_version='codex-cli 10.0.0'
  export XDG_CACHE_HOME=$fixture/host-cache
  refresh_preflight
  sync_host_codex "$preflight_remote_os" "$preflight_remote_arch" 2> "$fixture/pinned.log" || fail 'pinned release setup failed'
  assert_contains "$FIXTURE_CURL_LOG" '/releases/tags/rust-v10.0.0'
  assert_not_contains "$FIXTURE_CURL_LOG" '/releases/latest'
  [[ $(wc -l < "$fixture/remote.log") -eq 1 ]] || fail 'different host version uploaded for a pinned request'
  [[ $SYNCED_REMOTE_VERSION == "$desired_version" ]] || fail 'pinned version substituted'
  refresh_preflight
  : > "$FIXTURE_CURL_LOG"
  : > "$fixture/remote.log"
  sync_host_codex "$preflight_remote_os" "$preflight_remote_arch" || fail 'pinned warm cache failed'
  [[ ! -s $FIXTURE_CURL_LOG && ! -s $fixture/remote.log ]] || fail 'pinned warm cache acquired again'
  codex_release=rust-v8.8.8
  if acquire_portable_codex "$target" > /dev/null 2> "$fixture/wrong-tag.log"; then fail 'wrong release tag accepted'; fi
  assert_contains "$fixture/wrong-tag.log" 'release tag mismatch'
  codex_release=latest
  : > "$FIXTURE_CURL_LOG"
  export XDG_CACHE_HOME=$fixture/host-cache
  printf 'corrupt archive' > "$XDG_CACHE_HOME/codex-devpod/downloads/codex-cli_10.0.0/$target/archive.tar.gz"
  if acquire_portable_codex "$target" > /dev/null 2> "$fixture/corrupt-cache.log"; then fail 'corrupt cached download accepted'; fi
  assert_contains "$fixture/corrupt-cache.log" 'SHA-256 mismatch'
  printf '%s\n' 'Binary setup regressions passed (native fixtures, local POSIX shell; no real DevPod).'
)
