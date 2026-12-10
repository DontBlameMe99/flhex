# flhex releases

This repo tracks the latest stable Linux release of [anomalyco/hex](https://github.com/anomalyco/hex) and publishes its download URL, version, and SHA256 hash as JSON in `releases.json`.

```json
{
  "hex": {
    "version": "3.7.0",
    "url": "https://github.com/anomalyco/hex/releases/download/v3.7.0/hex-3.7.0-linux-x64.deb",
    "sha256": "305440e11a2e9282f86fca9f3622072b05cf8ee4f71b2f42dd0781120a43f2a8"
  }
}
```

A Nix flake consumes this repo as a locked, non-flake input. Running `nix flake update releases` in that flake then moves hex to the newest tracked release with no manual pinning.

## Why this repo exists

Pure Nix evaluation cannot fetch a URL whose hash it does not already know, and a flake input URL cannot be computed. Something outside Nix has to resolve "latest" and commit the result. This repo does that resolution and commits it. The consuming flake locks this repo by git revision, so any single revision is immutable.

GitHub reports a SHA256 digest for each release asset in the REST API (`assets[].digest`, formatted `sha256:<hex>`). The digest is computed when the asset is uploaded and does not change afterwards. `update.sh` uses that digest directly and does not download the asset in the normal path.

## What `update.sh` does

For each entry in `sources.json`, `update.sh`:

1. Lists recent releases with `gh api "repos/<repo>/releases?per_page=30"`.
2. Picks the first release (the API returns newest first) that is not a draft, not a prerelease, and has an asset whose name matches `asset_regex`.
3. Takes the version from the named capture group `version` in the asset name, not from the tag. Tag formats vary over time, asset names are the stable contract.
4. Emits `{version, url, sha256}` with `sha256` as lowercase hex with the `sha256:` prefix stripped.
5. Validates the result and writes `releases.json` atomically (temp file in the same directory, then `mv`). Other entries already in `releases.json` are preserved.

It fails loudly with a nonzero exit and no file changes if the API call fails, if no release matches, if the version cannot be extracted, or if the hash is not 64 lowercase hex characters. It also refuses to move any entry to a lower version than the one already recorded, comparing with `sort -V`. Pass `--force` to allow a downgrade. The workflow exposes this as the `force` input of `workflow_dispatch`.

If a selected asset has no digest from the API, the script logs a warning and falls back to downloading the asset with `curl` and hashing it with `sha256sum`. That path is exercised by setting `UPDATE_FORCE_DOWNLOAD=1`, which forces the fallback even when a digest exists.

`releases/latest` is never used. The hex repo mixes app releases with other release kinds, and "latest" means the newest non-draft, non-prerelease release, which may have no `.deb` asset. Checking the live repo shows app tags such as `v3.7.0` and historically `app-v2.3.1`, SDK tags such as `@kitlangton/hex@0.3.0` with no assets, model releases such as `ios-cohere-nano-v1` that are not prereleases and have no `.deb`, and a stream of prerelease tags such as `ios-beta-<hash>` and `android-preview-<n>`. Filtering on draft, prerelease, and the asset regex handles all of these.

Hex dev builds do not appear as GitHub releases. There is no dev-tagged release in the repo, and the dev alias `https://anoma.ly/hex/download/dev/linux-x64-deb` resolves to a file hash that matches no GitHub release asset. Dev builds are served only through that mutable alias. This tracker only reads GitHub releases and only stable ones, so it cannot select a dev build.

One limit to know about. The script reads the 30 most recent releases. The hex repo publishes many beta releases, so if more than 30 releases land between two app releases, the newest app release can fall out of that window. The script then fails loudly instead of writing anything wrong. Raise `per_page` in `update.sh` if that ever happens.

## Trust model

This repo is a trusted pointer, and it is worth being precise about what that means.

- The URL and hash in `releases.json` come from the GitHub API digest for the named asset in the upstream repo. The hash is the one GitHub computed at upload time.
- `nix flake update releases` moves the lock in the consuming flake to a new revision of this repo. The diff to `releases.json` in that lock update is small and reviewable before committing the lock change.
- Whoever can commit to this repo can point `url` and `sha256` at anything, and `fetchurl` will happily verify a malicious file against a hash taken from the same file. Hash checking protects against corruption and against upstream asset replacement only while the commits here stay trustworthy.
- Keep commits to this repo limited to the scheduled workflow and manual review. Do not commit `releases.json` changes by hand without checking the version and URL by eye.

Mutable aliases such as `https://anoma.ly/hex/download/linux-x64-deb` are never used. They can point at different content tomorrow, which is exactly what a locked hash is meant to prevent.

## Adding a source

Add an entry to `sources.json`. The `asset_regex` is a jq (Oniguruma) regular expression matched against the asset name, and it must contain a named capture group called `version`.

```json
{
  "hex": {
    "repo": "anomalyco/hex",
    "asset_regex": "^hex-(?<version>.+)-linux-x64\\.deb$"
  },
  "ranki": {
    "repo": "<owner>/<repo>",
    "asset_regex": "^ranki-(?<version>.+)-linux-x64\\.tar\\.gz$"
  }
}
```

Then run `./update.sh` locally (`gh auth login` required) and commit `sources.json` and `releases.json` together. The downgrade guard, validation, and atomic write apply to every entry. The workflow commit message lists each updated entry, for example `chore: update hex to 3.7.0`.

## Consuming this repo from Nix

In `flake.nix`:

```nix
releases = {
  url = "github:<owner>/<repo>";
  flake = false;
};
```

In the hex Home Manager module (the existing derivation uses a custom `unpackPhase` that runs `ar x $src; tar xf data.tar.gz`; keep it, it works with a `fetchurl` src):

```nix
release = (builtins.fromJSON (builtins.readFile (inputs.releases + "/releases.json"))).hex;

package = pkgs.stdenvNoCC.mkDerivation {
  pname = "hex";
  inherit (release) version;
  src = pkgs.fetchurl {inherit (release) url sha256;};
  # rest of the derivation unchanged
};
```

Update command: `nix flake update releases`.

## Scheduled updates and their limits

`.github/workflows/update.yml` runs every 6 hours and on manual `workflow_dispatch`. It commits and pushes only when `releases.json` changes. It runs as `github-actions[bot]` with `contents: write` permission and no other permissions.

Two GitHub behaviours matter here:

- Scheduled workflows in public repositories are automatically disabled when no repository activity has occurred for 60 days. GitHub's documentation does not define exactly what counts as activity, and it does not say whether a workflow's own runs or commits count. In practice this repo only gets a commit when upstream ships a new release, so a long quiet stretch upstream can still trip the limit. If updates stop, check the Actions tab, re-enable the workflow there or with `gh workflow enable update.yml`, and run it once with `workflow_dispatch`.
- Scheduled runs can be delayed or dropped under load, especially at the start of an hour. The cron therefore runs at minute 17. If a release has not appeared after a few hours, start the workflow manually from the Actions tab.

## Local use

```sh
gh auth login
./update.sh          # normal update
./update.sh --force  # allow a downgrade
```
