#!/usr/bin/env python3
"""Exercise two real Sparkle DMG updates using a separate app, clipboard, archive, feed, and throwaway key."""
import base64
import functools
import http.server
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import threading
import time
import uuid
from xml.etree import ElementTree as ET

ROOT = Path(__file__).resolve().parents[2]
BUNDLE_ID = "local.inkpluck.UpdaterTrial"
APP = "Inkpluck Update Trial.app"


def run(*args, **kwargs):
    return subprocess.run(list(map(str, args)), check=True, **kwargs)


def stage_project(stage):
    for name in ("Sources", "Configuration", "Inkpluck.xcodeproj", "Assets.xcassets"):
        shutil.copytree(ROOT / name, stage / name)
    entry = stage / "Sources/InkpluckApp.swift"
    original = entry.read_text()
    tested = original.replace("PanelModel(historyStore: HistoryStore())", "UpdateTrial.makeModel()")
    tested = tested.replace("updates?.start()", "Task { await UpdateTrial.run(model, updates) }")
    assert tested.count("UpdateTrial.") == 2, "Update the smoke-test entry points"
    entry.write_text(tested)
    shutil.copy2(ROOT / "Tests/Updates/UpdateTrial.swift", stage / "Sources")
    fixture = base64.b64encode((ROOT / "Tests/Fixtures/three-words.png").read_bytes()).decode()
    (stage / "Sources/TrialFixture.swift").write_text(f'let trialFixture = "{fixture}"\n')


def tools_at(packages):
    found = list(packages.glob("artifacts/*/*/bin/sign_update"))
    if len(found) != 1:
        raise RuntimeError("Could not locate Sparkle's release signing tools")
    return found[0]


def make_builds(scratch, feed, base):
    project = scratch / "project"
    stage_project(project)
    derived = scratch / "derived"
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
        for build in [17, 18]:
            with (scratch / f"build-{build}.log").open("w") as log:
                run("xcodebuild", "-project", project / "Inkpluck.xcodeproj", "-scheme", "Inkpluck",
                    "-configuration", "Debug", "-destination", "generic/platform=macOS",
                    "-derivedDataPath", derived, "-clonedSourcePackagesDirPath", packages,
                    "PRODUCT_NAME=" + APP[:-4], "PRODUCT_BUNDLE_IDENTIFIER=" + BUNDLE_ID,
                    f"CURRENT_PROJECT_VERSION={build}", f"MARKETING_VERSION=0.8.{build}",
                    "INKPLUCK_UPDATE_FEED_URL=" + base + "/appcast.xml",
                    "INKPLUCK_UPDATE_PUBLIC_KEY=" + public, "build", stdout=log, stderr=subprocess.STDOUT)
            app = derived / "Build/Products/Debug" / APP
            with (app / "Contents/Info.plist").open("rb") as file:
                info = plistlib.load(file)
            assert info["CFBundleVersion"] == str(build) and info["SUFeedURL"] == base + "/appcast.xml"
            run("codesign", "--verify", "--strict", "--deep", app)
            image_root = scratch / f"dmg-{build}"
            image_root.mkdir()
            run("ditto", app, image_root / APP)
            (image_root / "Applications").symlink_to("/Applications")
            run("hdiutil", "create", "-quiet", "-volname", "Inkpluck Trial", "-format", "UDZO",
                "-srcfolder", image_root, feed / f"Inkpluck-{build}.dmg")
        image = feed / "Inkpluck-18.dmg"
        signature = run(tools_at(packages), "--ed-key-file", seed, "-p", image,
                        capture_output=True, text=True).stdout.strip()
        namespace = "http://www.andymatuschak.org/xml-namespaces/sparkle"
        ET.register_namespace("sparkle", namespace)
        root = ET.Element("rss", version="2.0")
        channel = ET.SubElement(root, "channel")
        ET.SubElement(channel, "title").text = "Inkpluck local test"
        item = ET.SubElement(channel, "item")
        ET.SubElement(item, "title").text = "Inkpluck test build 18"
        ET.SubElement(item, f"{{{namespace}}}version").text = "18"
        ET.SubElement(item, f"{{{namespace}}}shortVersionString").text = "0.8.18"
        ET.SubElement(item, "enclosure", {"url": base + "/" + image.name, "length": str(image.stat().st_size),
                                          "type": "application/octet-stream", f"{{{namespace}}}edSignature": signature})
        ET.ElementTree(root).write(feed / "appcast.xml", encoding="utf-8", xml_declaration=True)
    finally:
        seed.unlink(missing_ok=True)


def trial(mode, scratch, install, feed):
    trial_id = mode + "-" + uuid.uuid4().hex
    app = install / APP
    mount = scratch / "mount"
    mount.mkdir(exist_ok=True)
    run("hdiutil", "attach", "-readonly", "-nobrowse", "-mountpoint", mount, feed / "Inkpluck-17.dmg",
        stdout=subprocess.DEVNULL)
    try:
        run("ditto", mount / APP, app)
    finally:
        run("hdiutil", "detach", mount, stdout=subprocess.DEVNULL)
    run("open", "-g", "-n", app, "--args", "--trial", trial_id)
    data = Path.home() / "Library/Containers" / BUNDLE_ID / "Data/Library/Application Support/SparkleTrial"
    log = data / (trial_id + ".log")
    deadline = time.monotonic() + 180
    previous = ""
    while time.monotonic() < deadline:
        report = log.read_text() if log.exists() else ""
        if report != previous:
            print(report[len(previous):], end="", flush=True)
            previous = report
        if "FAIL " in report:
            raise RuntimeError(f"{mode} trial failed")
        if "PASS\n" in report:
            with (app / "Contents/Info.plist").open("rb") as file:
                assert plistlib.load(file)["CFBundleVersion"] == ("17" if mode == "unavailable" else "18")
            run("codesign", "--verify", "--deep", "--strict", app)
            (scratch / (mode + ".log")).write_text(report)
            return
        time.sleep(0.25)
    raise TimeoutError(f"{mode} trial did not finish; see {log}")


def main():
    scratch = Path(tempfile.mkdtemp(prefix="inkpluck-update-"))
    feed = scratch / "feed"
    feed.mkdir()
    print("Trial files:", scratch, flush=True)
    handler = functools.partial(http.server.SimpleHTTPRequestHandler, directory=str(feed))
    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler) as server:
        base = f"http://127.0.0.1:{server.server_port}"
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            make_builds(scratch, feed, base)
            apps = Path.home() / "Applications"
            apps.mkdir(exist_ok=True)
            for mode in ["manual", "automatic", "unavailable"]:
                if mode == "unavailable":
                    (feed / "appcast.xml").rename(feed / "saved-appcast.xml")
                with tempfile.TemporaryDirectory(prefix="Inkpluck update trial ", dir=apps) as install:
                    trial(mode, scratch, Path(install), feed)
        finally:
            server.shutdown()
    shutil.rmtree(scratch)
    print("Both Sparkle DMG upgrades and the manual result dialogs passed.", flush=True)


if __name__ == "__main__":
    main()
