#!/usr/bin/env bash
set -euo pipefail

OUTPUT_FILE="${GITHUB_OUTPUT:-/tmp/update-outputs.env}"
: >"$OUTPUT_FILE"
output() { echo "$1=$2" >>"$OUTPUT_FILE"; }
log() { echo "==> $*" >&2; }
warn() { echo "::warning::$*" >&2; }
err() { echo "::error::$*" >&2; }

check_suite() {
  local clog rc
  clog=$(mktemp)
  nix flake check --no-eval-cache --print-build-logs 2>&1 | tee "$clog"
  rc=${PIPESTATUS[0]}
  if [ "$rc" -eq 0 ]; then
    rm -f "$clog"
    return 0
  fi
  err "Check suite failed"
  if grep -qE "Cannot build '/nix/store/[^']+\.drv'" "$clog"; then
    output "error_type" "build-error"
  else
    output "error_type" "eval-error"
  fi
  rm -f "$clog"
  return 1
}

CONFIG=$(cat .github/update.json)
HOST=$(echo "$CONFIG" | jq -r '.upstream.host')
OWNER=$(echo "$CONFIG" | jq -r '.upstream.owner')
REPO=$(echo "$CONFIG" | jq -r '.upstream.repo')
BRANCH=$(echo "$CONFIG" | jq -r '.upstream.branch // "master"')
PACKAGE=$(echo "$CONFIG" | jq -r '.package')
output "package_name" "$PACKAGE"
output "upstream_url" "https://$HOST/$OWNER/$REPO"

CURRENT_REV=$(grep -oP 'rev\s*=\s*"\K[0-9a-f]+' package.nix | head -1 || true)
CURRENT_VERSION=$(grep -oP 'version\s*=\s*"\K[^"]+' package.nix | head -1 || true)
CURRENT_HASH=$(grep -oP 'hash\s*=\s*"\Ksha256-[^"]+' package.nix | head -1 || true)
BUNDLED=$(sed -n '/^  bundled = \[$/,/^  \]$/s/^    "\(.*\)"$/\1/p' package.nix)
if [ -z "$CURRENT_REV" ] || [ -z "$CURRENT_VERSION" ] || [ -z "$CURRENT_HASH" ] || [ -z "$BUNDLED" ]; then
  err "Could not read current rev/version/hash or the bundled list from package.nix"
  output "updated" "false"
  output "error_type" "version-read"
  exit 1
fi
output "old_version" "$CURRENT_VERSION"
log "Current: $CURRENT_VERSION ($CURRENT_REV)"

API="https://$HOST/api/v1/repos/$OWNER/$REPO/branches/$BRANCH"
BRANCH_JSON=$(curl -sfL --retry 3 --retry-all-errors "$API" 2>/dev/null) || {
  warn "Failed to reach Gitea API: $API"
  output "updated" "false"
  exit 2
}
NEW_REV=$(echo "$BRANCH_JSON" | jq -r '.commit.id // empty')
NEW_DATE=$(echo "$BRANCH_JSON" | jq -r '.commit.timestamp // empty' | cut -dT -f1)
if [ -z "$NEW_REV" ] || [ -z "$NEW_DATE" ]; then
  warn "Gitea API response missing commit id / timestamp"
  output "updated" "false"
  exit 2
fi

if [ "$NEW_REV" = "$CURRENT_REV" ]; then
  log "Already up to date ($CURRENT_REV)"
  output "updated" "false"
  exit 0
fi

# The base is upstream's newest release tag, refetched on every bump. Reading
# it back out of CURRENT_VERSION only echoes whatever it was first set to,
# which is how this package kept calling itself 0.2.0-rc2 long after upstream
# shipped 0.2.0 and 0.2.1. The shape filter is not optional: this upstream
# carries tags like test-tag2, 0.0.3.git and 0.0.4.test, and a plain version
# sort ranks every one of them above the newest release.
TAGS_API="https://$HOST/api/v1/repos/$OWNER/$REPO/tags?limit=100"
TAGS_JSON=$(curl -sfL --retry 3 --retry-all-errors "$TAGS_API" 2>/dev/null) || {
  warn "Failed to reach the Gitea tags API: $TAGS_API"
  output "updated" "false"
  exit 2
}
BASE=$(echo "$TAGS_JSON" | jq -r '.[].name // empty' | sed 's/^v//' |
  { grep -E '^[0-9]+(\.[0-9]+)+$' || true; } | sort -V | tail -1)
