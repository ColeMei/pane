#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ "${1:-}" != "--skip-editor" ]]; then (cd Editor && node build.mjs); fi
out=.build/recovery
mkdir -p "$out"
swiftc -swift-version 6 -whole-module-optimization -parse-as-library -module-name PaneKit \
    -emit-module -emit-object -emit-module-path "$out/PaneKit.swiftmodule" \
    -o "$out/Kit.o" Sources/PaneKit/*.swift
swiftc -swift-version 6 -parse-as-library -I "$out" "$out/Kit.o" \
    Sources/Pane/{AutoSizeBadge,PanePanel,EditorWebView,StateStore,SpellingService,PaneController}.swift \
    Scripts/editor-recovery.swift -o "$out/probe"
home=$(mktemp -d "$PWD/$out/pane-recovery-XXXXXX")
HOME="$home" CFFIXED_USER_HOME="$home" PANE_EDITOR_HTML="$PWD/Editor/dist/index.html" "$out/probe" "$home"
