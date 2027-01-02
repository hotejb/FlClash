#!/usr/bin/env bash
# The gate tool/sync_upstream.sh runs before it keeps a sync. The quick gate
# catches what an upstream change most often breaks in the fork: the Concord
# core no longer compiling, and Dart that no longer analyzes. --full adds the
# test suites and an Android package.
set -euo pipefail

cd "$(dirname "$0")/.."

full=0
case "${1:-}" in
  "") ;;
  --full) full=1 ;;
  *)
    echo "usage: tool/verify_sync.sh [--full]" >&2
    exit 2
    ;;
esac

step() { echo "==> $1"; }

# pub get and the build rewrite tracked generated files in the local Flutter's
# style, and the next sync refuses a dirty tree. Files already modified before
# the gate are left alone.
modified_tracked() { git diff --name-only --ignore-submodules HEAD; }
dirty_before="$(modified_tracked)"
restore_generated() {
  local file
  while IFS= read -r file; do
    [[ -n "$file" ]] || continue
    grep -qxF -- "$file" <<<"$dirty_before" || git checkout --quiet HEAD -- "$file"
  done < <(modified_tracked)
}
trap restore_generated EXIT

verify_core() {
  step "core: cargo check (Concord)"
  (cd concord && cargo check --locked --workspace --all-targets)
}

verify_dart() {
  step "dart: pub get, analyze, setup_hooks tests"
  flutter pub get
  # Only tracked paths: an untracked checkout must not decide it.
  local paths
  paths="$(git ls-files '*.dart' | awk -F/ '{print (NF > 1 ? $1 : $0)}' | sort -u)"
  # shellcheck disable=SC2086
  flutter analyze --no-fatal-infos $paths
  (cd plugins/setup/setup_hooks && dart pub get >/dev/null && dart test)
}

verify_full() {
  step "core: Concord tests"
  make core-test
  step "dart: tests"
  dart run tool/test.dart
  step "android: package arm64"
  dart tool/package.dart android --arch arm64
}

verify_core
verify_dart
if ((full)); then
  verify_full
fi

echo "==> verify_sync: passed"
