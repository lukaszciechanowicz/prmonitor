#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
repo="lukaszciechanowicz/prmonitor"
if [[ $# -ne 1 ]]; then
  echo "Usage: $0 dist/PRMonitor-<major.minor.patch>-arm64.zip" >&2
  echo "Push the source commit first. This uploads a release and generates its pinned Casks/prmonitor.rb." >&2
  exit 2
fi
archive="$1"
if [[ ! -f "$archive" ]]; then
  echo "Archive not found: $archive" >&2
  exit 1
fi
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
unzip -p "$archive" PRMonitor.app/Contents/Info.plist > "$work/Info.plist"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$work/Info.plist")"
executable="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$work/Info.plist")"
if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || "$executable" != PRMonitor ]]; then
  echo "Expected a PRMonitor archive with a numeric major.minor.patch app version." >&2
  exit 1
fi
asset_name="PRMonitor-$version-arm64.zip"
if [[ "$(basename "$archive")" != "$asset_name" ]]; then
  echo "Archive filename must match its app version: $asset_name" >&2
  exit 1
fi
tag="v$version"
sha256="$(shasum -a 256 "$archive" | cut -d ' ' -f 1)"
commit="$(git rev-parse HEAD)"
# Refuse to create a tag for a commit that has not been pushed to this repository.
remote_commit="$(gh api "repos/$repo/commits/$commit" --jq .sha)"
if [[ "$remote_commit" != "$commit" ]]; then
  echo "Push the source commit to $repo before publishing." >&2
  exit 1
fi
release_id="$(gh api --paginate "repos/$repo/releases" --jq ".[] | select(.tag_name == \"$tag\") | .id")"
if [[ -z "$release_id" ]]; then
  # Draft first: a failed upload does not expose an empty published release.
  gh release create "$tag" --repo "$repo" --target "$commit" --title "PRMonitor $version" --generate-notes --draft
  release_id="$(gh api --paginate "repos/$repo/releases" --jq ".[] | select(.tag_name == \"$tag\") | .id")"
fi
asset_metadata() {
  gh api "repos/$repo/releases/$release_id/assets" \
    --jq ".[] | select(.name == \"$asset_name\") | [.id, (.digest // \"\")] | @tsv"
}
metadata="$(asset_metadata)"
if [[ -z "$metadata" ]]; then
  gh release upload "$tag" "$archive" --repo "$repo"
  metadata="$(asset_metadata)"
fi
IFS=$'\t' read -r asset_id remote_digest <<< "$metadata"
if [[ ! "$asset_id" =~ ^[0-9]+$ ]]; then
  echo "GitHub did not return a release asset ID for $asset_name." >&2
  exit 1
fi
# Existing assets are immutable here: never replace an asset behind a published cask URL.
if [[ -z "$remote_digest" ]]; then
  gh release download "$tag" --repo "$repo" --pattern "$asset_name" --dir "$work"
  remote_digest="sha256:$(shasum -a 256 "$work/$asset_name" | cut -d ' ' -f 1)"
fi
if [[ "$remote_digest" != "sha256:$sha256" ]]; then
  echo "The uploaded asset differs from the local archive. Publish a new app version; do not overwrite it." >&2
  exit 1
fi
# Public releases use the normal URL; private releases can use authenticated API download.
# Only an environment lookup is written to the cask; no credential is persisted.
cat > "$work/prmonitor.rb" <<EOF
cask "prmonitor" do
  version "$version"
  sha256 "$sha256"

  if ENV["HOMEBREW_GITHUB_API_TOKEN"].to_s.empty?
    url "https://github.com/$repo/releases/download/v#{version}/PRMonitor-#{version}-arm64.zip"
  else
    url "https://api.github.com/repos/$repo/releases/assets/$asset_id",
        header: [
          "Accept: application/octet-stream",
          "Authorization: Bearer #{ENV.fetch("HOMEBREW_GITHUB_API_TOKEN")}",
        ]
  end
  name "PRMonitor"
  desc "Menu bar monitor for pull requests and Spacelift stacks"
  homepage "https://github.com/$repo"

  depends_on arch: :arm64
  depends_on macos: ">= :sonoma"
  depends_on formula: "gh"

  container type: :zip
  app "PRMonitor.app"

  caveats <<~EOS
    Public releases need no token. Private downloads require HOMEBREW_GITHUB_API_TOKEN with read access to $repo.
    Ad-hoc signing is not Developer ID signing or notarization. Gatekeeper remains enabled;
    macOS may require explicit approval in System Settings > Privacy & Security after opening the app.
  EOS
end
EOF
is_draft="$(gh api "repos/$repo/releases/$release_id" --jq .draft)"
if [[ "$is_draft" == true ]]; then
  gh release edit "$tag" --repo "$repo" --draft=false
fi
mkdir -p "$root/Casks"
mv "$work/prmonitor.rb" "$root/Casks/prmonitor.rb"
printf 'Published %s and generated Casks/prmonitor.rb (SHA256 %s).\n' "$tag" "$sha256"
echo "Commit and push Casks/prmonitor.rb separately to update the Homebrew tap."
