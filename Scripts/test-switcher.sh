#!/usr/bin/env bash
# The switcher's geometry: where the arrow keys actually put things on screen.
#
# The third suite on `Scripts/editor-probe.swift`, alongside the command matrix and the markdown
# suite. It exists because the switcher's bugs are geometric — a row can be selected, ordered and
# rendered correctly and still be sitting under a gradient — and only a real WKWebView has rectangles
# to measure.
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ "${1:-}" != "--skip-editor" ]]; then
	echo "==> Building the editor bundle"
	(cd Editor && node build.mjs >/dev/null)
fi

echo "==> Testing the Swift → WebKit switcher bridge"
# EditorWebView needs only BuildProfile from PaneKit. Keep this independent of SwiftPM's
# build directory layout, which differs between Xcode and the command line tools.
bridge=.build/switcher-bridge
mkdir -p "$bridge"
swiftc -swift-version 6 -parse-as-library -module-name PaneKit -emit-module -emit-object \
    -emit-module-path "$bridge/PaneKit.swiftmodule" Sources/PaneKit/BuildProfile.swift -o "$bridge/profile.o"
swiftc -swift-version 6 -parse-as-library -I "$bridge" "$bridge/profile.o" \
    Sources/Pane/EditorWebView.swift Scripts/switcher-bridge.swift -o "$bridge/probe"
"$bridge/probe"

echo "==> Running the switcher suite"
swift Scripts/editor-probe.swift "$PWD/Editor/dist/index.html" "$PWD/Editor/tests/switcher.test.js"

# A second pass at a width the first one cannot see. ⌘K drops its shortcut chips below 420 so the
# labels fit, and that rule reads the viewport — so the only way to test it is another window.
echo "==> Running the narrow-pane suite"
swift Scripts/editor-probe.swift "$PWD/Editor/dist/index.html" "$PWD/Editor/tests/narrow.test.js" 380

# And at the narrowest a pane goes, for ⌘P's footer (246).
echo "==> Running the narrowest-pane suite"
swift Scripts/editor-probe.swift "$PWD/Editor/dist/index.html" "$PWD/Editor/tests/narrow.test.js" 340

echo "==> And with scroll bars always shown, as with a mouse (247)"
exec swift Scripts/editor-probe.swift "$PWD/Editor/dist/index.html" "$PWD/Editor/tests/narrow.test.js" 340 \
    -AppleShowScrollBars Always
