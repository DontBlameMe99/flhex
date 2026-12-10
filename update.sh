#!/usr/bin/env bash
# Resolve the newest stable release asset for each entry in sources.json
# and write releases.json atomically.
#
# Uses gh (GitHub API) and jq. curl and sha256sum are only used by the
# fallback path taken when an asset has no API digest.
#
# Usage: ./update.sh [--force]
#   --force  allow writing a version lower than the one in releases.json
#
# Test knob: UPDATE_FORCE_DOWNLOAD=1 forces the download fallback path
# even when the API provides a digest, so that path can be exercised.
set -euo pipefail

force=0
for arg in "$@"; do
  case "$arg" in
    --force)
      force=1
      ;;
    -h | --help)
      printf 'Usage: %s [--force]\n' "$0"
      exit 0
      ;;
    *)
      printf 'error: unknown argument: %s\n' "$arg" >&2
      printf 'Usage: %s [--force]\n' "$0" >&2
      exit 2
      ;;
  esac
done

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
sources_file="$script_dir/sources.json"
releases_file="$script_dir/releases.json"

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

command -v gh >/dev/null 2>&1 || die "gh is not installed or not on PATH"
command -v jq >/dev/null 2>&1 || die "jq is not installed or not on PATH"

[[ -f "$sources_file" ]] || die "sources.json not found next to update.sh"

# Validate sources.json up front so a malformed file never touches releases.json.
jq -e 'type == "object" and length > 0' "$sources_file" >/dev/null ||
  die "sources.json must be a non-empty JSON object"

# Work on a copy in the same directory so the final mv is atomic (same
# filesystem). releases.json is only replaced after every entry succeeds.
work_file="$(mktemp "$script_dir/.releases.json.tmp.XXXXXX")"
tmp_entry_file=""
cleanup() {
  rm -f "$work_file"
  if [[ -n "$tmp_entry_file" ]]; then
    rm -f "$tmp_entry_file"
  fi
}
trap cleanup EXIT

if [[ -f "$releases_file" ]]; then
  jq -e 'type == "object"' "$releases_file" >/dev/null ||
    die "releases.json exists but is not a JSON object"
  cp "$releases_file" "$work_file"
else
  printf '{}\n' >"$work_file"
fi

names="$(jq -r 'keys[]' "$sources_file")"

