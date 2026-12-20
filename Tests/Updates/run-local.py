#!/usr/bin/env python3
"""Exercise ad-hoc Release DMG updates using an isolated app, clipboard, loopback feed, and throwaway key."""
import argparse
import base64
import fcntl
import functools
import http.server
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import shutil
import signal
import subprocess
import tempfile
import threading
import time
import uuid
from xml.etree import ElementTree as ET

ROOT = Path(__file__).resolve().parents[2]
BUNDLE_ID = "local.inkpluck.SparkleRoundtrip"
APP = "Inkpluck Update Trial.app"

# Expected feed and DMG requests, including confirmation against a fresh signed feed when Install is clicked.
EXPECTED = {
    "manual": (4, 1), "automatic": (3, 1), "failure": (2, 0), "withdrawn": (2, 0),
    "remind-later": (2, 0), "offer-outage": (2, 0), "offer-invalid": (2, 0), "offer-changed": (2, 0),
    "quit-before-ready": (2, 1), "quit-ready": (2, 1), "quit-ready-save-failure": (2, 1), "tampered": (2, 1), "invalid-feed": (2, 0),
    "disk-image": (0, 0), "skip": (3, 0), "checks-off": (1, 0), "permission": (1, 0),
}


class FeedHandler(http.server.SimpleHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/appcast.xml":
            self.server.feed_requests += 1
            attempt = self.server.feed_requests
            mode = self.server.mode
            if (mode == "failure" and attempt == 1) or (mode == "offer-outage" and attempt > 1):
                self.send_error(503)
                return
            if (mode == "invalid-feed" and attempt == 1) or (mode == "offer-invalid" and attempt > 1):
                self.path = "/damaged.xml"
            elif mode == "checks-off" or (mode in ("withdrawn", "remind-later", "failure", "invalid-feed") and attempt > 1):
                self.path = "/withdrawn.xml"
            elif (mode == "skip" and attempt > 2) or (mode == "offer-changed" and attempt > 1):
                self.path = "/newer.xml"
        elif self.path.endswith(".dmg"):
            self.server.downloads += 1
            if self.server.mode == "tampered":
                self.path = "/damaged.dmg"
        super().do_GET()


def run(*args, **kwargs):
    return subprocess.run(list(map(str, args)), check=True, **kwargs)


def stage_project(stage):
    for name in ("Sources", "Configuration", "Inkpluck.xcodeproj", "Assets.xcassets"):
        shutil.copytree(ROOT / name, stage / name)
    shutil.copy2(ROOT / "CHANGELOG.md", stage)
    entry = stage / "Sources/InkpluckApp.swift"
    original = entry.read_text()
    tested = original.replace("PanelModel(historyStore: HistoryStore())", "UpdateTrial.makeModel()")
    tested = tested.replace("updates?.start()", "Task { await UpdateTrial.run(reader, updates) }")
    assert tested.count("UpdateTrial.") == 2, "Update the smoke-test entry points"
    entry.write_text(tested)
    # The production Release rejects HTTP. Enable the existing localhost-only exception
    # in this disposable source tree without enabling DEBUG on the Release binaries.
    updates = stage / "Sources/InkpluckUpdates.swift"
    original = updates.read_text()
    assert original.count("#if DEBUG\n") == 1, "Update the trial's loopback exception"
    # Deliver a genuine helper notification late in one trial. The archive is already prepared,
    # but the normal driver has not seen Ready to Install when the app quits.
    ready = "override func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {"
    assert original.count(ready) == 1, "Update the pre-Ready test hook"
    original = original.replace(ready, ready + "\n        if UpdateTrial.deferReadyForQuit() { return }")
    updates.write_text(original.replace("#if DEBUG\n", "#if true\n") +
                       "\nextension InkpluckUpdates { var trialUpdater: SPUUpdater { updater } }\n")
    shutil.copy2(ROOT / "Tests/Updates/UpdateTrial.swift", stage / "Sources")
    fixture = base64.b64encode((ROOT / "Tests/Fixtures/three-words.png").read_bytes()).decode()
    (stage / "Sources/TrialFixture.swift").write_text(f'let trialFixture = "{fixture}"\n')


def stage_release(stage, tag):
    """The project as it was released under a tag, prepared by that release's own copy of this file."""
    source = stage.with_name("source")
    source.mkdir()
    run("tar", "-xf", "-", "-C", source, input=run("git", "-C", ROOT, "archive", tag, capture_output=True).stdout)
    spec = importlib.util.spec_from_file_location("released", source / "Tests/Updates/run-local.py")
    released = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(released)
    released.stage_project(stage)


def tools_at(packages):
    found = list(packages.glob("artifacts/*/*/bin/sign_update"))
    if len(found) != 1:
        raise RuntimeError("Could not locate Sparkle's release signing tools")
    return found[0]


def make_builds(scratch, feed, base, released=None):
    """Two builds of this code, or an earlier release and this code."""
    current = scratch / "project"
    stage_project(current)
    earlier = current
    if released:
        earlier = scratch / "released"
        stage_release(earlier, released)
    for project in {earlier, current}:
        entitlements = project / "Configuration/Inkpluck.entitlements"
        permissions = plistlib.loads(entitlements.read_bytes())
        permissions["com.apple.security.cs.disable-library-validation"] = True
        entitlements.write_bytes(plistlib.dumps(permissions))
    packages = Path(os.environ.get("INKPLUCK_TRIAL_PACKAGES", scratch / "packages"))
    # An ephemeral Sparkle key signs only the loopback feed's update archives.
    seed = scratch / "trial-key"
    keygen = """import CryptoKit
import Foundation
let key = Curve25519.Signing.PrivateKey()
try key.rawRepresentation.base64EncodedData().write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
print(key.publicKey.rawRepresentation.base64EncodedString())
"""
    public = run("xcrun", "swift", "-", seed, input=keygen, capture_output=True, text=True).stdout.strip()
    seed.chmod(0o600)
    try:
        for build, project in [(17, earlier), (18, current)]:
            log_path = scratch / f"build-{build}.log"
            archive = scratch / f"trial-{build}.xcarchive"
            command = ["xcodebuild", "-project", project / "Inkpluck.xcodeproj", "-scheme", "Inkpluck",
                    "-configuration", "Release", "-destination", "generic/platform=macOS",
                    "-derivedDataPath", scratch / f"derived-{project.name}", "-clonedSourcePackagesDirPath", packages,
                    "-onlyUsePackageVersionsFromResolvedFile", "-archivePath", archive,
                    "INKPLUCK_DISTRIBUTION=INKPLUCK_DIRECT_DOWNLOAD",
                    "PRODUCT_NAME=" + APP[:-4], "PRODUCT_BUNDLE_IDENTIFIER=" + BUNDLE_ID,
                    f"CURRENT_PROJECT_VERSION={build}", f"MARKETING_VERSION=0.8.{build}",
                    "INKPLUCK_UPDATE_FEED_URL=" + base + "/appcast.xml",
                    "INKPLUCK_UPDATE_PUBLIC_KEY=" + public, "archive"]
            with log_path.open("w") as log:
                result = subprocess.run(command, stdout=log, stderr=subprocess.STDOUT)
            if result.returncode:
                lines = log_path.read_text().splitlines()
                diagnostics = [line for line in lines if "error:" in line or "warning:" in line]
                raise RuntimeError("Build failed:\n" + "\n".join(diagnostics or lines[-20:]))
            warnings = sorted({line for line in log_path.read_text().splitlines() if ".swift:" in line and "warning:" in line})
            if warnings:
                print(f"Build {build} warnings:", *warnings, sep="\n  ", flush=True)
            app = archive / "Products/Applications" / APP
            with (app / "Contents/Info.plist").open("rb") as file:
                info = plistlib.load(file)
            assert info["CFBundleVersion"] == str(build) and info["SUFeedURL"] == base + "/appcast.xml"
            assert info["CFBundleIdentifier"] == BUNDLE_ID and info["SUPublicEDKey"] == public
            run(ROOT / "Scripts/trim-sparkle", app)
            run("codesign", "--verify", "--strict", "--deep", app)
            signed = run("codesign", "--display", "--entitlements", "-", "--xml", app, capture_output=True)
            actual = plistlib.loads(signed.stdout)
            assert actual.get("com.apple.security.app-sandbox") is True
            assert actual.get("com.apple.security.cs.disable-library-validation") is True
            assert not actual.get("com.apple.security.get-task-allow")
            image_root = scratch / f"dmg-{build}"
            image_root.mkdir()
            run("ditto", app, image_root / APP)
            (image_root / "Applications").symlink_to("/Applications")
            # The same two passes as the release, so the trial installs the shipped form of disk image.
            run("hdiutil", "create", "-quiet", "-volname", "Inkpluck Trial", "-fs", "APFS", "-format", "UDRO",
                "-srcfolder", image_root, scratch / f"uncompressed-{build}.dmg")
            run("hdiutil", "convert", "-quiet", scratch / f"uncompressed-{build}.dmg", "-format", "ULMO",
                "-o", feed / f"Inkpluck-{build}.dmg")
        signer = tools_at(packages)
        # The trials only offer build 19. They never approve or download it.
        for version, name, archive_build in [(18, "appcast.xml", 18), (17, "withdrawn.xml", 17), (19, "newer.xml", 18)]:
            image = feed / f"Inkpluck-{archive_build}.dmg"
            signature = run(signer, "--ed-key-file", seed, "-p", image,
                            capture_output=True, text=True).stdout.strip()
            namespace = "http://www.andymatuschak.org/xml-namespaces/sparkle"
            ET.register_namespace("sparkle", namespace)
            root = ET.Element("rss", version="2.0")
            channel = ET.SubElement(root, "channel")
            ET.SubElement(channel, "title").text = "Inkpluck local test"
            item = ET.SubElement(channel, "item")
            ET.SubElement(item, "title").text = f"Inkpluck test build {version}"
            ET.SubElement(item, f"{{{namespace}}}version").text = str(version)
            ET.SubElement(item, f"{{{namespace}}}shortVersionString").text = f"0.8.{version}"
            # Release notes as the release script writes them. The loopback link only adds Version History.
            notes = ET.SubElement(item, "description", {f"{{{namespace}}}format": "markdown"})
            notes.text = f"Inkpluck **0.8.{version}** trial notes\n\n- Reads the *local* test feed.\n"
            ET.SubElement(item, f"{{{namespace}}}fullReleaseNotesLink").text = base + "/history.html"
            ET.SubElement(item, "enclosure", {"url": base + "/" + image.name, "length": str(image.stat().st_size),
                                              "type": "application/octet-stream", f"{{{namespace}}}edSignature": signature})
            appcast = feed / name
            ET.ElementTree(root).write(appcast, encoding="utf-8", xml_declaration=True)
            run(signer, "--ed-key-file", seed, appcast)
            run(signer, "--verify", "--ed-key-file", seed, appcast)
        appcast = (feed / "appcast.xml").read_bytes()
        (feed / "damaged.xml").write_bytes(appcast.replace(b"Inkpluck local test", b"Inkpluck local TEST", 1))
        damaged = bytearray((feed / "Inkpluck-18.dmg").read_bytes())
        damaged[0] ^= 1
        (feed / "damaged.dmg").write_bytes(damaged)
    finally:
        seed.unlink(missing_ok=True)


def trial(mode, scratch, install, feed, server):
    mount = scratch / "mount"
    mount.mkdir(exist_ok=True)
    run("hdiutil", "attach", "-readonly", "-nobrowse", "-mountpoint", mount, feed / "Inkpluck-17.dmg",
        stdout=subprocess.DEVNULL)
    try:
        if mode == "disk-image":
            launch_trial(mode, mount / APP)
            return
        app = install / APP
        run("ditto", mount / APP, app)
    finally:
        try:
            if mode == "disk-image":
                stop_trial(mount / APP)
        finally:
            run("hdiutil", "detach", mount, stdout=subprocess.DEVNULL)
    if mode == "permission":
        # With fresh preferences Sparkle asks on the second launch, never on the first.
        trial_id = launch_trial(mode, app)
        stop_trial(app)
        assert server.feed_requests == 0, "permission: the first launch checked for updates"
        launch_trial(mode, app, trial_id)
    else:
        launch_trial(mode, app)


def launch_trial(mode, app, trial_id=None):
    """Open the app for a new trial, or again for one that continues, and follow its report until it passes."""
    trial_id = trial_id or mode + "-" + uuid.uuid4().hex
    data = Path.home() / "Library/Containers" / BUNDLE_ID / "Data/Library/Application Support/SparkleTrial"
    log = data / (trial_id + ".log")
    previous = log.read_text() if log.exists() else ""
    earlier = len(previous)
    run("open", "-g", "-n", app, "--args", "--trial", trial_id)
    # Room for the first preparation of the document reader for this bundle ID.
    deadline = time.monotonic() + 480
    opened_after_quit = False
    while time.monotonic() < deadline:
        report = log.read_text() if log.exists() else ""
        if report != previous:
            print(report[len(previous):], end="", flush=True)
            previous = report
        if "FAIL " in report[earlier:]:
            raise RuntimeError(f"{mode} trial failed")
        if mode.startswith("quit-") and not opened_after_quit and "Ordinary Quit with prepared installer\n" in report:
            # Sparkle may install on quit without launching the app. Open the replaced bundle normally, once it exists.
            info = app / "Contents/Info.plist"
            try:
                build = plistlib.loads(info.read_bytes())["CFBundleVersion"]
            except FileNotFoundError:
                build = None
            if build == "18":
                run("open", "-g", app)
                opened_after_quit = True
        if "PASS\n" in report[earlier:]:
            with (app / "Contents/Info.plist").open("rb") as file:
                updated = mode in ("manual", "automatic") or mode.startswith("quit-")
                assert plistlib.load(file)["CFBundleVersion"] == ("18" if updated else "17")
            run("codesign", "--verify", "--deep", "--strict", app)
            return trial_id
        time.sleep(0.25)
    raise TimeoutError(f"{mode} trial did not finish; see {log}")


def stop_trial(app):
    binary = app / "Contents/MacOS" / APP[:-4]
    executable_paths = {str(binary), str(binary.resolve())}

    def processes():
        rows = run("ps", "-axww", "-o", "pid=,comm=", capture_output=True, text=True).stdout.splitlines()
        return [int(pid) for pid, path in (row.strip().split(maxsplit=1) for row in rows) if path in executable_paths]

    for sig in [None, signal.SIGTERM, signal.SIGKILL]:
        for pid in processes() if sig else []:
            try:
                os.kill(pid, sig)
            except ProcessLookupError:
                pass
        deadline = time.monotonic() + 2
        while processes():
            if time.monotonic() >= deadline:
                break
            time.sleep(0.1)
        else:
            return
    raise RuntimeError(f"Could not stop test app {binary}")


def check_reminder_log(since, *, expect_errors):
    """Sparkle warns once per process when a menu-bar app schedules checks without gentle reminders."""
    predicate = f'subsystem == "org.sparkle-project.Sparkle" AND process == "{APP[:-4]}"'
    output = run("log", "show", "--style", "ndjson", "--start", since, "--predicate", predicate,
                 capture_output=True, text=True).stdout
    messages = []
    for line in output.splitlines():
        try:
            entry = json.loads(line)
        except ValueError:
            continue
        if isinstance(entry, dict) and "eventMessage" in entry:
            messages.append(entry["eventMessage"])
    # Only runs that exercise a Sparkle failure are guaranteed to emit persisted log records.
    if expect_errors and not messages:
        raise RuntimeError("The system log has no Sparkle messages from the trial apps to check")
    warnings = [message for message in messages if "gentle reminders" in message]
    assert not warnings, warnings[0]
    print(f"None of the {len(messages)} Sparkle log messages from the trial apps warns about gentle reminders.",
          flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("scenarios", nargs="*", metavar="SCENARIO", help="run individual scenarios (default: all)")
    parser.add_argument("--from", dest="released", metavar="TAG", help="update from the code of an earlier release, "
                        "for example v1.0.0, instead of from this code")
    args = parser.parse_args()
    scenarios = args.scenarios or list(EXPECTED)
    if set(scenarios) - EXPECTED.keys():
        parser.error("Unknown scenario. Choose from " + ", ".join(EXPECTED))
    # macOS owns each registered container. Reuse a dedicated identity and remove its test data.
    lock = Path(tempfile.gettempdir()) / (BUNDLE_ID + ".lock")
    with lock.open("a") as handle:
        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        library = Path.home() / "Library/Containers" / BUNDLE_ID / "Data/Library"
        try:
            with tempfile.TemporaryDirectory(prefix="inkpluck-update-") as temporary:
                run_trials(Path(temporary), scenarios, args.released)
        finally:
            history = library / "Application Support/SparkleTrial"
            if history.exists():
                shutil.rmtree(history)
            (library / "Preferences" / (BUNDLE_ID + ".plist")).unlink(missing_ok=True)


def run_trials(scratch, scenarios, released=None):
    feed = scratch / "feed"
    feed.mkdir()
    print("Trial files:", scratch, flush=True)
    handler = functools.partial(FeedHandler, directory=str(feed))
    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler) as server:
        base = f"http://127.0.0.1:{server.server_port}"
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            make_builds(scratch, feed, base, released)
            apps = Path.home() / "Applications"
            apps.mkdir(exist_ok=True)
            since = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(time.time() - 1))
            for mode in scenarios:
                server.mode = mode
                server.feed_requests = 0
                server.downloads = 0
                if mode == "disk-image":
                    trial(mode, scratch, None, feed, server)
                    assert server.feed_requests == server.downloads == 0, mode
                    continue
                with tempfile.TemporaryDirectory(prefix="Inkpluck update trial ", dir=apps) as install:
                    try:
                        trial(mode, scratch, Path(install), feed, server)
                    finally:
                        stop_trial(Path(install) / APP)
                assert (server.feed_requests, server.downloads) == EXPECTED[mode], (
                    mode, server.feed_requests, server.downloads)
            check_reminder_log(since, expect_errors=bool({"failure", "invalid-feed", "tampered"} & set(scenarios)))
        finally:
            server.shutdown()
    print(f"Passed {len(scenarios)} signed Sparkle DMG scenarios.", flush=True)


if __name__ == "__main__":
    main()
