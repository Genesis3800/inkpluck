#!/bin/bash
# Compiles the checks into build/check-build, recompiling only what changed since the last run (CLEAN=1 starts afresh),
# and runs each mode in its own process. The modes that never use the real document reader run in the background beside
# the reading modes, which run one after another. Every mode's output is kept in build/check-logs.
set -euo pipefail
cd "$(dirname "$0")/.."
build=build/check-build
logs=build/check-logs
binary=$build/fragment-checks
scratch=$(mktemp -d)
# Stop the background modes if the run ends early.
trap 'for pid in $(jobs -p); do pkill -TERM -P "$pid" 2>/dev/null || true; kill -TERM "$pid" 2>/dev/null || true; done
      wait 2>/dev/null || true; rm -rf "$scratch"' EXIT
trap 'exit 130' INT TERM
now() { perl -MTime::HiRes=time -e 'printf "%.3f", time'; }
since() { perl -MTime::HiRes=time -e 'printf "%.1f", time - $ARGV[0]' "$1"; }
started=$(now)

# One run at a time in this worktree, as runs share the build and log folders.
mkdir -p build
exec 9> build/check-build.lock
if ! perl -MFcntl=:flock -e 'open(my $f, ">&=", 9) or die "$!"; exit(flock($f, LOCK_EX | LOCK_NB) ? 0 : 1)'; then
    echo "Waiting for another check run in this worktree to finish."
    perl -MFcntl=:flock -e 'open(my $f, ">&=", 9) or die "$!"; flock($f, LOCK_EX) or die "$!"'
fi
if [ "${CLEAN:-}" = 1 ]; then rm -rf "$build"; fi
mkdir -p "$build"
rm -rf "$logs"
mkdir -p "$logs"

# Keep the readers' caches, including the prepared document reader, in this repository's ignored build folder.
export CFFIXED_USER_HOME="$PWD/build/check-home"
mkdir -p "$CFFIXED_USER_HOME"

sources=()
for source in Sources/*.swift Tests/*Checks.swift; do
    case "$source" in
        Sources/InkpluckApp.swift|Sources/InkpluckUpdates.swift) continue ;;
    esac
    sources+=("$source")
done
# Each file's object and dependency record, so the compiler can tell which files a change affects.
{
    printf '{\n  "": {"swift-dependencies": "%s/main.swiftdeps"}' "$build"
    for source in "${sources[@]}"; do
        name=$(echo "${source%.swift}" | tr / -)
        printf ',\n  "%s": {"object": "%s/%s.o", "swift-dependencies": "%s/%s.swiftdeps"}' \
            "$source" "$build" "$name" "$build" "$name"
    done
    printf '\n}\n'
} > "$scratch/output-file-map.json"
cmp -s "$scratch/output-file-map.json" "$build/output-file-map.json" || cp "$scratch/output-file-map.json" "$build/output-file-map.json"
step=$(now)
if ! xcrun swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors -Onone \
    -target arm64-apple-macos26.0 -parse-as-library \
    -incremental -output-file-map "$build/output-file-map.json" \
    "${sources[@]}" -o "$binary" 9>&-; then
    echo "FAIL The checks did not compile."
    exit 1
fi
echo "TIME compile $(since "$step")"

failed=()
# Each mode leaves its exit status and time in build/check-logs/<mode>.status.
record() {
    local status
    status=$(cut -d' ' -f1 "$logs/$1.status" 2>/dev/null || echo "stopped")
    echo "TIME $1 $(cut -d' ' -f2 "$logs/$1.status" 2>/dev/null || echo "?")"
    [ "$status" = 0 ] || failed+=("$1")
}
passed() { [ "$(cut -d' ' -f1 "$logs/$1.status" 2>/dev/null)" = 0 ]; }

# Runs one mode, showing its output as it goes. It runs as a job that the script waits for, so stopping the run stops it.
run() {
    local name=$1 step status
    shift
    step=$(now)
    "$binary" "$@" 2>&1 9>&- | tee "$logs/$name.log" &
    if wait $!; then status=0; else status=$?; fi
    echo "$status $(since "$step")" > "$logs/$name.status"
    record "$name"
}

# Starts one mode in the background. Its output is shown once the reading modes are done.
background=()
start() {
    local name=$1
    shift
    (
        step=$(now)
        if "$binary" "$@" > "$logs/$name.log" 2>&1 9>&-; then status=0; else status=$?; fi
        echo "$status $(since "$step")" > "$logs/$name.status"
    ) &
    background+=("$name")
}

skip() {
    echo "SKIP $1: $2"
    failed+=("$1")
}

fixture=Tests/Fixtures/three-words.png
# These three use stand-in readers only.
start ring "$fixture" "$scratch/ring" ring
start readings "$fixture" "$scratch/readings" readings
start zoom "$fixture" "$scratch/zoom" zoom
# The clipboard window and what it keeps. These never read a picture with the real readers.
for mode in clips pins window whole model list reader-pane text-pane pdf preferences; do start "$mode" "$fixture" "$scratch/$mode" "$mode"; done
run prepare-reader prepare-reader
if passed prepare-reader; then
    # Appearance doesn't read either, but it would prepare the document reader if that hadn't been done.
    start appearance "$fixture" "$scratch/appearance" appearance
    run default "$fixture"
    run record "$fixture" "$scratch/history" record
    if passed record; then run relaunch "$fixture" "$scratch/history" relaunch; else skip relaunch "record mode failed"; fi
    run settings "$fixture" "$scratch/settings" settings
    run cleanup "$fixture" "$scratch/cleanup" cleanup
    run search "$fixture" "$scratch/search" search
    run flow "$fixture" "$scratch/flow" flow
    run document "$fixture" "$scratch/document" document
    run links "$fixture" "$scratch/links" links
    run copy-image "$fixture" "$scratch/copy-image" copy-image
    run reader "$fixture" "$scratch/reader" reader
else
    skip "the reading modes" "the document reader could not be prepared"
fi
wait
for name in "${background[@]}"; do
    echo "----- $name, which ran in the background:"
    cat "$logs/$name.log"
    record "$name"
done

count() { cat "$logs"/*.log | grep -c "^$1" || true; }
echo "TIME total $(since "$started")"
echo "$(count PASS) PASS, $(count FAIL) FAIL, $(count KNOWN) KNOWN. Each mode's output is in $logs."
if [ ${#failed[@]} -gt 0 ]; then
    echo "FAILED MODES:"
    for name in "${failed[@]}"; do
        if [ -f "$logs/$name.log" ]; then
            echo "  $name: $(grep -m 1 '^FAIL' "$logs/$name.log" || tail -n 1 "$logs/$name.log")"
        else
            echo "  $name: not run"
        fi
    done
    exit 1
fi