while IFS= read -r name; do
  [[ -n "$name" ]] || continue

  repo="$(jq -r --arg n "$name" '.[$n].repo // empty' "$sources_file")"
  asset_regex="$(jq -r --arg n "$name" '.[$n].asset_regex // empty' "$sources_file")"

  [[ -n "$repo" ]] || die "sources.json: entry '$name' has no repo"
  [[ "$repo" =~ ^[^/[:space:]]+/[^/[:space:]]+$ ]] ||
    die "sources.json: entry '$name' repo '$repo' is not of the form owner/repo"
  [[ -n "$asset_regex" ]] || die "sources.json: entry '$name' has no asset_regex"

  printf ':: %s (%s)\n' "$name" "$repo" >&2

  # List recent releases. The API returns them newest first. Do not use
  # releases/latest: this repo mixes app, SDK, model and beta releases, and
  # "latest" can point at a release with no .deb asset.
  releases_json="$(gh api "repos/${repo}/releases?per_page=30")" ||
    die "gh api failed for repos/$repo/releases"

  # First release that is not a draft, not a prerelease, and has an asset
  # matching asset_regex. Its first matching asset is the selection.
  # Dev builds of hex are not published as GitHub releases (see README), and
  # if they were prereleases the prerelease filter would exclude them anyway.
  selected="$(printf '%s' "$releases_json" | jq -c --arg regex "$asset_regex" '
    (
      [
        .[]
        | select(.draft == false and .prerelease == false)
        | (.assets // []) as $assets
        | [$assets[] | select(.name | test($regex))] as $matching
        | select($matching | length > 0)
        | $matching[0]
      ]
      | first
    ) // empty
  ')" || die "failed to parse releases for $repo"

  [[ -n "$selected" ]] ||
    die "no non-draft, non-prerelease release of $repo has an asset matching '$asset_regex'"

  asset_name="$(printf '%s' "$selected" | jq -r '.name // empty')"
  url="$(printf '%s' "$selected" | jq -r '.browser_download_url // empty')"
  digest="$(printf '%s' "$selected" | jq -r '.digest // empty')"

  [[ -n "$asset_name" ]] || die "selected asset for $name has no name"
  [[ -n "$url" ]] || die "selected asset $asset_name for $name has no browser_download_url"

  # Version comes from the asset name via the named capture group, not the tag.
  version="$(jq -Rrn --arg n "$asset_name" --arg regex "$asset_regex" '
    ($n | capture($regex) | .version) // empty
  ' 2>/dev/null)" || die "asset_regex '$asset_regex' does not match asset name '$asset_name' with a 'version' capture"
  [[ -n "$version" && "$version" != "null" ]] ||
    die "could not extract a version from asset name '$asset_name' using regex '$asset_regex'"

  if [[ -z "$digest" || "$digest" == "null" || "${UPDATE_FORCE_DOWNLOAD:-0}" == "1" ]]; then
    # Fallback: the API digest is missing (or forced for testing). Download
    # the asset and hash it locally. This path is exercised by the
    # UPDATE_FORCE_DOWNLOAD=1 test knob.
    printf 'warning: %s: asset %s has no sha256 digest from the API, downloading it to compute sha256\n' "$name" "$asset_name" >&2
    command -v curl >/dev/null 2>&1 || die "digest missing and curl is not available for the fallback download"
    command -v sha256sum >/dev/null 2>&1 || die "digest missing and sha256sum is not available for the fallback"
    tmp_entry_file="$(mktemp "$script_dir/.asset.tmp.XXXXXX")"
    curl -fsSL --retry 3 -o "$tmp_entry_file" "$url" ||
      die "fallback download failed for $url"
    sha256_output="$(sha256sum "$tmp_entry_file")"
    sha256="${sha256_output%% *}"
    rm -f "$tmp_entry_file"
    tmp_entry_file=""
  else
    sha256="${digest#sha256:}"
  fi
  sha256="${sha256,,}"

  # Validate before writing anything.
  [[ "$sha256" =~ ^[0-9a-f]{64}$ ]] ||
    die "invalid sha256 for $name (asset $asset_name): '$sha256'"
  case "$url" in
    "https://github.com/${repo}/releases/download/"*) ;;
    *) die "unexpected url for $name: $url" ;;
  esac
  [[ -n "$version" ]] || die "empty version for $name"

  # Downgrade guard: never move backwards unless --force was given.
  current_version=""
  if [[ -f "$releases_file" ]]; then
    current_version="$(jq -r --arg n "$name" '.[$n].version // empty' "$releases_file")"
  fi
  if [[ -n "$current_version" && "$current_version" != "null" && "$current_version" != "$version" && "$force" -ne 1 ]]; then
    lowest="$(printf '%s\n%s\n' "$current_version" "$version" | sort -V | head -n 1)"
    if [[ "$lowest" == "$version" ]]; then
      die "refusing to downgrade $name from $current_version to $version (run with --force to allow it)"
    fi
  fi

  entry_json="$(jq -cn --arg version "$version" --arg url "$url" --arg sha256 "$sha256" \
    '{version: $version, url: $url, sha256: $sha256}')"

  next_file="$(mktemp "$script_dir/.releases.json.tmp.XXXXXX")"
  jq --arg n "$name" --argjson entry "$entry_json" '.[$n] = $entry' "$work_file" >"$next_file"
  mv "$next_file" "$work_file"

  printf '    %s %s\n' "$version" "$sha256" >&2
done <<<"$names"

# Final validation of the whole output, then an atomic replace.
jq -e 'type == "object"' "$work_file" >/dev/null || die "generated releases.json is not a JSON object"
chmod 644 "$work_file"
mv "$work_file" "$releases_file"
trap - EXIT
