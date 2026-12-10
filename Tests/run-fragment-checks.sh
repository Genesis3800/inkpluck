#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
# Keep the readers' caches, including the prepared document reader, in this repository's ignored build folder.
export CFFIXED_USER_HOME="$PWD/build/check-home"
mkdir -p "$CFFIXED_USER_HOME"
sources=()
for source in Sources/*.swift; do
    case "$source" in
        Sources/InkpluckApp.swift|Sources/InkpluckUpdates.swift) continue ;;
    esac
    sources+=("$source")
done
xcrun swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
    -target arm64-apple-macos26.0 -parse-as-library \
    "${sources[@]}" Tests/*Checks.swift -o "$scratch/fragment-checks"
"$scratch/fragment-checks" prepare-reader
"$scratch/fragment-checks" Tests/Fixtures/three-words.png "$scratch/appearance" appearance
"$scratch/fragment-checks" Tests/Fixtures/three-words.png
"$scratch/fragment-checks" Tests/Fixtures/three-words.png "$scratch/history" record
"$scratch/fragment-checks" Tests/Fixtures/three-words.png "$scratch/history" relaunch
"$scratch/fragment-checks" Tests/Fixtures/three-words.png "$scratch/settings" settings
"$scratch/fragment-checks" Tests/Fixtures/three-words.png "$scratch/cleanup" cleanup
"$scratch/fragment-checks" Tests/Fixtures/three-words.png "$scratch/search" search
"$scratch/fragment-checks" Tests/Fixtures/three-words.png "$scratch/flow" flow
"$scratch/fragment-checks" Tests/Fixtures/three-words.png "$scratch/document" document
"$scratch/fragment-checks" Tests/Fixtures/three-words.png "$scratch/links" links
"$scratch/fragment-checks" Tests/Fixtures/three-words.png "$scratch/zoom" zoom
"$scratch/fragment-checks" Tests/Fixtures/three-words.png "$scratch/copy-image" copy-image
"$scratch/fragment-checks" Tests/Fixtures/three-words.png "$scratch/reader" reader
"$scratch/fragment-checks" Tests/Fixtures/three-words.png "$scratch/readings" readings
"$scratch/fragment-checks" Tests/Fixtures/three-words.png "$scratch/ring" ring
