#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
sources=()
for source in Sources/*.swift; do
    if [[ "$source" != "Sources/InkpluckApp.swift" && "$source" != "Sources/InkpluckUpdates.swift" ]]; then sources+=("$source"); fi
done
xcrun swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
    -target arm64-apple-macos26.0 -parse-as-library \
    "${sources[@]}" Tests/FragmentCopyChecks.swift Tests/FullViewChecks.swift Tests/HistoryChecks.swift Tests/SearchChecks.swift Tests/AppearanceChecks.swift -o "$scratch/fragment-checks"
"$scratch/fragment-checks" Tests/Fixtures/three-words.png "$scratch/appearance" appearance
"$scratch/fragment-checks" Tests/Fixtures/three-words.png
"$scratch/fragment-checks" Tests/Fixtures/three-words.png "$scratch/history" record
"$scratch/fragment-checks" Tests/Fixtures/three-words.png "$scratch/history" relaunch
"$scratch/fragment-checks" Tests/Fixtures/three-words.png "$scratch/settings" settings
"$scratch/fragment-checks" Tests/Fixtures/three-words.png "$scratch/search" search
