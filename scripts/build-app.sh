#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
configuration="${1:-release}"
if [[ "$configuration" != release && "$configuration" != debug ]]; then
  echo "Usage: $0 [release|debug]" >&2
  exit 2
fi
swift build -c "$configuration"
bin="$(swift build -c "$configuration" --show-bin-path)"
mkdir -p "$PWD/dist"
staging="$(mktemp -d "$PWD/dist/.app-build.XXXXXX")"
trap 'rm -rf "$staging"' EXIT
destination="$PWD/dist/PRMonitor.app"
app="$staging/PRMonitor.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin/PRMonitor" "$app/Contents/MacOS/PRMonitor"
if [[ "$configuration" == release ]]; then strip -S "$app/Contents/MacOS/PRMonitor"; fi
cp Info.plist "$app/Contents/Info.plist"
cp assets/app-icon/PRMonitor.icns "$app/Contents/Resources/PRMonitor.icns"
# Copy only the assets required at runtime, never an old bundle or local settings.
cp Sources/PRMonitor/Resources/github-mark.svg "$app/Contents/Resources/github-mark.svg"
cp Sources/PRMonitor/Resources/Octicons-LICENSE.txt "$app/Contents/Resources/Octicons-LICENSE.txt"
# For local use; use SIGNING_IDENTITY for a stable Developer ID signature.
codesign --force --sign "${SIGNING_IDENTITY:--}" "$app"
if [[ -e "$destination" ]]; then mv "$destination" "$staging/previous.app"; fi
mv "$app" "$destination"
echo "$destination"
