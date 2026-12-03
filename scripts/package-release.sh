#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
if [[ $# -gt 1 ]]; then
  echo "Usage: $0 [path/to/PRMonitor.app]" >&2
  exit 2
fi
app="${1:-$root/dist/PRMonitor.app}"
plist="$app/Contents/Info.plist"
if [[ "$(basename "$app")" != PRMonitor.app || ! -f "$plist" ]]; then
  echo "Expected a built PRMonitor.app bundle; run scripts/build-app.sh first." >&2
  exit 1
fi
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")"
executable="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$plist")"
if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || "$executable" != PRMonitor ]]; then
  echo "Expected PRMonitor with a numeric major.minor.patch app version." >&2
  exit 1
fi
if [[ "$(lipo -archs "$app/Contents/MacOS/$executable")" != arm64 ]]; then
  echo "This release package requires an arm64-only executable." >&2
  exit 1
fi
codesign --verify --deep --strict "$app"
mkdir -p "$root/dist"
archive="$root/dist/PRMonitor-$version-arm64.zip"
if [[ -e "$archive" ]]; then
  echo "Refusing to overwrite $archive; remove an unpublished archive explicitly to rebuild it." >&2
  exit 1
fi
work="$(mktemp -d "$root/dist/.package-release.XXXXXX")"
trap 'rm -rf "$work"' EXIT
# Preserve signed bundle files, without local extended attributes or resource forks.
ditto -c -k --norsrc --noextattr --noqtn --keepParent "$app" "$work/PRMonitor-$version-arm64.zip"
mv "$work/PRMonitor-$version-arm64.zip" "$archive"
shasum -a 256 "$archive"
echo "Gatekeeper remains enabled. Ad-hoc signing is not Developer ID signing or notarization." >&2