if [ -z "$BASE" ]; then
  err "upstream published no release-shaped tag to base the snapshot version on"
  output "updated" "false"
  output "error_type" "config-error"
  exit 1
fi
NEW_VERSION="${BASE}-unstable-${NEW_DATE}"
output "new_version" "$NEW_VERSION"
output "updated" "true"
log "Update: $CURRENT_REV -> $NEW_REV  ($CURRENT_VERSION -> $NEW_VERSION)"

sed -i "s|rev = \"${CURRENT_REV}\"|rev = \"${NEW_REV}\"|" package.nix
sed -i "s|version = \"${CURRENT_VERSION}\"|version = \"${NEW_VERSION}\"|" package.nix

MANIFEST_URL="https://$HOST/$OWNER/$REPO/raw/commit/$NEW_REV/cpmfile.json"
if ! curl -sfL --retry 3 --retry-all-errors "$MANIFEST_URL" -o deps/cpmfile.json ||
  ! jq -e 'type == "object"' deps/cpmfile.json >/dev/null; then
  err "Could not fetch a JSON object from $MANIFEST_URL"
  output "error_type" "cpmfile-fetch"
  exit 1
fi
log "Vendored cpmfile.json at $NEW_REV ($(jq 'keys | length' deps/cpmfile.json) entries)"

DROPPED=$(jq -r --arg bundled "$BUNDLED" '($bundled | split("\n")) - keys | .[]' deps/cpmfile.json)
for name in $DROPPED; do
  sed -i "/^    \"$name\"\$/d" package.nix
  log "Upstream no longer bundles $name: dropped from package.nix"
done

GRADLE_URL="https://$HOST/$OWNER/$REPO/raw/commit/$NEW_REV/src/android/app/build.gradle.kts"
if ! GRADLE=$(curl -sfL --retry 3 --retry-all-errors "$GRADLE_URL") ||
  ! ANDROID=$(jq -ne --arg gradle "$GRADLE" '$gradle | {
    cmake: capture("cmake \\{\\s+version = \"(?<v>[^\"]+)\"").v,
    jdk: capture("sourceCompatibility = JavaVersion\\.VERSION_(?<v>[0-9]+)").v,
    ndk: capture("ndkVersion = \"(?<v>[^\"]+)\"").v
  }'); then
  err "Could not read the CMake, JDK and NDK versions from $GRADLE_URL"
  output "error_type" "android-versions"
  exit 1
fi
printf '%s\n' "$ANDROID" >deps/android.json
log "Android shell: $(jq -r 'to_entries | map("\(.key) \(.value)") | join(", ")' deps/android.json)"

DUMMY_HASH="sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
sed -i "s|hash = \"${CURRENT_HASH}\"|hash = \"${DUMMY_HASH}\"|" package.nix
BUILD_OUTPUT=$(nix build .#default --no-link 2>&1 || true)
NEW_HASH=$(echo "$BUILD_OUTPUT" | grep -oP 'got:\s+\Ksha256-\S+' | head -1 || true)
if [ -z "$NEW_HASH" ]; then
  printf '%s\n' "$BUILD_OUTPUT" | tail -n 40 >&2
  if grep -q 'hash mismatch in fixed-output' <<<"$BUILD_OUTPUT"; then
    err "The source fetch failed without a new hash; the build output is above"
    output "error_type" "hash-extraction"
  else
    err "The build failed before the source was fetched, so no new hash exists: package.nix bundles a dependency that upstream's cpmfile.json at $NEW_REV does not list, or an entry of that file cannot be fetched. The build output is above"
    output "error_type" "eval-error"
  fi
  exit 1
fi
MISMATCH_COUNT=$(echo "$BUILD_OUTPUT" | grep -c 'hash mismatch in fixed-output' || true)
if [ "$MISMATCH_COUNT" -gt 1 ]; then
  err "More than one fixed-output hash mismatched: a cpmfile.json hash disagrees with its archive; manual review needed"
  output "error_type" "cpm-deps-drift"
  exit 1
fi
sed -i "s|hash = \"${DUMMY_HASH}\"|hash = \"${NEW_HASH}\"|" package.nix
log "eden source hash: $NEW_HASH"

log "Step 1/2: nix flake check"
if ! check_suite; then
  exit 1
fi

log "Step 2/2: nix build (full)"
if ! nix build .#default --no-link --print-build-logs 2>&1; then
  err "Build failed at $NEW_VERSION"
  output "error_type" "build-error"
  exit 1
fi

log "Update verified: $CURRENT_VERSION -> $NEW_VERSION"
exit 0
