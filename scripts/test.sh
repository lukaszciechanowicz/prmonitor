#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
args=()
developer="$(xcode-select -p)"
frameworks="$developer/Library/Developer/Frameworks"
plugin="$developer/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib"
# Standalone Command Line Tools ship Testing outside the usual Xcode layout.
# Pass its framework and macro plugin paths explicitly when that layout exists.
if [[ -d "$frameworks/Testing.framework" && -f "$plugin" ]]; then
  args+=(-Xswiftc -F -Xswiftc "$frameworks")
  args+=(-Xswiftc -load-plugin-library -Xswiftc "$plugin")
  args+=(-Xlinker -rpath -Xlinker "$frameworks")
fi
swift test --disable-xctest "${args[@]}" \
  --filter 'GitHubClientTests|SpaceliftClientTests|MonitorSummaryTests|StackAssociationsTests|GitHubBrowserLoginTests|SpaceliftBrowserLoginTests|ConfigurationTests' "$@"
