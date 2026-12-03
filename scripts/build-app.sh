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
app="$PWD/dist/PRMonitor.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin/PRMonitor" "$app/Contents/MacOS/PRMonitor"
cp Info.plist "$app/Contents/Info.plist"
# Keep SwiftPM resources inside the application bundle.
for bundle in "$bin"/*.bundle; do
  [[ -d "$bundle" ]] || continue
  ditto "$bundle" "$app/Contents/Resources/$(basename "$bundle")"
done
# For local use; use SIGNING_IDENTITY for a stable Developer ID signature.
codesign --force --sign "${SIGNING_IDENTITY:--}" "$app"
echo "$app"
