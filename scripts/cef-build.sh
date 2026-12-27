#!/usr/bin/env bash
# Adapted from anomalyco/cef-builds at 86a7f32. See LICENSE and README.md.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$HOME/cef"
SRC="$WORK/chromium/src"
OUT="$SRC/out/Release_GN_arm64"
NINJA="$SRC/third_party/ninja/ninja"
BUILD_TARGETS=(cefclient)
PRUNE_DIRS="third_party/blink/web_tests chrome/test/data content/test/data"
STATE_DIR="${RUNNER_TEMP:-/tmp}/cef-state"
DIST_DIR="${RUNNER_TEMP:-/tmp}/cef-distrib"
XCODE_VERSION=27.0
XCODE_APP=/Applications/Xcode-cef.app
export PATH="$WORK/depot_tools:$PATH"

fail() {
  echo "::error::$*" >&2
  exit 1
}

output() {
  echo "$1"
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then echo "$1" >> "$GITHUB_OUTPUT"; fi
}

disk() {
  df -h "$(dirname "$WORK")" | awk 'NR == 2 { print $4 " free of " $2 }'
}

# The upstream preparation reclaims preinstalled SDKs on an ephemeral VM.
# Never run those steps on a developer Mac or a self-hosted runner.
require_hosted_runner() {
  [[ ${GITHUB_ACTIONS:-} == true && ${HOST_TYPE:-} == github-hosted &&
     ${RUNNER_OS:-} == macOS && ${RUNNER_ARCH:-} == ARM64 &&
     ${GITHUB_EVENT_NAME:-} == workflow_dispatch && -n ${RUNNER_TEMP:-} &&
     "$HOME" == /Users/runner ]] || fail "Requires a disposable GitHub-hosted arm64 Mac."
}

platform_prepare() {
  require_hosted_runner
  select_xcode
  free_disk_mac
  # GNU tar and zstd pack the tree for the next job; the image has them.
  if ! command -v gtar > /dev/null || ! command -v zstd > /dev/null; then
    brew install gnu-tar zstd
  fi
}

# Keeps one Xcode, XCODE_VERSION's, at XCODE_APP, and deletes the others (tens
# of GB). A missing Xcode must stop the job before cleanup.
select_xcode() {
  local want="/Applications/Xcode_${XCODE_VERSION}.app" keep app
  if [[ ! -d "$want" ]]; then
    fail "Expected Xcode $XCODE_VERSION on this image"
  fi
  keep="$(cd "$want" && pwd -P)"
  for app in /Applications/Xcode*.app; do
    if [[ -L "$app" ]]; then
      sudo rm -f "$app"
    elif [[ "$app" != "$keep" ]]; then
      echo "Deleting $app"
      sudo rm -rf "$app"
    fi
  done
  sudo mv "$keep" "$XCODE_APP"
  sudo xcode-select --switch "$XCODE_APP"
  xcodebuild -version
  xcrun --sdk macosx --show-sdk-path
}

# Simulators, the Android and .NET SDKs and the tool caches: tens of GB that
# Chromium does not need. At best; a failure here only costs space.
free_disk_mac() {
  local tool
  xcrun simctl delete all > /dev/null 2>&1 || true
  sudo xcrun simctl runtime delete all > /dev/null 2>&1 || true
  sudo rm -rf "${ANDROID_HOME:-$HOME/Library/Android/sdk}" "$HOME/.dotnet"
  # Keeps Python, which actions/setup-python installs there.
  for tool in "${RUNNER_TOOL_CACHE:-$HOME/hostedtoolcache}"/*; do
    if [[ "$(basename "$tool")" != Python ]]; then sudo rm -rf "$tool"; fi
  done
}

source "$ROOT/scripts/checkpoint.sh"
platform_cpus() { sysctl -n hw.ncpu; }

fetch() {
  [[ ! -e "$WORK" ]] || fail "Checkout directory already exists"
  mkdir "$WORK"
  python3 "$ROOT/scripts/recipe.py" fetch "$WORK" "$VARIANT"
  prune
  count_steps
}

count_steps() {
  local plan="${RUNNER_TEMP:-/tmp}/ninja-plan.txt" steps
  "$NINJA" -C "$OUT" -n "${BUILD_TARGETS[@]}" > "$plan"
  steps="$(grep -c '^\[' "$plan" || true)"
  echo "Ninja has $steps steps to run. The first ones:"
  grep '^\[' "$plan" | head -n 40 || true
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    echo "Ninja has **$steps** steps to run for ${BUILD_TARGETS[*]}." >> "$GITHUB_STEP_SUMMARY"
  fi
}

prune() {
  local trash="$WORK/pruned" dir
  mkdir -p "$trash"
  for dir in $PRUNE_DIRS; do
    [[ -d "$SRC/$dir" ]] || continue
    if grep -qF "../../$dir/" "$OUT/build.ninja.d"; then
      echo "Keeping $dir: gn reads files from it"
      continue
    fi
    mkdir -p "$trash/$(dirname "$dir")"
    mv "$SRC/$dir" "$trash/$dir"
  done
  if "$NINJA" -C "$OUT" -n "${BUILD_TARGETS[@]}" > /dev/null; then
    rm -rf "$trash"
    return
  fi
  echo "::warning::The build needs files from $PRUNE_DIRS; keeping them."
  for dir in $PRUNE_DIRS; do
    if [[ -d "$trash/$dir" ]]; then mv "$trash/$dir" "$SRC/$dir"; fi
  done
  rm -rf "$trash"
}

build() {
  export DEPOT_TOOLS_UPDATE=0
  local stop budget stopped="${RUNNER_TEMP:-/tmp}/ninja-stopped" ninja_pid watchdog rc=0
  stop=$(( ${JOB_START:?JOB_START is required} + ${BUILD_UNTIL_MINUTE:-300} * 60 ))
  budget=$(( stop - $(date +%s) ))
  rm -f "$stopped"
  if (( budget < 600 )); then
    echo "Less than 10 minutes left, leaving the build to the next job"
    output status=running
    return
  fi
  echo "Building for at most $(( budget / 60 )) minutes. Disk: $(disk)"

  # Ninja carries on by design: stopped, the next job's ninja redoes only the
  # steps that did not finish. A watchdog stops it when the time is up.
  NINJA_STATUS="[%p %f/%t %e] " "$NINJA" -C "$OUT" -j "$(platform_cpus)" "${BUILD_TARGETS[@]}" &
  ninja_pid=$!
  (
    sleep "$budget"
    kill -0 "$ninja_pid" || exit 0
    touch "$stopped"
    kill -TERM "$ninja_pid"
    # Ninja exits within seconds; this is only the backstop.
    sleep 600
    kill -KILL "$ninja_pid"
  ) 2> /dev/null &
  watchdog=$!
  wait "$ninja_pid" || rc=$?
  kill "$watchdog" 2> /dev/null || true
  wait "$watchdog" 2> /dev/null || true

  echo "Disk: $(disk)"
  if [[ -f "$stopped" ]]; then
    output status=running
  elif (( rc == 0 )); then
    output status=finished
  else
    fail "ninja failed with exit code $rc."
  fi
}

save() {
  rm -rf "$STATE_DIR"
  mkdir -p "$STATE_DIR"
  pack_checkpoint "$STATE_DIR" "$WORK" --remove-files
  du -sh "$STATE_DIR"
}

restore() {
  unpack_checkpoint "$STATE_DIR" "$(dirname "$WORK")"
  [[ -d "$OUT" ]] || fail "The unpacked tree has no $OUT."
  python3 "$ROOT/scripts/recipe.py" verify "$WORK" "$VARIANT"
  echo "Disk: $(disk)"
}

case "${1:-}" in
  config) exec python3 "$ROOT/scripts/recipe.py" config "$VARIANT" ;;
  prepare|fetch|restore|build|distrib|save) require_hosted_runner ;;
  *) fail "Expected config, prepare, fetch, restore, build, distrib or save" ;;
esac
if [[ "$1" != fetch ]]; then export DEPOT_TOOLS_UPDATE=0; fi
case "$1" in
  prepare) platform_prepare; disk ;;
  distrib) python3 "$ROOT/scripts/recipe.py" distrib "$WORK" "$VARIANT" "$DIST_DIR" ;;
  *) "$1" ;;
esac
